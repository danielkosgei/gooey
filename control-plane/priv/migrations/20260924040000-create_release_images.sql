--- migration:up

-- The rootfs image each release boots from (see deploy/rootfs_image.gleam).
-- Recorded when a deploy builds it - a cold deploy for its own release, a
-- hot deploy for the release it upgrades to - so anything that later boots
-- an instance (a restart, a scale-up) uses the image of the release the
-- instance is actually on. Before this, only the cold deploy that built an
-- image knew where it was, and a hot-upgraded release had no image at all.
create table release_images (
  release_id uuid primary key references releases (id) on delete cascade,
  rootfs_source text not null,
  rootfs_sha256 text not null,
  created_at timestamp not null default (now() at time zone 'utc')
);

--- migration:down

drop table release_images;

--- migration:end
