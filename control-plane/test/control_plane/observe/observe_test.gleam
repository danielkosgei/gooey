//// The guest observe agent (`priv/guest_agent/gooey_observe.erl` and
//// `gooey_observe_agent.erl`) against a real BEAM node with known
//// contents. The fixtures and assertions are in `observe_test_ffi.erl`:
//// these tests are the Erlang functions, named by the claim each one
//// checks. See `docs/node-observability.md`.

@external(erlang, "observe_test_ffi", "t_mailbox")
fn mailbox() -> Nil

@external(erlang, "observe_test_ffi", "t_tree_exact")
fn tree_exact() -> Nil

@external(erlang, "observe_test_ffi", "t_tree_odd_children")
fn tree_odd_children() -> Nil

@external(erlang, "observe_test_ffi", "t_tree_wedged_supervisor")
fn tree_wedged_supervisor() -> Nil

@external(erlang, "observe_test_ffi", "t_tree_bounds")
fn tree_bounds() -> Nil

@external(erlang, "observe_test_ffi", "t_top_matches_full_scan")
fn top_matches_full_scan() -> Nil

@external(erlang, "observe_test_ffi", "t_reduction_deltas")
fn reduction_deltas() -> Nil

@external(erlang, "observe_test_ffi", "t_buffer_overflow")
fn buffer_overflow() -> Nil

@external(erlang, "observe_test_ffi", "t_busy_tick_skipped")
fn busy_tick_skipped() -> Nil

@external(erlang, "observe_test_ffi", "t_tcp_protocol")
fn tcp_protocol() -> Nil

@external(erlang, "observe_test_ffi", "t_no_secrets")
fn no_secrets() -> Nil

@external(erlang, "observe_test_ffi", "t_sampler_death")
fn sampler_death() -> Nil

@external(erlang, "observe_test_ffi", "t_churn")
fn churn() -> Nil

@external(erlang, "observe_test_ffi", "t_options")
fn options() -> Nil

@external(erlang, "observe_test_ffi", "t_duty_cycle")
fn duty_cycle() -> Nil

@external(erlang, "observe_test_ffi", "t_size_cap")
fn size_cap() -> Nil

@external(erlang, "observe_test_ffi", "t_sample_cost")
fn sample_cost() -> Nil

/// A process whose mailbox holds exactly M messages is reported with
/// message_queue_len == M, ranked first, agreeing with `process_info`.
pub fn a_suspended_process_with_a_known_mailbox_is_reported_exactly_test() {
  mailbox()
}

pub fn a_known_supervision_tree_is_returned_exactly_test() {
  tree_exact()
}

/// Restarting, undefined and dead children, a supervisor listing itself,
/// and an entry that is not a child at all.
pub fn restarting_undefined_and_dead_children_are_reported_not_assumed_test() {
  tree_odd_children()
}

/// A supervisor that does not answer costs at most the timeout and does
/// not hide its siblings.
pub fn a_supervisor_that_does_not_respond_times_out_and_the_walk_continues_test() {
  tree_wedged_supervisor()
}

pub fn the_tree_walk_is_bounded_and_says_when_it_cut_something_off_test() {
  tree_bounds()
}

pub fn the_top_lists_are_what_a_full_sort_of_every_process_gives_test() {
  top_matches_full_scan()
}

pub fn reduction_deltas_handle_new_reused_and_vanished_pids_test() {
  reduction_deltas()
}

pub fn the_buffer_drops_the_oldest_and_counts_it_test() {
  buffer_overflow()
}

pub fn a_tick_during_a_running_scan_is_skipped_and_the_agent_stays_responsive_test() {
  busy_tick_skipped()
}

pub fn the_wire_protocol_serves_snapshots_by_cursor_test() {
  tcp_protocol()
}

pub fn dictionaries_messages_and_state_are_never_collected_test() {
  no_secrets()
}

pub fn sampling_survives_the_sampler_dying_test() {
  sampler_death()
}

pub fn sampling_a_node_whose_processes_come_and_go_does_not_crash_test() {
  churn()
}

pub fn options_are_clamped_into_a_cheap_range_test() {
  options()
}

pub fn over_the_size_cap_the_tree_is_dropped_and_said_so_test() {
  size_cap()
}

pub fn every_snapshot_carries_what_it_cost_test() {
  sample_cost()
}

/// A node whose scans are slow is sampled less often, not made to spend a
/// large share of a core on watching itself.
pub fn a_slow_scan_stretches_the_interval_to_stay_within_its_share_of_a_core_test() {
  duty_cycle()
}
