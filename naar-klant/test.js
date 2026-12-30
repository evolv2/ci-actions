// Runs the real scripts of naar-klant against a fake curl:
//   node --test naar-klant/test.js
// Which version may go to a customer, and what is sent there.
"use strict";
const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { describe, test } = require("node:test");

const HERE = __dirname.replaceAll("\\", "/");
const [OLD, MID, NEW, SIDE] = ["a", "b", "c", "d"].map((c) => c.repeat(40));
const LINE = [OLD, MID, NEW]; // dev, oldest first
const v = (sha) => `1.62.0-5-g${sha.slice(0, 7)}-dev`; // a repository with tags
const bare = (sha) => `${sha.slice(0, 7)}-dev`; // one without

const CURL = `#!/usr/bin/env bash
exec node "$FAKE_DIR/reply.cjs" "$@"
`;
const REPLY = `
const fs = require("fs");
const dir = process.env.FAKE_DIR, args = process.argv.slice(2);
const w = JSON.parse(fs.readFileSync(dir + "/world.json", "utf8"));
const url = args.find((a) => a.startsWith("https://"));
fs.appendFileSync(dir + "/argv", args.join(" ") + "\\n");
const out = (r) => process.stdout.write((r.raw ?? JSON.stringify(r.body ?? {})) + "\\n" + (r.code ?? 200));
const full = (s) => w.shadow[s] ?? (s === "dev" ? w.SIDE : w.tags[s] ?? [...w.LINE, w.SIDE].find((c) => c.startsWith(s)));
const app = (e) => url.includes("/publishes?") ? (e.publishesReply ?? { body: { publishes: e.publishes } })
  : url.includes("/versions?") ? (e.versionsReply ?? { body: { versions: e.versions } })
  : { code: e.code, body: { installed: e.installed ?? true, version: e.version } };
let m;
if (args.includes("POST")) {
  const at = args.indexOf("--data-binary");
  fs.copyFileSync(args[at + 1].slice(1), dir + "/sent.json");
  out(w.publish);
} else if (url.includes("/publishes/")) {
  const n = fs.existsSync(dir + "/polls") ? Number(fs.readFileSync(dir + "/polls", "utf8")) : 0;
  fs.writeFileSync(dir + "/polls", String(n + 1));
  out(w.polls[Math.min(n, w.polls.length - 1)]);
} else if (url.startsWith("https://test.example")) out(app(w.test));
else if (url.startsWith("https://klant.example")) out(app(w.klant));
else if (url.endsWith("/git/ref/heads/dev")) out({ code: w.refCode, body: { object: { sha: w.LINE.at(-1) } } });
else if ((m = url.match(/\\/commits\\/(.+)$/))) out(full(m[1]) ? { body: { sha: full(m[1]) } } : { code: 422 });
else if ((m = url.match(/\\/compare\\/(.+)\\.\\.\\.(.+)$/))) {
  const [i, j] = [w.LINE.indexOf(m[1]), w.LINE.indexOf(m[2])];
  const status = m[1] === m[2] ? "identical" : i < 0 || j < 0 ? "diverged" : j > i ? "ahead" : "behind";
  out(w.compareCode && m[1] !== m[2] ? { code: w.compareCode } : { body: { status } });
} else out({ code: 404 });
`;

async function run(script, world, env, cwd) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "naar-klant-")).replaceAll("\\", "/");
  try {
    fs.writeFileSync(`${dir}/curl`, CURL);
    fs.chmodSync(`${dir}/curl`, 0o755);
    fs.writeFileSync(`${dir}/reply.cjs`, REPLY);
    fs.writeFileSync(`${dir}/out`, "");
    fs.writeFileSync(`${dir}/argv`, "");
    fs.writeFileSync(`${dir}/world.json`, JSON.stringify({ LINE, SIDE, shadow: {}, tags: {}, ...world }));
    // The PATH is set inside bash, so it also holds on Windows.
    const child = spawn("bash", ["-c", 'PATH="$(cd "$FAKE_DIR" && pwd):$PATH"; . "$SCRIPT"'], {
      cwd: cwd ?? dir,
      env: { ...process.env, FAKE_DIR: dir, SCRIPT: `${HERE}/${script}`, GITHUB_OUTPUT: `${dir}/out`, RUNNER_TEMP: dir, APP_ID: "app", ...env },
    });
    let log = "";
    child.stdout.on("data", (d) => { log += d; });
    child.stderr.on("data", (d) => { log += d; });
    const code = await new Promise((done, stop) => child.on("close", done).on("error", stop));
    const read = (f) => fs.existsSync(`${dir}/${f}`) ? fs.readFileSync(`${dir}/${f}`, "utf8") : "";
    const out = Object.fromEntries(read("out").trim().split("\n").filter(Boolean).map((l) => l.split("=")));
    return { code, log, sha: out.sha, version: out.version, argv: read("argv"), sent: read("sent.json") && JSON.parse(read("sent.json")) };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

const passed = (name, list = LINE) => [...list].reverse().map((s) => ({ version: name(s), status: "succeeded" }));
const pick = ({ test: t = {}, klant = {}, ...rest } = {}, env = {}) => run("kies-versie.sh", {
  test: { version: v(NEW), versions: [], publishes: passed(v), ...t },
  klant: { version: v(MID), publishes: [], ...klant }, ...rest,
}, {
  NS: "klant", EVA_URL: "https://klant.example", KLANT_KEY: "sleutel-klant", TEST_URL: "https://test.example",
  TEST_KEY: "sleutel-test", GH_TOKEN: "sleutel-github", GITHUB_API_URL: "https://api.example", GITHUB_REPOSITORY: "evolv2/app",
  SWITCH: "aan", COMMIT: "", TERUG: "false", OPNIEUW: "false", EVENT: "workflow_dispatch", REF: "refs/heads/dev",
  DEFAULT_BRANCH: "dev", ACTOR: "tester", ...env,
});
const goes = (r, sha, name = v) => {
  assert.equal(r.code, 0, r.log);
  assert.equal(r.sha, sha, r.log);
  assert.equal(r.version, name(sha));
  // The release manager reads which version went where from this exact line.
  assert.match(r.log, new RegExp(`^::notice::${name(sha).replaceAll(".", "\\.")} \\(${sha.slice(0, 7)}\\) goes to klant\\.$`, "m"));
};
const refused = (r, why) => {
  assert.equal(r.code, 1, r.log);
  assert.equal(r.sha, undefined, r.log);
  assert.match(r.log, why);
};

describe("which commit", { concurrency: 6 }, () => {
  test("a chosen commit goes out although dev has moved on", async () => goes(await pick({ klant: { version: v(OLD) } }, { COMMIT: MID }), MID));
  test("a short sha works", async () => goes(await pick({}, { COMMIT: NEW.slice(0, 8) }), NEW));
  test("without a commit it is what runs on the test installation", async () => goes(await pick(), NEW));
  test("a repository without tags", async () =>
    goes(await pick({ test: { version: bare(NEW), publishes: passed(bare) }, klant: { version: bare(OLD) } }, { COMMIT: MID }), MID, bare));
  test("a build on a tag names no commit: the platform's record does", async () => {
    const test = { version: "1.63.0-dev", versions: [{ version: "1.63.0-dev", commit_sha: NEW }], publishes: [{ version: "1.63.0-dev", status: "succeeded" }] };
    goes(await pick({ test }), NEW, () => "1.63.0-dev");
    goes(await pick({ test }, { COMMIT: NEW }), NEW, () => "1.63.0-dev");
    refused(await pick({ test: { ...test, versions: [] } }), /commit of 1\.63\.0-dev could not be read/);
  });
  test("not on dev is refused, also with a tag named dev on it", async () => refused(await pick({}, { COMMIT: SIDE }), /is not on dev/));
  test("a head of dev that cannot be read is refused", async () => refused(await pick({ refCode: 404 }), /head of dev/));
  test("a hex branch name does not stand in for a commit", async () =>
    refused(await pick({ shadow: { [NEW.slice(0, 7)]: OLD } }, { COMMIT: NEW.slice(0, 7) }), /does not resolve/));
  test("anything that is not a commit is refused", async () => refused(await pick({}, { COMMIT: "dev; echo x" }), /is not a commit/));
});

describe("passed on the test installation", { concurrency: 6 }, () => {
  test("never ran there: refused", async () => refused(await pick({ test: { publishes: [] } }, { COMMIT: NEW }), /not in the last 100/));
  test("the newest publish decides", async () => {
    const publishes = [{ version: v(NEW), status: "rolled_back" }, { version: v(NEW), status: "succeeded" }];
    refused(await pick({ test: { publishes } }, { COMMIT: NEW }), /did not pass/);
    refused(await pick({ test: { publishes } }), /did not pass/);
  });
  test("a build of another branch does not count", async () =>
    refused(await pick({ test: { publishes: [{ version: `1.62.0-5-g${NEW.slice(0, 7)}-fix-x`, status: "succeeded" }] } }, { COMMIT: NEW }), /not in the last 100/));
});

describe("never back by accident", { concurrency: 6 }, () => {
  test("older than the customer runs: refused, unless chosen", async () => {
    refused(await pick({}, { COMMIT: OLD }), /is older than/);
    goes(await pick({}, { COMMIT: OLD, TERUG: "true" }), OLD);
  });
  test("another line is refused", async () => refused(await pick({ klant: { version: v(SIDE) } }), /does not contain everything/));
  test("a release at the customer is compared by its tag", async () => {
    const tags = { "tags/v1.62.0": MID };
    goes(await pick({ tags, klant: { version: "1.62.0" } }), NEW);
    refused(await pick({ tags, klant: { version: "1.62.0" } }, { COMMIT: OLD }), /is older than/);
  });
  test("a version without a known commit is refused", async () => refused(await pick({ klant: { version: "latest" } }), /commit is not known/));
  test("a comparison that fails is refused", async () => refused(await pick({ compareCode: 500 }), /could not be compared/));
  test("a customer that cannot be read is refused, also with terug", async () => refused(await pick({ klant: { code: 502 } }, { TERUG: "true" }), /HTTP 502/));
});

describe("a 200 without the list is a failed read", { concurrency: 6 }, () => {
  const empty = { body: {} };
  test("publishes at the customer", async () => refused(await pick({ klant: { publishesReply: empty } }), /without a list of publishes/));
  test("publishes on the test installation", async () => refused(await pick({ test: { publishesReply: empty } }), /without a list of publishes/));
  test("versions", async () => refused(await pick({ test: { versionsReply: { body: { versions: null } } } }), /without a list of versions/));
  test("a page instead of JSON", async () => refused(await pick({ klant: { publishesReply: { raw: "<html>" } } }), /without a list of publishes/));
});

describe("who may start it", { concurrency: 6 }, () => {
  for (const SWITCH of ["pauze", "dicht", "", "Aan"]) {
    test(`switch '${SWITCH}' closes the customer`, async () => refused(await pick({}, { SWITCH }), /is closed/));
  }
  test("a customer only from the default branch", async () => refused(await pick({}, { REF: "refs/heads/fix/x" }), /default branch/));
  test("our own test installation is always open", async () => {
    const r = await pick({}, { EVA_URL: "https://test.example", COMMIT: OLD, TERUG: "true", SWITCH: "dicht", REF: "refs/heads/fix/x" });
    goes(r, OLD);
  });
  test("not on a schedule", async () => refused(await pick({}, { EVENT: "schedule" }), /started by hand/));
  test("a missing key is refused", async () => refused(await pick({}, { KLANT_KEY: "" }), /key/));
});

describe("at the customer", { concurrency: 6 }, () => {
  test("what already runs is not published again", async () => {
    const r = await pick({ klant: { version: v(NEW) } });
    assert.equal(r.code, 0, r.log);
    assert.equal(r.sha, "");
  });
  test("a version that failed there before needs opnieuw", async () => {
    const klant = { publishes: [{ version: v(NEW), status: "rolled_back" }] };
    refused(await pick({ klant }), /failed at klant before/);
    goes(await pick({ klant }, { OPNIEUW: "true" }), NEW);
  });
  test("an answer cannot start a workflow command", async () => {
    const r = await pick({ klant: { version: "x\n::add-path::/tmp" } });
    refused(r, /commit is not known/);
    assert.doesNotMatch(r.log, /^::add-path/m);
  });
  test("no key on a command line", async () => assert.doesNotMatch((await pick()).argv, /sleutel/));
});

describe("publishing", { concurrency: 6 }, () => {
  const accepted = { code: 202, body: { status_url: "/api/apps/app/publishes/p1" } };
  const done = { body: { status: "succeeded" } };
  async function publish(files, world = {}, links = {}) {
    const repo = fs.mkdtempSync(path.join(os.tmpdir(), "naar-klant-repo-"));
    try {
      for (const [name, text] of Object.entries({ "src/lib/wijzigingen.json": '[{"versie":"2","titel":"Nieuw","punten":["een"]}]', ...files })) {
        fs.mkdirSync(path.dirname(path.join(repo, name)), { recursive: true });
        fs.writeFileSync(path.join(repo, name), text);
      }
      for (const [name, target] of Object.entries(links)) {
        fs.mkdirSync(path.dirname(path.join(repo, name)), { recursive: true });
        fs.symlinkSync(target, path.join(repo, name));
      }
      return await run("publiceer.sh", { publish: accepted, polls: [done], ...world },
        { EVA_URL: "https://klant.example", PUBLISH_KEY: "sleutel-klant", VERSION: v(NEW), COMMIT_SHA: NEW, POLL_SECONDS: "0" }, repo);
    } finally {
      fs.rmSync(repo, { recursive: true, force: true });
    }
  }
  const manifest = (m) => ({ "eva-app.manifest.json": JSON.stringify(m) });

  test("sends the manifest with its prompts, and waits until it runs", async () => {
    const big = "p".repeat(200_000); // more than one argument may hold
    const r = await publish({
      ...manifest({ $schema: "../x", agents: [{ agent_id: "a", system_prompt_file: "agents/a.md" }, { agent_id: "b" }], triggers: [{ key: "t", task_template_file: "agents/t.md" }] }),
      "agents/a.md": big, "agents/t.md": "taak",
    }, { polls: [{ body: { status: "rolling_out" } }, { code: 502 }, done] });
    assert.equal(r.code, 0, r.log);
    assert.deepEqual([r.sent.version, r.sent.image_tag, r.sent.commit_sha, r.sent.rollout, r.sent.wait], [v(NEW), v(NEW), NEW, true, false]);
    assert.equal(r.sent.manifest.$schema, undefined);
    assert.equal(r.sent.manifest.agents[0].system_prompt, big);
    assert.equal(r.sent.manifest.agents[1].system_prompt, undefined);
    assert.equal(r.sent.manifest.triggers[0].task_template, "taak");
    assert.match(r.sent.changelog, /v2 — Nieuw\n- een/);
    assert.doesNotMatch(r.argv, /sleutel/);
  });
  for (const file of ["../secret", "/etc/hostname", "agents/gone.md", "agents"]) {
    test(`a prompt at '${file}' is refused before anything is sent`, async () => {
      const r = await publish({ ...manifest({ agents: [{ system_prompt_file: file }] }), "agents/a.md": "x" });
      assert.equal(r.code, 1, r.log);
      assert.equal(r.sent, "");
    });
  }
  test("a link to a file outside the repository is refused", { skip: process.platform === "win32" && "no links without rights" }, async () => {
    const r = await publish(manifest({ agents: [{ system_prompt_file: "agents/link.md" }] }), {}, { "agents/link.md": "/etc/hostname" });
    assert.equal(r.code, 1, r.log);
    assert.equal(r.sent, "");
  });
  test("a rollback is a failure", async () => {
    const r = await publish(manifest({}), { polls: [{ body: { status: "rolled_back", detail: "verify" } }] });
    assert.equal(r.code, 1, r.log);
    assert.match(r.log, /rolled_back: verify/);
  });
  test("registered but not rolled out is a failure", async () =>
    assert.equal((await publish(manifest({}), { publish: { body: { rolled_out: false } } })).code, 1));
  test("a refused publish is a failure", async () => assert.equal((await publish(manifest({}), { publish: { code: 409 } })).code, 1));
  test("the key never goes to another host", async () => {
    const r = await publish(manifest({}), { publish: { code: 202, body: { status_url: "@elders.example/x" } } });
    assert.equal(r.code, 1, r.log);
    assert.doesNotMatch(r.argv, /elders/);
  });
});
