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
| Control+Option+C | Read the clipboard (copy the text first) |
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

Boyle tries three ways, in this order:

1. It asks macOS for the selected text of the focused app. Native apps (Mail, Notes, Preview) answer.
2. It presses the app's own Edit > Copy menu item. Slack, Claude, and other Electron apps need this way.
3. It sends Command+C as key presses.

Ways 2 and 3 use the clipboard. Boyle saves your clipboard content first and puts it back after.

If all three fail, copy the text with Command+C and press **Control+Option+C**. That way needs no permission.

A click on the Dock icon while Boyle runs reads the selection of the app you were in.

## If something fails

Boyle writes one line per step to `~/Library/Logs/Boyle.log`. The log holds text lengths only, never the text.

## Sarvam TTS settings

Boyle follows the Sarvam guide: it always sends the speaker, turns on `enable_preprocessing` so numbers and dates are read as words, picks the language code from the script of each sentence (11 languages), and keeps each request far below the 2,500 character limit. It retries only HTTP 429, 500, 502, and 503, waits 1 s, 2 s, then 4 s, and obeys `Retry-After`.

## Privacy

Boyle sends the selected text to `api.sarvam.ai` to make the audio. It sends nothing else. The API key stays on your Mac in `~/Library/Application Support/Boyle/sarvam-key`, readable only by you.
