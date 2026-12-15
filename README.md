# Back to Bug

**Found a bug? Save how you got there.**

Back to Bug keeps a rolling recording of your screen. Press **⌘⇧B** or use the menu bar button to save a replay as an MP4. The default replay length is 60 seconds. In Settings you can choose anywhere from 5 seconds to 10 minutes. Trim or crop a copy, then drag it into your bug report.

[**Download for macOS**](https://github.com/skarpovdev/backtobug/releases/latest) · [Report a bug](https://github.com/skarpovdev/backtobug/issues) · [Contribute](#contributing)

Free and open source under the [MIT license](LICENSE). Requires **macOS 14 or newer**. One universal download for Apple Silicon and Intel Macs.

<p>
  <img src="assets/menu-light.png" alt="Back to Bug menu bar panel in light mode, showing Save last 18 seconds, Pause &amp; clear, and thumbnails of recent replays" width="360">
  <img src="assets/menu-dark.png" alt="The same Back to Bug menu bar panel in dark mode" width="360">
</p>

*UI previews with sample replay entries.*

## Install

1. Download the `.dmg` from the [latest release](https://github.com/skarpovdev/backtobug/releases/latest).
2. Open it and drag **Back to Bug** into **Applications**.
3. Launch the app. It lives in the macOS menu bar.
4. Click **Enable screen recording** and allow Back to Bug in **System Settings → Privacy & Security → Screen Recording** (called **Screen & System Audio Recording** on newer macOS versions). If macOS asks you to quit and reopen, the panel opens again after relaunch so you can check the recording state.

**Releases from v0.1.2 onward are signed with Developer ID and notarized by Apple.** macOS may still ask you to confirm the first launch and grant Screen Recording permission. SHA-256 checksum files are included with each release.

Older releases and local builds without a Developer ID are ad-hoc signed. If macOS blocks one of these builds, use **System Settings → Privacy & Security → Open Anyway** after attempting to open it. Only do this for a build you trust.

## Use it while testing

When something goes wrong, press **⌘⇧B** from any app, or open Back to Bug from the menu bar and click **Save last … seconds**. You can save as soon as the buffer contains video. Recording continues while the replay is saved.

Replays go to **`~/Movies/Back to Bug`** by default. Click a recent replay to play it, drag it into an issue or chat to attach the MP4, or use its folder button to reveal it in Finder.

### Trim and crop a replay

Choose the crop button beside a saved replay to open **Trim & Crop**. Drag the yellow handles or Shift-drag the filmstrip to select a time range. In this example, the selection runs from 0:07 to 0:12.

![Trim editor showing five seconds selected with yellow handles on the filmstrip](assets/editor-trim.png)

To keep just part of the screen, drag a rectangle on the video. The editor zooms in when you release. Choose **Show full frame** to see the crop in context. **Export copy** saves a new MP4 beside the original and reveals it in Finder. The new row is labeled **Edited copy** so you can drag it into your report.

<details>
<summary>See the crop selection in dark mode</summary>

![Crop editor zoomed in on the order summary, with resize handles around the area to export](assets/editor-crop.png)

</details>

Press **L** to toggle looping, **⌘Z** to undo an edit, **⌘C** to copy the paused frame with the crop applied, or **⇧⌘C** to copy the edited clip’s path.

### Switching displays

When several displays are connected and only one is selected for recording, the panel lists the available displays as buttons. The one marked **Recording** (a record icon, a bold name, and a state label) is the display being captured. Click another to record there immediately; no Settings or confirmation needed. Switching clears the buffer, and the panel says so beforehand. Clicking the display already being recorded does nothing. While paused, clicking a display starts recording there with a fresh buffer. Displays with the same name are numbered, and a chosen display that is disconnected is flagged until you pick another or it returns. A choice made here is saved in **Settings → Record displays**. If **Follow main display** is selected, the panel notes that it follows the main display until you choose a specific one.

### Settings

Open **Settings** at the bottom of the panel to change:

| Setting | Options |
| --- | --- |
| Replay length | 5 seconds to 10 minutes; 60 seconds by default |
| Record displays | Follow the main display, choose one monitor, or opt in additional displays |
| Quality | Efficient, Balanced, or Extra sharp; up to 1920, 2560, or 3840 px on the longest side |
| Frame rate | 15, 30, or 60 fps |
| Pointer | Show the cursor and highlight clicks; click highlighting requires macOS 15+ |
| Save location | Choose a folder for your MP4 files |
| Shortcut | Choose your own global save shortcut |
| Startup | Launch at login and start recording automatically |

In **Settings → Record displays**, choose **Follow main display**, check individual monitors, or choose **Select all connected displays**. Selecting all includes the monitors connected at that moment. The panel shows a separate buffer for each screen. Click **Save** beside the display you want, or **Save all available replays** for a separate MP4 per screen. The global shortcut and plain CLI `save` use the **Default save display**. With multiple displays selected, each recording stays on its chosen monitor if the main display changes.

Click **Save changes** to apply your settings. Pause recording from the panel whenever you need to; pausing clears every selected display’s buffer.

## Control it from a script or an agent

Basic script control is available in **v0.3.0 and later**. Display IDs, `--display`, and `--all` require a build with multi-display recording. Open Back to Bug, turn on **Settings → Allow script control**, and click **Save changes**. Leave the app running while you use the CLI.

```sh
BTB="/Applications/Back to Bug.app/Contents/MacOS/BackToBug"
"$BTB" status   # list selected displays, their IDs, states, and buffered seconds
"$BTB" start    # start or resume recording
# Reproduce the bug. Run save once status shows buffered video.
"$BTB" save     # save a replay and print the path of the MP4
"$BTB" save --display 2  # use a display ID from status
"$BTB" save --all --json # save separate MP4s for all selected displays
"$BTB" pause    # pause and clear all selected displays
```

The CLI sends each command over a Unix socket in your account’s private temporary directory. Programs running under your macOS account can send commands. Each caller gets its own reply. `status --json` includes a `displays` array. For `save --all`, each entry contains its saved path and duration or an error. If only some saves succeed, plain output lists their paths, errors go to stderr, and the command exits with code 4. Use `--json` for the command, status, recorder state, buffered seconds and, on a successful save, the MP4 path and clip length. A successful `start` reports the current state, including `waitingForDisplay` or `reconnecting` while recovery is pending. Over SSH, use the same account as the running menu-bar app.

`--timeout SECONDS` sets how long the client waits (default 30, maximum 86400). A save already in progress may finish after the client exits. Exit codes are 0 for success, 2 for invalid arguments, 3 if the app is closed, 4 for a refused or failed command, and 5 if the app does not reply in time.

## Privacy and limits

- **Local processing.** No accounts, uploads, analytics, or network requests. Screen recording and video encoding happen on your Mac.
- **A rolling buffer in memory.** Encoded video stays in RAM until you save a replay. Older frames are discarded automatically. Saved replays remain in your chosen folder until you delete them.
- **Screen access is broad.** The selected display can include other apps and sensitive content. Back to Bug excludes its own windows from capture.
- **Video only.** Replays are H.264 MP4 files without microphone or system audio.
- **A bounded buffer.** The selected displays share a 512 MiB encoded-video limit equally. Long durations and high quality can reduce how much history fits. The panel shows the actual available duration; a new recording also needs time to fill.
- **A fresh buffer after interruptions.** Sleep, screen lock, display changes, and capture-setting changes can clear or restart the buffer.
- **Changing monitors.** When a display connects or disconnects, active capture waits for macOS to finish updating the display list. **Follow main display** follows the current main screen. If a selected monitor disconnects, its stream waits for it to return. Other selected monitors keep their replay history. You can choose a different display in Settings or press Pause to cancel automatic recovery.
- **Interrupted connection.** If Back to Bug loses its connection to the macOS capture service, it clears the buffer and retries after 0.5, 1, 2, 4, and 8 seconds. Press Pause to cancel. After five unsuccessful retries, recording pauses with an error. Recording for 30 seconds resets the retry limit.
- **Quiet displays.** If macOS stops sending frames or idle updates for 3 seconds, the panel shows the age of the last video. You can still save the buffered replay. Capture continues when updates return, omitting the unobserved gap from the MP4. **Gap omitted** indicates that the buffer still includes footage from before the gap. Pause, screen lock, and changes to the captured display still clear the buffer. With script control enabled, `status --json` includes the age of buffered video (`bufferAgeSeconds`), whether the buffer spans a gap (`containsCaptureGap`), and the most recent capture event (`lastCaptureEvent`) when available. Capture diagnostics are also available in Console under subsystem `app.backtobug.mac`, category `capture`.

The app is currently **macOS only**.

## Troubleshooting

**Screen access is enabled, but recording still fails**

Quit and reopen Back to Bug after granting permission. When switching from an older ad-hoc release or a local build, macOS may require permission again because the signing identity changes. If recording still fails, remove the old Back to Bug entry from Screen Recording settings, add the current app from Applications, and reopen it.

**The shortcut does not save a replay**

Check that recording is active and the buffer contains video. If Settings reports that the shortcut is unavailable, choose another combination; another app may already use it. You can also save from the menu bar.

**The saved clip is shorter than the chosen length**

The app can only save the history currently in its buffer. Wait for it to fill, or lower the quality, frame rate, or replay length if the memory cap is reached.

## Build from source

You need macOS and the full **Xcode 16.4 or newer** installation, with its command-line tools selected. CI uses Xcode 16.4. The project uses Swift Package Manager and has no external package dependencies.

```sh
git clone https://github.com/skarpovdev/backtobug.git
cd backtobug
swift test
bash scripts/build.sh
open "dist/Back to Bug.app"
```

The build produces a universal app bundle, an installable DMG, and a `.sha256` file in `dist/`. Grant Screen Recording permission to the built app to test live capture.

For repeated local builds, configure an Apple Development identity and a stable bundle identifier once per checkout. Use the same identifier as your existing local build to retain its settings.

```sh
git config --local backtobug.signingIdentity 'Apple Development: Your Name (TEAMID)'
git config --local backtobug.bundleID 'local.example.backtobug.editor'
bash scripts/build.sh --local
```

This signs `.build/local/Back to Bug.app` for local use and skips DMG packaging. macOS may ask for Screen Recording permission again when switching signing identities.

To create a signed and notarized distribution, provide your Developer ID signing identity and an existing `notarytool` Keychain profile:

```sh
SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="your-notary-profile" \
bash scripts/build.sh
```

Without those values, the script creates an ad-hoc signed local build.

To publish from GitHub, open [Actions → Build macOS app](https://github.com/skarpovdev/backtobug/actions/workflows/build.yml), click **Run workflow**, select `main`, and enter a new version such as `0.3.1`. The workflow tests the app, signs and notarizes the DMG, and publishes it with its checksum. Leave the version blank for a build only. Pushing a version tag such as `v0.3.1` also triggers a release.

GitHub releases require the Actions secrets `APPLE_CERTIFICATE_BASE64` (a Base64-encoded Developer ID PKCS12 file), `APPLE_CERTIFICATE_PASSWORD`, `APPLE_ID`, and `APPLE_APP_SPECIFIC_PASSWORD`, plus the repository variables `APPLE_TEAM_ID` and `APPLE_SIGNING_IDENTITY`. Branch and pull request builds use ad-hoc signing. A tagged release is published only after notarization and Gatekeeper verification succeed.

### How it works

ScreenCaptureKit captures each selected display. VideoToolbox encodes each stream as H.264, and a rolling buffer per display retains recent encoded frames. Saving takes a snapshot of each requested buffer and writes an MP4 through AVFoundation.

| Location | Responsibility |
| --- | --- |
| `Sources/BackToBug` | Menu bar panel, replay editor, screen capture, settings, global shortcut, and CLI |
| `Sources/ReplayCore` | Video encoding, rolling buffer, and MP4 export |
| `Tests/ReplayCoreTests` | Buffer retention, memory limits, and encode/export tests |
| `Tests/BackToBugTests` | Capture recovery, replay editing, and script control tests |
| `scripts/build.sh` | Universal app, signing, DMG, and checksums |
| `.github/workflows/build.yml` | Tests and builds for pushes and PRs; manual releases from main and releases for version tags |

## Contributing

Have a fix or feature? [Open a pull request](https://github.com/skarpovdev/backtobug/compare) against `main` directly. Opening an issue first is optional if you’d like to discuss the idea.

If you have write access, push your branch to this repository. Otherwise, push it to [your fork](https://github.com/skarpovdev/backtobug/fork). In either case, start from the latest `main`. For code changes, run `swift test` and `bash scripts/build.sh`. For capture, shortcut, or UI changes, also try the built app on macOS. In your pull request, describe the change and how you checked it. A screenshot helps for visible changes.

Contributions use the project’s [MIT license](LICENSE). There is no contributor agreement to sign.

When [reporting a bug](https://github.com/skarpovdev/backtobug/issues/new), include the app version, macOS version, Mac model, capture settings, reproduction steps, and any error shown in the panel. Check a replay for private information before attaching it.

## Contributors

- Thanks to [Raine Virta (@raine)](https://github.com/raine) for building and sharing the [original replay editor](https://github.com/raine/backtobug/commit/60f0f180fc558bf466a5deb9fe49a9d4f98c0e0b) and fixing capture recovery after display changes.
- Thanks to [Jari Mustonen (@jarimustonen)](https://github.com/jarimustonen) for contributing [command-line control of replay recording and saving](https://github.com/skarpovdev/backtobug/issues/4).

## License

[MIT](LICENSE) © 2026 Sergey Karpov.
