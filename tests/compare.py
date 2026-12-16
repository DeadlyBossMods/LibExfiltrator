#!/usr/bin/env python3
"""Checks a dump written by tests/harness.lua against the decoder's model of a test capture:
  compare.py <dump file> <width> <height> <events>"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import decode as d  # noqa: E402

dump, w, h, count = open(sys.argv[1], encoding="utf-8").read(), int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
shots = {}
for block in dump.split("\nEND\n"):
	if block.strip():
		head, _, text = block.partition("\n")
		shots.setdefault(int(head.split()[1]), []).append(text)
first = shots[1]
marker = next(text for text in first if text.startswith("LEXT"))
layout = d.Layout(w, h, int(marker[4:]))
chunks = d.chunk_texts(d.test_cases().records(count), layout.chunk_max)
pages = max(1, -(-len(chunks) // layout.page_chunks))
ok = True
for page in range(1, pages + 1):
	texts = shots.get(page, [])
	expected = chunks[(page - 1) * layout.page_chunks:page * layout.page_chunks]
	drawn = [text for text in texts if text.startswith("@")]
	header = next((text for text in texts if text.startswith("LEX1/")), "")
	calibration = all("\n".join(d.calibration_lines(level, layout)) in texts for level in range(1, len(d.LAYERS) + 1))
	same = drawn == expected
	ok = ok and same and calibration and f"/{page}/{pages}/" in header
	print(f"page {page} of {pages}: {marker} {header} chunks {'equal' if same else 'DIFFERENT'} ({len(drawn)} drawn, {len(expected)} expected), "
		f"calibration {'equal' if calibration else 'DIFFERENT'}")
	if not same:
		for a, b in zip(drawn, expected):
			if a != b:
				n = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
				print("  drawn   ", repr(a[max(0, n - 50):n + 50]))
				print("  expected", repr(b[max(0, n - 50):n + 50]))
				break
sys.exit(0 if ok else 1)
