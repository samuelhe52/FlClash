package main

import "C"

import (
	"runtime"

	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

//export ProbeStart
func ProbeStart(home, profile *C.char) C.int {
	constant.SetHomeDir(C.GoString(home))
	log.SetLevel(log.SILENT)
	cfg, err := executor.ParseWithBytes([]byte(C.GoString(profile)))
	if err != nil {
		return 1
	}
	in := cfg.General.Inbound
	if in.MixedPort == 0 || in.AllowLan || in.Tun.Enable || len(cfg.Listeners) != 0 ||
		in.Port != 0 || in.SocksPort != 0 || in.RedirPort != 0 || in.TProxyPort != 0 {
		return 2
	}
	executor.ApplyConfig(cfg, true)
	if executor.GetGeneral().MixedPort != in.MixedPort {
		executor.Shutdown()
		return 3
	}
	return 0
}

//export ProbeFinish
func ProbeFinish(up, down, heap *C.longlong) {
	u, d := statistic.DefaultManager.Total()
	*up, *down = C.longlong(u), C.longlong(d)

	var memory runtime.MemStats
	runtime.ReadMemStats(&memory)
	*heap = C.longlong(memory.HeapAlloc)
	executor.Shutdown()
}

func main() {}
