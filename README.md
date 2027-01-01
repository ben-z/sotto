<p align="center">
  <img src="design/icon/masters/songbird-terracotta.svg" alt="Sotto songbird logo" width="96" height="96">
</p>

<h1 align="center">Sotto</h1>

Sotto records your voice, transcribes it with Groq, and copies the text—or pastes it into your active app. It lives in the macOS menu bar and keeps every recording for later reference.

Named after *sotto voce*, “in a quiet voice.” Pronounced **SOH-toh**.

## Get started

**macOS 14+ · Apple silicon and Intel · Bring your own [Groq API key](https://console.groq.com/keys)**

1. [Download the latest app](https://github.com/ben-z/sotto/releases/latest), extract the universal ZIP, and move **Sotto.app** to Applications.
2. Open Sotto. In Settings, paste your Groq key and choose **Save & Check**. If you need a key, **Get a Groq API key** opens the creation page.
3. Allow microphone access and Accessibility for auto-paste. You can turn auto-paste off and paste manually instead.

Your key is stored in macOS Keychain. Audio goes directly to Groq using your account. No Sotto account, Xcode, or Apple Developer account is needed to use the app.

> **First launch:** current releases are ad-hoc signed, not Apple-notarized. If macOS blocks the app, attempt to open it, then use **System Settings → Privacy & Security → Open Anyway** if you trust the download. See [Apple’s instructions](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac).

### Recordings

Choose **Recordings…** in the menu to browse saved audio, play it, rename recordings, edit notes, or select several recordings to transcribe or delete. The window uses your configured recording folder, including existing recordings. Deletion requires confirmation.

History opens the newest 50 notes, then loads earlier notes as you scroll. Sotto lists filenames to find each page and reads only that page’s metadata; audio and transcript contents are loaded when requested. Returning to the app or refreshing rereads the range you have browsed, including new arrivals and deletions from other devices. Timestamped filenames provide the order, so there is no shared index to synchronize.

Opening history leaves saved recording and transcription statuses unchanged. An **Unfinished recording** or **Unfinished transcription** may belong to another device. Stop the operation there and let its files sync, then open the note and choose **Recover note…** to make it editable and available for transcription or deletion. Recovery keeps its saved audio and text. Changes to the same note from multiple devices are not coordinated.

Transcription failures retain the original audio and error. Retry explicitly from the recordings window; requests are not retried after reconnecting. History transcriptions save their results without auto-pasting. Retranscription replaces machine output while preserving edited notes. Expand **Machine transcript** to read or share the result. **Replace note with transcript…** restores the transcript as the note after confirmation. The model/language picker and note/transcript controls share the same SwiftUI code with iPhone and iPad.

## iPhone and iPad

[Download Sotto-unsigned.ipa](https://github.com/ben-z/sotto/releases/latest/download/Sotto-unsigned.ipa) for **iOS 17+**. [Sign both the app and keyboard](RELEASING.md#sign-the-ios-ipa), install Sotto, then add your Groq key in Settings. The IPA is unsigned and cannot be installed directly from Safari.

To [dictate in another app](iOS/README.md#keyboard-dictation), enable the Sotto keyboard and start a session in Sotto or Shortcuts. Choose Sotto with the globe key, tap **Record**, speak, then tap **Stop & Insert**. Sotto saves the audio in your notes and sends the clip to Groq.

Recordings stay in your chosen folder. Edit titles and notes, retranscribe with a different model or language, and select several recordings to transcribe or delete. The **Record a voice note** shortcut works with the iPhone Action Button. See the [iOS guide](iOS/README.md) for setup, storage, and recording behavior.

## Record a thought

Place the cursor where you want the text, **hold Control + Command + S** and **wait for REC**. Speak, then release. Sotto transcribes in English by default and pastes into the active app. Keep that app in front while transcription finishes. If focus changes, your text stays on the clipboard for manual paste.

Look at the **top center of the display where your pointer was when you pressed the shortcut**, just below the camera notch on Macs that have one. The indicator does not take focus or intercept clicks. As soon as Sotto selects an input, its name appears beside **Waiting for mic** and stays beside **REC**. Open the bird menu to see the full name.

| State | What to look for |
| --- | --- |
| Preparing | An amber ring and **Waiting for mic**. The menu bar says **WAIT**. |
| Recording | A coral dot and **REC**. Sotto has received a signal and started saving audio. |
| Finishing | Three blue segments while Sotto closes the recording and transcribes it. |
| Ready | The light disappears. The bird remains in the menu bar. |

<img src="docs/images/indicator-guide.png" alt="Hold the shortcut. Waiting for mic and REC both show AirPods Pro as the input. Speak when REC appears, then release to transcribe." width="760">

<details>
<summary>See the small indicator in context</summary>

**Recording** — a crop of the top of the display:

<img src="docs/images/recording.png" alt="The REC indicator shows the active microphone, AirPods Pro, at the top center of the display." width="760">

**Transcribing** — the same position, with three blue segments:

<img src="docs/images/transcribing.png" alt="The actual transcription indicator is three small blue segments at the top center." width="760">

These captures use Sotto’s real indicator over a demo background. The guide above enlarges the indicator. No microphone audio was used to create these images.

</details>

Click the bird to see the current state, stop or cancel a recording, copy the last transcript, or open your recordings. Cancelled audio is kept. Sotto transcribes after you stop recording; there is no always-on microphone, local model, or background screen capture.

## Make it yours

Open **Settings…** from the menu. Choose your language, Whisper model, recording folder, recording duration, toggle or hold mode, auto-paste, and whitespace trimming. To change the shortcut, click it and press a new combination; Escape cancels shortcut entry.

**Settings → Microphone** follows the macOS input by default. To skip the Bluetooth microphone startup delay, select your Mac’s built-in microphone and choose **Save Changes**. You can keep listening through your headphones. This choice applies only to Sotto. If a selected microphone is unavailable, reconnect it or choose another input.

Some headsets deliver digital silence while starting. Sotto keeps the first audio buffer with a signal and all subsequent pauses. Releasing the shortcut before a signal arrives stops the attempt without a transcription. If the microphone stays silent for 10 seconds, Sotto stops and asks you to check the input.

The recording limit defaults to **3 hours**. Set **Recording limit** to 1–86,400 seconds (up to 24 hours), or edit `maxRecordingSeconds` in the configuration file. Existing saved limits are preserved; use the row’s **Reset** button to adopt the new default.

Recordings at or above 25 MB are transcribed in sequential, bounded audio chunks to stay below [Groq’s 25 MB direct-upload limit](https://console.groq.com/docs/speech-to-text). Chunks cover the audio consecutively, prefer pauses near boundaries, and use preceding-text context when no explicit prompt is supplied. Each part becomes a paragraph; uninterrupted speech can still be cut mid-word. See the [design and tradeoffs](docs/long-recordings.md). Smaller imports upload directly, including formats macOS cannot decode. The original audio stays intact. Successful chunked transcriptions save one combined transcript and a `.response.json` containing each API response, request ID, and time offset. [Groq account quotas](https://console.groq.com/docs/rate-limits) still apply: the published free-tier allowance is 7,200 audio seconds per hour and 28,800 per day. A 3-hour transcription can exceed the hourly quota. Quota/network failures stop transcription and retain the recording; manually retrying starts from the beginning and can bill already processed parts again.

Each editable setting shows its default and marks overrides. **Reset** changes one setting; **Reset All to Defaults** changes them all. Choose **Save Changes** to apply, or **Cancel** to discard. Resets keep your key and existing recordings. Command–W closes Settings; Escape leaves it open.

<details>
<summary>Settings screenshot</summary>

<img src="docs/images/settings.png" alt="Native Sotto Settings showing the microphone picker, hold-to-record, auto-paste, and per-setting Reset buttons." width="580">

Native development UI captured with example paths. See [how the images are generated](docs/images/README.md).

</details>

**Configuration file** has separate actions to copy the JSON file’s path and reveal it in Finder. **Status** guides permission setup and lets you check, replace, or delete your Groq key. Existing saved preferences are preserved when upgrading.

## Quiet updates

Sotto checks GitHub at launch and once daily while running. A newer version appears **inside the menu**, with **Download Sotto…** opening its release page. Download and install updates when you’re ready.

Turn off **Updates** in Settings to disable automatic checks. **Check for Updates** is available beside the version in Settings, including when automatic checks are disabled. Checks send no recordings, transcripts, or Groq key. Check results appear in Settings; the menu shows a download action when an update is ready. If a release is still building, Sotto says its download is being prepared; the download button appears once the app ZIP is ready. Connection failures are also recorded in native logs.

To install an update, finish your recording, quit Sotto, extract the new ZIP, and replace the app in the **same location**. Reopen it. Your key, configuration, and recordings live outside the app and are preserved. Ad-hoc signing means macOS may ask for microphone, Accessibility, or Keychain approval again. If auto-paste stops working, the Status tab explains how to refresh the Accessibility entry.

## Efficiency

Native Swift with no third-party runtime dependencies or local model downloads. The packaged app is small; current sizes and resource measurements are recorded in CI rather than a manually maintained size claim. Retained recordings are separate.

[CI resource reports](https://github.com/ben-z/sotto/actions/workflows/ci.yml) are the regression source of truth: every push and pull request measures the optimized production core on Apple Silicon and Intel with fixed audio fixtures and a local HTTP server. Memory growth, peak footprint, and packaged app size have enforced limits; CPU and raw samples are reported too. This controlled test requires no credentials or microphone and does not measure the menu-bar UI or Groq inference. The [first verified CI baseline](docs/ci-performance-baseline.md) preserves measurements from both runners.

A separate [live app measurement](docs/performance-results.md) on an Apple M4 measured **44.5 MiB idle median** and **45.8 MiB peak during transcription**, across three 15-second microphone recordings. See the [methodology and reproduction commands](docs/performance.md) for scope and limitations. CI and live-app figures describe different workloads and should not be compared directly.

## Your recordings

New recordings go to `~/Documents/Sotto` by default. Each attempt keeps its audio and diagnostic metadata; successful transcriptions also include a text file and the raw Groq response. Failed and cancelled recordings are retained too.

Audio uses compact AAC, approximately **14.4 MB per hour**. Nothing is automatically deleted. Changing the recording folder affects new recordings only.

## Diagnostics

Open **Settings → Logs → Export Logs…** to save a shareable text file of Sotto’s system logs, including build details. Suggested filenames include a UTC timestamp with milliseconds so successive exports stay distinct. **Copy Terminal Command** copies a filtered query that displays logs in Terminal without saving a file. Sotto uses native macOS Unified Logging (subsystem `dev.sotto.app`); macOS controls retention, so a complete 24-hour history is not guaranteed. Export runs only when requested and streams output to a temporary file; there is no background reader or app-managed log rotation. Audio, transcripts, and raw Groq responses stay in your recording folder and are not bundled into the export.

## CLI

```sh
scripts/sotto status
scripts/sotto toggle
scripts/sotto cancel                    # Keep the audio
scripts/sotto transcribe /path/note.m4a  # Import or retry a recording
scripts/sotto config                    # Show the config path
scripts/sotto quit
```

## Development

To build from source, install **Xcode with Swift 6**:

```sh
git clone https://github.com/ben-z/sotto.git
cd sotto
```

A shared `SottoCore` handles recording, transcription, Keychain storage, and files. The macOS interface uses AppKit.

```sh
swift test
scripts/sotto quit   # If running
scripts/build.sh
scripts/launch.sh
```

Development builds are ad-hoc signed, so rebuilding can require permission reapproval. Set `SOTTO_SIGNING_IDENTITY` to an existing signing identity for consistent signing across builds.

The [iPhone/iPad voice-note app](iOS/README.md) shares the core. Open `iOS/Sotto.xcodeproj` to build it in Xcode. CI tests recording, editing, location capture, and recovery on an iPhone simulator.

Successful [CI runs](https://github.com/ben-z/sotto/actions/workflows/ci.yml?query=branch%3Amain) also provide **Sotto-app-ARM64** and **Sotto-app-X64** development artifacts. These require GitHub sign-in; public release downloads do not.

See [validation notes](VALIDATION.md) for measured results and limitations, and [icon sources](design/icon/README.md) for artwork.

## Releases

The [latest release](https://github.com/ben-z/sotto/releases/latest) includes the universal macOS ZIP and `Sotto-unsigned.ipa`, each with a matching `.sha256` checksum file. Publishing a release automatically tests and builds both platforms from its tag. CI packaging needs no Apple credentials; the iOS IPA requires signing before installation. Developer ID signing and notarization for macOS can be enabled explicitly; see [RELEASING.md](RELEASING.md).
