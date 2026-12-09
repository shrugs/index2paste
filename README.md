# index2paste

Dictate to your Mac from your Pebble Index01.

```
Index 01 → Pebble app (phone) → webhook over Tailscale → index2paste (Mac) → Aqua or cohere-metal → ⌘V
```

A single-file Swift daemon. It checks the Index webhook's HMAC signature, transcribes the recording, pastes it with ⌘V, and half a second later puts back whatever was on your clipboard (every item and type, so images and rich text survive too).

It transcribes with one of two engines, chosen by `TRANSCRIBER` in `.env`:

- `aqua` (default): [Aqua](https://aquavoice.com)'s dictation API, which returns cleaned-up, punctuated text formatted
  for the focused app.
- `cohere-metal`: [cohere-metal](https://github.com/BradleyFarquharson/cohere-metal), Cohere Transcribe 2.0 Nano on
  this Mac's GPU. Offline and free, roughly 0.1 s per recording, English only, with filler words dropped but no
  per-app formatting. The model is loaded at startup only when this is selected.

A transcript that ends in "send it" is pasted without the phrase and followed by a Return, to send a message. Set
`SEND_IT=false` in `.env` to turn that off.

## Requirements

- An Apple Silicon Mac on macOS 26 or later, with Xcode 26 or later for `swift build`.
- [Tailscale](https://tailscale.com) on the Mac and the phone. The Pebble app sends the webhook from the phone, so the
  Mac only has to be reachable on your tailnet, not the internet.
- For `aqua`, an Aqua API key with the `dictation` scope from https://app.aquavoice.com/api-dashboard. The API is billed separately
  from an Aqua subscription, at $0.49 per hour of audio (a few minutes a day costs pennies).

- For `cohere-metal`, its model in `~/.cache/cohere-metal/nano`, made once with cohere-metal's export script (downloads
  about 0.9 GB). After `swift build`, the script is already in `.build/checkouts/cohere-metal`, at the version
  `Package.resolved` pins, so there's no need to clone it. It needs Python 3.12 or later; the pinned PyTorch has no
  build for older versions.

  ```sh
  cd .build/checkouts/cohere-metal
  uv venv -p 3.12 .venv && uv pip install -p .venv/bin/python -r tools/requirements.txt
  .venv/bin/python tools/export.py
  ```

  Or make the 8-bit model instead (462 MB, half the GPU memory, the same transcripts and speed), and point
  `COHERE_METAL_DIR` in `.env` at it:

  ```sh
  .venv/bin/python tools/export.py --encoder-quant q8 --decoder-quant q4 --out ~/.cache/cohere-metal/nano-q8q4
  ```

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
five minutes off. A 502 means transcription failed, and the Index app retries.

The Index app holds one webhook at a time, so this takes over from any other webhook you had configured.

## Using a different transcription provider

Transcription goes through one function, `dictate` in `Sources/index2paste/main.swift`: it takes the M4A bytes and
returns text. Add a branch there to use another provider, for example any OpenAI-compatible `/v1/audio/transcriptions` endpoint (OpenAI, Groq, OpenRouter,
Aqua's own `avalon-2` transcription model) or a local Whisper. Put the key in `.env` and pass it through in
`install.sh`'s plist.

## License

MIT
