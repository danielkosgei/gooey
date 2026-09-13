//// Compares two `gleam export erlang-shipment` builds of the same
//// project and produces everything OTP's hot-upgrade mechanism needs
//// to move a running release from one to the other: a `.appup` per
//// changed application (`appup.gleam`), a combined `relup`
//// (`relup.gleam`, via `systools:make_relup/4`), and a `Report`
//// naming exactly what changed and why, if anything, this can't be
//// hot-upgraded at all.
////
//// This is the analysis/generation layer only - see this task's own
//// brief: it never performs an upgrade itself (that's the separate,
//// still-Backlog "hot code upgrade deploy strategy" task, which
//// consumes this module's `Report`/`relup` output).
////
//// **The bias this whole module is built around**: false negatives
//// (blocking a hot upgrade that would actually have been fine) are
//// cheap - the caller just falls back to a cold deploy. False
//// positives (approving one that wasn't actually safe) are not - a
//// wrongly-approved hot upgrade can take down live connections.
//// Every classification in `module_diff.gleam` reflects that; this
//// module's own job is to make sure a single `Blocked` anywhere
//// stops the whole release from being treated as upgradable, not just
//// that one app.

import control_plane/hotupgrade/appup
import control_plane/hotupgrade/beam_analysis
import control_plane/hotupgrade/module_diff.{type ModuleDiff}
import control_plane/hotupgrade/rel_file
import control_plane/hotupgrade/relup
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import simplifile

pub type AppStatus {
  /// Present in the new shipment, not the old one.
  AppAdded
  /// Present in the old shipment, not the new one.
  AppRemoved
  /// Present in both, every module byte-identical.
  AppUnchanged
  /// Present in both, at least one module differs - `modules` holds
  /// only the non-`Unchanged` diffs (an app with 40 modules and one
  /// real change reports one entry here, not 40).
  AppChanged(modules: List(ModuleDiff))
}

pub type AppReport {
  AppReport(
    app: String,
    old_vsn: Option(String),
    new_vsn: Option(String),
    status: AppStatus,
  )
}

pub type Verdict {
  Upgradable
  /// `blocking` names every `{app, module, reason}` that forced this -
  /// deliberately plural: the task brief's own fixture set includes a
  /// case with more than one kind of blocking change, and a caller
  /// deciding whether to even attempt a fix (vs. just falling back to
  /// cold deploy) needs the whole list, not just the first one found.
  RequiresColdDeploy(blocking: List(#(String, String, module_diff.BlockReason)))
}

pub type Report {
  Report(
    apps: List(AppReport),
    verdict: Verdict,
    /// `Some(path)` only when `verdict` is `Upgradable` *and* `relup`
    /// generation itself succeeded - a relup is never produced for a
    /// blocked release, matching the task brief's "the tool refuses to
    /// produce a relup" requirement literally, not just in the report
    /// text.
    relup_path: Option(String),
  )
}

pub type DiffError {
  ListAppsFailed(dir: String, reason: String)
  ReadAppFileFailed(path: String, reason: String)
  ClassifyFailed(module: String, reason: String)
  WorkDirFailed(reason: String)
  AppupWriteFailed(app: String, reason: String)
  RelFileWriteFailed(side: String, reason: String)
  RuntimeVersionUnavailable(app: String)
  RelupGenerationFailed(reason: String)
}

/// Diffs `old_shipment_dir` against `new_shipment_dir` (both
/// `gleam export erlang-shipment` output directories - one app per
/// top-level subdirectory, `<app>/ebin/<app>.app` +
/// `<app>/ebin/*.beam`, exactly what `build/orchestrate.gleam`
/// already produces and unpacks). `release_app` is the project's own
/// top-level application name (its `gleam.toml` name) - the one app
/// in the shipment that isn't a Hex dependency, needed because a
/// shipment doesn't self-describe which app that is; the `.rel` files
/// this generates are named after it. `work_dir` is scratch space this
/// function owns entirely (created if missing) - a writable copy of
/// the new shipment (so the original the caller passed in is never
/// mutated with generated `.appup` files) plus the synthesized `.rel`
/// files and, on success, `relup` itself end up there.
pub fn diff_releases(
  old_shipment_dir old_shipment_dir: String,
  new_shipment_dir new_shipment_dir: String,
  release_app release_app: String,
  work_dir work_dir: String,
) -> Result(Report, DiffError) {
  use old_apps <- result.try(list_shipment_apps(old_shipment_dir))
  use new_apps <- result.try(list_shipment_apps(new_shipment_dir))
  let all_app_names =
    set.from_list(old_apps)
    |> set.union(set.from_list(new_apps))
    |> set.to_list

  use app_reports <- result.try(
    list.try_map(all_app_names, fn(app) {
      diff_one_app(old_shipment_dir, new_shipment_dir, app)
    }),
  )

  let blocking = collect_blocking(app_reports)

  case blocking {
    [_, ..] -> Ok(Report(app_reports, RequiresColdDeploy(blocking), None))
    [] -> {
      use relup_path <- result.try(generate_relup(
        old_shipment_dir,
        new_shipment_dir,
        release_app,
        work_dir,
        app_reports,
      ))
      Ok(Report(app_reports, Upgradable, Some(relup_path)))
    }
  }
}

fn collect_blocking(
  app_reports: List(AppReport),
) -> List(#(String, String, module_diff.BlockReason)) {
  list.flat_map(app_reports, fn(report) {
    case report.status {
      AppChanged(modules) ->
        list.filter_map(modules, fn(m) {
          case m.action {
            module_diff.Blocked(reason) -> Ok(#(report.app, m.module, reason))
            _ -> Error(Nil)
          }
        })
      _ -> []
    }
  })
}

fn list_shipment_apps(shipment_dir: String) -> Result(List(String), DiffError) {
  case simplifile.read_directory(shipment_dir) {
    Error(err) ->
      Error(ListAppsFailed(shipment_dir, simplifile.describe_error(err)))
    Ok(entries) ->
      entries
      |> list.filter(fn(entry) {
        simplifile.is_file(
          shipment_dir <> "/" <> entry <> "/ebin/" <> entry <> ".app",
        )
        |> result.unwrap(False)
      })
      |> Ok
  }
}

fn diff_one_app(
  old_shipment_dir: String,
  new_shipment_dir: String,
  app: String,
) -> Result(AppReport, DiffError) {
  let old_app_dir = old_shipment_dir <> "/" <> app
  let new_app_dir = new_shipment_dir <> "/" <> app
  let old_present =
    simplifile.is_file(old_app_dir <> "/ebin/" <> app <> ".app")
    |> result.unwrap(False)
  let new_present =
    simplifile.is_file(new_app_dir <> "/ebin/" <> app <> ".app")
    |> result.unwrap(False)

  case old_present, new_present {
    False, True -> {
      use info <- result.try(read_app(new_app_dir, app))
      Ok(AppReport(app, None, Some(info.vsn), AppAdded))
    }
    True, False -> {
      use info <- result.try(read_app(old_app_dir, app))
      Ok(AppReport(app, Some(info.vsn), None, AppRemoved))
    }
    True, True -> {
      use old_info <- result.try(read_app(old_app_dir, app))
      use new_info <- result.try(read_app(new_app_dir, app))
      use diffs <- result.try(diff_app_modules(
        old_app_dir,
        new_app_dir,
        old_info,
        new_info,
      ))
      let changed =
        list.filter(diffs, fn(d) { d.action != module_diff.Unchanged })
      case changed {
        [] ->
          Ok(AppReport(
            app,
            Some(old_info.vsn),
            Some(new_info.vsn),
            AppUnchanged,
          ))
        _ ->
          Ok(AppReport(
            app,
            Some(old_info.vsn),
            Some(new_info.vsn),
            AppChanged(changed),
          ))
      }
    }
    False, False ->
      Error(ListAppsFailed(app, "app listed but present on neither side"))
  }
}

fn read_app(
  app_dir: String,
  app: String,
) -> Result(beam_analysis.AppInfo, DiffError) {
  let path = app_dir <> "/ebin/" <> app <> ".app"
  beam_analysis.read_app_file(path)
  |> result.map_error(ReadAppFileFailed(path, _))
}

fn diff_app_modules(
  old_app_dir: String,
  new_app_dir: String,
  old_info: beam_analysis.AppInfo,
  new_info: beam_analysis.AppInfo,
) -> Result(List(ModuleDiff), DiffError) {
  let modules =
    set.from_list(old_info.modules)
    |> set.union(set.from_list(new_info.modules))
    |> set.to_list

  list.try_map(modules, fn(module) {
    let old_beam = beam_path(old_app_dir, module, old_info.modules)
    let new_beam = beam_path(new_app_dir, module, new_info.modules)
    module_diff.classify(module:, old_beam:, new_beam:)
    |> result.map_error(ClassifyFailed(module, _))
  })
}

fn beam_path(
  app_dir: String,
  module: String,
  modules_in_app: List(String),
) -> Option(String) {
  case list.contains(modules_in_app, module) {
    False -> None
    True -> Some(app_dir <> "/ebin/" <> module <> ".beam")
  }
}

fn generate_relup(
  old_shipment_dir: String,
  new_shipment_dir: String,
  release_app: String,
  work_dir: String,
  app_reports: List(AppReport),
) -> Result(String, DiffError) {
  use Nil <- result.try(
    simplifile.create_directory_all(work_dir)
    |> result.map_error(fn(err) {
      WorkDirFailed(simplifile.describe_error(err))
    }),
  )
  let new_work_dir = work_dir <> "/new"
  use Nil <- result.try(
    simplifile.copy_directory(new_shipment_dir, new_work_dir)
    |> result.map_error(fn(err) {
      WorkDirFailed(simplifile.describe_error(err))
    }),
  )

  use Nil <- result.try(write_appups(app_reports, new_work_dir))

  let assert Ok(release_report) =
    list.find(app_reports, fn(r) { r.app == release_app })
    as "release_app must be one of the apps found in the shipment"
  let assert Some(old_release_vsn) = release_report.old_vsn
    as "the release's own app must exist in the old shipment to generate a relup"
  let assert Some(new_release_vsn) = release_report.new_vsn
    as "the release's own app must exist in the new shipment to generate a relup"

  use otp_apps <- result.try(runtime_otp_apps())
  let erts_vsn = relup.erts_version()

  let old_rel_apps = app_versions(app_reports, fn(r) { r.old_vsn })
  let new_rel_apps = app_versions(app_reports, fn(r) { r.new_vsn })

  let old_rel_path = work_dir <> "/" <> release_app <> "-" <> old_release_vsn
  let new_rel_path = work_dir <> "/" <> release_app <> "-" <> new_release_vsn

  use Nil <- result.try(
    rel_file.write(
      path: old_rel_path <> ".rel",
      name: release_app,
      vsn: old_release_vsn,
      erts_vsn:,
      otp_apps:,
      apps: old_rel_apps,
    )
    |> result.map_error(RelFileWriteFailed("old", _)),
  )
  use Nil <- result.try(
    rel_file.write(
      path: new_rel_path <> ".rel",
      name: release_app,
      vsn: new_release_vsn,
      erts_vsn:,
      otp_apps:,
      apps: new_rel_apps,
    )
    |> result.map_error(RelFileWriteFailed("new", _)),
  )

  let path_dirs =
    list.flat_map(app_reports, fn(r) {
      [
        case r.old_vsn {
          Some(_) -> Some(old_shipment_dir <> "/" <> r.app <> "/ebin")
          None -> None
        },
        case r.new_vsn {
          Some(_) -> Some(new_work_dir <> "/" <> r.app <> "/ebin")
          None -> None
        },
      ]
    })
    |> list.filter_map(fn(x) {
      case x {
        Some(path) -> Ok(path)
        None -> Error(Nil)
      }
    })

  use Nil <- result.try(
    relup.make_relup(
      new_rel_name: new_rel_path,
      old_rel_name: old_rel_path,
      path_dirs:,
      out_dir: work_dir,
    )
    |> result.map_error(RelupGenerationFailed),
  )

  Ok(work_dir <> "/relup")
}

fn write_appups(
  app_reports: List(AppReport),
  new_work_dir: String,
) -> Result(Nil, DiffError) {
  list.try_each(app_reports, fn(r) {
    case r.status, r.old_vsn, r.new_vsn {
      AppChanged(modules), Some(old_vsn), Some(new_vsn) -> {
        let path = new_work_dir <> "/" <> r.app <> "/ebin/" <> r.app <> ".appup"
        appup.write(path:, new_vsn:, old_vsn:, diffs: modules)
        |> result.map_error(AppupWriteFailed(r.app, _))
      }
      _, _, _ -> Ok(Nil)
    }
  })
}

fn app_versions(
  app_reports: List(AppReport),
  pick_vsn: fn(AppReport) -> Option(String),
) -> List(#(String, String)) {
  list.filter_map(app_reports, fn(r) {
    case pick_vsn(r) {
      Some(vsn) -> Ok(#(r.app, vsn))
      None -> Error(Nil)
    }
  })
}

fn runtime_otp_apps() -> Result(rel_file.ReleaseApps, DiffError) {
  use kernel_vsn <- result.try(
    relup.otp_app_version("kernel")
    |> result.replace_error(RuntimeVersionUnavailable("kernel")),
  )
  use stdlib_vsn <- result.try(
    relup.otp_app_version("stdlib")
    |> result.replace_error(RuntimeVersionUnavailable("stdlib")),
  )
  use sasl_vsn <- result.try(
    relup.otp_app_version("sasl")
    |> result.replace_error(RuntimeVersionUnavailable("sasl")),
  )
  Ok(rel_file.ReleaseApps(kernel_vsn:, stdlib_vsn:, sasl_vsn:))
}
