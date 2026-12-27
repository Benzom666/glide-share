# Glide, "Jarvis" setup

A customised copy of [Glide](https://github.com/kendrekaran/glide), a voice assistant that operates a Mac
by reading the screen and moving the mouse and keyboard. This version is always listening, answers as "Jarvis",
and speaks its replies.

> **Glide is a macOS app. It does not run on CachyOS or any other Linux as it stands.**
> On CachyOS you can use the persona with Claude Code today (step 1), and use this repo as the starting
> point for a Linux port (steps 2 and 3). There is no Linux version of the screen control or voice here.

## What's in here

| Path | What it is |
|---|---|
| `app/` | Full Glide source with the Jarvis changes applied |
| `patches/jarvis.patch` | Only the Jarvis changes, against upstream commit `c319bca` |
| `settings/jarvis-settings.json` | The settings in use |
| `settings/persona.txt` | The Jarvis persona (same text as `customInstructions` in the JSON) |
| `LICENSE` | Glide's MIT licence |

Left out on purpose: API keys and sign-ins, the voiceprint, logs, recordings, history, built apps and downloaded
models. You need your own Claude account.

## What was customised

- **Always listening**, with the wake word "Jarvis" and close mishearings of it (`WakeWord.swift`, `JarvisMode.swift`).
- **Open listening**: also acts without the name when an on-device model decides you're talking to it
  (`AddresseeCheck.swift`). Requests with words such as delete, buy or pay still need the name.
- **Longer pauses** so you aren't cut off: 1.2 s for up to 5 words, 2.2 s for longer requests, 3 s after an
  unfinished word. Words that start within 3 s of sending are added to the request.
- **Natural British voice**: Kokoro `bm_george` at 1.05x (`NaturalVoice.swift`).
- **Optional voice check** that ignores other people (`VoiceID.swift`). Off in these settings.
- **Built-in microphone** option and fixes for changing audio devices (`MicrophoneChoice.swift`, `SpeechListener.swift`).
- **Auto-approve**: never asks for confirmation.

| Setting | Value | Setting | Value |
|---|---|---|---|
| `model` | `opus` | `jarvisMode` | on |
| `effort` | `low` | `openListening` | on |
| `mouseSpeed` | `instant` | `onlyMyVoice` | off |
| `screenshotWidth` | 1024 | `useMacMicrophone` | on |
| `maxStepsPerTask` | 80 | `voiceAccuracy` | `appleOnly` |
| `instantCommands` | on | `voiceCommitPause` | 0.8 s |
| `pauseOnUserInput` | **off** | `speakReplies` | on |
| `autoApprove` | **on** | | |

> **Careful:** `autoApprove` on, `pauseOnUserInput` off and `openListening` on together mean that something
> overheard can be acted on with no confirmation, and touching the mouse won't pause it. In a port, start with
> auto-approve off.

## CachyOS setup

Package names were checked in December 2026. None of these steps has been run on a CachyOS machine.

### 1. Use the persona with Claude Code (no port needed)

```bash
sudo pacman -Syu --needed git base-devel
paru -S claude-code        # AUR
claude                     # sign in with your own account, then exit
```

From this folder:

```bash
claude --model opus --effort low --append-system-prompt "$(cat settings/persona.txt)"
```

This gives you the Jarvis manner in a terminal. It has no wake word, spoken replies or mouse control.

### 2. Get the tools for a port

```bash
paru -S swift-bin                                   # Swift toolchain, AUR
sudo pacman -S --needed ydotool at-spi2-core python-gobject ollama
```

`ydotool` needs its `ydotoold` service running and access to `/dev/uinput`.

### 3. Port it

Start with `app/Sources/GlideCore`: the agent loop, command parser, Claude connection, prompt, risk checks and wake
word. It has no user interface, but **it does not compile on Linux yet**. Needed first:

- Remove `import CoreGraphics`. `CGPoint`, `CGSize` and `CGRect` come from Foundation on Linux.
  `KeyCodes.swift` also uses `CGEventFlags` and Mac key codes; replace them with Linux input codes.
- Replace `import os`: `Logger` with swift-log, `OSAllocatedUnfairLock` with a small `NSLock` wrapper.
- `HTTPModelSession`, `HTTPModelWire` and `OpenCodeSession` stream with `URLSession.bytes`. Add
  `import FoundationNetworking` and expect to need another streaming client, such as AsyncHTTPClient.
- `ClaudeCLI.hasSavedLogin` calls `/usr/bin/security`. On Linux, rely on its credentials-file check.
- Rewrite the Mac wording and shortcuts in `SystemPrompt.swift` (`cmd+…`, Finder, Safari, Dock).
- Make the `Glide` target and FluidAudio macOS-only in both `Package.swift` files.

Then try:

```bash
cd app && swift build --target GlideCore
```

Everything in `app/Sources/Glide` needs a new Linux implementation, listed below.

## macOS-only parts and Linux replacements

These are suggestions to start from, not tested choices.

| Part | macOS technology | Files in `app/Sources/Glide` | Linux candidate |
|---|---|---|---|
| Reading screen elements | Accessibility (AX) API | `Perception/PerceptionAX*` | AT-SPI2 |
| Screenshots | ScreenCaptureKit | `Perception/PerceptionScreenCapture` | xdg-desktop-portal ScreenCast with PipeWire |
| Mouse and keyboard | CGEvent, Carbon | `Actuation/InputController`, `ActuationKeyboardLayout` | ydotool, or the RemoteDesktop portal |
| Opening apps, windows | NSWorkspace, AX | `Actuation/AppLauncher`, `ActuationWindows` | `gtk-launch`, `xdg-open`, KWin scripting |
| Global shortcut | Carbon hot keys | `System/GlobalHotKey` | GlobalShortcuts portal, or a KDE shortcut |
| Speech to text | Apple Speech | `System/AnalyzerSpeechEngine`, `LegacySpeechEngine` | whisper.cpp or faster-whisper |
| Better transcription | Cohere Transcribe, Core ML build | `System/VoiceModelStore` | The original Cohere model, or Whisper |
| Microphone | AVFoundation | `System/MicrophoneChoice`, `SpeechListener`, `SpeechAudioSink` | PipeWire |
| Headphone detection | Core Audio | `System/HeadphoneOutput` | PipeWire / `wpctl` |
| Jarvis voice | Kokoro, Core ML build | `System/NaturalVoice`, `ReplySpeaker` | Kokoro-82M in Python or ONNX; it has the same `bm_george` voice |
| "Is that for me?" check | Apple on-device model | `System/AddresseeCheck` | A small local model in Ollama; the prompts can be reused |
| Voice check | CAM++, Core ML build | `System/VoiceID` | CAM++ in ONNX; redo the 0.40 threshold |
| Panel, overlay, settings | AppKit, SwiftUI | `UI/`, `App/AppDelegate` | Qt/QML or GTK4 with layer-shell |
| Settings and keys | UserDefaults, Keychain | `Contracts/AppSettings`, `System/KeychainStore` | JSON in `~/.config`, Secret Service |
| Permissions | macOS privacy prompts | `System/PermissionsManager` | Portal prompts, `/dev/uinput` access |
| Build and signing | codesign, iconutil | `app/scripts/` | PKGBUILD |

On KDE Plasma and GNOME under Wayland, avoid `grim` and `wtype`: they need compositor features found mainly in
wlroots-style compositors such as Sway and Hyprland.

`JarvisMode.swift` is mostly plain logic (states, timing, joining requests), so port that behaviour directly.

## On a Mac

`app/scripts/build_app.sh --install` builds and installs it. `app/README.md` has the requirements. Then enter the
values above in Glide's Settings.

## Licence

Glide is MIT licensed, copyright "Glide contributors". The app, its source and modified versions may be shared,
as long as the `LICENSE` file stays with them. The Jarvis changes here are shared under the same terms.

Not included, but used by the app: FluidAudio, Kokoro-82M and Cohere Transcribe 2.0 Nano, all published as
Apache-2.0. Check the CAM++ model's own terms if you use the voice check. Claude Code is separate, proprietary
software: install it from its own source.
