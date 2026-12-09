// End-to-end: the built UI, served by the real control-plane observe
// listener, watching a real BEAM node (see e2e/stack.mjs). One worker: the
// tests share that node and kill its processes in turn.
import { defineConfig, devices } from "@playwright/test";
import { ports } from "./e2e/stack.mjs";

export default defineConfig({
  testDir: "./e2e",
  globalSetup: "./e2e/stack.mjs",
  workers: 1,
  fullyParallel: false,
  retries: 0,
  timeout: 60_000,
  reporter: [["list"]],
  use: {
    baseURL: `http://127.0.0.1:${ports.ui}`,
    trace: "retain-on-failure",
  },
  projects: [{ name: "chromium", use: { ...devices["Desktop Chrome"] } }],
});
