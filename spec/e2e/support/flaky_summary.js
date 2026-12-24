// CI's flaky-test report for the e2e suite (playwright.config.js adds it when
// CI is set, beside retries: 1). A test that failed and then passed on its
// retry passes the run; at the end this lists every such test in the job
// summary ($GITHUB_STEP_SUMMARY, stdout without one) under "Flaky: passed on
// retry", and sets the step's `flaky` output ($GITHUB_OUTPUT) to their count,
// so the workflow uploads their traces. With none, it writes nothing.
// docs/testing.md (Flakes).
import fs from "node:fs";
import path from "node:path";

export default class FlakySummary {
  onBegin(config, suite) {
    this.shard = config.shard;
    this.suite = suite;
  }

  onEnd() {
    const flaky = this.suite.allTests().filter((test) => test.outcome() === "flaky");
    if (flaky.length === 0) return;

    const shard = this.shard ? ` ${this.shard.current}/${this.shard.total}` : "";
    const job = (process.env.GITHUB_JOB || "local") + shard;
    const lines = ["### Flaky: passed on retry", "", `Job: ${job} · ${flaky.length} test(s)`, "", "| Test | Where |", "|---|---|"];
    for (const test of flaky) {
      const title = test.titlePath().filter(Boolean).join(" › ");
      const where = `${path.basename(test.location.file)}:${test.location.line}`;
      lines.push(`| ${cell(title)} | \`${cell(where)}\` |`);
    }
    const text = lines.join("\n") + "\n";

    console.log(text);
    if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, text);
    if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `flaky=${flaky.length}\n`);
  }

  printsToStdio() {
    return false;
  }
}

function cell(text) {
  return text.replaceAll("|", "\\|");
}
