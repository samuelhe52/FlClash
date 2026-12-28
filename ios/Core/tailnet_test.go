//go:build ctstest

package main

import (
	"net/netip"
	"slices"
	"testing"

	"github.com/sagernet/tailscale/health"
	"github.com/sagernet/tailscale/net/dns"
	"github.com/sagernet/tailscale/net/netmon"
	"github.com/sagernet/tailscale/net/tsdial"
	"github.com/sagernet/tailscale/types/dnstype"
	"github.com/sagernet/tailscale/types/logger"
	"github.com/sagernet/tailscale/util/dnsname"
	"github.com/sagernet/tailscale/util/eventbus"
	"golang.org/x/net/dns/dnsmessage"
)

func TestFlClashTransientLogin(t *testing.T) {
	const key = "tskey-test-transient"
	control := startFakeControl(t, key)
	url := control.server.URL
	n := newKeyedNode(t, control)
	n.start("")
	n.waitLogin(loginReady)
	if loginTailnet("other", url, key) || loginTailnet("test", "", key) || loginTailnet("test", url, "") {
		t.Fatal("accepted mismatched node, control server or empty key")
	}
	if !loginTailnet("test", url, key) {
		t.Fatal("refused key on the expected signed-out node")
	}
	n.waitIn()
	if loginTailnet("test", url, key) {
		t.Fatal("replaced a signed-in node")
	}
	n.request(1, "logout")
	n.waitLogin(loginReady)
	n.stop()
	n.start("")
	n.waitLogin(loginReady)
	sent := control.keysSent()
	if first := slices.Index(sent, key); first < 0 || slices.Contains(sent[first+1:], key) {
		t.Fatal("expected one registration with the transient key")
	}
}

func TestFlClashReplacesRejectedKeyAndKeepsIdentity(t *testing.T) {
	const key = "tskey-accepted"
	control := startFakeControl(t, key)
	n := newKeyedNode(t, control)
	n.start("")
	n.waitLogin(loginReady)
	if !loginTailnet("test", control.server.URL, "tskey-rejected") {
		t.Fatal("first key was not submitted")
	}
	n.waitLogin(loginFailed)
	if !loginTailnet("test", control.server.URL, key) {
		t.Fatal("replacement key was not submitted")
	}
	n.waitIn()
	identity := control.nodeKey()
	n.stop()

	control.mu.Lock()
	control.accepts = append(control.accepts, "")
	control.mu.Unlock()
	n.start("")
	n.wantKey("")
	n.waitIn()
	if control.nodeKey() != identity {
		t.Fatal("starting without the key replaced the saved node")
	}
}

func TestFlClashRejectsEphemeralLogin(t *testing.T) {
	control := startFakeControl(t)
	n := newKeyedNode(t, control)
	n.inMemory = true
	n.start("")
	n.waitLogin(loginReady)
	if loginTailnet("test", control.server.URL, "tskey-ephemeral") {
		t.Fatal("accepted a key on an ephemeral node")
	}
}

func TestFlClashIOSMagicDNS(t *testing.T) {
	bus := eventbus.New()
	t.Cleanup(bus.Close)
	os, err := dns.NewNoopManager()
	if err != nil {
		t.Fatal(err)
	}
	dialer := tsdial.NewDialer(netmon.NewStatic())
	m := dns.NewManager(logger.Discard, os, health.NewTracker(bus), dialer, nil, nil, "ios", bus)
	t.Cleanup(func() { m.Down() })
	split, asked := nameserver(t, [4]byte{10, 1, 0, 9})
	cfg := dns.Config{
		AcceptDNS: true,
		Routes: map[dnsname.FQDN][]*dnstype.Resolver{
			"tail.example.": nil,
			"corp.example.": {{Addr: split}},
		},
		Hosts: map[dnsname.FQDN][]netip.Addr{"phone.tail.example.": {netip.MustParseAddr("100.64.0.2")}},
	}
	if err := m.Set(cfg); err != nil {
		t.Fatal(err)
	}
	for host, want := range map[string][4]byte{"phone.tail.example.": {100, 64, 0, 2}, "db.corp.example.": {10, 1, 0, 9}} {
		raw, err := askResolver(t.Context(), m.QueryTailnet, question(t, host, dnsmessage.TypeA))
		if err != nil {
			t.Fatal(err)
		}
		var answer dnsmessage.Message
		if err := answer.Unpack(raw); err != nil || len(answer.Answers) != 1 || answer.Answers[0].Body.(*dnsmessage.AResource).A != want {
			t.Fatalf("%s: %v (%v)", host, answer, err)
		}
	}
	if asked.Load() != 1 {
		t.Fatal("MagicDNS lookup escaped to the split resolver")
	}
}
