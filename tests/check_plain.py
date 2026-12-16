#!/usr/bin/env python3
"""Checks the plain-text screenshots in a dump written by tests/harness.lua: every record of the test capture once, in
order, without the preview's colours. check_plain.py <dump file> <events>"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cases  # noqa: E402

dump, events = open(sys.argv[1], encoding="utf-8").read(), int(sys.argv[2])
shots = {}
for block in dump.split("\nEND\n"):
	if block.strip():
		head, _, text = block.partition("\n")
		shots.setdefault(int(head.split()[1]), []).append(text)
plain = [texts for _, texts in sorted(shots.items()) if not any(text.startswith("LEXT") for text in texts)]
numbers, titles, colored = [], [], 0
for texts in plain:
	for text in texts:
		match = re.match(r"(\d+)\. ", text)
		if match:
			numbers.append(int(match.group(1)))
			colored += "|c" in text or not text.isascii() or "·" in text
		elif ", page " in text:
			titles.append(text)
expected = list(range(1, 2 * len(cases.CASES) + events + 1))
ok = numbers == expected and not colored and len(titles) == len(plain)
print(f"plain text: {len(plain)} screenshots, {len(numbers)} records ({'all, in order' if numbers == expected else 'NOT all in order'}), "
	f"{colored} with colour codes or non-ASCII; titles {titles[0]!r} .. {titles[-1]!r}" if titles else "plain text: no title found")
sys.exit(0 if ok else 1)
