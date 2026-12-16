#!/usr/bin/env python3
"""Builds LibExfiltrator.ttf, the library's font (needs fontTools).

One glyph per printable ASCII character: 4x2 cells of one pixel at font size 2, 7 data bits (least significant first,
filled row by row from the top left) and an odd parity bit, so every glyph has ink. Characters without a glyph are
drawn as a solid block, which is not a valid glyph.

What the client does with it (measured on 1.60.1): characters are drawn floor(advance) + 1 px apart, so the advance of
4 px gets a legacy kern table of -1 px for every pair (the only kerning the client applies); lines are as far apart
as the font size, whatever the vertical metrics say.
"""
import os
import sys

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import newTable
from fontTools.ttLib.tables._k_e_r_n import KernTable_format_0

CHARS = range(32, 127)
WIDTH, HEIGHT, UNIT = 4, 2, 100  # cells; font units per cell (2 cells per em)


def cells(value):
	bits = [(value >> bit) & 1 for bit in range(7)]
	return bits + [1 - sum(bits) % 2] if value in CHARS else [1] * 8


def build(path):
	builder = FontBuilder(HEIGHT * UNIT, isTTF=True)
	names = [".notdef"] + [f"ascii{value}" for value in CHARS]
	builder.setupGlyphOrder(names)
	builder.setupCharacterMap({value: f"ascii{value}" for value in CHARS})
	glyphs, bearings = {}, {}
	for name in names:
		word = cells(127 if name == ".notdef" else int(name[5:]))
		pen = TTGlyphPen(None)
		# font y runs up from the baseline: the top row of cells is at y = 1. Runs of cells in a row are one rectangle.
		for row in range(HEIGHT):
			columns = [column for column in range(WIDTH) if word[row * WIDTH + column]]
			start = previous = None
			for column in columns + [None]:
				if start is not None and (column is None or column != previous + 1):
					y = (HEIGHT - 1 - row) * UNIT
					pen.moveTo((start * UNIT, y))
					pen.lineTo((start * UNIT, y + UNIT))
					pen.lineTo(((previous + 1) * UNIT, y + UNIT))
					pen.lineTo(((previous + 1) * UNIT, y))
					pen.closePath()
					start = None
				if column is not None and start is None:
					start = column
				previous = column
		glyphs[name] = pen.glyph()
		# the left side bearing has to be the ink's left edge, or rasterizers move the ink to x = 0
		bearings[name] = min(k % WIDTH for k, bit in enumerate(word) if bit) * UNIT
	builder.setupGlyf(glyphs)
	builder.setupHorizontalMetrics({name: (WIDTH * UNIT, bearings[name]) for name in names})
	builder.setupHorizontalHeader(ascent=HEIGHT * UNIT, descent=0, lineGap=0)
	builder.setupNameTable({"familyName": "LibExfiltrator", "styleName": "Regular", "uniqueFontIdentifier": "LibExfiltrator",
		"fullName": "LibExfiltrator Regular", "psName": "LibExfiltrator-Regular", "version": "Version 1.000"})
	builder.setupOS2(sTypoAscender=HEIGHT * UNIT, sTypoDescender=0, sTypoLineGap=0, usWinAscent=HEIGHT * UNIT, usWinDescent=0,
		fsSelection=0x40, fsType=0, ulCodePageRange1=1, ulCodePageRange2=0)
	builder.setupPost()
	builder.setupMaxp()
	kern = newTable("kern")
	kern.version = 0
	subtable = KernTable_format_0()
	subtable.version = 0
	subtable.coverage = 1  # horizontal kerning
	subtable.tupleIndex = None
	subtable.kernTable = {(f"ascii{a}", f"ascii{b}"): -UNIT for a in CHARS for b in CHARS}
	kern.kernTables = [subtable]
	builder.font["kern"] = kern
	builder.font["head"].created = builder.font["head"].modified = 3800000000
	builder.font.recalcTimestamp = False
	builder.save(path)


if __name__ == "__main__":
	target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "LibExfiltrator.ttf")
	build(sys.argv[1] if len(sys.argv) > 1 else target)
	print("wrote", sys.argv[1] if len(sys.argv) > 1 else os.path.normpath(target))
