package main

// #include <stdint.h>
import "C"

import (
	"context"

	"github.com/sagernet/tailscale/ipn"
)

//export flc_login_tailnet
func flc_login_tailnet(hostname, controlURL, authKey *C.char) C.int32_t {
	if hostname == nil || controlURL == nil || authKey == nil {
		return -1
	}
	if !loginTailnet(C.GoString(hostname), C.GoString(controlURL), C.GoString(authKey)) {
		return -1
	}
	return 0
}

func loginNode(hostname, controlURL string) *node {
	nodesMu.Lock()
	defer nodesMu.Unlock()
	if len(nodes) != 1 || hostname == "" {
		return nil
	}
	for _, n := range nodes {
		if n.cfg.Hostname == hostname && n.cfg.ControlURL == controlURL &&
			!n.cfg.Ephemeral && !n.cfg.StateInMemory && n.cfg.AuthKey == "" {
			return n
		}
	}
	return nil
}

func loginTailnet(hostname, controlURL, authKey string) bool {
	n := loginNode(hostname, controlURL)
	if n == nil || authKey == "" || !n.gate.enter() {
		return false
	}
	defer n.gate.leave()
	select {
	case <-n.startDone:
		if !n.started {
			return false
		}
	default:
		return false
	}
	t := n.logins
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.current.Phase != loginReady && t.current.Phase != loginFailed {
		return false
	}
	ctx, cancel := context.WithTimeout(n.ctx, loginTimeout)
	defer cancel()
	lc, err := n.server.LocalClient()
	if err != nil {
		return false
	}
	prefs, err := lc.GetPrefs(ctx)
	if err != nil {
		return false
	}
	status, err := lc.StatusWithoutPeers(ctx)
	if err != nil || status.BackendState != ipn.NeedsLogin.String() || loginNode(hostname, controlURL) != n {
		return false
	}
	opts, _ := n.restartOptions(true, status.AuthURL, prefs)
	opts.AuthKey = authKey
	opts.UpdatePrefs.LoggedOut = false
	if lc.Start(ctx, opts) != nil {
		return false
	}
	// The original link belongs to the discarded control client. Reuse the
	// node's normal login request and timeout, without a second restart.
	t.fetchLocked(false)
	return true
}
