#!/usr/bin/env python3
"""The test capture's content, in one place. Run it to write TestData.lua, which /exfil uses in game:

  python3 -I tests/cases.py

tools/decode.py --test and --render read the same lists from here, so the game and the decoder agree on what the test
records are.

The capture is every case once with public values and once with all values secret (nil stays nil), then made-up
events in the shape a boss mod would record: casts, target changes, health, boss yells.
"""
import math
import os

INF = math.inf

# (label, values): one record each, the label as a public first value
CASES = [
	("ascii name", ["Thrall"]),
	("latin accents", ["Jäger", "Élodie", "Ñandú", "Øystein", "Straße"]),
	("cyrillic", ["Громмаш", "Сильвана"]),
	("greek", ["Ἀχιλλεύς"]),
	("chinese", ["风行者", "希尔瓦娜斯"]),
	("korean", ["실바나스"]),
	("japanese", ["シルヴァナス"]),
	("emoji", ["😀", "🐉 dragon"]),
	("combining mark", ["Rene\u0301"]),
	("forever names", ["Aric Stormwind", "Aric-Stormwind"]),
	("apostrophes", ["Vol'jin", "Kel'Thuzad"]),
	("separators", ["a/b;c", "x - y", "end-", "-start", "a-.b", "1.2.3"]),
	("spaces", ["  two  spaces  ", " leading", "trailing ", " "]),
	("escape lookalikes", ["&#59;", "&amp;", "@1/2/3;", "&#", "LEX1/x;"]),
	("ui escapes", ["|cffff0000red|r", "||", "|Tinterface\\icons\\x:0|t"]),
	("backslash and quotes", ["C:\\path\\file", "\"quoted\"", "'single'"]),
	("control characters", ["tab\there", "line\nbreak", "cr\rhere"]),
	("empty string", [""]),
	("guids", ["Player-1234-0ABCDEF0", "Creature-0-3770-2916-12345-208445-00002F6A3B", "Pet-0-3770-2916-12345-165189-0100ABCDEF"]),
	("integers", [0, -1, 42, 123456789]),
	("fractions", [1234.5, -0.125, 0.1, 1 / 3]),
	("large and small", [2 ** 53, -2 ** 53, 1e-7, 1e300]),
	("infinities", [INF, -INF]),
	("booleans", [True, False]),
	("nils", [None, "between", None]),
	("long text", ["abcdefghij" * 60]),
	("long name", ["Sir Reginald Fizzlebang the Unbreakable of Stormwind Keep"]),
	("many values", list(range(1, 41))),
]

# for the events
NAMES = ["Thrall", "Jäger", "Élodie", "Громмаш", "风行者", "실바나스", "シルヴァナス", "Aric Stormwind", "Aric-Stormwind", "Vol'jin",
	"Øystein", "Ἀχιλλεύς", "Straße", "Kel'Thuzad"]
PLAYERS = ["Player-1234-0ABCDEF0", "Player-1234-0ABCDEF1", "Player-1234-0A0B0C0D", "Player-5678-00F00BA4", "Player-5678-0012AB34"]
BOSSES = ["Creature-0-3770-2916-12345-208445-00002F6A3B", "Creature-0-3770-2916-12345-208446-00002F6A3C",
	"Vehicle-0-3770-2916-12345-208447-00002F6A3D"]
BOSS_NAMES = ["Chillhowl", "Khalith the Dreadspinner", "Arrax", "Elder Tangleclaw"]
SPELLS = [1298801, 1298802, 1283411, 1271003, 454, 8]
YELLS = ["You will freeze!", "The web tightens; there is no escape.", "Ha! Is that all?", "Roots... take them!",
	"¡Ningún paso más!", "Вы все умрёте!", "你们都会死！", "10/10 would freeze again; -2 hp"]
# the most characters a secret takes when drawn, as the events claim them
BOUNDS = {"guid": 60, "name": 108, "yell": 400}
EVENT_KINDS = ("SPELL_CAST_START", "UNIT_TARGET", "UNIT_HEALTH", "CHAT_MSG_MONSTER_YELL")


def drawn_length(text):
	"""Characters a string takes when drawn: letters, digits, "-" and "." one, every other code point &#<n>;."""
	return sum(1 if ch.isascii() and (ch.isalnum() or ch in "-.") else len(f"&#{ord(ch)};") for ch in text)


def records(events):
	"""(values, secret flags, bounds) per record: bounds[i] is what a secret string claims (None: its own length)."""
	out = []
	for label, values in CASES:
		for secret in (False, True):
			flags = [False] + [secret and value is not None for value in values]
			out.append(([label + (" (secret)" if secret else "")] + list(values), flags, [None] * (len(values) + 1)))
	for i in range(1, events + 1):
		t = 1000 + i * 0.125
		kind = i % 4
		boss = BOSSES[i % len(BOSSES)]
		if kind == 0:
			values = [t, EVENT_KINDS[0], boss, SPELLS[i % len(SPELLS)], NAMES[(i * 7) % len(NAMES)]]
			bounds = [None, None, BOUNDS["guid"], None, BOUNDS["name"]]
		elif kind == 1:
			values = [t, EVENT_KINDS[1], f"nameplate{i % 20 + 1}", boss, PLAYERS[(i * 3) % len(PLAYERS)]]
			bounds = [None, None, None, BOUNDS["guid"], BOUNDS["guid"]]
		elif kind == 2:
			values = [t, EVENT_KINDS[2], "boss1", 1000000 - i * 37, 1000000]
			bounds = [None] * 5
		else:
			values = [t, EVENT_KINDS[3], YELLS[i % len(YELLS)], BOSS_NAMES[i % len(BOSS_NAMES)]]
			bounds = [None, None, BOUNDS["yell"], BOUNDS["name"]]
		flags = [False, False] + [True] * (len(values) - 2)
		if kind == 1:
			flags[2] = False  # the unit token is public
		if kind == 2:
			flags[2] = False
		out.append((values, flags, bounds))
	return out


def lua(value):
	if value is None:
		return "nil"
	if isinstance(value, bool):
		return "true" if value else "false"
	if isinstance(value, int):
		return str(value)
	if isinstance(value, float):
		if math.isinf(value):
			return "math.huge" if value > 0 else "-math.huge"
		return repr(value)
	out = []
	for byte in value.encode("utf-8"):
		ch = chr(byte)
		out.append(ch if 32 <= byte < 127 and ch not in "\"\\" else f"\\{byte}")
	return '"' + "".join(out) + '"'


def lua_list(values):
	return "{" + ", ".join(lua(value) for value in values) + "}"


def write(path):
	for values in [NAMES, PLAYERS, BOSSES, BOSS_NAMES, YELLS]:
		for value in values:
			assert drawn_length(value) <= max(BOUNDS.values())
	assert all(drawn_length(name) <= BOUNDS["name"] for name in NAMES + BOSS_NAMES)
	assert all(drawn_length(guid) <= BOUNDS["guid"] for guid in PLAYERS + BOSSES)
	assert all(drawn_length(yell) <= BOUNDS["yell"] for yell in YELLS)
	lines = ["-- Generated by tests/cases.py: the test capture's content (/exfil). Edit that file, not this one.", "local _, ns = ...", "",
		"ns.TestData = {", "\tcases = {"]
	for label, values in CASES:
		lines.append(f"\t\t{{label = {lua(label)}, n = {len(values)}, {', '.join(lua(value) for value in values)}}},")
	lines.append("\t},")
	for name, values in (("names", NAMES), ("players", PLAYERS), ("bosses", BOSSES), ("bossNames", BOSS_NAMES), ("spells", SPELLS),
			("yells", YELLS), ("kinds", EVENT_KINDS)):
		lines.append(f"\t{name} = {lua_list(values)},")
	lines.append("\tbounds = {" + ", ".join(f"{key} = {value}" for key, value in BOUNDS.items()) + "},")
	lines += ["}", ""]
	with open(path, "w", encoding="utf-8") as f:
		f.write("\n".join(lines))


if __name__ == "__main__":
	target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "TestData.lua")
	write(target)
	print("wrote", os.path.normpath(target))
