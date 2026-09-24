-- Appends one step to an attempt's event log. `seq` is chosen by the
-- caller (1, 2, 3 ... in the order the guest agent reported them).
insert into hot_upgrade_events (attempt_id, seq, phase, detail)
values ($1, $2, $3, $4)
returning id, attempt_id, seq, phase, detail, created_at;
