//// DNS-01 answers for the platform wildcard: a TXT record at
//// `_acme-challenge.<domain>`, put there through the DNS provider's API -
//// Cloudflare in production, Pebble's challenge test server in tests.

import control_plane/certs/config.{type Dns01, ChallTestSrv, Cloudflare}
import gleam/dynamic/decode
import gleam/http
import gleam/http/request.{type Request}
import gleam/httpc
import gleam/json
import gleam/list
import gleam/result
import gleam/string

const timeout_ms = 30_000

const cloudflare_api = "https://api.cloudflare.com/client/v4"

/// `_acme-challenge.gooey.app` for `*.gooey.app` (or `gooey.app`).
pub fn record_name(domain: String) -> String {
  case domain {
    "*." <> base -> "_acme-challenge." <> base
    base -> "_acme-challenge." <> base
  }
}

pub fn present(
  provider: Dns01,
  domain: String,
  value: String,
) -> Result(Nil, String) {
  let name = record_name(domain)
  case provider {
    Cloudflare(api_token:, zone_id:) -> {
      let body =
        json.object([
          #("type", json.string("TXT")),
          #("name", json.string(name)),
          // Cloudflare warns about unquoted TXT content.
          #("content", json.string("\"" <> value <> "\"")),
          #("ttl", json.int(60)),
          #("comment", json.string("gooey ACME DNS-01")),
        ])
        |> json.to_string
      use req <- result.try(cloudflare(
        api_token,
        "/zones/" <> zone_id <> "/dns_records",
      ))
      req
      |> request.set_method(http.Post)
      |> request.set_body(body)
      |> send
      |> result.try(cloudflare_ok)
      |> result.map_error(fn(e) { "Cloudflare: creating " <> name <> ": " <> e })
    }
    ChallTestSrv(management_url:) ->
      challtestsrv(management_url, "/set-txt", [
        #("host", json.string(name <> ".")),
        #("value", json.string(value)),
      ])
  }
}

/// Removes what `present` put there; best effort - a leftover TXT record
/// is harmless, and the next order adds its own.
pub fn cleanup(provider: Dns01, domain: String, value: String) -> Nil {
  let name = record_name(domain)
  let _ = case provider {
    Cloudflare(api_token:, zone_id:) -> {
      let base = "/zones/" <> zone_id <> "/dns_records"
      use req <- result.try(cloudflare(api_token, base))
      use resp <- result.try(
        req
        |> request.set_query([#("type", "TXT"), #("name", name)])
        |> send,
      )
      let records =
        decode.at(
          ["result"],
          decode.list({
            use id <- decode.field("id", decode.string)
            use content <- decode.field("content", decode.string)
            decode.success(#(id, content))
          }),
        )
      use found <- result.try(
        json.parse(resp, records) |> result.replace_error("bad listing"),
      )
      list.filter(found, fn(r) { unquote(r.1) == value })
      |> list.each(fn(r) {
        let _ =
          cloudflare(api_token, base <> "/" <> r.0)
          |> result.try(fn(req) {
            req |> request.set_method(http.Delete) |> send
          })
        Nil
      })
      Ok(Nil)
    }
    ChallTestSrv(management_url:) ->
      challtestsrv(management_url, "/clear-txt", [
        #("host", json.string(name <> ".")),
      ])
  }
  Nil
}

fn unquote(content: String) -> String {
  content
  |> string.replace("\"", "")
  |> string.trim
}

fn cloudflare(token: String, path: String) -> Result(Request(String), String) {
  request.to(cloudflare_api <> path)
  |> result.replace_error("bad Cloudflare URL")
  |> result.map(fn(req) {
    req
    |> request.set_header("authorization", "Bearer " <> token)
    |> request.set_header("content-type", "application/json")
  })
}

fn cloudflare_ok(body: String) -> Result(Nil, String) {
  let decoder = {
    use success <- decode.field("success", decode.bool)
    use errors <- decode.optional_field(
      "errors",
      [],
      decode.list(decode.at(["message"], decode.string)),
    )
    decode.success(#(success, errors))
  }
  case json.parse(body, decoder) {
    Ok(#(True, _)) -> Ok(Nil)
    Ok(#(False, errors)) -> Error(string.join(errors, "; "))
    Error(_) -> Error("unexpected response: " <> body)
  }
}

/// pebble-challtestsrv's management API (`-management :8055`).
fn challtestsrv(
  base: String,
  path: String,
  fields: List(#(String, json.Json)),
) -> Result(Nil, String) {
  use req <- result.try(
    request.to(base <> path)
    |> result.replace_error("bad challtestsrv URL: " <> base),
  )
  req
  |> request.set_method(http.Post)
  |> request.set_header("content-type", "application/json")
  |> request.set_body(json.object(fields) |> json.to_string)
  |> send
  |> result.replace(Nil)
  |> result.map_error(fn(e) { "challtestsrv " <> path <> ": " <> e })
}

fn send(req: Request(String)) -> Result(String, String) {
  case
    httpc.configure()
    |> httpc.timeout(timeout_ms)
    |> httpc.dispatch(req)
  {
    Ok(resp) if resp.status >= 200 && resp.status < 300 -> Ok(resp.body)
    Ok(resp) ->
      Error("HTTP " <> string.inspect(resp.status) <> ": " <> resp.body)
    Error(err) -> Error(string.inspect(err))
  }
}
