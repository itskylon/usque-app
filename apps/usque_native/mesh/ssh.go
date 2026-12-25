package main

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"strings"
	"time"

	"tailscale.com/ipn/ipnstate"
)

const (
	sshTarget  = "127.0.0.1:22"
	sshTimeout = 3 * time.Second
	sshLimit   = 16
)

// Only the stdio loop changes the session. The worker receives a copy of
// the identity the user authorized and cannot re-enable itself on reconnect.
type sshBridge struct {
	listen func(string, string) (net.Listener, error) // tsnet.Server.Listen only
	dial   func(context.Context, string, string) (net.Conn, error)
	status func(context.Context) (*ipnstate.Status, error)

	owner  meshIdentity
	state  string
	cancel context.CancelFunc
	events <-chan string
}

func (b *sshBridge) stop() {
	if b.cancel != nil {
		b.cancel()
		// Wait for the listener and both ends of every stream to close.
		for range b.events {
		}
		b.cancel, b.events = nil, nil
	}
	b.state = "off"
}

func (b *sshBridge) observe(st *ipnstate.Status) bool {
	id := identity(st)
	if id == b.owner {
		return false
	}
	b.owner = id
	if b.cancel == nil {
		// Preserve the last error until an explicit retry or switch-off.
		return false
	}
	b.stop()
	return true
}

// command reports whether to send an immediate SSH reply. Startup reports
// asynchronously so ssh-off, logout and EOF can interrupt a pending probe.
func (b *sshBridge) command(cmd string) bool {
	switch cmd {
	case "ssh-off":
		b.stop()
		return true
	case "ssh-on":
		if b.cancel != nil {
			return b.state == "on"
		}
		if b.owner == (meshIdentity{}) {
			b.state = "failed"
			return true
		}
		ctx, cancel := context.WithCancel(context.Background())
		events := make(chan string)
		b.cancel, b.events = cancel, events
		go func(id meshIdentity) {
			defer close(events)
			events <- b.serve(ctx, id, events)
		}(b.owner)
	}
	return false
}

func (b *sshBridge) update(state string) {
	if state != "on" {
		b.stop()
	}
	b.state = state
}

func (b *sshBridge) probe(ctx context.Context) bool {
	ctx, cancel := context.WithTimeout(ctx, sshTimeout)
	defer cancel()
	c, err := b.dial(ctx, "tcp", sshTarget)
	if err != nil {
		return false
	}
	defer c.Close()
	defer context.AfterFunc(ctx, func() { c.Close() })()
	// A listening port alone does not establish that Remote Login is available.
	line, err := bufio.NewReader(io.LimitReader(c, 255)).ReadString('\n')
	return err == nil && (strings.HasPrefix(line, "SSH-2.0-") || strings.HasPrefix(line, "SSH-1.99-"))
}

var errNoSSHD = errors.New("local sshd unavailable")

func (b *sshBridge) serve(parent context.Context, id meshIdentity, events chan<- string) string {
	if !b.probe(parent) {
		return "unavailable"
	}
	check, finish := context.WithTimeout(parent, sshTimeout)
	st, err := b.status(check)
	finish()
	if err != nil || identity(st) != id || parent.Err() != nil {
		return "failed"
	}
	ln, err := b.listen("tcp", ":22")
	if err != nil {
		return "failed"
	}
	events <- "on"
	err = serveInbound(parent, ln, sshLimit, func(ctx context.Context, client net.Conn) error {
		return b.forward(ctx, id, client)
	})
	if errors.Is(err, errNoSSHD) {
		return "unavailable"
	}
	return "failed"
}

func (b *sshBridge) forward(ctx context.Context, id meshIdentity, client net.Conn) error {
	setup, cancel := context.WithTimeout(ctx, sshTimeout)
	defer cancel()
	st, err := b.status(setup)
	if err != nil || identity(st) != id {
		return errors.New("mesh identity unavailable")
	}
	if meshPeer(st, client.RemoteAddr()) == nil {
		return nil
	}
	local, err := b.dial(setup, "tcp", sshTarget)
	if err != nil {
		return errNoSSHD
	}
	defer local.Close()
	cancel()
	meshStream(ctx, client, local)
	return nil
}
