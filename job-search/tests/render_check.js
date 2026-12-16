// Runs the logic part of every canvas file (the class Component inside <script type="text/x-dc">) on its data block, without the
// canvas runtime: DCLogic is replaced by a stub. Checks that renderVals() returns values and that every {{name}} the markup uses at
// the top level is among them. It proves the data and the logic fit together; it does not draw the page.
"use strict";
const fs = require("fs"), path = require("path"), vm = require("vm");
function check(file) {
  const html = fs.readFileSync(file, "utf8");
  const m = html.match(/<script type="text\/x-dc"[^>]*>([\s\S]*?)<\/script>/);
  if (!m) throw new Error(file + ": no x-dc script");
  const ctx = { console, Math, Date, JSON, Intl, Number, String, Array, Object, Set, Map, isNaN, isFinite, parseFloat, parseInt };
  vm.createContext(ctx);
  vm.runInContext("class DCLogic { constructor() { this.state = {}; this.props = {}; } setState(s) { Object.assign(this.state, s); } }\n" + m[1] + "\nthis.Component = Component;", ctx);
  const c = new ctx.Component();
  const vals = c.renderVals();
  if (!vals || typeof vals !== "object") throw new Error(file + ": renderVals() returned no object");
  const markup = html.slice(0, m.index).replace(/<style[\s\S]*?<\/style>/g, "");
  // Top-level names only: the ones inside a loop (<x-for>, "r.company") belong to the loop item.
  const loopNames = new Set([...markup.matchAll(/\bas="([A-Za-z_$][\w$]*)"/g)].map(x => x[1]).concat(["true", "false", "null"]));
  const used = new Set([...markup.matchAll(/\{\{\s*([A-Za-z_$][\w$]*)\s*\}\}/g)].map(x => x[1]).filter(n => !loopNames.has(n)));
  const missing = [...used].filter(n => !(n in vals));
  return { file: path.basename(file), values: Object.keys(vals).length, used: used.size, missing };
}
module.exports = { check };
if (require.main === module) {
  let bad = 0;
  for (const f of process.argv.slice(2)) { const r = check(f); console.log(JSON.stringify(r)); if (r.missing.length) bad = 1; }
  process.exitCode = bad;
}
