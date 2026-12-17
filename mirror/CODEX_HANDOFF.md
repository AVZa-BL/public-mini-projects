# Codex / Work handoff: external-drive mirror

Continue this task as an existing implementation, not a new design.

## User goal

Maintain one authoritative source folder and up to two external-drive mirrors. The implementation started on Windows using Robocopy and has now been ported to macOS.

## Current macOS configuration

- SOURCE volume: `SSDport CH1`
- SOURCE subfolder: `34`
- TARGET1 volume: `HDD 2tb`
- TARGET1 subfolder: `34`
- TARGET2 volume: `AZ`
- TARGET2 subfolder: `34`
- Current filesystem format for all three volumes: exFAT

macOS resolves these as:

- `/Volumes/SSDport CH1/34`
- `/Volumes/HDD 2tb/34`
- `/Volumes/AZ/34`

## Required behavior

1. Source is authoritative; targets are mirrors, not peers.
2. If only TARGET1 is attached, mirror to TARGET1 and succeed.
3. If only TARGET2 is attached, mirror to TARGET2 and succeed.
4. If both are attached, mirror to both at the same time (`PARALLEL_TARGETS=0`: one
   after another). Parallel jobs report through result files; only the parent holds the lock.
5. If neither target is attached/valid, fail safely.
6. If source is missing/invalid, fail safely.
7. Exact mirror semantics: delete target-only files, equivalent to Windows Robocopy `/MIR`.
8. Show live copy progress while executed.
9. Keep timestamped logs.
10. Startup delay exists because the script may eventually be triggered by drive connection and the volume may need time to mount.
11. Pause at the end for interactive/manual runs so results can be read; do not hang non-interactive automation.
12. Validate that configured `/Volumes/<name>` entries are real mounted volumes on macOS, not stale ordinary directories.
13. Refuse direct source/target volume-root mirroring; require a configured subfolder such as `34`.
    The subfolder must be a plain relative path of real names: no `.`, `..` or empty part (`./` is the whole
    drive), no leading `/`, no control character. A trailing slash is dropped. The script (`validate_subfolder`),
    the helper (`subfolder_problem`) and the app (`RunConfiguration.subfolderProblem`) apply this rule to the bytes of
    the folder as written (the helper also trims surrounding spaces and limits the length of a name); the script is
    the one that cannot be bypassed.
14. Prevent concurrent mirror processes.
15. If one attempted target fails but another succeeds, overall status is success-with-warning. If all attempted targets fail, return failure.
16. Prove normal-run destination writeability with a temporary create/remove probe.
17. Run an rsync dry-run safety scan before each mutating transfer attempt.
18. Preserve exact-mirror behavior with `--delete-after`.
19. Never auto-exclude an ordinary source file to suppress a read error.
20. Keep explicit `DRYRUN=1` non-mutating, including no destination probe.
21. Refuse a target whose scan would delete more than `MAX_DELETE` entries
    (default 1000; `none` disables); never retry that refusal.
22. Replace a lock only when its recorded PID is gone or is not a mirror process.
23. Prune `mirror_*.log` files older than `LOG_RETENTION_DAYS` (default 90).
24. rsync status 23/24 is a partial result, not a failure: a partial preflight
    still enforces `MAX_DELETE`, then the real transfer runs. It is accepted at
    once when the source scan found unopenable entries, otherwise only on the
    final attempt. Any other preflight failure still prevents mutation.
25. Report progress: the scan's copy list gives the plan (files, bytes); the
    transfer prefixes each copied file with percent (by bytes), count and ETA.
    Works with itemized (`>f`) and verbose-only rsync output, and decodes
    rsync's `\#ooo` escapes of non-ASCII names byte-wise (`LC_ALL=C sed`;
    macOS sed in a UTF-8 locale rejects openrsync's partially escaped names).
26. Progress needs line-by-line rsync output: request `--outbuf=L` when the
    help lists it (GNU rsync); otherwise on macOS run the transfer under
    `script -q /dev/null` with stdin from /dev/null (openrsync never flushes
    into a pipe; script passes the exit status through) and strip CR from
    lines. `PLATFORM_NAME` overrides `uname -s` and `MOUNT_CMD` overrides
    `/sbin/mount`, so tests can exercise the real mount-table check.
27. After a successful real sync, write a consecutive version record
    (`<subfolder>.mirror-version.txt` + `.mirror-history.log`) at the drive
    root of the source and of every mirrored target: version, date, source,
    role, files, videos, bytes, size, per-mirror outcome; the counts always
    exclude Apple metadata sidecars. Next number = highest found on the source
    or on a target mounted for this run + 1 (unmounted targets, e.g. stale
    folders under /Volumes, are never consulted). Never on dry run, failure,
    an append (`APPEND_FROM`) or `VERSION_RECORDS=0`. Write failures only warn.
28. Output hides directory attribute-only lines (and any sidecar deletion
    rsync still lists; both stay in the scan file, so counts stay exact) and
    prints how many were hidden. The startup delay applies only to
    non-interactive runs.
29. Sidecars are never limited: the scan-side limit ignores them, and the
    purge (default policy, real runs only, no cap) runs twice: before the real
    transfer, so a target-only directory holding only sidecars is empty when
    rsync deletes it or replaces it with a same-named file, and after it, for
    sidecars created meanwhile. The post-transfer purge then removes
    target-only directories left empty (rsync exits 0 on "cannot delete
    non-empty directory"): only paths the source has in no form, only via
    rmdir. A target directory whose source path is now a file is never
    pruned: it is reported, the target counts as failed (no SUCCESS, no
    version record) and the user is told to remove that directory and rerun.
30. rsync never deletes sidecars: with the default policy they are excluded
    on both sides without `--delete-excluded`, so the `--max-delete` backstop
    is exactly MAX_DELETE (plus any sidecar deletion the scan still listed,
    normally 0). Reason (log of 2026-10-01): macOS creates one sidecar per
    file on an exFAT target during the real transfer, invisible to the
    dry-run scan; with `--delete-excluded` they hit the backstop (status 25)
    and forced a retry on every run.
31. The app never bypasses the script: it runs the bundled copy of
    `mirror_external_drives.command` with `MIRROR_SELECTED=1 ASK_SOURCE=0
    STARTUP_DELAY_SEC=0 PAUSE_AT_END=0 SHOW_PROGRESS=0`, the chosen
    `SOURCE/TARGET1/TARGET2_VOLUME_NAME`, one `*_SUBFOLDER` for all three,
    `DRYRUN`, `MAX_DELETE` (`0` in append mode), `APPEND_FROM` (always set,
    empty for a mirror) and `LOG_DIR=~/Library/Logs/Drive Mirror`. "No
    second target" is passed as the volume name `(none)`, which the script
    reports as not mounted and skips. Stop sends SIGTERM to the script and
    to every descendant (rsync runs under the pty wrapper), so the EXIT trap
    releases the lock.
32. The app's verdict follows the script: exit status != 0 is "failed";
    exit 0 with the `SUCCESS:` summary and no WARNING line, rsync error or
    partial target is "completed"; anything else is "completed with
    warnings". The app version equals the `mirror-vX.Y.Z` tag; a merge to
    main bumps the patch number unless the merge message contains `#minor`
    or `#major`.
33. `app/Sources/App` must build with the Command Line Tools alone: none of
    the SwiftUI property wrappers that the macOS 27 SDK implements as macros
    (`@State`, `@Binding`, `@Environment`, `@FocusState`, `@AppStorage` and
    relatives; their plugin, SwiftUIMacros, ships only inside Xcode). Use
    `ObservableObject` classes with `@StateObject`, `@ObservedObject`,
    `@EnvironmentObject` and `@Published`, which are plain property
    wrappers. CI greps the sources (comments excluded) for the forbidden
    wrappers; `build_app.sh` prefers Xcode's toolchain when one is installed
    and explains the error otherwise.
34. `APPEND_FROM=<absolute folder>` is an append, not a mirror: rsync `-a
    --ignore-existing` with no delete option and no `--max-delete`; no
    sidecar purge, no version record, no `MIN_SOURCE_ITEMS` check, no source
    mount check. Never overwrite or delete on a target: a scratch probe must
    show that the rsync leaves an existing file alone, and a target where a
    source folder or link meets a non-folder (or any existing path, for a
    link) is refused before rsync runs, because openrsync's
    `--ignore-existing` covers regular files only. A target folder inside
    the source, or a source resolving to `/`, is refused. Verification checks
    that every source file is a file on the target.

## Output contract with the app

`app/Sources/Core/OutputParser.swift` recognises these lines of the script's
output; `SampleRun.swift` holds a full example and the Linux test program
checks each form. Change a format only together with the parser, the sample
and the tests:

- `Drive Mirror started at <time>` / `Drive Mirror finished at <time>`
- `Log: <path>`
- `INFO: Scanning source for entries that are listed but cannot be opened...`
- `WARNING: <n> source entr(y/ies) cannot be opened ...` (indented
  `WARNING:   <path>` lines are continuation, not warnings)
- `--- Mirroring to <LABEL>: <path> ---` (`--- Appending to ...` with `APPEND_FROM`)
- `INFO: <LABEL> preflight scan; ...`
- `INFO: <LABEL> plan: <n> file(s), <size> to copy; <d> deletion(s).`
- `INFO: <LABEL> real transfer started at ...`
- `[<pct>% | <started>/<plan> | <done>/<total> | ETA <eta>] <itemized line>`
- `PROGRESS: <LABEL> ...` (transfer summary)
- `WARNING: <LABEL> rsync exited with status <s> on attempt <a> of <m>; retrying ...`
- `SUCCESS: <LABEL> mirror completed ...` / `SUCCESS (with warnings): <LABEL>
  mirror completed ...` / `ERROR: <LABEL> mirror ...` (target outcome; `append`
  instead of `mirror` with `APPEND_FROM`)
- `INFO: <LABEL> is not mounted; skipping: <path>`
- `INFO: <LABEL> verification: file counts match.` / `INFO: <LABEL>
  verification: file counts match except <n> known unreadable source file(s).` /
  `WARNING: <LABEL> verification: file counts differ ...`; with `APPEND_FROM`
  `INFO: <LABEL> verification: all <n> source file(s) are on the target[ except
  <k> known unreadable source file(s)].` / `WARNING: <LABEL> verification: <m> of
  <n> source file(s) are not on the target, ...`
- `INFO: Mirror version <n>: ...`
- final line: `SUCCESS: All ...` / `SUCCESS (with warnings): All ...` /
  `WARNING: Mirror completed with warnings: ...` / `ERROR: All attempted
  target mirrors failed ...`; any other `ERROR: ...` is an error, any other
  `WARNING: ...` a warning, `rsync(<pid>): error: ...`, `rsync: ...` and
  `rsync error: ...` are rsync errors.

In a parallel run with two or more mounted targets, every line except the script's
own labelled ones (`INFO: TARGETn …`, `WARNING:`, `ERROR:`, `SUCCESS:`, `PROGRESS:` and
`--- … to TARGETn: …`) is prefixed `TARGETn| `; a file name that contains a label is not one.

## Files

All paths are relative to the `mirror/` folder of the `public-mini-projects` repository;
run commands from there. CI (`.github/workflows/test.yml` at the repository
root) runs with `mirror/` as its working directory.

- `mirror_external_drives.command` — production macOS script. Its default
  drive assignment (source `SSDport CH1`, mirrors `HDD 2tb` and `AZ`) must not
  be hand-edited. Targets are numbered 1-4; an empty name leaves a slot unused.
- `select_source_and_mirror.command` — menu that lets the user pick which of
  the three drives is the source (or `SOURCE_CHOICE`/drive name), the other
  two becoming the mirrors, then runs the production script with
  `MIRROR_SELECTED=1`. The production script itself execs this menu on every
  interactive launch (stdin is a terminal) unless `ASK_SOURCE=0` or
  `MIRROR_SELECTED=1`; non-interactive runs use the defaults.
- `test_mirror_external_drives.sh` — portable behavioral tests using temporary fake volume trees. The macOS-specific mount-point branch cannot be exercised on Linux.
- `README.md` — install and operation instructions.
- `app/` — Drive Mirror.app, a SwiftUI front end that bundles and runs the
  production script (see README, "Drive Mirror app"). `Sources/Core` (parser,
  progress model, configuration) is Foundation-only and tested on Linux with
  `Tests/CoreTests/main.swift`; `Sources/App` is macOS-only. `build_app.sh`
  builds, signs (ad hoc) and zips the app; `next_version.sh` derives the next
  `mirror-vX.Y.Z` from the tags; `make_icon.py` renders `AppIcon.iconset`.
  `.github/workflows/mirror-app.yml` builds the app on macOS for merges to
  main and for pull requests that change `app/`, and publishes a tagged
  GitHub Release on every merge to main that touches `mirror/`.
- `docs/superpowers/` — historical design spec and plan for the exFAT safety
  work; file paths in them predate the move into `mirror/`.

## Implementation details

- Uses Bash compatible with macOS `/bin/bash` 3.2-era syntax (no associative arrays/Bash 4-only features).
- Uses `rsync -a --delete-after --progress --stats` plus supported itemization and human-readable flags.
- Copies AppleDouble files and supported extended attributes only when `COPY_APPLE_METADATA_FILES=1`.
- Gates each normal transfer behind a successful dry-run with the same source, destination, and policy flags.
- User defaults can be overridden with environment variables for testing and automation.
- Default logs: `~/Projects/public-mini-projects/mirror/` (`SHOW_PROGRESS=0` keeps them compact).
- Verified on the user's Mac (log of 2026-09-26): `/usr/bin/rsync` is openrsync
  (protocol 29); it accepts `--itemize-changes` (9-character summaries such as
  `>f+++++++`), `--max-delete`, `--delete-after` and
  `--stats`, but not `--human-readable` or `--outbuf`. It exits 23 for a
  partial transfer and 25 when `--max-delete` stops deletions.
- `app/Sources/Core/GhostRename.swift` — the app's "Rename to safe name…" for source files the run could not
  open. The owner chose an in-app rename on the Mac, which replaces the earlier rule of never renaming source
  entries from automation. Guards: strictly inside the source folder, exactly one matching entry, the file must
  fail to open, the new name must be free; one `rename(2)`, nothing else. Core tests cover the guards on normal
  files; the rename of a real exFAT ghost is unproven (none could be produced on macOS 27).
- `delete_ghost_files.sh` / `.ps1` — one-off helpers that delete four known
  exFAT entries macOS cannot open; run on Linux/Windows, not part of the mirror.
- Defaults: `STARTUP_DELAY_SEC=8`, `MIN_SOURCE_ITEMS=5`, `DRYRUN=0`, `PAUSE_AT_END=1`,
  `MAX_DELETE=1000`, `LOG_RETENTION_DAYS=90`.

## Verified behavior before handoff

Tests cover:

- TARGET1 only -> success and copy.
- TARGET2 only -> success and copy.
- neither target -> nonzero/fail-safe.
- both targets -> both receive source and target-only extra files are deleted.
- source missing -> nonzero/fail-safe.
- unwritable target -> rejected before rsync while another target may continue.
- failed source preflight -> no mutating rsync command for that attempt.
- explicit dry-run -> exactly one non-mutating rsync scan per target.
- default exFAT metadata policy -> no AppleDouble or extended-attribute copy.
- deletion limit -> blocks transfer above the limit, allows it at the limit,
  fails dry-runs above it, can be disabled, rejects invalid values.
- locks -> stale and PID-recycled locks are replaced; a live mirror's lock is kept.
- log retention -> old `mirror_*.log` files are pruned, others kept.
- version records -> written at the drive roots with correct counts, numbering
  continues from the highest known version, skipped on dry run/failure/disabled.
- selector -> chosen drive (by number or name) becomes the source and both
  others are mirrored; DRYRUN passes through; invalid, missing or unconfirmed
  choices are refused non-interactively before anything runs.

Before modifying behavior, rerun:

```bash
bash -n mirror_external_drives.command
shellcheck --shell=bash mirror_external_drives.command \
  test_mirror_external_drives.sh
./test_mirror_external_drives.sh
```

## Current safety invariants

- The app's Start Mirror runs the script twice: first with `DRYRUN=1`
  (`PlanReview` is built from that run's `plan:`, refusal and not-mounted
  lines), then, after one confirmation, the real run. The script itself is
  unchanged by this and still gates its own transfer with a preflight scan.

- `mirror_external_drives.command` is the only implementation. Do not add
  copies of it elsewhere in the repository; if another entrypoint is ever
  needed, make it a thin `exec` launcher.
- A normal transfer is gated by a successful rsync dry-run using the same paths
  and policy flags.
- Destination writeability is proven by creating and removing a temporary
  directory, not inferred from filesystem type or permission bits.
- Default exFAT runs omit AppleDouble files and extended attributes;
  `COPY_APPLE_METADATA_FILES=1` is the explicit metadata opt-in.
- A freshly formatted target needs its configured `34` folder recreated only
  after confirming the intended volume is mounted.
- Disk Utility First Aid remains a manual prerequisite when source directory
  entries can be listed but not inspected.

## Likely next task

The prior Windows discussion also requested automatic triggering when an external drive is connected. On macOS, implement that separately using a LaunchAgent/`launchd` watcher for `/Volumes` (or an equivalent mount-event mechanism). Keep the mirror script itself idempotent and safety-checking; the trigger should merely invoke it. Ensure repeated mount events cannot cause concurrent copies—the production script already has a lock.
