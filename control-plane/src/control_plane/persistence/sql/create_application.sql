-- Create an application inside a project and return the full row.
-- Supporting query: applications exist so releases/nodes tests have a
-- valid foreign key to point at; full application CRUD belongs to the
-- ingestion task.
insert into applications (project_id, name, source_repo_url, source_subdirectory)
values ($1, $2, $3, $4)
returning id, project_id, name, source_repo_url, source_subdirectory, created_at;
