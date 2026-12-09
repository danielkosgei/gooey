// Bundles the Gleam app (already compiled by `gleam build` to
// build/dev/javascript) into dist/, the directory the control plane serves
// with CONTROL_PLANE_WEB_ROOT: dist/index.html and dist/assets/.
import { build } from "esbuild";
import { cpSync, mkdirSync, rmSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const dist = join(root, "dist");

rmSync(dist, { recursive: true, force: true });
mkdirSync(join(dist, "assets"), { recursive: true });

await build({
  stdin: {
    contents: 'import { main } from "./build/dev/javascript/web/web.mjs"; main();',
    resolveDir: root,
    sourcefile: "entry.mjs",
  },
  bundle: true,
  format: "esm",
  minify: true,
  sourcemap: true,
  target: "es2020",
  outfile: join(dist, "assets", "app.js"),
  logLevel: "warning",
});

cpSync(join(root, "static", "index.html"), join(dist, "index.html"));
cpSync(join(root, "static", "app.css"), join(dist, "assets", "app.css"));
