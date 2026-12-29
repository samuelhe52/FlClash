# 004.002 — Exclude standalone process rules at runtime

The maintainer chose an iOS-only runtime override. The packet tunnel has no source app identity, yet the dashboard kept warning about rules the user needed on other devices. In Concord `9c4c772f`, a missing process also leaves an empty name and path, which some regular expressions can match.

Keep the import notice and the saved rules. Before adding the tailnet and extension rules, `iosSourcePatch` removes standalone `PROCESS-NAME`, `PROCESS-PATH` (including regex and wildcard variants) and `UID` entries from the top-level `rules` list. It shares the [DNS inspection](../003-dns-and-routes/002-proxy-dns.md). Each deletion checks the original text at that index because a subscription can refresh before Concord reads it. Deleting from the end keeps earlier indices stable. A changed entry survives until the next composition with a fresh inspection.

The same exclusion applies to manually added rules. Do not drop a compound rule because one predicate needs a process: its other predicates can still decide a route. Sub-rules and rule providers are not rewritten. The dashboard still reports standalone process rules if any actually reach the active table, including from an older offline configuration.
