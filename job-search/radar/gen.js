#!/usr/bin/env node
// gen.js: builds the data block of the "Personal dashboard & Job radar" canvas from a job-application tracker (a folder of JSON files).
// Usage: node gen.js <db dir> <canvas dir> [--now ISO-TIME] [--tz IANA-ZONE] [--since YYYY-MM-DD]
// Reads <db>/applications/*.json, <db>/meta/state.json and <db>/candidates/*.json (see ../README.md for their fields) and rewrites
// the text between /*@DATA*/ and /*@END*/ in every *.dc.html file of <canvas dir>. Nothing else in those files changes.
//   --now    the moment to report for (default: now); fixes the output for tests
//   --tz     the time zone that decides what "today" is (default: the TZ environment variable, else UTC)
//   --since  ignore applications first dated before this day (default: keep them all)
"use strict";
const fs = require("fs"), path = require("path");
const argv = process.argv.slice(2);
const opt = name => { const i = argv.indexOf(name); if (i < 0) return null; const v = argv[i + 1]; argv.splice(i, 2); return v == null ? "" : v; };
const nowOpt = opt("--now"), tzOpt = opt("--tz"), sinceOpt = opt("--since");
const [DB, PROJ] = argv;
if (!DB || !PROJ || argv.length > 2) { console.error("usage: node gen.js <db dir> <canvas dir> [--now ISO-TIME] [--tz IANA-ZONE] [--since YYYY-MM-DD]"); process.exit(2); }
const NOW = nowOpt ? new Date(nowOpt) : new Date();
if (isNaN(NOW)) { console.error("--now: not a date: " + nowOpt); process.exit(2); }
const TZ = tzOpt || process.env.TZ || "UTC";
try { new Intl.DateTimeFormat("en", { timeZone: TZ }); } catch (e) { console.error("--tz: unknown time zone: " + TZ); process.exit(2); }
if (sinceOpt != null && !/^\d{4}-\d{2}-\d{2}$/.test(sinceOpt)) { console.error("--since: expected YYYY-MM-DD, got " + sinceOpt); process.exit(2); }
const DAY = 864e5;
const rd = f => { try { const j = JSON.parse(fs.readFileSync(f, "utf8")); return j && j.data && typeof j.data === "object" && !("company" in j) && Object.keys(j).length <= 3 ? j.data : j; } catch (e) { return null; } };
const str = v => (v == null ? "" : typeof v === "string" ? v : typeof v === "number" ? String(v) : "");
const isDay = s => /^\d{4}-\d{2}-\d{2}/.test(str(s));
const day = s => (isDay(s) ? str(s).slice(0, 10) : null);
const localDay = d => new Intl.DateTimeFormat("sv-SE", { timeZone: TZ, year: "numeric", month: "2-digit", day: "2-digit" }).format(d);
const TODAY = localDay(NOW);
const T0 = Date.parse(TODAY + "T12:00:00Z");
const D = s => Date.parse(s + "T12:00:00Z");
const MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const dm = s => (s ? Number(s.slice(8, 10)) + " " + MON[Number(s.slice(5, 7)) - 1] : "?");
const clip = (s, n) => { s = str(s).replace(/\s+/g, " ").trim(); return s.length > n ? s.slice(0, n - 1).trimEnd() + "…" : s; };

// ---------- load ----------
const apps = [];
const dir = path.join(DB, "applications");
for (const f of fs.readdirSync(dir).filter(f => f.endsWith(".json")).sort()) {
  const a = rd(path.join(dir, f)); if (!a || typeof a !== "object") continue;
  a._id = f.slice(0, -5); apps.push(a);
}
const meta = rd(path.join(DB, "meta", "state.json")) || {};
const firstDay = a => { const h = Array.isArray(a.history) ? a.history.filter(x => x && isDay(x.date)).map(x => day(x.date)).sort() : []; return day(a.applied_on) || h[0] || null; };
const SINCE = sinceOpt || apps.map(firstDay).filter(Boolean).sort()[0] || TODAY;
const sinceLabel = dm(SINCE);

// ---------- per application ----------
const REPLY = new Set(["rejected", "interview", "offer", "stalled", "accepted"]);
const rows = [];
for (const a of apps) {
  const h = (Array.isArray(a.history) ? a.history : []).filter(x => x && isDay(x.date)).map(x => ({ date: day(x.date), status: str(x.status).toLowerCase(), note: str(x.note) })).sort((x, y) => x.date.localeCompare(y.date));
  const applied = day(a.applied_on) || (h.find(x => x.status === "applied") || {}).date || null;
  const first = applied || (h[0] && h[0].date) || null;
  if (!first || first < SINCE) continue;
  const reply = (h.find(x => REPLY.has(x.status) && (!applied || x.date >= applied)) || {}).date || null;
  const rej = h.find(x => x.status === "rejected"), wd = h.find(x => x.status === "withdrawn");
  const st = str(a.status).toLowerCase();
  const decision = st === "rejected" && rej ? rej.date : st === "withdrawn" && wd ? wd.date : null;
  const outcome = st === "rejected" ? "R" : st === "withdrawn" ? "D" : null;
  const iv = h.filter(x => x.status === "interview");
  const invited = iv.length ? iv[0].date : null;
  const last = h.length ? h[h.length - 1].date : (day(a.updated_on) || applied);
  const ip = a.interview_process && typeof a.interview_process === "object" ? a.interview_process : null;
  const held = !!invited && (iv.length > 1 || (decision && decision > invited) || (ip && Array.isArray(ip.stages) && ip.stages.some(s => s && /done|passed|held|completed/i.test(str(s.state)))) || (invited < TODAY && st !== "interview"));
  const oh = Array.isArray(a.offer_history) && a.offer_history.length ? Number(a.offer_history[a.offer_history.length - 1].pct) : null;
  rows.push({ id: a._id, company: str(a.company) || a._id, title: str(a.title), status: st, confidence: str(a.confidence), applied, reply, decision, outcome, invited, held, last, h, ip, offer: Number.isFinite(oh) ? oh : null, next_step: str(a.next_step), outcome_reason: str(a.outcome_reason) });
}
rows.sort((x, y) => (y.last || "").localeCompare(x.last || "") || x.company.localeCompare(y.company));
const isOpen = r => ["applied", "interview", "offer", "stalled"].includes(r.status);
const silent = r => (r.status === "applied" && !r.reply && r.applied ? Math.round((T0 - D(r.applied)) / DAY) : r.last ? Math.round((T0 - D(r.last)) / DAY) : null);

// ---------- weeks: 13 ISO weeks ending with the current one ----------
const isoWeek = t => { const d = new Date(t); d.setUTCHours(0, 0, 0, 0); d.setUTCDate(d.getUTCDate() + 4 - (d.getUTCDay() || 7)); const y = new Date(Date.UTC(d.getUTCFullYear(), 0, 1)); return Math.ceil(((d - y) / DAY + 1) / 7); };
const dow = (new Date(T0).getUTCDay() + 6) % 7;
const monday = Date.parse(TODAY + "T00:00:00Z") - dow * DAY;
const W0 = monday - 12 * 7 * DAY;
const weekNums = Array.from({ length: 13 }, (_, i) => isoWeek(W0 + i * 7 * DAY + 3 * DAY));

// ---------- shared series rows: [applied, reply, decision, outcome, invited, name] ----------
const nameCount = {}; rows.forEach(r => { nameCount[r.company] = (nameCount[r.company] || 0) + 1; });
const nm = r => (nameCount[r.company] > 1 ? r.company + " (" + clip(r.title, 24) + ")" : r.company);
const T = rows.slice().sort((x, y) => (x.applied || x.last).localeCompare(y.applied || y.last)).map(r => [r.applied, r.reply, r.decision, r.outcome, r.invited, nm(r)]);

// ---------- Job radar table ----------
const STAGE = { applied: "Applied (confirmed)", stalled: "Paused/On hold", rejected: "Rejected", withdrawn: "Declined (by me)", interview: "Interview", offer: "Offer", accepted: "Offer", unknown: "No outcome recorded" };
const GROUP = { applied: "Open", interview: "Open", offer: "Open", stalled: "Open", rejected: "Rejected", withdrawn: "Declined", accepted: "Open", unknown: "Unknown" };
const plusDays = (s, n) => new Date(D(s) + n * DAY).toISOString().slice(0, 10);
const action = r => {
  const s = silent(r);
  if (r.status === "applied") return s != null && s >= 30 ? "Follow up or archive (stale)" : s != null && s >= 10 ? "Follow up" : "Wait · follow up from " + dm(plusDays(r.applied || r.last, 10));
  if (r.status === "interview") return clip(r.ip && r.ip.next_event ? r.ip.next_event : "In process · prepare for the next round", 90);
  if (r.status === "offer" || r.status === "accepted") return "Offer · decide";
  if (r.status === "stalled") return "Paused by employer";
  if (r.status === "unknown") return "No outcome recorded · check or archive";
  if (r.status === "withdrawn") return "Declined by you";
  return r.invited ? "Rejected after interview" : "—";
};
const table = rows.map(r => {
  let stage = STAGE[r.status] || "No outcome recorded";
  if (r.status === "applied" && /user|console/i.test(r.confidence)) stage = "Applied (you logged)";
  const s = isOpen(r) ? silent(r) : null;
  return [r.company, clip(r.title, 70), stage, r.applied ? dm(r.applied) : "?", dm(r.last), s, action(r), !r.offer ? "0%" : (r.offer * 100).toFixed(1) + "%", GROUP[r.status] || "Unknown"];
});

// ---------- tiles and funnel ----------
const n = rows.length;
const open = rows.filter(r => ["applied", "interview", "offer"].includes(r.status));
const stalled = rows.filter(r => r.status === "stalled");
const rejected = rows.filter(r => r.status === "rejected");
const unknown = rows.filter(r => r.status === "unknown");
const conv = rows.filter(r => r.invited);
const offers = rows.filter(r => r.status === "offer" || r.status === "accepted" || r.h.some(x => x.status === "offer"));
const followUps = rows.filter(r => r.status === "applied" && silent(r) >= 10).sort((x, y) => silent(y) - silent(x));
const inLast = (s, a, b) => s && T0 - D(s) >= a * DAY && T0 - D(s) < b * DAY;
const r7 = rejected.filter(r => inLast(r.decision, 0, 7)), r7p = rejected.filter(r => inLast(r.decision, 7, 14));
const replied = rows.filter(r => r.reply);
const held = rows.filter(r => r.held);
const radarTiles = [
  { title: "Applications tracked", value: String(n), delta: open.length + " still open" + (stalled.length ? " · " + stalled.length + " paused" : ""), caption: "Since " + sinceLabel + " · " + rejected.length + " rejected · " + unknown.length + " no outcome · paused count as rejected" },
  { title: "Reached a conversation", value: String(conv.length), delta: (n ? Math.round(conv.length / n * 100) : 0) + "% of tracked", caption: (rows.filter(r => r.status === "interview").map(r => r.company).join(", ") || "Nobody") + " in process now · " + offers.length + (offers.length === 1 ? " offer" : " offers") },
  { title: "Follow-ups due", value: String(followUps.length), delta: followUps.length ? clip(followUps.map(r => r.company).join(", "), 70) : "None due", caption: "Applied 10+ days ago, no reply yet" },
  { title: "Rejections, last 7 days", value: String(r7.length), delta: r7.length + " vs " + r7p.length + " the 7 days before", caption: r7.length ? clip(r7.map(r => r.company).join(", "), 90) : "None this week" }
];
const funnel = [["Tracked", n], ["Got any reply", replied.length], ["Invited to screen or interview", conv.length], ["Interview held", held.length], ["Offer", offers.length]];
const names = l => (l.length ? l.map(r => r.company).join(", ") : "nobody");
const funnelDetail = [
  n + " applications tracked since " + sinceLabel + ".",
  replied.length + " of " + n + " got any reply, mostly rejections.",
  conv.length + " invited to a call: " + clip(names(conv), 160) + ".",
  held.length + " interviews held: " + clip(names(held), 160) + ".",
  offers.length ? offers.length + " offer(s): " + names(offers) + "." : "No offers yet."
];

// ---------- changes: the latest dated events ----------
const LABEL = { applied: "Applied", rejected: "Rejected", interview: "Interview", stalled: "Paused", withdrawn: "Withdrawn", offer: "Offer", accepted: "Offer accepted", unknown: "Unknown" };
const ev = [];
rows.forEach(r => r.h.forEach((x, i) => { if (i && x.status === r.h[i - 1].status) return; ev.push({ date: x.date, company: r.company, what: clip(r.title, 40) + " → " + (LABEL[x.status] || x.status), kind: x.status }); }));
ev.sort((x, y) => y.date.localeCompare(x.date));
const changes = ev.slice(0, 10).map(e => ({ company: e.company, what: e.what, date: dm(e.date), kind: e.kind === "rejected" || e.kind === "withdrawn" ? "down" : e.kind === "interview" || e.kind === "offer" || e.kind === "accepted" ? "up" : "new" }));
const changesRange = ev.length ? dm(ev[Math.min(9, ev.length - 1)].date) + " – " + dm(ev[0].date) : "";

// ---------- personal dashboard ----------
const thisWeek = rows.filter(r => r.applied && D(r.applied) >= monday).map(nm);
const lastIv = rows.filter(r => r.invited).map(r => ({ r, d: r.h.filter(x => x.status === "interview").map(x => x.date).filter(d => d <= TODAY).pop() })).filter(x => x.d).sort((x, y) => y.d.localeCompare(x.d))[0];
const ivFuture = rows.some(r => r.ip && day(r.ip.next_date) && day(r.ip.next_date) >= TODAY && r.status === "interview");
const todos = [];
rows.filter(r => r.status === "interview" && r.ip && r.ip.you_owe).forEach(r => todos.push({ label: r.company + ": " + clip(r.ip.you_owe, 80), meta: r.ip.next_date ? "Next: " + dm(day(r.ip.next_date)) : "Interview process" }));
if (followUps.length) todos.push({ label: "Follow up: " + clip(followUps.slice(0, 4).map(r => r.company).join(", "), 70), meta: silent(followUps[followUps.length - 1]) + "–" + silent(followUps[0]) + " days silent" });
const leadCount = (() => { try { return fs.readdirSync(path.join(DB, "candidates")).filter(f => f.endsWith(".json")).map(f => rd(path.join(DB, "candidates", f))).filter(c => c && (str(c.status) || "not applied") === "not applied" && str(c.decision).toUpperCase() === "APPLY"); } catch (e) { return []; } })();
if (leadCount.length) todos.push({ label: "Decide on " + leadCount.length + " lead" + (leadCount.length > 1 ? "s" : "") + " marked Apply", meta: clip(leadCount.slice(0, 3).map(c => str(c.company)).join(", "), 70) });
const agenda = [];
const in14 = s => s && s >= TODAY && D(s) - T0 <= 14 * DAY;
const wd = s => ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][new Date(D(s)).getUTCDay()] + " " + Number(s.slice(8, 10));
rows.forEach(r => {
  if (r.ip) {
    (Array.isArray(r.ip.stages) ? r.ip.stages : []).forEach(s => { const d = day(s && s.date); if (in14(d) && /booked/i.test(str(s.state))) agenda.push({ d, time: wd(d), title: r.company + ": " + clip(s.name, 40), meta: clip(s.with, 60) || "Booked" }); });
    const nd = day(r.ip.next_date); if (in14(nd) && !agenda.some(x => x.d === nd && x.title.indexOf(r.company) === 0)) agenda.push({ d: nd, time: wd(nd), title: r.company + ": next step due", meta: clip(r.ip.next_event, 70) });
  }
  if (r.status === "applied" && r.applied && !r.reply) { const f = plusDays(r.applied, 10); if (in14(f)) agenda.push({ d: f, time: wd(f), title: r.company + ": follow-up window opens", meta: clip(r.title, 50) + " · applied " + dm(r.applied) }); }
});
agenda.sort((x, y) => x.d.localeCompare(y.d));
const rejDays = rows.filter(r => r.outcome === "R" && r.applied && r.decision).map(r => Math.round((D(r.decision) - D(r.applied)) / DAY));
const within14 = rejDays.filter(d => d <= 14).length;

const DATA = {
  today: TODAY, todayLabel: dm(TODAY) + " " + TODAY.slice(0, 4), weekNow: isoWeek(T0), weekday: ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"][new Date(T0).getUTCDay()],
  w0: new Date(W0).toISOString().slice(0, 10), weekNums, rangeLabel: dm(new Date(W0).toISOString().slice(0, 10)) + " – " + dm(TODAY),
  synced: TODAY, syncedLabel: dm(TODAY), since: SINCE, sinceLabel, lastGmail: day(meta.last_gmail_check) ? dm(day(meta.last_gmail_check)) : "", weeklyTarget: Number(meta.weekly_target) || null,
  T, table, radarTiles, funnel, funnelDetail, changes, changesRange,
  main: {
    thisWeek, followUpCount: followUps.length, silent10: followUps.length,
    lastInterview: lastIv ? { date: lastIv.d, company: lastIv.r.company, status: LABEL[lastIv.r.status] || lastIv.r.status } : null, interviewBooked: ivFuture,
    todos: todos.slice(0, 4), agenda: agenda.slice(0, 7), openCount: open.length + stalled.length, total: n, rejWithin14: within14, rejKnown: rejDays.length
  }
};
const block = "/*@DATA*/" + JSON.stringify(DATA) + "/*@END*/";
let done = 0;
for (const f of fs.readdirSync(PROJ).filter(f => f.endsWith(".dc.html"))) {
  const p = path.join(PROJ, f), s = fs.readFileSync(p, "utf8");
  const a = s.indexOf("/*@DATA*/"), b = s.indexOf("/*@END*/");
  if (a < 0 || b < a) continue;
  fs.writeFileSync(p, s.slice(0, a) + block + s.slice(b + 8)); done++;
}
if (!done) process.exitCode = 1;
console.log(JSON.stringify({ ok: done > 0, files: done, today: TODAY, tracked: n, open: open.length, stalled: stalled.length, follow_ups: followUps.length, bytes: block.length }));
