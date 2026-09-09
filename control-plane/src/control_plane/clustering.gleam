//// Placeholder for distributed Erlang connectivity between the control
//// plane and worker nodes, node membership, and cluster-wide state
//// primitives (e.g. the CRDT-backed process registry). No real behaviour
//// yet — this module exists so the supervision tree has a stable home for
//// it.

import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}

pub type Message {
  Ping
}

/// A `ChildSpecification` for the top-level supervisor to supervise this
/// subsystem's actor.
pub fn supervised() -> ChildSpecification(Subject(Message)) {
  supervision.worker(start)
}

fn start() -> actor.StartResult(Subject(Message)) {
  actor.new(Nil)
  |> actor.on_message(handle_message)
  |> actor.start
}

fn handle_message(state: Nil, message: Message) -> actor.Next(Nil, Message) {
  case message {
    Ping -> actor.continue(state)
  }
}
