# web

The web UI, in [Gleam](https://gleam.run) compiled to JavaScript, with
[Lustre](https://hexdocs.pm/lustre/). Today it has one view: the **live
supervision tree** of an application running in a VM.

## The supervision-tree view

Pick a VM (those that reported in the last hour, from `GET /observe/vms`),
then one of its applications; the first that is not OTP's own is picked for
you. The page opens a WebSocket to `/observe/vms/:vm/live`, and while it is
open the control plane samples that VM about once a second
([`control-plane/docs/observe-storage.md`](../control-plane/docs/observe-storage.md),
"Watching").

Each snapshot only says what is running now, so the page compares it with the
ones before (`src/web/tree.gleam`):

- **Restarted**: the same child id, under the same supervisor, running as a
  different process. Marked `↻ n`, highlighted for 10 s.
- **Down**: a child that is `restarting`, `undefined` (not running) or `dead`,
  in red with its state.
- A **node restart** (a new `boot_ms`) starts the count over, since every
  process is new and none of them crashed.

Counts are what this page has seen since it started watching; history across
page loads is the stored snapshots' job (`/observe/vms/:vm/snapshots`).

The page is served by the control plane's observe listener: set
`CONTROL_PLANE_WEB_ROOT` to the built `web/dist` and open
<http://127.0.0.1:4600/>. One origin, so the API and the socket need no
cross-origin access (the socket refuses pages from other origins).

## Commands

Needs Gleam 1.18 and Node 22+.

```sh
cd web
npm ci                    # esbuild and Playwright
npm run build             # gleam build + bundle into dist/
npm test                  # unit tests (gleam test, on Node)
gleam format --check src test
npm run e2e               # end-to-end, below
```

## End-to-end test

`e2e/tree.spec.js` checks that a crash or restart on a node is shown within
**2 seconds**. Playwright drives the built UI in headless Chromium, against:

- an **app node**: a real BEAM node running a small supervised application
  (`e2e/erlang/e2e_demo.erl`) and the guest observe agent, as in a tenant's VM;
- the **control plane**'s real `observe/watch` actor and observe listener
  (API, WebSocket, the UI's files) on the real database.

The one stand-in is node-agent, which is Linux-only and reaches a guest
through its VM's tap device: `e2e/erlang/e2e_control_plane.erl` serves its
`/vms/:id/observe/sample` route the way node-agent does (`SAMPLE` to the guest
agent, the batch as JSON), and the control plane reaches it with its
production client.

The cases kill a worker, kill a supervisor (it and its children restart), stop
a child and start it again, and kill one worker five times in a row. Each is
timed from just before the command is sent to the node until the page shows
the outcome (checked every animation frame), and must be under 2 s. Measured
on Windows 11 / OTP 29 (9 events): **965-1013 ms, p50 1002 ms**. That is the
1 s sampling interval plus a sample's round trip. The kills land just after a
sample, which makes these close to the worst case.

`npm run e2e` needs `erl`/`erlc` on `PATH`, the control plane built and its
database migrated (`cd ../control-plane && docker compose up -d && gleam run
-m cigogne all`), and `DATABASE_URL` (default
`postgres://gooey:gooey@localhost:5433/gooey`). First time:
`npx playwright install chromium`. `E2E_VERBOSE=1` shows both nodes' output.
