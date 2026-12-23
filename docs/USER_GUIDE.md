# LingoSlate User Guide

LingoSlate creates English and Simplified Chinese subtitles for lectures and meetings while saving a local recording and reviewable transcript.

## 1. Before Recording

### Follow recording rules

Ask for permission where required and follow the rules of the classroom, workplace, institution, and country. LingoSlate shows and stores a recording, but it cannot determine whether a particular recording is lawful.

### Choose a Mac processing mode

| Mode | Best for | Trade-off |
| --- | --- | --- |
| Energy-saving | Battery life, smaller download, ordinary speech | Lower recognition accuracy on difficult accents and technical lectures |
| High accuracy | Technical lectures, difficult accents, post-class refinement | Apple Silicon only; larger downloads, more memory, longer warmup and finalization |
| Soniox | Lowest setup burden and strongest cloud recognition | Requires internet, Soniox credit, and cloud audio processing |

The iPhone app uses Soniox in the current release.

### Add course context when available

The course name is optional. You can start immediately without any material.

Context can include:

- course name and code;
- a short topic description;
- lecturer name;
- Indian English profile when applicable;
- school and country or region; and
- reviewed technical terms, acronyms, product names, and proper nouns.

Use course warmup on macOS when you have time before class. It prepares terms and models, but it is not required to start recording.

## 2. macOS First Run

### Install or update

1. End any running session and quit LingoSlate.
2. Open the [Releases page](https://github.com/Timmor51z/LingoSlate/releases) and choose the newest version.
3. Copy the install command from its notes and run it in Terminal.

The command works on Apple Silicon and Intel Macs. It installs the app in `~/Applications` and keeps the version it replaces as `LingoSlate-previous.app`. A copy in the main Applications folder is not replaced; delete it yourself, or you may open the old version by mistake.

Your sessions and settings stay in place. After an update macOS may ask again for the microphone, for system audio recording, and for the saved Soniox key.

Soniox users must install version 0.2.0 or later before 15 January 2027. Older versions can no longer connect after that. The iPhone app has the same deadline: build and install it again from the current source.

### Set up

1. Open LingoSlate.
2. Allow microphone access.
3. Choose **Lecture** or **Meeting**.
4. Choose **Energy-saving**, **High accuracy**, or **Soniox**.
5. At the bottom of the window, select the microphone.
6. Use the microphone test button and listen to the 15-second sample.
7. Confirm the input-level meter responds to speech.

An iPhone Continuity microphone may appear as an input device when macOS makes it available. Select it explicitly if you intend to use it; otherwise choose the MacBook or an external microphone.

If you select Soniox, save your API key in profile settings first.

**High accuracy** is greyed out on Intel Macs, and in builds made without the Metal Toolchain. If it was your last mode, LingoSlate changes to Soniox when a key is saved and to Energy-saving otherwise, and says so in the status bar. Energy-saving has not been verified on Intel, so use Soniox there.

## 3. During a Session

Select **Start** to begin recording and transcription.

The workspace shows:

- original English text;
- Simplified Chinese translation when available;
- current microphone and input level;
- processing/translation status;
- elapsed time; and
- warnings for weak input, dropped frames, or service errors.

### Hide Chinese without stopping translation

Turn off **Show Chinese** to practise listening with English-only subtitles. Translation continues in the background and remains available in the saved session.

### Keep captions above a meeting

During a session select the picture-in-picture button, or press ⇧⌘M. The main window moves to the Dock and a caption strip stays above other apps, including full-screen meetings. Drag it anywhere, resize it from its edges, and use its menu to change the text size or hide the English line.

If you share your entire screen, others see the strip too; share a single window or tab instead.

### Lecture or meeting

Choose **会议** for meetings. Campus vocabulary and your school name are then not sent to Soniox, and captions show **说话人 1**, **说话人 2** when Soniox hears more than one speaker. The numbers can change after a network interruption.

### Caption a meeting with headphones on

Before starting, change the audio source at the bottom of the window:

- **电脑声音** captions what the Mac plays, such as the other people in the meeting.
- **电脑声音 + 麦克风** adds your own voice. Use it only with headphones; with speakers the microphone hears the meeting a second time.

macOS asks for permission to record system audio the first time. If captions stay empty and the status bar says no computer audio was heard, allow LingoSlate under Privacy & Security in System Settings. Everything the Mac plays is captured, so mute music and notifications. The source returns to the microphone when the app restarts.

Tell the other participants before you record or transcribe them.

### Add markers

Use the marker buttons while listening:

- **Bookmark** for a location to revisit;
- **Important** for a key concept;
- **Question** for something to ask or research; and
- **Task** for an assignment, deadline, or action item.

Markers are included in the saved session and can influence the post-class summary.

### Correct English text

Use the edit control beside a finalized English segment to correct an important term or recognition error. LingoSlate regenerates the corresponding Chinese translation and stores correction history scoped to the course, lecturer, and accent profile.

## 4. Ending a Session

Select **Stop** once. LingoSlate first closes recording and live recognition, saves a recoverable checkpoint, and then performs optional local post-processing.

High-accuracy mode can take longer because it may replay the saved audio and refine translations. Keep the app open until it reports completion, or use the available skip action when you need the live transcript immediately.

In Soniox mode you can turn on **下课后重新转写录音** in profile settings. After each class LingoSlate uploads the recording to Soniox's recorded-audio model, replaces the live captions with the result, and deletes the upload. This costs extra, covers gaps from network outages, and is skipped for sessions whose captions you corrected by hand.

Closing a MacBook for ten minutes during an active session triggers automatic session finalization. A shorter sleep keeps the session active when capture can resume safely.

## 5. Review and Export on macOS

Open **History** from the classroom toolbar.

You can:

- search saved sessions;
- switch between summary and bilingual transcript;
- play the recording in place, from any caption, at 0.75× to 2× speed;
- see your markers and show only the captions you marked;
- copy the transcript with instructions for a summary, ready to paste into Claude;
- transcribe the recording again with Soniox, which uploads it and costs extra;
- reveal the recording in Finder;
- export a listening-practice package; and
- delete the session and its linked recording.

The listening-practice export is a folder with these files, named after the session:

```text
<session>.m4a              when audio is available
<session>-English.srt
<session>-Bilingual.srt
<session>-Bilingual.txt
```

Session files are stored locally under:

```text
~/Library/Application Support/LingoSlate/Sessions/
```

Do not edit session JSON while LingoSlate is running.

The built-in summary only lists excerpts, repeated terms, and likely tasks; it does not write a real summary.

Transcribing again replaces the captions, including your corrections. The previous version stays in the session folder with the extension `.json.bak`.

## 6. iPhone Setup and Use

The iPhone app requires a self-hosted Soniox broker. Ask the person who deployed your build for:

- the HTTPS temporary-key endpoint; and
- the broker token.

Open **Settings**, enter both values, and select **Save**.

Before a class, open **Course Context** to enter optional course, lecturer, school, region, and terminology information. Select **Prepare Terms** to merge safe suggestions with your manual list.

Return to the main screen, allow microphone access, and start the session. The app saves the recording and bilingual transcript locally while Soniox provides live transcription and translation.

Open **History** to review, play, share, or delete saved mobile sessions.

## 7. Privacy by Mode

### macOS local modes

- Audio from the microphone or the computer is processed locally after models are downloaded.
- Recording, transcript, translation, and summary remain on the Mac.
- Apple and model-hosting services may be contacted for required language assets and model downloads.

### Soniox mode

- Live audio from the selected source and the course details you enter are sent to Soniox. Your school name is sent for lectures but not for meetings.
- The saved recording is uploaded only if you turn on transcription after class or choose to transcribe a session again in History.
- Prepared course context and approved terminology may be sent with the stream.
- The local app stores the recording, transcript, and summary.
- Consult Soniox terms and privacy information before use.

### Credentials

- macOS stores the Soniox API key in Keychain. After an update macOS may ask you to allow access again; until you answer, the status bar says so and a Soniox session cannot start.
- iPhone stores the broker token in Keychain.
- The permanent iPhone Soniox key belongs only in Worker secrets.

## 8. Troubleshooting

### High accuracy cannot be selected

It needs an Apple Silicon Mac and a build that includes the Metal library. Point at the mode picker to see which one is missing.

### No microphone activity

- Check System Settings or iOS Settings for microphone permission.
- Select the intended device again.
- On macOS, refresh the input-device list and run the microphone test.
- Disconnect unstable Continuity or Bluetooth devices when diagnosing capture problems.

### Subtitles are delayed

- Verify the network before using Soniox.
- Keep the microphone close to the lecturer and avoid covering it.
- Use High accuracy for difficult local lectures, but expect longer post-processing.
- Use Energy-saving when latency and battery life matter more than difficult-accent accuracy.

### Soniox stops after a network interruption

LingoSlate keeps recording and keeps retrying until the network returns or you select **Stop**. After reconnecting, captions continue with what is being said now. Roughly the last minute of audio it could not send is transcribed at the same time, and those captions appear in their place within about half a minute. Captions for a longer outage are missing and the status bar says so when the class ends, but the recording is complete. If you select **Stop** soon after an outage, finishing the captions can take up to 45 seconds. If Soniox rejects the connection, for example because the account has no credit, captions stop and the status bar says so while the recording continues.

### Chinese text is missing

- Confirm **Show Chinese** is enabled for live display.
- In local mode, make sure the Apple English and Simplified Chinese language assets are installed.
- In Soniox mode, confirm the key or broker is configured and has credit.

### A session was not ended manually

If the microphone disappears during a class, for example because a headset runs out of battery, LingoSlate continues with another one and says so in the status bar. Quitting during a class saves it first, which can take up to a minute. After a crash or power loss, reopen LingoSlate and check History: the recording is recovered up to the last moments, and captions up to about 15 seconds before the interruption. A Mac sleep lasting ten minutes also triggers automatic finalization.

### Disk usage is growing

During a class the recording is stored uncompressed, about 350 MB per hour with a 48 kHz microphone. It is converted to a much smaller M4A when the class ends.

Saved recordings use about 29 MB per hour with a 48 kHz microphone, while optional models use several gigabytes. Export sessions you need, delete sessions from History, and remove model caches only when you are prepared to download them again.
