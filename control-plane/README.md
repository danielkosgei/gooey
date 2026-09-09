# control-plane

The Gooey control plane: a Gleam/OTP application responsible for
clustering, deploy scheduling, build ingestion, and the control-plane API.
See the [root README](../README.md) for how this fits with the rest of
Gooey.

## Layout

- `src/gooey.gleam` — entry point; boots the top-level supervisor and blocks.
- `src/control_plane/supervisor.gleam` — top-level `one_for_one` supervisor.
- `src/control_plane/clustering.gleam` — distributed Erlang connectivity /
  cluster membership (placeholder).
- `src/control_plane/scheduling.gleam` — deploy scheduler and placement
  engine (placeholder).
- `src/control_plane/build.gleam` — Gleam project ingestion and build
  orchestration (placeholder).
- `src/control_plane/api.gleam` — control-plane API surface (placeholder).

These subsystem modules are currently no-op actors; they exist to give the
supervision tree a stable shape before real behaviour lands.

## Design docs

- [`docs/data-model.md`](docs/data-model.md) — orgs/projects/apps/deploys
  schema (organizations, projects, applications, releases, placements,
  instances, nodes, regions), validated against the hot-upgrade,
  autoscaling, and cross-region-state workflows. Design only — not yet
  implemented.

## Development

```sh
gleam build # Compile the project
gleam run   # Run the project
gleam test  # Run the tests
```
