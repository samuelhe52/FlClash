# docs-ai rules for this fork

These add this fork's specifics to the `docs-ai` skill.

- **Scope.** Record only the iOS adaptation and its deviations from upstream FlClash and Concord. Inherited behavior belongs to upstream and its `.agents/` files, even where those are wrong.
- **Name the decider.** Say whether a choice was the maintainer's, an implementation choice, inherited from upstream, or adapted from a reference app. "Did we decide this, or did upstream?" should be answerable from the record.
- **Name the platform behind the evidence.** Say Simulator, macOS or physical iPhone. A Simulator result never establishes routing, memory, power or background behavior on a device.
- **Pin outside facts to a revision.** Upstream FlClash, Concord, Tailscale and the reference apps change without notice, and the `concord` submodule moves with every upstream merge.
- **This repository is public.** Never record session IDs, personal paths, subscription contents, server or tailnet names and addresses, signing teams or bundle IDs. Describe the shape of a profile, not its values.
- **Don't cite ignored paths.** `docs/`, `dist/` and `build/` are not tracked. Write the observed result into the record.
- **Commands stay in `.agents/commands.md`.** Records hold the reasons.
