-- Fetch a single region by id.
select id, name, provider
from regions
where id = $1;
