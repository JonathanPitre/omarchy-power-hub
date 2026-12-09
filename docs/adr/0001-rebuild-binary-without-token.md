# Renovate's binary rebuild runs without a write token

Every dependency update changes the committed `bin/power-hub`, and CI fails a PR whose binary is stale. Building the binary runs dependency code (`build.rs`), so no process that builds it may hold a token that can push. Renovate only bumps versions and refreshes `Cargo.lock`, which runs no dependency code. A separate workflow builds the binary with a read-only token. A second job then takes the GitHub App token, commits the two files through the API without running any cargo, and the commit triggers CI.

## ⚖️ Considered Options

- **Renovate `postUpgradeTasks`.** Renovate runs the build itself, in one atomic commit. Rejected because a compromised crate's build script would run beside the App token and could steal it.
- **Rebuild with `GITHUB_TOKEN`.** Rejected because its pushes don't trigger CI, so the rebuilt commit would have no checks and Renovate would never merge it.
- **Stop committing the binary.** Rejected because users install with `omarchy plugin add` and have no Rust tools.
