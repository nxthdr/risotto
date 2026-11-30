# CLAUDE.md

Guidance for Claude Code in this repository.

## Releasing

Releases publish the `risotto` and `risotto-lib` crates on crates.io and the `ghcr.io/nxthdr/risotto:X.Y.Z` image from a version tag, following the [nxthdr release process](https://github.com/nxthdr/.github#crate-releases). Nobody keeps a crates.io token: CI publishes with Trusted Publishing.

1. On a clean, up-to-date and green `main`, run `cargo release X.Y.Z --execute` (without `--execute` it is a dry run). [`cargo-release`](https://github.com/crate-ci/cargo-release) bumps the version, commits `chore: Release`, tags `vX.Y.Z` and pushes `main` and the tag. `release.toml` sets `publish = false`. `main` requires pull requests, but org admins bypass the ruleset, so the release commit lands on `main` directly.
2. The tag's CI (`cicd.yml`) runs the checks, then the `crate` job ([`crate.yml`](https://github.com/nxthdr/.github/blob/main/.github/workflows/crate.yml)) checks the tag against the version, publishes to crates.io and creates the GitHub Release with generated notes.
3. Check that the `crate` job is green and that crates.io shows the new version.

Gotchas:
- crates.io is publish-once: a version can be yanked, never replaced. A failed publish needs a new version.
- The trusted publisher of `risotto`, `risotto-lib` on crates.io is: GitHub, owner `nxthdr`, repository `risotto`, workflow `cicd.yml` (the calling workflow, not `crate.yml`).
