package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/ipn/store/mem"
	"tailscale.com/tsnet"
)

type echoes struct {
	benchmark                bool
	accepted, received, sent atomic.Int32
}

func (e *echoes) serve(ln net.Listener) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go e.reply(c)
	}
}

func (e *echoes) reply(c net.Conn) {
	e.accepted.Add(1)
	defer c.Close()
	size, timeout := 24, 5*time.Second
	if e.benchmark {
		size, timeout = 4096, 30*time.Second
	}
	c.SetDeadline(time.Now().Add(timeout))
	block := make([]byte, size)
	for {
		if _, err := io.ReadFull(c, block); err != nil {
			return
		}
		e.received.Add(1)
		if n, err := c.Write(block); err != nil || n != len(block) {
			return
		}
		e.sent.Add(1)
		if !e.benchmark {
			c.Read(block[:1])
			return
		}
	}
}

func run() (success bool) {
	input := bufio.NewReader(os.Stdin)
	var cfg struct {
		PeerAuthKey, ControlURL, LabSubnet, LabService string
		Benchmark                                      bool
	}
	if json.NewDecoder(input).Decode(&cfg) != nil || cfg.PeerAuthKey == "" {
		return false
	}
	var id [6]byte
	rand.Read(id[:])
	var derp, derpError atomic.Bool
	record := func(format string, args ...any) {
		if strings.Contains(format, "derp-%d connected") {
			derp.Store(true)
		}
		if strings.Contains(format, "derp.Recv(") {
			derpError.Store(true)
		}
	}
	s := &tsnet.Server{
		Dir: ".", Hostname: "probe-peer-" + hex.EncodeToString(id[:]),
		Store: new(mem.Store), Ephemeral: true, AuthKey: cfg.PeerAuthKey, ControlURL: cfg.ControlURL,
		Logf: record, UserLogf: record,
	}
	ctx, cancel := context.WithTimeout(context.Background(), 80*time.Second)
	defer cancel()
	defer s.Close()
	status, err := s.Up(ctx)
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		client, err := s.LocalClient()
		if err != nil || client.Logout(ctx) != nil {
			success = false
		}
	}()
	if err != nil || status.Self == nil {
		return false
	}
	v4, v6 := s.TailscaleIPs()
	ln, err := s.Listen("tcp", ":34567")
	if err != nil {
		return false
	}
	defer ln.Close()
	var localReplies, routedReplies echoes
	localReplies.benchmark = cfg.Benchmark
	go localReplies.serve(ln)
	if cfg.LabSubnet != "" {
		prefix, err := netip.ParsePrefix(cfg.LabSubnet)
		if err != nil {
			return false
		}
		service := netip.AddrPortFrom(netip.MustParseAddr(cfg.LabService), 34567)
		// A subnet address lives only until netstack's flow handler returns.
		unregister := s.RegisterFallbackTCPHandler(func(_, dst netip.AddrPort) (func(net.Conn), bool) {
			if dst == service {
				return routedReplies.reply, true
			}
			return nil, true
		})
		defer unregister()
		client, err := s.LocalClient()
		if err != nil {
			return false
		}
		if _, err := client.EditPrefs(ctx, &ipn.MaskedPrefs{
			Prefs:              ipn.Prefs{AdvertiseRoutes: []netip.Prefix{prefix}},
			AdvertiseRoutesSet: true,
		}); err != nil {
			return false
		}
	}
	udp, err := s.ListenPacket("udp4", net.JoinHostPort(v4.String(), "34567"))
	if err != nil {
		return false
	}
	defer udp.Close()
	go func() {
		var b [64]byte
		for {
			n, remote, err := udp.ReadFrom(b[:])
			if err != nil {
				return
			}
			if n == 32 && string(b[:4]) == "FCP1" {
				udp.WriteTo(b[:n], remote)
			}
		}
	}()
	json.NewEncoder(os.Stdout).Encode(map[string]any{
		"peer": strings.TrimSuffix(status.Self.DNSName, "."), "ip": v4.String(),
		"ipv6": v6.String(), "port": 34567, "udpPort": 34567,
	})
	io.Copy(io.Discard, input)
	json.NewEncoder(os.Stdout).Encode(map[string]any{
		"peerDERPConnected": derp.Load(), "peerDERPError": derpError.Load(),
		"peerEchoes": localReplies.sent.Load(), "subnetAccepted": routedReplies.accepted.Load(),
		"subnetReceived": routedReplies.received.Load(), "subnetSent": routedReplies.sent.Load(),
	})
	return true
}

func main() {
	if !run() {
		os.Exit(1)
	}
}
