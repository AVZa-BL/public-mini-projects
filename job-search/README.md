# job-search — a dashboard for your job applications

`radar/gen.js` turns a **job-application tracker** (a folder of small JSON files, one per application) into the data of a
two-page dashboard: a **Personal dashboard** (this week, what is next, follow-ups due) and a **Job radar** (the funnel, every
application with its stage, the latest changes). The pages are canvas files (`radar/canvas/*.dc.html`) for a Claude design
canvas; each page comes in a light and a dark version.

**Status:** MVP. In daily use by the author with a nightly refresh; this copy holds only the code and **fictional sample data**
(`sample-db/`). Tests run in CI ([`job-search.yml`](../.github/workflows/job-search.yml)).

```text
job-search/
├── radar/
│   ├── gen.js              <- tracker → data block of every canvas file (Node.js, no dependencies)
│   └── canvas/             <- the four pages (light + dark) and canvas.json (their layout on the canvas)
├── sample-db/              <- a fictional tracker with 10 applications, to try it out
├── tests/                  <- node --test "job-search/tests/test_*.js"
└── db/                     <- put your own tracker here: ignored by git, never committed
```

---

## What it shows

| Page | Contents |
|---|---|
| Personal dashboard | Applications sent and replies per ISO week (13 weeks), this week so far, today's three to-dos (what you owe an interviewer, follow-ups, leads marked *Apply*), the next 14 days (booked interview steps, follow-up windows), time to a rejection, sending by weekday |
| Job radar | Tiles (tracked, reached a conversation, follow-ups due, rejections in the last 7 days), the funnel *Tracked → Got any reply → Invited → Interview held → Offer*, the latest 10 status changes, and a table of every application with its stage, days of silence and the next action |

Rules it applies (from `radar/gen.js`):

- **Follow-up due:** status `applied`, no reply, applied **10 or more days** ago; 30 or more days says "follow up or archive".
- **A reply** is the first `rejected`, `interview`, `offer`, `stalled` or `accepted` entry in the history on or after the
  application day.
- **Interview held** is inferred: more than one interview entry, a decision after the invitation, a stage marked done, or an
  invitation in the past for an application that is no longer at `interview`. It is a guess, not a record.
- **Paused** (`stalled`) applications are listed as open and counted apart ("N paused"); the first tile's caption treats them as
  rejected.

---

## Requirements

| Tool | Why | Install / check |
|---|---|---|
| Node.js 22+ | Runs `gen.js` and the tests (the test command uses a file pattern, new in Node 21; CI uses Node 22) | `brew install node` · check with `node --version` |
| A Claude design canvas | Shows the pages: the `.dc.html` files use the canvas runtime (`support.js`), which is not in this repository | see [Show the pages](#4-show-the-pages) |

---

## How to run

### 1. Try it on the sample data

```bash
cd ~/Projects/public-mini-projects/job-search
cp -r radar/canvas /tmp/my-canvas                       # work on a copy; the committed files hold the sample data
node radar/gen.js sample-db /tmp/my-canvas --tz Europe/Paris
```

It prints one line, such as
`{"ok":true,"files":4,"today":"2026-12-16","tracked":10,"open":4,"stalled":1,"follow_ups":1,"bytes":4675}`.

### 2. Make your own tracker

Create `job-search/db/` (ignored by git) with this layout. Only `applications/` is required.

```text
db/
├── applications/<any-id>.json   <- one file per application; the file name (without .json) is its id
├── candidates/<any-id>.json     <- optional: roles you found but have not applied to
└── meta/state.json              <- optional
```

An application (`sample-db/applications/acme-analytics-senior-data-analyst.json` is a full example):

```json
{
  "company": "Acme Analytics",
  "title": "Senior Data Analyst",
  "status": "interview",
  "confidence": "email",
  "applied_on": "2026-11-20",
  "history": [
    { "date": "2026-11-20", "status": "applied", "note": "Applied on the careers page" },
    { "date": "2026-11-27", "status": "interview", "note": "Recruiter call booked" }
  ],
  "interview_process": {
    "stages": [{ "name": "Case study", "date": "2026-12-18", "state": "booked", "with": "Two analysts" }],
    "next_event": "Case study presentation",
    "next_date": "2026-12-18",
    "you_owe": "Send the slides a day before"
  }
}
```

| Field | Values | Used for |
|---|---|---|
| `company`, `title` | text | names in every list |
| `status` | `applied`, `interview`, `offer`, `accepted`, `stalled` (paused by the employer), `rejected`, `withdrawn` (you declined), `unknown` | the stage, the tiles and the funnel |
| `applied_on` | `YYYY-MM-DD` | the application day (else the first `applied` entry of `history`) |
| `history[]` | `{date, status, note}` | replies, rejections, invitations, the changes list |
| `confidence` | text; `user` or `console` shows the stage as "Applied (you logged)" | how the application was recorded |
| `interview_process` | `stages[] {name, date, state, with}`, `next_event`, `next_date`, `you_owe` | the agenda (stages with state `booked`) and the to-dos |
| `offer_history[]` | `{pct}` (0 to 1); the last one is shown | the *Offer %* column |
| `updated_on`, `next_step`, `outcome_reason` | text | kept with the row |

A candidate: `{"company": "...", "title": "...", "status": "not applied", "decision": "APPLY"}`; candidates with
`decision` `APPLY` and status `not applied` become the to-do "Decide on N leads marked Apply".
`meta/state.json`: `{"last_gmail_check": "2026-12-15T20:00:00Z", "weekly_target": 3}` (the date of your last mailbox check
and a weekly goal; both optional).

A file whose whole content is `{"data": {...}}` is read as its `data` part, so a tracker that wraps its records works too.

### 3. Fill the pages with your data

```bash
cd ~/Projects/public-mini-projects/job-search
node radar/gen.js db /path/to/your/canvas --tz Europe/Paris --since 2026-07-01
```

| Option | Default | Meaning |
|---|---|---|
| `--tz ZONE` | `$TZ`, else `UTC` | the time zone that decides what *today* is (an IANA name such as `Europe/Paris`) |
| `--since YYYY-MM-DD` | the earliest application | applications first dated before this day are left out |
| `--now ISO-TIME` | now | report as of another moment (the tests use it) |

`gen.js` replaces only the text between `/*@DATA*/` and `/*@END*/` in each `*.dc.html` file of the folder. Exit status: 0 when
at least one file was updated, 1 when no file had a data block, 2 for a usage error (then nothing is written).

### 4. Show the pages

The `.dc.html` files are pages of a **Claude design canvas** (an artifact in claude.ai); `canvas.json` places the four pages on
it. To show them, ask Claude in claude.ai to make a design canvas from the files in `radar/canvas/`, for example:

> Make a design canvas from these files and keep them unchanged: Main.dc.html, MainDark.dc.html, JobRadar.dc.html,
> JobRadarDark.dc.html and canvas.json.

The author refreshes the data every evening the same way: a scheduled Claude session updates the tracker from the mailbox,
runs `gen.js` and saves the four files back to the canvas. That session is not part of this repository.

---

## Tests

```bash
node --test "job-search/tests/test_*.js"        # from the repository root
```

They check that the committed pages hold exactly the sample data (so no other data can slip in), the numbers the sample data
gives, that each page's logic runs on its data and finds every value its markup uses (without drawing the page), an empty
tracker, `--since`, `--tz`, and the exit statuses. After changing the sample data or a page, regenerate the committed pages:

```bash
cd job-search && node radar/gen.js sample-db radar/canvas --now 2026-12-15T21:00:00Z --tz Europe/Paris
```

## Limits

- The pages need the canvas runtime; they are not standalone web pages, and no test draws them.
- "Interview held" is inferred (see above). Weeks are ISO weeks; the charts always show the latest 13.
- The tracker is filled by you or by your own automation: nothing here reads a mailbox.

## Licence

MIT, see [LICENSE](../LICENSE).
