# index2paste

Hold the [Index 01](https://repebble.com) ring, talk, and the words are typed into whatever app is focused on your Mac.

```
Index 01 → Pebble app (phone) → webhook over Tailscale → index2paste (Mac) → Aqua dictation → ⌘V
```

A single-file Swift daemon with no dependencies. It checks the Index webhook's HMAC signature, sends the recording
to [Aqua](https://aquavoice.com)'s dictation API (which returns cleaned-up, punctuated text and formats it for the
focused app), pastes it with ⌘V, and half a second later puts back whatever was on your clipboard (every item and type,
so images and rich text survive too).

## Requirements

- macOS with the Xcode command line tools (`xcode-select --install`) for `swiftc`.
- [Tailscale](https://tailscale.com) on the Mac and the phone. The Pebble app sends the webhook from the phone, so the
  Mac only has to be reachable on your tailnet, not the internet.
- An Aqua API key with the `dictation` scope from https://app.aquavoice.com/api-dashboard. The API is billed separately
  from an Aqua subscription, at $0.49 per hour of audio (a few minutes a day costs pennies).

## Setup

1. `cp .env.example .env` and fill it in. Generate the signing secret with `openssl rand -hex 32`, or reuse the one
   the Index app already has.
2. `./install.sh` builds the daemon, signs it, and loads it as the LaunchAgent `dev.index2paste`, which starts at login.
   macOS asks you to allow `index2paste` under **System Settings → Privacy & Security → Accessibility**, which it needs
   to press ⌘V. Turn it on, then restart it with `launchctl kickstart -k gui/$(id -u)/dev.index2paste`.
3. `./e2e.sh` checks the whole path: it speaks a sentence into an M4A with `say`, sends it as a signed webhook, and
   checks that it was pasted into a new TextEdit document and the clipboard was restored. Evidence lands in
   `build/e2e/`. Pass a URL (`./e2e.sh http://your-mac:8788`) to test through Tailscale.
4. In the Pebble app's Index webhook settings, set the URL to `http://<your-mac's-tailscale-name>:8788`, paste the
   signing secret, turn on sending the recording, and send a test event.

Logs go to `~/Library/Logs/index2paste.log`. A 401 means the secret doesn't match or the phone's clock is more than
five minutes off. A 502 means Aqua failed, and the Index app retries.

The Index app holds one webhook at a time, so this takes over from any other webhook you had configured.

## Using a different transcription provider

Transcription is one function, `dictate` in `main.swift`: it takes the M4A bytes and returns text. Replace its body to
use another provider, for example any OpenAI-compatible `/v1/audio/transcriptions` endpoint (OpenAI, Groq, OpenRouter,
Aqua's own `avalon-2` transcription model) or a local Whisper. Put the key in `.env` and pass it through in
`install.sh`'s plist.

## License

MIT
