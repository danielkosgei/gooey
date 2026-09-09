-- Fetch a single region by id.
select id, name, provider, region_index
from regions
where id = $1;
