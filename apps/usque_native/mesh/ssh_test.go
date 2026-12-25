package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

// All streams, including the local sshd, are in memory. Never bind a host
// socket, start a tsnet server, or use an existing profile in these tests.
type meshListener struct {
	in     chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func (ln *meshListener) Accept() (net.Conn, error) {
	select {
	case c := <-ln.in:
		return c, nil
	case <-ln.closed:
		return nil, net.ErrClosed
	}
}
func (ln *meshListener) Addr() net.Addr { return &net.TCPAddr{Port: 22} }
func (ln *meshListener) Close() error {
	ln.once.Do(func() { close(ln.closed) })
	return nil
}

type meshConn struct {
	net.Conn
	addr net.Addr
}

func (c meshConn) RemoteAddr() net.Addr { return c.addr }

func (ln *meshListener) connect(t *testing.T, ip string) net.Conn {
	t.Helper()
	client, peer := net.Pipe()
	t.Cleanup(func() { client.Close(); peer.Close() })
	client.SetDeadline(time.Now().Add(3 * time.Second))
	select {
	case ln.in <- meshConn{peer, &net.TCPAddr{IP: net.ParseIP(ip), Port: 12345}}:
	case <-ln.closed:
		t.Fatal("listener closed")
	case <-time.After(3 * time.Second):
		t.Fatal("no accept")
	}
	return client
}

func testSSHStatus() *ipnstate.Status {
	return &ipnstate.Status{
		BackendState: "Running",
		Self: &ipnstate.PeerStatus{ID: "self", InNetworkMap: true, UserID: 123, PublicKey: key.NewNode().Public(),
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.70.2.1")}},
		CurrentTailnet: &ipnstate.TailnetStatus{StableID: "tailnet"},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): {ID: "peer", InNetworkMap: true, TailscaleIPs: []netip.Addr{
				netip.MustParseAddr("100.70.2.2"), netip.MustParseAddr("fd7a:115c:a1e0::2")}},
			key.NewNode().Public(): {ID: "stale", TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.70.2.3")}},
			key.NewNode().Public(): {ID: "expired", InNetworkMap: true, Expired: true, TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.70.2.4")}},
		},
	}
}

type sshFixture struct {
	*sshBridge
	ln    *meshListener
	st    *ipnstate.Status
	dials atomic.Int32
	local chan net.Conn
}

func newSSHFixture(t *testing.T) *sshFixture {
	f := &sshFixture{
		sshBridge: &sshBridge{state: "off"},
		ln:        &meshListener{in: make(chan net.Conn), closed: make(chan struct{})},
		st:        testSSHStatus(),
		local:     make(chan net.Conn, sshLimit),
	}
	f.listen = func(network, addr string) (net.Listener, error) {
		if network != "tcp" || addr != ":22" {
			t.Errorf("unexpected tsnet listener: %s %s", network, addr)
		}
		return f.ln, nil
	}
	f.status = func(context.Context) (*ipnstate.Status, error) { return f.st, nil }
	f.dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if network != "tcp" || addr != "127.0.0.1:22" {
			t.Errorf("unexpected destination: %s %s", network, addr)
		}
		c, local := net.Pipe()
		t.Cleanup(func() { local.Close() })
		if f.dials.Add(1) == 1 {
			go func() { defer local.Close(); io.WriteString(local, "SSH-2.0-OpenSSH_test\r\n") }()
		} else {
			local.SetDeadline(time.Now().Add(3 * time.Second))
			select {
			case f.local <- local:
			case <-ctx.Done():
				c.Close()
				return nil, ctx.Err()
			}
		}
		return c, nil
	}
	f.observe(f.st)
	t.Cleanup(f.stop)
	return f
}

func (f *sshFixture) expect(t *testing.T, want string) {
	t.Helper()
	select {
	case result := <-f.events:
		f.update(result)
		if f.state != want {
			t.Fatalf("SSH = %q, want %q", f.state, want)
		}
	case <-time.After(4 * time.Second):
		t.Fatalf("no SSH %s reply", want)
	}
}

func (f *sshFixture) pair(t *testing.T, ip string) (net.Conn, net.Conn) {
	t.Helper()
	client := f.ln.connect(t, ip)
	select {
	case local := <-f.local:
		return client, local
	case <-time.After(3 * time.Second):
		t.Fatal("no sshd stream")
		return nil, nil
	}
}

func assertClosed(t *testing.T, c net.Conn) {
	t.Helper()
	if n, err := c.Read(make([]byte, 1)); n != 0 || !errors.Is(err, io.EOF) {
		t.Fatalf("stream still open: n=%d, err=%v", n, err)
	}
}

func transfer(t *testing.T, from, to net.Conn, data string) {
	t.Helper()
	if _, err := io.WriteString(from, data); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, len(data))
	if _, err := io.ReadFull(to, buf); err != nil || string(buf) != data {
		t.Fatalf("read %q: %v", buf, err)
	}
}

func TestSSHForward(t *testing.T) {
	f := newSSHFixture(t)
	for _, cmd := range []string{"ssh", "ssh-on ", "SSH-ON", "ssh-on 192.168.1.3:22", "ssh-on\x00"} {
		if f.command(cmd) || f.events != nil || f.state != "off" {
			t.Fatalf("accepted %q", cmd)
		}
	}
	f.command("ssh-on")
	f.expect(t, "on")
	for range 5 {
		f.observe(f.st)
	}
	if !f.command("ssh-on") || f.dials.Load() != 1 {
		t.Fatal("probed again")
	}
	for _, ip := range []string{"100.70.2.1", "100.70.2.3", "100.70.2.4", "100.70.2.5", "192.168.1.1", "127.0.0.1"} {
		assertClosed(t, f.ln.connect(t, ip))
	}
	if f.dials.Load() != 1 {
		t.Fatal("non-device reached sshd")
	}
	client, local := f.pair(t, "100.70.2.2")
	transfer(t, local, client, "SSH-2.0-OpenSSH_test\r\n")
	transfer(t, client, local, "\x00\x01\xff")
	client6, local6 := f.pair(t, "fd7a:115c:a1e0::2")
	transfer(t, client6, local6, "v6")
	if !f.command("ssh-off") || f.state != "off" || f.events != nil {
		t.Fatal("did not stop")
	}
	for _, c := range []net.Conn{client, local, client6, local6} {
		assertClosed(t, c)
	}
}

func TestSSHIdentityAndBackendStop(t *testing.T) {
	for name, change := range map[string]func(*ipnstate.Status){
		"not running": func(st *ipnstate.Status) { st.BackendState = "Starting" },
		"expired":     func(st *ipnstate.Status) { st.Self.Expired = true },
		"owner":       func(st *ipnstate.Status) { st.Self.UserID++ },
		"device":      func(st *ipnstate.Status) { st.Self.ID = "other" },
		"tailnet":     func(st *ipnstate.Status) { st.CurrentTailnet = &ipnstate.TailnetStatus{StableID: "other"} },
		"node key":    func(st *ipnstate.Status) { st.Self.PublicKey = key.NewNode().Public() },
		"no status":   nil,
	} {
		t.Run(name, func(t *testing.T) {
			f := newSSHFixture(t)
			f.command("ssh-on")
			f.expect(t, "on")
			client, local := f.pair(t, "100.70.2.2")
			st := *f.st
			self := *f.st.Self
			st.Self = &self
			next := &st
			if change != nil {
				change(next)
			} else {
				next = nil
			}
			if !f.observe(next) || f.state != "off" {
				t.Fatal("session not revoked")
			}
			assertClosed(t, client)
			assertClosed(t, local)
			f.observe(f.st)
			if f.events != nil || f.state != "off" {
				t.Fatal("automatically re-enabled")
			}
		})
	}
}

func TestSSHFailures(t *testing.T) {
	for _, tc := range []struct{ name, want string }{
		{"no sshd", "unavailable"}, {"non ssh service", "unavailable"}, {"listen", "failed"}, {"changed before bind", "failed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newSSHFixture(t)
			dial, listen, status := f.dial, f.listen, f.status
			f.listen = func(string, string) (net.Listener, error) {
				if tc.name != "listen" {
					t.Error("opened without a successful check")
				}
				return nil, errors.New("busy")
			}
			switch tc.name {
			case "no sshd":
				f.dial = func(context.Context, string, string) (net.Conn, error) { return nil, net.ErrClosed }
			case "non ssh service":
				f.dial = func(context.Context, string, string) (net.Conn, error) {
					c, other := net.Pipe()
					go func() { defer other.Close(); io.WriteString(other, "HTTP/1.1\r\n") }()
					return c, nil
				}
			case "changed before bind":
				f.status = func(context.Context) (*ipnstate.Status, error) { return testSSHStatus(), nil }
			}
			f.command("ssh-on")
			f.expect(t, tc.want)
			f.observe(f.st)
			if f.state != tc.want || f.events != nil {
				t.Fatal("failure not retained")
			}
			f.dials.Store(0)
			f.dial, f.listen, f.status = dial, listen, status
			f.command("ssh-on")
			f.expect(t, "on")
		})
	}
}

func TestSSHRequiresCurrentIdentity(t *testing.T) {
	f := newSSHFixture(t)
	f.observe(nil)
	if !f.command("ssh-on") || f.state != "failed" || f.events != nil || f.dials.Load() != 0 {
		t.Fatal("accepted enable without a current identity")
	}
	f.observe(f.st)
	if f.state != "failed" || f.events != nil {
		t.Fatal("reconnected without an explicit retry")
	}
	f.command("ssh-on")
	f.expect(t, "on")
}

func TestSSHCancelPendingProbe(t *testing.T) {
	f := newSSHFixture(t)
	started := make(chan struct{})
	c, other := net.Pipe()
	defer other.Close()
	f.dial = func(context.Context, string, string) (net.Conn, error) { close(started); return c, nil }
	f.command("ssh-on")
	<-started
	f.command("ssh-off")
	if f.events != nil || f.state != "off" {
		t.Fatal("probe not canceled")
	}
	assertClosed(t, other)
}

func TestSSHConnectionLimitAndAcceptFailure(t *testing.T) {
	f := newSSHFixture(t)
	f.command("ssh-on")
	f.expect(t, "on")
	var streams []net.Conn
	for range sshLimit {
		client, local := f.pair(t, "100.70.2.2")
		streams = append(streams, client, local)
	}
	assertClosed(t, f.ln.connect(t, "100.70.2.2"))
	if f.dials.Load() != sshLimit+1 {
		t.Fatal("limit exceeded")
	}
	f.ln.Close()
	f.expect(t, "failed")
	for _, c := range streams {
		assertClosed(t, c)
	}
}

func TestSSHSessionSetupFailure(t *testing.T) {
	for _, scenario := range []string{"cancel", "refused", "identity changed"} {
		t.Run(scenario, func(t *testing.T) {
			f := newSSHFixture(t)
			started := make(chan struct{})
			dial, status := f.dial, f.status
			f.status = func(ctx context.Context) (*ipnstate.Status, error) {
				if scenario == "identity changed" && f.dials.Load() == 2 {
					return testSSHStatus(), nil
				}
				return status(ctx)
			}
			f.dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
				if f.dials.Load() < 2 {
					return dial(ctx, network, addr)
				}
				if scenario == "cancel" {
					close(started)
					<-ctx.Done()
					return nil, ctx.Err()
				}
				return nil, net.ErrClosed
			}
			f.command("ssh-on")
			f.expect(t, "on")
			client, local := f.pair(t, "100.70.2.2")
			client2 := f.ln.connect(t, "100.70.2.2")
			switch scenario {
			case "cancel":
				<-started
				f.command("ssh-off")
			case "refused":
				f.expect(t, "unavailable")
			case "identity changed":
				f.expect(t, "failed")
			}
			for _, c := range []net.Conn{client, local, client2} {
				assertClosed(t, c)
			}
		})
	}
}

type readClosedConn struct{ net.Conn }

func (readClosedConn) Read([]byte) (int, error) { return 0, io.EOF }

type halfCloseConn struct {
	net.Conn
	fin chan struct{}
}

func (c halfCloseConn) CloseWrite() error { close(c.fin); return nil }

func TestSSHClientHalfClose(t *testing.T) {
	client, peer := net.Pipe()
	local, server := net.Pipe()
	defer client.Close()
	defer peer.Close()
	defer local.Close()
	defer server.Close()
	fin := make(chan struct{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		meshStream(t.Context(), readClosedConn{peer}, halfCloseConn{local, fin})
	}()
	select {
	case <-fin:
	case <-time.After(3 * time.Second):
		t.Fatal("client FIN not forwarded")
	}
	transfer(t, server, client, "remaining output")
	server.Close()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("session did not exit")
	}
}
