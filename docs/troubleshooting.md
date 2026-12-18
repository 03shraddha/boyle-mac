# If something fails

This page says where to look when Boyle does not read. See [How Boyle reads the selection](selection.md) for the other ways to get text in.

Boyle writes one line per step to `~/Library/Logs/Boyle.log`. The log holds text lengths only, never the text.

The log restarts when it grows past 300,000 bytes.

## Messages in the player

| Message | What to do |
|---------|-----------|
| Sarvam did not accept the API key | Set the key again from the menu |
| The Sarvam account has no credits left | Add credits, then press Play |
| The Sarvam spend budget for this seat is used up | Wait for the budget to reset or raise it |
| Sarvam rate limit reached | Wait a moment, then press Play |
| Sarvam is not answering now | Press Play to try again |
| Cannot reach Sarvam | Check the internet connection, then press Play |

When another app already uses one of the Boyle shortcuts, the menu says so. Use the menu instead.
