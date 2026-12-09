// Starts what the end-to-end test runs against, and stops it afterwards:
//
// - an "app node": a BEAM node running a small supervised application and
//   the guest observe agent, as in a tenant's VM (erlang/e2e_app_node.erl);
// - the control plane's observe watch actor and HTTP listener, serving the
//   built UI from dist/, with a stand-in for node-agent's sample route
//   (erlang/e2e_control_plane.erl explains why).
//
// Needs erl/erlc on PATH, control-plane built (`gleam build` there; this runs
// it), its database migrated (`gleam run -m cigogne all`) and reachable at
// DATABASE_URL, and the UI built (`npm run build`; `npm run e2e` does it).
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, readdirSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const web = resolve(here, "..");
const controlPlane = resolve(web, "..", "control-plane");

const port = (name, fallback) => Number(process.env[name] ?? fallback);

export const ports = {
  guest: port("E2E_GUEST_PORT", 14500),
  control: port("E2E_CONTROL_PORT", 14501),
  nodeAgent: port("E2E_NODE_AGENT_PORT", 14777),
  ui: port("E2E_UI_PORT", 14600),
};

export const vmId = "vm-e2e";

function run(command, args, options) {
  const result = spawnSync(command, args, { stdio: "inherit", ...options });
  if (result.status !== 0) {
    throw new Error(`${command} ${args.join(" ")} failed (${result.status})`);
  }
}

// Resolves once the process prints READY; rejects if it exits first.
function startNode(name, args, env) {
  const child = spawn("erl", ["-noshell", ...args], {
    env: { ...process.env, ...env },
    stdio: ["pipe", "pipe", "pipe"],
  });
  let output = "";
  return new Promise((resolveReady, reject) => {
    const timer = setTimeout(
      () => reject(new Error(`${name} did not start in 60 s:\n${output}`)),
      60_000,
    );
    const onData = (chunk) => {
      output += chunk.toString();
      if (process.env.E2E_VERBOSE) process.stdout.write(`[${name}] ${chunk}`);
      if (output.includes("READY")) {
        clearTimeout(timer);
        resolveReady(child);
      }
    };
    child.stdout.on("data", onData);
    child.stderr.on("data", onData);
    child.on("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`${name} exited (${code}) before it was ready:\n${output}`));
    });
  });
}

function stop(child) {
  if (!child || child.exitCode !== null) return;
  child.stdin.end(); // Both nodes halt when their stdin closes.
  setTimeout(() => child.exitCode === null && child.kill(), 3000).unref();
}

export default async function globalSetup() {
  if (!existsSync(join(web, "dist", "index.html"))) {
    throw new Error("dist/ is missing: run `npm run build` first (or `npm run e2e`)");
  }
  run("gleam", ["build"], { cwd: controlPlane });

  const beams = mkdtempSync(join(tmpdir(), "gooey-e2e-"));
  const ebins = readdirSync(join(controlPlane, "build", "dev", "erlang")).map((pkg) =>
    join(controlPlane, "build", "dev", "erlang", pkg, "ebin"),
  );
  const erlangDir = join(here, "erlang");
  run("erlc", [
    "-o", beams,
    "-pa", join(controlPlane, "build", "dev", "erlang", "cowboy", "ebin"),
    ...readdirSync(erlangDir).filter((f) => f.endsWith(".erl")).map((f) => join(erlangDir, f)),
    join(controlPlane, "priv", "guest_agent", "gooey_observe.erl"),
    join(controlPlane, "priv", "guest_agent", "gooey_observe_agent.erl"),
  ]);

  const env = {
    E2E_VM: vmId,
    E2E_GUEST_PORT: String(ports.guest),
    E2E_CONTROL_PORT: String(ports.control),
    E2E_NODE_AGENT_PORT: String(ports.nodeAgent),
    E2E_UI_PORT: String(ports.ui),
    E2E_WEB_ROOT: join(web, "dist"),
    DATABASE_URL: process.env.DATABASE_URL ?? "postgres://gooey:gooey@localhost:5433/gooey",
  };

  const appNode = await startNode("app-node", ["-pa", beams, "-eval", "e2e_app_node:main()"], env);
  let controlPlaneNode;
  try {
    controlPlaneNode = await startNode(
      "control-plane",
      [...ebins.flatMap((dir) => ["-pa", dir]), "-pa", beams, "-eval", "e2e_control_plane:main()"],
      env,
    );
  } catch (error) {
    stop(appNode);
    throw error;
  }

  return async () => {
    stop(controlPlaneNode);
    stop(appNode);
  };
}
