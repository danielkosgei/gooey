//// What the edges are told (`certs/gateway.gleam` pushes these to every
//// subscribed edge node): a certificate came into force or went away, an
//// HTTP-01 answer appeared or went away.

pub type EdgeEvent {
  CertIssued(domain: String, chain_pem: String, key_der: BitArray)
  CertRemoved(domain: String)
  ChallengeAdded(token: String, key_authorization: String)
  ChallengeRemoved(token: String)
}
