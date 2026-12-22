# Wiz: connect Benson to Hermes Agent

Benson does the work on your Mac. Wiz is a [Hermes Agent](https://github.com/NousResearch/hermes-agent) on your own server. Say "ask Wiz to..." and the task goes there, over your private network, while Benson stays free. Tested against the Hermes 0.23.6 API.

## What to say

| Say | What happens |
| --- | --- |
| "Benson, ask Wiz to check last night's backups" | Wiz starts, a card shows its progress, and the answer appears when it is done |
| "Ask Wiz to research flights in the background" | Runs once on the server, unattended, and the answer goes to Telegram |
| "What is Wiz doing?" | Shows the current step, with a Stop button |
| "Stop Wiz" | Stops everything Wiz is doing for this Mac. The menu bar menu has the same button |

"Stop" on its own and Esc twice stop Benson, not Wiz.

When Wiz needs permission for a command on the server, Benson shows the command and waits for "confirm" or "cancel". It always asks, even with confirmations switched off, and approves that one command only. A background task has nobody to ask, so Hermes refuses such commands there.

Follow-up questions work, because Hermes keeps this Mac's conversation. If the Mac sleeps or loses its connection, Wiz keeps working and the answer shows after it reconnects. If you quit Benson, ask Wiz for the result.

## Set up the server

In `~/.hermes/.env` of the user that runs Hermes:

```
API_SERVER_ENABLED=true
API_SERVER_KEY=<output of: openssl rand -hex 32>
```

Restart the gateway. The API listens on `127.0.0.1:8642` only. Keep it that way, and publish it inside your tailnet with [Tailscale](https://tailscale.com):

```
sudo tailscale serve --bg 8642
```

It prints an `https://....ts.net` address that only your own devices can open. For answers in Telegram, send `/sethome` to your Hermes bot once.

## Set up the Mac

Connect the Mac to the same Tailscale account. In Benson's Settings, under **Model & Keys**, fill in **Wiz** with the address and the key, then press **Test Connection**. The key stays in the Keychain and is only sent to that address, over HTTPS.

## New versions of Benson

Benson's own updates are switched off in this version. The official releases do not include Wiz, so installing one would remove it. To get a new version, merge its release tag into this branch and build again:

```
git pull
./scripts/build_app.sh
```
