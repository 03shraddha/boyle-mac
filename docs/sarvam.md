# Sarvam TTS settings

This page lists what Boyle sends to Sarvam and how it retries. See the [README](../README.md) for what Boyle sends and keeps.

The README holds the rules Boyle follows for each request: see [Sarvam TTS settings](../README.md#sarvam-tts-settings).

## Request

| Field | Value |
|-------|-------|
| Endpoint | `https://api.sarvam.ai/text-to-speech` |
| Key header | `api-subscription-key` |
| Model | `bulbul:v4-flash` |
| Audio | MP3, 24,000 Hz |
| Pace | 1.0 (the speed buttons change the playback speed) |
| Temperature | 0.6 |
| Characters per request | 320 at most |

## Retries

Boyle makes up to 4 attempts per chunk. A request that fails with a network error, or that answers 200 without audio, also retries. A used-up seat budget never retries. When Sarvam refuses a saved voice, Boyle switches to the default voice and tries again.

## The key file

The API key stays on your Mac in `~/Library/Application Support/Boyle/sarvam-key`, readable only by you.

Boyle does not use the Keychain. The app is signed ad hoc, and the Keychain ties access to the exact build, so every rebuild would ask for the login password again.
