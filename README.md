# Parakeet Keyboard

An iOS keyboard that records and transcribes **inside the keyboard extension**.
There's no jump to a companion app to record, and the containing app doesn't
need to be running. Speech is transcribed on-device by NVIDIA's Parakeet TDT
v2 (English) through [FluidAudio](https://github.com/FluidInference/FluidAudio),
on the Neural Engine. A custom word list fixes the names and jargon it gets
wrong.

Extracted from a personal dictation keyboard that has run daily on an iPhone 16
(iOS 27, most recently 27.2.1).

## How it works

### Recording without a microphone entitlement

Keyboard extensions can't open the microphone. If you try, the audio daemon
refuses: the process "is an extension and doesn't have entitlements to record
audio". That's why most dictation keyboards bounce you to their main app.

WebKit doesn't have that restriction. The keyboard adds a 2×2 pt,
nearly transparent `WKWebView` to its view and loads a small inline page
that calls `navigator.mediaDevices.getUserMedia()`. WebKit's media capture runs
in a separate WebKit process under the **containing app's** microphone
permission. The page taps the stream with Web Audio and posts Float32 PCM back
to Swift through a script message handler. The technique comes from
[Hex](https://github.com/anomalyco/hex/pull/1999).

The capture code is in `Keyboard/KeyboardASR.swift` (`WebMicCapture`). These
details make it reliable:

- **Warm it up before the first tap.** When the page loads, it creates a
  suspended `AudioContext` and calls `enumerateDevices()`. That starts WebKit's
  media process without opening the mic, and cut the first `getUserMedia` from
  about 1.9 s to about 0.5 s.
- **Start on touch-down,** and request the mic and resume the audio context in
  parallel.
- **Health-check the page.** If `enumerateDevices()` doesn't answer within a
  second, rebuild the web view while idle. That page is the one whose
  `getUserMedia` would later hang.
- **Rebuild when the view changes.** iOS can recreate the keyboard's view
  controller inside the same process. A web view left behind in the old view
  hangs forever in `getUserMedia`.
- **Retry once.** If no audio has arrived after 2.5 s, throw the web view
  away, try again with a fresh one, and then report failure. It waits for
  actual samples, not the page's "mic open" message: over Bluetooth the page
  has reported the mic open and then delivered nothing.
- **Number every recording.** Each start gets a session number, and Swift
  ignores messages from an older one. A tap that stops before `getUserMedia`
  resolves releases the mic as soon as it arrives, instead of leaving it on.
- **Don't get stuck.** If the page never confirms a stop, the keyboard
  transcribes what arrived after 2 s. If the mic track ends mid-recording
  or WebKit's process dies, it transcribes what it has. iOS also reclaims
  WebKit's process while the keyboard is hidden; the next appearance quietly
  builds a new page.
- **Distrust silence.** Only non-zero samples count as the mic opening: after
  an AirPod was removed, a capture "opened" and delivered exact zeros, so it
  now retries. The pre-warmed audio context is rebuilt when audio devices
  change (one created mid-change came up at 0 Hz). And a recording whose
  loudest 100 ms stays below an RMS of 0.0013 isn't transcribed: Parakeet
  turns silence into "Mm-hmm." or "Okay." (Silence measured at most 0.001;
  a single quiet word, 0.0019.)

### Fitting a speech model in a keyboard

Keyboard extensions have a memory limit of about **177 MB** on iOS 27
(measured as `phys_footprint` + `os_proc_available_memory`). Parakeet v2's
CoreML files are about 443 MB, but they still fit:

- **Compiled CoreML weights don't count against the limit.** They're clean,
  file-backed pages. With v2 loaded, the keyboard's footprint is about
  37–50 MB.
- **The Neural Engine works inside the extension.** CoreML puts 1381 of the
  encoder's 1385 operations on the ANE. The ANE memory isn't charged to the
  keyboard the way it is to an app: the same load costs a regular app
  about 524 MB.

The app downloads the model into a shared App Group container; the keyboard
loads it from there. That's why the keyboard needs **Full Access**: without it,
an extension can't read the App Group.

### Custom vocabulary

Parakeet has no prompt to bias it toward your words, so names and jargon
("Kubernetes", "tmux", your project names) come out as near-misses. The app
has a word list (`word` or `word: mishearing, other mishearing`, one per
line), and the keyboard rescores each transcript against it:

1. Parakeet TDT v2 transcribes as usual.
2. A second, small model, Parakeet CTC 110M (about 100 MB), scores how well
   each listed word fits the same audio.
3. FluidAudio's `VocabularyRescorer` swaps a listed word into the transcript
   only where it fits the audio better than what Parakeet wrote.

It's done after transcription, so dictation is never slower to start, and
the spotter loads in the background after the keyboard is ready. Pick
distinctive terms: a short word that sounds like an everyday word gets
swapped in where you didn't mean it. Code: `Keyboard/KeyboardVocab.swift`.

FluidAudio's CTC alignment has a bug this depends on: an impossible alignment
came out as a finite score, so a candidate could win a comparison it should
have abstained from. `project.yml` points at a fork of FluidAudio 0.18.4 with
the fix ([upstream PR](https://github.com/FluidInference/FluidAudio/pull/1228));
switch back to FluidInference/FluidAudio once it's released.

## Which model

Word error rate on 11 of my own dictation clips (270 s of audio, 731 words),
ignoring case and punctuation:

| Model | Word error rate |
|---|---|
| **Parakeet TDT v2** | **2.60%** |
| Parakeet TDT v3 | 3.83% |
| Parakeet TDT-CTC 110M | 4.38% |
| Apple `SpeechTranscriber` (iOS 26+) | 6.02% |
| Apple `SFSpeechRecognizer`, on-device | 11.63% |

The Apple engines do well on casual speech; most of their gap is technical
terms, and some of it is formatting ("10 ms" for "10 milliseconds" counts as
an error). `SFSpeechRecognizer` transcribes live as you speak, which none of
the others here do.

All of these ran on a Mac, the Parakeet rows with the same CoreML models the
keyboard loads, because re-running a bake-off inside a keyboard is
impractical. The phone's output
matches: for 136 keyboard recordings re-transcribed on the Mac with v2, 0.8%
of words differed, and that includes the vocabulary rescoring the keyboard
applies.

v2 is the most accurate for English, and in the keyboard it's fast enough
that the smaller 110M model doesn't buy anything: on an iPhone 16, across
152 recordings (44 minutes of audio), transcription ran at about 29× real
time, a median of 340 ms for a 7.7 s recording, rescoring included. It loads
in about a second once compiled. If you need other languages, set
`Models.version` in `Shared/Shared.swift` to `.v3` (not measured on the
phone).

## Numbers

Measured on an iPhone 16 (iOS 27) with the keyboard this code was extracted
from, with the same word spotter loaded:

| | |
|---|---|
| Model load (after the first compile) | ~0.8–1 s |
| First load after an install (CoreML compile) | ~40 s |
| Tap to mic open | ~0.5–0.7 s |
| Transcribe a few seconds of speech | ~200–300 ms |
| Keyboard memory, model loaded | ~37–50 MB of ~177 MB |

## Build and run

You need Xcode, an iPhone, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. In `project.yml`, change `BUNDLE_ID_PREFIX` to something you own
   (e.g. `com.yourname`) and set `DEVELOPMENT_TEAM`, or choose your team in
   Xcode's Signing & Capabilities tab after generating. Both bundle IDs and
   the App Group are derived from the prefix.
2. `xcodegen generate`, open `ParakeetKeyboard.xcodeproj`, and run on your
   iPhone.
3. Open the app once. It asks for the microphone and downloads the models
   (about 550 MB). Edit the word list under **Custom vocabulary**.
4. Settings › General › Keyboard › Keyboards › Add New Keyboard › **Parakeet**,
   then turn on **Allow Full Access** for it.
5. In any text field, switch to Parakeet with the globe key, tap **Dictate**,
   speak, and tap again.

Logs go to the unified log under the subsystem `parakeet-keyboard`. Each line
from the keyboard includes its current memory footprint.

## Limitations

- **The host app can block the mic.** If the app you're typing into holds the
  audio session (for example, it's playing video), `getUserMedia` can hang
  with no error. The keyboard retries once, then says the mic didn't start.
- **The first use after an install is slow** while CoreML compiles the model.
- **Recordings stop at 3 minutes** and are transcribed. That bounds memory
  and how long the mic stays on if you leave the keyboard mid-recording.
  Switching apps mid-recording is fine: come back and tap to stop.
- **This standalone build hasn't been run on a device.** The same code runs
  daily in the keyboard it was extracted from, and it builds cleanly, but
  expect to fix small things.
- **Not tested with App Review.** This was built for personal use. I don't know
  whether a keyboard that records through a web view would be accepted on the
  App Store.

## Credits and licenses

This code is MIT licensed (see `LICENSE`).

- Recording technique: [Hex](https://github.com/anomalyco/hex) (MIT).
- [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache 2.0)
  runs Parakeet on CoreML and does the vocabulary rescoring.
- [Parakeet CTC 110M](https://huggingface.co/FluidInference/parakeet-ctc-110m-coreml),
  the word spotter, from FluidInference.
- [Parakeet TDT 0.6B v2](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) by
  NVIDIA, converted to CoreML by
  [FluidInference](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml),
  is licensed CC-BY-4.0.
