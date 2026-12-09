// Browser glue for web.gleam: the WebSocket to the control plane, a GET, the
// clock and a timer. Kept this small so everything with logic is in Gleam.

export function now_ms() {
  return Date.now();
}

export function set_timeout(ms, callback) {
  setTimeout(() => callback(), ms);
}

// A URL on the page's own host, ws: or wss: to match the page.
export function socket_url(path) {
  const scheme = window.location.protocol === "https:" ? "wss:" : "ws:";
  return `${scheme}//${window.location.host}${path}`;
}

export function open_socket(url, on_open, on_text, on_close) {
  const socket = new WebSocket(url);
  socket.onopen = () => on_open(socket);
  socket.onmessage = (event) => {
    if (typeof event.data === "string") on_text(event.data);
  };
  // `close` follows `error` too, so one callback covers both.
  socket.onclose = (event) => on_close(event.code);
  return socket;
}

export function close_socket(socket) {
  try {
    socket.close();
  } catch (_) {
    // Already closed.
  }
}

export function get_text(url, on_ok, on_error) {
  fetch(url, { headers: { accept: "application/json" } })
    .then(async (response) => {
      const body = await response.text();
      if (response.ok) on_ok(body);
      else on_error(`${response.status} ${body}`);
    })
    .catch((error) => on_error(String(error)));
}
