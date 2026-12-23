# Changelog

Changes that users or deployers will notice. Dates are added when a version is released from `main`.

## 0.2.0 (in testing)

Test builds are published as `v0.2.0-beta.*` on the [Releases page](https://github.com/Timmor51z/LingoSlate/releases).

**Update Soniox users before 15 January 2027.** From that date Soniox refuses API keys sent in the start request, which is how older versions connect. This includes the iPhone app, which has to be built and installed again.

### Added

- Computer audio as a source, alone or mixed with the microphone, to caption meetings with headphones on.
- A floating caption strip (⇧⌘M) that stays above other apps, including full-screen meetings.
- Playback inside History: start from any caption, 0.75× to 2× speed, and show or filter markers.
- Speaker labels in meetings with Soniox.
- Transcribing a saved recording again with Soniox, from History or automatically after class. The automatic option is off by default.
- Copying a transcript with instructions for a summary, ready to paste into Claude.
- One installer for Apple Silicon and Intel Macs that keeps the previous version.

### Changed

- Soniox uses `stt-rt-v6` and receives the API key in the `Authorization` header.
- The recording keeps the microphone's sample rate, up to 48 kHz, instead of 16 kHz.
- A summary lists a concept only when it was said, and puts deadlines before general advice.
- Campus vocabulary and the school name are not sent to Soniox for meetings.
- The app is a release build by default, which uses much less CPU during a class.
- The processing mode is remembered.

### Fixed

- Quitting or crashing during a class no longer leaves an unreadable recording.
- A changed or disconnected microphone no longer stops the recording silently.
- Losing the network no longer ends a Soniox session. The app reconnects and sends the audio that Soniox had not confirmed.
- Captions no longer stay behind by the length of an outage for the rest of the class, and ending the class soon after an outage no longer drops the last captions.
- After an outage, computer audio gets back about the last minute of captions, like the microphone. Before, it was only about 11 seconds. If captions are still missing, the status bar says so when the class ends.
- The window opens at once when macOS asks for access to the saved Soniox key. Before, the app showed nothing until the question was answered.
- The class timer stops when the class ends.
- Starting with computer audio no longer says that the app is connecting to the microphone.
- Correcting a caption no longer rewrites unrelated later sentences.
- High accuracy cannot be selected on an Intel Mac or in a build without the Metal library, where it would end the app.

### Removed

- Summaries and term suggestions from Apple Foundation Models.

## 0.1

Development previews without published builds: local and Soniox captions on macOS, session history, listening-practice export, and the iPhone companion with its self-hosted key broker.
