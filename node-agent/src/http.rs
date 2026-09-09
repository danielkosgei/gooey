//! Minimal HTTP/1.1 request/response read/write, shared by the
//! Firecracker API client (talks this over a Unix socket) and the
//! agent's own local API server (talks this over TCP).
//!
//! Deliberately not a general-purpose HTTP library: no chunked transfer
//! encoding, no keep-alive, no HTTPS. Every API this agent speaks (
//! Firecracker's, and its own) is small, known in advance, and always
//! sends a `Content-Length` body - that's the only shape this needs to
//! handle, and keeping it hand-rolled avoids pulling in an async runtime
//! for what is otherwise a handful of synchronous request/response
//! round trips.

use std::io::{self, BufRead, BufReader, Read, Write};

#[derive(Debug, Clone)]
pub struct Request {
    pub method: String,
    pub path: String,
    // Part of this struct's public surface (a caller may want e.g.
    // Content-Type) even though nothing in this crate reads it yet.
    #[allow(dead_code)]
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct Response {
    pub status: u16,
    #[allow(dead_code)]
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Response {
    pub fn is_success(&self) -> bool {
        (200..300).contains(&self.status)
    }
}

/// Writes a request with a `Content-Length` body and `Connection: close`,
/// since every caller here makes one request per connection. `host`
/// fills the `Host` header; it's meaningless to Firecracker's UDS API
/// but matters for a real HTTP server on the other end (name-based
/// virtual hosting, some servers reject requests without one).
pub fn write_request(
    w: &mut impl Write,
    method: &str,
    path: &str,
    host: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
) -> io::Result<()> {
    write!(w, "{method} {path} HTTP/1.1\r\n")?;
    write!(w, "Host: {host}\r\n")?;
    write!(w, "Content-Length: {}\r\n", body.len())?;
    for (name, value) in extra_headers {
        write!(w, "{name}: {value}\r\n")?;
    }
    write!(w, "Connection: close\r\n")?;
    write!(w, "\r\n")?;
    w.write_all(body)?;
    w.flush()
}

pub fn write_response(w: &mut impl Write, status: u16, body: &[u8]) -> io::Result<()> {
    write!(w, "HTTP/1.1 {status} {}\r\n", reason_phrase(status))?;
    write!(w, "Content-Length: {}\r\n", body.len())?;
    write!(w, "Content-Type: application/json\r\n")?;
    write!(w, "Connection: close\r\n")?;
    write!(w, "\r\n")?;
    w.write_all(body)?;
    w.flush()
}

pub fn read_response(r: &mut impl Read) -> io::Result<Response> {
    let mut reader = BufReader::new(r);

    let mut status_line = String::new();
    read_line(&mut reader, &mut status_line)?;
    let status = parse_status_line(&status_line)?;

    let headers = read_headers(&mut reader)?;
    let content_length = content_length_of(&headers);

    let mut body = vec![0u8; content_length];
    reader.read_exact(&mut body)?;

    Ok(Response {
        status,
        headers,
        body,
    })
}

pub fn read_request(r: &mut impl Read) -> io::Result<Request> {
    let mut reader = BufReader::new(r);

    let mut request_line = String::new();
    read_line(&mut reader, &mut request_line)?;
    let (method, path) = parse_request_line(&request_line)?;

    let headers = read_headers(&mut reader)?;
    let content_length = content_length_of(&headers);

    let mut body = vec![0u8; content_length];
    reader.read_exact(&mut body)?;

    Ok(Request {
        method,
        path,
        headers,
        body,
    })
}

fn read_line(reader: &mut impl BufRead, out: &mut String) -> io::Result<()> {
    reader.read_line(out)?;
    if out.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "connection closed before a full status/request line was read",
        ));
    }
    Ok(())
}

fn read_headers(reader: &mut impl BufRead) -> io::Result<Vec<(String, String)>> {
    let mut headers = Vec::new();
    loop {
        let mut line = String::new();
        reader.read_line(&mut line)?;
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            break;
        }
        if let Some((name, value)) = trimmed.split_once(':') {
            headers.push((name.trim().to_string(), value.trim().to_string()));
        }
    }
    Ok(headers)
}

fn content_length_of(headers: &[(String, String)]) -> usize {
    headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
        .and_then(|(_, value)| value.parse().ok())
        .unwrap_or(0)
}

fn parse_status_line(line: &str) -> io::Result<u16> {
    // "HTTP/1.1 200 OK\r\n"
    let mut parts = line.trim_end().splitn(3, ' ');
    let _version = parts.next();
    let code = parts
        .next()
        .ok_or_else(|| malformed("missing status code"))?;
    code.parse()
        .map_err(|_| malformed("status code was not a number"))
}

fn parse_request_line(line: &str) -> io::Result<(String, String)> {
    // "GET /vms HTTP/1.1\r\n"
    let mut parts = line.trim_end().splitn(3, ' ');
    let method = parts
        .next()
        .ok_or_else(|| malformed("missing method"))?
        .to_string();
    let path = parts
        .next()
        .ok_or_else(|| malformed("missing path"))?
        .to_string();
    Ok((method, path))
}

fn malformed(reason: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!("malformed HTTP: {reason}"),
    )
}

fn reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        409 => "Conflict",
        500 => "Internal Server Error",
        _ => "",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn round_trips_a_request() {
        let mut buf = Vec::new();
        write_request(
            &mut buf,
            "PUT",
            "/boot-source",
            "localhost",
            &[("Content-Type", "application/json")],
            br#"{"kernel_image_path":"/x"}"#,
        )
        .unwrap();

        let request = read_request(&mut Cursor::new(buf)).unwrap();
        assert_eq!(request.method, "PUT");
        assert_eq!(request.path, "/boot-source");
        assert_eq!(request.body, br#"{"kernel_image_path":"/x"}"#);
        assert!(
            request
                .headers
                .iter()
                .any(|(k, v)| k == "Content-Type" && v == "application/json")
        );
    }

    #[test]
    fn round_trips_a_response() {
        let mut buf = Vec::new();
        write_response(&mut buf, 204, b"").unwrap();

        let response = read_response(&mut Cursor::new(buf)).unwrap();
        assert_eq!(response.status, 204);
        assert_eq!(response.body, b"");
        assert!(response.is_success());
    }

    #[test]
    fn error_status_is_not_success() {
        let mut buf = Vec::new();
        write_response(&mut buf, 400, br#"{"fault_message":"bad"}"#).unwrap();

        let response = read_response(&mut Cursor::new(buf)).unwrap();
        assert_eq!(response.status, 400);
        assert!(!response.is_success());
        assert_eq!(response.body, br#"{"fault_message":"bad"}"#);
    }

    #[test]
    fn a_body_with_no_content_length_header_reads_as_empty() {
        let raw = b"HTTP/1.1 204 No Content\r\n\r\n";
        let response = read_response(&mut Cursor::new(raw.to_vec())).unwrap();
        assert_eq!(response.body, b"");
    }
}
