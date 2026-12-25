package main

import (
	"context"
	"io"
	"net"
	"net/netip"
	"slices"
	"sync"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/tsaddr"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

type meshIdentity struct {
	tailnet tailcfg.StableTailnetID
	domain  string
	node    tailcfg.StableNodeID
	user    tailcfg.UserID
	key     key.NodePublic
	ip      netip.Addr
}

func identity(st *ipnstate.Status) meshIdentity {
	if st == nil || st.BackendState != "Running" || st.CurrentTailnet == nil || st.Self == nil {
		return meshIdentity{}
	}
	p := st.Self
	if p.ID == "" || p.PublicKey.IsZero() || p.Expired || !p.InNetworkMap ||
		len(p.TailscaleIPs) == 0 || !tsaddr.IsTailscaleIP(p.TailscaleIPs[0]) {
		return meshIdentity{}
	}
	return meshIdentity{
		tailnet: st.CurrentTailnet.StableID, domain: st.CurrentTailnet.Name,
		node: p.ID, user: p.UserID, key: p.PublicKey, ip: p.TailscaleIPs[0],
	}
}

// Offline peers may be selected. Expired and removed peers are never eligible.
func meshDeviceID(p *ipnstate.PeerStatus) string {
	if p == nil || !p.InNetworkMap || p.Expired || len(p.TailscaleIPs) == 0 || !tsaddr.IsTailscaleIP(p.TailscaleIPs[0]) {
		return ""
	}
	return string(p.ID)
}

// tsnet applies the tailnet TCP ACL. Additionally require the exact IP of
// a current device, never a subnet advertised by a router or a stale peer.
func meshPeer(st *ipnstate.Status, remote net.Addr) *ipnstate.PeerStatus {
	addr, ok := remote.(*net.TCPAddr)
	if !ok {
		return nil
	}
	ip := addr.AddrPort().Addr().Unmap()
	if !tsaddr.IsTailscaleIP(ip) || slices.Contains(st.Self.TailscaleIPs, ip) {
		return nil
	}
	for _, p := range st.Peer {
		if meshDeviceID(p) != "" && p.ID != st.Self.ID && slices.Contains(p.TailscaleIPs, ip) {
			return p
		}
	}
	return nil
}

// Each listener owns its own bounded set of streams. Closing the session
// cancels the accept loop and all copies, including pending handshakes.
func serveInbound(parent context.Context, ln net.Listener, limit int, forward func(context.Context, net.Conn) error) error {
	defer ln.Close()
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	defer context.AfterFunc(ctx, func() { ln.Close() })()

	slots := make(chan struct{}, limit)
	var sessions sync.WaitGroup
	for {
		client, err := ln.Accept()
		if err != nil {
			cancel(err)
			break
		}
		select {
		case slots <- struct{}{}:
			sessions.Go(func() {
				defer func() { <-slots }()
				defer client.Close()
				if err := forward(ctx, client); err != nil {
					cancel(err)
				}
			})
		default:
			client.Close()
		}
	}
	sessions.Wait()
	return context.Cause(ctx)
}

// A clean TCP FIN in one direction must not truncate the remaining output
// in the other direction. Errors and revocation always interrupt both copies.
func meshStream(ctx context.Context, client, local net.Conn) {
	closeBoth := func() {
		client.Close()
		local.Close()
	}
	defer context.AfterFunc(ctx, closeBoth)()
	pump := func(dst, src net.Conn) {
		if _, err := io.Copy(dst, src); err == nil {
			if w, ok := dst.(interface{ CloseWrite() error }); ok && w.CloseWrite() == nil {
				return
			}
		}
		closeBoth()
	}
	var upload sync.WaitGroup
	upload.Go(func() { pump(local, client) })
	pump(client, local)
	upload.Wait()
}
