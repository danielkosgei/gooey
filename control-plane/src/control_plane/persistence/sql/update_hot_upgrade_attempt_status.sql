-- Transitions one attempt's status - pending -> installed on a
-- successful `install_release`, installed -> permanent on a successful
-- `make_permanent`, pending/installed -> failed on any error along the
-- way (`detail` carries node-agent's/the guest agent's own reason
-- text, `None` when there's nothing more specific than the status
-- itself to say).
update hot_upgrade_attempts
set status = $2, detail = $3, updated_at = (now() at time zone 'utc')
where id = $1
returning id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at;
