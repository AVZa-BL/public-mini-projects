# Third-party components and their licences

Meeting Transcriber's own code (`mt.py`, the Mac app, the iPhone and Android apps, the tools and tests in this folder) is
licensed under the MIT licence, `Copyright (c) 2026 AVZa-BL`: see [LICENSE](LICENSE). The licence covers only that code.
The one third-party code committed in this folder is the Gradle Wrapper in `android/` (Apache-2.0, [section 7](#7-android-app-android)).
Every third-party part listed below keeps its own licence or terms, and those terms apply to it whether this project bundles
it or downloads it onto your machine.

This page lists what `mt.py`, the Mac app, the iPhone app and the Android app **bundle** (built into the app or the APK from
this folder), **download** (fetched onto your machine at setup or first use) or **call** (a service or a system framework
used at run time), as direct dependencies; packages those pull in are named as **not enumerated**, with a way to list them.
Each licence was read on **1 December 2026** from the primary source linked in its row: the package's PyPI JSON, the
model's Hugging Face API entry or card, the project's own licence file, the binary's own build configuration, or the
publisher's terms page. Where a fact could not be checked it says **not verified**. This page is not legal advice.

**Business use:** NLLB-200, one of the offline translators, is licensed for **non-commercial** use only. See
[Business use](#business-use) for the switch that keeps it out of a business's work.

## Business use

**NLLB-200 (Meta) is licensed under CC-BY-NC 4.0, which does not allow commercial use**
([Hugging Face card](https://huggingface.co/facebook/nllb-200-distilled-1.3B): `license: cc-by-nc-4.0`). Meta's card also calls it
"a research model" that "is not released for production deployment", and says its translations "can not be used as certified
translations". In personal use (the switch off, the default) it is the command line's offline translator, the Mac app's
default offline model on an Intel Mac, and the fallback for the lines Hy-MT3 or TranslateGemma cannot translate.

**For business use, turn on the business-use switch.** It keeps NLLB-200 from being downloaded, loaded or run by any path:

- **Mac app:** tick **Business use** (under *Translate offline*). While it is ticked, the app starts every `mt.py` process
  with `MT_BUSINESS=1` in its environment, and it never starts a job that `mt.py` would refuse for business use:
  - the *Offline model* menu offers Hy-MT3 and TranslateGemma only; an earlier choice of NLLB-200 is used as Hy-MT3;
  - on an Intel Mac, before the setup, or when the setup's Apple-GPU step failed, nothing translates offline. A recording is
    then transcribed without a translation when you stop it; the window says so before you start, and the result says so
    again. Files, an unfinished recording's *Transcribe* or *Continue*, and a stored meeting's *Translate* are not started
    while *Translate offline* and a language to translate to are both chosen. Untick *Translate offline* to translate with Claude;
  - a language the offline model cannot produce, or a name that is not in the offline language menu (one typed before
    1.10.6, or Latin, which only Claude translates), keeps Start disabled; one chosen during a recording is left out of
    its final pass, and the result names it;
  - the tick cannot change while a recording or a job runs, because a process keeps the use it started with. Started with
    `MT_BUSINESS` set to anything but `0` or an empty value in its environment (`launchctl setenv MT_BUSINESS 1`), the
    app shows the tick on, and it cannot be unticked.
- **Command line:** `export MT_BUSINESS=1` (PowerShell: `$env:MT_BUSINESS = "1"`), or add `--business` to the command. Every
  command that can translate or fetch a translator takes it: `transcribe`, `translate`, `record`, `show`, `call`, `follow` and
  `prepare`. For example:

  ```bash
  MT_BUSINESS=1 python3 mt.py transcribe call.m4a --to English --offline --translator hy
  python3 mt.py record --name weekly --live --to German --offline --translator gemma --business
  python3 mt.py transcribe call.m4a --to English --business       # translation with Claude: unaffected
  ```

While the switch is on:

1. **An offline translation by NLLB-200 is refused before any work starts** (before a recording begins, before any audio is
   decoded), with exit code 2 and this message on stderr. This happens when `--offline` is given and the translator is NLLB:
   `MT_TRANSLATOR` unset or `nllb`, or `--translator nllb`.

   ```text
   error: NLLB-200 is not used in business use (MT_BUSINESS=1 or --business): its licence, CC-BY-NC 4.0, is non-commercial. Translate with Claude (leave out --offline) or, on Apple silicon, with --translator hy or --translator gemma.
   ```

2. **With Hy-MT3 or TranslateGemma, nothing is handed to NLLB-200.** A line in a language the model lacks stays in its
   original language in the translation file, and a note (on the terminal, or with the app's result) says how many lines,
   which languages and model, and that NLLB-200 is not used in business use. A whole target language the model cannot
   produce is refused before work starts, with exit code 2 and an error naming it. A name no offline translator knows
   (Latin, which only Claude translates, or a typo) stops with exit code 1, as in personal use.
3. **When Hy-MT3 or TranslateGemma cannot run, NLLB-200 does not take over** (in personal use it does, with a note). Where the
   cause is known before the work starts (not Apple silicon, `mlx-lm` not installed), the command is refused with exit
   code 2 and an error naming what is missing. Where it shows only later (the model fails to load, too
   little memory during a live recording), the translation is left to the final pass, or left out with a note or an error.
4. **Live translation** (`record --live --to`, `follow --to`, the app's *Also translate to* while recording) never queues
   work for NLLB-200. A translation NLLB-200 made in personal use (live, in an unfinished recording's checkpoint, or kept
   with a stored meeting's lines) is not reused, shown or written, whichever copy of NLLB-200 made it: the default, or
   another that `MT_NLLB_MODEL` named then. A model counts as NLLB-200 when its repo id or folder name contains "nllb"
   (case aside), or when it is this run's `MT_NLLB_MODEL`.
5. **`prepare` and the app's setup** never fetch NLLB-200 (they do not in personal use either: NLLB-200 is fetched at its
   first use).
6. **Translation with Claude** (without `--offline`) **and transcription are unaffected.**

With the switch off, everything behaves as in personal use. The switch deletes nothing: an NLLB-200 model downloaded
earlier stays in the Hugging Face cache (by default `~/.cache/huggingface/hub/models--OpenNMT--nllb-200-distilled-1.3B-ct2-int8`)
until you delete that folder. The phone apps never use NLLB-200: they translate with Apple Translation (iPhone) or ML Kit (Android).

**The switch covers NLLB-200 only. Checking every other component's terms against your own use remains your job.** That
includes the Gemma Terms of Use and their Prohibited Use Policy (TranslateGemma), the terms of the Claude API, the ML Kit
terms, the NVIDIA licence of the optional CUDA libraries, and the GPL of the ffmpeg binaries if you pass them on. This page
is not legal advice.

## 1. Speech recognition (`mt.py`, the Mac app)

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| faster-whisper (SYSTRAN) | pip, `requirements.txt`; the Mac app installs it at setup | MIT | [PyPI JSON](https://pypi.org/pypi/faster-whisper/json) (1.2.1: `MIT`); [LICENSE](https://github.com/SYSTRAN/faster-whisper/blob/master/LICENSE) |
| CTranslate2 (OpenNMT, SYSTRAN) | dependency of faster-whisper; also runs NLLB-200 | MIT | [PyPI JSON](https://pypi.org/pypi/ctranslate2/json) (4.9.1: `MIT`); [LICENSE](https://github.com/OpenNMT/CTranslate2/blob/master/LICENSE) |
| OpenAI Whisper `large-v3-turbo` weights, CTranslate2 conversion | downloaded at setup or first use. faster-whisper 1.2.1 maps `large-v3-turbo` to `mobiuslabsgmbh/faster-whisper-large-v3-turbo` (`faster_whisper/utils.py`, line 29), which Hugging Face now redirects to `dropbox-dash/faster-whisper-large-v3-turbo` | MIT (card) | [HF API](https://huggingface.co/api/models/mobiuslabsgmbh/faster-whisper-large-v3-turbo) (`license:mit`); [utils.py at v1.2.1](https://github.com/SYSTRAN/faster-whisper/blob/v1.2.1/faster_whisper/utils.py) |
| OpenAI Whisper weights (all sizes) | the origin of every Whisper model this project uses | MIT, by OpenAI's statement: "Whisper's code and model weights are released under the MIT License" | [openai/whisper README](https://github.com/openai/whisper#license), [LICENSE](https://github.com/openai/whisper/blob/main/LICENSE); [openai/whisper-large-v3-turbo](https://huggingface.co/api/models/openai/whisper-large-v3-turbo) (`license:mit`) |
| MLX Whisper conversion `mlx-community/whisper-large-v3-turbo` | downloaded on Apple silicon when `mlx-whisper` is installed (`MT_ENGINE=auto`) | **no licence stated on its card** (the API entry has no licence field); it is a conversion of OpenAI's weights (MIT, above) | [HF API](https://huggingface.co/api/models/mlx-community/whisper-large-v3-turbo) |
| mlx (Apple) | pip, `requirements-mlx.txt` (through mlx-whisper and mlx-lm); the app's Apple-GPU setup step | MIT | [PyPI JSON](https://pypi.org/pypi/mlx/json) (0.32.5: `MIT`); [LICENSE](https://github.com/ml-explore/mlx/blob/main/LICENSE) |
| mlx-whisper (Apple) | pip, `requirements-mlx.txt` | MIT | [PyPI JSON](https://pypi.org/pypi/mlx-whisper/json) (0.4.3: `MIT`); [mlx-examples LICENSE](https://github.com/ml-explore/mlx-examples/blob/main/LICENSE) |
| Silero VAD v6 (`silero_vad_v6.onnx`) | shipped inside faster-whisper (`faster_whisper/vad.py`, line 291); `mt.py` cuts speech with it (`get_speech_timestamps`) | MIT | [silero-vad LICENSE](https://github.com/snakers4/silero-vad/blob/master/LICENSE); [vad.py at v1.2.1](https://github.com/SYSTRAN/faster-whisper/blob/v1.2.1/faster_whisper/vad.py) |
| onnxruntime (Microsoft) | dependency of faster-whisper (runs Silero VAD) | MIT | [PyPI JSON](https://pypi.org/pypi/onnxruntime/json) (1.32.0: `MIT License`) |
| PyAV (`av`) | dependency of faster-whisper; its binary wheels bundle FFmpeg libraries ([PyAV README](https://github.com/PyAV-Org/PyAV#readme), line 20) | PyAV: BSD-3-Clause. The FFmpeg libraries in the 19.0.2 macOS arm64 wheel (`av-19.0.2-cp312-abi3-macosx_14_0_arm64.whl`, read for this page) report "LGPL version 3 or later" (`libavcodec`, `libavformat`, `libavutil`), and the wheel also bundles `libx264` and `libx265`, which they link. The licence of those two in this wheel, and of the other platforms' wheels: **not verified** | [PyPI JSON](https://pypi.org/pypi/av/json) (19.0.2: `BSD-3-Clause`) |
| huggingface_hub, tokenizers (Hugging Face) | dependencies of faster-whisper; huggingface_hub does the model downloads, tokenizers tokenizes (also NLLB-200's input in `mt.py`) | Apache-2.0 | [huggingface-hub PyPI JSON](https://pypi.org/pypi/huggingface-hub/json) (2.5.0: `Apache-2.0`); [tokenizers PyPI JSON](https://pypi.org/pypi/tokenizers/json) (classifier Apache) |

## 2. Who spoke (`--speakers`)

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| sherpa-onnx (k2-fsa) | pip, `requirements.txt` | Apache-2.0 | [PyPI JSON](https://pypi.org/pypi/sherpa-onnx/json) (2.0.3: "Apache licensed, as found in the LICENSE file"); [LICENSE](https://github.com/k2-fsa/sherpa-onnx/blob/master/LICENSE) |
| pyannote segmentation 3.0, sherpa-onnx's ONNX conversion | downloaded once at setup from sherpa-onnx's GitHub releases (`SEGMENTATION_MODEL` in `mt.py`) | MIT: the original model's card, and the `LICENSE` inside sherpa-onnx's archive (`sherpa-onnx-pyannote-segmentation-3-0.tar.bz2`, read for this page: "MIT License", "Copyright (c) 2022 CNRS") | [HF API, pyannote/segmentation-3.0](https://huggingface.co/api/models/pyannote/segmentation-3.0) (`license:mit`; gated on Hugging Face, the sherpa-onnx copy needs no login) |
| 3D-Speaker ERes2Net base (`speech_eres2net_base_sv_zh-cn_3dspeaker_16k`, Alibaba) | downloaded once at setup from sherpa-onnx's GitHub releases (`EMBEDDING_MODEL` in `mt.py`) | Apache-2.0 | [ModelScope API](https://modelscope.cn/api/v1/models/iic/speech_eres2net_base_sv_zh-cn_3dspeaker_16k) (`License: Apache License 2.0`); [3D-Speaker LICENSE](https://github.com/modelscope/3D-Speaker/blob/main/LICENSE) |
| pyannote.audio (optional, `--diarizer pyannote`) | pip, `requirements-pyannote.txt` | MIT | [PyPI JSON](https://pypi.org/pypi/pyannote.audio/json) (4.1.1: `MIT`); [LICENSE](https://github.com/pyannote/pyannote-audio/blob/main/LICENSE) |
| `pyannote/speaker-diarization-community-1` (optional) | downloaded with your Hugging Face token after you accept its conditions on huggingface.co | CC-BY-4.0 (card). The text of the gate's conditions: **not verified** | [HF API](https://huggingface.co/api/models/pyannote/speaker-diarization-community-1) (`license:cc-by-4.0`, gated) |

## 3. Translation

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| Claude API (Anthropic) | called over the internet when you translate without `--offline` (needs `ANTHROPIC_API_KEY`); the transcript text is sent | a service under Anthropic's terms; their content was **not verified** for this page | [Anthropic Commercial Terms](https://www.anthropic.com/legal/commercial-terms) |
| anthropic (Python SDK) | pip, `requirements.txt` | Apache-2.0 | [PyPI JSON](https://pypi.org/pypi/anthropic/json) (2.15.0: `Apache-2.0`); [LICENSE](https://github.com/anthropics/anthropic-sdk-python/blob/main/LICENSE) |
| **NLLB-200 distilled 1.3B (Meta)** | the original of the conversion in the next row, which is what is downloaded; this repository itself is not | **CC-BY-NC 4.0, non-commercial**; "a research model … not released for production deployment" (card, *Intended Use*) | [HF card](https://huggingface.co/facebook/nllb-200-distilled-1.3B) (`license: "cc-by-nc-4.0"`); [HF API](https://huggingface.co/api/models/facebook/nllb-200-distilled-1.3B) |
| NLLB-200, OpenNMT's CTranslate2 conversion (`OpenNMT/nllb-200-distilled-1.3B-ct2-int8`, the default of `MT_NLLB_MODEL`) | downloaded (about 1.4 GB) at the first offline translation by NLLB-200, and in personal use for the lines Hy-MT3 and TranslateGemma cannot translate. **Never in business use** (above) | **CC-BY-NC 4.0**; the card: "Licence conditions are intended to be idential to original huggingface repo" | [HF API](https://huggingface.co/api/models/OpenNMT/nllb-200-distilled-1.3B-ct2-int8) (`license:cc-by-nc-4.0`); [card](https://huggingface.co/OpenNMT/nllb-200-distilled-1.3B-ct2-int8) |
| Hy-MT3 7B (Tencent) | its tokenizer files are downloaded at the commit `mt.py` pins (`38d6c3c`) and checked by SHA-256 | **Apache-2.0, with no additional terms and no territory clause.** Tencent's `LICENSE.txt`: "Tencent Hy-MT3 is licensed under Apache-2.0. Tencent Hy-MT3 does not impose any additional restrictions beyond those specified in the license." The file is byte-identical (9,673 bytes) at the pinned commit and at the current main (`769b1a2`); the card says `license: apache-2.0` | [HF API](https://huggingface.co/api/models/tencent/Hy-MT3-7B) (`license:apache-2.0`); [LICENSE.txt at 38d6c3c](https://huggingface.co/tencent/Hy-MT3-7B/blob/38d6c3c31d6b4dbdfc208e0621b822ae7bf6aeb2/LICENSE.txt) |
| Hy-MT3 7B, NetProjects' 4-bit MLX copy (`netprojects/Hy-MT3-7B-MLX-4bit`) | its weights are downloaded (about 4.2 GB) at the commit `mt.py` pins (`dca6fb3`) and checked by SHA-256 | Apache-2.0: its `LICENSE.txt` is Tencent's file, unchanged (byte-identical). Its `NOTICE`: "a modified version of tencent/Hy-MT3-7B … licensed under the Apache License 2.0", converted to MLX and quantized to 4 bits, "Not affiliated with Tencent" | [HF API](https://huggingface.co/api/models/netprojects/Hy-MT3-7B-MLX-4bit) (`license:apache-2.0`, base `tencent/Hy-MT3-7B`); [NOTICE at dca6fb3](https://huggingface.co/netprojects/Hy-MT3-7B-MLX-4bit/blob/dca6fb32e6d61d2657ed714b572307216df2cb5c/NOTICE) |
| TranslateGemma 12B (Google), MLX copy `mlx-community/translategemma-12b-it-4bit` | downloaded at first use of `--translator gemma` (about 7 GB) | **Gemma Terms of Use** (last modified 1 April 2026; TranslateGemma is in their Appendix). They contain no non-commercial clause (the word "commercial" does not occur in them). Use is subject to the Gemma Prohibited Use Policy, and Google may restrict usage it reasonably believes violates the terms (§3.2). Passing Gemma on carries conditions (§3.1). Google claims no rights in your outputs (§3.3) | [HF API](https://huggingface.co/api/models/mlx-community/translategemma-12b-it-4bit) (`license:gemma`, base `google/translategemma-12b-it`); [Gemma Terms of Use](https://ai.google.dev/gemma/terms); [Prohibited Use Policy](https://ai.google.dev/gemma/prohibited_use_policy) |
| mlx-lm (Apple), pinned 0.29.1 | pip, `requirements-mlx.txt`; runs Hy-MT3 and TranslateGemma | MIT | [PyPI JSON, 0.29.1](https://pypi.org/pypi/mlx-lm/0.29.1/json) (`MIT`); [LICENSE](https://github.com/ml-explore/mlx-lm/blob/main/LICENSE) |
| transformers (Hugging Face), pinned 4.57.6 | pip, `requirements-mlx.txt` | Apache-2.0 | [PyPI JSON, 4.57.6](https://pypi.org/pypi/transformers/4.57.6/json) (`Apache 2.0 License`) |

## 4. Audio in and out

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| ffmpeg and ffprobe | **Not bundled by the app**: `app/build_app.sh` puts only `mt.py`, `VERSION`, the requirements files and the Python runtime into the app. A system ffmpeg (Homebrew, a Linux package) is used when present; otherwise `mt.py` fetches the binaries once at first use (`ensure_ffmpeg`), which the Mac app's **Set Up Speech Engine** does through `mt.py prepare` | **GPL builds**, read from each binary's build configuration for this page, none with `--enable-nonfree`. macOS arm64 (`darwin_arm64.zip`, 41,925,556 bytes, SHA-256 `b2da44a8…`): `--enable-gpl --enable-libx264 --enable-libx265`, GPL version 2 or later, reporting FFmpeg 7.0 (`Lavc61.3.100`) although the download folder is named `v8.0`. macOS Intel (`darwin.zip`, 53,079,896 bytes, SHA-256 `70fd5b21…`) and Windows (`win32.zip`, 72,065,209 bytes, SHA-256 `92662c22…`): `--enable-gpl --enable-version3 --enable-libx264 --enable-libx265`, GPL version 3 or later, `Lavc62.11.100`. The Linux zips: **not verified**. The repository that hosts them has no licence file | [FFmpeg legal page](https://ffmpeg.org/legal.html); [ffmpeg_bins](https://github.com/zackees/ffmpeg_bins) |
| static-ffmpeg (zackees) | pip, `requirements.txt`; fetches the ffmpeg zips above (`static_ffmpeg/run.py` in the 3.0 wheel, lines 27–31) | MIT (the package itself) | [PyPI JSON](https://pypi.org/pypi/static-ffmpeg/json) (3.0: `MIT`); [LICENSE](https://github.com/zackees/static_ffmpeg/blob/main/LICENSE) |
| sounddevice | pip, `requirements.txt` (recording) | MIT | [PyPI JSON](https://pypi.org/pypi/sounddevice/json) (0.5.6: `MIT`); [LICENSE](https://github.com/spatialaudio/python-sounddevice/blob/master/LICENSE) |
| PortAudio | inside sounddevice's macOS and Windows wheels (`_sounddevice_data/portaudio-binaries/`, read in the 0.5.6 macOS wheel); on Linux the system's `libportaudio2` | MIT-style (PortAudio's licence). The wheel also carries ASIO builds of PortAudio for Windows, whose ASIO part's licence is **not verified** | [PortAudio LICENSE.txt](https://github.com/PortAudio/portaudio/blob/master/LICENSE.txt) |
| soundfile | pip, `requirements.txt` | BSD-3-Clause | [PyPI JSON](https://pypi.org/pypi/soundfile/json) (0.14.0: `BSD 3-Clause License`) |
| libsndfile and the codec libraries it links | inside soundfile's wheels (`_soundfile_data/`, read in the 0.14.0 macOS arm64 wheel) | LGPL-2.1 (libsndfile). The wheel's `licensing/license_notes.md`: "a mixture of LGPL and BSD licenses" for the libraries it links | [libsndfile COPYING](https://github.com/libsndfile/libsndfile/blob/master/COPYING) |
| numpy | dependency of faster-whisper and others; `mt.py` uses it | BSD-3-Clause AND 0BSD AND MIT AND Zlib AND CC0-1.0 (the version pip resolves is not pinned) | [PyPI JSON](https://pypi.org/pypi/numpy/json) (2.5.5: `license_expression`) |

## 5. Runtimes and platform libraries

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| CPython 3.12.16, as built by python-build-standalone (Astral), release `20261026` | **bundled** in the Mac app, one per architecture, by `app/build_app.sh` (checked against the release's SHA256SUMS) | CPython: PSF License Version 2. The build scripts: MPL-2.0. The libraries inside a distribution have "varied software use licenses"; the project builds against libedit, not readline, "to avoid this GPL dependency". The list of libraries in this release: **not verified** | [CPython LICENSE](https://github.com/python/cpython/blob/3.12/LICENSE); [python-build-standalone LICENSE](https://github.com/astral-sh/python-build-standalone/blob/main/LICENSE); [its licensing notes](https://github.com/astral-sh/python-build-standalone/blob/main/docs/running.rst#licensing) |
| Python on the command line | your own installation | PSF License Version 2 | [CPython LICENSE](https://github.com/python/cpython/blob/3.12/LICENSE) |
| NVIDIA cuBLAS and NVRTC (optional, Windows x64) | pip, `requirements-cuda-windows.txt` (`nvidia-cublas-cu12==12.9.2.10`, `nvidia-cuda-nvrtc-cu12==12.9.86`) | NVIDIA proprietary (`LicenseRef-NVIDIA-Proprietary`); the licence text: **not verified** | [PyPI JSON, cublas 12.9.2.10](https://pypi.org/pypi/nvidia-cublas-cu12/12.9.2.10/json); [PyPI JSON, nvrtc 12.9.86](https://pypi.org/pypi/nvidia-cuda-nvrtc-cu12/12.9.86/json) |
| Microsoft Visual C++ runtime (Windows) | installed by you with `winget` (see the README's Windows section) | Microsoft's terms: **not verified** | — |
| Other Python packages pulled in by the ones above (for example `tqdm`) | pip | **not enumerated here, not verified**; `pip install pip-licenses && pip-licenses` in the environment lists them | — |
| The operating systems' own frameworks (Core Audio, ScreenCaptureKit and AVFoundation on the Mac; iOS and Android system libraries) | part of the system | the platform's own terms; **not verified** | — |

## 6. iPhone app (`ios/`)

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| WhisperKit (`argmax-oss-swift`, Argmax), exactly 1.1.1 | Swift package, **compiled into the app** (`ios/project.yml`) | MIT | [LICENSE at v1.1.1](https://github.com/argmaxinc/argmax-oss-swift/blob/v1.1.1/LICENSE) |
| WhisperKit's own Swift package dependencies | compiled into the app with WhisperKit | **not enumerated here, not verified** | — |
| Core ML Whisper models, `argmaxinc/whisperkit-coreml` at `0f63a78` | downloaded on the phone (`ios/App/Resources/model_catalogue.json`) | MIT (card) | [HF API](https://huggingface.co/api/models/argmaxinc/whisperkit-coreml) (`license:mit`) |
| Tokenizer files from `openai/whisper-tiny`, `-base`, `-small` and `-large-v3` | downloaded on the phone with each model | the cards of these four repositories say **Apache-2.0**; OpenAI's own repository says the weights are MIT (section 1). Reported as found | [HF API, whisper-tiny](https://huggingface.co/api/models/openai/whisper-tiny) (`license:apache-2.0`; the same for `-base`, `-small`, `-large-v3`) |
| Apple Translation framework | part of iOS (the app translates with it on the phone) | Apple's terms for its SDKs; **not verified** | [Apple documentation](https://developer.apple.com/documentation/translation) |
| The speed-check clip, `shared/speedcheck/clip.wav` | **bundled in the app** (`ios/project.yml`) and in the APK (section 7) | this project's own file, made once with the speech synthesizer espeak-ng (its own voices, no MBROLA) by `shared/speedcheck/make_clip.sh`. espeak-ng is GPL version 3 or later (its README); whether that bears on audio it synthesizes: **not verified** | [espeak-ng README, License Information](https://github.com/espeak-ng/espeak-ng#license-information) |

## 7. Android app (`android/`)

| Component | How it reaches you | Licence (as read) | Primary source |
|---|---|---|---|
| whisper.cpp and ggml, tag v1.9.6 (commit `96ec4d98…`) | **compiled into the APK** (`android/tools/fetch_whisper_cpp.sh` pins it) | MIT | [LICENSE at v1.9.6](https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/LICENSE) |
| ggml Whisper models, `ggerganov/whisper.cpp` at `5359861` | `ggml-tiny-q5_1.bin` **bundled in the APK** (`android/app/build.gradle.kts`); the larger ones downloaded on the phone | MIT (card); the weights are OpenAI's (MIT) | [HF API](https://huggingface.co/api/models/ggerganov/whisper.cpp) (`license:mit`) |
| Silero VAD 6.2.0 for ggml, `ggml-org/whisper-vad` at `9ffd54a` | **bundled in the APK** | MIT (card); the original Silero VAD is MIT | [HF API](https://huggingface.co/api/models/ggml-org/whisper-vad) (`license:mit`); [silero-vad LICENSE](https://github.com/snakers4/silero-vad/blob/master/LICENSE) |
| ML Kit Translate (`com.google.mlkit:translate` 17.0.3, Google) | **compiled into the APK**; it downloads its language models on the phone (about 30 MB per language, [android/README.md](android/README.md)) and sends Google usage data | the **ML Kit Terms of Service** (the POM's licence), which "incorporate and are subject to the Google APIs Terms of Service" (last modified 14 May 2025) | [POM](https://dl.google.com/android/maven2/com/google/mlkit/translate/17.0.3/translate-17.0.3.pom); [ML Kit terms](https://developers.google.com/ml-kit/terms) |
| Jetpack Compose (BOM 2026.06.01), `activity-compose` 1.13.0, `core-ktx` 1.18.0 (AndroidX) | compiled into the APK | Apache-2.0 | POMs: [compose-bom](https://dl.google.com/android/maven2/androidx/compose/compose-bom/2026.06.01/compose-bom-2026.06.01.pom), [activity-compose](https://dl.google.com/android/maven2/androidx/activity/activity-compose/1.13.0/activity-compose-1.13.0.pom), [core-ktx](https://dl.google.com/android/maven2/androidx/core/core-ktx/1.18.0/core-ktx-1.18.0.pom) |
| Kotlin standard library and kotlinx-coroutines 1.9.0 (JetBrains) | compiled into the APK | Apache-2.0 | [Kotlin LICENSE](https://github.com/JetBrains/kotlin/blob/master/license/LICENSE.txt); [kotlinx.coroutines LICENSE](https://github.com/Kotlin/kotlinx.coroutines/blob/master/LICENSE.txt) |
| Other AndroidX libraries that these pull in | compiled into the APK | **not enumerated here, not verified** | — |
| The speed-check clip, `shared/speedcheck/clip.wav` | **bundled in the APK** (`android/app/build.gradle.kts`, `appSharedFiles`) | as in section 6 | section 6 |
| Gradle Wrapper (`android/gradlew`, `android/gradlew.bat`, `android/gradle/wrapper/gradle-wrapper.jar`) | **committed in this folder** and published with it; not in the APK. It downloads Gradle 9.8.2 (`gradle-wrapper.properties`) when the app is built | Apache-2.0: the scripts' own headers (`android/gradlew`, lines 4–18: "Copyright © 2015 the original authors", `SPDX-License-Identifier: Apache-2.0`; `android/gradlew.bat`, lines 2–4) | [Gradle LICENSE](https://github.com/gradle/gradle/blob/master/LICENSE) |

## How to check a row yourself

Each row's source can be read again. For example, from a terminal:

```bash
curl -s https://pypi.org/pypi/faster-whisper/json | python3 -c "import json,sys; i=json.load(sys.stdin)['info']; print(i['version'], i.get('license'), i.get('license_expression'))"
curl -s https://huggingface.co/api/models/OpenNMT/nllb-200-distilled-1.3B-ct2-int8 | python3 -c "import json,sys; print(json.load(sys.stdin)['cardData'].get('license'))"
curl -s https://huggingface.co/tencent/Hy-MT3-7B/raw/38d6c3c31d6b4dbdfc208e0621b822ae7bf6aeb2/LICENSE.txt | head -5
```

Licences and terms change. A row records what its source said on 1 December 2026, not what it says today.
