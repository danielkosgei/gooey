# web (placeholder)

The web UI (dashboard for orgs/projects/apps/deploys) doesn't exist yet.
Stack is undecided — likely TypeScript plus a frontend framework, but that
choice hasn't been made.

When it's built, add:

- The chosen framework's build/test/format commands, documented in the root
  [README](../README.md).
- A path-scoped pre-commit hook in [`.pre-commit-config.yaml`](../.pre-commit-config.yaml)
  (e.g. prettier/eslint) so `web/` changes get linted without triggering
  Gleam or Rust checks.
- A CI workflow scoped to `web/**`, matching the pattern in
  `.github/workflows/control-plane.yml`.
