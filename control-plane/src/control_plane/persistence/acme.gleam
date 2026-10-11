//// ACME accounts (one per directory, never regenerated) and pending
//// HTTP-01 challenge answers (shared storage every edge node can answer
//// from) - see the `create_domains_and_certificates` migration.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/sql
import gleam/list
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Account {
  Account(directory_url: String, account_url: String, key_sealed: BitArray)
}

pub fn get_account(
  db: pog.Connection,
  directory_url: String,
) -> Result(Account, PersistenceError) {
  case sql.get_acme_account(db, directory_url) {
    Ok(pog.Returned(_, [r])) ->
      Ok(Account(r.directory_url, r.account_url, r.key_sealed))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Stores the account unless one already exists for the directory (a
/// concurrent registration won) - either way, read it back with
/// `get_account` and use whatever is stored.
pub fn create_account(
  db: pog.Connection,
  account: Account,
) -> Result(Nil, PersistenceError) {
  case
    sql.create_acme_account(
      db,
      account.directory_url,
      account.account_url,
      account.key_sealed,
    )
  {
    Ok(_) -> Ok(Nil)
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub type Challenge {
  Challenge(
    token: String,
    key_authorization: String,
    domain: String,
    expires_at: Timestamp,
  )
}

pub fn put_challenge(
  db: pog.Connection,
  challenge: Challenge,
) -> Result(Nil, PersistenceError) {
  case
    sql.put_acme_challenge(
      db,
      challenge.token,
      challenge.key_authorization,
      challenge.domain,
      challenge.expires_at,
    )
  {
    Ok(_) -> Ok(Nil)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// An unexpired challenge by token.
pub fn get_challenge(
  db: pog.Connection,
  token: String,
) -> Result(Challenge, PersistenceError) {
  case sql.get_acme_challenge(db, token) {
    Ok(pog.Returned(_, [r])) ->
      Ok(Challenge(r.token, r.key_authorization, r.domain, r.expires_at))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn delete_challenge(
  db: pog.Connection,
  token: String,
) -> Result(Nil, PersistenceError) {
  case sql.delete_acme_challenge(db, token) {
    Ok(_) -> Ok(Nil)
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn live_challenges(
  db: pog.Connection,
) -> Result(List(Challenge), PersistenceError) {
  case sql.list_live_acme_challenges(db) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(r) {
          Challenge(r.token, r.key_authorization, r.domain, r.expires_at)
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}
