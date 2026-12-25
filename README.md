# Boyle for Mac

A small Mac menu bar app. Select text in any app and Boyle reads it out loud with Sarvam Bulbul TTS.

It works in Slack, Claude, Mail, Preview (PDFs), Notes, and browsers.

## Use it

1. Select text in any app.
2. Press **Control+Option+R**.
3. A player opens at the top right of the screen and the audio starts.

| Control | What it does |
|---------|--------------|
| Control+Option+R | Read the selected text |
| Control+Option+P | Pause or play |
| Control+Option+C | Read the clipboard (copy the text first) |
| Back and Forward buttons | Move one sentence |
| Round button | Pause or play |
| A click on a word | Play from that word |
| Slider | Move to another place in the text |
| 1.2× button | Change the speed |
| Sliders button | Show or hide the settings |
| ✕ button | Stop and close the player |

The menu bar icon has the same commands, a voice list, and a speed list. In native Mac apps you can also right-click the selection and choose **Services > Read Aloud with Boyle**.

## Player

The player shows the whole text. The sentence that plays has a light colour, and the word the voice says has a stronger colour. Bulbul sends no word times, so Boyle works out the word from how far the audio has played. The word mark can be a word or two off.

Under the text, the slider shows how far you are, counted in characters. The label at the right says about how many minutes are left at the current speed.

The sliders button opens the settings:

| Setting | What it does |
|---------|--------------|
| Reading voice | Changes the voice. The sentence that plays ends in the old voice. |
| Follow as I listen | Scrolls the text to keep the sentence that plays in view. If you scroll by hand, Boyle follows again at the next sentence. |
| Keep reading line centered | Holds the line that plays in the middle of the text. |
| Prepare audio on open | Gets the audio of the next four sentences early, so there is no wait between them. Turn it off to make one call at a time. |
| Save audio for faster resume | Keeps the audio in `~/Library/Caches/Boyle/`, so the same text plays again with no call to Sarvam. |
| Highlight colors | Six colours. **Reset** goes back to purple. |
| Start over | Plays from the first sentence. |

If you stop a read and then read the same text again, Boyle starts at the sentence where you stopped. **Start over** takes you back to the top.

Boyle removes saved audio after 30 days, and removes the oldest audio first when the folder is larger than 200 MB. The file names are hashes, so the folder holds no readable text.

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

Boyle sends the selected text to `api.sarvam.ai` to make the audio. It sends nothing else. Saved audio stays on your Mac. The API key stays on your Mac in `~/Library/Application Support/Boyle/sarvam-key`, readable only by you.
