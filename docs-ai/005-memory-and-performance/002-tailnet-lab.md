# 005.002 — Measure a cold tailnet and a busy one

FlClash PR 9 added a headless iOS Simulator trial. In a pilot with the SwiftUI host the stock process reached 39 MiB and lost its connection during the burst. Concord's 38 MiB intervention applies to the whole process. The implementation choice was to remove the UI from the measurement and keep the shipping limits.

Enroll locally and resume the saved identity in a fresh process. Measure the synchronous engine call separately from four seconds of idle time, which includes asynchronous startup. A passive status read and a loader check precede the first MagicDNS lookup. A discovery ping here would hide any time still needed to make the first lookup succeed.

After checking identity and path, use the same TCP stream for paced and continuous 4 KiB echoes. Verify the bytes, sequence and peer count. A late sender can catch up by bursting and still hit 160 replies. The trial rejects a missed send slot, a final paced reply after four seconds, or a window overrun of 25 ms. Report failed trials separately.

Compare matched direct paths and thermal states. The counters cover the probe and core in one process. They cannot establish battery life or the footprint of a physical packet tunnel.
