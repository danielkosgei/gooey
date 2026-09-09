# Control-plane data model: orgs, projects, apps, deploys

Status: **design, not implemented**. Nothing in this document is wired
into `src/`. It defines the schema the persistence-layer task will
implement against, and is validated below against the three killer-feature
workflows before that happens.

Terminology: the backlog says "deploy"; this doc uses **Release** for the
row created when you ship new code (matching the release-diffing/rollback
task names) and **deploy** for the user-facing action of creating one.

## 1. Workflows first (acceptance criteria for the schema below)

Each workflow is written in data terms — which rows get read, created, or
mutated — *before* the entities are formally defined, so the entity list
in §2 is derived from these needs rather than the other way round.

### 1a. Cold deploy

1. Build produces an artifact for `Application` A.
2. Create a `Release` row: `app_id = A`, `version = prev + 1`,
   `strategy = Cold`, `previous_release_id = <A's current latest release>`.
3. For every `Placement` belonging to A (one per region it runs in), set
   `desired_release_id = <new release>`. `desired_replica_count` is
   untouched.
4. The scheduler notices each such `Placement`'s `desired_release_id` no
   longer matches its `Instance`s' `release_id`, so it starts new
   `Instance`s at the new release, waits for them to become healthy, then
   drains and removes the old `Instance`s.
5. Done when every `Instance` under that `Placement` has
   `release_id = desired_release_id` and `status = Running`.

### 1b. Hot upgrade, then rollback

1. Same as cold deploy through step 2, except `strategy = Hot`.
2. Set `Placement.desired_release_id` to the new release, same as cold.
3. Because `strategy = Hot`, the scheduler does **not** create new
   `Instance` rows or drain anything. It sends "load this code" to each
   existing `Instance`'s BEAM process in place, and on success updates
   that `Instance.release_id` directly — the same process, same node,
   same replica count, just running different code.
4. **Rollback** doesn't create a new `Release`. It walks the existing
   chain — set `Placement.desired_release_id` back to
   `<current release>.previous_release_id` — and the same hot-swap
   machinery runs in reverse. This is exactly why releases are a chain
   and not a mutable "current version" field: rollback needs an earlier
   row to point back at, not a fabricated one.

### 1c. Autoscale an app up/down in one region

1. The (future) autoscaling policy engine decides `Placement`
   (`app_id`, `region_id`) should run N replicas instead of M.
2. It writes `Placement.desired_replica_count = N`.
   **`desired_release_id` is untouched — no `Release` is created, no code
   changes.**
3. The scheduler reconciles: if N > current running `Instance` count, it
   starts `N - current` new `Instance`s at the placement's *current*
   `desired_release_id`; if N < current, it picks that many `Instance`s to
   drain and remove.

This is the scenario that forces the Placement/Instance split: if replica
count lived on `Release` or on `Application` directly, autoscaling would
either fight with deploys over the same field or require a special case.
It doesn't, because replica count and "which code" are different fields on
`Placement`.

### 1d. App running in two regions, sharing CRDT state / a global process registry

1. Application A has two `Placement`s: `(A, us-east)` and `(A, eu-west)`,
   each with its own `Instance`s, on `Node`s that physically live in
   different `Region`s.
2. Every `Node`, regardless of region, is a member of the **same** flat
   WireGuard + distributed-Erlang mesh (see §2.5) — region is a placement
   and latency/compliance concept, not a networking boundary.
3. CRDT documents and global process-registry entries are namespaced by
   `app_id`, not by `region_id` or `placement_id`. So an `Instance` in
   `us-east` and an `Instance` in `eu-west`, both belonging to A, address
   the *same* logical registry entry / CRDT document and can coordinate
   over the mesh.
4. This is why cluster identity can't just be "the region": the thing
   that needs a shared coordinate system spans regions by design, and
   `app_id` plus one flat mesh is what provides it.

## 2. Entities

Opaque ID types (`OrgId`, `ProjectId`, etc.) are assumed throughout instead
of raw strings/ints, to stop e.g. an `ApplicationId` being passed where a
`ProjectId` is expected.

### 2.1 Organization

| Field | Type | Notes |
|---|---|---|
| `id` | `OrgId` | |
| `name` | `String` | |
| `owner_user_id` | `UserId` | Opaque FK. The user/identity model doesn't exist yet (separate auth task) — this field exists so RBAC has something to attach to without a later schema change. |
| `created_at` | `Timestamp` | |

### 2.2 Project

A namespace inside an org — a grouping of applications, not itself
deployable.

| Field | Type | Notes |
|---|---|---|
| `id` | `ProjectId` | |
| `org_id` | `OrgId` | Ownership boundary for RBAC. |
| `name` | `String` | |
| `created_at` | `Timestamp` | |

### 2.3 Application

The deployable unit — corresponds to one `gleam.toml`.

| Field | Type | Notes |
|---|---|---|
| `id` | `ApplicationId` | |
| `project_id` | `ProjectId` | |
| `name` | `String` | |
| `source` | `AppSource` | Repo URL + subdirectory, since one repo can hold several apps. Parsing this is the ingestion task's job — this field is just the pointer. |
| `created_at` | `Timestamp` | |

### 2.4 Region

| Field | Type | Notes |
|---|---|---|
| `id` | `RegionId` | |
| `name` | `String` | e.g. `"eu-central"` |
| `provider` | `String` | e.g. `"hetzner"` |
| `provider_metadata` | `Dict(String, String)` | Provider-specific bits (datacenter id, etc.), kept opaque here on purpose. |

### 2.5 Node

One worker machine. Fields anticipate the WireGuard-mesh and
distributed-Erlang tasks explicitly, per the brief's own gotcha.

| Field | Type | Notes |
|---|---|---|
| `id` | `NodeId` | |
| `region_id` | `RegionId` | Physical/geographic placement. |
| `hostname` | `String` | |
| `erlang_node_name` | `String` | Distributed-Erlang identity, cluster-wide unique, e.g. `"gooey@10.100.4.7"`. |
| `mesh_public_key` | `String` | WireGuard public key. |
| `mesh_ip` | `String` | Overlay IP — this is the address space that is flat across regions (see §1d). |
| `agent_version` | `String` | node-agent build version, for rollout/compat checks. |
| `capacity` | `NodeCapacity` | `{ cpu_millicores: Int, memory_mb: Int }` |
| `health` | `NodeHealth` | `{ status: Healthy \| Degraded \| Unreachable, last_heartbeat_at: Timestamp }` |
| `decommissioned_at` | `Option(Timestamp)` | |

**Design choice — no separate "Cluster" entity:** cross-region coordination
comes from (a) one flat mesh that every `Node` joins regardless of region,
and (b) namespacing CRDT/registry keys by `app_id`. A dedicated
cluster-membership entity would be redundant with that unless Gooey later
needs *isolated* meshes per tenant — flagged as an open question in §5,
not solved here.

### 2.6 Release

A version of an application's code. Chained, not a mutable "current"
pointer, so rollback and diffing have history to work with (§1b).

| Field | Type | Notes |
|---|---|---|
| `id` | `ReleaseId` | |
| `app_id` | `ApplicationId` | |
| `version` | `Int` | Monotonic per app. |
| `artifact_ref` | `String` | Opaque pointer to the built artifact; format is the build task's concern. |
| `strategy` | `Cold \| Hot` | Chosen at deploy time; determines how the scheduler reconciles `Placement.desired_release_id` changes (§1a vs §1b). |
| `status` | `Pending \| Building \| Built \| Failed` | Build lifecycle only. **Not** "is this running anywhere" — that's `Placement`/`Instance`'s job, deliberately, since a release can be live in one region and not yet rolled out in another. |
| `previous_release_id` | `Option(ReleaseId)` | Chain pointer. |
| `created_at`, `created_by` | `Timestamp`, `UserId` | |

### 2.7 Placement

**Desired state** for one application in one region: which release should
be running, and how many copies. This is the entity that keeps autoscaling
and hot-upgrade from fighting over the same field.

| Field | Type | Notes |
|---|---|---|
| `id` | `PlacementId` | |
| `app_id` | `ApplicationId` | |
| `region_id` | `RegionId` | An app can have many `Placement`s, one per region it runs in — never a single `region_id` on `Application` or `Release` itself. |
| `desired_release_id` | `ReleaseId` | Changed by deploys/rollbacks (§1a, §1b). |
| `desired_replica_count` | `Int` | Changed by autoscaling (§1c). |
| `created_at`, `updated_at` | `Timestamp` | |

### 2.8 Instance

**Actual state**: one running copy, on one node.

| Field | Type | Notes |
|---|---|---|
| `id` | `InstanceId` | |
| `placement_id` | `PlacementId` | Which desired-state group it belongs to. |
| `node_id` | `NodeId` | Where it's actually running. |
| `release_id` | `ReleaseId` | Which release *this instance* is actually running right now. During a hot upgrade this is updated in place (§1b); during a cold deploy or autoscale-driven churn, new `Instance` rows are created instead (§1a, §1c). Transiently can differ from sibling `Instance`s under the same `Placement` mid-rollout. |
| `status` | `Starting \| Running \| Draining \| Stopped \| Failed` | |
| `started_at` | `Timestamp` | |

## 3. Entity-relationship diagram

```mermaid
erDiagram
    ORGANIZATION ||--o{ PROJECT : contains
    PROJECT ||--o{ APPLICATION : contains
    APPLICATION ||--o{ RELEASE : has
    RELEASE }o--o| RELEASE : previous_release
    APPLICATION ||--o{ PLACEMENT : "desired in"
    REGION ||--o{ PLACEMENT : hosts
    REGION ||--o{ NODE : contains
    PLACEMENT ||--o{ INSTANCE : "actual copies"
    NODE ||--o{ INSTANCE : runs
    RELEASE ||--o{ INSTANCE : "running as"

    ORGANIZATION {
        OrgId id
        string name
        UserId owner_user_id
    }
    PROJECT {
        ProjectId id
        OrgId org_id
        string name
    }
    APPLICATION {
        ApplicationId id
        ProjectId project_id
        string name
    }
    REGION {
        RegionId id
        string name
        string provider
    }
    NODE {
        NodeId id
        RegionId region_id
        string erlang_node_name
        string mesh_ip
        string mesh_public_key
    }
    RELEASE {
        ReleaseId id
        ApplicationId app_id
        int version
        string strategy
        string status
        ReleaseId previous_release_id
    }
    PLACEMENT {
        PlacementId id
        ApplicationId app_id
        RegionId region_id
        ReleaseId desired_release_id
        int desired_replica_count
    }
    INSTANCE {
        InstanceId id
        PlacementId placement_id
        NodeId node_id
        ReleaseId release_id
        string status
    }
```

## 4. Gleam type sketch

Illustrative only — **not compiled, not wired into `src/`**. The point is
to surface awkward relationships (per the task brief's step 5) before the
persistence-layer task writes the real thing.

```gleam
pub type OrgId {
  OrgId(String)
}

pub type Organization {
  Organization(id: OrgId, name: String, owner_user_id: UserId, created_at: Timestamp)
}

pub type Project {
  Project(id: ProjectId, org_id: OrgId, name: String, created_at: Timestamp)
}

pub type Application {
  Application(
    id: ApplicationId,
    project_id: ProjectId,
    name: String,
    source: AppSource,
    created_at: Timestamp,
  )
}

pub type Region {
  Region(id: RegionId, name: String, provider: String)
}

pub type NodeHealth {
  Healthy
  Degraded
  Unreachable
}

pub type Node {
  Node(
    id: NodeId,
    region_id: RegionId,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    health: NodeHealth,
    decommissioned_at: Option(Timestamp),
  )
}

pub type ReleaseStrategy {
  Cold
  Hot
}

pub type ReleaseStatus {
  Pending
  Building
  Built
  Failed
}

pub type Release {
  Release(
    id: ReleaseId,
    app_id: ApplicationId,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(ReleaseId),
  )
}

/// Desired state: this app, in this region, should run at this release
/// with this many replicas. Deploys/rollbacks touch `desired_release_id`;
/// autoscaling touches `desired_replica_count`. Never both at once, and
/// never the same field.
pub type Placement {
  Placement(
    id: PlacementId,
    app_id: ApplicationId,
    region_id: RegionId,
    desired_release_id: ReleaseId,
    desired_replica_count: Int,
  )
}

pub type InstanceStatus {
  Starting
  Running
  Draining
  Stopped
  Failed
}

/// Actual state: one running copy. `release_id` can transiently disagree
/// with its `Placement`'s `desired_release_id` mid-rollout, and is what a
/// hot upgrade mutates in place instead of replacing the row.
pub type Instance {
  Instance(
    id: InstanceId,
    placement_id: PlacementId,
    node_id: NodeId,
    release_id: ReleaseId,
    status: InstanceStatus,
  )
}
```

Writing this out surfaced one thing an ERD alone wouldn't have made
obvious: `Instance.release_id` has to be a real, independently-mutable
field rather than something derived from `Placement`, specifically so hot
upgrade can update it without touching `placement_id` or replica count.

## 5. Open questions / explicitly deferred

Not solved here on purpose — each belongs to a task that hasn't landed
yet, and guessing now risks a rewrite later:

- **Auth/RBAC**: `owner_user_id` and `created_by` are opaque `UserId`
  refs. No user/session/permission model exists yet — that's a separate
  task. This schema only guarantees the ownership *edges* (org → project →
  app) that RBAC will need to hang policies off of.
- **Mesh isolation per tenant**: today, one flat WireGuard + Erlang mesh
  spans every `Node` in every `Region`, and CRDT/registry entries are
  namespaced by `app_id` (§1d, §2.5). If cross-org network isolation
  becomes a hard requirement, this is the piece that would need
  revisiting — it is not a schema change so much as a "how many meshes do
  we run" operational decision.
- **Environments** (e.g. staging vs. production per app): not modeled.
  If needed, it likely slots in as a layer between `Application` and
  `Placement` (an app has environments, each with its own placements)
  rather than a field on `Application` — flagged so it isn't forgotten,
  not designed now since it wasn't in the requested entity list.
- **Secrets / env var storage**: out of scope; belongs with whatever task
  owns app configuration.
- **Artifact format**: `Release.artifact_ref` is deliberately opaque — the
  ingestion/build task owns what that string actually points to.

## 6. Review

This model is upstream of the persistence layer, the scheduler, and
autoscaling — all three are currently unassigned. Get at least one pass
from whoever picks up each before treating this as final, per the task
brief's own recommendation. Nothing here should block starting the
persistence-layer task, but a schema change discovered after that task has
started is much more expensive than one found now.
