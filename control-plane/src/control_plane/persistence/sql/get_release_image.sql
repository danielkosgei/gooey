-- The rootfs image a release boots from, if one has been built.
select release_id, rootfs_source, rootfs_sha256, created_at
from release_images
where release_id = $1;
