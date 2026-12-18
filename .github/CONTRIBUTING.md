# Contributing to Boyle for Mac

See the [README](../README.md) for what Boyle does. This page holds the install steps, the build commands and how the code fits together. The [docs](../docs/use.md) hold the guides.

## Install

1. Download `Boyle.zip` from the Releases page and unzip it.
2. Move `Boyle.app` to the Applications folder.
3. Right-click the app and choose **Open** the first time. The app is not notarized, so macOS asks you to confirm.
4. Paste your Sarvam API key when Boyle asks for it.
5. Allow **Accessibility** access when macOS asks. Boyle needs it to read the selected text of other apps.

To start Boyle each time you log in, click the menu bar icon and turn on **Start at Login**.

## Build from source

You need the Xcode command line tools.

```bash
./build.sh
```

```bash
open Boyle.app
```

`build.sh` removes any old `Boyle.app`, writes its `Info.plist`, copies `Boyle.icns`, compiles `main.swift` with `swiftc`, and signs the app ad hoc. The signing rule names the app by its identifier `local.boyle`, so macOS keeps the Accessibility permission across rebuilds. The app needs macOS 13 or newer.

## How the pieces fit

The whole app is one file, `main.swift`. Each part sits under its own `MARK` comment.

| Part | What it does |
|------|--------------|
| `Config` | The Sarvam endpoint, model, voices, speeds, chunk size and retry settings |
| `Log` | Writes one line per step to `~/Library/Logs/Boyle.log` |
| `Prefs` | Saves the chosen voice and speed |
| `KeyStore` | Reads and writes the Sarvam API key file |
| `TextChunker` | Cleans the text, splits it into chunks and picks the language code |
| `SarvamTTS` | Sends one chunk to Sarvam, retries, and explains errors |
| `Reader` | Holds the queue of chunks and plays the audio |
| `Selection` | Gets the selected text of the frontmost app |
| `PlayerPanel`, `PlayerController` | The floating player |
| `AppDelegate` | The menu bar icon, the menu, the hotkeys and the Services entry |

The order of work for a read: a hotkey, the menu item or the Services entry starts `Selection`. The text goes to `TextChunker`, then each chunk goes to `SarvamTTS`. `Reader` plays the audio chunk by chunk while the next chunks are made.

## Settings in the code

| Setting | Value |
|---------|-------|
| Model | `bulbul:v4-flash` |
| Default voice | `simran_enhi_customer` |
| Speeds | 0.75, 1.0, 1.2, 1.5, 1.75, 2.0 |
| Default speed | 1.2 |
| Characters per request | 320 at most |
| Chunks made ahead | 4 |
| Parallel requests | 3 at most |
| Request timeout | 25 seconds |
| Attempts per chunk | 4 |

## Tests

The repository has no test suite. Run `./build.sh`, open the app, and read a selection in a native app, in Slack and from the clipboard.
