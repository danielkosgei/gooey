//// The live supervision tree: pick a VM, then an application in it, and see
//// its tree as the control plane samples it - about once a second while this
//// page watches (control-plane docs/observe-storage.md, "Watching"). A child
//// that crashed and was restarted, or is down, is marked as such.
////
//// Data: `GET /observe/vms` for the VMs to pick from, and a WebSocket to
//// `/observe/vms/:vm/live` for the selected one. The page is served by the
//// control plane's observe listener, so both are on its own origin.

import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import lustre
import lustre/attribute.{attribute, class}
import lustre/effect.{type Effect}
import lustre/element.{type Element, text}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import web/tree.{type History, type Node, type Snapshot}

pub fn main() -> Nil {
  let app = lustre.application(init, update, view)
  let assert Ok(_) = lustre.start(app, "#app", Nil)
  Nil
}

// ---------------------------------------------------------------- model

pub type Socket

pub type Fleet {
  Loading
  Loaded(List(VmRow))
  FleetFailed(String)
}

pub type VmRow {
  VmRow(vm_id: String, taken_at_ms: Int)
}

pub type Connection {
  NotWatching
  Connecting
  Open
  /// Closed; trying again in a moment.
  Lost
}

pub type Shown {
  Shown(
    snapshot: Snapshot,
    source: String,
    interval_ms: Option(Int),
    received_at_ms: Int,
  )
}

pub type Model {
  Model(
    fleet: Fleet,
    vm: Option(String),
    app: Option(String),
    /// Tells this VM's socket from one opened for an earlier selection.
    generation: Int,
    socket: Option(Socket),
    connection: Connection,
    shown: Option(Shown),
    history: History,
    /// The last error frame, until the next snapshot.
    error: Option(String),
    now_ms: Int,
  )
}

pub type Msg {
  FleetLoaded(Result(List(VmRow), String))
  RefreshFleet
  PickVm(String)
  PickApp(String)
  SocketOpened(generation: Int, socket: Socket)
  SocketText(generation: Int, text: String)
  SocketClosed(generation: Int, code: Int)
  Reconnect(generation: Int)
}

const fleet_refresh_ms = 15_000

const reconnect_ms = 1000

/// How long a restart or a child going down stays highlighted.
const recent_ms = 10_000

fn init(_flags: Nil) -> #(Model, Effect(Msg)) {
  #(
    Model(
      fleet: Loading,
      vm: None,
      app: None,
      generation: 0,
      socket: None,
      connection: NotWatching,
      shown: None,
      history: tree.empty_history(),
      error: None,
      now_ms: now_ms(),
    ),
    effect.batch([load_fleet(), after(fleet_refresh_ms, RefreshFleet)]),
  )
}

// --------------------------------------------------------------- update

pub fn update(model: Model, msg: Msg) -> #(Model, Effect(Msg)) {
  case msg {
    FleetLoaded(Ok(vms)) -> #(Model(..model, fleet: Loaded(vms)), effect.none())
    FleetLoaded(Error(reason)) ->
      case model.fleet {
        // Keep the list already shown; it is only a refresh that failed.
        Loaded(_) -> #(model, effect.none())
        _ -> #(Model(..model, fleet: FleetFailed(reason)), effect.none())
      }
    RefreshFleet -> #(
      model,
      effect.batch([load_fleet(), after(fleet_refresh_ms, RefreshFleet)]),
    )
    PickVm(vm_id) ->
      case model.vm == Some(vm_id) {
        True -> #(model, effect.none())
        False -> {
          let generation = model.generation + 1
          #(
            Model(
              ..model,
              vm: Some(vm_id),
              app: None,
              generation:,
              socket: None,
              connection: Connecting,
              shown: None,
              history: tree.empty_history(),
              error: None,
            ),
            effect.batch([close(model.socket), connect(vm_id, generation)]),
          )
        }
      }
    PickApp(app) -> #(Model(..model, app: Some(app)), effect.none())
    SocketOpened(generation, socket) ->
      case generation == model.generation {
        True -> #(
          Model(..model, socket: Some(socket), connection: Open),
          effect.none(),
        )
        False -> #(model, close(Some(socket)))
      }
    SocketText(generation, text) ->
      case generation == model.generation {
        True -> #(received(model, text, now_ms()), effect.none())
        False -> #(model, effect.none())
      }
    SocketClosed(generation, _code) ->
      case generation == model.generation, model.vm {
        True, Some(_) -> #(
          Model(..model, socket: None, connection: Lost),
          after(reconnect_ms, Reconnect(generation)),
        )
        _, _ -> #(model, effect.none())
      }
    Reconnect(generation) ->
      case generation == model.generation, model.vm {
        True, Some(vm_id) -> #(
          Model(..model, connection: Connecting),
          connect(vm_id, generation),
        )
        _, _ -> #(model, effect.none())
      }
  }
}

/// A frame from the socket, received at `now`.
pub fn received(model: Model, text: String, now: Int) -> Model {
  case tree.decode_frame(text) {
    Error(reason) -> Model(..model, error: Some(reason), now_ms: now)
    Ok(tree.ErrorFrame(error:, ..)) ->
      Model(..model, error: Some(error), now_ms: now)
    Ok(tree.SnapshotFrame(source:, interval_ms:, snapshot:, ..)) ->
      case is_older(model.shown, snapshot) {
        // A stored snapshot that lost the race with a live one.
        True -> model
        False -> {
          let history = tree.observe(model.history, snapshot, now)
          Model(
            ..model,
            shown: Some(Shown(
              snapshot:,
              source:,
              interval_ms:,
              received_at_ms: now,
            )),
            history:,
            error: None,
            app: case model.app {
              Some(_) -> model.app
              None -> default_app(snapshot)
            },
            now_ms: now,
          )
        }
      }
  }
}

fn is_older(shown: Option(Shown), snapshot: Snapshot) -> Bool {
  case shown {
    Some(Shown(snapshot: current, ..)) ->
      current.boot_ms == snapshot.boot_ms && snapshot.seq < current.seq
    None -> False
  }
}

/// The applications OTP itself starts: not what someone opening this view
/// is looking for first.
const otp_apps = [
  "kernel", "stdlib", "sasl", "compiler", "crypto", "public_key", "asn1", "ssl",
  "inets", "logger", "runtime_tools", "os_mon", "mnesia", "syntax_tools",
  "tools", "xmerl", "observer", "eunit", "elixir", "gleam_stdlib",
]

pub fn default_app(snapshot: Snapshot) -> Option(String) {
  let supervised = list.filter(snapshot.apps, fn(app) { app.root != None })
  case
    list.find(supervised, fn(app) { !list.contains(otp_apps, app.name) }),
    supervised
  {
    Ok(app), _ -> Some(app.name)
    Error(Nil), [app, ..] -> Some(app.name)
    Error(Nil), [] -> None
  }
}

// -------------------------------------------------------------- effects

fn load_fleet() -> Effect(Msg) {
  effect.from(fn(dispatch) {
    get_text(
      "/observe/vms?window_ms=3600000",
      fn(body) { dispatch(FleetLoaded(decode_fleet(body))) },
      fn(reason) { dispatch(FleetLoaded(Error(reason))) },
    )
  })
}

pub fn decode_fleet(body: String) -> Result(List(VmRow), String) {
  let row = {
    use vm_id <- decode.field("vm_id", decode.string)
    use taken_at_ms <- decode.field("taken_at_ms", decode.int)
    decode.success(VmRow(vm_id:, taken_at_ms:))
  }
  json.parse(body, decode.at(["vms"], decode.list(row)))
  |> result_map_error("the VM list could not be read")
  |> fn(rows) {
    case rows {
      Ok(rows) ->
        Ok(list.sort(rows, fn(a, b) { string.compare(a.vm_id, b.vm_id) }))
      Error(e) -> Error(e)
    }
  }
}

fn result_map_error(r: Result(a, b), message: String) -> Result(a, String) {
  case r {
    Ok(v) -> Ok(v)
    Error(_) -> Error(message)
  }
}

fn connect(vm_id: String, generation: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    let _ =
      open_socket(
        socket_url("/observe/vms/" <> vm_id <> "/live"),
        fn(socket) { dispatch(SocketOpened(generation, socket)) },
        fn(text) { dispatch(SocketText(generation, text)) },
        fn(code) { dispatch(SocketClosed(generation, code)) },
      )
    Nil
  })
}

fn close(socket: Option(Socket)) -> Effect(Msg) {
  case socket {
    Some(socket) -> effect.from(fn(_) { close_socket(socket) })
    None -> effect.none()
  }
}

fn after(ms: Int, msg: Msg) -> Effect(Msg) {
  effect.from(fn(dispatch) { set_timeout(ms, fn() { dispatch(msg) }) })
}

@external(javascript, "./web_ffi.mjs", "now_ms")
fn now_ms() -> Int

@external(javascript, "./web_ffi.mjs", "set_timeout")
fn set_timeout(ms: Int, callback: fn() -> Nil) -> Nil

@external(javascript, "./web_ffi.mjs", "socket_url")
fn socket_url(path: String) -> String

@external(javascript, "./web_ffi.mjs", "open_socket")
fn open_socket(
  url: String,
  on_open: fn(Socket) -> Nil,
  on_text: fn(String) -> Nil,
  on_close: fn(Int) -> Nil,
) -> Socket

@external(javascript, "./web_ffi.mjs", "close_socket")
fn close_socket(socket: Socket) -> Nil

@external(javascript, "./web_ffi.mjs", "get_text")
fn get_text(
  url: String,
  on_ok: fn(String) -> Nil,
  on_error: fn(String) -> Nil,
) -> Nil

// ----------------------------------------------------------------- view

pub fn view(model: Model) -> Element(Msg) {
  html.div([class("layout")], [
    html.header([class("top")], [
      html.h1([], [text("Supervision tree")]),
      status_line(model),
    ]),
    html.nav([class("vms")], [html.h2([], [text("VMs")]), fleet_view(model)]),
    html.main([class("content")], content(model)),
  ])
}

fn fleet_view(model: Model) -> Element(Msg) {
  case model.fleet {
    Loading -> html.p([class("muted")], [text("Loading…")])
    FleetFailed(reason) ->
      html.p([class("problem")], [text("Could not list VMs: " <> reason)])
    Loaded([]) ->
      html.p([class("muted")], [
        text("No VM has reported in the last hour."),
      ])
    Loaded(vms) ->
      keyed.ul(
        [class("vm-list")],
        list.map(vms, fn(vm) {
          #(
            vm.vm_id,
            html.li([], [
              html.button(
                [
                  attribute("data-vm", vm.vm_id),
                  class(case model.vm == Some(vm.vm_id) {
                    True -> "vm selected"
                    False -> "vm"
                  }),
                  event.on_click(PickVm(vm.vm_id)),
                ],
                [text(vm.vm_id)],
              ),
            ]),
          )
        }),
      )
  }
}

fn status_line(model: Model) -> Element(Msg) {
  let connection = case model.connection {
    NotWatching -> "not watching"
    Connecting -> "connecting"
    Open -> "live"
    Lost -> "reconnecting"
  }
  let details = case model.shown {
    None -> []
    Some(shown) -> [
      html.span([], [text(shown.snapshot.node)]),
      html.span([attribute("data-seq", int.to_string(shown.snapshot.seq))], [
        text("seq " <> int.to_string(shown.snapshot.seq)),
      ]),
      html.span([], [
        text(case shown.source, shown.interval_ms {
          "stored", _ -> "from the store"
          _, Some(ms) -> "every " <> seconds(ms)
          _, None -> "live"
        }),
      ]),
      html.span([], [
        text(int.to_string(shown.snapshot.process_count) <> " processes"),
      ]),
      html.span([attribute("data-restarts-total", total(model))], [
        text(case tree.total_restarts(model.history) {
          1 -> "1 restart seen"
          n -> int.to_string(n) <> " restarts seen"
        }),
      ]),
    ]
  }
  html.div(
    [
      class("status"),
      attribute("data-connection", connection),
    ],
    [html.span([class("conn " <> connection)], [text(connection)]), ..details],
  )
}

fn total(model: Model) -> String {
  int.to_string(tree.total_restarts(model.history))
}

fn content(model: Model) -> List(Element(Msg)) {
  case model.vm, model.shown {
    None, _ -> [html.p([class("muted")], [text("Pick a VM.")])]
    Some(_), None -> [
      error_banner(model),
      html.p([class("muted")], [text("Waiting for the first snapshot…")]),
    ]
    Some(_), Some(shown) -> [
      error_banner(model),
      app_tabs(model, shown.snapshot),
      tree_view(model, shown.snapshot),
    ]
  }
}

fn error_banner(model: Model) -> Element(Msg) {
  case model.error {
    Some(error) ->
      html.p([class("problem"), attribute("data-error", "")], [text(error)])
    None -> element.none()
  }
}

fn app_tabs(model: Model, snapshot: Snapshot) -> Element(Msg) {
  keyed.div(
    [class("apps")],
    list.map(snapshot.apps, fn(app) {
      let selected = model.app == Some(app.name)
      #(
        app.name,
        html.button(
          [
            attribute("data-app", app.name),
            class(case selected, app.root {
              True, _ -> "app selected"
              False, None -> "app library"
              False, Some(_) -> "app"
            }),
            attribute.title(case app.root {
              None -> app.name <> " " <> app.vsn <> " (no processes)"
              Some(_) -> app.name <> " " <> app.vsn
            }),
            event.on_click(PickApp(app.name)),
          ],
          [text(app.name)],
        ),
      )
    }),
  )
}

fn tree_view(model: Model, snapshot: Snapshot) -> Element(Msg) {
  let notes =
    [
      #(snapshot.tree_dropped_for_size, "The node left its tree out: too big."),
      #(snapshot.truncated, "The tree is cut short: too many processes."),
    ]
    |> list.filter(fn(note) { note.0 })
    |> list.map(fn(note) { html.p([class("muted")], [text(note.1)]) })
  let body = case
    model.app,
    list.find(snapshot.apps, fn(app) { Some(app.name) == model.app })
  {
    None, _ -> html.p([class("muted")], [text("Pick an application.")])
    Some(name), Error(Nil) ->
      html.p([class("problem")], [
        text(name <> " is not running on this node any more."),
      ])
    Some(_), Ok(tree.App(root: None, ..)) ->
      html.p([class("muted")], [
        text("This application has no processes of its own (a library)."),
      ])
    Some(name), Ok(tree.App(root: Some(root), ..)) ->
      html.ul([class("tree")], [node_view(model, root, name)])
  }
  html.section([class("tree-pane")], list.append(notes, [body]))
}

fn node_view(model: Model, node: Node, parent_path: String) -> Element(Msg) {
  let path = parent_path <> "/" <> node.id
  let mark = tree.mark_of(model.history, path)
  let recent = case mark.changed_at_ms {
    Some(at) -> model.now_ms - at < recent_ms
    None -> False
  }
  let classes =
    [
      #("node", True),
      #("down", tree.is_down(node)),
      #("recent", recent),
      #("supervisor", node.kind == "supervisor"),
    ]
    |> list.filter(fn(c) { c.1 })
    |> list.map(fn(c) { c.0 })
    |> string.join(" ")
  html.li(
    [
      class(classes),
      attribute("data-path", path),
      attribute("data-state", node.state),
      attribute("data-pid", option.unwrap(node.pid, "")),
      attribute("data-restarts", int.to_string(mark.restarts)),
    ],
    [
      html.div([class("row")], [
        html.span([class("kind"), attribute.title(node.kind)], [
          text(case node.kind {
            "supervisor" -> "S"
            "worker" -> "W"
            _ -> "?"
          }),
        ]),
        html.span([class("id")], [text(node.id)]),
        html.span([class("pid")], [text(option.unwrap(node.pid, "-"))]),
        state_badge(node),
        restarts_badge(model, mark),
        html.span([class("meta")], meta(node)),
      ]),
      case node.children, node.children_truncated {
        [], False -> element.none()
        children, truncated ->
          keyed.ul(
            [class("children")],
            list.append(
              // A supervisor lists its children newest first; shown in the
              // order they were started.
              list.map(list.reverse(children), fn(child) {
                #(child.id, node_view(model, child, path))
              }),
              case truncated {
                True -> [
                  #(
                    "…",
                    html.li([class("muted")], [text("more children not shown")]),
                  ),
                ]
                False -> []
              },
            ),
          )
      },
    ],
  )
}

fn state_badge(node: Node) -> Element(Msg) {
  case node.state {
    "running" -> element.none()
    state ->
      html.span([class("state " <> state)], [
        text(case node.error {
          Some(error) -> state <> ": " <> error
          None -> state
        }),
      ])
  }
}

fn restarts_badge(model: Model, mark: tree.Mark) -> Element(Msg) {
  case mark.restarts, mark.changed_at_ms {
    0, _ -> element.none()
    n, changed -> {
      let ago = case changed {
        Some(at) -> " · " <> seconds(int.max(0, model.now_ms - at)) <> " ago"
        None -> ""
      }
      html.span([class("restarts")], [
        text("↻ " <> int.to_string(n) <> ago),
      ])
    }
  }
}

fn meta(node: Node) -> List(Element(Msg)) {
  [
    option.map(node.initial_call, fn(call) { call }),
    option.map(node.memory, tree.bytes),
    case node.message_queue_len {
      Some(0) | None -> None
      Some(n) -> Some(int.to_string(n) <> " queued")
    },
  ]
  |> option.values
  |> list.map(fn(part) { html.span([], [text(part)]) })
}

fn seconds(ms: Int) -> String {
  case int.compare(ms, 10_000) {
    order.Lt -> {
      let tenths = ms / 100
      int.to_string(tenths / 10) <> "." <> int.to_string(tenths % 10) <> " s"
    }
    _ -> int.to_string(ms / 1000) <> " s"
  }
}
