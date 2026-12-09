// The app node's control port (erlang/e2e_app_node.erl): one command, one
// reply line.
import { createConnection } from "node:net";
import { ports } from "./stack.mjs";

export function control(command) {
  return new Promise((resolve, reject) => {
    const socket = createConnection({ host: "127.0.0.1", port: ports.control });
    let reply = "";
    socket.on("connect", () => socket.write(`${command}\n`));
    socket.on("data", (chunk) => {
      reply += chunk.toString();
      if (reply.includes("\n")) {
        socket.end();
        const line = reply.trim();
        if (line.startsWith("OK")) resolve(line.slice(3));
        else reject(new Error(`${command}: ${line}`));
      }
    });
    socket.on("error", reject);
  });
}
