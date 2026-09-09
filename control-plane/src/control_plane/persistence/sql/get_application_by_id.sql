-- Fetch a single application by id.
select id, project_id, name, source_repo_url, source_subdirectory, created_at
from applications
where id = $1;
