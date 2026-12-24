#!/usr/bin/env python3
"""
RaidReplay Server — Local & Public VPS Replay Studio Backend
- Auto-reads local WTF/Account/*/SavedVariables/RaidReplay.lua (when present)
- Parses uploaded RaidReplay.lua files
- Serves real WotLK 3.3.5a maps from local MPQs or pre-extracted mapcache/
- Stores & serves 1-click shareable replay links (/api/share) with rate limits
- Converts recorded WebM replays to H.264 MP4 via ffmpeg (/api/export-mp4)
"""

import glob
import http.server
import json
import math
import os
import re
import secrets
import shutil
import socketserver
import subprocess
import tempfile
import time
import urllib.parse

PORT = int(os.environ.get("RAIDREPLAY_PORT", "8765"))
BIND_HOST = os.environ.get("RAIDREPLAY_HOST", "127.0.0.1")
PUBLIC_BASE = os.environ.get("RAIDREPLAY_PUBLIC_URL", "").rstrip("/")
WOW_WTF_GLOB = os.environ.get(
    "RAIDREPLAY_WTF_GLOB",
    os.path.expanduser("~/Games/wow-3.3.5a/WTF/Account/*/SavedVariables/RaidReplay.lua"),
)
STUDIO_DIR = os.path.dirname(os.path.abspath(__file__))
SHARES_DIR = os.environ.get("RAIDREPLAY_SHARES_DIR", os.path.join(STUDIO_DIR, "shares"))
os.makedirs(SHARES_DIR, exist_ok=True)

MAX_SHARE_BYTES = 3 * 1024 * 1024  # 3 MB max per shared fight
_RATE_BUCKETS = {}  # ip -> [timestamps]

import wow_maps


def _check_rate_limit(ip, max_per_min=20):
    now = time.time()
    arr = [t for t in _RATE_BUCKETS.get(ip, []) if now - t < 60.0]
    if len(arr) >= max_per_min:
        _RATE_BUCKETS[ip] = arr
        return False
    arr.append(now)
    _RATE_BUCKETS[ip] = arr
    return True


# --- Pure-Python Lua SavedVariables Table Parser ---

class LuaParser:
    TOKEN_RE = re.compile(
        r"""
        (?P<WS>\s+)
        |(?P<COMMENT>--[^\n]*)
        |(?P<STRING>"(?:\\.|[^"\\])*")
        |(?P<NUMBER>-?\d+(?:\.\d+)?)
        |(?P<BOOL>true|false)
        |(?P<NIL>nil)
        |(?P<IDENT>[A-Za-z_][A-Za-z0-9_]*)
        |(?P<LBRACE>\{)
        |(?P<RBRACE>\})
        |(?P<LBRACK>\[)
        |(?P<RBRACK>\])
        |(?P<EQ>=)
        |(?P<COMMA>,)
        |(?P<SEMI>;)
        """,
        re.VERBOSE,
    )

    def __init__(self, text):
        self.tokens = []
        for m in self.TOKEN_RE.finditer(text):
            kind = m.lastgroup
            if kind in ("WS", "COMMENT"):
                continue
            self.tokens.append((kind, m.group()))
        self.pos = 0

    def peek(self):
        return self.tokens[self.pos] if self.pos < len(self.tokens) else (None, None)

    def consume(self, expected=None):
        tok = self.peek()
        if expected and tok[0] != expected:
            raise ValueError(f"Expected {expected}, got {tok}")
        self.pos += 1
        return tok

    def parse_root(self):
        out = {}
        while self.pos < len(self.tokens):
            kind, val = self.peek()
            if kind == "IDENT":
                name = self.consume("IDENT")[1]
                self.consume("EQ")
                out[name] = self.parse_value()
            else:
                self.pos += 1
        return out

    def parse_value(self):
        kind, val = self.peek()
        if kind == "LBRACE":
            return self.parse_table()
        if kind == "STRING":
            self.pos += 1
            return bytes(val[1:-1], "utf-8").decode("unicode_escape")
        if kind == "NUMBER":
            self.pos += 1
            return float(val) if "." in val else int(val)
        if kind == "BOOL":
            self.pos += 1
            return val == "true"
        if kind == "NIL":
            self.pos += 1
            return None
        raise ValueError(f"Unexpected token {kind}: {val}")

    def parse_table(self):
        self.consume("LBRACE")
        arr = []
        obj = {}
        has_keys = False
        while self.pos < len(self.tokens):
            kind, _ = self.peek()
            if kind == "RBRACE":
                self.consume("RBRACE")
                break
            if kind == "LBRACK":
                has_keys = True
                self.consume("LBRACK")
                k = self.parse_value()
                self.consume("RBRACK")
                self.consume("EQ")
                v = self.parse_value()
                obj[k] = v
            elif kind == "IDENT" and self.pos + 1 < len(self.tokens) and self.tokens[self.pos + 1][0] == "EQ":
                has_keys = True
                k = self.consume("IDENT")[1]
                self.consume("EQ")
                v = self.parse_value()
                obj[k] = v
            else:
                v = self.parse_value()
                arr.append(v)
            if self.peek()[0] in ("COMMA", "SEMI"):
                self.pos += 1
        if has_keys:
            if not arr and obj and all(isinstance(k, int) for k in obj.keys()):
                keys = sorted(obj.keys())
                if keys == list(range(1, len(keys) + 1)):
                    return [obj[k] for k in keys]
            for i, v in enumerate(arr, start=1):
                obj[i] = v
            return obj
        return arr


def parse_raidreplay_lua(text, source_label="SavedVariables"):
    parsed = LuaParser(text).parse_root()
    db = parsed.get("RaidReplayDB", {})
    raw_fights = db.get("fights", [])
    if isinstance(raw_fights, dict):
        raw_fights = [raw_fights[k] for k in sorted(raw_fights.keys(), key=lambda x: int(x) if str(x).isdigit() else 0)]
    fights = []
    for idx, f in enumerate(raw_fights):
        if not isinstance(f, dict):
            continue
        f_copy = dict(f)
        f_copy["source"] = source_label
        f_copy["uid"] = f"{source_label}:{f.get('id', idx)}:{idx}"
        fights.append(f_copy)
    return fights


def build_demo_fights():
    """Built-in realistic WotLK Raid & 5-man DG demo fights showcasing mechanics, cast bars, lust, and deaths."""
    roster_raid = [
        {"n": "Omtaliga", "c": "PALADIN", "r": "TANK", "m": 46000},
        {"n": "Frostyv", "c": "DEATHKNIGHT", "r": "DPS", "m": 28500},
        {"n": "Tequila", "c": "SHAMAN", "r": "HEAL", "m": 25000},
        {"n": "Thirteen", "c": "SHAMAN", "r": "DPS", "m": 24500},
        {"n": "Crapbro", "c": "SHAMAN", "r": "DPS", "m": 25500},
        {"n": "Valkyra", "c": "WARRIOR", "r": "TANK", "m": 44000},
        {"n": "Pyroclast", "c": "MAGE", "r": "DPS", "m": 23000},
        {"n": "Shadowdot", "c": "WARLOCK", "r": "DPS", "m": 25000},
        {"n": "Holybeam", "c": "PRIEST", "r": "HEAL", "m": 24000},
        {"n": "Treehug", "c": "DRUID", "r": "HEAL", "m": 24800},
        {"n": "Backstab", "c": "ROGUE", "r": "DPS", "m": 25200},
        {"n": "Arrowrain", "c": "HUNTER", "r": "DPS", "m": 24600},
        {"n": "Magyv", "c": "MAGE", "r": "DPS", "m": 23200},
        {"n": "Waryv", "c": "WARRIOR", "r": "DPS", "m": 27000},
        {"n": "Discshield", "c": "PRIEST", "r": "HEAL", "m": 24200},
        {"n": "Retwings", "c": "PALADIN", "r": "DPS", "m": 26500},
        {"n": "Feralcat", "c": "DRUID", "r": "DPS", "m": 26000},
        {"n": "Afflilock", "c": "WARLOCK", "r": "DPS", "m": 24900},
    ]
    ticks_raid = []
    dur = 45.0
    step = 0.25
    for s in range(int(dur / step) + 1):
        t = round(s * step, 2)
        boss_hp = max(0.0, round(100.0 - (t / dur) * 100.0, 1))
        parts = []
        bx = 3880 + int(math.sin(t * 0.22) * 140)
        by = 8420 + int(math.cos(t * 0.18) * 110)
        for i, p in enumerate(roster_raid, start=1):
            ang = (i / len(roster_raid)) * math.pi * 2 + t * 0.08
            if p["r"] == "TANK":
                px = bx + (0 if i == 1 else 60)
                py = by + (0 if i == 1 else -45)
            elif p["c"] in ("DEATHKNIGHT", "WARRIOR", "ROGUE", "PALADIN", "DRUID") and p["r"] == "DPS":
                px = bx + int(math.cos(ang) * 105)
                py = by + int(math.sin(ang) * 105) + 45
            else:
                rad = 125 if 21.0 <= t <= 27.0 else 255
                px = bx + int(math.cos(ang) * rad)
                py = by + int(math.sin(ang) * rad) + 85
            if 11.5 <= t <= 12.5 and i == 1:
                hp = 45
            elif 24.5 <= t < 31.0 and i in (3, 4, 5, 7, 8):
                hp = 0
            elif t >= 31.0 and i in (3, 4, 5):
                hp = 85
            elif t >= 24.5 and i in (7, 8):
                hp = 0
            else:
                hp = max(35, min(100, int(92 - abs(math.sin(t * 0.9 + i)) * 28)))
            parts.append(f"{i}:{px},{py},{hp}")
        ticks_raid.append(f"{t:.1f}|{boss_hp:.1f}|1|" + ";".join(parts))

    events_raid = [
        "3.0|LUST|0|40000|Bloodlust|Tequila",
        "10.5|CAST|0|2000|Bone Storm|Lord Marrowgar (Demo)",
        "11.5|DEBUFF|7|1|Impaled|Lord Marrowgar (Demo)",
        "12.2|HIT|1|6141|Bone Slice|Lord Marrowgar (Demo)",
        "17.0|DEBUFF|7|0|Impaled|Lord Marrowgar (Demo)",
        "22.5|DEBUFF|3|1|Coldflame|Lord Marrowgar (Demo)",
        "22.5|CAST|0|2000|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|HIT|3|5752|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|HIT|4|5038|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|HIT|5|4854|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|HIT|7|4054|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|HIT|8|3979|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|DEATH|3|5752|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|DEATH|4|5038|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|DEATH|5|4854|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|DEATH|7|4054|Chain Lightning|Lord Marrowgar (Demo)",
        "24.5|DEATH|8|3979|Chain Lightning|Lord Marrowgar (Demo)",
        "26.5|DEBUFF|3|0|Coldflame|Lord Marrowgar (Demo)",
        "31.0|REZ|3|0|Reincarnation|Tequila",
        "31.1|REZ|4|0|Reincarnation|Thirteen",
        "31.2|REZ|5|0|Reincarnation|Crapbro",
    ]

    # Realistic 1 Hz cumulative Damage Done / Taken / Healing Done / Threat% for demo Raid
    stat_ticks_raid = []
    totals_raid = []
    raid_rates = {}
    for i, p in enumerate(roster_raid, start=1):
        if p["r"] == "TANK":
            raid_rates[i] = (3400 if i == 1 else 2900, 4200 if i == 1 else 1600, 420, 100 if i == 1 else 84)
        elif p["r"] == "HEAL":
            raid_rates[i] = (120, 480, 6800 - (i % 4) * 450, 22 + (i % 15))
        else:
            raid_rates[i] = (9200 - (i % 7) * 520, 520 + (i % 5) * 90, 260 if p["c"] in ("DEATHKNIGHT", "PALADIN", "SHAMAN") else 40, 52 + (i % 34))
    cum_r = {i: [0, 0, 0] for i in range(1, len(roster_raid) + 1)}
    for sec in range(int(dur) + 1):
        t = float(sec)
        sp = []
        for i, p in enumerate(roster_raid, start=1):
            dead = (24.5 <= t < 31.0 and i in (3, 4, 5, 7, 8)) or (t >= 24.5 and i in (7, 8))
            dps, dtps, hps, base_thr = raid_rates[i]
            if not dead and sec > 0:
                lust_mul = 1.28 if 3.0 <= t <= 43.0 else 1.0
                wave = 0.88 + 0.24 * abs(math.sin(t * 0.4 + i))
                cum_r[i][0] += int(dps * lust_mul * wave)
                cum_r[i][1] += int(dtps * (1.8 if (i == 1 and 11 <= t <= 13) else wave))
                cum_r[i][2] += int(hps * lust_mul * wave)
            thr = 0 if dead else (100 if i == 1 else min(98, max(5, int(base_thr + math.sin(t * 0.5 + i) * 9))))
            sp.append(f"{i}:{cum_r[i][0]},{cum_r[i][1]},{cum_r[i][2]},{thr}")
        stat_ticks_raid.append(f"{t:.1f}|" + ";".join(sp))
    for i in range(1, len(roster_raid) + 1):
        totals_raid.append(f"{cum_r[i][0]},{cum_r[i][1]},{cum_r[i][2]},{2 if i in (1, 2, 11) else 0},{3 if i in (3, 9, 15) else 0}")

    roster_dg = [
        {"n": "Tankpala", "c": "PALADIN", "r": "TANK", "m": 39500},
        {"n": "Frostyv", "c": "DEATHKNIGHT", "r": "DPS", "m": 28500},
        {"n": "Magyv", "c": "MAGE", "r": "DPS", "m": 22500},
        {"n": "Huntyv", "c": "HUNTER", "r": "DPS", "m": 23800},
        {"n": "Holypriest", "c": "PRIEST", "r": "HEAL", "m": 23400},
    ]
    ticks_dg = []
    dur_dg = 28.0
    for s in range(int(dur_dg / step) + 1):
        t = round(s * step, 2)
        bhp = max(0.0, round(100.0 - (t / dur_dg) * 100.0, 1))
        bx = 5300 + int(math.cos(t * 0.35) * 260)
        by = 6100 + int(math.sin(t * 0.35) * 200)
        parts = []
        for i, p in enumerate(roster_dg, start=1):
            if i == 1:
                px, py = bx, by
            elif i == 2:
                px, py = bx + 110, by + 90
            else:
                a = i * 1.4 + t * 0.2
                px = bx + int(math.cos(a) * 340)
                py = by + int(math.sin(a) * 340)
            hp = 0 if (i == 3 and t >= 18.0) else max(45, int(96 - abs(math.sin(t + i)) * 25))
            parts.append(f"{i}:{px},{py},{hp}")
        ticks_dg.append(f"{t:.1f}|{bhp:.1f}|1|" + ";".join(parts))

    events_dg = [
        "8.5|CAST|0|1500|Overlord's Brand|Scourgelord Tyrannus (Demo DG)",
        "9.5|DEBUFF|2|1|Overlord's Brand|Scourgelord Tyrannus (Demo DG)",
        "15.5|DEBUFF|2|0|Overlord's Brand|Scourgelord Tyrannus (Demo DG)",
        "16.2|CAST|0|1800|Hoarfrost|Scourgelord Tyrannus (Demo DG)",
        "16.5|DEBUFF|3|1|Hoarfrost|Scourgelord Tyrannus (Demo DG)",
        "18.0|HIT|3|7420|Hoarfrost|Scourgelord Tyrannus (Demo DG)",
        "18.0|DEATH|3|7420|Hoarfrost|Scourgelord Tyrannus (Demo DG)",
        "19.0|DEBUFF|3|0|Hoarfrost|Scourgelord Tyrannus (Demo DG)",
    ]

    stat_ticks_dg = []
    totals_dg = []
    dg_rates = {
        1: (2850, 3100, 350, 100),
        2: (5950, 620, 480, 74),
        3: (5400, 490, 0, 68),
        4: (5100, 310, 0, 61),
        5: (180, 290, 4350, 26),
    }
    cum_d = {i: [0, 0, 0] for i in range(1, 6)}
    for sec in range(int(dur_dg) + 1):
        t = float(sec)
        sp = []
        for i in range(1, 6):
            dead = (i == 3 and t >= 18.0)
            dps, dtps, hps, base_thr = dg_rates[i]
            if not dead and sec > 0:
                wave = 0.85 + 0.3 * abs(math.cos(t * 0.5 + i))
                cum_d[i][0] += int(dps * wave)
                cum_d[i][1] += int(dtps * wave)
                cum_d[i][2] += int(hps * wave)
            if i == 3 and sec == 18:
                cum_d[i][1] += 7420
            thr = 0 if dead else (100 if i == 1 else min(96, max(8, int(base_thr + math.sin(t * 0.6 + i) * 11))))
            sp.append(f"{i}:{cum_d[i][0]},{cum_d[i][1]},{cum_d[i][2]},{thr}")
        stat_ticks_dg.append(f"{t:.1f}|" + ";".join(sp))
    for i in range(1, 6):
        totals_dg.append(f"{cum_d[i][0]},{cum_d[i][1]},{cum_d[i][2]},{1 if i in (1, 2) else 0},{2 if i == 5 else 0}")

    return [
        {
            "uid": "demo:raid:1",
            "id": 1001,
            "ts": "Demo Fight",
            "mode": "RAID",
            "zone": "Icecrown Citadel",
            "mapFile": "IcecrownCitadel",
            "floor": 1,
            "boss": "Lord Marrowgar (Demo)",
            "result": "KILL",
            "duration": dur,
            "deaths": 5,
            "source": "Demo",
            "roster": roster_raid,
            "ticks": ticks_raid,
            "statTicks": stat_ticks_raid,
            "totals": totals_raid,
            "events": events_raid,
        },
        {
            "uid": "demo:dg:2",
            "id": 1002,
            "ts": "Demo Fight",
            "mode": "DG",
            "zone": "Pit of Saron (Heroic)",
            "mapFile": "PitofSaron",
            "floor": 1,
            "boss": "Scourgelord Tyrannus (Demo DG)",
            "result": "KILL",
            "duration": dur_dg,
            "deaths": 1,
            "source": "Demo",
            "roster": roster_dg,
            "ticks": ticks_dg,
            "statTicks": stat_ticks_dg,
            "totals": totals_dg,
            "events": events_dg,
        },
    ]


def load_all_fights():
    fights = []
    if WOW_WTF_GLOB:
        for path in sorted(glob.glob(WOW_WTF_GLOB)):
            try:
                account = path.split(os.sep)[-3]
                with open(path, "r", encoding="utf-8", errors="ignore") as f:
                    fights.extend(parse_raidreplay_lua(f.read(), source_label=f"WTF/{account}"))
            except Exception as e:
                print(f"[RaidReplay] Failed to parse {path}: {e}")
    fights.sort(key=lambda x: x.get("id", 0), reverse=True)
    fights.extend(build_demo_fights())
    return fights


def _sanitize_share_id(sid):
    return sid if re.fullmatch(r"[A-Za-z0-9_-]{6,24}", sid or "") else None


class StudioHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=STUDIO_DIR, **kwargs)

    def log_message(self, fmt, *args):
        pass

    def _client_ip(self):
        return (self.headers.get("X-Forwarded-For") or self.client_address[0]).split(",")[0].strip()

    def _norm_path(self):
        parsed = urllib.parse.urlparse(self.path)
        p = parsed.path
        if p == "/replay":
            p = "/"
        elif p.startswith("/replay/"):
            p = p[len("/replay"):]
        return p, urllib.parse.parse_qs(parsed.query)

    def _send_json(self, payload, status=200):
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(raw)

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()

    def do_GET(self):
        path, qs = self._norm_path()

        if path == "/api/fights":
            fights = load_all_fights()
            summaries = [
                {
                    "uid": f["uid"],
                    "boss": f.get("boss", "Unknown"),
                    "zone": f.get("zone", "Unknown"),
                    "mode": f.get("mode", "RAID"),
                    "result": f.get("result", ""),
                    "duration": f.get("duration", 0),
                    "deaths": f.get("deaths", 0),
                    "ts": f.get("ts", ""),
                    "source": f.get("source", ""),
                    "players": len(f.get("roster", [])),
                }
                for f in fights
            ]
            return self._send_json({
                "fights": summaries,
                "has_ffmpeg": bool(shutil.which("ffmpeg")),
                "public_base": PUBLIC_BASE,
            })

        if path == "/api/fight":
            uid = qs.get("uid", [""])[0]
            for f in load_all_fights():
                if f["uid"] == uid:
                    return self._send_json(f)
            return self._send_json({"error": "Fight not found"}, status=404)

        if path == "/api/share":
            sid = _sanitize_share_id(qs.get("id", [""])[0])
            if not sid:
                return self._send_json({"error": "Invalid share ID"}, status=400)
            fpath = os.path.join(SHARES_DIR, f"{sid}.json")
            if not os.path.isfile(fpath):
                return self._send_json({"error": "Shared replay not found"}, status=404)
            with open(fpath, "r", encoding="utf-8") as f:
                data = json.load(f)
            return self._send_json(data)

        if path == "/api/map":
            zone = qs.get("zone", [""])[0]
            map_file = qs.get("mapFile", [""])[0]
            floor_lvl = int(qs.get("floor", ["0"])[0] or 0)
            png_path = wow_maps.get_map_png(zone, map_file or None, floor_lvl)
            if not png_path or not os.path.isfile(png_path):
                self.send_response(404)
                self.end_headers()
                return
            with open(png_path, "rb") as f:
                data = f.read()
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "public, max-age=86400")
            self.end_headers()
            self.wfile.write(data)
            return

        # Rewrite stripped path for static file serving (index.html, assets/*)
        self.path = path
        return super().do_GET()

    def do_POST(self):
        path, _ = self._norm_path()
        length = int(self.headers.get("Content-Length", "0"))
        if length > MAX_SHARE_BYTES * 8:
            return self._send_json({"error": "Payload too large"}, status=413)
        body = self.rfile.read(length) if length > 0 else b""

        if path == "/api/parse-lua":
            try:
                text = body.decode("utf-8", errors="ignore")
                fights = parse_raidreplay_lua(text, source_label="Uploaded")
                return self._send_json({"fights": fights})
            except Exception as e:
                return self._send_json({"error": str(e)}, status=400)

        if path == "/api/share":
            if not _check_rate_limit(self._client_ip(), max_per_min=20):
                return self._send_json({"error": "Rate limit exceeded"}, status=429)
            if len(body) > MAX_SHARE_BYTES:
                return self._send_json({"error": "Fight exceeds 3 MB limit"}, status=413)
            try:
                payload = json.loads(body.decode("utf-8"))
                if not isinstance(payload, dict) or not payload.get("ticks"):
                    return self._send_json({"error": "Invalid fight payload"}, status=400)
                sid = secrets.token_urlsafe(6).replace("-", "").replace("_", "")[:8]
                payload["uid"] = f"share:{sid}"
                payload["source"] = "Shared"
                payload["shared_at"] = int(time.time())
                out_path = os.path.join(SHARES_DIR, f"{sid}.json")
                with open(out_path, "w", encoding="utf-8") as f:
                    json.dump(payload, f, separators=(",", ":"))
                share_url = f"{PUBLIC_BASE}/?s={sid}" if PUBLIC_BASE else f"?s={sid}"
                return self._send_json({"id": sid, "url": share_url})
            except Exception as e:
                return self._send_json({"error": str(e)}, status=400)

        if path == "/api/export-mp4":
            ffmpeg = shutil.which("ffmpeg")
            if not ffmpeg:
                return self._send_json({"error": "ffmpeg not installed"}, status=500)
            try:
                with tempfile.TemporaryDirectory() as td:
                    in_path = os.path.join(td, "in.webm")
                    out_path = os.path.join(td, "out.mp4")
                    with open(in_path, "wb") as f:
                        f.write(body)
                    cmd = [
                        ffmpeg, "-y", "-i", in_path,
                        "-c:v", "libx264", "-pix_fmt", "yuv420p",
                        "-preset", "fast", "-crf", "18",
                        "-movflags", "+faststart",
                        out_path,
                    ]
                    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    with open(out_path, "rb") as f:
                        mp4 = f.read()
                self.send_response(200)
                self.send_header("Content-Type", "video/mp4")
                self.send_header("Content-Disposition", 'attachment; filename="raid-replay.mp4"')
                self.send_header("Content-Length", str(len(mp4)))
                self.end_headers()
                self.wfile.write(mp4)
                return
            except Exception as e:
                return self._send_json({"error": f"ffmpeg conversion failed: {e}"}, status=500)

        return self._send_json({"error": "Not found"}, status=404)


if __name__ == "__main__":
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer((BIND_HOST, PORT), StudioHandler) as httpd:
        print(f"RaidReplay Studio running at http://{BIND_HOST}:{PORT}")
        httpd.serve_forever()
