# Maintaining LingoSlate

How changes reach `main`, how test builds are published, and what has to be checked on a real Mac.

## 1. Branches

- `main` is the default branch: what GitHub shows and what `git clone` checks out.
- Work happens on a branch such as `feat/...` or `fix/...` and reaches `main` through a pull request.
- There is one code base for Apple Silicon and Intel. Handle a difference at runtime or with `#if arch(arm64)`, not with a branch per chip.

CI runs for every pull request and for `main`:

| Check | What it covers |
| --- | --- |
| `swift` | Unit tests on Apple Silicon, starting the computer audio capture, and an iOS simulator build |
| `release-app / AppleSilicon` and `release-app / Intel` | Release build, signature, and starting and quitting the packaged app |
| `key-broker` | Tests of the Cloudflare Worker |

The Intel runner is slow and sometimes has a queue of several hours. To save it, push several commits together: a new push cancels the run in progress.

## 2. Merge a pull request into `main`

1. Finish the [checks on a real Mac](#4-check-on-a-real-mac) for the parts that changed.
2. Mark the pull request as ready and merge it with **Create a merge commit**.

```bash
gh pr ready <number>
gh pr merge <number> --merge
```

### Stacked pull requests

A stacked pull request targets the branch of another one instead of `main`. Merge from the bottom up:

```bash
# 1. The lower pull request goes into main.
gh pr ready <lower>
gh pr merge <lower> --merge

# 2. Point the upper one at main, then merge it.
gh pr edit <upper> --base main
gh pr ready <upper>
gh pr merge <upper> --merge

# 3. Check that nothing was left behind. This prints nothing when main has everything.
git fetch origin
git diff origin/main origin/<upper-branch>
```

Two mistakes to avoid:

- **Skipping the new base.** GitHub then merges the upper pull request into the lower branch and shows it as merged, but `main` does not have the changes.
- **Squashing the lower pull request.** Its commits get new identities, so the upper one shows the same changes again and conflicts.

Delete the merged branches only after the last check.

## 3. Publish a test build

Push a tag that starts with `v`:

```bash
git tag v0.2.0-beta.2
git push origin v0.2.0-beta.2
```

The Release workflow builds the app for both chips, starts and quits each build, and publishes them as a pre-release together with `install.sh`. Nothing is published if one of the builds fails. The workflow does not run the unit tests, so tag only a commit that has passed CI.

Published files are public. Use a new tag for a fix instead of moving a tag that people may have installed.

The installer checks the download, refuses to run while LingoSlate is open, and keeps one previous version as `~/Applications/LingoSlate-previous.app`. To go back, quit LingoSlate, delete `LingoSlate.app`, and rename the previous version.

## 4. Check on a real Mac

CI has no microphone, no headphones, and nobody to answer permission prompts, and it does not use a real Soniox account. Check these on both an Apple Silicon and an Intel Mac before a merge that touches them:

| Check | Expected result |
| --- | --- |
| Record for two minutes with the microphone and stop | The recording is as long as the session; no dropped audio in the status bar |
| Turn off Wi-Fi for 30 seconds while recording with Soniox, once with the microphone and once with **电脑声音** | The status bar reports reconnecting and then the recovery; new captions are at most a few seconds late; captions for the gap appear; the recording is complete |
| Press Cmd+Q while recording | The app quits within a minute; History has the full recording without an interruption notice |
| Play a video with **电脑声音** and headphones; unplug and reconnect them | macOS asks for permission once; captions appear and continue after the change |
| Press ⇧⌘M during a session | The strip stays above a full-screen app, can be moved, and returns to the main window |
| Play from a caption in History | Sound and caption match, also at other speeds |
| Look at the mode picker on an Intel Mac | High accuracy is greyed out |

The offline test needs a microphone that does not depend on Wi-Fi. A wireless iPhone microphone disappears together with the network.

### Where to look when something fails

LingoSlate does not write a log of its own.

- `~/Library/Application Support/LingoSlate/Sessions/<id>.json`: `failureMessage`, `audioCaptureDiagnostics` (device, sample rate, dropped audio, route changes), and the time of each segment.
- The recording with the same name. A hidden `.<id>-….pcm` file (`ls -A`) means that a class is still running or was interrupted; the app converts it at the next launch.
- `~/Library/Logs/DiagnosticReports/LingoSlate*` for crash reports.

These files contain what was said in class. Do not attach them to a public issue.
