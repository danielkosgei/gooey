--- migration:up

create type release_strategy as enum ('cold', 'hot');

create type release_status as enum ('pending', 'building', 'built', 'failed');

create type node_health_status as enum ('healthy', 'degraded', 'unreachable');

create type instance_status as enum ('starting', 'running', 'draining', 'stopped', 'failed');

create table organizations (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  owner_user_id uuid not null,
  created_at timestamp not null default (now() at time zone 'utc'),
  constraint organizations_name_key unique (name)
);

create table projects (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations (id) on delete cascade,
  name text not null,
  created_at timestamp not null default (now() at time zone 'utc'),
  constraint projects_org_id_name_key unique (org_id, name)
);

create index projects_org_id_idx on projects (org_id);

create table applications (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references projects (id) on delete cascade,
  name text not null,
  source_repo_url text not null,
  source_subdirectory text not null default '',
  created_at timestamp not null default (now() at time zone 'utc'),
  constraint applications_project_id_name_key unique (project_id, name)
);

create index applications_project_id_idx on applications (project_id);

create table regions (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  provider text not null,
  constraint regions_name_key unique (name)
);

create table nodes (
  id uuid primary key default gen_random_uuid(),
  region_id uuid not null references regions (id) on delete restrict,
  hostname text not null,
  erlang_node_name text not null,
  mesh_public_key text not null,
  mesh_ip text not null,
  agent_version text not null,
  cpu_millicores int not null,
  memory_mb int not null,
  health_status node_health_status not null default 'unreachable',
  last_heartbeat_at timestamp,
  decommissioned_at timestamp,
  created_at timestamp not null default (now() at time zone 'utc'),
  constraint nodes_erlang_node_name_key unique (erlang_node_name),
  constraint nodes_mesh_ip_key unique (mesh_ip)
);

create index nodes_region_id_idx on nodes (region_id);

create table releases (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references applications (id) on delete cascade,
  version int not null,
  artifact_ref text not null,
  strategy release_strategy not null,
  status release_status not null default 'pending',
  previous_release_id uuid references releases (id),
  created_by uuid not null,
  created_at timestamp not null default (now() at time zone 'utc'),
  constraint releases_app_id_version_key unique (app_id, version)
);

create index releases_app_id_idx on releases (app_id);

create table placements (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references applications (id) on delete cascade,
  region_id uuid not null references regions (id) on delete restrict,
  desired_release_id uuid not null references releases (id),
  desired_replica_count int not null default 1,
  created_at timestamp not null default (now() at time zone 'utc'),
  updated_at timestamp not null default (now() at time zone 'utc'),
  constraint placements_app_id_region_id_key unique (app_id, region_id),
  constraint placements_replica_count_check check (desired_replica_count >= 0)
);

create index placements_app_id_idx on placements (app_id);

create index placements_region_id_idx on placements (region_id);

create table instances (
  id uuid primary key default gen_random_uuid(),
  placement_id uuid not null references placements (id) on delete cascade,
  node_id uuid not null references nodes (id) on delete restrict,
  release_id uuid not null references releases (id),
  status instance_status not null default 'starting',
  started_at timestamp not null default (now() at time zone 'utc')
);

create index instances_placement_id_idx on instances (placement_id);

create index instances_node_id_idx on instances (node_id);

create index instances_release_id_idx on instances (release_id);

--- migration:down

drop table instances;
drop table placements;
drop table releases;
drop table nodes;
drop table applications;
drop table projects;
drop table organizations;
drop table regions;
drop type instance_status;
drop type node_health_status;
drop type release_status;
drop type release_strategy;

--- migration:end
