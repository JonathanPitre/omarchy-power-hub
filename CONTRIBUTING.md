# Contributing

This guide covers the development loop, the committed binary, and how dependency updates land.

## 🛠️ Development loop

The QML side needs no build step. The Rust backend builds with [rustup](https://rustup.rs), which reads the pinned toolchain from `rust-toolchain.toml`. Run the same checks as CI before you push:

```sh
rustup toolchain install
cargo test --locked --features fixture-root
cargo clippy --locked --all-targets --features fixture-root -- -D warnings
scripts/build-binary.sh --check
```

## 🧩 Panel sections

Build every panel section with `Section.qml`, so it collapses and the panel remembers it. Give it a `key` no other section uses, the `tab` it belongs to (see `TABS` in `Model.js`), a `title`, and `help` for an ⓘ tooltip. Put header controls in `trailing`. Hide it with `shown`, never `visible`, which the tab controls. Set `defaultOpen: false` for a section that should start folded. `tests/source.rs` fails if a panel file draws a section header any other way.

## 📦 The committed binary

Users install without Rust tools, so `bin/power-hub` and `bin/power-hub.sha256` are committed. After any change under `src/`, to `Cargo.toml`, `Cargo.lock` or `rust-toolchain.toml`, rebuild both and commit them with the change:

```sh
scripts/build-binary.sh
```

The build is reproducible. CI rebuilds from scratch and fails if the committed binary differs.

## 🔄 Dependency updates

[Renovate](https://docs.renovatebot.com) keeps Cargo crates, `Cargo.lock`, the Rust toolchain and GitHub Actions current. The rules live in `renovate.json`.

- Minor, patch and digest updates go into one group on Monday mornings (Toronto time) and merge once CI passes.
- Major updates get their own PR and wait for review.
- Security fixes from OSV (Open Source Vulnerabilities) skip the schedule and appear on the next run, within 6 hours.
- Every update waits 3 days after its release.
- The Dependency Dashboard issue lists pending updates. Tick one there to open it now.

After Renovate pushes an update, the `Rebuild binary` workflow builds `bin/power-hub` and commits it to the same branch. Don't push to `renovate/*` branches yourself, or Renovate stops rebasing them. [ADR 0001](docs/adr/0001-rebuild-binary-without-token.md) explains why the rebuild is a separate workflow. Dependency PRs don't bump the version or touch `CHANGELOG.md`; the next release covers them.

To run Renovate now, start the `Renovate` workflow from the Actions tab:

```sh
gh workflow run renovate.yml
```

### 🔑 GitHub App setup

Renovate and the rebuild commit authenticate with a GitHub App used only by this repo, so a leaked key reaches nothing else.

1. Create a GitHub App with no webhook and these repository permissions:
   - Read and write: contents, pull requests, issues, workflows, commit statuses.
   - Read: checks, Dependabot alerts.
2. Install it on this repository only.
3. Store its client ID as the `RENOVATE_APP_CLIENT_ID` Actions variable and its private key as the `RENOVATE_APP_PRIVATE_KEY` Actions secret.
4. Keep Dependabot alerts on and Dependabot updates off.
