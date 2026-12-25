package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

const shareVersion = "7F8B82FE-AEF5-41CA-86A7-25F7891FFB95"
const shareOn = "share-on {\"IDs\":[\"peer\"],\"Version\":\"" + shareVersion + "\"}"

type shareFixture struct {
	*shareBridge
	ln     *meshListener
	engine *net.UnixListener
	st     *ipnstate.Status
}

func newShareFixture(t *testing.T) *shareFixture {
	t.Helper()
	// Keep the path under Darwin's sockaddr_un limit even for nested tests.
	root, err := os.MkdirTemp("/tmp", "usque-share-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	path := filepath.Join(root, "engine")
	engine, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { engine.Close() })
	f := &shareFixture{
		shareBridge: &shareBridge{socket: path, state: "off"},
		engine:      engine,
		st:          testSSHStatus(),
	}
	f.st.Peer[key.NewNode().Public()] = &ipnstate.PeerStatus{ID: "guest", InNetworkMap: true, TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.70.2.5")}}
	f.listen = func(network, addr string) (net.Listener, error) {
		if network != "tcp" || addr != ":1091" {
			t.Fatalf("wrong tsnet listen: %s %s", network, addr)
		}
		f.ln = &meshListener{in: make(chan net.Conn), closed: make(chan struct{})}
		return f.ln, nil
	}
	f.status = func(context.Context) (*ipnstate.Status, error) { return f.st, nil }
	f.observe(f.st)
	t.Cleanup(f.stop)
	return f
}

func (f *shareFixture) start(t *testing.T) {
	t.Helper()
	if !f.command(shareOn) || f.state != "on" || f.ln == nil {
		t.Fatal("share not enabled:", f.state)
	}
	if counters := f.usage(); len(counters) != 1 || counters["peer"] != (shareUsage{}) {
		t.Fatal(counters)
	}
}

func (f *shareFixture) pair(t *testing.T, ip string) (net.Conn, net.Conn) {
	t.Helper()
	client := f.ln.connect(t, ip)
	f.engine.SetDeadline(time.Now().Add(3 * time.Second))
	local, err := f.engine.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { local.Close() })
	local.SetDeadline(time.Now().Add(3 * time.Second))
	buf := make([]byte, len(shareVersion)+1)
	if _, err := io.ReadFull(local, buf); err != nil || string(buf) != shareVersion+"\n" {
		t.Fatalf("invalid session line %q: %v", buf, err)
	}
	return client, local
}

func (f *shareFixture) failedWith(t *testing.T, want string) {
	t.Helper()
	select {
	case err := <-f.done:
		f.failed(err)
	case <-time.After(3 * time.Second):
		t.Fatal("share listener still active")
	}
	if f.state != want || f.session != nil || len(f.usage()) != 0 {
		t.Fatalf("expected %s, got %s", want, f.state)
	}
}

func TestShareAuthorizationAndAccounting(t *testing.T) {
	f := newShareFixture(t)
	if f.state != "off" || f.ln != nil || f.command("ssh-off") || f.command("ssh-on") {
		t.Fatal("shared by default or coupled to SSH")
	}
	f.start(t)
	for _, ip := range []string{"100.70.2.1", "100.70.2.3", "100.70.2.4", "100.70.2.5", "100.70.2.6", "192.168.1.1", "127.0.0.1"} {
		assertClosed(t, f.ln.connect(t, ip))
	}
	f.engine.SetDeadline(time.Now().Add(20 * time.Millisecond))
	if c, err := f.engine.Accept(); err == nil || !errors.Is(err, os.ErrDeadlineExceeded) {
		if c != nil {
			c.Close()
		}
		t.Fatalf("unapproved peer reached engine: %v", err)
	}
	client, local := f.pair(t, "100.70.2.2")
	client6, local6 := f.pair(t, "fd7a:115c:a1e0::2")
	request := "CONNECT host.company.test:443 HTTP/1.1\r\n\r\n"
	response := "HTTP/1.1 200 OK\r\n\r\n"
	transfer(t, client, local, request)
	transfer(t, local, client, response)
	transfer(t, client6, local6, "abc")
	transfer(t, local6, client6, "12345")
	want := shareUsage{Upload: uint64(len(request) + 3), Download: uint64(len(response) + 5)}
	for deadline := time.Now().Add(time.Second); f.usage()["peer"] != want; {
		if time.Now().After(deadline) {
			t.Fatalf("usage=%v want %v", f.usage(), want)
		}
		time.Sleep(time.Millisecond)
	}
	if !f.command("share-off") || f.state != "off" || f.done != nil || len(f.usage()) != 0 {
		t.Fatal("failed to stop")
	}
	for _, c := range []net.Conn{client, local, client6, local6} {
		assertClosed(t, c)
	}
	if f.observe(f.st) || f.session != nil {
		t.Fatal("automatically enabled")
	}
}

func TestShareSelections(t *testing.T) {
	f := newShareFixture(t)
	for _, args := range []string{"[]", "[\"\" ]", "[\"self\"]", "[\"stale\"]", "[\"expired\"]", "[\"peer\",\"guest\",\"missing\"]", "[\"peer\",\"peer\"]", "[\"100.70.2.2\"]"} {
		if !f.command("share-on {\"IDs\":"+args+",\"Version\":\""+shareVersion+"\"}") || f.state != "failed" || f.ln != nil {
			t.Fatalf("invalid selection %s", args)
		}
	}
	for _, cmd := range []string{"share-on {}", "share-on not-json", "share-on {\"IDs\":[\"peer\"],\"Version\":\"bad\\n\"}", shareOn + " extra"} {
		if !f.command(cmd) || f.state != "failed" || f.ln != nil {
			t.Fatal(cmd)
		}
	}
	snap, _ := snapshot(f.st)
	for _, d := range snap.Peers {
		if slices.Contains([]string{"100.70.2.3", "100.70.2.4"}, d.IP) != (d.ID == "") {
			t.Fatal("invalid eligibility", d)
		}
	}
	f.observe(nil)
	if !f.command(shareOn) || f.state != "failed" || f.ln != nil {
		t.Fatal("allowed without session")
	}
	f.observe(f.st)
	f.start(t)
	old, engine := f.pair(t, "100.70.2.2")
	f.command("share-on {\"IDs\":[\"guest\"],\"Version\":\"" + shareVersion + "\"}")
	assertClosed(t, old)
	assertClosed(t, engine)
	assertClosed(t, f.ln.connect(t, "100.70.2.2"))
	if _, ok := f.usage()["guest"]; !ok || len(f.usage()) != 1 {
		t.Fatal(f.usage())
	}
}

func TestShareIndependentOfSSH(t *testing.T) {
	f := newShareFixture(t)
	ssh := newSSHFixture(t)
	ssh.observe(f.st)
	ssh.status = f.status
	ssh.command("ssh-on")
	ssh.expect(t, "on")
	sshClient, server := ssh.pair(t, "100.70.2.2")
	f.start(t)
	client, local := f.pair(t, "100.70.2.2")
	f.command("share-off")
	assertClosed(t, client)
	assertClosed(t, local)
	transfer(t, server, sshClient, "SSH still active")
	f.start(t)
	client, local = f.pair(t, "100.70.2.2")
	ssh.command("ssh-off")
	assertClosed(t, sshClient)
	assertClosed(t, server)
	transfer(t, client, local, "WARP sharing still active")
}

func TestShareRevokesOnSessionOrPeerChange(t *testing.T) {
	for _, name := range []string{"status", "network", "self", "tailnet", "peer removed", "peer expired", "peer owner", "peer rekey", "peer address", "peer replaced", "missing ID", "stale peer", "socket gone"} {
		t.Run(name, func(t *testing.T) {
			f := newShareFixture(t)
			f.start(t)
			client, local := f.pair(t, "100.70.2.2")
			next := *f.st
			next.Peer = make(map[key.NodePublic]*ipnstate.PeerStatus)
			for k, p := range f.st.Peer {
				q := *p
				if p.ID == "peer" {
					switch name {
					case "peer removed":
						continue
					case "peer expired":
						q.Expired = true
					case "peer owner":
						q.UserID++
					case "peer rekey":
						k = key.NewNode().Public()
					case "peer address":
						q.TailscaleIPs = []netip.Addr{netip.MustParseAddr("100.70.2.8")}
					case "peer replaced":
						q.ID = "new"
					case "missing ID":
						q.ID = ""
					case "stale peer":
						q.InNetworkMap = false
					}
				}
				next.Peer[k] = &q
			}
			st := &next
			switch name {
			case "status":
				st = nil
			case "network":
				st.BackendState = "Stopped"
			case "self":
				st.Self = testSSHStatus().Self
			case "tailnet":
				st.CurrentTailnet = &ipnstate.TailnetStatus{StableID: "other"}
			case "socket gone":
				f.engine.Close()
			}
			if !f.observe(st) || f.state == "on" || f.done != nil || len(f.usage()) != 0 {
				t.Fatal("active after invalidation")
			}
			assertClosed(t, client)
			assertClosed(t, local)
			f.observe(f.st)
			if f.session != nil {
				t.Fatal("automatic restart")
			}
		})
	}
}

func TestShareFailsClosed(t *testing.T) {
	for _, name := range []string{"no socket", "non-private", "relative", "regular file", "symlink", "listen failed", "status error", "refused", "cancel setup"} {
		t.Run(name, func(t *testing.T) {
			f := newShareFixture(t)
			switch name {
			case "no socket":
				f.socket = ""
			case "non-private":
				if err := os.Chmod(filepath.Dir(f.socket), 0755); err != nil {
					t.Fatal(err)
				}
			case "relative":
				f.socket = "engine"
			case "regular file":
				f.socket += ".txt"
				if err := os.WriteFile(f.socket, nil, 0600); err != nil {
					t.Fatal(err)
				}
			case "symlink":
				if err := os.Symlink(f.socket, f.socket+".link"); err != nil {
					t.Fatal(err)
				}
				f.socket += ".link"
			case "listen failed":
				f.listen = func(string, string) (net.Listener, error) { return nil, net.ErrClosed }
				if !f.command(shareOn) || f.state != "failed" || f.session != nil {
					t.Fatal("failed listen allowed")
				}
				return
			case "status error":
				f.status = func(context.Context) (*ipnstate.Status, error) { return nil, context.DeadlineExceeded }
				f.start(t)
				c := f.ln.connect(t, "100.70.2.2")
				f.failedWith(t, "failed")
				assertClosed(t, c)
				return
			case "refused":
				f.start(t)
				f.engine.Close()
				c := f.ln.connect(t, "100.70.2.2")
				f.failedWith(t, "unavailable")
				assertClosed(t, c)
				return
			case "cancel setup":
				started := make(chan struct{})
				f.status = func(ctx context.Context) (*ipnstate.Status, error) {
					close(started)
					<-ctx.Done()
					return nil, ctx.Err()
				}
				f.start(t)
				c := f.ln.connect(t, "100.70.2.2")
				<-started
				f.stop()
				assertClosed(t, c)
				return
			}
			if !f.command(shareOn) || f.state != "unavailable" || f.ln != nil {
				t.Fatal("unsafe socket", f.state)
			}
		})
	}
}

func TestShareConnectionLimit(t *testing.T) {
	f := newShareFixture(t)
	f.start(t)
	for range shareLimit {
		f.pair(t, "100.70.2.2")
	}
	assertClosed(t, f.ln.connect(t, "100.70.2.2"))
	f.ln.Close()
	f.failedWith(t, "failed")
}
