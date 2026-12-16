# Boyle for Mac

A small Mac menu bar app. Select text in any app and Boyle reads it out loud with Sarvam Bulbul TTS.

It works in Slack, Claude, Mail, Preview (PDFs), Notes, and browsers.

## Use it

1. Select text in any app.
2. Press **Control+Option+R**.
3. A small player opens at the top right of the screen and the audio starts.

| Control | What it does |
|---------|--------------|
| Control+Option+R | Read the selected text |
| Control+Option+P | Pause or play |
| Back and Forward buttons | Move one sentence |
| 1.2× button | Change the speed |
| ✕ button | Stop and close the player |

The menu bar icon has the same commands, a voice list, and a speed list. In native Mac apps you can also right-click the selection and choose **Services > Read Aloud with Boyle**.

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

## How it reads the selection

Boyle first asks macOS for the selected text of the focused app. Native apps answer this request. Slack, Claude, and other Electron apps do not, so Boyle then presses Cmd+C for you, reads the clipboard, and puts your earlier clipboard content back.

## Privacy

Boyle sends the selected text to `api.sarvam.ai` to make the audio. It sends nothing else. The API key stays on your Mac in `~/Library/Application Support/Boyle/sarvam-key`, readable only by you.
