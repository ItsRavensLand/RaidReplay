# RaidReplay — 2D Raid & Dungeon Fight Recorder for WotLK 3.3.5a

**RaidReplay** is an ultra-lightweight World of Warcraft **WotLK 3.3.5a (Interface 30300)** addon paired with a **2D Web Replay Studio**. Record boss fights in Raids and 5-man Dungeons with zero in-combat UI lag, then replay the entire encounter top-down on the real WoW dungeon/raid map — complete with class icons, boss cast bars, mechanic rings, live Damage/Healing/Damage Taken/Aggro meters, death timelines, 1-click public share links, and MP4 video export.

![RaidReplay Studio Preview](docs/preview.gif)

---

## Live Web Studio (No Install Required to Watch!)

Already recorded a fight? Just open the hosted **RaidReplay Web Studio** and drop your `SavedVariables/RaidReplay.lua` file straight in:

- **Web Studio:** https://31-70-102-188.sslip.io/replay/
- Click **Load .lua** → select `WTF/Account/<YOUR_ACCOUNT>/SavedVariables/RaidReplay.lua`
- Click **Share Link** on any fight to generate a shareable replay URL for your guild or Discord!

---

## Features

### In-Game Addon (`Addon/RaidReplay/`)
- **Zero-Lag 3.3.5a Recording:** No heavy frames or UI updates during combat. Samples group `(x, y)` + `HP%` at 4 Hz and combat stats at 1 Hz into compact flat strings.
- **Auto-Records Raids & 5-Man Dungeons (`DG`):** Starts automatically on boss engage and saves up to 25 recent fights (with accurate `KILL` / `WIPE` detection via `UNIT_DIED`).
- **Full Combat Breakdown:** Tracks per-player **Damage Done (DPS)**, **Effective Healing Done (HPS)**, **Damage Taken (DTPS)**, **Live Threat / Aggro %** (`UnitDetailedThreatSituation`), **Interrupts**, **Dispels**, **Deaths**, and **Revives / Reincarnation** — including pets & vehicles (Oculus drakes, Malygos, Flame Leviathan, ghouls, demons, hunter pets).
- **35+ WotLK Mechanics Logged:** Defile, Necrotic Plague, Coldflame, Impaled, Frost Beacon, Pact of the Darkfallen, Fiery Combustion, Soul Consumption, Legion Flame, Hoarfrost, Overlord's Brand, Bloodlust/Heroism, and Boss Cast Bars with real cast times.

### 2D Web Replay Studio (`studio/`)
- **Real WotLK 3.3.5a Dungeon & Raid Maps:** Pure-Python MPQ + BLP2 extractor (`studio/wow_maps.py`) automatically reads maps and Blizzard class icons directly from your local WoW 3.3.5a `Data/` folder (all floors of ICC, Ulduar, Naxx, ToC, RS, VoA, Onyxia, Oculus, PoS, FoS, HoR, and more).
- **Interactive Top-Down Playback:** Smooth auto-fit camera, scroll zoom, click-drag pan, movement trails, 10-yard boss range ring, pulsing boss cast indicator, and WotLK mechanic debuff rings.
- **Live Hero Inspector & Party Meter:** Hover or click any player on the map (or in the **Party** tab) to inspect their live **Damage Done**, **Healing Done**, **Damage Taken**, **Aggro %**, **Deaths**, **Interrupts**, active debuffs, and recent big hits.
- **Click-to-Jump Event Timeline:** Filter by All / Deaths / Mechanics and click any event to jump straight to 2 seconds before it happened.
- **Reels Director & MP4 Export:** Switch between `16:9` (Desktop/YouTube) and `9:16` (Shorts/Reels), add captions & auto slow-mo on multi-deaths (`Auto-Direct`), and export H.264 MP4 clips (via `ffmpeg` locally) or WebM directly from the browser.

![Hero Inspector & Party Meter](docs/studio-inspector.png)

---

## Installation

### 1. Install the WoW 3.3.5a Addon
1. Download the latest `RaidReplay-v1.1.zip` from **Releases** (or copy `Addon/RaidReplay/` from this repo).
2. Extract the `RaidReplay` folder into:
   ```
   <WoW 3.3.5a>/Interface/AddOns/RaidReplay/
   ```
3. Launch WoW and verify **RaidReplay** is enabled in AddOns.

### 2. Record a Fight (In-Game UI or Slash Commands)
- **In-Game Obsidian UI (v1.1):** Click the draggable **`Replay`** mini pill (or type `/replay`) to open the control panel — 1-click **Start Rec / Stop & Save**, **Save `/reload`**, **Auto Raid / Auto DG / Mini Pill** toggle pills, scrollable saved fights list with hover details & per-fight delete, and a 1-click **Copy Web Studio URL** popup. Right-click the mini pill to start/stop recording immediately.
- **Automatic:** Just pull any Raid or 5-man Heroic/Normal boss — the pill switches to a live `REC 0:00` timer automatically.
- **Slash Commands:** `/replay` (open UI), `/replay start [label]`, `/replay stop`, `/replay list`, `/replay raid`, `/replay dg`, `/replay pill`, `/replay clear`.
- Click **Save `/reload`** (or type `/reload`) to flush recorded fights to `WTF/Account/<ACCOUNT>/SavedVariables/RaidReplay.lua`.

### 3. Watch & Share Your Replays
- **Easiest (Zero Setup):** Open https://31-70-102-188.sslip.io/replay/, click **Load .lua**, and pick your `RaidReplay.lua`.
- **Local Studio (Auto-loads your WTF folder + native MP4 export):**
  ```bash
  python3 studio/server.py
  # Then open http://127.0.0.1:8765
  ```
  *(Requires Python 3 + optional `ffmpeg` for H.264 MP4 export. Set `WOW_DIR=/path/to/wow-3.3.5a` if your game isn't auto-detected.)*

---

## Built for WotLK 3.3.5a (Warmane & Private Servers)
- Strict **Lua 5.1 / Interface 30300** — zero Retail APIs, zero global leaks, zero combat taint.
- Created by **Council of Nerds**.
