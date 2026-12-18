# Boyle for Mac

A Mac menu bar app, in one Swift file. It reads the selected text of any app out loud with Sarvam Bulbul TTS.

- Source: `main.swift`. Build: `./build.sh`, which needs the Xcode command line tools.
- Run: `open Boyle.app`. The app needs a Sarvam API key and Accessibility access.
- Do not add a dependency. The build calls `swiftc` on one file.
- Keep the log free of the selected text. It holds lengths only.
- Keep the signing rule in `build.sh`. It keeps the Accessibility permission across rebuilds.
- Send the selected text to `api.sarvam.ai` and nowhere else.

Read [CONTRIBUTING](.github/CONTRIBUTING.md) for the install steps, the build and how the parts fit. Read [docs](docs/use.md) for the guides.
