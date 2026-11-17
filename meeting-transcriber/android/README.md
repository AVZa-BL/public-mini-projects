# Meeting Transcriber for Android

Records a meeting in the room with the phone's microphone and transcribes it on the phone, with a language tag on
every line, in the same text format as `mt.py` and the Mac app ([FORMAT.md](../shared/FORMAT.md)). The audio and the
transcripts leave the phone only when you share them; the app's data is left out of cloud backups and device transfers.
The Tiny model and the voice detector come with the app; the larger speech models and the translation languages are
downloaded, and Google's ML Kit (the translator) sends Google usage data such as the phone model, the
languages and the size of the text translated
([Google's ML Kit data disclosure](https://developers.google.com/ml-kit/android-data-disclosure)).

What it does (version 1):
- Records up to 8 h (4 h by default) with no noise suppression, echo cancelling or gain control (the microphone source
  is `UNPROCESSED` where the phone supports it, else `VOICE_RECOGNITION`). The recording goes on with the screen off.
- Transcribes after the meeting, or live during it when the speed check says this phone is fast enough.
- A speed check on first use picks the model (Tiny is inside the app; Base, Small and Large turbo are downloaded on
  Wi-Fi). Settings > Model shows the figures, lets you choose another model and measures again.
- Translates on the phone with ML Kit into the languages you choose (about 30 MB per language, downloaded once).
- Leaves out what Whisper makes up on noise (subtitle credits, outros), with the rules generated from `mt.py`.
- Shares the transcript, the translations, the audio (WAV, or a smaller M4A copy) and a zip for the Mac app.

What it cannot do:
- Record the other side of a phone call: Android does not let an app hear it. Use it for meetings in the room, or for a
  call played through a laptop speaker in the same room.
- Speakers (who said what), Claude translation, live translation and importing files are not in version 1.

Not tested on a phone yet: this app was built and checked only by CI (the JVM tests, lint, the APK and its signature)
and, once, by its instrumented tests on an x86_64 emulator (API 34): the made-up line filter through Android's own
regular expressions and the Tiny model on the speed-check clip passed, 4 tests of 4 (30 Nov 2026). An emulator says
nothing about an ARM phone's speed, microphone or background limits. The tests below say what to check on a real phone.

## Install the APK

1. In this repository on GitHub (or build the APK yourself, see [Build it yourself](#build-it-yourself)): **Actions** > **Meeting Transcriber Android** > the latest
   green run on `main` > **Artifacts** > `Meeting-Transcriber-Android-<n>`. It downloads as a zip; unzip it to get
   `app-arm-release.apk`. (The app is for 64-bit ARM phones, which is nearly every Android phone since 2017.)
2. Copy the APK to the phone (USB cable, a cloud drive), **or** install it from a computer with `adb`:
   - On the phone: Settings > About phone > tap **Build number** 7 times (this turns on Developer options), then
     Settings > System > Developer options > **USB debugging** on. Connect the cable and allow the computer.
   - On the computer (the Android platform tools give `adb`; on a Mac `brew install android-platform-tools`):
     ```bash
     adb devices                      # the phone must be listed as "device"
     adb install -r app-arm-release.apk
     ```
3. On the phone, open the APK (Files > Downloads). When Android asks, allow the file manager to install apps:
   Settings > Apps > (the file manager) > **Install unknown apps** > Allow. Then tap **Install**.
4. Open **Meeting Transcriber**. Allow the microphone and notifications, and set the battery use to Unrestricted when
   the first screen asks: Settings > Apps > Meeting Transcriber > **App battery usage** > **Unrestricted**. The speed
   check then runs (about a minute with Tiny; larger models are downloaded on Wi-Fi first).
5. Updates: install the new APK over the old one (step 2 or 3). This works only if both APKs are signed with the same
   key, that is when the signing secrets below were set before the first install. Otherwise Android refuses the update:
   share your meetings first (each meeting > Share), then uninstall the old app, then install the new one. Uninstalling
   deletes every meeting on the phone.

The run's summary on GitHub shows `apksigner verify --print-certs` for the APK: two APKs with the same
"Signer #1 certificate SHA-256 digest" install over each other.

## Signing key (once, optional but advised)

These secrets belong to the repository that runs the workflow (a fork has none until you add your own; a build of your
own is signed as [Build it yourself](#build-it-yourself) says). Without them every APK is signed with the build
machine's debug key, which changes from run to run, so every update means uninstalling. With all four, all APKs share
one key.

On a Mac, in Terminal (`keytool` comes with a JDK, e.g. `brew install openjdk@17`, then use
`$(brew --prefix openjdk@17)/bin/keytool`):

```bash
keytool -genkeypair -v -storetype PKCS12 -keystore ~/mt-android.p12 -alias mt -keyalg RSA -keysize 4096 \
  -validity 36500 -dname "CN=Meeting Transcriber"
# keytool asks for a password twice: it is the keystore password and, for PKCS12, also the key's password.
base64 -i ~/mt-android.p12 | pbcopy          # the keystore, as text, on the clipboard
```

Then on GitHub: the repository > **Settings** > **Secrets and variables** > **Actions** > **New repository secret**,
four times:

| Name | Secret |
|---|---|
| `MT_ANDROID_KEYSTORE` | paste the clipboard (the base64 text) |
| `MT_ANDROID_KEYSTORE_PASSWORD` | the password you typed |
| `MT_ANDROID_KEY_ALIAS` | `mt` |
| `MT_ANDROID_KEY_PASSWORD` | the same password |

Keep `~/mt-android.p12` and the password safe (a password manager, a backup): a lost key means one more uninstall.
Never put the keystore or a `keystore.properties` file into the repository; `.gitignore` leaves them out.

The next run of the workflow signs the APK with this key. Check its summary: the "Signer #1 certificate DN" of the APK
must not be `CN=Android Debug`. With any of the four secrets missing or misnamed, the APK is debug-signed, and the
summary names the missing secrets and says "debug-signed".

## Build it yourself

Needs JDK 17, the Android SDK with platform 36, build-tools 36.0.0, NDK 29.0.14206865 and CMake 3.31.5 (Android
Studio's SDK Manager installs them), and git.

```bash
cd meeting-transcriber/android
tools/fetch_whisper_cpp.sh                    # whisper.cpp v1.9.6 into third_party/ (checked by commit)
export ANDROID_HOME="$HOME/Library/Android/sdk"   # where the SDK is (this is Android Studio's place on a Mac)
./gradlew :core:test :app:testArmReleaseUnitTest  # the JVM tests
./gradlew :app:assembleArmRelease             # app/build/outputs/apk/arm/release/app-arm-release.apk
```

The first build downloads the Tiny model and the voice detector from Hugging Face (pinned revisions, checked by
sha256) into the Gradle cache. With `MT_KS`, `MT_KS_PASS`, `MT_KEY_ALIAS` and `MT_KEY_PASS` set (the keystore's path,
its password, the alias, the key's password) the release APK is signed with that key; without them the build warns that
it used the debug key.

Tests:
- `:core:test`: the logic ported from `mt.py` (transcript format, language choice, chunking, the made-up line filter, the
  signs of doubt and their mark (1.20.0),
  the speed check's rules, the model list, meeting folders, the WAV header) against the shared vectors.
- `:app:testArmReleaseUnitTest`: the app's own logic without a phone: the pipeline with a fake engine, the live cut
  rule, the WAV writer and its repair, the resumable checked download against a local server, the export folder and
  the zip for the Mac, the speed check's walk.
- `:app:connectedEmulatorDebugAndroidTest` (an emulator or a phone with USB debugging): the filter through Android's
  own regular expressions (ICU) and the Tiny model transcribing the speed-check clip. They passed once on an x86_64
  emulator with API 34 (4 of 4, 30 Nov 2026). On GitHub they run when the workflow is started by hand: **Actions** >
  **Meeting Transcriber Android** > **Run workflow** > tick **Also run the instrumented tests on an x86_64 emulator
  (API 34)** > **Run workflow**.

## Where the files are

Each meeting is a folder in the app's own storage, shaped like an `mt.py` data folder: `audio.wav` (16 kHz mono
16-bit, 115.2 MB an hour), `transcript.json` once the transcription is complete, `phone.json` (the phone's own record)
and `checkpoint/` while a transcription is unfinished. Transcripts and translations are also kept as text files in the
Mac app's output layout (`Meeting Transcriber/<yy-mm-dd hh>/<name>.transcript.txt`, `<name>.<Language>.txt`). Other
apps reach them only through **Share**.

To move a meeting to the Mac and transcribe it there with the Mac's larger model: the meeting > **Share** > **For the
Mac app (zip)**, send the zip to the Mac, then on the Mac

```bash
unzip ~/Downloads/<yyyyMMdd-HHmmss>-<name>.zip -d "$HOME/Library/Application Support/Meeting Transcriber/data/"
```

and open the Mac app: the meeting is listed as unfinished; press Transcribe.

## Phone tests (only a real phone can check these)

None of these has been run: there was no Android phone. Note the values in brackets.

| # | Test | Steps | Passes when |
|---|---|---|---|
| A1 | Speed check | On Wi-Fi, first use with the clip inside the app | It completes; Settings > Model shows [model chosen], [× real time], [live figure] |
| A2 | No processing | Record 10 s, Stop, open the meeting | The info says `Microphone: UNPROCESSED` (or `VOICE_RECOGNITION`), `Built-in microphone`, and not "processing on" |
| A3 | Long, screen locked | Record 60 min with the phone locked on a table, someone talking at times | Length 1:00:00 ±2 s; Settings > Storage shows about 115 MB for it; no pause note; the transcript covers the hour |
| A4 | Doze | During a recording, with USB debugging: `adb shell dumpsys deviceidle force-idle`, wait 5 min, `adb shell dumpsys deviceidle unforce` | The recorded time kept growing (the timer and the length after Stop) |
| A5 | Live while locked | Live on; lock for 5 min while talking; unlock | [lines arrived during the lock: yes/no]; none is lost after Stop |
| A6 | A call | During a recording, call the phone: (a) decline, (b) accept for 1 min and hang up | (a) nothing or a short pause; (b) `# [hh:mm:ss] Paused here for 1 min … (phone call)` and the recording goes on |
| A7 | Languages | Speak 20 s English, 20 s Russian, 20 s German | Three blocks tagged en, ru, de; no `[xx?]` on clear speech |
| A8 | Made-up lines | Record 2 min of silence and room noise | No subtitle credits or outros; a note says how many lines were left out (or none) |
| A8b | Doubtful lines (1.20.0) | Record 1 min saying "We meet on Monday then." about every 5 s | From the second copy on the lines are grey and read `[doubtful: copy, repeated]` (live and in the meeting); a note says how many lines are marked; Share > Text files has the same marks |
| A9 | Translation | Settings > Translation languages > English > Download; the meeting > Translate to… > English | An English tab, and `<name>.English.txt` with the same times and tags (Share > Text files) |
| A10 | To the Mac | The zip above | The Mac app lists the meeting as unfinished; Transcribe gives a Mac transcript |
| A11 | Battery and heat | Battery % before and after A3 and its transcription | [battery % used], [the meeting's info: thermal] |

With a debug build (`./gradlew :app:installArmDebug`), the files can be listed from a computer:
`adb shell run-as com.github.avza_bl.meetingtranscriber ls -l files/data/`. The release APK does not allow `run-as`.

## Licences

whisper.cpp and ggml: MIT. Whisper models (ggerganov/whisper.cpp on Hugging Face) and Silero VAD 6.2.0
(ggml-org/whisper-vad): MIT. ML Kit: Google's ML Kit terms. The app's About screen lists them too.
