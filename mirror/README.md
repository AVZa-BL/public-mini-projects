# External-drive mirror for macOS

`mirror_external_drives.command` makes one-way, exact mirrors of an authoritative
folder. By default it copies `/Volumes/SSDport CH1/34` at the same time to the `34`
folders on `HDD 2tb` and `AZ`. Either target may be absent. **Files which exist
only on an attached target are deleted.** This is not a bidirectional sync.

## Requirements and installation

1. Keep the script in a stable location and make it executable. In a clone
   of this repository it lives in the `mirror/` folder:
   ```sh
   cd mirror
   chmod +x mirror_external_drives.command
   ```
2. Check which rsync macOS will use. Recent macOS releases may provide
   `openrsync` rather than GNU rsync; the continuous-integration tests use
   GNU rsync 3.x only, so the built-in macOS variant is not automatically
   tested. Each log records the rsync path and its first help line. Verify on
   the Mac with:
   ```sh
   command -v rsync; rsync --version | head -n 2
   STARTUP_DELAY_SEC=0 DRYRUN=1 ./mirror_external_drives.command; echo "exit=$?"
   ```
   If an option is rejected, install GNU rsync (`brew install rsync`) and pass
   it explicitly, e.g. `RSYNC_BIN=/opt/homebrew/bin/rsync` (Apple silicon) or
   `/usr/local/bin/rsync` (Intel).
3. Ensure the source contains at least five top-level items (the default safety
   threshold; `._*` and `.DS_Store` do not count unless
   `COPY_APPLE_METADATA_FILES=1`, because the mirror leaves them out), and create
   the `34` folder on each target before the first run.

## Drive Mirror app (macOS)

`app/` holds a native macOS app, **Drive Mirror.app**, that wraps the script:
you pick the source and one to four targets (**Add target**) from the mounted drives, press
Start, and watch two progress bars (all targets, and the current one with
files, bytes and ETA), a line per target with its result, the script's log,
and a final verdict: completed, completed with warnings, failed or stopped.
The app runs the very same `mirror_external_drives.command`, bundled inside
it at build time, so every safety rule in this guide applies unchanged.

### Install and first launch

1. Download `Drive-Mirror-<version>.zip` from the latest `mirror-v…` entry on
   the [releases page](https://github.com/AVZa-BL/public-mini-projects/releases) and
   unzip it (double-click). Move `Drive Mirror.app` to Applications.
2. The app is signed ad hoc, not notarized, so macOS blocks the first launch
   of a downloaded copy. Open it once from the Finder, dismiss the dialog,
   then go to **System Settings > Privacy & Security**, scroll to the
   message about Drive Mirror and click **Open Anyway**. Alternatively, in
   Terminal:
   ```sh
   xattr -dr com.apple.quarantine "/Applications/Drive Mirror.app"
   ```
3. On the first run macOS asks whether Drive Mirror may access files on
   removable volumes. Allow it; rsync runs as part of the app and needs it.

To build the app yourself instead (no download, no quarantine), install the
Xcode Command Line Tools (`xcode-select --install`) and run, from a clone:

```sh
mirror/app/build_app.sh            # version from the latest mirror-v* tag
open "mirror/app/build/Drive Mirror.app"
```

`build_app.sh --help` lists the options (`--version`, `--build`, `--arch
arm64` for a faster single-architecture build, `--zip`). The Command Line
Tools are enough: the sources deliberately avoid the SwiftUI property
wrappers that the macOS 27 SDK implements as macros (`@State` and
relatives), because their plugin ships only inside Xcode. When Xcode is
installed but the Command Line Tools are selected, the script uses Xcode's
toolchain automatically. If a build ever stops with "plugin for module
'SwiftUIMacros' not found", either install Xcode and run
`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`, or
remove the macro-backed wrapper from the code.

### Using it

- **Source / Target 1 / Target 2**: the volumes mounted under `/Volumes`,
  refreshed automatically when a drive is plugged in or ejected. Target 2
  can be "None". A remembered drive that is not mounted shows "(not
  mounted)"; the source must be mounted to start, an unmounted target is
  skipped exactly as the script does.
- **Mode**: *Mirror* (the default) makes each target an exact copy of the
  source. *Append* instead adds files from any folder you choose with
  **Choose Folder…** (on a drive or on the Mac) to each target folder, but
  only the files and subfolders that the target does not have yet: a file
  whose path already exists on the target is left as it is, even if its size
  or date differs, and nothing on a target is deleted. See "Appending from a
  folder" below.
- **Folder**: the folder mirrored from the source and written to the same
  folder on each target (`34` by default). The same safety rules as
  `SOURCE_SUBFOLDER` apply. In Append mode it is only the folder on each
  target.
- **Dry run**: runs the preflight scans only and changes nothing; the button
  reads "Preview (Dry Run)".
- **Deletion limit**: `MAX_DELETE`; a scan that would delete more real files
  than this refuses the target.
- **Start Mirror** first runs a preview (the same as Dry run) and then shows
  each drive's plan: files and size to copy and deletions, or why a drive
  will be skipped ("not mounted", "refused: more deletions than the
  deletion limit allows"), plus how many source files cannot be opened.
  **Start Mirror** in that sheet starts the real run, which scans again
  before it changes anything; **Cancel** changes nothing. The preview costs
  one extra scan per target.
- **Stop**: Stop terminates the script, rsync and the pty
  wrapper; the script's exit trap releases its lock, and the drives stay
  consistent because rsync only replaces a file after it has been copied
  completely. Quitting the app during a run asks first.
- **Open Log / Show Log Folder**: the app's logs are in
  `~/Library/Logs/Drive Mirror/` (one `mirror_<timestamp>.log` per run, the
  same content as a script run).

What the indicators mean: the overall bar counts finished targets; the
current bar is indeterminate during the preflight scan and during the
deletion phase, and shows the copy percentage (by bytes) during a transfer.
A target ends as *mirrored*, *mirrored, with skipped files* (rsync status 23
or 24: the known unreadable entries), *failed*, or *not mounted, skipped*.
The final verdict is "completed" only when the script reported `SUCCESS`
without any warning line; "completed with warnings" otherwise; "failed" when
the script exited non-zero.

The app's own choices are remembered between launches (drives, folder,
deletion limit). The window footer and the About panel show the app
version; `Drive Mirror.app/Contents/MacOS/DriveMirror --version` prints it,
and `--self-test` checks the bundled output parser against a sample run.

### Versions and releases

The app's version is the project's GitHub tag: `mirror-vX.Y.Z`. The
workflow `.github/workflows/mirror-app.yml` runs only for changes under
`mirror/`:

- every pull request runs the Linux checks (shell syntax, ShellCheck, the
  Info.plist, the icon set, the Swift core tests);
- a pull request that changes `mirror/app/` or the workflow also builds the
  app on a macOS runner and attaches the zip to the workflow run;
- every merge to `main` builds the app with the mirror script of that commit,
  bumps the patch number of the latest `mirror-v…` tag (`#minor` or
  `#major` in the pull-request title bumps the minor or major number
  instead), pushes the tag and publishes a GitHub Release with the zip.

So a pull request that does not touch `mirror/` publishes nothing, and one
that does yields a new app version whose bundled script matches `main`.

### Source layout

```
app/
  Sources/Core/   parser, progress model, configuration: Foundation only,
                  compiled and tested on Linux in CI
  Sources/App/    SwiftUI window, script runner, volume list (macOS only)
  Tests/CoreTests/main.swift   the core checks (plain Swift, no XCTest)
  build_app.sh    builds and signs the .app, bundles the script, zips it
  next_version.sh next version from the mirror-v* tags (test_next_version.sh)
  make_icon.py    renders AppIcon.iconset (pure Python; --check in CI)
  Info.plist      bundle metadata with __VERSION__/__BUILD__ placeholders
```

The app parses specific lines of the script's output (listed in
`CODEX_HANDOFF.md`, "Output contract with the app"); change those formats
only together with `app/Sources/Core` and its sample run.

## Choosing which drive is the source

Any of the three drives can be the source; the other two are then the mirrors.
**Every launch started by hand asks which drive is the source** (double-click
either `.command` file, or run it in Terminal): the menu shows which drives
are mounted, asks for confirmation, and then runs the mirror with that
assignment. There is no need to edit the defaults in the script.

```sh
./mirror_external_drives.command          # asks, then mirrors
./select_source_and_mirror.command        # the same menu, standalone
```

```text
Drive Mirror: which drive is the SOURCE (the authoritative copy)?
The other two drives become mirrors; files that exist only on them are DELETED.

  1) SSDport CH1     [mounted]
  2) HDD 2tb         [mounted]
  3) AZ              [not mounted]

Enter 1, 2 or 3 (or q to quit): 2
SOURCE : HDD 2tb/34  [mounted]
MIRROR : SSDport CH1/34  [mounted]
MIRROR : AZ/34  [not mounted]
```

A mirror that is not mounted is skipped, as always. For automation, pass the
choice and skip the confirmation; every other mirror setting passes through:

```sh
SOURCE_CHOICE=2 ASSUME_YES=1 DRYRUN=1 ./select_source_and_mirror.command
./select_source_and_mirror.command "HDD 2tb"      # name instead of number
```

The menu lists the three drives configured in the mirror script. Runs without
a terminal (automation) use the configured defaults and never ask;
`ASK_SOURCE=0` does the same for an interactive run. Started standalone, the
selector takes its drive names from `DRIVE_A`, `DRIVE_B`, `DRIVE_C` (defaults
`SSDport CH1`, `HDD 2tb`, `AZ`) and the folder from `SUBFOLDER` (default `34`).

## Appending from a folder

`APPEND_FROM` switches the script from an exact mirror to an append: the
absolute folder it names (anywhere, not only a drive under `/Volumes`) is
copied into each target folder with `rsync --ignore-existing` and no delete
option. A path that already exists on the target is skipped whatever its
size or date, so nothing is overwritten; nothing is deleted, Apple metadata
sidecars included; no version record is written, because the target is then
not a mirror of the source. The deletion limit and `MIN_SOURCE_ITEMS` do not
apply, and the source drive settings are ignored.

```sh
DRYRUN=1 APPEND_FROM="$HOME/Movies/new clips" ./mirror_external_drives.command   # preview
APPEND_FROM="$HOME/Movies/new clips" ./mirror_external_drives.command
```

Before any target is changed, the script checks in a scratch folder that this
rsync really leaves an existing file alone with `--ignore-existing`, and
refuses to run otherwise. It also refuses a target folder inside the source
folder, and a source that is the whole startup disk. Apple's `openrsync` (and
rsync 2.6.9) apply `--ignore-existing` to files only: a source *folder* or
*link* would replace a target file of the same name. So a target that has
such a file is refused before rsync runs, with the paths listed; rename or
move them and append again. A target folder where the source has a file is
kept by every rsync. After each target the script checks that every source
file is now a file there (`verification: all <n> source file(s) are on the
target`) and names the ones that are not. Existing folders are never
replaced, but `rsync -a` still gives them the source folder's modification
date (and, on APFS or HFS+ drives, its permissions).

## Version records

After every real sync (not a dry run, and only when at least one mirror
succeeded) the script records a consecutive version number **one level above
the mirrored folder**, i.e. at the drive root, on the source drive and on each
drive that received the sync:

```text
/Volumes/HDD 2tb/34.mirror-version.txt     current version (overwritten each sync)
/Volumes/HDD 2tb/34.mirror-history.log     one line per sync, appended
```

The current-version file looks like this:

```text
version=12
date=2026-09-27 21:05:33
source=HDD 2tb/34
role=mirror
files=2189
videos=2119
bytes=790157504019
size=790.2 GB
mirrors=SSDport CH1=ok, AZ=not-mounted
```

`role` is `source` on the drive that was the source and `mirror` on the
others; `videos` counts files with a video extension (`VIDEO_EXTENSIONS`,
case-insensitive), `files` all regular files, and `bytes`/`size` their total.
All three always exclude Apple metadata sidecars (`._*`, `.DS_Store`), even
with `COPY_APPLE_METADATA_FILES=1`. The next number is one above the highest
version found on the source or on a mirror that was mounted for the run, so
numbering stays consecutive when another drive becomes the source with the
selector; a drive that is not mounted (or a stale folder left under
`/Volumes`) is never consulted. Because the files sit outside the `34` folder, they are never
mirrored: each drive keeps its own. To see which version a drive holds:

```sh
cat "/Volumes/AZ/34.mirror-version.txt"
```

Set `VERSION_RECORDS=0` to disable the records.

## Current exFAT deployment

The configured source and both targets may be exFAT. exFAT is writable by
macOS, but mount format alone is not proof that a particular target directory
accepts creates and deletes. A normal run performs a temporary create/remove
probe inside each configured target folder before invoking rsync.

Formatting a target erases its folders. Recreate the deliberately configured
subfolder before the first run:

```sh
mkdir -p '/Volumes/HDD 2tb/34'
```

Confirm in Finder or `mount` that `HDD 2tb` is the intended mounted volume
before running that command.

Run it from Terminal or double-click it in Finder:

```sh
./mirror_external_drives.command
```

When started automatically the script waits eight seconds for disks to
mount (`STARTUP_DELAY_SEC`); an interactive run skips that wait. It verifies
actual macOS mount points, refuses volume-root or empty-source operation, and prevents concurrent
runs. Output is displayed live and saved under
`~/Projects/public-mini-projects/mirror/` (next to the script; `*.log` is git-ignored);
logs older than 90 days are removed. Per-file progress is off by default to
keep logs compact; set `SHOW_PROGRESS=1` to show it. An interactive run pauses before its window
closes; redirected or automated runs never pause.

## Result and exit status

All mounted targets are copied at the same time (`PARALLEL_TARGETS=0`: one after another). One success plus one
failure exits successfully but prints a prominent warning. No mounted targets,
an invalid source, or failure of every attempted target exits nonzero. Review
the timestamped log after any warning or error.

Preview deletions without changing a target:

```sh
DRYRUN=1 ./mirror_external_drives.command
```

## Progress during a transfer

The safety scan before each transfer measures what will be copied and prints a
plan:

```text
INFO: TARGET1 plan: 2000 file(s), 312.4 GB to copy; 3 deletion(s).
```

During the transfer, every file rsync starts copying is prefixed with the
overall progress: percentage of bytes already copied, file number, bytes
copied so far and total, and an estimated time remaining based on the speed
so far:

```text
[ 37% | 812/2000 | 115.2 GB/312.4 GB | ETA 25m 10s] >f+++++++++ AR/video 812.mp4
```

A final `PROGRESS:` line gives the files and bytes copied and the elapsed time.
It claims files as copied only when rsync finished without errors, or when
the only failure is the known set of unopenable source entries (then it says
how many were skipped); otherwise it reports the transfer as incomplete and
points to rsync's error messages, because a file rsync had started may not
have been copied completely.
rsync names each file as it starts copying it, so the percentage advances as
each file finishes and a single very large video holds it still while it
copies; set `SHOW_PROGRESS=1` to also see rsync's per-file progress.

Sizes use decimal units (1 GB = 1,000,000,000 bytes), the same as Finder and
rsync's own statistics.

Apple's `openrsync` (the `rsync` shipped with recent macOS) does not flush its
output line by line when writing into a pipe, so progress lines would arrive
in batches of a few kilobytes. The script therefore runs the transfer inside a
pseudo-terminal using macOS's `script` command, which delivers each line at
once; `script` passes rsync's exit status through unchanged. GNU rsync 3.1+
is asked for line-buffered output with `--outbuf=L` instead. Non-ASCII names
that rsync prints with `\#ooo` escapes (openrsync does this for parts of
accented characters and typographic quotes even in a UTF-8 locale) are decoded
byte-wise, so those files count in the plan and the progress.

When rsync cannot itemize its output (for example some `openrsync` builds), it
lists plain paths instead. The deletion count shown in the plan then treats
every line starting with `deleting ` as a deletion, so a file really named
like `deleting x.mp4` can raise that number by one. This is deliberate: the
same count enforces `MAX_DELETE`, and over-counting can only make that limit
stricter. Files unchanged since the last mirror are not counted, so
a rerun shows `plan: 0 file(s)`.

## Unreadable source entries and partial results

Before transferring, the script lists source entries that appear in a directory
listing but cannot be opened. On macOS 15+ the exFAT driver does this for some
names with accented characters stored in decomposed Unicode form. Such entries
are printed as warnings; rsync skips them and any existing target copy is left
untouched.

A partial rsync result (status 23 or 24) is accepted immediately when that scan
found unopenable entries. Otherwise it is retried (24 is often a file renamed
or removed mid-run) and accepted with a warning only on the last attempt. After
each successful target, the script compares regular-file counts of source and
target and warns on a mismatch.

### Rename to safe name (app)

After a run, the app lists each source file it could not open, with a
**Rename to safe name…** button. The rename touches only the source drive and
only after one confirmation that shows the old name, the new name and the
folder. The new name is the composed (NFC) spelling of the old one, with any
byte that is not valid UTF-8 replaced by `_`; if the old name is already
composed, accents are dropped instead (`é` → `e`).

It refuses, and changes nothing, when the file is not strictly inside the
mirrored source folder, when the folder cannot be listed, when no entry or more
than one entry matches the name, when the file opens normally (not a ghost),
when no safer spelling exists, or when the new name is already taken. The
rename itself is a single `rename(2)` call; the app then checks that the new
name opens and says so.

The next mirror copies the file under its new name. If a target still holds a
copy under the old name, that copy is deleted there, and it counts toward the
deletion limit.

Not yet proven on a real ghost: none could be produced on macOS 27 (its exFAT
driver stores composed and decomposed names as one name and refuses invalid
UTF-8), and the drive this was built for had none left when it was scanned.
If macOS cannot look the old name up at all, the rename fails with the file
system's error and nothing changes; use the helper scripts below instead.

To remove the known unopenable entries, mount the drive on another OS and run
`delete_ghost_files.sh` (Linux) or `delete_ghost_files.ps1` (Windows) against
its `34` folder. Both scripts delete fixed, hard-coded file names; read them
before running.

## What the output shows

Every copied file and every deletion of a real file is listed. Directory
timestamp updates (`.d..t....`) are hidden and replaced by a count, because on
an exFAT drive they run into the hundreds and hide the useful lines. Apple
metadata sidecars (`._*`, `.DS_Store`) never appear in rsync's output at all:
they are excluded on both sides, and the number the script removes from the
target after the transfer is printed on its own line.

## Deletion limit

An exact mirror deletes whatever is missing from the source. If the source is
incomplete (an accidental delete, or a damaged exFAT directory that still lists
some folders), that would propagate to every attached backup. Each scan
therefore counts the target deletions it would perform and refuses the target
when the count exceeds `MAX_DELETE` (default `1000`). Apple metadata sidecars
(`._*` and `.DS_Store`) are never user content, so with the default policy
rsync neither copies nor deletes them and they do not count toward the limit;
the script removes them from the target after the transfer instead, with no
cap, so a drive full of stale sidecars never blocks a sync. They are purged
before the real transfer, so a target-only directory that held nothing but
sidecars is empty when rsync deletes it (or replaces it with a file of the
same name), and again afterwards for any created meanwhile; a directory left
empty by that is removed too. If a directory on the target still blocks a
file the source has, the target is reported as failed with the path to
remove. With
`COPY_APPLE_METADATA_FILES=1` they are part of the data and do count. The
target is left unchanged, the refusal is not retried, and the log names the
count. When rsync supports it, the real transfer also receives
`--max-delete` as a backstop in case the source changes after the scan; since
rsync only deletes real files, that backstop is exactly `MAX_DELETE`.

Keeping sidecar deletion out of rsync matters on a Mac: macOS creates one
sidecar per file on an exFAT target *while* the real transfer runs, which the
dry-run scan can never see. With `--delete-excluded` those thousands of
deletions hit rsync's backstop (status 25) and cost a retry on every run.

After confirming the deletions are intended, rerun once with a higher limit:

```sh
DRYRUN=1 MAX_DELETE=5000 ./mirror_external_drives.command   # preview
MAX_DELETE=5000 ./mirror_external_drives.command
```

`MAX_DELETE=0` forbids all deletions of real files: the real transfer then
runs without any delete option, so nothing is deleted even if the source
changes after the scan. `MAX_DELETE=none` disables the limit. Apple metadata
sidecars are outside the limit in every mode: with the default policy the
script removes any that remain on a mirrored target after the transfer, with
no cap.

## Safety scan before changes

For a normal run, each target first receives an rsync dry-run using the same
source, destination, metadata policy, and deletion policy as the real transfer.
If that scan fails, the script does not start a mutating rsync command for that
attempt. The exception is a *partial* result (rsync status 23 or 24: some source
files could not be read or vanished): the deletion limit is still enforced on
that scan, and the real transfer then proceeds so everything readable is
mirrored. The bounded retry policy applies to the complete scan-plus-transfer
attempt.

Exact-mirror deletion uses `--delete-after`, so target-only entries are handled
after the transfer phase rather than before it. Ordinary source files are never
automatically excluded to hide a read or enumeration error. An explicit
`DRYRUN=1` performs one preview per target and skips the temporary write probe.

## Configuration

Defaults can be overridden for one invocation with environment variables:

| Variable | Default | Purpose |
| --- | --- | --- |
| `SOURCE_VOLUME_NAME` | `SSDport CH1` | Source volume name |
| `SOURCE_SUBFOLDER` | `34` | Relative source folder |
| `TARGET1_VOLUME_NAME` | `HDD 2tb` | First target volume |
| `TARGET1_SUBFOLDER` | `34` | First relative target folder |
| `TARGET2_VOLUME_NAME` | `AZ` | Second target volume |
| `TARGET2_SUBFOLDER` | `34` | Second relative target folder |
| `TARGET3_VOLUME_NAME` | empty (unused) | Third target volume |
| `TARGET3_SUBFOLDER` | `34` | Third relative target folder |
| `TARGET4_VOLUME_NAME` | empty (unused) | Fourth target volume |
| `TARGET4_SUBFOLDER` | `34` | Fourth relative target folder |
| `PARALLEL_TARGETS` | `1` | Copy to all targets at the same time; `0` copies one after another (set it if the source is a spinning disk) |
| `STARTUP_DELAY_SEC` | `8` | Mount-settling delay for non-interactive runs (skipped when started by hand) |
| `MIN_SOURCE_ITEMS` | `5` | Required top-level source items (not counting `._*` and `.DS_Store` unless `COPY_APPLE_METADATA_FILES=1`) |
| `DRYRUN` | `0` | Set to `1` for an rsync preview |
| `PAUSE_AT_END` | `1` | Set to `0` to disable interactive pause |
| `COPY_APPLE_METADATA_FILES` | `0` | Set to `1` to copy Apple sidecars and supported extended attributes |
| `RSYNC_RETRIES` | `2` | Retries after a failed rsync attempt |
| `RSYNC_RETRY_DELAY_SEC` | `2` | Seconds between rsync attempts |
| `MAX_DELETE` | `1000` | Maximum target deletions per run; `none` disables |
| `LOG_DIR` | `~/Projects/public-mini-projects/mirror` | Log directory |
| `SHOW_PROGRESS` | `0` | Set to `1` for per-file rsync progress |
| `LOG_RETENTION_DAYS` | `90` | Delete `mirror_*.log` older than this; `0` keeps all |
| `VERSION_RECORDS` | `1` | Write `<folder>.mirror-version.txt` / `.mirror-history.log` at the drive roots; `0` disables |
| `VIDEO_EXTENSIONS` | `mp4 m4v mov …` | Extensions counted as videos in the version record |
| `RSYNC_BIN` | `rsync` | rsync executable to use |
| `APPEND_FROM` | empty | Absolute folder to append from instead of mirroring (see "Appending from a folder") |

An empty target name leaves that slot unused. No two targets may name the same folder.

A subfolder is a plain relative path of real names below the volume (`34`, `Projects/34`). A script run is refused
before anything is copied if it contains a `.` or `..` part, an empty part (`a//b`), starts with `/`, or contains control
characters: `./` would mean the whole drive, and `..` leaves the folder. A trailing slash is allowed and ignored
(`34/` is `34`).

For example, to increase the mount delay:

```sh
STARTUP_DELAY_SEC=15 ./mirror_external_drives.command
```

The script excludes AppleDouble (`._*`) and `.DS_Store` metadata files by
default. These files are temporary Finder/macOS bookkeeping rather than user
content, and macOS can remove them between rsync's scan and transfer. That race
produces `No such file or directory` followed by `unexpected end of file`.
Existing copies of excluded metadata are also removed from targets. Set
`COPY_APPLE_METADATA_FILES=1` only if those sidecar files and supported extended
attributes are intentionally part of the data set. Extended attributes are not
requested by default because exFAT can represent them as AppleDouble sidecars.

If any other source file is renamed or removed while rsync is reading it, the
script automatically rescans and retries that target twice. Keep applications
from changing the source during a mirror whenever possible. A target is only
marked failed after every configured attempt fails.

## Lock handling

The run lock is the directory `$TMPDIR/drive-mirror-<uid>.lock` holding the
owner's process ID. If a previous run was killed or the Mac lost power, the
next run detects that the recorded process no longer exists (or is no longer a
mirror process) and replaces the stale lock with a warning. A lock without a
readable process ID is always honoured; remove it manually only after
confirming no mirror is running:

```sh
ps ax | grep '[m]irror_external_drives'   # should print nothing
rm -r "${TMPDIR:-/tmp}/drive-mirror-$(id -u).lock"
```

## Timestamps on exFAT

If a second, unchanged run still transfers every file (see "Number of regular
files transferred" in the log), timestamps are not being preserved exactly on
the target filesystem. `man rsync` recommends `--modify-window=1` for such
cases. This has not been observed in this setup and is not enabled by default.

## Recovery after a filesystem error

1. Back up irreplaceable source data.
2. Run Disk Utility First Aid manually on `SSDport CH1`.
3. Confirm `HDD 2tb` is the intended mounted target, then recreate
   `/Volumes/HDD 2tb/34` if formatting removed it.
4. Run `DRYRUN=1 ./mirror_external_drives.command` and require exit status zero.
5. Run `./mirror_external_drives.command` and inspect the new timestamped log.

The script can detect an inconsistent exFAT directory through the rsync safety
scan, but it cannot repair the filesystem. Do not proceed with a real mirror
while the preview returns a source read or enumeration error.

Do not set `ALLOW_FAKE_VOLUMES=1` in production. It exists only so the portable
test suite can emulate `/Volumes` trees without mounting disks.

## Testing

Run these from this `mirror/` folder. Tests use disposable directories and
never touch real volumes:

```sh
bash -n mirror_external_drives.command
./test_mirror_external_drives.sh
```

For the optional static-analysis check, install ShellCheck first. On a Mac with
Homebrew:

```sh
brew install shellcheck
shellcheck --shell=bash mirror_external_drives.command \
  test_mirror_external_drives.sh
```

The repository's GitHub Actions workflow also installs ShellCheck in a clean
Linux runner and performs the syntax, static-analysis, and behavioral checks on
every push and pull request.

The mount-table validation branch is macOS-specific and therefore is not
exercised by the portable Linux tests.

The app has its own checks (`.github/workflows/mirror-app.yml` runs them for
changes under `mirror/`):

```sh
app/test_next_version.sh                      # version bumping
python3 app/make_icon.py --check              # icon set is up to date
swiftc -module-name CoreTests app/Sources/Core/*.swift app/Tests/CoreTests/main.swift -o /tmp/core-tests && /tmp/core-tests
app/build_app.sh --arch arm64                 # macOS only: build and sign the app
"app/build/Drive Mirror.app/Contents/MacOS/DriveMirror" --self-test
```
