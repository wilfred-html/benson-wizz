# Chrome Web Store listing

Copy these into the Developer Dashboard.

## Store listing

**Name:** Benson

**Summary** (132 characters at most):

> Lets the Benson Mac app use web pages through their real buttons and fields, without moving your pointer.

**Category:** Productivity (Workflow & Planning)

**Language:** English

**Description:**

> Benson is a voice and vision assistant for your Mac. This extension lets it work on web pages the way
> the page is built: it sees the page's real buttons, links and fields, and clicks, types, chooses and
> scrolls through the page itself. That is faster and more accurate than guessing from a screenshot,
> and it never moves your mouse pointer, so you can keep working while Benson does.
>
> What it does
> - Gives Benson a list of the controls you can see on the current page, with their names.
> - Clicks, types, picks options, ticks checkboxes and scrolls when you ask Benson to.
> - Reads the page's text when you ask Benson to read, quote or summarize it.
> - Opens links and reuses tabs that are already open.
>
> Private by design
> - Everything stays on your Mac. The extension talks only to the Benson app on this computer, and
>   sends nothing to anyone else. It collects nothing.
> - It never reads or fills password fields.
> - It does not read or act on bank sign-ins or password manager vaults.
> - It stays out of private windows unless you allow it.
> - It only acts when you ask Benson to do something.
>
> Requires the Benson app for macOS (free and open source): https://github.com/kenveroworks/benson
> Works in Chrome, Brave, Microsoft Edge, Arc and Vivaldi.

**Store icon:** `browser-extension/extension/icons/icon128.png`

**Screenshots** (1280x800, at least one): Benson acting on a page with the extension's popup open
showing "Connected to Benson", and the Benson Settings row "Browser extension: Connected".

**Official URL / homepage:** https://github.com/kenveroworks/benson

**Support URL:** https://github.com/kenveroworks/benson/issues

## Privacy practices

**Single purpose:**

> Lets the Benson app on the user's Mac see and use the controls of the web page the user is on, when
> the user asks Benson to act on it.

**Permission justifications:**

| Permission | Justification |
| --- | --- |
| `nativeMessaging` | Connects to the Benson app on the same Mac, the only place the extension sends anything. |
| `scripting` | Adds the page script that lists the page's controls and acts on them, on the page the user asked Benson about. |
| `alarms` | Reconnects to the Benson app after it restarts, without keeping anything running in between. |
| Host permission `<all_urls>` | The user can ask Benson to act on any site they visit; the page script is only added when Benson asks about the current page. Bank and password manager sites are refused. |

**Remote code:** No, I am not using remote code. All code is in the package.

**Data usage:** the extension itself sends nothing off the Mac, but it hands page content to the
Benson app when the user asks, and Benson may include it in what it sends to the AI provider the user
chose. To be safe with reviewers, tick **Website content** and nothing else, then certify:

- I do not sell or transfer user data to third parties, outside of the approved use cases.
- I do not use or transfer user data for purposes that are unrelated to my item's single purpose.
- I do not use or transfer user data to determine creditworthiness or for lending purposes.

Explanation, if asked: "Page content goes only to the Benson app on the same computer, when the user
asks Benson to act on or read the page. Benson's own handling (which AI provider, what it sends) is set
by the user in the app."

**Privacy policy URL:** the public link to `browser-extension/store/privacy-policy.md` on GitHub, for
example https://github.com/kenveroworks/benson/blob/main/browser-extension/store/privacy-policy.md

## Distribution

Public, all regions. No in-app purchases.
