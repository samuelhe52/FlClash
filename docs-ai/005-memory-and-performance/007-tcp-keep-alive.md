# 005.007 — TCP keep-alive defaults and idle traffic

The maintainer chose to enable TCP keep-alive by default on iOS: 300 seconds idle, then 75 seconds between unanswered probes. Previously FlClash forced it off even when the profile requested it. We have no iPhone measurement showing that disabling it saved power.

The iOS recipe leaves `disable-keep-alive`, `keep-alive-idle` and `keep-alive-interval` to the profile. This also keeps desktop settings restored from a backup out of the iOS tunnel. At Concord `c0ab622f`, zero in the composed timing fields means **use the socket defaults**, not disable probing. Both `Sockets::configure_tcp` and `Policy::from_spec` use `KEEP_ALIVE_IDLE` and `KEEP_ALIVE_INTERVAL`. Recheck those constants when updating Concord.

## What woke up

On Apple silicon, macOS 27.3.1, a separate process per setting waited in `poll` on 48 healthy loopback TCP connections. A parent sampled `proc_pid_rusage` and peer `TCP_CONNECTION_INFO` counters over 22 seconds. Only the client enabled keep-alive. No application bytes crossed the sockets during measurement.

| Idle / retry (s) | Packets received by all peers | Packets per connection |
| --- | ---: | ---: |
| Off | 0 | 0 |
| 300 / 75 | 0 | 0 |
| 15 / 30 | 48 | 1 |
| 20 / 5 | 48 | 1 |
| 4 / 1 | 240 | 5 |
| 1 / 2 | 1,056 | 22 |
| 1 / 5 | 1,056 | 22 |

All workers recorded zero extra interrupt and package-idle wakeups and no measurable process CPU time. The kernel handled the probes. The 300/75 trial ended before the first probe; 20/5 and 4/1 shorten both timers by the same factor. Changing only the retry interval from 2 to 5 seconds did not change healthy-peer traffic. Do not estimate healthy traffic as one probe every 75 seconds.

## Physical iPhone over Wi-Fi, 2026-12-29

On an iPhone 16 Pro with iOS 27.3.1, a temporary foreground app loaded the archived release `ConcordCore` framework. It kept 16 TCP connections open through the Core's loopback SOCKS listener to a Mac over Wi-Fi. The outbound used `DIRECT` bound to `en0`. The installed VPN remained running. The measurements cover the probe process, not the VPN extension.

After warm-up, the order was off, 15/30, 300/75, 15/30, off. The short trials lasted 20 seconds each. The 300/75 trial ran for 320 seconds, sampled every 20 seconds. Compare the first 20 seconds of each trial to avoid averaging start-up costs into only the short trials.

| Idle / retry (s) | Process CPU ms per first 20 s | Interrupt wakeups per first 20 s |
| --- | ---: | ---: |
| Off | 11.59, 1.81 | 20, 12 |
| 15 / 30 | 1.86, 1.72 | 13, 12 |
| 300 / 75 | 1.83 | 12 |

The first disabled run was an outlier. These samples cannot establish a CPU advantage for any setting. Over all 320 seconds, 300/75 used 16.11 ms of CPU and recorded 115 interrupt wakeups (0.36/s). All connections survived. The Mac counted two extra incoming packets per socket, but counters alone could not identify what caused them.

**Matched packet capture.** A second 320-second run paired the 16 Concord sockets at 300/75 with four native iPhone sockets per setting below. TCP headers at the Mac showed three zero-payload exchanges on **every** connection, including disabled ones. Two began from the phone side and one from the Mac side, about 76, 229 and 317 seconds into the run. Each burst spanned at most 31 ms across all 36 connections.

| Native idle / retry (s) | Exchanges per socket, including shared bursts | Additional exchanges per socket |
| --- | ---: | ---: |
| Off | 3 | 0 |
| 15 / 30 | 21 | 18 |
| 120 / 75 | 4 | 1 |
| 300 / 15 | 3 | 0 |
| 300 / 75 | 3 | 0 |

All 16 Concord sockets matched the native 300/75 group. All 36 sockets still exchanged data afterward. The shared traffic interrupted the idle period, so the run did **not** establish how often 300/75 probes on an otherwise silent path. It did show why attributing all observed packets to the configured timer overstates its cost here.

## Physical iPhone over LTE, 2026-12-29

Same phone, release framework and foreground setup as Wi-Fi, with `DIRECT` bound to the cellular interface. IPv4 timed out in preflight. All three trials used IPv6 to the same Mac, 16 new connections each, one 340-second trial per setting in the order below. All 48 connections returned data at the end.

| Idle / retry (s) | Median process CPU ms per 20 s | Median interrupt wakeups per 20 s | Idle TCP packets at the Mac, both directions | Bursts |
| --- | ---: | ---: | ---: | ---: |
| Off | 1.149 | 7 | 32 | 1 |
| 15 / 30 | 1.127 | 7 | 701 | 22 |
| 300 / 75 | 1.135 | 7 | 32 | 1 |

A burst ends after a gap of more than two seconds. The Mac initiated the disabled group's only burst. In both enabled groups the phone initiated traffic on every socket. Median time from the last payload to the first probe was 15.14 and 300.14 seconds respectively. Unlike the Wi-Fi test this observed the five-minute timer firing. Equal packet counts for off and 300/75 do not imply identical behavior.

The largest CPU spikes in the off and 15/30 trials coincided with cellular path notifications. In 20-second windows without those notifications, process CPU averaged 0.057, 0.056 and 0.057 ms/s respectively. A single run per setting cannot rank such small differences.

## Open issues

The phone was on USB with the display awake. Power Profiler reported zero modeled networking impact in the interior LTE samples even at 15/30, where the capture showed repeated traffic. It did not report battery drain while charging. Neither the model nor packet bursts measure radio wakeups or energy. A battery comparison needs unplugged, locked runs over several five-minute cycles. Keep the node and Tailscale state fixed and verify connection survival and actual packet times at the remote peer. Neither setup tested an unresponsive peer or measured the locked extension.
