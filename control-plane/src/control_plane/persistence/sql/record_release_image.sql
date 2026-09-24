-- Records (or replaces) the rootfs image a release boots from.
insert into release_images (release_id, rootfs_source, rootfs_sha256)
values ($1, $2, $3)
on conflict (release_id) do update
  set rootfs_source = excluded.rootfs_source,
      rootfs_sha256 = excluded.rootfs_sha256
returning release_id, rootfs_source, rootfs_sha256, created_at;
