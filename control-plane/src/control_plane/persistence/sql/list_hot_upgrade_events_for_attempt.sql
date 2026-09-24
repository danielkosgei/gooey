-- One attempt's full event log, in the order the steps happened.
select id, attempt_id, seq, phase, detail, created_at
from hot_upgrade_events
where attempt_id = $1
order by seq asc;
