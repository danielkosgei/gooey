//// Domain names as they are stored and matched everywhere: lowercase IDNA
//// A-labels (punycode), no trailing dot, `*.` kept for a wildcard.

import gleam/string

/// `Bücher.Example.COM.` -> `xn--bcher-kva.example.com`. `Error` with a
/// reason for anything that isn't a valid DNS name.
@external(erlang, "control_plane_certs_ffi", "normalize")
pub fn normalize(name: String) -> Result(String, String)

/// Whether `name` is `*.<something>`.
pub fn is_wildcard(name: String) -> Bool {
  case name {
    "*." <> _ -> True
    _ -> False
  }
}

/// Whether `name` is exactly one label under `parent` - covered by
/// `*.<parent>` (a wildcard covers one label only).
pub fn covered_by_wildcard(name: String, parent: String) -> Bool {
  case drop_first_label(name) {
    Ok(rest) -> rest == parent
    Error(Nil) -> False
  }
}

fn drop_first_label(name: String) -> Result(String, Nil) {
  case string.split_once(name, ".") {
    Ok(#(_, rest)) -> Ok(rest)
    Error(Nil) -> Error(Nil)
  }
}
