#!/usr/bin/env python3
"""
Pure-Python WotLK 3.3.5a MPQ + BLP2 WorldMap / Dungeon Map Extractor.
Extracts 4x3 (1002x668) in-game WoW map tiles directly from the local WoW Data/*.MPQ
archives and caches crisp PNGs for RaidReplay Web Studio (zero external pip packages!).
"""

import bz2
import glob
import os
import struct
import zlib

WOW_DATA_DIR = os.path.expanduser("~/Games/wow-3.3.5a/Data")
CACHE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mapcache")
os.makedirs(CACHE_DIR, exist_ok=True)

# MPQ Crypto Table (standard Blizzard StormLib algorithm)
_CRYPT_TABLE = [0] * 0x500


def _init_crypt_table():
    seed = 0x00100001
    for index1 in range(0x100):
        index2 = index1
        for _ in range(5):
            seed = (seed * 125 + 3) % 0x2AAAAB
            temp1 = (seed & 0xFFFF) << 16
            seed = (seed * 125 + 3) % 0x2AAAAB
            temp2 = seed & 0xFFFF
            _CRYPT_TABLE[index2] = temp1 | temp2
            index2 += 0x100


_init_crypt_table()

HASH_TABLE_OFFSET = 0
HASH_NAME_A = 1
HASH_NAME_B = 2
HASH_FILE_KEY = 3


def _mpq_hash(s, hash_type):
    seed1 = 0x7FED7FED
    seed2 = 0xEEEEEEEE
    for ch in s.upper().encode("ascii", errors="ignore"):
        if ch == ord("/"):
            ch = ord("\\")
        val = _CRYPT_TABLE[(hash_type << 8) + ch]
        seed1 = (val ^ ((seed1 + seed2) & 0xFFFFFFFF)) & 0xFFFFFFFF
        seed2 = (ch + seed1 + seed2 + (seed2 << 5) + 3) & 0xFFFFFFFF
    return seed1


def _mpq_decrypt(data_bytes, key):
    seed = 0xEEEEEEEE
    n = len(data_bytes) // 4
    vals = list(struct.unpack(f"<{n}I", data_bytes[: n * 4]))
    for i in range(n):
        seed = (seed + _CRYPT_TABLE[0x400 + (key & 0xFF)]) & 0xFFFFFFFF
        ch = (vals[i] ^ ((key + seed) & 0xFFFFFFFF)) & 0xFFFFFFFF
        key = (((~key << 21) + 0x11111111) | (key >> 11)) & 0xFFFFFFFF
        seed = (ch + seed + (seed << 5) + 3) & 0xFFFFFFFF
        vals[i] = ch
    return struct.pack(f"<{n}I", *vals) + data_bytes[n * 4 :]


# MPQ Flags
MPQ_FILE_IMPLODE = 0x00000100
MPQ_FILE_COMPRESS = 0x00000200
MPQ_FILE_ENCRYPTED = 0x00010000
MPQ_FILE_FIX_KEY = 0x00020000
MPQ_FILE_SINGLE_UNIT = 0x01000000
MPQ_FILE_SECTOR_CRC = 0x04000000
MPQ_FILE_EXISTS = 0x80000000


class MPQArchive:
    def __init__(self, path):
        self.path = path
        self.f = open(path, "rb")
        self.offset = self._find_header()
        if self.offset is None:
            raise ValueError(f"Not a valid MPQ: {path}")

        self.f.seek(self.offset)
        hdr = self.f.read(32)
        (
            _sig,
            self.header_size,
            self.archive_size,
            self.format_version,
            self.sector_size_shift,
            self.hash_table_offset,
            self.block_table_offset,
            self.hash_table_entries,
            self.block_table_entries,
        ) = struct.unpack("<4sIIHHIIII", hdr)

        self.hash_table_offset_hi = 0
        self.block_table_offset_hi = 0
        if self.format_version >= 1 and self.header_size >= 44:
            ext = self.f.read(12)
            _hi_block, self.hash_table_offset_hi, self.block_table_offset_hi = struct.unpack("<QHH", ext)

        self.sector_size = 512 << self.sector_size_shift

        # Read & decrypt hash table
        ht_off = self.offset + (self.hash_table_offset | (self.hash_table_offset_hi << 32))
        self.f.seek(ht_off)
        ht_raw = _mpq_decrypt(self.f.read(self.hash_table_entries * 16), _mpq_hash("(hash table)", HASH_FILE_KEY))
        self.hash_table = [
            struct.unpack_from("<IIHHI", ht_raw, i * 16) for i in range(self.hash_table_entries)
        ]

        # Read & decrypt block table
        bt_off = self.offset + (self.block_table_offset | (self.block_table_offset_hi << 32))
        self.f.seek(bt_off)
        bt_raw = _mpq_decrypt(self.f.read(self.block_table_entries * 16), _mpq_hash("(block table)", HASH_FILE_KEY))
        self.block_table = [
            struct.unpack_from("<IIII", bt_raw, i * 16) for i in range(self.block_table_entries)
        ]

    def _find_header(self):
        self.f.seek(0)
        if self.f.read(4) == b"MPQ\x1a":
            return 0
        return None

    def close(self):
        try:
            self.f.close()
        except Exception:
            pass

    def _lookup_block(self, filename):
        mask = self.hash_table_entries - 1
        idx = _mpq_hash(filename, HASH_TABLE_OFFSET) & mask
        name_a = _mpq_hash(filename, HASH_NAME_A)
        name_b = _mpq_hash(filename, HASH_NAME_B)

        start = idx
        while True:
            ha, hb, _loc, _plat, block_idx = self.hash_table[idx]
            if block_idx == 0xFFFFFFFF:
                return None
            if ha == name_a and hb == name_b and block_idx < self.block_table_entries:
                return self.block_table[block_idx]
            idx = (idx + 1) & mask
            if idx == start:
                return None

    def read_file(self, filename):
        blk = self._lookup_block(filename)
        if not blk:
            return None
        file_pos, comp_size, file_size, flags = blk
        if not (flags & MPQ_FILE_EXISTS) or file_size == 0:
            return None

        key = 0
        if flags & MPQ_FILE_ENCRYPTED:
            base = filename.replace("/", "\\").rsplit("\\", 1)[-1]
            key = _mpq_hash(base, HASH_FILE_KEY)
            if flags & MPQ_FILE_FIX_KEY:
                key = ((key + file_pos) ^ file_size) & 0xFFFFFFFF

        self.f.seek(self.offset + file_pos)
        raw = self.f.read(comp_size)

        if flags & MPQ_FILE_SINGLE_UNIT:
            if flags & MPQ_FILE_ENCRYPTED:
                raw = _mpq_decrypt(raw, key)
            if (flags & MPQ_FILE_COMPRESS) and len(raw) < file_size:
                return self._decompress(raw)
            return raw[:file_size]

        if not (flags & (MPQ_FILE_COMPRESS | MPQ_FILE_IMPLODE)):
            if flags & MPQ_FILE_ENCRYPTED:
                raw = _mpq_decrypt(raw, key)
            return raw[:file_size]

        # Multi-sector file
        num_sectors = (file_size + self.sector_size - 1) // self.sector_size
        has_crc = bool(flags & MPQ_FILE_SECTOR_CRC)
        table_count = num_sectors + 1 + (1 if has_crc else 0)
        table_bytes = raw[: table_count * 4]
        if flags & MPQ_FILE_ENCRYPTED:
            table_bytes = _mpq_decrypt(table_bytes, (key - 1) & 0xFFFFFFFF)
        offsets = struct.unpack(f"<{table_count}I", table_bytes)

        out = bytearray()
        for i in range(num_sectors):
            s_start, s_end = offsets[i], offsets[i + 1]
            sector = raw[s_start:s_end]
            if flags & MPQ_FILE_ENCRYPTED:
                sector = _mpq_decrypt(sector, (key + i) & 0xFFFFFFFF)
            expected = min(self.sector_size, file_size - len(out))
            if (flags & MPQ_FILE_COMPRESS) and len(sector) < expected:
                sector = self._decompress(sector)
            out.extend(sector)
        return bytes(out[:file_size])

    @staticmethod
    def _decompress(data):
        if not data:
            return b""
        ctype = data[0]
        payload = data[1:]
        if ctype == 0x02:
            return zlib.decompress(payload)
        if ctype == 0x10:
            return bz2.decompress(payload)
        # Fallback try zlib directly
        if ctype & 0x02:
            return zlib.decompress(payload)
        raise ValueError(f"Unsupported MPQ compression type: 0x{ctype:02x}")


# --- Pure-Python BLP2 Decoder (Paletted + DXT1/DXT3/DXT5) ---

def _rgb565(c):
    r = ((c >> 11) & 0x1F) * 255 // 31
    g = ((c >> 5) & 0x3F) * 255 // 63
    b = (c & 0x1F) * 255 // 31
    return r, g, b


def decode_blp2(data):
    if len(data) < 148 or data[:4] != b"BLP2":
        raise ValueError("Not a BLP2 file")
    _type, enc, alpha_depth, alpha_enc, _has_mips, width, height = struct.unpack_from("<IBBBBII", data, 4)
    mip_offsets = struct.unpack_from("<16I", data, 20)
    mip_sizes = struct.unpack_from("<16I", data, 84)
    mip0 = data[mip_offsets[0] : mip_offsets[0] + mip_sizes[0]]

    rgba = bytearray(width * height * 4)

    if enc == 1:
        # 256-color paletted (BGRA entries at offset 148)
        palette = [struct.unpack_from("<BBBB", data, 148 + i * 4) for i in range(256)]
        npix = width * height
        alpha_off = npix
        for i in range(npix):
            b, g, r, _ = palette[mip0[i]]
            a = 255
            if alpha_depth == 8 and alpha_off + i < len(mip0):
                a = mip0[alpha_off + i]
            elif alpha_depth == 1 and alpha_off + (i >> 3) < len(mip0):
                a = 255 if (mip0[alpha_off + (i >> 3)] & (1 << (i & 7))) else 0
            elif alpha_depth == 4 and alpha_off + (i >> 1) < len(mip0):
                byte = mip0[alpha_off + (i >> 1)]
                nib = (byte & 0xF) if (i & 1) == 0 else (byte >> 4)
                a = nib * 17
            o = i * 4
            rgba[o] = r
            rgba[o + 1] = g
            rgba[o + 2] = b
            rgba[o + 3] = a
        return width, height, rgba

    if enc == 2:
        # DXT1 (alpha_enc == 0), DXT3 (alpha_enc == 1), DXT5 (alpha_enc == 7)
        is_dxt1 = (alpha_enc == 0)
        is_dxt3 = (alpha_enc == 1)
        block_size = 8 if is_dxt1 else 16
        bw = (width + 3) // 4
        bh = (height + 3) // 4
        pos = 0
        for by in range(bh):
            for bx in range(bw):
                alphas = [255] * 16
                if is_dxt3:
                    a_bits = struct.unpack_from("<Q", mip0, pos)[0]
                    for k in range(16):
                        alphas[k] = ((a_bits >> (k * 4)) & 0xF) * 17
                    cpos = pos + 8
                elif not is_dxt1:
                    # DXT5
                    a0, a1 = mip0[pos], mip0[pos + 1]
                    atbl = [a0, a1, 0, 0, 0, 0, 0, 0]
                    if a0 > a1:
                        for k in range(6):
                            atbl[2 + k] = ((6 - k) * a0 + (1 + k) * a1) // 7
                    else:
                        for k in range(4):
                            atbl[2 + k] = ((4 - k) * a0 + (1 + k) * a1) // 5
                        atbl[6], atbl[7] = 0, 255
                    bits = int.from_bytes(mip0[pos + 2 : pos + 8], "little")
                    for k in range(16):
                        alphas[k] = atbl[(bits >> (k * 3)) & 7]
                    cpos = pos + 8
                else:
                    cpos = pos

                c0, c1, cbits = struct.unpack_from("<HHI", mip0, cpos)
                r0, g0, b0 = _rgb565(c0)
                r1, g1, b1 = _rgb565(c1)
                if is_dxt1 and c0 <= c1:
                    colors = [
                        (r0, g0, b0, 255),
                        (r1, g1, b1, 255),
                        ((r0 + r1) // 2, (g0 + g1) // 2, (b0 + b1) // 2, 255),
                        (0, 0, 0, 0 if alpha_depth > 0 else 255),
                    ]
                else:
                    colors = [
                        (r0, g0, b0, 255),
                        (r1, g1, b1, 255),
                        ((2 * r0 + r1) // 3, (2 * g0 + g1) // 3, (2 * b0 + b1) // 3, 255),
                        ((r0 + 2 * r1) // 3, (g0 + 2 * g1) // 3, (b0 + 2 * b1) // 3, 255),
                    ]

                for py in range(4):
                    yy = by * 4 + py
                    if yy >= height:
                        continue
                    row_off = yy * width * 4
                    for px in range(4):
                        xx = bx * 4 + px
                        if xx >= width:
                            continue
                        k = py * 4 + px
                        ci = (cbits >> (k * 2)) & 3
                        r, g, b, ca = colors[ci]
                        o = row_off + xx * 4
                        rgba[o] = r
                        rgba[o + 1] = g
                        rgba[o + 2] = b
                        rgba[o + 3] = ca if is_dxt1 else alphas[k]
                pos += block_size
        return width, height, rgba

    raise ValueError(f"Unsupported BLP2 encoding: {enc}")


def write_png_rgba(path, width, height, rgba):
    def chunk(ctype, body):
        return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", zlib.crc32(ctype + body) & 0xFFFFFFFF)

    stride = width * 4
    raw_rows = bytearray()
    for y in range(height):
        raw_rows.append(0)  # filter type 0
        start = y * stride
        raw_rows.extend(rgba[start : start + stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), 6)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


# --- MPQ Archive Priority Order (Newest patches first) ---

_ARCHIVES = None


def _get_archives():
    global _ARCHIVES
    if _ARCHIVES is not None:
        return _ARCHIVES
    # Highest-priority patches first (including WDM dungeon maps patch-enUS-M.MPQ!)
    candidates = [
        "enUS/patch-enUS-M.MPQ",
        "enUS/patch-enUS-3.MPQ",
        "enUS/patch-enUS-2.MPQ",
        "enUS/patch-enUS.MPQ",
        "patch-3.MPQ",
        "patch-2.MPQ",
        "patch.MPQ",
        "enUS/lichking-locale-enUS.MPQ",
        "enUS/expansion-locale-enUS.MPQ",
        "enUS/locale-enUS.MPQ",
        "lichking.MPQ",
        "expansion.MPQ",
        "common-2.MPQ",
        "common.MPQ",
    ]
    out = []
    for rel in candidates:
        p = os.path.join(WOW_DATA_DIR, rel)
        if os.path.isfile(p):
            try:
                out.append(MPQArchive(p))
            except Exception:
                pass
    _ARCHIVES = out
    return out


def read_mpq_file(mpq_path):
    for arc in _get_archives():
        data = arc.read_file(mpq_path)
        if data:
            return data
    return None


# Common zone name -> WotLK 3.3.5a MPQ WorldMap folder name
ZONE_TO_MAPFILE = {
    "durotar": "Durotar",
    "orgrimmar": "Orgrimmar",
    "dalaran": "Dalaran",
    "icecrown": "IcecrownGlacier",
    "icecrown citadel": "IcecrownCitadel",
    "the ruby sanctum": "TheRubySanctum",
    "ruby sanctum": "TheRubySanctum",
    "trial of the crusader": "TheArgentColiseum",
    "trial of the champion": "TheArgentColiseum",
    "vault of archavon": "VaultOfArchavon",
    "onyxia's lair": "OnyxiasLair",
    "ulduar": "Ulduar",
    "naxxramas": "Naxxramas",
    "the obsidian sanctum": "TheObsidianSanctum",
    "the eye of eternity": "TheEyeOfEternity",
    "pit of saron": "PitofSaron",
    "pit of saron (heroic)": "PitofSaron",
    "the forge of souls": "TheForgeofSouls",
    "halls of reflection": "HallsofReflection",
    "utgarde keep": "UtgardeKeep",
    "utgarde pinnacle": "UtgardePinnacle",
    "the nexus": "TheNexus",
    "the oculus": "TheOculus",
    "azjol-nerub": "AzjolNerub",
    "ahn'kahet: the old kingdom": "Ahnkahet",
    "drak'tharon keep": "DrakTharonKeep",
    "gundrak": "Gundrak",
    "halls of stone": "HallsofStone",
    "halls of lightning": "HallsofLightning",
    "the culling of stratholme": "CoTStratholme",
    "violet hold": "VioletHold",
    "wintergrasp": "LakeWintergrasp",
    "borean tundra": "BoreanTundra",
    "howling fjord": "HowlingFjord",
    "dragonblight": "Dragonblight",
    "grizzly hills": "GrizzlyHills",
    "zul'drak": "ZulDrak",
    "sholazar basin": "SholazarBasin",
    "the storm peaks": "TheStormPeaks",
    "crystalsong forest": "CrystalsongForest",
    "elwynn forest": "Elwynn",
    "stormwind city": "Stormwind",
    "stranglethorn vale": "Stranglethorn",
    "tanaris": "Tanaris",
    "shattrath city": "ShattrathCity",
    "hellfire peninsula": "Hellfire",
    "nagrand": "Nagrand",
    "warsong gulch": "WarsongGulch",
    "arathi basin": "ArathiBasin",
    "alterac valley": "AlteracValley",
    "eye of the storm": "NetherstormArena",
    "strand of the ancients": "StrandoftheAncients",
    "isle of conquest": "IsleofConquest",
}


def resolve_map_file(zone_name, map_file=None):
    if map_file and isinstance(map_file, str) and map_file.strip():
        return map_file.strip()
    if not zone_name:
        return None
    low = zone_name.strip().lower()
    if low in ZONE_TO_MAPFILE:
        return ZONE_TO_MAPFILE[low]
    # Strip trailing (Heroic) / (25) etc.
    base = low.split("(")[0].strip()
    if base in ZONE_TO_MAPFILE:
        return ZONE_TO_MAPFILE[base]
    # Fallback: CamelCase alphanumeric strip
    return "".join(w.capitalize() for w in base.replace("'", "").replace("-", " ").split())


def get_map_png(zone_name, map_file=None, floor_lvl=0):
    mf = resolve_map_file(zone_name, map_file)
    if not mf:
        return None

    floor_lvl = int(floor_lvl or 0)
    safe_key = f"{mf}_{floor_lvl}"
    out_path = os.path.join(CACHE_DIR, f"{safe_key}.png")
    if os.path.isfile(out_path):
        return out_path
    # Check alternate cached floor on VPS where local MPQs aren't mounted
    if not os.path.isdir(WOW_DATA_DIR):
        for alt_fl in (1, 0, 2):
            alt_p = os.path.join(CACHE_DIR, f"{mf}_{alt_fl}.png")
            if os.path.isfile(alt_p):
                return alt_p
        return None

    # Try candidate MPQ tile prefixes:
    # 1) Dungeon floor: Interface\WorldMap\<mf>\<mf><floor>_<1..12>.blp
    # 2) Floor 1 default for raids/dungeons if floor==0
    # 3) Outdoor zone: Interface\WorldMap\<mf>\<mf><1..12>.blp
    patterns = []
    if floor_lvl > 0:
        patterns.append(f"Interface\\WorldMap\\{mf}\\{mf}{floor_lvl}_{{i}}.blp")
    patterns.append(f"Interface\\WorldMap\\{mf}\\{mf}{{i}}.blp")
    if floor_lvl == 0:
        patterns.append(f"Interface\\WorldMap\\{mf}\\{mf}1_{{i}}.blp")

    chosen_tiles = None
    for pat in patterns:
        t1 = read_mpq_file(pat.format(i=1))
        if t1:
            tiles = [t1]
            ok = True
            for i in range(2, 13):
                ti = read_mpq_file(pat.format(i=i))
                if not ti:
                    ok = False
                    break
                tiles.append(ti)
            if ok:
                chosen_tiles = tiles
                break

    if not chosen_tiles:
        return None

    # Stitch 4x3 tiles (256x256 each) and crop to WoW's exact 1002x668 WorldMap coordinate box!
    full_w, full_h = 1024, 768
    canvas = bytearray(full_w * full_h * 4)
    for idx, raw_blp in enumerate(chosen_tiles):
        tw, th, trgba = decode_blp2(raw_blp)
        col = idx % 4
        row = idx // 4
        ox = col * 256
        oy = row * 256
        for y in range(min(th, 256)):
            src_start = y * tw * 4
            src_end = src_start + min(tw, 256) * 4
            dst_start = ((oy + y) * full_w + ox) * 4
            canvas[dst_start : dst_start + (src_end - src_start)] = trgba[src_start:src_end]

    # Crop to 1002x668 (WoW's exact 0..1 GetPlayerMapPosition frame!)
    crop_w, crop_h = 1002, 668
    cropped = bytearray(crop_w * crop_h * 4)
    for y in range(crop_h):
        src_s = y * full_w * 4
        dst_s = y * crop_w * 4
        cropped[dst_s : dst_s + crop_w * 4] = canvas[src_s : src_s + crop_w * 4]

    write_png_rgba(out_path, crop_w, crop_h, cropped)
    return out_path


if __name__ == "__main__":
    for z, fl in [("Durotar", 0), ("Icecrown Citadel", 1), ("Pit of Saron", 1), ("The Ruby Sanctum", 0)]:
        p = get_map_png(z, None, fl)
        print(f"{z} (floor {fl}) -> {p} ({os.path.getsize(p) // 1024 if p else 0} KB)")
