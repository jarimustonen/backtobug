# Back to Bug

**Found a bug? Save how you got there.**

Back to Bug keeps a rolling recording of your screen. Press **⌘⇧B** or click **Save replay** in the menu bar to save the last 60 seconds as an MP4. Attach it to your bug report without having to reproduce the bug again.

This fork adds a replay editor. [Build it from source](#build-from-source) to use the editor. The [upstream releases](https://github.com/skarpovdev/backtobug/releases/latest) contain the original recorder.

Free and open source under the [MIT license](LICENSE). Requires **macOS 14 or newer**. One universal download for Apple Silicon and Intel Macs.

<p>
  <img src="assets/menu-light.png" alt="Back to Bug menu bar panel in light mode, with a full 60-second replay buffer, Save replay button, and recent replays" width="360">
  <img src="assets/menu-dark.png" alt="The same Back to Bug menu bar panel in dark mode" width="360">
</p>

*UI previews with sample replay entries.*

## Install

1. [Build the app](#build-from-source) and locate the `.dmg` in `dist/`. Quit any other running copy so the global shortcut is available.
2. Open it and drag **Back to Bug** into **Applications**.
3. Launch the app. It lives in the macOS menu bar.
4. Click **Enable screen recording** and allow Back to Bug in **System Settings → Privacy & Security → Screen Recording** (called **Screen & System Audio Recording** on newer macOS versions). Restart the app if macOS asks.

Local builds without a Developer ID are ad-hoc signed. macOS may ask you to confirm the first launch and grant Screen Recording permission.

## Use it while testing

Let the buffer fill while you use the app you are testing. When something goes wrong, press **⌘⇧B** from any app, or open Back to Bug from the menu bar and click **Save replay**. Recording continues while the replay is saved.

Replays go to **`~/Movies/Back to Bug`** by default. Click a recent replay to play it, use its folder button to reveal it in Finder, or choose **Open folder** to see all saved videos.

### Trim and crop

The editor opens after each save, paused near the end. You can reopen it with the crop button beside a recent replay.

1. **Shift-drag** anywhere on the filmstrip in either direction to select a time range. Release and press **Space** to play from the start of the selection. Drag the yellow handles to refine it. For precise cuts, scrub the filmstrip, step with **←** and **→**, and press **I** on the first frame and **O** on the last frame to keep.
2. Drag a rectangle on the video. When you release, the preview zooms in with room to drag the edges outward. Drag inside to move the crop, or choose **Show full frame** to make a larger adjustment without losing the selection.
3. Use **Space** to play or pause. Trimming automatically loops the selection. Press **L** or click the loop button to override this for the current editor window. Looping and the ¼× and ½× speeds only affect the preview.
4. Choose **Export copy** (**⌘S**) to reveal a new MP4 in Finder, or **Copy edited clip path** (**⇧⌘C**) to put its full path on the clipboard without opening Finder. The latter reuses the last export from this window if the crop and trim still match and the file exists.

While paused, press **⌘C** to copy the current frame as a PNG at source resolution with the crop applied. During playback this shortcut does nothing.

The full original stays in the same folder even if you close the editor without exporting. Share the edited file if the original contains private information.

Use **⌘Z** to undo and **⇧⌘Z** to redo crop and trim changes, including resets. Each drag counts as one change. Each editor window has its own history.

### Recorder settings

Open **Settings** at the bottom of the panel to change:

| Setting | Options |
| --- | --- |
| Replay length | 5 seconds to 10 minutes; 60 seconds by default |
| Display | Follow the main display or record a specific monitor |
| Quality | Efficient, Balanced, or Extra sharp; up to 1920, 2560, or 3840 px on the longest side |
| Frame rate | 15, 30, or 60 fps |
| Pointer | Show the cursor and highlight clicks; click highlighting requires macOS 15+ |
| Save location | Choose a folder for your MP4 files |
| Shortcut | Choose your own global save shortcut |
| Startup | Launch at login and start recording automatically |

Click **Save changes** to apply your settings. Pause recording from the panel whenever you need to; pausing clears the rolling buffer.

## Privacy and limits

- **Local processing.** No accounts, uploads, analytics, or network requests. Screen recording and video encoding happen on your Mac.
- **A rolling buffer in memory.** Encoded video stays in RAM until you save a replay. Older frames are discarded automatically. Saved replays remain in your chosen folder until you delete them.
- **Screen access is broad.** The selected display can include other apps and sensitive content. Back to Bug excludes its own windows from capture.
- **Video only.** Replays are H.264 MP4 files without microphone or system audio.
- **A bounded buffer.** Encoded video is capped at 512 MiB. Long durations and high quality can reduce how much history fits. The panel shows the actual available duration; a new recording also needs time to fill.
- **A fresh buffer after interruptions.** Sleep, screen lock, display changes, and capture-setting changes can clear or restart the buffer.
- **Changing monitors.** When a display connects or disconnects, active capture waits for macOS to finish updating the display list. **Main display** follows the current main screen. If a specific monitor is selected, capture waits for it to return. You can choose a different display in Settings or press Pause to cancel automatic recovery.
- **Interrupted connection.** If Back to Bug loses its connection to the macOS capture service, it clears the buffer and retries after 0.5, 1, 2, 4, and 8 seconds. Press Pause to cancel. After five unsuccessful retries, recording pauses with an error. Recording for 30 seconds resets the retry limit.
- **Stalled capture.** If macOS sends no screen callbacks for 3 seconds, the recorder clears the stale buffer and restarts capture. A second stall within 30 seconds pauses recording with an error. An unchanged desktop still counts as live when macOS sends idle callbacks.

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
# Run from the root of this fork.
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

Tagged GitHub releases require the Actions secrets `APPLE_CERTIFICATE_BASE64` (a Base64-encoded Developer ID PKCS12 file), `APPLE_CERTIFICATE_PASSWORD`, `APPLE_ID`, and `APPLE_APP_SPECIFIC_PASSWORD`, plus the repository variables `APPLE_TEAM_ID` and `APPLE_SIGNING_IDENTITY`. Branch and pull request builds use ad-hoc signing. A tagged release is published only after notarization and Gatekeeper verification succeed.

### How it works

ScreenCaptureKit captures the selected display. VideoToolbox encodes frames as H.264, and a rolling buffer retains recent encoded frames. Saving takes a snapshot of that buffer and writes an MP4 through AVFoundation.

| Location | Responsibility |
| --- | --- |
| `Sources/BackToBug` | SwiftUI/AppKit interface, screen capture, settings, and global shortcut |
| `Sources/ReplayCore` | Video encoding, rolling buffer, and MP4 export |
| `Tests/ReplayCoreTests` | Buffer retention, memory limits, and encode/export tests |
| `Tests/BackToBugTests` | Display change and capture recovery tests |
| `scripts/build.sh` | Universal app, signing, DMG, and checksums |
| `.github/workflows/build.yml` | Tests and builds for pushes and PRs; notarized releases for version tags |

## Contributing

Bug reports, fixes, and UI improvements are welcome. You can fork the project, modify it, and distribute your changes under the MIT license.

1. [Fork the repository](https://github.com/skarpovdev/backtobug/fork) and clone your fork.
2. Create a branch from the latest `main`, for example `skarpov/fix-shortcut`.
3. Keep the change focused. Run `swift test` and `bash scripts/build.sh`. For capture, shortcut, or UI changes, also try the built app on macOS.
4. Open a pull request against `main`. Describe the problem, the change, and how you checked it. Include a screenshot for visible UI changes when useful.

For a substantial feature, open an issue first so we can agree on the scope. There is no contributor agreement to sign; contributions are provided under this repository's MIT license.

When [reporting a bug](https://github.com/skarpovdev/backtobug/issues/new), include the app version, macOS version, Mac model, capture settings, reproduction steps, and any error shown in the panel. Check a replay for private information before attaching it.

## License

[MIT](LICENSE) © 2026 Sergey Karpov.
