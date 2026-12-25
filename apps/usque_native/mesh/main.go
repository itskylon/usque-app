// Private stdio carries UI events. Private Unix sockets exchange streams with Rust.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

type device struct {
	ID, Name, IP, OS string
	Online           bool
	Seen             int64
}
type event struct {
	State, URL, SSH, Share string
	Usage                  map[string]shareUsage
	Self                   device
	Peers                  []device
	IP, Path, Region       string
	MS                     float64
}

func describe(p *ipnstate.PeerStatus) (d device) {
	if p == nil {
		return
	}
	d.ID = meshDeviceID(p)
	d.Name, d.OS, d.Online = p.HostName, p.OS, p.Online
	if !p.LastSeen.IsZero() {
		d.Seen = p.LastSeen.Unix()
	}
	if len(p.TailscaleIPs) > 0 {
		d.IP = p.TailscaleIPs[0].String()
	}
	if d.Name == "" {
		d.Name = strings.TrimSuffix(p.DNSName, ".")
	}
	return
}

type routes map[string]netip.Addr

func snapshot(st *ipnstate.Status) (event, routes) {
	e := event{State: st.BackendState, Self: describe(st.Self), Peers: []device{}}
	r := routes{}
	if st.BackendState == "NeedsLogin" {
		e.URL = st.AuthURL
	}
	if st.BackendState != "Running" {
		return e, r
	}
	for _, p := range st.Peer {
		if p == nil || len(p.TailscaleIPs) == 0 {
			continue
		}
		e.Peers = append(e.Peers, describe(p))
		for _, ip := range p.TailscaleIPs {
			r[ip.String()] = ip
		}
		name := strings.ToLower(strings.TrimSuffix(p.DNSName, "."))
		if name != "" && st.CurrentTailnet != nil && st.CurrentTailnet.MagicDNSEnabled {
			r[name] = p.TailscaleIPs[0]
			suffix := "." + strings.ToLower(strings.TrimSuffix(st.CurrentTailnet.MagicDNSSuffix, "."))
			if short, ok := strings.CutSuffix(name, suffix); ok && short != "" && !strings.Contains(short, ".") {
				if _, err := netip.ParseAddr(short); err != nil {
					r[short] = p.TailscaleIPs[0]
				}
			}
		}
	}
	sort.Slice(e.Peers, func(i, j int) bool {
		a, b := e.Peers[i], e.Peers[j]
		if a.Online != b.Online {
			return a.Online
		}
		return a.Name < b.Name
	})
	return e, r
}

func probe(ip string, p *ipnstate.PingResult) event {
	e := event{State: "Probe", IP: ip}
	if p == nil || p.Err != "" {
		return e
	}
	e.MS = p.LatencySeconds * 1000
	switch {
	case p.DERPRegionID != 0 || p.DERPRegionCode != "":
		e.Path = "relay"
		e.Region = p.DERPRegionCode
		if e.Region == "" {
			e.Region = fmt.Sprint(p.DERPRegionID)
		}
	case p.PeerRelay != "":
		e.Path = "relay"
	case p.Endpoint != "":
		e.Path = "direct"
	}
	return e
}

func relay(c net.Conn, s *tsnet.Server) {
	defer c.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	c.SetDeadline(time.Now().Add(14 * time.Second))
	var name string
	var ip netip.Addr
	var port uint16
	req := [3]any{&name, &ip, &port}
	if json.NewDecoder(io.LimitReader(c, 1024)).Decode(&req) != nil || !ip.IsValid() || port == 0 {
		return
	}
	lc, err := s.LocalClient()
	if err != nil {
		return
	}
	st, err := lc.Status(ctx)
	if err != nil {
		return
	}
	_, r := snapshot(st)
	if name == "kn.work" || strings.HasSuffix(name, ".kn.work") || r[name] != ip {
		return
	}
	dst, err := s.Dial(ctx, "tcp", netip.AddrPortFrom(ip, port).String())
	if err != nil {
		return
	}
	defer dst.Close()
	// Never hand a host-network TCP connection to the proxy if the peer
	// disappeared between the status check and tsnet route selection.
	if _, hostSocket := dst.(*net.TCPConn); hostSocket {
		return
	}
	if _, err = c.Write([]byte{1}); err != nil {
		return
	}
	c.SetDeadline(time.Time{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		io.Copy(dst, c)
		if w, ok := dst.(interface{ CloseWrite() error }); ok {
			w.CloseWrite()
		} else {
			dst.Close()
		}
	}()
	io.Copy(c, dst)
	c.Close()
	<-done
}

func main() {
	syscall.Umask(0077)
	log.SetOutput(io.Discard)
	if len(os.Args) != 3 {
		return
	}
	root, run := os.Args[1], os.Args[2]
	for _, dir := range []string{root, run} {
		if os.MkdirAll(dir, 0700) != nil || os.Chmod(dir, 0700) != nil {
			return
		}
	}
	silent := func(string, ...any) {}
	hostname, _ := os.Hostname()
	s := &tsnet.Server{Dir: root, Hostname: strings.TrimSuffix(hostname, ".local"), Logf: silent, UserLogf: silent}
	lc, err := s.LocalClient()
	if err != nil {
		return
	}
	defer s.Close()
	sock := filepath.Join(run, "tcp")
	os.Remove(sock)
	ln, err := net.Listen("unix", sock)
	if err != nil {
		return
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go relay(c, s)
		}
	}()
	var lock sync.Mutex
	out := json.NewEncoder(os.Stdout)
	send := func(e event) { lock.Lock(); defer lock.Unlock(); out.Encode(e) }
	ssh := &sshBridge{listen: s.Listen, dial: (&net.Dialer{}).DialContext, status: lc.Status, state: "off"}
	defer ssh.stop()
	sendSSH := func() { send(event{State: "SSH", SSH: ssh.state}) }
	share := &shareBridge{
		listen: s.Listen, status: lc.Status, socket: os.Getenv("USQUE_WARP_SHARE_SOCKET"), state: "off",
	}
	defer share.stop()
	sendShare := func() { send(event{State: "Share", Share: share.state, Usage: share.usage()}) }
	commands := make(chan string)
	go func() {
		defer close(commands)
		sc := bufio.NewScanner(os.Stdin)
		for sc.Scan() {
			commands <- sc.Text()
		}
	}()
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	file := filepath.Join(run, "routes")
	var last []byte
	var current routes
	var cycle int
	ping := func(ip string) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		p, _ := lc.Ping(ctx, netip.MustParseAddr(ip), tailcfg.PingDisco)
		send(probe(ip, p))
	}
	for {
		select {
		case state := <-ssh.events:
			ssh.update(state)
			sendSSH()
		case err := <-share.done:
			share.failed(err)
			sendShare()
		case cmd, ok := <-commands:
			if !ok {
				return
			}
			if share.command(cmd) {
				sendShare()
				continue
			}
			if ssh.command(cmd) {
				sendSSH()
				continue
			}
			if cmd == "logout" {
				share.stop()
				sendShare()
				ssh.stop()
				sendSSH()
				ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
				err := lc.Logout(ctx)
				cancel()
				if err != nil {
					send(event{State: "LogoutFailed"})
					continue
				}
				os.Remove(file)
				send(event{State: "LoggedOut"})
				return
			}
			if ip, ok := current[cmd]; ok && ip.String() == cmd {
				go ping(cmd)
			}
		case <-ticker.C:
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			st, err := lc.Status(ctx)
			cancel()
			if err != nil {
				st = nil
			}
			if share.observe(st) {
				sendShare()
			}
			if ssh.observe(st) {
				sendSSH()
			}
			if st == nil {
				send(event{State: "Unavailable", SSH: ssh.state})
				continue
			}
			e, r := snapshot(st)
			e.SSH = ssh.state
			e.Share, e.Usage = share.state, share.usage()
			current = r
			if e.State == "Running" {
				data, _ := json.Marshal(r)
				if !bytes.Equal(last, data) {
					if os.WriteFile(file+".new", data, 0600) != nil || os.Rename(file+".new", file) != nil {
						return
					}
					last = data
				}
				if len(e.Peers) > 0 {
					// Probe at most one online peer per tick, at most once per 15s per peer.
					if i := cycle % max(15, len(e.Peers)); i < len(e.Peers) && e.Peers[i].Online {
						go ping(e.Peers[i].IP)
					}
					cycle++
				}
			} else if e.State == "NeedsLogin" || e.State == "Stopped" {
				os.Remove(file)
				last = nil
			}
			send(e)
		}
	}
}
