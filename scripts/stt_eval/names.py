#!/usr/bin/env python3
"""The name test: spoken app, site and on-screen names, and ordinary sentences that must stay as they are.

Everything here was chosen before the matching was written. Which half a name is in comes from a hash of the name:
"tune" may be looked at while working on the matching, "held" is only scored.

  names.py clips   makes the clips with the Mac's own voices (written to files, never played)
  names.py list    prints the cases as JSON lines

Clips go to TestData/stt-eval/names/, which is not in the repository.
"""
import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "TestData" / "stt-eval" / "names"

VOICES = {"US": "Samantha", "UK": "Daniel", "AU": "Karen", "IE": "Moira", "IN": "Rishi", "ZA": "Tessa"}
LEADS = ["Open", "Go to", "Switch to"]

# An installed list of an ordinary size: the names below plus others that are there to be wrong picks.
APPS = [
    "Arc", "Slack", "Zoom", "Notes", "Figma", "Notion", "Discord", "Spotify", "Telegram", "WhatsApp", "Signal",
    "Obsidian", "Raycast", "Linear", "Cursor", "Xcode", "Ghostty", "Warp", "Bear", "Things", "Craft", "Loom", "Blender",
    "Safari", "Finder", "Preview", "Pages", "Numbers", "Keynote", "VLC", "OBS", "Krita", "Todoist", "Anki", "Zed",
    "Docker", "Postman", "Sketch", "Miro", "Audacity",
]
OTHER_APPS = [
    "Books", "Calculator", "Calendar", "Chess", "Clock", "Contacts", "Dictionary", "FaceTime", "Freeform", "Home",
    "iMovie", "GarageBand", "Mail", "Maps", "Messages", "Music", "News", "Photo Booth", "Photos", "Podcasts",
    "QuickTime Player", "Reminders", "Shortcuts", "Stickies", "Stocks", "System Settings", "Terminal", "TextEdit",
    "Time Machine", "TV", "Voice Memos", "Weather", "Activity Monitor", "Console", "Disk Utility", "Brave Browser",
    "Google Chrome", "Visual Studio Code",
]
SITES = [
    "X", "YouTube", "Gmail", "GitHub", "Reddit", "LinkedIn", "ChatGPT", "Claude", "Twitch", "Netflix", "Amazon",
    "Vercel", "Stripe", "Wikipedia", "Instagram", "Pinterest", "eBay", "Etsy", "Quora", "Medium", "Substack", "Hulu",
    "Canva", "Duolingo", "Kaggle", "Imgur", "Tumblr", "TikTok", "Supabase", "Hacker News", "Airbnb", "IMDb", "Replit",
    "Behance",
]
# What this imaginary person opens most: habits only break ties.
HABITS = ["X", "YouTube", "Gmail", "GitHub", "Slack", "Notes", "Figma", "Spotify", "Claude", "Reddit"]

# (said, the right thing on screen, what else is on that screen). Links are "visible text -> destination".
SCREEN = [
    ("Kenvero Works", "github.com/kenveroworks", ["github.com/kelvinworks", "Works in progress", "Sponsors", "Convert files"]),
    ("Ostrika Labs", "gitlab.com/ostrikalabs", ["gitlab.com/ostrichlabs", "Labs", "Explore projects"]),
    ("Tanya Builds", "@tanyabuilds", ["@tonyabuilt", "@buildspace", "Build status"]),
    ("Marlow Finch", "instagram.com/marlowfinch", ["@marlonfinn", "Finch", "Following"]),
    ("Qorvane", "Our partners -> https://www.qorvane.io/about", ["Corvette", "Our products", "Careers"]),
    ("Brightpetal", "Read more -> https://brightpetal.co/blog", ["Bright pedal bikes", "Read later", "Blog"]),
    ("Zyntho", "github.com/zyntho/engine", ["github.com/synth/engine", "Engine", "Issues"]),
    ("Halverstone", "halverstone.dev", ["Silverstone", "halverson.dev", "Home"]),
    ("Pixel Draught", "@pixeldraught", ["@pixeldraft", "@pixelart", "Drafts"]),
    ("Nimbus Kit", "npmjs.com/package/nimbuskit", ["Nimbus", "Kits", "Packages"]),
    ("Vexlo", "vexlo.app", ["Vector", "Flexo", "Velcro straps"]),
    ("Orrin Tate", "x.com/orrintate", ["@orientate", "Oren", "Tate gallery"]),
    ("Lyft", "Lyft", ["Lift tickets", "Left", "Uber"]),
    ("Flickr", "Flickr", ["Flicker effect", "Flight deals", "Photos"]),
    ("Fiverr", "Fiverr", ["Five star reviews", "Fever", "Upwork"]),
    ("Xero", "Xero", ["Zero balance", "Hero", "Sage"]),
    ("Krea", "Krea", ["Korea", "Career", "Midjourney"]),
    ("Qonto", "Qonto", ["Contacts", "Toronto", "Wise"]),
    ("Klarna", "Klarna", ["Karma", "Corner shop", "PayPal"]),
    ("Zapier", "Zapier", ["Zipper", "Happier", "Make"]),
    ("Asana", "Asana", ["Banana", "Ansan", "Trello"]),
    ("Miele", "Miele", ["Mealtime", "Bosch", "Smeg"]),
    ("Hoka", "Hoka", ["Poker", "Hockey", "Asics"]),
    ("Loewe", "Loewe", ["Lowest price", "Lower", "Prada"]),
    ("Siobhan Kelly", "Siobhan Kelly", ["Shaun Kelly", "Kelly Slater", "Simon Keller"]),
    ("Aoife Brennan", "Aoife Brennan", ["Eva Green", "Brendan Fraser", "Ava Brown"]),
    ("Joaquin Reyes", "Joaquin Reyes", ["Jack Reyes", "Joan Rivers", "Walking routes"]),
    ("Nguyen Tran", "Nguyen Tran", ["Newton Tran", "Win trains", "Nina Tan"]),
    ("Thandiwe Mokoena", "Thandiwe Mokoena", ["Tandy Morgan", "Thandi Nkosi", "Mocha"]),
    ("Caoimhe Walsh", "Caoimhe Walsh", ["Keith Walsh", "Kiva", "Welsh cakes"]),
    ("Anais Dubois", "Anaïs Dubois", ["Annie Dupont", "Anna Boyce", "Dubai"]),
    ("Jurgen Weiss", "Jürgen Weiss", ["Jordan Weiss", "Jargon list", "Vice"]),
    ("Pieter Botha", "Pieter Botha", ["Peter Bothma", "Pete Butler", "Both"]),
    ("Saoirse Quinn", "Saoirse Quinn", ["Searcy Quinn", "Sasha Quinn", "Queen"]),
    ("Krzysztof Nowak", "Krzysztof Nowak", ["Christopher Novak", "Chris Noakes", "Kristin"]),
    ("Priya Raghavan", "Priya Raghavan", ["Prior Reagan", "Priyanka Rao", "Raven"]),
]

# Nothing here may change, whatever is installed or on screen.
ORDINARY = [
    "Search for eggs", "Add eggs to my list", "Open the eggs recipe", "Go to the next page", "Open the second email",
    "Switch to dark mode", "Open the settings", "Go to the top of the page", "Open the first link", "Go to my cart",
    "Open a new tab", "Switch to the other window", "Go to checkout", "Open the attachment", "Go to the kitchen page",
    "Open the menu", "Go to sleep", "Open the door for me", "Go to bed early tomorrow", "Switch to the blue one",
    "Open the latest invoice", "Go to the shop and buy bread", "Open the bear picture", "Switch to a lighter theme",
    "Go to page twelve", "Open the file about sharks", "Go to the comments", "Open the last message from my brother",
    "Switch to landscape", "Go to the previous song", "Open the calculator and add two and two",
    "Go to the meeting notes", "Open the zoom level options", "Write a note about the arc of the story",
    "Search for things to do in Lisbon", "Play the craft video", "Scroll down to the signal chart",
    "Tell me about linear equations", "Open the preview of this picture", "Go to the numbers section",
    "Open the window seat option", "Switch to express delivery", "Go to the end", "Open the big red one",
    "Go to the airport page", "Open the packing list", "Switch to the second camera", "Go to the last slide",
]


def half(name: str) -> str:
    return "tune" if hashlib.sha256(name.lower().encode()).digest()[0] % 2 == 0 else "held"


def cases():
    """One case per clip. Every name is said in three accents, each with its own way of asking."""
    accents = list(VOICES)
    rows = []
    for kind, names in (("app", APPS), ("site", SITES)):
        for i, name in enumerate(names):
            for k in range(3):
                accent = accents[(i + 2 * k) % len(accents)]
                rows.append(dict(kind=kind, name=name, target=name, half=half(name), accent=accent, text=f"{LEADS[(i + k) % 3]} {name}."))
    for i, (said, target, others) in enumerate(SCREEN):
        for k in range(3):
            accent = accents[(i + 2 * k) % len(accents)]
            screen = others[:1] + [target] + others[1:]
            rows.append(dict(kind="screen", name=said, target=target, half=half(said), accent=accent, screen=screen,
                             text=f"{LEADS[(i + k) % 2]} {said}."))
    for i, text in enumerate(ORDINARY):
        for k in range(2):
            accent = accents[(i + 3 * k) % len(accents)]
            rows.append(dict(kind="ordinary", name=text, target="", half=half(text), accent=accent, text=f"{text}."))
    for n, row in enumerate(rows):
        row["file"] = f"{n:03d}-{row['accent']}.wav"
    return rows


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "list"
    rows = cases()
    if mode == "list":
        for row in rows:
            print(json.dumps(row, ensure_ascii=False))
        return
    OUT.mkdir(parents=True, exist_ok=True)
    for row in rows:
        path = OUT / row["file"]
        if path.exists() and path.stat().st_size > 4000:
            continue
        subprocess.run(["say", "-v", VOICES[row["accent"]], "-o", str(path), "--data-format=LEI16@16000", row["text"]], check=True)
        if path.stat().st_size < 4000:
            raise RuntimeError("say made no audio: run this outside any sandbox")
    world = dict(apps=APPS + OTHER_APPS, sites=SITES, habits=HABITS)
    (OUT / "cases.json").write_text(json.dumps(dict(world=world, cases=rows), ensure_ascii=False, indent=1))
    print(f"{len(rows)} clips in {OUT}")


if __name__ == "__main__":
    main()
