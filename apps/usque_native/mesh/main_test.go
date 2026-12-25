package main

import (
	"net/netip"
	"testing"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

func TestStates(t *testing.T) {
	st := &ipnstate.Status{BackendState: "NeedsLogin"}
	for _, state := range []string{"NeedsLogin", "NeedsMachineAuth", "Stopped", "Running"} {
		st.BackendState = state
		e, r := snapshot(st)
		if e.State != state || len(e.Peers) != 0 || len(r) != 0 || e.URL != "" {
			t.Fatal(state)
		}
	}
	st.BackendState = "NeedsLogin"
	st.AuthURL = "authorization-pending"
	e, _ := snapshot(st)
	if e.URL == "" {
		t.Fatal("authorization not reported")
	}
	st.BackendState = "Running"
	ip := netip.MustParseAddr("100.70.2.1")
	st.CurrentTailnet = &ipnstate.TailnetStatus{MagicDNSEnabled: true, MagicDNSSuffix: "tail.ts.net"}
	st.Peer = map[key.NodePublic]*ipnstate.PeerStatus{{}: {HostName: "storage", DNSName: "NAS.tail.ts.net.", TailscaleIPs: []netip.Addr{ip}}}
	e, r := snapshot(st)
	if e.URL != "" || len(e.Peers) != 1 || e.Peers[0].Online || r["nas.tail.ts.net"] != ip || r["nas"] != ip || r[ip.String()] != ip || len(r) != 3 {
		t.Fatal("offline peer or exact routes")
	}
	st.CurrentTailnet.MagicDNSEnabled = false
	_, r = snapshot(st)
	if len(r) != 1 {
		t.Fatal("disabled DNS")
	}
}
func TestProbe(t *testing.T) {
	if probe("", nil).Path != "" {
		t.Fatal("unknown")
	}
	p := &ipnstate.PingResult{Endpoint: "endpoint", LatencySeconds: 0.012}
	if e := probe("", p); e.Path != "direct" || e.MS != 12 {
		t.Fatal("direct")
	}
	p.Endpoint = ""
	p.DERPRegionID = 1
	p.DERPRegionCode = "hkg"
	if e := probe("", p); e.Path != "relay" || e.Region != "hkg" {
		t.Fatal("relay")
	}
	p.Err = "timeout"
	if probe("", p).MS != 0 {
		t.Fatal("stale latency")
	}
}
