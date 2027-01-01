# Sotto voice notes

An experimental native iPhone/iPad app for recording thoughts and turning them into notes. iOS 17 or later.

Audio is saved locally before transcription. Add your Groq API key in Settings, then select saved recordings to transcribe. Notes remain usable without a key or connection: you can play audio, add a title, write text, and share the recording. Transcriptions run one at a time. Voice note uploads require the app to stay open. Keyboard dictation can finish in the background during a session. Each request is attempted once. Network errors and cancelled uploads retain the audio and show an error; select Transcribe to retry. Returning to the app or reconnecting does not retry failed requests.

Language selection in Settings and the transcription sheet includes the full [Whisper language list](https://github.com/openai/whisper/blob/main/whisper/tokenizer.py), searchable by language name, native name, or API code. English is the default; **Detect automatically** leaves the language unspecified.

## Keyboard dictation

1. Add your Groq API key in Sotto’s Settings. In **Settings → General → Keyboard → Keyboards → Add New Keyboard**, choose **Sotto**.
2. Tap **Sotto** in the keyboard list and enable **Allow Full Access**. The keyboard uses this permission to exchange recording controls and the current transcript with the app. Punctuation, space, return and delete work without Full Access.
3. Tap the keyboard icon in Sotto and choose **Start keyboard session**, or run **Start keyboard dictation** from Shortcuts or the Action Button. Allow microphone access and wait for **Keyboard ready**.
4. Return to your text field, hold the globe key and choose **Sotto**. Tap **Record** and speak when the button turns red. **Stop & Insert** sends that clip to Groq and inserts the result at the cursor. If you change fields or move the cursor while waiting, choose **Insert** or **Dismiss**.
5. Tap **End** on the keyboard or **End session** in Sotto to turn off the microphone.

[Custom keyboards cannot use the microphone directly](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/CustomKeyboard.html). Sotto keeps the microphone active in the background and discards audio between clips. The session ends after five idle minutes. Each clip is capped at five minutes or your shorter recording limit. The session uses the model, language and limit selected when you start it. Secure fields, phone pads and apps that block custom keyboards use the system keyboard.

Sotto saves clips in your selected notes folder without location data. If you tap **Save Only**, leave the keyboard while recording or reach the recording limit, Sotto saves the audio without sending it to Groq. If the keyboard disconnects, Sotto stops recording within five seconds. If transcription fails, open the saved note to retry.

Tap **Save Only** or **End** before quitting Sotto. If the app stops while it’s writing audio, the unfinished clip may be unplayable.

The keyboard inserts text through iOS’s text input API. It doesn’t read the text in your field, use the clipboard or contact Groq. The app keeps your Groq key private. The app and extension share one device-only Keychain item for the current session. Inserting or dismissing the result removes the transcript from that item. Ending a session clears the item. After a force quit, Sotto clears it on the next launch.

## Working with notes

Tap a note’s title to rename it, or long-press a list row and choose **Rename**. **Edit note** in the Note section edits only the body; title editing stays separate. New transcriptions save a short excerpt as the automatic title. Older notes without a saved title appear as **Voice note**; clearing a custom title derives one from the saved transcript locally.

Pull down on the list to refresh notes added, changed, or deleted in the folder by another device. Notes update as their metadata loads; missing rows are removed after the scan succeeds. Recording remains available during loading. History scans read metadata only; audio and note text are opened when requested.

Note details show the model used for the latest successful transcription. **Retranscribe** lets you choose a model and language for a new attempt. It replaces the machine transcript and raw response, while preserving your edited note text and custom title. Expand **Machine transcript** to read or share the new result separately from your edits. **Replace note with transcript…** replaces edited text after confirmation; later transcriptions update the note until you edit it again. These controls and the model/language picker are shared with the Mac app.

Use **Select** on the main list to transcribe or delete several notes. Swipe or long-press a row to delete one. Deletion requires confirmation and permanently removes the audio, metadata, transcripts, and edits. Active recordings and transcriptions cannot be deleted or requeued.

Loading history does not change saved recording or transcription statuses. An **Unfinished recording** or **Unfinished transcription** stays protected until you open it and choose **Recover note…**. Stop the operation on any other device and let its files sync before confirming recovery. Recovery keeps saved audio and text, then allows editing, transcription, or deletion. Changes to the same note from multiple devices are not coordinated.

Dates include a timezone. New recordings retain the timezone where they were started; older notes without that metadata use your current timezone. **Save recording location** in Settings is optional and off by default. It captures one location fix, stores coordinates and accuracy locally, and links to Maps. It does not track movement in the background or send location to Groq. Unavailable or denied location never prevents recording.

## Storage and privacy

The default library is **Files → On My iPhone → Sotto → Recordings**. Settings lets you choose another library folder; existing notes remain in their original folder. New recordings use AAC audio and JSON metadata. Audio imported with the Mac CLI keeps its original format. Completed transcriptions add the original `.txt` transcript and Groq `.response.json`; editing creates a separate `.md` file. Original audio and machine output are retained. Back up the folder before deleting Sotto.

The Groq key is stored in the device’s Keychain. Transcription sends the recording to Groq using that key. Local-first describes storage and queueing; transcription itself requires the network.

## Action Button

Choose **Settings → Action Button → Shortcut → Sotto → Record a voice note**. The App Shortcut opens Sotto and starts recording; running it again stops and saves. The audio background mode keeps an active recording running when you leave the app or lock your phone. A system audio interruption finalizes the current note. Force-quitting during recording can leave an incomplete audio file; open the unfinished note and choose **Recover note…** after relaunch. Recordings stop after **3 hours** by default. **Settings → Recording limit** lets you choose 1–1,440 minutes (up to 24 hours); changes apply to new recordings.

Audio at or above 25 MB is split into sequential uploads below [Groq’s 25 MB attachment limit](https://console.groq.com/docs/speech-to-text), keeping the original recording intact. Chunks cover the audio consecutively and prefer pauses, using preceding-text context when no explicit prompt is supplied. Each part becomes a paragraph; uninterrupted speech can still be cut mid-word. See the [design and tradeoffs](../docs/long-recordings.md). The final transcript combines all parts; `.response.json` retains the per-part responses and offsets. [Account quotas](https://console.groq.com/docs/rate-limits) still apply: Groq’s published free-tier limits are two audio hours per hour and eight per day, so a 3-hour transcription can exhaust the hourly quota. A failed or cancelled transcription keeps the audio; selecting Transcribe restarts from the beginning and can bill earlier parts again.

Starting from a locked physical iPhone and handling real calls/routes still require device testing. The shortcut opens the app; it does not promise recording from a locked phone without unlocking.

## Build and test

Open `Sotto.xcodeproj` in Xcode and select an iPhone simulator. For a physical device, select the same Apple development team on **Sotto** and **SottoKeyboard**. Xcode signs both targets and expands their Keychain groups with the App ID prefix. To change the bundle ID, set the project’s `SOTTO_BUNDLE_ID` so both targets agree. For a downloaded IPA, follow the [signing instructions](../RELEASING.md#sign-the-ios-ipa).

From the repository root:

```sh
swift test
xcrun simctl list devices available
scripts/test-ios.sh SIMULATOR_UDID
```

Use a disposable, booted simulator with microphone input and no Groq key. The script authorizes its microphone permission and seeds saved-note fixtures. On the disposable simulator, keyboard tests change Settings, use Shortcuts, and dictate into an unsaved contact. They exercise real audio capture with a Debug-only Groq response, check that moving the cursor prevents automatic insertion, and verify local keys with Full Access off. The refresh test checks that pulling down preserves the current recording and visible notes. Core tests separately check external additions, edits, deletions, and concurrent local changes. The editor test checks saved-note persistence independently of recording. The rejected-key UI check uses a Debug-simulator-only fixture to verify the displayed error and confirm after relaunch that the key was not saved; it does not contact Groq. Core tests separately verify real HTTP response handling, including 401, 403, 429, and service errors. Release and physical-device builds exclude the fixture. The recording test records real audio, backgrounds the app, saves without credentials, edits a note, and verifies persistence after relaunch. It must fail if recording cannot start. Core tests exercise queue recovery, offline errors, rejected requests, retained edits, and sequential uploads without requiring a paid service.

## Architecture

`NotesStore` owns the recorder, playback, and a single transcription task. `NoteLibrary` reads and writes the durable files and processes the queue. `Recorder`, `Archive`, `GroqClient`, and Keychain storage are shared with the macOS app. `SottoUI` supplies the shared recording row, note editor, machine transcript controls, and model/language picker. SwiftUI provides platform navigation and Settings; App Intents supplies the shortcut. Queue state lives in the same files as the notes. `KeyboardSession` runs the audio engine and transcribes one requested clip at a time. `SottoKeyboard` uses `DictationChannel` to request actions and claim each result once.

Diagnostic queue events use Unified Logging (`dev.sotto.notes`). Per-note metadata retains status, timing, and errors alongside the audio.
