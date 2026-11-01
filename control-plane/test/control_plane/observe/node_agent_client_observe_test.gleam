//// `node_agent_client.observe` / `observe_sample` against a scripted stand-in
//// for node-agent's HTTP API (`fake_node_agent.erl`: real HTTP over a real
//// socket), answering with a batch of snapshots produced by the real guest
//// observe agent.

import control_plane/deploy/node_agent_client
import gleam/list

type Agent

@external(erlang, "fake_node_agent", "start")
fn agent_start() -> #(Int, Agent)

@external(erlang, "fake_node_agent", "script")
fn agent_script(
  agent: Agent,
  method: String,
  path: String,
  responses: List(#(Int, String)),
) -> Nil

@external(erlang, "fake_node_agent", "requests")
fn agent_requests(agent: Agent) -> List(#(String, String, String))

@external(erlang, "fake_node_agent", "stop")
fn agent_stop(agent: Agent) -> Nil

@external(erlang, "observe_test_ffi", "real_batch")
fn real_batch() -> String

fn with_agent(body: fn(node_agent_client.Client, Agent) -> a) -> a {
  let #(port, agent) = agent_start()
  let result = body(node_agent_client.client("127.0.0.1", port), agent)
  agent_stop(agent)
  result
}

pub fn observe_sends_the_cursor_and_the_boot_and_decodes_the_batch_test() {
  use client, agent <- with_agent
  agent_script(agent, "GET", "/vms/vm-real/observe?since=7&max=5&boot=1234", [
    #(200, real_batch()),
  ])
  let assert Ok(batch) =
    node_agent_client.observe(client, "vm-real", since: 7, max: 5, boot: 1234)
  assert batch.vm_id == "vm-real"
  assert list.length(batch.snapshots) == 2
  assert agent_requests(agent)
    == [#("GET", "/vms/vm-real/observe?since=7&max=5&boot=1234", "")]
}

pub fn observe_sample_asks_for_a_fresh_snapshot_test() {
  use client, agent <- with_agent
  agent_script(agent, "GET", "/vms/vm-real/observe/sample", [
    #(200, real_batch()),
  ])
  let assert Ok(batch) = node_agent_client.observe_sample(client, "vm-real")
  assert batch.latest == 2
  assert agent_requests(agent) == [#("GET", "/vms/vm-real/observe/sample", "")]
}

pub fn an_unknown_vm_is_not_found_test() {
  use client, _agent <- with_agent
  // Nothing scripted: the stand-in answers 404.
  assert node_agent_client.observe(client, "nope", since: 0, max: 5, boot: 0)
    == Error(node_agent_client.NotFound)
}

/// node-agent's 502: the guest's observe agent cannot be reached.
pub fn a_guest_without_an_observe_agent_is_an_unexpected_response_test() {
  use client, agent <- with_agent
  agent_script(agent, "GET", "/vms/vm-1/observe?since=0&max=5&boot=0", [
    #(502, "{\"error\":\"could not reach the guest's observe agent\"}"),
  ])
  let assert Error(node_agent_client.UnexpectedResponse(502, body)) =
    node_agent_client.observe(client, "vm-1", since: 0, max: 5, boot: 0)
  assert body != ""
}

pub fn a_reply_that_is_not_a_batch_is_a_decode_error_test() {
  use client, agent <- with_agent
  agent_script(agent, "GET", "/vms/vm-1/observe?since=0&max=5&boot=0", [
    #(200, "{\"vm_id\":\"vm-1\"}"),
  ])
  let assert Error(node_agent_client.DecodeFailed(_)) =
    node_agent_client.observe(client, "vm-1", since: 0, max: 5, boot: 0)
}
