// The live supervision tree shows a crash and restart on the watched node
// within 2 seconds of it happening.
//
// Each case does something to a real process on the app node (see
// stack.mjs) and times from just before the command is sent until the
// rendered tree shows the outcome, checked every animation frame. The
// command's own round trip is inside the measured time, so the figure is an
// upper bound.
import { test, expect } from "@playwright/test";
import { control } from "./control.mjs";
import { vmId } from "./stack.mjs";

const budgetMs = 2000;
const timings = [];

const node = (id) => `li.node[data-path$="/${id}"]`;

async function openTree(page) {
  await page.goto("/");
  await page.locator(`button[data-vm="${vmId}"]`).click();
  await expect(page.locator(".status")).toHaveAttribute("data-connection", "live");
  // The first application that is not OTP's own is picked by itself.
  await expect(page.locator('button[data-app="demo"]')).toHaveClass(/selected/);
  await expect(page.locator(node("worker_a"))).toBeVisible();
}

async function attr(page, id, name) {
  return page.locator(node(id)).getAttribute(name);
}

// Runs `command` on the app node and waits until `shown(document)` is true
// in the page; returns how long that took and checks it against the budget.
async function timeUntilShown(page, label, command, shown, arg) {
  const started = Date.now();
  await control(command);
  await page.waitForFunction(shown, arg, { polling: "raf", timeout: 10_000 });
  const ms = Date.now() - started;
  timings.push({ label, ms });
  test.info().annotations.push({ type: "latency", description: `${label}: ${ms} ms` });
  expect(ms, `${label} took ${ms} ms`).toBeLessThan(budgetMs);
  return ms;
}

const restartedAs = ({ selector, oldPid, restarts }) => {
  const el = document.querySelector(selector);
  return (
    el !== null &&
    el.dataset.state === "running" &&
    el.dataset.pid !== "" &&
    el.dataset.pid !== oldPid &&
    el.dataset.restarts === String(restarts)
  );
};

test.beforeEach(async ({ page }) => {
  await openTree(page);
});

test.afterAll(() => {
  if (timings.length === 0) return;
  const sorted = timings.map((t) => t.ms).sort((a, b) => a - b);
  const at = (p) => sorted[Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1)];
  console.log(
    `crash/restart shown after: n=${sorted.length} min=${sorted[0]} ms ` +
      `p50=${at(50)} ms max=${sorted[sorted.length - 1]} ms (budget ${budgetMs} ms)`,
  );
});

test("a killed worker is shown restarted, as a new process", async ({ page }) => {
  const oldPid = await attr(page, "worker_a", "data-pid");
  expect(oldPid).toMatch(/^<\d+\.\d+\.\d+>$/);

  await timeUntilShown(page, "kill worker_a", "KILL worker_a", restartedAs, {
    selector: node("worker_a"),
    oldPid,
    restarts: 1,
  });
  const row = page.locator(node("worker_a"));
  await expect(row).toHaveClass(/recent/);
  await expect(row.locator(":scope > .row .restarts")).toContainText("↻ 1");
  await page.screenshot({ path: test.info().outputPath("tree-after-restart.png"), fullPage: true });
  // Its siblings did not move.
  await expect(page.locator(node("worker_b"))).toHaveAttribute("data-restarts", "0");
  await expect(page.locator(".status [data-restarts-total]")).toHaveAttribute(
    "data-restarts-total",
    /^[1-9]/,
  );
});

test("a killed supervisor is shown restarted with all its children", async ({ page }) => {
  const before = {
    pool: await attr(page, "pool_sup", "data-pid"),
    conn1: await attr(page, "conn_1", "data-pid"),
    conn2: await attr(page, "conn_2", "data-pid"),
  };
  await timeUntilShown(
    page,
    "kill pool_sup",
    "KILL pool_sup",
    ({ before, selectors }) =>
      selectors.every(([selector, oldPid]) => {
        const el = document.querySelector(selector);
        return (
          el !== null &&
          el.dataset.state === "running" &&
          el.dataset.pid !== oldPid &&
          el.dataset.restarts === "1"
        );
      }),
    {
      before,
      selectors: [
        [node("pool_sup"), before.pool],
        [node("conn_1"), before.conn1],
        [node("conn_2"), before.conn2],
      ],
    },
  );
});

test("a child that is stopped is shown down, then back up", async ({ page }) => {
  const oldPid = await attr(page, "parked", "data-pid");
  await timeUntilShown(page, "stop parked", "STOP parked", (selector) => {
    const el = document.querySelector(selector);
    return el !== null && el.dataset.state === "undefined" && el.classList.contains("down");
  }, node("parked"));
  await expect(page.locator(node("parked")).locator(":scope > .row .state")).toHaveText(
    "undefined",
  );

  await timeUntilShown(page, "start parked", "START parked", restartedAs, {
    selector: node("parked"),
    oldPid,
    restarts: 1,
  });
});

test("every one of repeated crashes is shown, each within the budget", async ({ page }) => {
  for (let i = 1; i <= 5; i++) {
    const oldPid = await attr(page, "worker_b", "data-pid");
    await timeUntilShown(page, `kill worker_b #${i}`, "KILL worker_b", restartedAs, {
      selector: node("worker_b"),
      oldPid,
      restarts: i,
    });
  }
});
