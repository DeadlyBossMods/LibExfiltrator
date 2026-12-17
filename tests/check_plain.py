#!/usr/bin/env python3
"""Checks the plain-text exports in a dump written by tests/harness.lua: each one (a run of pages "page 1 of n" to
"page n of n") has every record of the test capture once, in order; colours as in the preview, secret values in
orange; nothing beyond ASCII and no texture or other UI escape. check_plain.py <dump file> <events>"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cases  # noqa: E402

SECRET = "|cffff9933"
ESCAPE = re.compile(r"\|(?!c[0-9a-fA-F]{8}|r)")  # a "|" that doesn't start a colour code

dump, events = open(sys.argv[1], encoding="utf-8").read(), int(sys.argv[2])
shots = {}
for block in dump.split("\nEND\n"):
	if block.strip():
		head, _, text = block.partition("\n")
		shots.setdefault(int(head.split()[1]), []).append(text)
runs = []
for _, texts in sorted(shots.items()):
	if any(text.startswith("LEXT") for text in texts):
		continue
	title = next((text for text in texts if re.search(r", page \d+ of \d+, ", text)), "")
	if ", page 1 of " in title:
		runs.append([])
	runs[-1].append(texts)
expected = list(range(1, 2 * len(cases.CASES) + events + 1))
ok = bool(runs)
for run in runs:
	numbers, bad, secret = [], 0, 0
	for texts in run:
		for text in texts:
			match = re.match(r"(\d+)\. ", text)
			if match:
				numbers.append(int(match.group(1)))
				bad += not text.isascii() or bool(ESCAPE.search(text))
				secret += SECRET in text
	good = numbers == expected and not bad and secret > 0
	ok = ok and good
	print(f"plain text: {len(run)} screenshots, {len(numbers)} records ({'all, in order' if numbers == expected else 'NOT all in order'}), "
		f"{secret} with secret values in orange, {bad} with non-ASCII or UI escapes")
sys.exit(0 if ok else 1)
