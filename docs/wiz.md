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

When Wiz needs permission for a command on the server, Benson shows the command and waits for "allow" or "deny". It always asks, even with confirmations switched off, and approves that one command only. A background task has nobody to ask, so Hermes refuses such commands there.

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

## One conversation everywhere

Hermes keeps each app's conversation separate: Telegram does not see what you asked from the Mac, and the other way round. The `wiz-context` plugin in this repository closes that gap.

| You | What carries over |
| --- | --- |
| Talk to Wiz in Telegram, then from the Mac | Wiz knows what was said, and what is still unfinished |
| Ask Wiz from the Mac, then open Telegram | The same, the other way round |
| Do something on the Mac with Benson | Wiz knows what you asked and what Benson did |
| Tell Benson "send that to Sarah" after asking Wiz | Benson knows what Wiz answered, wherever you asked |

Install it as the user that runs Hermes, then restart the gateway:

```
hermes plugins install wilfred-html/benson-wizz/hermes-plugin/wiz-context --ref <commit> --enable
```

Send `/sethome` to your bot in your private chat. Only that chat takes part, never a group or another person's chat. In Benson, **Test Connection** then says "Shared context is on".

Each conversation is told only what is new to it, as short text, once. Hermes looks up the full conversation when it needs more. The log stays on your server, in `~/.hermes/plugin-data/wiz-context`, for 30 days. Benson sends the text of a command and its result, with passwords and keys it recognises taken out, and never your screen. Quick commands such as "next tab" are not sent. To stop it, turn off **Share context with Wiz** in Benson's Settings.

## New versions of Benson

Benson's own updates are switched off in this version. The official releases do not include Wiz, so installing one would remove it. To get a new version, merge its release tag into this branch and build again:

```
git pull
./scripts/build_app.sh
```
