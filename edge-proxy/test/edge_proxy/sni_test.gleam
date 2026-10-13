//// Which certificate the TLS listener's `sni_fun` (`edge_proxy_store:sni`)
//// picks for a name - straight against the store, no sockets.

pub fn an_attached_name_gets_its_own_certificate_test() {
  fresh_store()
  let #(chain, key, leaf) = certificate("shop.example.com")
  assert put_cert("shop.example.com", chain, key) == Ok(Nil)
  assert sni_leaf("shop.example.com") == Ok(leaf)
}

pub fn names_match_case_insensitively_and_without_a_trailing_dot_test() {
  fresh_store()
  let #(chain, key, leaf) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("Shop.Example.COM.", chain, key)
  assert sni_leaf("SHOP.example.com") == Ok(leaf)
  assert sni_leaf("shop.example.com.") == Ok(leaf)
}

pub fn an_unknown_name_gets_the_default_never_someone_elses_test() {
  fresh_store()
  let #(chain, key, _) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  // `Error`: the listener's own default certificate is served.
  assert sni_leaf("other.example.com") == Error(Nil)
  assert sni_leaf("example.com") == Error(Nil)
  assert sni_leaf("evil.shop.example.com") == Error(Nil)
  assert !has_cert("other.example.com")
}

pub fn no_server_name_is_never_a_known_name_test() {
  fresh_store()
  assert !has_no_name()
}

pub fn a_wildcard_covers_exactly_one_label_test() {
  fresh_store()
  let #(chain, key, leaf) = certificate("*.gooey.app")
  let assert Ok(Nil) = put_cert("*.gooey.app", chain, key)
  assert sni_leaf("shop.gooey.app") == Ok(leaf)
  assert has_cert("shop.gooey.app")
  assert sni_leaf("a.shop.gooey.app") == Error(Nil)
  assert sni_leaf("gooey.app") == Error(Nil)
}

pub fn an_exact_certificate_wins_over_the_wildcard_test() {
  fresh_store()
  let #(wild_chain, wild_key, _) = certificate("*.gooey.app")
  let #(chain, key, leaf) = certificate("shop.gooey.app")
  let assert Ok(Nil) = put_cert("*.gooey.app", wild_chain, wild_key)
  let assert Ok(Nil) = put_cert("shop.gooey.app", chain, key)
  assert sni_leaf("shop.gooey.app") == Ok(leaf)
}

pub fn a_replaced_certificate_is_served_from_the_next_lookup_test() {
  fresh_store()
  let #(old_chain, old_key, old_leaf) = certificate("shop.example.com")
  let #(new_chain, new_key, new_leaf) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", old_chain, old_key)
  assert sni_leaf("shop.example.com") == Ok(old_leaf)
  let assert Ok(Nil) = put_cert("shop.example.com", new_chain, new_key)
  assert sni_leaf("shop.example.com") == Ok(new_leaf)
}

pub fn a_snapshot_replaces_everything_test() {
  fresh_store()
  let #(a_chain, a_key, _) = certificate("a.example.com")
  let #(b_chain, b_key, b_leaf) = certificate("b.example.com")
  let assert Ok(Nil) = put_cert("a.example.com", a_chain, a_key)
  replace_certs([#("b.example.com", b_chain, b_key)])
  assert sni_leaf("a.example.com") == Error(Nil)
  assert sni_leaf("b.example.com") == Ok(b_leaf)
}

pub fn a_removed_certificate_is_no_longer_served_test() {
  fresh_store()
  let #(chain, key, _) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  remove_cert("shop.example.com")
  assert sni_leaf("shop.example.com") == Error(Nil)
}

pub fn garbage_is_refused_and_serves_nothing_test() {
  fresh_store()
  let #(_, key, _) = certificate("shop.example.com")
  let assert Error(_) = put_cert("shop.example.com", "not a pem", key)
  assert sni_leaf("shop.example.com") == Error(Nil)
}

/// The lookup is the ETS table and nothing else: it answers even while
/// the process that owns the table can't take a message.
pub fn the_lookup_never_waits_on_a_process_test() {
  fresh_store()
  let #(chain, key, leaf) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  suspend_store()
  let found = sni_leaf("shop.example.com")
  resume_store()
  assert found == Ok(leaf)
}

@external(erlang, "edge_proxy_test_ffi", "certificate")
fn certificate(name: String) -> #(String, BitArray, BitArray)

@external(erlang, "edge_proxy_test_ffi", "fresh_store")
fn fresh_store() -> Nil

@external(erlang, "edge_proxy_test_ffi", "sni_leaf")
fn sni_leaf(name: String) -> Result(BitArray, Nil)

@external(erlang, "edge_proxy_test_ffi", "suspend_store")
fn suspend_store() -> Nil

@external(erlang, "edge_proxy_test_ffi", "resume_store")
fn resume_store() -> Nil

@external(erlang, "edge_proxy_test_ffi", "put_cert")
fn put_cert(domain: String, chain: String, key: BitArray) -> Result(Nil, a)

@external(erlang, "edge_proxy_store", "remove_cert")
fn remove_cert(domain: String) -> a

@external(erlang, "edge_proxy_store", "replace_certs")
fn replace_certs(certs: List(#(String, String, BitArray))) -> a

@external(erlang, "edge_proxy_store", "has_cert")
fn has_cert(name: String) -> Bool

/// `has_cert` for a handshake that carried no server name.
@external(erlang, "edge_proxy_test_ffi", "has_no_name")
fn has_no_name() -> Bool
