// The web e2e suite: `npm run e2e`. One chi (fake model, temp dirs, its own
// ports) per Playwright worker, see support/fixtures.js; a worker's scenarios
// share it serially, and the workers split the scenarios test by test.
// The checkout's playwright.config.js re-exports it, so a bare `npx playwright
// test spec/e2e/...` from the root runs with it too (without it Playwright's
// defaults apply: a 5 s expect timeout, which the stage hand-offs outlast).
// Its paths are absolute for that: Playwright reads a relative one against
// the config file it loaded.
import { availableParallelism } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig, devices } from "@playwright/test";
import { privateIPv4 } from "./support/env.js";

// Local workers: one per two cores (a worker is a browser, a chi web and its
// workers), 12 at most; --workers=N wins. Measured on a 36-core Mac (12 fast
// cores, 2026-12-24): 4 -> 237 s, 8 -> 139 s, 12 -> 109, 108
// and 109 s in a row, no failure.
const LOCAL_WORKERS = Math.min(12, Math.ceil(availableParallelism() / 2));

const HERE = path.dirname(fileURLToPath(import.meta.url));

export default defineConfig({
  testDir: HERE,
  testMatch: "*.spec.js",
  outputDir: path.join(HERE, "../../tmp/e2e/results"),
  workers: process.env.CI ? 2 : LOCAL_WORKERS,
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  // CI only: one retry, so a flake doesn't cost a full rerun. A test that
  // passes on it passes the run but is listed in the job summary as flaky
  // (support/flaky_summary.js; docs/testing.md, Flakes). Local runs: none.
  retries: process.env.CI ? 1 : 0,
  // CI only: stop after 10 tests failed both tries, so a broad break (chi
  // won't start) reports within the job's 15 minutes instead of retrying
  // everything into a cancel. A test that passes on its retry doesn't count
  // (Playwright counts a test once it failed its last try).
  maxFailures: process.env.CI ? 10 : 0,
  timeout: 30_000,
  expect: { timeout: 10_000 },
  reporter: process.env.CI
    ? [
        ["list"],
        ["html", { outputFolder: path.join(HERE, "../../tmp/e2e/report"), open: "never" }],
        [path.join(HERE, "support/flaky_summary.js")],
      ]
    : [["list"]],
  use: {
    ...devices["Desktop Chrome"],
    trace: "retain-on-failure",
  },
  // chromium: every scenario but the LAN's and the proxy's (a running turn
  // is in #turnStage, then handed off into #history).
  projects: [
    { name: "chromium", testIgnore: ["lan.spec.js", "proxy.spec.js"] },
    // chi web --web-host lan, reached at the LAN address: the access token.
    // On a machine without a private IPv4, chi web on loopback only: the
    // LAN tests skip and the participant journey runs on loopback (lan.spec.js).
    { name: "lan", testMatch: "lan.spec.js", use: { lan: !!privateIPv4() } },
    // chi web behind an auth proxy (support/pod_proxy.rb, web.public_url).
    { name: "proxy", testMatch: "proxy.spec.js", use: { authProxy: true, ignoreHTTPSErrors: true } },
  ],
});
