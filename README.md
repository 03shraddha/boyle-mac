<h1 align="center">🔊 Boyle for Mac</h1>

<p align="center"><b>Reads the text you select in any Mac app out loud, with one shortcut.</b></p>

<p align="center"><img src="assets/readme/hero.png" width="360" alt="The Boyle player panel with back, pause and forward buttons, the speed 1.2x, and the message Select text in any app, then press Control+Option+R"></p>

<p align="center"><a href="https://github.com/03shraddha/boyle-mac"><img alt="GitHub stars" src="https://img.shields.io/github/stars/03shraddha/boyle-mac?logo=github&label=stars"></a> <a href="https://www.apple.com/macos/"><img alt="runs on macOS" src="https://img.shields.io/badge/runs_on-macOS-1e1b4b?logo=apple&logoColor=white"></a> <a href="https://www.sarvam.ai"><img alt="works with Sarvam AI" src="https://img.shields.io/badge/works_with-Sarvam_AI-1e1b4b"></a></p>

A small Mac menu bar app. Select text in any app and Boyle reads it out loud with Sarvam Bulbul TTS.

## Features

Boyle for Mac reads the text you select out loud, in a small player at the top right of your screen.

<p align="center">⚡<br><b>Read in one press</b><br>Select text, press one shortcut, and the audio starts.</p>

<p align="center">🪟<br><b>Works where you read</b><br>It works in Slack, Claude, Mail, Preview (PDFs), Notes, and browsers.</p>

<p align="center">🎚️<br><b>Your own pace</b><br>Pause, skip back or forward one sentence, or change the speed from the player.</p>

<p align="center">🗣️<br><b>Indian languages</b><br>Boyle reads Hindi, Tamil, Bengali and other Indian scripts, and Indian English.</p>

<p align="center">📋<br><b>Your clipboard stays yours</b><br>Boyle puts back what you had copied.</p>

## How it reads the selection

Boyle tries three ways, in this order:

1. It asks macOS for the selected text of the focused app. Native apps (Mail, Notes, Preview) answer.
2. It presses the app's own Edit > Copy menu item. Slack, Claude, and other Electron apps need this way.
3. It sends Command+C as key presses.

Ways 2 and 3 use the clipboard. Boyle saves your clipboard content first and puts it back after.

If all three fail, copy the text with Command+C and press **Control+Option+C**. That way needs no permission.

A click on the Dock icon while Boyle runs reads the selection of the app you were in.

## Sarvam TTS settings

Boyle follows the Sarvam guide: it always sends the speaker, turns on enable_preprocessing so numbers and dates are read as words, picks the language code from the script of each sentence (10 languages), and keeps each request far below the 2,500 character limit. It retries only HTTP 429, 500, 502, 503, and 504, waits 1 s, 2 s, then 4 s, and obeys Retry-After.

## Fit

- Use it when you want to hear text from Slack, Mail, a PDF or a web page.
- Look elsewhere when you need audio without internet: Boyle sends the selected text to Sarvam to make it.
- Look elsewhere when you do not have a Sarvam API key: Boyle makes no audio without one.

Download the app from the Releases page, move it to your Applications folder, and paste your Sarvam API key when Boyle asks for it.

## How it compares

| | [03shraddha/boyle-mac](https://github.com/03shraddha/boyle-mac) | [OneRedOak/speed-read](https://github.com/OneRedOak/speed-read) | [tilakp/aloud](https://github.com/tilakp/aloud) |
|---|---|---|---|
| Hotkey | ✅ | ✅ | ✅ |
| Works offline | ❌ | Optional | ✅ |
| Voices | Sarvam | ElevenLabs, Kokoro | Kokoro |
| Credential | API key | Optional | None |
| Installation | Binary | Source | Binary |

## Security and limits

Boyle needs one credential, your Sarvam API key. It stays on your Mac, readable only by you. Boyle sends the selected text to api.sarvam.ai to make the audio. It sends nothing else.

- ❌ sends telemetry
- ❌ updates itself
- ❌ writes your text to its log. The log holds text lengths only.
- ❌ keeps your clipboard changed. It saves your clipboard first and puts it back after.
