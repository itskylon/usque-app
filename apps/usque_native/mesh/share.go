package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

const (
	shareLimit    = 64
	shareMaxPeers = 128
)

type shareUsage struct{ Upload, Download uint64 }

type sharePeer struct {
	node             key.NodePublic
	user             tailcfg.UserID
	addrs            []netip.Addr
	upload, download atomic.Uint64
}

// The UI selects stable IDs, never IPs or host names. Pin the corresponding
// membership for this session so IP reuse cannot inherit a previous grant.
type shareSession struct {
	owner   meshIdentity
	version string
	allowed map[string]*sharePeer
	socket  os.FileInfo
}

type shareBridge struct {
	listen  func(string, string) (net.Listener, error) // tsnet.Server.Listen only
	status  func(context.Context) (*ipnstate.Status, error)
	socket  string // provided privately by the app, never by a peer
	current *ipnstate.Status
	session *shareSession
	state   string
	done    <-chan error
	cancel  context.CancelFunc
}

var errShareUnavailable = errors.New("WARP sharing socket unavailable")

func shareSocket(path string) os.FileInfo {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return nil
	}
	private := func(info os.FileInfo) bool {
		stat, ok := info.Sys().(*syscall.Stat_t)
		return ok && int(stat.Uid) == os.Geteuid()
	}
	dir, err := os.Lstat(filepath.Dir(path))
	if err != nil || !dir.IsDir() || dir.Mode().Perm()&0077 != 0 || !private(dir) {
		return nil
	}
	sock, err := os.Lstat(path)
	if err != nil || sock.Mode()&os.ModeSocket == 0 || !private(sock) {
		return nil
	}
	return sock
}

func validShareVersion(v string) bool {
	if len(v) != 36 || v[8] != '-' || v[13] != '-' || v[18] != '-' || v[23] != '-' {
		return false
	}
	data, err := hex.DecodeString(strings.ReplaceAll(v, "-", ""))
	return err == nil && len(data) == 16
}

func newShareSession(st *ipnstate.Status, command string) *shareSession {
	var request struct {
		IDs     []string
		Version string
	}
	owner := identity(st)
	if owner == (meshIdentity{}) || json.Unmarshal([]byte(command), &request) != nil ||
		!validShareVersion(request.Version) || len(request.IDs) == 0 || len(request.IDs) > shareMaxPeers {
		return nil
	}
	allowed := make(map[string]*sharePeer, len(request.IDs))
	for _, id := range request.IDs {
		if id == "" || id == string(owner.node) {
			return nil
		}
		allowed[id] = nil
	}
	if len(allowed) != len(request.IDs) {
		return nil
	}
	for node, p := range st.Peer {
		id := meshDeviceID(p)
		if previous, wanted := allowed[id]; wanted {
			if previous != nil || node.IsZero() {
				return nil
			}
			allowed[id] = &sharePeer{node: node, user: p.UserID, addrs: slices.Clone(p.TailscaleIPs)}
		}
	}
	for _, p := range allowed {
		if p == nil {
			return nil
		}
	}
	return &shareSession{owner: owner, version: request.Version, allowed: allowed}
}

func (s *shareSession) valid(st *ipnstate.Status) bool {
	if identity(st) != s.owner {
		return false
	}
	for id, grant := range s.allowed {
		p := st.Peer[grant.node]
		if meshDeviceID(p) != id || p.UserID != grant.user || !slices.Equal(p.TailscaleIPs, grant.addrs) {
			return false
		}
	}
	return true
}

func (b *shareBridge) usage() map[string]shareUsage {
	out := map[string]shareUsage{}
	if b.session != nil {
		for id, p := range b.session.allowed {
			out[id] = shareUsage{Upload: p.upload.Load(), Download: p.download.Load()}
		}
	}
	return out
}

// Only the stdio loop changes grants. Revocation waits for every listener,
// pending connection and in-flight stream to close before acknowledging it.
func (b *shareBridge) stop() {
	if b.cancel != nil {
		b.cancel()
		<-b.done
		b.cancel, b.done, b.session = nil, nil, nil
	}
	b.state = "off"
}

func (b *shareBridge) failed(err error) {
	b.stop()
	b.state = "failed"
	if errors.Is(err, errShareUnavailable) {
		b.state = "unavailable"
	}
}

func (b *shareBridge) observe(st *ipnstate.Status) bool {
	b.current = st
	if b.session == nil {
		return false
	}
	if !b.session.valid(st) {
		b.stop()
		return true
	}
	if !os.SameFile(b.session.socket, shareSocket(b.socket)) {
		b.failed(errShareUnavailable)
		return true
	}
	return false
}

func (b *shareBridge) command(command string) bool {
	if command == "share-off" {
		b.stop()
		return true
	}
	raw, ok := strings.CutPrefix(command, "share-on ")
	if !ok {
		return false
	}
	b.stop()
	session := newShareSession(b.current, raw)
	if session == nil {
		b.state = "failed"
		return true
	}
	session.socket = shareSocket(b.socket)
	if session.socket == nil {
		b.state = "unavailable"
		return true
	}
	ln, err := b.listen("tcp", ":1091")
	if err != nil {
		b.state = "failed"
		return true
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	b.cancel, b.done, b.session, b.state = cancel, done, session, "on"
	go func() {
		defer close(done)
		done <- serveInbound(ctx, ln, shareLimit, func(ctx context.Context, client net.Conn) error {
			return b.forward(ctx, session, client)
		})
	}()
	return true
}

func (b *shareBridge) forward(ctx context.Context, session *shareSession, client net.Conn) error {
	setup, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	st, err := b.status(setup)
	if err != nil || !session.valid(st) {
		return errors.New("mesh membership changed")
	}
	p := meshPeer(st, client.RemoteAddr())
	grant := session.allowed[meshDeviceID(p)]
	if grant == nil || st.Peer[grant.node] != p {
		return nil
	}
	if !os.SameFile(session.socket, shareSocket(b.socket)) {
		return errShareUnavailable
	}
	// No TCP fallback. Only the Rust engine parses HTTP, resolves a company
	// destination and dials WARP. The private preamble never goes to the peer.
	local, err := (&net.Dialer{}).DialContext(setup, "unix", b.socket)
	if err != nil {
		return errShareUnavailable
	}
	defer local.Close()
	defer context.AfterFunc(ctx, func() { local.Close() })()
	deadline, _ := setup.Deadline()
	if local.SetWriteDeadline(deadline) != nil {
		return errShareUnavailable
	}
	if n, err := io.WriteString(local, session.version+"\n"); err != nil || n != 37 || local.SetWriteDeadline(time.Time{}) != nil {
		return errShareUnavailable
	}
	cancel()
	meshStream(ctx, meteredClient{client, grant}, local)
	return nil
}

// Do not expose CloseWrite here. A client FIN can still drain the response,
// but a closed engine (denial or revocation) must release both directions.
type meteredClient struct {
	net.Conn
	grant *sharePeer
}

func (c meteredClient) Read(data []byte) (int, error) {
	n, err := c.Conn.Read(data)
	c.grant.upload.Add(uint64(n))
	return n, err
}

func (c meteredClient) Write(data []byte) (int, error) {
	n, err := c.Conn.Write(data)
	c.grant.download.Add(uint64(n))
	return n, err
}
