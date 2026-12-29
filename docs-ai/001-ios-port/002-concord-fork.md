# 001.002 — Maintain a Concord fork

The maintainer chose a fork to change how Rust hands outbound packets to Go. The Go overlay alone cannot replace the per-packet call on the Rust side. The original plan also included deferred startup. The maintainer dropped that part in [005.005](../005-memory-and-performance/005-always-on.md) to keep the upstream lifecycle.

The starting point is the last FlClash pin, `75f4014f`. At fork time upstream `7305c410` had removed recipes and `profile.clearEffect`, both still used by this host. The implementation choice was to keep the compatible base and bring over individual prerequisites. The first was the upstream QuickJS update `681f54bb` required by the dependency gate. JavaScript remains disabled in the iOS core.

Keep both frameworks from the same pin. During updates, check the [overlay and login](../004-tailnet-identity/000-plan.md#changes-to-tailscale) and both [shared TX exports](../005-memory-and-performance/003-shared-tx.md). The maintainer requested an issue in place of an upstream PR and asked to hold it.
