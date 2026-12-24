# Meeting Transcriber for the iPhone

Records a meeting in the room with the iPhone's microphone, transcribes it on the phone with a language tag on every
line, translates it offline, and shares files that [`mt.py`](../mt.py) and the Mac app read. The recordings and transcripts
leave the phone only when you share them, and in the iPhone's own iCloud Backup: when iCloud Backup is on, it includes
the meetings ([Backup](#backup)).

- **Speech:** WhisperKit 1.1.1 (Core ML Whisper on the Neural Engine). The model is chosen by a speed check on first use.
- **Format:** the same transcript text and meeting folder as mt.py: [`shared/FORMAT.md`](../shared/FORMAT.md).
- **Translation:** Apple's Translation framework, on the phone.
- **Needs:** iOS 26 or newer. Built with Xcode 27.2 on a Mac with macOS 26.6 or newer.

What it cannot do:
- Record phone calls: iOS does not let an app record a call. Record meetings in the room, or a call played on a
  laptop's speaker in the same room.
- Install without a Mac: you build it yourself with Xcode (below). With a free Apple ID the app stops opening after
  7 days and is installed again from Xcode.

## Install with a free Apple ID

You need the Mac, a USB cable for the iPhone, and an Apple ID. Check the Mac first: Apple menu > About This Mac must
show macOS 26.6 or newer (Xcode 27.2 needs it). If it is older: System Settings > General > Software Update.

1. Install **Xcode 27.2** from the Mac App Store and open it once. It needs the iOS platform support to build for an
   iPhone: **Xcode > Settings… > Components**; if iOS has a **Get** button there, click it and wait for the download.
2. In Xcode: **Xcode > Settings… > Apple Accounts**, and sign in with your Apple Account. Without a paid membership
   Xcode shows its team as a **Personal Team**.
3. In Terminal, install XcodeGen (it writes the Xcode project from [`project.yml`](project.yml)) and get the code.
   With [Homebrew](https://brew.sh):
   ```bash
   brew install xcodegen
   xcodegen --version                     # the project is made for 2.49.0
   git clone <your copy of the repository>
   cd <that folder>/meeting-transcriber/ios
   cp Local.xcconfig.example Local.xcconfig
   ```
4. Find your team ID. It is the `OU=` field of your development certificate, which Xcode makes the first time it signs
   an app. If this prints nothing, do steps 6 to 8 once with the team chosen in Xcode, then come back:
   ```bash
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```
5. Open `Local.xcconfig` in a text editor and fill in both lines, for example:
   ```
   DEVELOPMENT_TEAM = ABCDE12345
   MT_BUNDLE_PREFIX = com.yourname
   ```
   - The app's bundle id becomes `com.yourname.meeting-transcriber`. Keep it the same every time: a free Apple ID
     allows 10 new app ids per 7 days.
   - `Local.xcconfig` is not committed and not published.
6. Make the project and open it:
   ```bash
   xcodegen generate && open MeetingTranscriber.xcodeproj
   ```
7. Connect the iPhone to the Mac with the cable and unlock it; if it asks whether to trust this computer, tap **Trust**.
   Pair it in Xcode's **Device Hub**: open the run destination menu at the top of the Xcode window (the device name
   beside the scheme) and choose **Manage Devices…**, or choose **Xcode > Open Developer Tool > Device Hub**. Select the
   iPhone in the sidebar, click **Pair** if that button appears, and follow the instructions shown there. Then turn on
   Developer Mode on the iPhone: **Settings > Privacy & Security >** under Security, **Developer Mode** on, and tap
   **Restart**; after the restart, swipe up, tap **Enable** and enter the passcode; if a Trust dialog follows, tap **Trust**
   and enter the passcode again ([Apple](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)).
   Developer Mode appears in Settings
   only once pairing has begun, or if the iPhone was paired with a Mac before. If the iPhone is later missing from the
   run destination menu (for example after an iOS update), pair it again the same way.
8. In Xcode, click the project **MeetingTranscriber** in the left column, then the target **MeetingTranscriber** >
   **Signing & Capabilities**. Tick **Automatically manage signing** and choose your Personal Team; if a **Register**
   button appears under Signing, click it. Choose the iPhone in the run destination menu and press **⌘R** (Product >
   Run). The Run button installs an optimised (Release) build.
9. If the iPhone says "Untrusted Developer": **Settings > General > VPN & Device Management >** your Apple ID **> Trust**.
10. For a second iPhone, repeat steps 7 to 9 with it. A free Apple ID allows 3 devices, and at most 3 apps installed
    from it on one device ([Apple](https://developer.apple.com/help/account/basics/about-your-developer-account)). If
    Xcode refuses the install because that number of apps is reached, delete one of your other self-built apps from
    the iPhone and press ⌘R again.
11. **Every 7 days** the app stops opening. Connect the iPhone and press ⌘R again (same bundle id). Your meetings should
    stay: installing over the same bundle id keeps the app's files (not yet tested: test P9 below). Share the important
    ones first anyway.

After a `git pull`, run `xcodegen generate` again before you build: it writes the project and the version from
[`../VERSION`](../VERSION).

### With a paid Apple Developer account (optional)

The Apple Developer Program costs 99 USD a year (Apple's price page was not checked). Its builds keep opening for about
a year, and TestFlight can install them without a cable. With it, use your paid team's ID in `Local.xcconfig` and
build as above. A CI build that signs and uploads to TestFlight is not part of this version.

Compare the two team IDs first: the Personal Team's is the `OU=` of step 4, the paid team's is shown with the
membership in your account on developer.apple.com. If they differ, the iPhone does not install the new build over the
app signed by the Personal Team (iOS refuses an update whose team differs:
[Apple Developer Forums](https://developer.apple.com/forums/thread/126589)), and deleting the app deletes its meetings.
Then, before that build: copy the meetings to the Mac (connect the iPhone, select it in a Finder window, **Files**, the
triangle next to Meeting Transcriber, and drag `data` to a folder on the Mac;
[Apple](https://support.apple.com/en-us/119585)), delete the app from the iPhone, build with the paid team, and drag
`data` back onto Meeting Transcriber in the same **Files** list. If Xcode says that the bundle id is not available to
the paid team, choose another `MT_BUNDLE_PREFIX`.

## Using the app

- **First run:** what the app does, the microphone permission, then the **speed check**. It downloads the models it
  measures (on Wi-Fi by default; up to about 1.35 GB, all four models with their tokenizer files, when none of the
  larger ones is fast enough or when you accept the offer to try a smaller one for live transcription;
  from Hugging Face at one pinned revision, every file checked by its SHA-256), measures each on a 30 s clip in
  English, German and Russian, and chooses the largest model the phone runs fast enough. The first load of a model
  prepares it for the chip and takes a minute or two. "Use my own voice" records 30 s with the microphone instead of
  the clip.
- **Record:** a name (optional), the languages spoken (none chosen: any, recognised per chunk), the translations, live
  transcription (when the speed check allows it), and the limit (4 h, up to 8 h). You can lock the screen. Do not close
  the app from the app switcher: the recording stops there (the next launch repairs the file and notes where it
  stopped). A call or another app pauses the recording, with a note `# [hh:mm:ss] Paused here for … (phone call)`.
- **Stop:** the transcription starts at once. If you leave the app, iOS shows its progress in a Live Activity, with
  Cancel. A transcription that was cut short continues where it stopped (Continue on the meeting).
- **Meeting:** the transcript with its tags, a tab per translation, Translate to…, Transcribe again with…, Rename,
  Delete, and **Share**:
  - **Text files:** `<name>.transcript.txt` and `<name>.<Language>.txt`.
  - **Audio:** `<name>.wav` (16 kHz mono, 115 MB an hour); **Smaller audio copy:** AAC in M4A.
  - **For the Mac app:** `<yyyyMMdd-HHmmss>-<name>.zip`. Unzip it into the Mac app's data folder and the Mac app lists the
    meeting as a recording to transcribe:
    ```bash
    unzip ~/Downloads/<that zip> -d "$HOME/Library/Application Support/Meeting Transcriber/data/"
    ```
- **Settings:** the model (the measured table, the choice, Measure again), translation languages (download a pair:
  iOS asks first), the defaults for new recordings, storage, and About (versions, the model revision, the iPhone's id,
  the last recording's microphone mode).
- **Files app:** On My iPhone > Meeting Transcriber holds `data/` (one folder per meeting, as mt.py's data folder) and
  `Meeting Transcriber/<yy-mm-dd hh>/` (the shared files, as the Mac app's output folder).

### Backup

The meetings (`data/` and `Meeting Transcriber/`) are part of the iPhone's iCloud Backup when iCloud Backup is on; the
downloaded models are not. iCloud Backup holds what is stored on the iPhone and not already synced to iCloud
([Apple](https://support.apple.com/en-us/108770)); without Advanced Data Protection, Apple holds the keys to the backup
([Apple](https://support.apple.com/en-us/102651)). To leave this app out of the backup: **Settings >** your name **>
iCloud > Storage** (or **Manage Account Storage**) **> Backups >** this iPhone, turn off **Meeting Transcriber**, and
tap **Turn Off** ([Apple](https://support.apple.com/en-us/108922)). iCloud then removes the app's data from the backup,
and an iPhone restored or replaced from that backup no longer has the meetings that were not shared. The Android app
keeps its data out of cloud backups and device transfers.

## What is tested where

- **CI** (`swift test` on Linux and `xcodebuild test` on an iOS simulator): the transcript format, the language rule,
  chunking, the made-up line filter, the signs of doubt and their mark (1.20.0), the speed check's choice, the model catalogue, the meeting folder, the recorder's
  file writing with synthetic audio, and the pipeline with a fake engine. A manual run also downloads the tiny model and
  transcribes the clip on the simulator (CPU only); it passed once (30 Nov 2026). The app is built for a device, unsigned.
- **Only your iPhone** proves the microphone, the speed, recording with the screen locked, interruptions, finishing in
  the background, translation and sharing: the tests below.

Run the developer tests yourself:
```bash
swift test --package-path MTCoreKit      # the shared rules, on a Mac or Linux
tools/core_tests.sh                      # the app's pipeline, recorder file and export, without Xcode
xcodebuild test -project MeetingTranscriber.xcodeproj -scheme MeetingTranscriber \
  -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO
```

## Phone tests

Do these on each iPhone. Write down the values in brackets.

| # | Test | Steps | Passes when |
|---|---|---|---|
| P0 | Facts | Settings > General > About: model name and iOS version. In the app: Settings > About | iPhone 15 Pro Max shows iPhone16,2, iPhone 16 Pro Max shows iPhone17,2; [iOS version] is 26.0 or newer |
| P1 | Install | the steps above | the app opens on both |
| P2 | Speed check | on Wi-Fi, first run with the bundled clip | it finishes; note [model chosen], [rtf], [rtf live], [first load s], [thermal]. Expected: Large (turbo) chosen, live available |
| P3 | No processing | record a few seconds, then Settings > About | mode `measurement`, voice processing `off`, input `Built-in Microphone` (or the iPhone's name for it) |
| P4 | Long, screen locked | record 60 min with the iPhone locked on a table, someone talking at times | length 1:00:00 ±2 s; the wav is about 115 MB; no gap note; the transcript covers the hour |
| P5 | Live while locked | live on; lock for 5 min while talking; unlock | [lines came during the lock: yes/no]; if no, after unlocking the record screen says "Live transcription is off: …", and after Stop the job transcribes the rest: the transcript has no gap |
| P6 | Interruption | during a recording: call the iPhone from another phone and (a) decline, (b) accept for 1 min and hang up; (c) open Voice Memos, record 10 s, return to the app | (a) no pause; (b) `# [hh:mm:ss] Paused here for 1 min … (phone call)` and the recording goes on (or "Recording paused by a call. Resume?" is shown); (c) the recording goes on by itself or "Recording paused. Resume?" is shown, and after Resume the transcript has `# [hh:mm:ss] Paused here for … (another app took the microphone)` |
| P7 | Memory entitlement (optional, on a branch) | add `com.apple.developer.kernel.increased-memory-limit` under Signing & Capabilities with the Personal Team, ⌘R | [signing accepted: yes/no] |
| P8 | Finish in the background | Stop a 20 min recording and go to the Home Screen at once | a Live Activity shows the progress; the transcript is done when you come back; [minutes] |
| P9 | 7-day reinstall | when the app no longer opens, ⌘R again | the meetings are all still there |
| P10 | Languages | speak 20 s English, 20 s Russian, 20 s German | three blocks tagged en, ru, de; no `[xx?]` on clear speech |
| P11 | Made-up lines | record 2 min of silence and room noise | no subtitle credits or outros; a note says how many lines were left out, or none was needed |
| P11b | Doubtful lines (1.20.0) | record 1 min saying "We meet on Monday then." about every 5 s | from the second copy on the lines are grey and read `[doubtful: copy, repeated]` (live and in the meeting); a note says how many lines are marked; Share > Text files has the same marks |
| P12 | Translation | Settings > Translation languages: Russian to English, Download; meeting > Translate to… > English | `<name>.English.txt` with the same times and tags |
| P13 | Battery and heat | battery % before and after P4 and its transcription | [battery % used], [thermal max] (meeting > Info) |
| P14 | Quiet speech at a distance | with the iPhone on a table, record 2 min of one person speaking normally 1 m away, then a second meeting of 2 min at 2 m. For each: Share > **Audio** (the meeting's audio.wav as `<name>.wav`) and **Text files** to the Mac, then in `meeting-transcriber/` run `python3 mt.py transcribe ~/Downloads/<name>.wav --out ~/Downloads/mac` (its own folder, so the phone's file is not overwritten) | the phone's `~/Downloads/<name>.transcript.txt` has the sentences of mt.py's `~/Downloads/mac/<name>.transcript.txt` (a stretch of speech missing on the phone, or no speech found, is a fail); [sentences phone / mt.py] at 1 m and at 2 m |
| M1 | To the Mac | Share > For the Mac app > AirDrop; on the Mac unzip as above, open the Mac app | the meeting is listed as unfinished; Transcribe gives a Mac transcript |
| M2 | Text files on the Mac | AirDrop the text files; in `meeting-transcriber/` run `python3 mt.py translate ~/Downloads/<name>.transcript.txt --to German --offline` | mt.py reads the phone's transcript (tags and times kept) and writes `<name>.German.txt` |

If P8 shows no Live Activity, or the job stops when you leave the app, note it: the app then finishes the job when it is
opened again.

For P14, the loudness of each recording shows whether the voice detector's threshold fits. The app counts a 0.1 s
frame as speech when its level is above 3 × the recording's noise floor (its quietest tenth), but never above 0.02 and
never below 0.003. Those two numbers are a first choice, not yet measured on a phone. Run this on the Mac for each
`<name>.wav` and write down the result with P14:

```bash
python3 -c 'import sys,wave,struct,math; w=wave.open(sys.argv[1]); n=w.getnframes(); x=struct.unpack("<%dh"%n, w.readframes(n)); f=[math.sqrt(sum((v/32768)**2 for v in x[i:i+1600])/len(x[i:i+1600])) for i in range(0,n,1600)]; s=sorted(f); print(len(f), "frames,", sum(r>0.02 for r in f), "above 0.02, noise floor (10th percentile)", round(s[len(s)//10],5))' ~/Downloads/<name>.wav
```

## Licences

WhisperKit (argmax-oss-swift 1.1.1): MIT. The Core ML Whisper models (argmaxinc/whisperkit-coreml on Hugging Face):
MIT. Translation: Apple's Translation framework, part of iOS. The app's Settings lists them too.
