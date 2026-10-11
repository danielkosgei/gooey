//// Secrets at rest (certificate and ACME account private keys): sealed
//// with AES-256-GCM under the control plane's certificate key, bound to
//// what they belong to (`aad` - the domain, or the ACME directory URL) so
//// a sealed value copied elsewhere won't unseal.

@external(erlang, "control_plane_certs_ffi", "seal")
pub fn seal(key: BitArray, plaintext: BitArray, aad: BitArray) -> BitArray

@external(erlang, "control_plane_certs_ffi", "unseal")
pub fn unseal(
  key: BitArray,
  sealed: BitArray,
  aad: BitArray,
) -> Result(BitArray, String)
