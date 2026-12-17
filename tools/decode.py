#!/usr/bin/env python3
"""Decode LibExfiltrator screenshots (format "LEX1", see LibExfiltrator.lua) back into records.

  python3 -I tools/decode.py [--partial] [page.png ...]   records as JSON lines; without files: the newest capture in
                                                 the screenshots folder (LEX_SCREENSHOTS, default the WoW Forever
                                                 client's on macOS or Windows). The pages given must all belong
                                                 to one capture.
  python3 -I tools/decode.py --test [page.png ...]  check a capture made by /exfil against the test's generator
  python3 -I tools/decode.py --render DIR [WxH] [events] [header pixels] [capture id]   draw the test capture as the
                                                 decoder expects it (self-test)

Output: {"capture": id, "label": ..., "record": n, "values": [...], "secret": [true/false per value]}.
Problems (pages missing, chunks cut off, records missing, pages of several captures) go to stderr and give exit
status 1; then no records are printed, unless --partial asks for those that could be read.
Needs Pillow.
"""
import glob
import json
import math
import os
import re
import struct
import sys
from array import array

from PIL import Image

DEFAULT_SCREENSHOTS = ["/Applications/World of Warcraft/_forever_/Screenshots",
	"C:/Program Files (x86)/World of Warcraft/_forever_/Screenshots"]
SCREENSHOTS = os.environ.get("LEX_SCREENSHOTS") or next((d for d in DEFAULT_SCREENSHOTS if os.path.isdir(d)), DEFAULT_SCREENSHOTS[0])
MARGIN_X, HEADER_Y, BOTTOM = 8, 4, 4
PITCH, LINE = 4, 2
LINE_CHARS_MIN, GLYPH_BUDGET, WRAP_RESERVE, CHUNK_HEADER_MAX = 150, 8150, 55, 24
MARKER_CHARS = 8
CALIBRATION_ON, CALIBRATION_OFF = "*", "U"
SECRET_NUMBER_MAX, SECRET_BOOLEAN_MAX = 32, 5
# (red, green, blue, opacity) of each layer from the lowest up
LAYERS = ((193, 238, 252, 255), (213, 252, 0, 145), (64, 0, 255, 184), (251, 247, 250, 96), (240, 128, 0, 97), (0, 255, 128, 38), (255, 49, 40, 34), (72, 255, 39, 57), (48, 255, 64, 110))
BREAK_AFTER = "-;/"
BAD = "�"


def glyph(value):
	"""The cells of an ASCII character as a number, cell k = bit k: 7 data bits and an odd parity bit."""
	return value | (1 - bin(value).count("1") % 2) << 7


ASCII = {glyph(value): chr(value) for value in range(32, 127)}


class Layout:
	"""Where things are on a page of w x h pixels with `reserved` pixels at the top for the caller's header."""

	def __init__(self, w, h, reserved=0):
		self.w, self.h, self.reserved = w, h, reserved
		self.line_chars = (w - 2 * MARGIN_X) // PITCH
		self.ok = self.line_chars >= LINE_CHARS_MIN
		if not self.ok:
			return
		self.marker_x = MARGIN_X + (self.line_chars - MARKER_CHARS) * PITCH
		self.chunk_lines = max(1, GLYPH_BUDGET // (self.line_chars - WRAP_RESERVE))
		self.chunk_max = min(GLYPH_BUDGET, self.chunk_lines * (self.line_chars - WRAP_RESERVE))
		self.header_y = reserved + HEADER_Y
		self.calibration_y = self.header_y + LINE
		self.calibration_chars = self.line_chars - 6
		self.calibration_lines = -(-(1 << len(LAYERS)) // self.calibration_chars)
		self.top = self.calibration_y + self.calibration_lines * LINE
		self.slots = (h - self.top - BOTTOM) // (self.chunk_lines * LINE)
		self.page_chunks = self.slots * len(LAYERS)
		self.ok = self.slots >= 1

	def describe(self):
		return (f"{self.w}x{self.h}, {self.reserved} px of header: {self.line_chars} characters per line, {self.slots} boxes of "
			f"{self.chunk_lines} lines x {len(LAYERS)} layers, {self.page_chunks * self.chunk_max:,} characters per page")


def calibration_lines(level, layout):
	text = "".join(CALIBRATION_ON if i >> (level - 1) & 1 else CALIBRATION_OFF for i in range(1 << len(LAYERS)))
	return [text[at:at + layout.calibration_chars] for at in range(0, len(text), layout.calibration_chars)]


def half_down(value):
	"""The nearest half float towards zero, as the client's frame buffer stores a blended colour."""
	stored = struct.unpack("e", struct.pack("e", value))[0]
	if stored > value:
		stored = struct.unpack("e", struct.pack("H", struct.unpack("H", struct.pack("e", stored))[0] - 1))[0]
	return stored


def model_colors(layers):
	"""The colour of every combination of layers with ink (bit n = layer n), as measured on 1.60.1 (macOS)."""
	colors = []
	for subset in range(1 << len(layers)):
		pixel = (0.0, 0.0, 0.0)
		for n, layer in enumerate(layers):
			if subset >> n & 1:
				alpha = layer[3] / 255
				pixel = tuple(half_down(c / 255 * alpha + below * (1 - alpha)) for c, below in zip(layer, pixel))
		colors.append(tuple(min(255, math.floor(v * 255 + 0.5)) for v in pixel))
	return colors


def distance(a, b):
	return max(abs(x - y) for x, y in zip(a, b))


class Reader:
	"""Tells from a pixel's colour which layers have ink there. colors: the colour of every combination."""

	def __init__(self, colors):
		self.colors = colors
		self.table = {color: subset for subset, color in enumerate(colors)}
		self.unexpected = {}  # colours that aren't one of the combinations' -> pixels

	def subset(self, pixel):
		found = self.table.get(pixel)
		if found is None:
			found = min(range(len(self.colors)), key=lambda k: distance(pixel, self.colors[k]))
			self.unexpected[pixel] = 0
			self.table[pixel] = found
		if pixel in self.unexpected:
			self.unexpected[pixel] += 1
		return found


class White(Reader):
	"""One layer of white text; anything else (the caller's header is drawn in an ordinary font) is not ink."""

	def __init__(self):
		super().__init__([(0, 0, 0), (255, 255, 255)])

	def subset(self, pixel):
		return 1 if pixel == (255, 255, 255) else 0


class Page:
	def __init__(self, path):
		self.path = path
		self.image = Image.open(path).convert("RGB")
		self.size = self.image.size
		self.px = self.image.load()
		self.rows = {}
		self.white = (White(), 0)

	def row(self, reader, y):
		"""Which layers have ink at each pixel of row y."""
		key = (id(reader), y)
		if key not in self.rows:
			self.rows[key] = [reader.subset(self.px[x, y]) for x in range(self.size[0])] if 0 <= y < self.size[1] else [0] * self.size[0]
		return self.rows[key]

	def patterns(self, x, y, ink, limit=100000):
		"""The glyphs of the line at (x, y), each as a number, up to the first empty one. ink: (reader, layer)."""
		reader, layer = ink
		top, bottom = self.row(reader, y), self.row(reader, y + 1)
		out = []
		for i in range(limit):
			at = x + i * PITCH
			if at < 0 or at + 4 > self.size[0]:
				break
			value = 0
			for k in range(4):
				value |= (top[at + k] >> layer & 1) << k | (bottom[at + k] >> layer & 1) << (k + 4)
			if not value:
				break
			out.append(value)
		return out

	def line(self, x, y, ink, limit=100000):
		return "".join(ASCII.get(value, BAD) for value in self.patterns(x, y, ink, limit))

	def find(self, x, y, ink, text):
		"""Offset (dx, dy) within 3 px at which the line at (x, y) starts with the text, or None."""
		expected = [glyph(ord(ch)) for ch in text]
		for radius in range(4):
			for dy in range(-radius, radius + 1):
				for dx in range(-radius, radius + 1):
					if max(abs(dx), abs(dy)) == radius and self.patterns(x + dx, y + dy, ink, len(expected)) == expected:
						return dx, dy
		return None


TOKEN = re.compile(r"&#(\d+);|([;/])|([^;/&]+|&)")


def parse_rows(text, start=0):
	"""Rows of fields from escaped text: (rows, whether nothing was left over)."""
	rows, fields, current = [], [], []
	for token in TOKEN.finditer(text, start):
		code, separator, plain = token.groups()
		if code:
			current.append(chr(int(code)) if int(code) <= 0x10FFFF else BAD)
		elif plain:
			current.append(plain)
		else:
			fields.append("".join(current))
			current = []
			if separator == ";":
				rows.append(fields)
				fields = []
	return rows, not fields and not current


def typed(field):
	"""(value, was it secret) of a field: a type letter and the text."""
	tag, text = field[:1], field[1:]
	kind = tag.lower()
	if kind == "s":
		value = text
	elif kind == "n":
		try:
			value = int(text) if re.fullmatch(r"-?\d+", text) else float(text)  # float() also takes inf, -inf, nan
		except ValueError:
			value = text
	elif kind == "b":
		value = text == "true"
	elif kind == "z":
		value = None
	else:
		value = field
	return value, tag.isupper()


def decode_page(page, header_only=False):
	"""A dict for a capture page (header fields, layout, chunks, calibration notes), or a string saying why not.
	With header_only, only the header fields: id, label, page and pages."""
	plain = Layout(*page.size)
	if not plain.ok:
		return "too small to be a capture page"
	origin = page.find(plain.marker_x, HEADER_Y, page.white, "LEXT")
	if not origin:
		return "no capture marker in the top right corner"
	x, y = MARGIN_X + origin[0], origin[1]
	marker = page.line(plain.marker_x + origin[0], HEADER_Y + y, page.white, MARKER_CHARS)
	if not re.fullmatch(r"LEXT\d{4}", marker):
		return f"capture marker {marker!r} is damaged"
	layout = Layout(page.size[0], page.size[1], int(marker[4:]))
	if not layout.ok:
		return "the header leaves no room for data"
	rows, _ = parse_rows(page.line(x, y + layout.header_y, page.white, layout.line_chars))
	header = rows[0] if rows else []
	if len(header) < 9 or header[0] != "LEX1":
		return f"no page header under {layout.reserved} px of caller's header"
	if header[6] != str(len(LAYERS)):
		return f"the page has {header[6]} layers, this decoder knows {len(LAYERS)}"
	if header[7] != f"{layout.w}x{layout.h}":
		return f"drawn for a window of {header[7]}, but the screenshot is {layout.w}x{layout.h} (scaled?)"
	if header_only:
		return dict(path=page.path, header=header, id=header[1], page=int(header[2]), pages=int(header[3]), label=header[8])
	# calibration: the colour of every combination of layers, from where it is drawn
	texts = [[[glyph(ord(ch)) for ch in line] for line in calibration_lines(level, layout)] for level in range(1, len(LAYERS) + 1)]
	seen = {}
	for line in range(layout.calibration_lines):
		for i in range(len(texts[0][line])):
			for k in range(8):
				subset = sum((texts[n][line][i] >> k & 1) << n for n in range(len(LAYERS)))
				pixel = page.px[x + i * PITCH + k % 4, y + layout.calibration_y + line * LINE + k // 4]
				counts = seen.setdefault(subset, {})
				counts[pixel] = counts.get(pixel, 0) + 1
	model = model_colors(LAYERS)
	colors = [max(seen[subset], key=seen[subset].get) if subset in seen else model[subset] for subset in range(len(model))]
	notes = []
	if len(set(colors)) < len(colors):
		notes.append(f"calibration: only {len(set(colors))} colours for {len(colors)} combinations of layers")
	if any(len(counts) > 1 for counts in seen.values()):
		notes.append("calibration: a combination of layers has more than one colour")
	closest = min(distance(a, b) for i, a in enumerate(colors) for b in colors[i + 1:])
	as_model = sum(colors[subset] == model[subset] for subset in range(len(model)))
	reader = Reader(colors)
	chunks = []
	for layer in range(len(LAYERS)):
		for slot in range(layout.slots):
			top = y + layout.top + slot * layout.chunk_lines * LINE
			lines = []
			for n in range(layout.chunk_lines):
				text = page.line(x, top + n * LINE, (reader, layer), layout.line_chars)
				if not text or (n == 0 and not text.startswith("@")):
					break
				lines.append(text)
			if not lines:
				continue
			text = "".join(lines)
			chunk = dict(layer=layer, slot=slot, lines=len(lines), characters=len(text), bad=text.count(BAD), number=None, records=[], complete=False)
			match = re.match(r"@(\d+)/(\d+)/(\d+);", text)
			if match:
				rows, clean = parse_rows(text, match.end())
				chunk.update(number=int(match.group(1)), declared=int(match.group(2)), first=int(match.group(3)), records=rows,
					complete=clean and len(rows) == int(match.group(2)) and BAD not in text)
			chunks.append(chunk)
	return dict(path=page.path, header=header, id=header[1], page=int(header[2]), pages=int(header[3]), first_chunk=int(header[4]),
		chunk_count=int(header[5]), label=header[8], layout=layout, chunks=chunks, notes=notes, closest=closest, as_model=as_model,
		unexpected=sum(reader.unexpected.values()))


def decode_capture(paths):
	"""Records of one capture from its pages. Returns (records, problems, pages): records are dicts in order."""
	pages, problems = [], []
	for path in paths:
		try:
			decoded = decode_page(Page(path))
		except OSError as error:
			decoded = f"can't be read: {error}"
		if isinstance(decoded, str):
			problems.append(f"{os.path.basename(path)}: {decoded}")
		else:
			pages.append(decoded)
	if not pages:
		return [], problems, []
	captures = {}
	for page in pages:
		captures.setdefault(page["id"], []).append(os.path.basename(page["path"]))
	if len(captures) > 1:
		listed = "; ".join(f"{capture} ({', '.join(files)})" for capture, files in captures.items())
		return [], problems + [f"the screenshots belong to {len(captures)} captures, give the pages of one: {listed}"], []
	pages = sorted(pages, key=lambda p: p["page"])
	present = {p["page"] for p in pages}
	for number in range(1, pages[0]["pages"] + 1):
		if number not in present:
			problems.append(f"page {number} of {pages[0]['pages']} is missing")
	records, expected = [], 1
	for page in pages:
		name = os.path.basename(page["path"])
		problems += [f"{name}: {note}" for note in page["notes"]]
		if page["unexpected"]:
			problems.append(f"{name}: {page['unexpected']:,} pixels have a colour the calibration doesn't have (read as the nearest)")
		found = {chunk["number"]: chunk for chunk in page["chunks"] if chunk["number"] is not None}
		unreadable = sum(1 for chunk in page["chunks"] if chunk["number"] is None)
		if unreadable:
			problems.append(f"{name}: {unreadable} chunks can't be read at all")
		for number in range(page["first_chunk"], page["first_chunk"] + page["chunk_count"]):
			chunk = found.get(number)
			if not chunk:
				problems.append(f"{name}: chunk {number} is missing")
				continue
			if not chunk["complete"]:
				problems.append(f"{name}: chunk {number} is cut off or damaged ({len(chunk['records'])} of {chunk['declared']} records read)")
			if chunk["first"] != expected:
				problems.append(f"{name}: records {expected} to {chunk['first'] - 1} are missing")
			for offset, fields in enumerate(chunk["records"]):
				values = [typed(field) for field in fields]
				records.append({"capture": page["id"], "label": page["label"], "record": chunk["first"] + offset,
					"values": [value for value, _ in values], "secret": [secret for _, secret in values]})
			expected = chunk["first"] + chunk["declared"]
	return records, problems, pages


# what decode_page says of a screenshot that isn't a capture page at all; anything else is a damaged one
NOT_A_CAPTURE = ("too small to be a capture page", "no capture marker in the top right corner")


def newest_capture():
	"""(files of the newest capture in the screenshots folder, problems): screenshots newer than it that can't be read
	or look like damaged capture pages are problems, since they may belong to a newer capture."""
	files = sorted(glob.glob(os.path.join(SCREENSHOTS, "*.png")), key=os.path.getmtime)[-40:]
	found, problems = [], []
	for path in reversed(files):
		try:
			decoded = decode_page(Page(path))
		except OSError as error:
			decoded = f"can't be read: {error}"
		if isinstance(decoded, str):
			if found:
				break
			if decoded not in NOT_A_CAPTURE:
				problems.append(f"{os.path.basename(path)} is newer than the capture decoded and {decoded}")
			continue
		if found and decoded["id"] != found[0][1]:
			break
		found.append((path, decoded["id"]))
	return [path for path, _ in reversed(found)], problems


# --- the test capture (tests/cases.py, Test.lua) ---

def test_cases():
	sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
	import cases
	return cases


def same_value(expected, got, secret):
	"""(equal, how): numbers compare by value; a secret number may come back with 14 significant digits only."""
	if isinstance(expected, bool) or isinstance(got, bool):
		return type(expected) is type(got) and expected == got, "exact"
	if isinstance(expected, (int, float)) and isinstance(got, (int, float)):
		if expected == got:
			return True, "exact"
		if secret and float("%.14g" % expected) == got:
			return True, "14 digits"
		return False, ""
	return type(expected) is type(got) and expected == got, "exact"


def test(paths):
	records, problems, pages = decode_capture(paths)
	for page in pages:
		print(f"{os.path.basename(page['path'])}: page {page['page']} of {page['pages']}, capture {page['id']} ({page['label']}); {page['layout'].describe()}")
		chunks = [chunk for chunk in page["chunks"] if chunk["number"] is not None]
		print(f"  calibration: closest two colours {page['closest']} apart, {page['as_model']} of {1 << len(LAYERS)} as the blending model predicts; "
			f"{page['unexpected']} pixels off the calibration")
		print(f"  chunks: {len(chunks)} of {page['chunk_count']}, {sum(chunk['characters'] for chunk in chunks):,} characters, "
			f"{sum(chunk['bad'] for chunk in chunks)} glyphs with wrong parity, {max((chunk['lines'] for chunk in chunks), default=0)} of "
			f"{page['layout'].chunk_lines} lines used at most")
	cases = test_cases()
	events = max(0, len(records) - 2 * len(cases.CASES))
	expected = cases.records(events)
	failed, short_numbers, wrong = {}, 0, []
	for record, (values, flags, _) in zip(records, expected):
		label = values[0] if record["record"] <= 2 * len(cases.CASES) else f"event {cases.EVENT_KINDS[(record['record'] - 2 * len(cases.CASES)) % 4]}"
		ok = len(values) == len(record["values"]) and flags == record["secret"]
		for value, got, secret in zip(values, record["values"], flags):
			equal, how = same_value(value, got, secret)
			ok = ok and equal
			short_numbers += how == "14 digits"
		if not ok:
			failed[label] = failed.get(label, 0) + 1
			if len(wrong) < 6:
				wrong.append((record, values, flags))
	exact = len(records) - sum(failed.values())
	print(f"records: {len(records):,} read ({2 * len(cases.CASES)} cases, {events:,} events), {exact:,} as the test made them")
	if short_numbers:
		print(f"  {short_numbers} secret numbers came back with 14 significant digits only (the client ignores %.17g for secrets)")
	for label, count in sorted(failed.items()):
		print(f"  FAILED: {label}" + (f" ({count}x)" if count > 1 else ""))
	for record, values, flags in wrong:
		print(f"    record {record['record']}: expected {values!r} secret {flags}"[:240])
		print(f"      got {record['values']!r} secret {record['secret']}"[:240])
	if len(records) < len(expected) or len(records) < 2 * len(cases.CASES):
		problems.append(f"only {len(records)} records read")
	for problem in problems:
		print("PROBLEM: " + problem)
	return 0 if records and not failed and not problems else 1


# --- simulation ---

ALNUM = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"


def escape(text):
	return "".join(ch if ch in ALNUM or ch in "-." else f"&#{ord(ch)};" for ch in text)


def number_text(value):
	"""A public number as the library writes it: 14 significant digits, 17 if 14 don't give it back."""
	text = "%.14g" % value
	return text if float(text) == value else "%.17g" % value


def drawn(value, secret):
	if value is None:
		return "z"
	if isinstance(value, bool):
		return ("B" if secret else "b") + ("true" if value else "false")
	if isinstance(value, (int, float)):
		return ("N" if secret else "n") + escape("%.17g" % value if secret else number_text(value))
	return ("S" if secret else "s") + escape(value)


def record_size(values, secret, bounds):
	size = 2 * len(values)
	for value, is_secret, bound in zip(values, secret, bounds):
		if value is None:
			continue
		if isinstance(value, bool):
			size += SECRET_BOOLEAN_MAX
		elif isinstance(value, (int, float)):
			size += SECRET_NUMBER_MAX if is_secret else len(escape(number_text(value)))
		else:
			size += bound if is_secret and bound is not None else len(escape(value))
	return size


def chunk_texts(records, chunk_max):
	chunks, first, used = [], 1, 0

	def flush(last):
		rows = "".join("/".join(drawn(value, secret) for value, secret in zip(records[n - 1][0], records[n - 1][1])) + ";" for n in range(first, last + 1))
		chunks.append(f"@{len(chunks) + 1}/{last - first + 1}/{first};" + rows)
	for number, (values, secret, bounds) in enumerate(records, 1):
		size = record_size(values, secret, bounds)
		if used > 0 and used + size > chunk_max - CHUNK_HEADER_MAX:
			flush(number - 1)
			first, used = number, 0
		used += size
	if used > 0:
		flush(len(records))
	return chunks


def wrap(text, width):
	"""As the client does: break after the last "-", ";" or "/" that fits, anywhere if there is none."""
	lines = []
	while len(text) > width:
		cut = max(text.rfind(ch, 0, width) for ch in BREAK_AFTER) + 1
		if cut <= 0:
			cut = width
		lines.append(text[:cut])
		text = text[cut:]
	lines.append(text)
	return lines


class Canvas:
	WHITE = ((255, 255, 255, 255),)

	def __init__(self, layout):
		self.size = (layout.w, layout.h)
		self.bits = [array("H", [0]) * layout.w for _ in range(layout.h)]
		self.sets = {}  # row -> the layers drawn there
		self.noise = []

	def text(self, x, y, lines, layers=WHITE, layer=0):
		for n, line in enumerate(lines):
			for row in (y + n * LINE, y + n * LINE + 1):
				assert self.sets.setdefault(row, layers) is layers
			for i, ch in enumerate(line):
				pattern = glyph(ord(ch))
				for k in range(8):
					if pattern >> k & 1:
						self.bits[y + n * LINE + k // 4][x + i * PITCH + k % 4] |= 1 << layer

	def save(self, path):
		image = Image.new("RGB", self.size, (0, 0, 0))
		px = image.load()
		colors = {}
		for y, layers in self.sets.items():
			table = colors.setdefault(id(layers), model_colors(layers))
			for x, subset in enumerate(self.bits[y]):
				if subset:
					px[x, y] = table[subset]
		for x, y, color in self.noise:
			px[x, y] = color
		image.save(path)


def render(directory, size, events, reserved, capture_id="sim1", records=None, label="test"):
	"""The pages of the test capture with `events` events, with `reserved` pixels of stand-in for a caller's header.
	records: other records instead, as (values, secret flags, bounds) (see tests/cases.py)."""
	layout = Layout(size[0], size[1], reserved)
	os.makedirs(directory, exist_ok=True)
	chunks = chunk_texts(records if records is not None else test_cases().records(events), layout.chunk_max)
	page_count = max(1, -(-len(chunks) // layout.page_chunks))
	for page in range(1, page_count + 1):
		canvas = Canvas(layout)
		shown = chunks[(page - 1) * layout.page_chunks:page * layout.page_chunks]
		canvas.text(layout.marker_x, HEADER_Y, [f"LEXT{reserved:04d}"])
		canvas.text(MARGIN_X, layout.header_y, [f"LEX1/{capture_id}/{page}/{page_count}/{(page - 1) * layout.page_chunks + 1}/{len(shown)}/{len(LAYERS)}/"
			f"{layout.w}x{layout.h}/{escape(label)};"])
		# ordinary text is anti-aliased: grey and white pixels anywhere in the band, short of the marker
		for y in range(HEADER_Y, reserved - 2):
			for x in range(MARGIN_X, layout.marker_x - 16):
				shade = (x * 7 + y * 13) % 5
				if shade < 2:
					canvas.noise.append((x, y, (255, 255, 255) if shade == 0 else (130, 130, 130)))
		for layer in range(len(LAYERS)):
			canvas.text(MARGIN_X, layout.calibration_y, calibration_lines(layer + 1, layout), LAYERS, layer)
		for index, chunk in enumerate(shown):
			canvas.text(MARGIN_X, layout.top + index % layout.slots * layout.chunk_lines * LINE, wrap(chunk, layout.line_chars)[:layout.chunk_lines],
				LAYERS, index // layout.slots)
		canvas.save(os.path.join(directory, f"{capture_id}-page{page}.png" if records is not None else f"page{page}.png"))
	print(f"wrote {page_count} pages to {directory}; {layout.describe()}; {len(chunks)} chunks")


def main(argv):
	if argv[:1] == ["--render"]:
		size = tuple(int(n) for n in argv[2].split("x")) if len(argv) > 2 else (1920, 1080)
		render(argv[1], size, int(argv[3]) if len(argv) > 3 else 500, int(argv[4]) if len(argv) > 4 else 0,
			argv[5] if len(argv) > 5 else "sim1")
		return 0
	testing = argv[:1] == ["--test"]
	partial = "--partial" in argv
	paths = [arg for arg in argv[1 if testing else 0:] if arg != "--partial"]
	found = []
	if not paths:
		paths, found = newest_capture()
		if not paths:
			print("no capture among the newest screenshots", file=sys.stderr)
			return 1
	if testing:
		return test(paths)
	records, problems, _ = decode_capture(paths)
	problems = found + problems
	if partial or not problems:
		for record in records:
			print(json.dumps(record, ensure_ascii=False))
	for problem in problems:
		print(problem, file=sys.stderr)
	return 1 if problems else 0


if __name__ == "__main__":
	sys.exit(main(sys.argv[1:]))
