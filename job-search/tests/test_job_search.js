// Tests for job-search: node --test "job-search/tests/test_*.js"
"use strict";
const test = require("node:test");
const assert = require("node:assert");
const fs = require("fs"), os = require("os"), path = require("path"), cp = require("child_process");
const { check } = require("./render_check.js");

const ROOT = path.join(__dirname, "..");
const GEN = path.join(ROOT, "radar", "gen.js");
const CANVAS = path.join(ROOT, "radar", "canvas");
const SAMPLE = path.join(ROOT, "sample-db");
// The committed canvas files hold the sample data as of this moment, so that they open with something to show.
const SAMPLE_ARGS = ["--now", "2026-12-15T21:00:00Z", "--tz", "Europe/Paris"];

const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), "job-search-"));
const copyCanvas = () => { const d = tmp(); for (const f of fs.readdirSync(CANVAS)) fs.copyFileSync(path.join(CANVAS, f), path.join(d, f)); return d; };
const run = args => cp.spawnSync(process.execPath, [GEN, ...args], { encoding: "utf8" });
const dataOf = file => { const s = fs.readFileSync(file, "utf8"); return JSON.parse(s.slice(s.indexOf("/*@DATA*/") + 9, s.indexOf("/*@END*/"))); };
const canvases = d => fs.readdirSync(d).filter(f => f.endsWith(".dc.html")).map(f => path.join(d, f));

test("the committed canvas files hold exactly the sample data (run the command in the README after changing either)", () => {
  const d = copyCanvas();
  const r = run([SAMPLE, d, ...SAMPLE_ARGS]);
  assert.strictEqual(r.status, 0, r.stderr);
  for (const f of canvases(d)) assert.strictEqual(fs.readFileSync(f, "utf8"), fs.readFileSync(path.join(CANVAS, path.basename(f)), "utf8"), path.basename(f));
});

test("no company outside the sample data is in a committed canvas file", () => {
  const known = new Set(fs.readdirSync(path.join(SAMPLE, "applications")).map(f => JSON.parse(fs.readFileSync(path.join(SAMPLE, "applications", f), "utf8")).company));
  for (const f of canvases(CANVAS)) for (const row of dataOf(f).table) assert.ok(known.has(row[0]), path.basename(f) + ": " + row[0]);
});

test("the sample data gives the expected numbers", () => {
  const D = dataOf(path.join(CANVAS, "JobRadar.dc.html"));
  assert.strictEqual(D.today, "2026-12-15");
  assert.strictEqual(D.sinceLabel, "12 Aug");
  assert.strictEqual(D.table.length, 10);
  assert.deepStrictEqual(D.funnel.map(x => x[1]), [10, 7, 4, 4, 1]);
  assert.strictEqual(D.radarTiles[2].value, "1");                 // Example Games: 14 days without a reply
  assert.strictEqual(D.main.agenda[0].title, "Acme Analytics: Case study");
  assert.strictEqual(D.main.todos.length, 3);                      // what you owe Acme, a follow-up, one lead marked Apply
});

test("the canvas logic runs on the data and finds every value its markup uses", () => {
  for (const f of canvases(CANVAS)) assert.deepStrictEqual(check(f).missing, [], path.basename(f));
});

test("an empty tracker still gives a canvas that runs", () => {
  const db = tmp(); fs.mkdirSync(path.join(db, "applications"));
  const d = copyCanvas();
  const r = run([db, d, ...SAMPLE_ARGS]);
  assert.strictEqual(r.status, 0, r.stderr);
  for (const f of canvases(d)) { assert.strictEqual(dataOf(f).table.length, 0); assert.deepStrictEqual(check(f).missing, [], path.basename(f)); }
});

test("--since leaves out older applications", () => {
  const d = copyCanvas();
  const r = run([SAMPLE, d, ...SAMPLE_ARGS, "--since", "2026-11-01"]);
  assert.strictEqual(r.status, 0, r.stderr);
  const D = dataOf(path.join(d, "Main.dc.html"));
  assert.strictEqual(D.sinceLabel, "1 Nov");
  assert.strictEqual(D.table.length, 5);
});

test("--tz decides which day is today", () => {
  const d = copyCanvas();
  assert.strictEqual(run([SAMPLE, d, "--now", "2026-12-15T23:30:00Z", "--tz", "UTC"]).status, 0);
  assert.strictEqual(dataOf(path.join(d, "Main.dc.html")).today, "2026-12-15");
  assert.strictEqual(run([SAMPLE, d, "--now", "2026-12-15T23:30:00Z", "--tz", "Europe/Paris"]).status, 0);
  assert.strictEqual(dataOf(path.join(d, "Main.dc.html")).today, "2026-12-16");
});

test("bad arguments stop with status 2 and change nothing", () => {
  const d = copyCanvas();
  const before = fs.readFileSync(path.join(d, "Main.dc.html"), "utf8");
  for (const args of [[], [SAMPLE], [SAMPLE, d, "--tz", "Mars/Olympus"], [SAMPLE, d, "--since", "1 July"], [SAMPLE, d, "--now", "yesterday"]]) {
    assert.strictEqual(run(args).status, 2, JSON.stringify(args));
  }
  assert.strictEqual(fs.readFileSync(path.join(d, "Main.dc.html"), "utf8"), before);
});

test("a canvas folder without a data block is an error", () => {
  const d = tmp(); fs.writeFileSync(path.join(d, "Plain.dc.html"), "<p>no data block</p>");
  assert.strictEqual(run([SAMPLE, d, ...SAMPLE_ARGS]).status, 1);
});
