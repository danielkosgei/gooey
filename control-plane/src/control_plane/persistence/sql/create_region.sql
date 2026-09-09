-- Create a region and return the full row.
-- Supporting query: regions exist so node tests have a valid foreign key
-- to point at; full region management belongs to a future infra task.
insert into regions (name, provider)
values ($1, $2)
returning id, name, provider;
