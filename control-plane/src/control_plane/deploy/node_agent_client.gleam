//// A thin HTTP client for node-agent's own local API - `POST /vms`,
//// `GET /vms/:id`, `DELETE /vms/:id`, `GET /healthz` (see
//// `node-agent/src/api.rs`, the source of truth this module's request/
//// response shapes were read directly from, not guessed).
////
//// **Why HTTP, not distributed Erlang.** The cold-deploy task brief
//// this module serves assumed "the distributed Erlang link between
//// control plane and nodes" would reach the node agent. It doesn't:
//// node-agent's own design doc says so explicitly -
//// `node-agent/docs/design.md` §1a, "stays Rust; talks to the control
//// plane over HTTP, not distributed Erlang" - because node-agent is a
//// plain Rust binary that never joins the BEAM distribution cluster at
//// all. `clustering.gleam`'s distributed-Erlang connectivity is a
//// separate concern (see that module's own doc comment) with no
//// bearing on how this reaches node-agent. That same design doc also
//// says, verbatim: "Building the control-plane side that calls this is
//// explicitly out of scope [of the node-agent task] ... This task's
//// deliverable is the agent's side of that interface, working and
//// tested; wiring a real caller to it is the scheduler task's job" -
//// this module is that caller.

import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/http/response.{type Response}
import gleam/httpc
import gleam/json.{type Json}
import gleam/result
import gleam/string

pub type Client {
  Client(host: String, port: Int, timeout_ms: Int)
}

/// `host` is expected to be a node's WireGuard overlay IP
/// (`nodes.mesh_ip`) - node-agent listens on every interface by default
/// (`NODE_AGENT_LISTEN_ADDR=0.0.0.0:7777`), but only the mesh path is
/// one the control plane should ever actually be able to reach it over.
pub fn client(host: String, port: Int) -> Client {
  Client(host: host, port: port, timeout_ms: 10_000)
}

pub type VmConfig {
  VmConfig(
    vm_id: String,
    kernel_source: String,
    kernel_sha256: String,
    rootfs_source: String,
    rootfs_sha256: String,
    erts_source: String,
    erts_sha256: String,
    vcpu_count: Int,
    mem_size_mib: Int,
  )
}

pub type VmStatus {
  Starting
  Running
  Stopping
  Stopped
  /// `reason` is node-agent's own free-text description (e.g. "process
  /// exited unexpectedly (code None)") - opaque here, passed through
  /// rather than re-parsed, since node-agent is the only thing that
  /// actually knows why.
  Crashed(reason: String)
}

pub type ClientError {
  /// Couldn't reach node-agent at all (network error, connection
  /// refused, timeout) - distinct from a well-formed error *response*,
  /// since a caller (see `control_plane/deploy.gleam`) needs to treat
  /// "the node is unreachable" and "the node agent rejected the
  /// request" differently (only the latter is proof the node itself is
  /// up but the request was somehow invalid).
  RequestFailed(reason: String)
  /// `GET`/`DELETE` against a `vm_id` node-agent has no record of.
  NotFound
  /// `POST /vms` with a `vm_id` that's already registered.
  AlreadyExists
  UnexpectedResponse(status: Int, body: String)
  DecodeFailed(reason: String)
}

/// `POST /vms` - synchronous on node-agent's own side: a `201` means
/// the *entire* launch sequence already succeeded (image verification,
/// tap device, firecracker process, full API configuration sequence,
/// `InstanceStart`) by the time this returns, not just "request
/// accepted." It does **not** mean the guest OS/BEAM release inside has
/// finished booting - see `control_plane/deploy.gleam`'s own doc
/// comment on why health-check polling is still a separate step after
/// this returns `Ok`.
pub fn start_vm(
  client: Client,
  config: VmConfig,
) -> Result(VmStatus, ClientError) {
  use response <- result.try(send(
    client,
    http.Post,
    "/vms",
    json.to_string(encode_vm_config(config)),
  ))
  case response.status {
    201 -> decode_vm_summary(response.body)
    409 -> Error(AlreadyExists)
    status -> Error(UnexpectedResponse(status, response.body))
  }
}

pub fn get_vm_status(
  client: Client,
  vm_id: String,
) -> Result(VmStatus, ClientError) {
  use response <- result.try(send(client, http.Get, "/vms/" <> vm_id, ""))
  case response.status {
    200 -> decode_vm_summary(response.body)
    404 -> Error(NotFound)
    status -> Error(UnexpectedResponse(status, response.body))
  }
}

/// `DELETE /vms/:id` - `force: True` sends `?force=true` (a `SIGKILL`
/// on node-agent's side rather than a graceful stop). `204` and `404`
/// both count as "the VM isn't running under this id anymore," which is
/// the actual postcondition callers care about - see
/// `control_plane/deploy.gleam`'s rollback path, which calls this after
/// a failed health check and shouldn't itself fail just because the VM
/// happened to already be gone (e.g. it crashed on its own first).
pub fn stop_vm(
  client: Client,
  vm_id: String,
  force force: Bool,
) -> Result(Nil, ClientError) {
  let path = case force {
    True -> "/vms/" <> vm_id <> "?force=true"
    False -> "/vms/" <> vm_id
  }
  use response <- result.try(send(client, http.Delete, path, ""))
  case response.status {
    204 -> Ok(Nil)
    404 -> Ok(Nil)
    status -> Error(UnexpectedResponse(status, response.body))
  }
}

pub type HotUpgradeRequest {
  HotUpgradeRequest(
    release_name: String,
    current_vsn: String,
    new_vsn: String,
    package_source: String,
    package_sha256: String,
  )
}

pub type HotUpgradeResult {
  /// `release_handler:install_release/2` and `make_permanent/1` both
  /// succeeded, guest-side - the new code is live and durable across a
  /// future restart.
  Permanent
  /// The guest agent (or node-agent's own relay to it) refused/failed
  /// somewhere along the way - `reason` is whatever free-text detail
  /// is available (node-agent's own error, or the guest agent's
  /// `FAILED <reason>` line, passed through opaque exactly like
  /// `VmStatus.Crashed`'s own reason).
  UpgradeFailed(reason: String)
  /// The new release installed but failed its post-upgrade health gate,
  /// and the guest agent restored the previous release. The node is
  /// healthy and still on the old release; `reason` lists which health
  /// checks failed.
  RolledBack(reason: String)
}

/// What node-agent relayed back: the outcome plus every step the guest
/// agent reported (`"<phase> <detail>"` lines, in order) - stored per
/// attempt so operators can see why an upgrade ended the way it did.
pub type HotUpgradeReply {
  HotUpgradeReply(result: HotUpgradeResult, events: List(String))
}

/// `POST /vms/:id/hot-upgrade` - relays a hot-upgrade package to the
/// VM's own guest agent (`priv/guest_agent/gooey_upgrade_agent.erl`,
/// running inside the tenant's own BEAM node) over node-agent's local
/// link to that guest (see that module's own doc comment on why this
/// has to go through node-agent rather than control-plane reaching the
/// guest directly). Synchronous, like `start_vm`: node-agent doesn't
/// return until the guest agent has replied with a final `OK`/`FAILED`
/// line - there's no separate polling step the way `start_vm` needs
/// `wait_for_healthy` for, since the guest agent's own reply already
/// *is* the outcome, not just "request accepted."
pub fn hot_upgrade(
  client: Client,
  vm_id: String,
  request: HotUpgradeRequest,
) -> Result(HotUpgradeReply, ClientError) {
  use response <- result.try(send(
    client,
    http.Post,
    "/vms/" <> vm_id <> "/hot-upgrade",
    json.to_string(encode_hot_upgrade_request(request)),
  ))
  case response.status {
    200 -> decode_hot_upgrade_result(response.body)
    404 -> Error(NotFound)
    status -> Error(UnexpectedResponse(status, response.body))
  }
}

fn encode_hot_upgrade_request(request: HotUpgradeRequest) -> Json {
  json.object([
    #("release_name", json.string(request.release_name)),
    #("current_vsn", json.string(request.current_vsn)),
    #("new_vsn", json.string(request.new_vsn)),
    #("package_source", json.string(request.package_source)),
    #("package_sha256", json.string(request.package_sha256)),
  ])
}

fn decode_hot_upgrade_result(
  body: String,
) -> Result(HotUpgradeReply, ClientError) {
  let decoder = {
    use status <- decode.field("status", decode.string)
    use detail <- decode.field("detail", decode.string)
    use events <- decode.optional_field(
      "events",
      [],
      decode.list(decode.string),
    )
    decode.success(#(status, detail, events))
  }
  case json.parse(body, decoder) {
    Ok(#("permanent", _, events)) -> Ok(HotUpgradeReply(Permanent, events))
    Ok(#("rolled_back", detail, events)) ->
      Ok(HotUpgradeReply(RolledBack(detail), events))
    Ok(#(_, detail, events)) ->
      Ok(HotUpgradeReply(UpgradeFailed(detail), events))
    Error(err) -> Error(DecodeFailed(string.inspect(err)))
  }
}

pub fn healthz(client: Client) -> Result(Nil, ClientError) {
  use response <- result.try(send(client, http.Get, "/healthz", ""))
  case response.status {
    200 -> Ok(Nil)
    status -> Error(UnexpectedResponse(status, response.body))
  }
}

fn send(
  client: Client,
  method: http.Method,
  path: String,
  body: String,
) -> Result(Response(String), ClientError) {
  let base =
    request.new()
    |> request.set_method(method)
    |> request.set_scheme(http.Http)
    |> request.set_host(client.host)
    |> request.set_port(client.port)
    |> request.set_path(path)
    |> request.set_header("content-type", "application/json")

  let req = case method {
    http.Post -> request.set_body(base, body)
    _ -> base
  }

  httpc.configure()
  |> httpc.timeout(client.timeout_ms)
  |> httpc.dispatch(req)
  |> result.map_error(fn(err) { RequestFailed(string.inspect(err)) })
}

fn encode_vm_config(config: VmConfig) -> Json {
  json.object([
    #("vm_id", json.string(config.vm_id)),
    #("kernel_source", json.string(config.kernel_source)),
    #("kernel_sha256", json.string(config.kernel_sha256)),
    #("rootfs_source", json.string(config.rootfs_source)),
    #("rootfs_sha256", json.string(config.rootfs_sha256)),
    #("erts_source", json.string(config.erts_source)),
    #("erts_sha256", json.string(config.erts_sha256)),
    #("vcpu_count", json.int(config.vcpu_count)),
    #("mem_size_mib", json.int(config.mem_size_mib)),
  ])
}

fn decode_vm_summary(body: String) -> Result(VmStatus, ClientError) {
  let decoder = {
    use status <- decode.field("status", decode.string)
    decode.success(status)
  }
  case json.parse(body, decoder) {
    Ok(status_string) -> Ok(parse_status(status_string))
    Error(err) -> Error(DecodeFailed(string.inspect(err)))
  }
}

/// Parses node-agent's own `status_str` output (`api.rs`) - a plain
/// word for every status except `Crashed`, which is `"crashed: " <>
/// <node-agent's own free-text reason>`.
fn parse_status(status: String) -> VmStatus {
  case status {
    "starting" -> Starting
    "running" -> Running
    "stopping" -> Stopping
    "stopped" -> Stopped
    _ ->
      case string.starts_with(status, "crashed: ") {
        True -> Crashed(string.drop_start(status, 9))
        False -> Crashed(status)
      }
  }
}
