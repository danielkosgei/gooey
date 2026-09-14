//// Opaque per-entity ID types, so an `OrgId` can't be passed where a
//// `ProjectId` is expected even though both wrap the same underlying
//// `Uuid`. See `docs/data-model.md` §2 for why UUIDs (not auto-increment
//// integers) were chosen: they don't collide when generated on different
//// nodes/regions, which matters once cross-region placement is real.

import youid/uuid.{type Uuid}

pub type OrgId {
  OrgId(uuid: Uuid)
}

pub type ProjectId {
  ProjectId(uuid: Uuid)
}

pub type ApplicationId {
  ApplicationId(uuid: Uuid)
}

pub type RegionId {
  RegionId(uuid: Uuid)
}

pub type NodeId {
  NodeId(uuid: Uuid)
}

pub type ReleaseId {
  ReleaseId(uuid: Uuid)
}

pub type PlacementId {
  PlacementId(uuid: Uuid)
}

pub type InstanceId {
  InstanceId(uuid: Uuid)
}

pub type HotUpgradeAttemptId {
  HotUpgradeAttemptId(uuid: Uuid)
}

pub fn org_id_to_string(id: OrgId) -> String {
  uuid.to_string(id.uuid)
}

pub fn project_id_to_string(id: ProjectId) -> String {
  uuid.to_string(id.uuid)
}

pub fn application_id_to_string(id: ApplicationId) -> String {
  uuid.to_string(id.uuid)
}

pub fn region_id_to_string(id: RegionId) -> String {
  uuid.to_string(id.uuid)
}

pub fn node_id_to_string(id: NodeId) -> String {
  uuid.to_string(id.uuid)
}

pub fn release_id_to_string(id: ReleaseId) -> String {
  uuid.to_string(id.uuid)
}

pub fn placement_id_to_string(id: PlacementId) -> String {
  uuid.to_string(id.uuid)
}

pub fn instance_id_to_string(id: InstanceId) -> String {
  uuid.to_string(id.uuid)
}

pub fn hot_upgrade_attempt_id_to_string(id: HotUpgradeAttemptId) -> String {
  uuid.to_string(id.uuid)
}
