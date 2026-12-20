-- LibExfiltrator: gets values out of the game as screenshots, secret values included.
--
-- The font renderer maps characters to glyphs, so text can be drawn, and read back from a screenshot outside the
-- game (tools/decode.py), without Lua ever reading it.
--
--   local lib = LibStub("LibExfiltrator")
--   local capture = lib:New("label", {                 -- everything in the table is optional
--       header = "plain text" or function() return "plain text" end,   -- shown at the top of every screenshot
--       headerFontSize = 14,                           -- in pixels
--       settings = {{label = "...", tooltip = "...", get = function() return true end, set = function(on) end}},
--       onExport = function(ok, pages, problem) end,   -- after every export of this capture
--   })
--   local number = capture:Add(GetTime(), "cast", UnitGUID(unit), spellID)   -- strings, numbers, booleans, nil; secret or not
--   capture:Replace(number, GetTime(), "updated")      -- replace an existing record without changing its number
--   capture:Add(lib.Max(name, 40))                     -- a secret string that takes at most 40 characters when drawn
--   capture:Write(function(ok, pages, problem) end)    -- export as screenshots for the decoder
--   capture:Write(callback, {plain = true, fontSize = 12, singleLine = true, columns = 1})
--                                                      -- as plain text for people to read (the decoder can't): wrapped
--                                                         and complete, or with singleLine one row per record, cut off
--                                                         with "..." where it doesn't fit; columns per page
--   capture:Pages(options)                             -- screenshots a Write with these options takes
--   capture:Preview({atEnd = true, width = 900, rows = 22, uiEscapes = true, plainText = {singleLine = true}})
--                                                      -- a window with the records as text and an export button;
--                                                         uiEscapes: colours and textures in public strings show;
--                                                         plainText: the options its plain-text export uses.
--                                                         Records added while it is open appear in it.
--   capture:PreviewShown()  capture:HidePreview()  capture:Count()  capture:Clear()
--
-- Records live in memory only. An export covers the screen for one frame per screenshot.
--
-- Format "LEX1" (measured on 1.60.1; the decoder mirrors all of it):
--   Glyph: 4x2 cells of one pixel, 7 data bits (least significant first) and an odd parity bit, so no glyph is empty.
--     At font size 2 lines are 2 px apart; the font's kerning puts characters 4 px apart.
--   Layers: LAYERS texts share the same pixels, each on its own frame level with its own colour and opacity. Where a
--     text has ink the pixel becomes colour * opacity + below * (1 - opacity). The set was searched so that every
--     combination of texts with ink at a pixel gives its own colour, at least 4 of 255 apart.
--   Text: a font string draws at most 8,190 glyphs. It wraps after "-", ";", "/" and at spaces, and doesn't draw the
--     spaces there. So every value is escaped: all characters but letters, digits, "-" and "." become
--     "&#<code point>;" (secret ones by C_Intl.Transliterate, which works on secrets).
--   How long a secret is and how many lines it takes is secret. Records go into chunks by the most characters they
--     can take, and every chunk gets a box sized for lines that fall WRAP_RESERVE characters short. A chunk that
--     doesn't fit its box is cut off, which the decoder reports.
--   Page, from the top (the page fills the window; the layout follows from its size):
--     the caller's header in an ordinary font, if any, and in the top right corner "LEXT<pixels>": how many pixels
--       from the top the decoder has to skip for it
--     a line "LEX1/<capture id>/<page>/<pages>/<first chunk>/<chunks>/<layers>/<width>x<height>/<label>;"
--     calibration: character i of layer n is "*" if bit n of i is set, else "U"; the two glyphs are each other's
--       inverse, so every combination of layers is drawn 8 times at known places
--     boxes down to the bottom, one chunk per layer in each, filled layer by layer
--   Chunk: "@<number>/<records>/<first record>;" and its records, each ending in ";", values separated by "/".
--   Value: a type letter (s string, n number, b boolean, z nil; a capital letter if the value was secret) and its text.
--     Public numbers are written with as few of 14 to 17 significant digits as give the same number back, secret ones
--     with 17 (the shorter form can't be tested on a secret; 1.60.1 honours the precision for secret numbers), or as
--     tostring writes them (14) if the client refuses.
--   Screenshot: the picture is the frame Screenshot() is called in. The page is shown in that frame and hidden in the
--     next. The file is named by the second and written later; two finished in the same second corrupt each other,
--     so the next screenshot waits for the event and for the next second.
local MAJOR, MINOR = "LibExfiltrator", 4
local lib = LibStub:NewLibrary(MAJOR, MINOR)
if not lib then return end

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max
local issecretvalue = issecretvalue or function() return false end

local PREFIX = "|cff69ccf0LibExfiltrator:|r "
local FONT_SIZE, PITCH, LINE = 2, 4, 2
local MARGIN_X, HEADER_Y, BOTTOM = 8, 4, 4
local LINE_CHARS_MIN = 150 -- a window narrower than 616 px is refused
local GLYPH_BUDGET = 8150 -- characters a chunk may have at most
local WRAP_RESERVE = 55 -- characters a line may fall short because the text has no place to wrap
local CHUNK_HEADER_MAX = 24
local RECORD_MAX = 7000 -- drawn characters of one record at most
local MARKER_CHARS = 8 -- "LEXT0000"
local BIAS = 0.25 -- text anchored at whole pixels lands a pixel lower in some rows
local CALIBRATION_ON, CALIBRATION_OFF = "*", "U"
local SECRET_NUMBER_MAX, SECRET_BOOLEAN_MAX, SECRET_STRING_MAX = 32, 5, 128
-- {red, green, blue, opacity} of each layer from the lowest up, 0..255
local LAYERS = {
	{193, 238, 252, 255},
	{213, 252, 0, 145},
	{64, 0, 255, 184},
	{251, 247, 250, 96},
	{240, 128, 0, 97},
	{0, 255, 128, 38},
	{255, 49, 40, 34},
	{72, 255, 39, 57},
	{48, 255, 64, 110},
}

-- The font is next to this file, wherever the library is embedded
local function ownFolder()
	local stack = debugstack and debugstack(1, 1, 0) or ""
	return stack:match("(Interface[/\\]AddOns[/\\].-)LibExfiltrator%.lua") or "Interface\\AddOns\\LibExfiltrator\\"
end
lib.fontFile = ownFolder() .. "LibExfiltrator.ttf"
-- Plain text is monospace: Fira Code (SIL Open Font License, FiraCode-LICENSE.txt). The client applies no OpenType
-- shaping, so its ligatures stay off.
lib.monoFile = ownFolder() .. "FiraCode-Regular.ttf"

-- Frames of an older version of the library stay around; make sure they are out of the way
if lib.ui then
	if lib.ui.root then lib.ui.root:Hide() end
	if lib.ui.driver then lib.ui.driver:SetScript("OnUpdate", nil) lib.ui.driver:UnregisterAllEvents() end
	if lib.ui.preview then lib.ui.preview:Hide() end
end
local ui = {pages = {}}
lib.ui = ui
lib.queue = {}
lib.running = nil

---------------------------------------------------------------------------
-- Escaping
---------------------------------------------------------------------------
-- Transforms for secrets, tried in this order; what a public string is expected to become tells whether the client
-- takes one. All keep letters and digits; the first also "-" and ".", the second "-".
local ESCAPES = {
	{id = "[^a-zA-Z0-9.\\-] Any-Hex/XML10", sample = "a-b.c d", result = "a-b.c&#32;d", hyphen = true, dot = true},
	{id = "[^a-zA-Z0-9\\-] Any-Hex/XML10", sample = "a-b.c d", result = "a-b&#46;c&#32;d", hyphen = true},
	{id = "[^a-zA-Z0-9] Any-Hex/XML10", sample = "a-b.c d", result = "a&#45;b&#46;c&#32;d"},
}
local secretEscape -- the entry of ESCAPES in use, false if none works

local function findSecretEscape()
	if secretEscape == nil then
		secretEscape = false
		if C_Intl and C_Intl.Transliterate then
			for _, escape in ipairs(ESCAPES) do
				local ok, result = pcall(C_Intl.Transliterate, escape.sample, escape.id)
				if ok and result == escape.result then
					secretEscape = escape
					break
				end
			end
		end
	end
	return secretEscape
end

local function codePoints(run)
	local out, i, length = {}, 1, #run
	while i <= length do
		local b = run:byte(i)
		local size = b >= 0xF0 and b <= 0xF4 and 4 or b >= 0xE0 and b < 0xF0 and 3 or b >= 0xC2 and b < 0xE0 and 2 or 1
		local code = size == 1 and b or size == 2 and b % 0x20 or size == 3 and b % 0x10 or b % 0x08
		for k = 1, size - 1 do
			local c = run:byte(i + k)
			if not c or c < 0x80 or c > 0xBF then
				size, code = 1, b -- not UTF-8: the byte as it is
				break
			end
			code = code * 0x40 + c % 0x40
		end
		out[#out + 1] = "&#" .. code .. ";"
		i = i + size
	end
	return table.concat(out)
end

-- A public string as it is drawn
local function escapePublic(text)
	return (text:gsub("[^%w%.%-]+", codePoints))
end

-- A public number as text that reads back as the same number
local function numberText(value)
	local text = ("%.14g"):format(value)
	if tonumber(text) ~= value then
		text = ("%.17g"):format(value)
	end
	return text
end

-- Plain text in single-line mode doesn't wrap, so spaces and punctuation can stay: only characters beyond printable
-- ASCII, and "|", are escaped. Tried in this order, like ESCAPES.
local LINE_ESCAPES = {
	{id = "[^\\u0020-\\u007B\\u007D\\u007E] Any-Hex/XML10", sample = "a b-c.|d\195\169", result = "a b-c.&#124;d&#233;"},
	{id = "[^\\ -\\{\\}\\~] Any-Hex/XML10", sample = "a b-c.|d\195\169", result = "a b-c.&#124;d&#233;"},
}
local lineEscape -- the entry of LINE_ESCAPES in use, false if none works

local function findLineEscape()
	if lineEscape == nil then
		lineEscape = false
		if C_Intl and C_Intl.Transliterate then
			for _, escape in ipairs(LINE_ESCAPES) do
				local ok, result = pcall(C_Intl.Transliterate, escape.sample, escape.id)
				if ok and result == escape.result then
					lineEscape = escape
					break
				end
			end
		end
	end
	return lineEscape
end

local function escapeLine(text)
	return (text:gsub("[^\032-\123\125\126]+", codePoints))
end

-- A public string with escape(), but its colour codes (|cAARRGGBB, |r) kept, so that they show
local function keepColors(text, escape)
	local out, i, length = {}, 1, #text
	while i <= length do
		local code = text:match("^|c%x%x%x%x%x%x%x%x", i) or text:match("^|r", i)
		if code then
			out[#out + 1] = code
			i = i + #code
		else
			local bar = text:find("|", i + 1, true)
			local stop = bar and bar - 1 or length
			out[#out + 1] = escape(text:sub(i, stop))
			i = stop + 1
		end
	end
	return table.concat(out)
end

-- A secret value as it is drawn: a secret string
local function escapeSecret(value, singleLine)
	if type(value) == "number" then
		local ok, text = pcall(string.format, "%.17g", value)
		value = ok and text or tostring(value)
	end
	local id = singleLine and findLineEscape() and lineEscape.id or secretEscape.id
	local text = C_Intl.Transliterate(tostring(value), id)
	-- nil is what an empty string may give; a secret can't be compared, and isn't nil
	if not issecretvalue(text) and text == nil then
		return ""
	end
	return text
end

---How many characters a public string takes when it is drawn as a secret: the number to give lib.Max for a secret of
---that shape.
function lib.DrawnLength(text)
	local escape = findSecretEscape()
	local length = #escapePublic(text)
	if not (escape and escape.dot) then
		length = length + 4 * select(2, text:gsub("%.", ""))
	end
	if not (escape and escape.hyphen) then
		length = length + 4 * select(2, text:gsub("%-", ""))
	end
	return length
end

---------------------------------------------------------------------------
-- Captures
---------------------------------------------------------------------------
local Capture = {}
Capture.__index = Capture

local MAX_MARK = {}

---Says that a secret string takes at most `characters` characters when drawn (letters, digits, "-" and "." take one,
---anything else up to nine). Without it a secret string counts as 128.
function lib.Max(value, characters)
	return {[MAX_MARK] = true, value = value, max = characters}
end

---@param label string? a word for the page header and the decoder's output
---@param options table? header, headerFontSize, settings, onExport (see the top of the file)
function lib:New(label, options)
	options = options or {}
	local capture = setmetatable({
		label = tostring(label or "capture"):sub(1, 40),
		records = {},
		header = options.header,
		headerFontSize = options.headerFontSize or 14,
		settings = {},
		onExport = options.onExport,
		secrets = 0,
	}, Capture)
	for _, setting in ipairs(options.settings or {}) do
		capture:AddSetting(setting)
	end
	return capture
end

local function makeRecord(...)
	local count = select("#", ...)
	if count == 0 then
		error("LibExfiltrator: a record needs at least one value", 3)
	end
	local values, tags, size, secrets = {}, {}, 0, 0
	for i = 1, count do
		local value = select(i, ...)
		local bound
		if type(value) == "table" and not issecretvalue(value) and value[MAX_MARK] then
			value, bound = value.value, value.max
		end
		local kind, secret = type(value), issecretvalue(value)
		if kind == "string" then
			tags[i] = secret and "S" or "s"
			size = size + (secret and (bound or SECRET_STRING_MAX) or #escapePublic(value))
		elseif kind == "number" then
			tags[i] = secret and "N" or "n"
			size = size + (secret and SECRET_NUMBER_MAX or #escapePublic(numberText(value)))
		elseif kind == "boolean" then
			tags[i] = secret and "B" or "b"
			size = size + SECRET_BOOLEAN_MAX
		elseif kind == "nil" then
			tags[i] = "z"
		else
			error(("LibExfiltrator: value %d is a %s; records take strings, numbers, booleans and nil"):format(i, kind), 3)
		end
		if secret then
			secrets = secrets + 1
		end
		values[i] = value
	end
	-- with a type letter and a separator per value
	size = size + 2 * count
	if size > RECORD_MAX then
		return nil, ("a record of up to %d characters is too long (%d at most)"):format(size, RECORD_MAX)
	end
	return {values = values, tags = tags, count = count, size = size, secrets = secrets}
end

---Appends a record: any number of strings, numbers, booleans and nils, secret or not. Returns its number, or nil and
---the problem if it is too long to export (values of other types are an error).
function Capture:Add(...)
	local record, problem = makeRecord(...)
	if not record then return nil, problem end
	local records = self.records
	records[#records + 1] = record
	self.secrets = self.secrets + record.secrets
	if ui.scheduleRefresh then
		ui.scheduleRefresh(self)
	end
	return #records
end

local function chunkAt(chunks, number)
	local low, high = 1, #chunks
	while low < high do
		local mid = floor((low + high) / 2)
		if chunks[mid].last < number then low = mid + 1 else high = mid end
	end
	return low
end

local function updatePageCache(cache, records, number, size, oldSize)
	if not cache or size == oldSize or number > cache.count then return end
	if not cache.dirty then
		local chunks = cache.chunks
		local low = chunkAt(chunks, number)
		local chunk, previous, nextChunk = chunks[low], chunks[low - 1], chunks[low + 1]
		local used, limit = chunk.used + size - oldSize, cache.chunkMax - CHUNK_HEADER_MAX
		local overflow = used > limit and chunk.first ~= chunk.last
		local joinsPrevious = previous and number == chunk.first and previous.used + size <= limit
		local joinsNext = nextChunk and used + records[nextChunk.first].size <= limit
		if not overflow and not joinsPrevious and not joinsNext then
			chunk.used = used
			return
		end
	end
	local first = max(1, number - 1)
	cache.dirty = min(cache.dirty or first, first)
end

---Replaces an existing record, retaining its number. On an oversized record, leaves the original intact.
function Capture:Replace(number, ...)
	if issecretvalue(number) or type(number) ~= "number" or number < 1 or number % 1 ~= 0 or number > #self.records then
		error("LibExfiltrator: record number must be an existing public integer", 2)
	end
	local record, problem = makeRecord(...)
	if not record then return nil, problem end
	local old = self.records[number]
	self.records[number] = record
	self.secrets = self.secrets - old.secrets + record.secrets
	updatePageCache(self.pageCache, self.records, number, record.size, old.size)
	if ui.scheduleRefresh then
		ui.scheduleRefresh(self, record.size == old.size and record.secrets == old.secrets
			and type(self.header) ~= "function" and #self.settings == 0)
	end
	return number
end

function Capture:Count()
	return #self.records
end

function Capture:Clear()
	self.records = {}
	self.secrets = 0
	self.pageCache = nil
	if ui.preview and ui.preview.capture == self and ui.refreshPreview then
		ui.refreshPreview()
	end
end

---@param text (string|fun():string)? plain text for the top of every screenshot
---@param fontSize number? in pixels
function Capture:SetHeader(text, fontSize)
	self.header = text
	self.headerFontSize = fontSize or self.headerFontSize
end

---A control for the preview window, all with an optional tooltip:
---  checkbox (bottom left):   {label = string, get = function: boolean, set = function(on)}
---  choice (row at the top):  {kind = "choice", values = {{value = any, text = string}, ...} or a function returning
---                             them, get = function: value, set = function(value), label = string?}; shows the current
---                             value's text, or label if get's value isn't one of the values
---  button (row at the top):  {kind = "button", label = string or function: string, onClick = function,
---                             enabled = function: boolean?}
---After a control was used the preview is drawn again, so a caller can change the capture's records from it.
function Capture:AddSetting(setting)
	local kind = type(setting) == "table" and (setting.kind or "check")
	local valid = kind == "check" and type(setting.get) == "function" and type(setting.set) == "function"
		or kind == "choice" and type(setting.get) == "function" and type(setting.set) == "function" and setting.values ~= nil
		or kind == "button" and (type(setting.label) == "string" or type(setting.label) == "function") and type(setting.onClick) == "function"
	if not valid then
		error("LibExfiltrator: a setting is a checkbox (label, get, set), a choice (kind, values, get, set) or a button (kind, label, onClick)", 2)
	end
	self.settings[#self.settings + 1] = setting
	if ui.preview and ui.preview.capture == self and ui.refreshPreview then
		ui.refreshPreview()
	end
end

local function headerText(capture)
	local text = capture.header
	if type(text) == "function" then
		local ok, result = pcall(text)
		text = ok and result or nil
	end
	if type(text) ~= "string" or issecretvalue(text) or text == "" then
		return nil
	end
	-- for people, not for the decoder: drawn as it is, in the game's standard font, whatever that font can show
	return text
end

---------------------------------------------------------------------------
-- Pages
---------------------------------------------------------------------------
-- Where things are on a page for a window of w x h pixels with `reserved` pixels at the top for the caller's header
local function layoutFor(w, h, reserved)
	local lineChars = floor((w - 2 * MARGIN_X) / PITCH)
	if lineChars < LINE_CHARS_MIN then return end
	local chunkLines = max(1, floor(GLYPH_BUDGET / (lineChars - WRAP_RESERVE)))
	local calibrationChars = lineChars - 6
	local calibrationLines = ceil(2 ^ #LAYERS / calibrationChars)
	local headerY = reserved + HEADER_Y
	local calibrationY = headerY + LINE
	local top = calibrationY + calibrationLines * LINE
	local slots = floor((h - top - BOTTOM) / (chunkLines * LINE))
	if slots < 1 then return end
	return {
		w = w, h = h, reserved = reserved, key = w .. "x" .. h .. "+" .. reserved,
		lineChars = lineChars, width = lineChars * PITCH,
		markerX = MARGIN_X + (lineChars - MARKER_CHARS) * PITCH,
		headerY = headerY, calibrationY = calibrationY, calibrationChars = calibrationChars, calibrationLines = calibrationLines,
		top = top, slots = slots, chunkLines = chunkLines,
		chunkMax = min(GLYPH_BUDGET, chunkLines * (lineChars - WRAP_RESERVE)),
		pageChunks = slots * #LAYERS,
	}
end

local function denseFont()
	if not ui.font then
		ui.font = CreateFont("LibExfiltratorFont" .. MINOR)
	end
	ui.font:SetFont(lib.fontFile, FONT_SIZE, "")
	return ui.font
end

-- width: a box that wide with word wrap, for text of several lines (without word wrap only the first line is drawn).
-- The second result is false if the font did not load (only a font string's SetFont reports that).
local function denseText(parent, x, y, width)
	local font = denseFont()
	local text = parent:CreateFontString(nil, "ARTWORK")
	text:SetFontObject(font)
	local file, height, flags = font:GetFont()
	local ok = file and text:SetFont(file, height, flags) or false
	text:SetTextColor(1, 1, 1)
	text:SetJustifyH("LEFT")
	text:SetJustifyV("TOP")
	text:SetWordWrap(width ~= nil)
	if width then
		text:SetWidth(width)
	end
	text:SetSpacing(0)
	text:SetPoint("TOPLEFT", parent, "TOPLEFT", x + BIAS, -y + BIAS)
	return text, ok
end

local function buildRoot()
	-- No parent: UI scale doesn't apply. The screen is 768 units high at scale 1; the scale set before every export
	-- makes one unit one pixel.
	local root = CreateFrame("Frame")
	root:SetFrameStrata("TOOLTIP")
	root:SetFrameLevel(100) -- well below the highest level, 10,000: the layers of a page need levels of their own
	root:SetAllPoints()
	local background = root:CreateTexture(nil, "BACKGROUND")
	background:SetAllPoints()
	background:SetColorTexture(0, 0, 0, 1)
	root:Hide()
	ui.root = root
	-- for measuring the caller's header
	ui.measure = root:CreateFontString(nil, "ARTWORK")
	ui.measure:SetJustifyH("LEFT")
	ui.measure:Hide()
end

local function setHumanFont(text, size, flags)
	local file = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
	if not text:SetFont(file, size, flags or "") then
		text:SetFontObject(GameFontHighlight)
	end
end

local function humanWidth(layout)
	return layout.markerX - MARGIN_X - 16
end

-- Pixels to reserve at the top for the caller's header: its height and some air, an even number
local function reservedFor(capture, w, h)
	local text = headerText(capture)
	if not text then return 0 end
	local plain = layoutFor(w, h, 0)
	if not plain then return 0 end
	setHumanFont(ui.measure, capture.headerFontSize)
	ui.measure:SetWidth(humanWidth(plain))
	ui.measure:SetWordWrap(true)
	ui.measure:SetText(text)
	local height = min(ceil(ui.measure:GetStringHeight()), floor(h / 3))
	ui.measure:SetText("")
	return ceil((height + 8) / 2) * 2
end

local function calibrationText(level, layout)
	local out, bit = {}, 2 ^ (level - 1)
	for i = 0, 2 ^ #LAYERS - 1 do
		if i > 0 and i % layout.calibrationChars == 0 then
			out[#out + 1] = "\n"
		end
		out[#out + 1] = floor(i / bit) % 2 == 1 and CALIBRATION_ON or CALIBRATION_OFF
	end
	return table.concat(out)
end

local function buildPage(layout)
	local frame = CreateFrame("Frame", nil, ui.root)
	frame:SetAllPoints()
	frame:Hide()
	local page = {frame = frame, layout = layout, chunks = {}}
	local ok
	page.marker, ok = denseText(frame, layout.markerX, HEADER_Y)
	page.marker:SetText(("LEXT%04d"):format(layout.reserved))
	page.header = denseText(frame, MARGIN_X, layout.headerY)
	page.human = frame:CreateFontString(nil, "ARTWORK")
	page.human:SetJustifyH("LEFT")
	page.human:SetJustifyV("TOP")
	page.human:SetWordWrap(true)
	page.human:SetSize(humanWidth(layout), max(1, layout.reserved - HEADER_Y))
	page.human:SetPoint("TOPLEFT", frame, "TOPLEFT", MARGIN_X, -HEADER_Y)
	page.human:SetTextColor(1, 1, 1)
	for level, layer in ipairs(LAYERS) do
		-- one frame per layer: frame levels fix the order the layers are blended in
		local holder = CreateFrame("Frame", nil, frame)
		holder:SetAllPoints()
		holder:SetFrameLevel(frame:GetFrameLevel() + level)
		local function colored(text)
			-- a quarter above the value: the same colour whether the client rounds or cuts off
			local function unit(value)
				return min(1, (value + 0.25) / 255)
			end
			text:SetTextColor(unit(layer[1]), unit(layer[2]), unit(layer[3]), unit(layer[4]))
			return text
		end
		colored(denseText(holder, MARGIN_X, layout.calibrationY, layout.width)):SetText(calibrationText(level, layout))
		for slot = 1, layout.slots do
			local text = colored(denseText(holder, MARGIN_X, layout.top + (slot - 1) * layout.chunkLines * LINE, layout.width))
			text:SetHeight(layout.chunkLines * LINE)
			text:SetNonSpaceWrap(true)
			page.chunks[#page.chunks + 1] = text
		end
	end
	page.ok = ok
	return page
end

local function clearPage(page)
	if page.plain then
		page.human:SetText("")
		page.title:SetText("")
		for _, text in ipairs(page.texts) do
			text:SetText("")
		end
		return
	end
	page.header:SetText("")
	page.human:SetText("")
	for _, text in ipairs(page.chunks) do
		text:SetText("")
	end
end

---------------------------------------------------------------------------
-- Chunks
---------------------------------------------------------------------------
-- Which records go into which chunk, by the records' sizes alone
local function extendChunks(records, chunkMax, plan, first)
	local chunk = plan[#plan]
	local used = chunk and chunk.used or 0
	for number = first, #records do
		local record = records[number]
		local size = record.size
		if used > 0 and used + size > chunkMax - CHUNK_HEADER_MAX then
			chunk, used = nil, 0
		end
		if not chunk then
			chunk = {first = number}
			plan[#plan + 1] = chunk
		end
		used = used + size
		chunk.last, chunk.used = number, used
	end
	return plan
end

local function planChunks(records, chunkMax)
	return extendChunks(records, chunkMax, {}, 1)
end

local function cachedChunks(capture, chunkMax)
	local cache = capture.pageCache
	if not cache or cache.chunkMax ~= chunkMax then
		cache = {chunkMax = chunkMax, chunks = {}, count = 0}
		capture.pageCache = cache
	end
	if cache.dirty then
		local chunks = cache.chunks
		local low = chunkAt(chunks, cache.dirty)
		cache.count = chunks[low].first - 1
		for i = #chunks, low, -1 do chunks[i] = nil end
		cache.dirty = nil
	end
	extendChunks(capture.records, chunkMax, cache.chunks, cache.count + 1)
	cache.count = #capture.records
	return cache.chunks
end

-- One string of the parts, joined pairwise: n log n of copying instead of n squared. table.concat would refuse secrets.
local function joinParts(parts)
	while #parts > 1 do
		local joined = {}
		for i = 1, #parts, 2 do
			joined[#joined + 1] = parts[i + 1] and parts[i] .. parts[i + 1] or parts[i]
		end
		parts = joined
	end
	return parts[1] or ""
end

local function chunkText(records, number, range)
	local parts = {("@%d/%d/%d;"):format(number, range.last - range.first + 1, range.first)}
	for n = range.first, range.last do
		local record = records[n]
		local text = ""
		for i = 1, record.count do
			local value, tag = record.values[i], record.tags[i]
			local drawn
			if tag == "z" then
				drawn = ""
			elseif tag == "s" then
				drawn = escapePublic(value)
			elseif tag == "n" then
				drawn = escapePublic(numberText(value))
			elseif tag == "b" then
				drawn = tostring(value)
			else
				drawn = escapeSecret(value)
			end
			text = text .. tag .. drawn .. (i < record.count and "/" or ";")
		end
		parts[#parts + 1] = text
	end
	return joinParts(parts)
end

---------------------------------------------------------------------------
-- Records as text: for the preview, and as the plain-text export shows them
---------------------------------------------------------------------------
local SECRET_COLOR, NIL_COLOR = "|cffff9933", "|cff808080"
local SEPARATOR = "  \194\183  "

local function secretText(value)
	if type(value) == "number" then
		local ok, text = pcall(string.format, "%.17g", value)
		if ok then return text end
	end
	return tostring(value)
end

-- A record as the preview shows it: the values as they are, secret ones in SECRET_COLOR, nil and empty strings grey.
-- Public strings have "|" doubled, so that it shows instead of starting a colour or texture (that can't be done to a
-- secret), unless uiEscapes: then their colours and textures show.
local function recordText(number, record, uiEscapes)
	local line = number .. "."
	for i = 1, record.count do
		local value, tag = record.values[i], record.tags[i]
		local text
		if tag == "z" then
			text = NIL_COLOR .. "nil|r"
		elseif tag == "s" then
			if value == "" then
				text = NIL_COLOR .. "\"\"|r"
			else
				text = uiEscapes and value or value:gsub("|", "||")
			end
		elseif tag == "n" then
			text = numberText(value)
		elseif tag == "b" then
			text = tostring(value)
		else
			text = SECRET_COLOR .. secretText(value) .. "|r"
		end
		-- concatenated one by one: secrets can be joined with .., not with table.concat
		local separator = i == 1 and " " or NIL_COLOR .. SEPARATOR .. "|r"
		line = line .. separator .. text
	end
	return line
end

-- A record as the plain-text export shows it: every value escaped as the dense format draws it (ASCII only), with
-- " / " between values. Escaped values contain no spaces, so the separator can't be mistaken for part of one.
-- Colours as in the preview: secret values in SECRET_COLOR, nil and empty strings grey, and the colour codes of public
-- strings. Textures and other UI escapes stay escaped, so the pages are easy to OCR. singleLine: escaped as for a row
-- that doesn't wrap (LINE_ESCAPES), else as the dense format draws it.
local function plainRecordText(number, record, singleLine)
	local escape = singleLine and escapeLine or escapePublic
	local line = number .. "."
	for i = 1, record.count do
		local value, tag = record.values[i], record.tags[i]
		local text
		if tag == "z" then
			text = NIL_COLOR .. "nil|r"
		elseif tag == "s" then
			text = value == "" and NIL_COLOR .. "\"\"|r" or keepColors(value, escape)
		elseif tag == "n" then
			text = escape(numberText(value))
		elseif tag == "b" then
			text = tostring(value)
		else
			text = SECRET_COLOR .. escapeSecret(value, singleLine) .. "|r"
		end
		line = line .. (i == 1 and " " or " / ") .. text
	end
	return line
end

---------------------------------------------------------------------------
-- Plain text: the records in a monospace font, for people to read. Not for the decoder: these pages have no marker.
---------------------------------------------------------------------------
local PLAIN_COLUMN_MIN, PLAIN_GAP, PLAIN_SPACING, PLAIN_FONT_SIZE = 600, 24, 2, 12
local PLAIN_SAMPLE = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"

-- Plain-text pages are drawn without anti-aliasing (MONOCHROME), so that they are easy to OCR
local PLAIN_FLAGS = "MONOCHROME"

-- The monospace font, or the game's if it didn't load (the first use of a font in a session can fail)
local function setPlainFont(text, size)
	if not text:SetFont(lib.monoFile, size, PLAIN_FLAGS) then
		setHumanFont(text, size, PLAIN_FLAGS)
	end
end

local function plainLayout(capture, w, h, options)
	local size, measure = options.fontSize or PLAIN_FONT_SIZE, ui.measure
	setPlainFont(measure, size)
	measure:SetWordWrap(false)
	measure:SetText(PLAIN_SAMPLE)
	local charWidth = (measure.GetUnboundedStringWidth and measure:GetUnboundedStringWidth() or measure:GetStringWidth()) / #PLAIN_SAMPLE
	measure:SetText("Ag")
	local lineHeight = ceil(measure:GetStringHeight())
	local columns = options.columns or max(1, floor((w - 2 * MARGIN_X + PLAIN_GAP) / (PLAIN_COLUMN_MIN + PLAIN_GAP)))
	local columnWidth = floor((w - 2 * MARGIN_X - (columns - 1) * PLAIN_GAP) / columns)
	local top = HEADER_Y
	local human = headerText(capture)
	if human then
		setHumanFont(measure, capture.headerFontSize, PLAIN_FLAGS)
		measure:SetWordWrap(true)
		measure:SetWidth(w - 2 * MARGIN_X)
		measure:SetText(human)
		top = top + min(ceil(measure:GetStringHeight()), floor(h / 3)) + 4
		setPlainFont(measure, size)
	end
	local titleY = top
	top = top + lineHeight + 6
	local available = h - top - BOTTOM
	return {size = size, charWidth = charWidth, lineHeight = lineHeight, columns = columns, columnWidth = columnWidth,
		top = top, titleY = titleY, available = available, human = human}
end

-- Where every record goes, page by page: {{n = record, x, y, h}, ...}. Public records are measured; a record with
-- secrets gets as many lines as its most characters could take, so a secret that is longer than its bound is cut off.
-- options: Write's (fontSize, singleLine, columns)
local function planPlain(capture, w, h, options)
	local geometry = plainLayout(capture, w, h, options)
	local size, charWidth, lineHeight = geometry.size, geometry.charWidth, geometry.lineHeight
	local columns, columnWidth, top, available = geometry.columns, geometry.columnWidth, geometry.top, geometry.available
	local measure = ui.measure
	measure:SetWordWrap(true)
	measure:SetWidth(columnWidth)
	local pages, page, column, y = {}, {}, 1, 0
	for n, record in ipairs(capture.records) do
		local height
		local secret = false
		for i = 1, record.count do
			secret = secret or record.tags[i] ~= record.tags[i]:lower() -- capital letters are secret values
		end
		if options.singleLine then
			height = lineHeight
		elseif secret then
			local characters = record.size + 2 * record.count + 8
			height = max(1, ceil(characters * charWidth / columnWidth)) * lineHeight
		else
			-- measured once per font size and column width
			local key = size .. "/" .. columnWidth
			if record.plainKey ~= key then
				measure:SetText(plainRecordText(n, record))
				record.plainKey, record.plainHeight = key, max(lineHeight, ceil(measure:GetStringHeight()))
			end
			height = record.plainHeight
		end
		height = min(height, available)
		if y > 0 and y + height > available then
			column, y = column + 1, 0
			if column > columns then
				pages[#pages + 1] = page
				page, column = {}, 1
			end
		end
		page[#page + 1] = {n = n, x = MARGIN_X + (column - 1) * (columnWidth + PLAIN_GAP), y = top + y, h = height}
		y = y + height + PLAIN_SPACING
	end
	measure:SetText("")
	if #page > 0 or #pages == 0 then
		pages[#pages + 1] = page
	end
	return {pages = pages, w = w, size = size, width = columnWidth, titleY = geometry.titleY, human = geometry.human, singleLine = options.singleLine}
end

local function plainPage()
	local page = ui.plain
	if not page then
		local frame = CreateFrame("Frame", nil, ui.root)
		frame:SetAllPoints()
		frame:Hide()
		page = {frame = frame, plain = true, texts = {}}
		local function text()
			local t = frame:CreateFontString(nil, "ARTWORK")
			t:SetJustifyH("LEFT")
			t:SetJustifyV("TOP")
			t:SetWordWrap(true)
			t:SetTextColor(1, 1, 1)
			return t
		end
		page.newText = text
		page.human = text()
		page.title = text()
		ui.plain = page
	end
	return page
end

local function showPlain(page, capture, plan, index)
	local size = plan.size
	if plan.human then
		setHumanFont(page.human, capture.headerFontSize, PLAIN_FLAGS)
		page.human:SetWidth(plan.w - 2 * MARGIN_X)
		page.human:ClearAllPoints()
		page.human:SetPoint("TOPLEFT", page.frame, "TOPLEFT", MARGIN_X, -HEADER_Y)
		page.human:SetText(plan.human)
	end
	setPlainFont(page.title, size)
	page.title:ClearAllPoints()
	page.title:SetPoint("TOPLEFT", page.frame, "TOPLEFT", MARGIN_X, -plan.titleY)
	page.title:SetText(("%s, page %d of %d, %d records"):format(escapePublic(capture.label), index, #plan.pages, #capture.records))
	local items = plan.pages[index]
	for i, item in ipairs(items) do
		local text = page.texts[i]
		if not text then
			text = page.newText()
			page.texts[i] = text
		end
		setPlainFont(text, size)
		-- a single line ends in "..." where it is cut off
		text:SetWordWrap(not plan.singleLine)
		text:SetSize(plan.width, item.h)
		text:ClearAllPoints()
		text:SetPoint("TOPLEFT", page.frame, "TOPLEFT", item.x, -item.y)
		text:SetText(plainRecordText(item.n, capture.records[item.n], plan.singleLine))
		text:Show()
	end
	for i = #items + 1, #page.texts do
		page.texts[i]:SetText("")
		page.texts[i]:Hide()
	end
	page.frame:Show()
end

---------------------------------------------------------------------------
-- Exporting
---------------------------------------------------------------------------
local lastShotSecond = 0 -- time() when the last screenshot's event came
local captureCounter = 0

local function windowLayout(capture)
	local w, h = GetPhysicalScreenSize()
	if not ui.root then
		buildRoot()
	end
	ui.root:SetScale(768 / h)
	local layout = layoutFor(w, h, reservedFor(capture, w, h))
	return layout, w, h
end

---How many screenshots a Write with these options takes in the window as it is now (nil if the window is too small)
---@param options {plain: boolean?, fontSize: number?, singleLine: boolean?, columns: number?}?
function Capture:Pages(options)
	local layout, w, h = windowLayout(self)
	if options and options.plain then
		if options.singleLine then
			local geometry = plainLayout(self, w, h, options)
			ui.measure:SetText("")
			local height, columns = min(geometry.lineHeight, geometry.available), geometry.columns
			if height > 0 and columns >= 1 and columns % 1 == 0 then
				local rows = floor((geometry.available - height) / (height + PLAIN_SPACING)) + 1
				return max(1, ceil(#self.records / (rows * columns)))
			end
		end
		return #planPlain(self, w, h, options).pages
	end
	if not layout then return nil end
	return max(1, ceil(#cachedChunks(self, layout.chunkMax) / layout.pageChunks))
end

local pump

-- callbacks: the job never started (cancelled in the queue), so there is nothing to undo
local function report(job, ok, problem)
	local pages = ok and job.pageCount or 0
	for _, callback in ipairs({job.callback, job.capture.onExport}) do
		local called, err = pcall(callback, ok, pages, problem)
		if not called then
			print(PREFIX .. "error in an export callback: " .. tostring(err))
		end
	end
end

local function finish(job, ok, problem)
	local driver = ui.driver
	if driver then
		driver:UnregisterAllEvents()
		driver:SetScript("OnEvent", nil)
		driver:SetScript("OnUpdate", nil)
	end
	if ui.root then
		ui.root:Hide()
	end
	if job.page then
		job.page.frame:Hide()
		clearPage(job.page)
	end
	if job.previousFormat and GetCVar("screenshotFormat") ~= job.previousFormat then
		SetCVar("screenshotFormat", job.previousFormat)
	end
	lib.running = nil
	report(job, ok, problem)
	pump()
end

-- Script time a frame may spend on preparing the next page, in milliseconds
local PREPARE_BUDGET = 8
local clock = debugprofilestop or function() return 0 end

-- The function that puts page `index` of a dense export on screen, how many pages there are, and the function that
-- prepares a page before that: it fills the chunks a few at a time while the export is hidden, until the deadline (a
-- debugprofilestop time), and returns true once they are all set. A full page is hundreds of chunks of up to 8,150
-- characters; building and setting them all in one frame can make the client stop the script ("script ran too long").
---@param layout table the dense layout for the window (layoutFor)
local function denseShow(page, capture, layout, w, h)
	local records = capture.records
	local plan = planChunks(records, layout.chunkMax)
	local pageCount = max(1, ceil(#plan / layout.pageChunks))
	captureCounter = captureCounter + 1
	local id = ("%x%x"):format(time(), captureCounter % 256)
	local human = headerText(capture)
	setHumanFont(page.human, capture.headerFontSize)
	local preparing, nextSlot
	local function prepare(index, deadline)
		if preparing ~= index then
			preparing, nextSlot = index, 1
		end
		local first = (index - 1) * layout.pageChunks + 1
		while nextSlot <= #page.chunks do
			local number = first + nextSlot - 1
			page.chunks[nextSlot]:SetText(plan[number] and chunkText(records, number, plan[number]) or "")
			nextSlot = nextSlot + 1
			if nextSlot <= #page.chunks and clock() > deadline then
				return false
			end
		end
		return true
	end
	local function show(index)
		if preparing ~= index or nextSlot <= #page.chunks then
			-- not prepared (or not completely): fill the rest now
			prepare(index, math.huge)
		end
		local first = (index - 1) * layout.pageChunks + 1
		local count = max(0, min(layout.pageChunks, #plan - first + 1))
		page.header:SetText(("LEX1/%s/%d/%d/%d/%d/%d/%dx%d/%s;"):format(id, index, pageCount, first, count, #LAYERS, w, h,
			escapePublic(capture.label)))
		page.human:SetText(human or "")
		page.frame:Show()
	end
	return show, pageCount, prepare
end

-- Returns a problem, or nil after the export has started
local function start(job)
	-- A running export must not see replacements or additions after its page plan was built.
	local capture = {}
	for key, value in pairs(job.capture) do capture[key] = value end
	capture.records = {}
	for i, record in ipairs(job.capture.records) do capture.records[i] = record end
	setmetatable(capture, Capture)
	if #capture.records == 0 then
		return "nothing to export"
	end
	if not Screenshot or not GetPhysicalScreenSize then
		return "this client can't take screenshots from addons"
	end
	local layout, w, h = windowLayout(capture)
	local page, show, pageCount, prepare
	if capture.secrets > 0 and not findSecretEscape() then
		return "this client can't escape secret values (C_Intl.Transliterate)"
	end
	if job.options.plain then
		local plain = planPlain(capture, w, h, job.options)
		page, pageCount = plainPage(), #plain.pages
		show = function(index)
			showPlain(page, capture, plain, index)
		end
	else
		if not layout then
			return ("the window is too small (%dx%d)"):format(w, h)
		end
		page = ui.pages[layout.key]
		if not page then
			page = buildPage(layout)
			ui.pages[layout.key] = page
		end
		if not page.ok then
			ui.pages[layout.key] = nil -- the first use of a font in a session can fail; build the page again next time
			return "the font did not load, try again"
		end
		show, pageCount, prepare = denseShow(page, capture, layout, w, h)
	end
	local previousFormat = GetCVar("screenshotFormat")
	SetCVar("screenshotFormat", "png")
	if GetCVar("screenshotFormat") ~= "png" then
		return "could not switch screenshots to PNG"
	end
	job.previousFormat, job.page = previousFormat, page

	job.pageCount = pageCount

	ui.driver = ui.driver or CreateFrame("Frame")
	local driver = ui.driver
	local index, state, called, eventCame, prepared = 0, "next", 0, false, false
	local function eventDone()
		lastShotSecond = time()
		state = "next"
	end
	driver:RegisterEvent("SCREENSHOT_SUCCEEDED")
	driver:RegisterEvent("SCREENSHOT_FAILED")
	driver:SetScript("OnEvent", function(_, event)
		if event == "SCREENSHOT_FAILED" then
			finish(job, false, "a screenshot failed")
		elseif state == "shown" then
			eventCame = true
		elseif state == "pending" then
			eventDone()
		end
	end)
	driver:SetScript("OnUpdate", function()
		if state == "shown" then
			ui.root:Hide()
			state = "pending"
			if eventCame then
				eventDone()
			end
		elseif state == "pending" then
			if GetTime() - called > 10 then
				finish(job, false, "no screenshot result after 10 s")
			end
		elseif job.cancelled then
			finish(job, false, "cancelled")
		else
			if index + 1 > pageCount then
				finish(job, true)
				return
			end
			-- the next page is filled in while hidden, over as many frames as it takes; screenshots are a second apart anyway
			if prepare and not prepared then
				local ok, done = pcall(prepare, index + 1, clock() + PREPARE_BUDGET)
				if not ok then
					finish(job, false, "error while drawing page " .. (index + 1) .. ": " .. tostring(done))
					return
				end
				prepared = done
			end
			if (prepare and not prepared) or time() <= lastShotSecond then
				return
			end
			index, prepared = index + 1, false
			ui.root:Show()
			local ok, err = pcall(show, index)
			if not ok then
				finish(job, false, "error while drawing page " .. index .. ": " .. tostring(err))
				return
			end
			called, eventCame = GetTime(), false
			Screenshot()
			state = "shown"
		end
	end)
end

function pump()
	while not lib.running and #lib.queue > 0 do
		local job = table.remove(lib.queue, 1)
		lib.running = job
		local ok, problem = pcall(start, job)
		if not ok or problem then
			finish(job, false, tostring(problem))
		end
	end
end

---Stops this capture's exports: queued ones don't start, a running one stops before its next screenshot. Their callbacks
---get (false, 0, "cancelled").
function Capture:CancelWrite()
	for i = #lib.queue, 1, -1 do
		local job = lib.queue[i]
		if job.capture == self then
			table.remove(lib.queue, i)
			report(job, false, "cancelled")
		end
	end
	if lib.running and lib.running.capture == self then
		lib.running.cancelled = true
	end
end

---Exports the records as screenshots. callback(ok, pages, problem) is called when it is done; exports of several
---captures run one after the other.
---@param callback fun(ok: boolean, pages: number, problem: string?)?
---@param options {plain: boolean?, fontSize: number?, singleLine: boolean?, columns: number?}? plain: the records as
---plain text for people to read (the decoder can't), in fontSize pixels (12), one row per record with singleLine (cut
---off with "..." where it doesn't fit) or else wrapped, in columns (as many of 600 px as fit)
function Capture:Write(callback, options)
	lib.queue[#lib.queue + 1] = {capture = self, callback = callback or function() end, options = options or {}}
	pump()
end

---------------------------------------------------------------------------
-- Preview
---------------------------------------------------------------------------
local ROW_H, TOOLBAR_H = 14, 28

-- A choice's current text, from its values
local function choiceText(setting)
	local okValue, current = pcall(setting.get)
	local okValues, values = pcall(function() return type(setting.values) == "function" and setting.values() or setting.values end)
	if okValues and type(values) == "table" then
		for _, entry in ipairs(values) do
			if okValue and entry.value == current then
				return entry.text, values, current
			end
		end
	end
	return setting.label or "", okValues and values or {}, current
end

local function callSetting(fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then
		print(PREFIX .. "error in a setting: " .. tostring(err))
	end
end

local function tooltip(owner, text)
	owner:SetScript("OnEnter", function(self)
		local shown = self.setting and self.setting.tooltip or text
		if shown and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetText(shown, 1, 1, 1, 1, true)
			GameTooltip:Show()
		end
	end)
	owner:SetScript("OnLeave", function()
		if GameTooltip then GameTooltip:Hide() end
	end)
end

local function buildPreview()
	local f = CreateFrame("Frame", "LibExfiltratorPreview", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
	f:SetPoint("CENTER")
	f:SetFrameStrata("DIALOG")
	f:SetToplevel(true)
	f:SetClampedToScreen(true)
	f:EnableMouse(true)
	f:SetMovable(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", f.StopMovingOrSizing)
	if f.SetBackdrop then
		f:SetBackdrop({bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1})
		f:SetBackdropColor(0.05, 0.05, 0.07, 0.95)
		f:SetBackdropBorderColor(0.3, 0.3, 0.35, 1)
	end
	f:Hide()
	if UISpecialFrames then
		tinsert(UISpecialFrames, "LibExfiltratorPreview") -- Escape closes it
	end

	local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", 0, 0)
	-- at the top the caller's header (or the capture's label), then what an export takes
	f.header = f:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
	f.header:SetPoint("TOPLEFT", 12, -10)
	f.header:SetJustifyH("LEFT")
	f.header:SetJustifyV("TOP")
	f.header:SetWordWrap(true)
	f.info = f:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
	f.info:SetPoint("TOPLEFT", f.header, "BOTTOMLEFT", 0, -4)

	-- the records, as many rows as the capture wants at a time
	f.list = CreateFrame("Frame", nil, f)
	f.list:EnableMouseWheel(true)
	f.rows = {}
	local slider = CreateFrame("Slider", nil, f)
	slider:SetOrientation("VERTICAL")
	slider:SetPoint("TOPLEFT", f.list, "TOPRIGHT", 6, 0)
	local track = slider:CreateTexture(nil, "BACKGROUND")
	track:SetAllPoints()
	track:SetColorTexture(1, 1, 1, 0.08)
	local thumb = slider:CreateTexture(nil, "ARTWORK")
	thumb:SetColorTexture(1, 1, 1, 0.4)
	thumb:SetSize(12, 30)
	slider:SetThumbTexture(thumb)
	slider:SetValueStep(1)
	slider:SetMinMaxValues(0, 0)
	slider:SetValue(0)
	slider:SetScript("OnValueChanged", function() ui.refreshPreview(true) end)
	f.list:SetScript("OnMouseWheel", function(_, delta)
		slider:SetValue(slider:GetValue() - delta * 3)
	end)
	f.slider = slider

	f.checks, f.tools = {}, {}
	f.export = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
	f.export:SetSize(170, 22)
	f.export:SetText("Export to screenshot")
	f.export:SetPoint("BOTTOMRIGHT", -12, 10)
	f.status = f:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	f.status:SetPoint("BOTTOMRIGHT", f.export, "TOPRIGHT", 0, 6)
	-- what the button exports: binary for the decoder, or plain text for people. Laid out right to left: each label
	-- left of what is already there, its radio button left of the label.
	f.plain = false
	f.modes = {}
	local anchor = f.export
	for _, mode in ipairs({{plain = true, label = "Plain text"}, {plain = false, label = "Binary (machine-readable)"}}) do
		local radio = CreateFrame("CheckButton", nil, f, "UIRadioButtonTemplate")
		local label = radio:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
		label:SetText(mode.label)
		label:SetPoint("RIGHT", anchor, "LEFT", anchor == f.export and -14 or -16, 0)
		radio:SetPoint("RIGHT", label, "LEFT", -2, 0)
		-- the label is part of the button: clicking it selects the option too
		radio:SetHitRectInsets(0, -(label:GetStringWidth() + 2), 0, 0)
		radio.plain, radio.label = mode.plain, label
		radio:SetScript("OnClick", function(self)
			f.plain = self.plain
			ui.refreshPreview()
		end)
		f.modes[#f.modes + 1] = radio
		anchor = radio
	end
	f.export:SetScript("OnClick", function()
		local capture = f.capture
		if not capture then return end
		f.status:SetText("")
		capture:Write(function(ok, pages, problem)
			if f.capture == capture then
				f.status:SetText(ok and (pages == 1 and "1 screenshot saved" or pages .. " screenshots saved") or problem)
			end
		end, f.plain and f.plainOptions or nil)
	end)
	ui.preview = f
end

local function row(f, index)
	local r = f.rows[index]
	if not r then
		r = CreateFrame("Frame", nil, f.list)
		r:SetPoint("TOPLEFT", 0, -(index - 1) * ROW_H)
		r.text = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
		r.text:SetAllPoints()
		r.text:SetJustifyH("LEFT")
		r.text:SetWordWrap(false)
		f.rows[index] = r
	end
	return r
end

local function check(f, index)
	local box = f.checks[index]
	if not box then
		box = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
		box:SetSize(22, 22)
		box.label = box:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
		box.label:SetPoint("LEFT", box, "RIGHT", 2, 0)
		box:SetScript("OnClick", function(self)
			callSetting(self.setting.set, self:GetChecked() and true or false)
			ui.refreshPreview()
		end)
		tooltip(box)
		f.checks[index] = box
	end
	return box
end

-- A choice opens a menu of its values (MenuUtil; on clients without it, a click picks the next value). A button runs
-- its function. Either way the preview is drawn again afterwards: the caller may have changed its records.
local function tool(f, index)
	local button = f.tools[index]
	if not button then
		button = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
		button:SetHeight(22)
		button:SetScript("OnClick", function(self)
			local setting = self.setting
			if setting.kind == "button" then
				callSetting(setting.onClick)
				ui.refreshPreview()
				return
			end
			local _, values, current = choiceText(setting)
			local function pick(value)
				callSetting(setting.set, value)
				ui.refreshPreview()
			end
			if MenuUtil and MenuUtil.CreateContextMenu then
				MenuUtil.CreateContextMenu(self, function(_, root)
					if root.SetScrollMode then root:SetScrollMode(400) end
					for _, entry in ipairs(values) do
						local value = entry.value
						root:CreateButton(entry.text, function() pick(value) end)
					end
				end)
			elseif #values > 0 then
				local nextIndex = 1
				for i, entry in ipairs(values) do
					if entry.value == current then nextIndex = i % #values + 1 end
				end
				pick(values[nextIndex].value)
			end
		end)
		tooltip(button)
		f.tools[index] = button
	end
	return button
end

local function layout(f, capture)
	local width, rows = f.options.width, f.options.rows
	f:SetWidth(width)
	f.header:SetWidth(width - 44) -- clear of the close button
	local infoY = 10 + ceil(f.header:GetStringHeight()) + 4
	local toolsY = infoY + 12 + 8
	local checks, tools = {}, {}
	for _, setting in ipairs(capture.settings) do
		if setting.kind == "choice" or setting.kind == "button" then
			tools[#tools + 1] = setting
		else
			checks[#checks + 1] = setting
		end
	end
	-- the caller's choices and buttons in a row under the header
	local x = 12
	for index, setting in ipairs(tools) do
		local button = tool(f, index)
		button.setting = setting
		local text
		if setting.kind == "button" then
			local ok, label = true, setting.label
			if type(label) == "function" then
				ok, label = pcall(label)
			end
			text = ok and tostring(label) or "?"
		else
			text = choiceText(setting)
		end
		button:SetText(text)
		button:SetWidth(max(80, (button:GetFontString() and button:GetFontString():GetStringWidth() or #text * 7) + 24))
		button:ClearAllPoints()
		button:SetPoint("TOPLEFT", f, "TOPLEFT", x, -toolsY)
		local okEnabled, enabled = true, true
		if setting.enabled then
			okEnabled, enabled = pcall(setting.enabled)
		end
		button:SetEnabled(not okEnabled or enabled and true or false)
		button:Show()
		x = x + button:GetWidth() + 6
	end
	for index = #tools + 1, #f.tools do
		f.tools[index]:Hide()
	end
	local top = toolsY + 2 + (#tools > 0 and TOOLBAR_H or 0)
	f.list:ClearAllPoints()
	f.list:SetPoint("TOPLEFT", 12, -top)
	f.list:SetSize(width - 44, rows * ROW_H)
	f.slider:SetSize(12, rows * ROW_H)
	for index = 1, max(rows, #f.rows) do
		local r = row(f, index)
		r:SetSize(width - 44, ROW_H)
		r:SetShown(index <= rows)
	end
	-- the caller's checkboxes on the export row, left to right; those that don't fit next to the export controls go on
	-- rows above it
	local exportWidth = f.export:GetWidth()
	for _, radio in ipairs(f.modes) do
		exportWidth = exportWidth + 16 + radio:GetWidth() + 2 + radio.label:GetStringWidth()
	end
	local room, left, extraRows = width - 22 - exportWidth - 16, 10, 0
	for index, setting in ipairs(checks) do
		local box = check(f, index)
		box.setting = setting
		box.label:SetText(setting.label or "")
		local boxWidth = box:GetWidth() + 2 + box.label:GetStringWidth() + 16
		if left > 10 and left + boxWidth > 10 + room then
			extraRows, left, room = extraRows + 1, 10, width - 20
		end
		box:ClearAllPoints()
		box:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", left, 10 + extraRows * 22)
		left = left + boxWidth
		local ok, on = pcall(setting.get)
		box:SetChecked(ok and on and true or false)
		box:Show()
	end
	for index = #checks + 1, #f.checks do
		f.checks[index]:Hide()
	end
	f:SetHeight(top + rows * ROW_H + 8 + extraRows * 22 + 46)
end

-- rowsOnly: the scroll position changed, nothing else. atEnd: scroll to the last records.
function ui.refreshPreview(rowsOnly, atEnd)
	local f = ui.preview
	local capture = f and f.capture
	if not capture or not f:IsShown() then return end
	local records = capture.records
	local rows = f.options.rows
	if not rowsOnly then
		local _, oldMax = f.slider:GetMinMaxValues()
		-- a preview that showed the end follows new records
		atEnd = atEnd or oldMax > 0 and f.slider:GetValue() >= oldMax
		for _, radio in ipairs(f.modes) do
			radio:SetChecked(radio.plain == f.plain)
		end
		local pages = capture:Pages(f.plain and f.plainOptions or nil)
		local w, h = GetPhysicalScreenSize()
		f.info:SetText((pages and ("%d records, %d %s at %dx%d"):format(#records, pages, pages == 1 and "screenshot" or "screenshots", w, h)
			or ("%d records; the window is too small to export"):format(#records))
			.. (capture.secrets > 0 and (", " .. SECRET_COLOR .. "%d secret values|r"):format(capture.secrets) or ""))
		f.header:SetText(headerText(capture) or capture.label)
		layout(f, capture)
		local newMax = max(0, #records - rows)
		f.slider:SetMinMaxValues(0, newMax)
		if atEnd then
			f.slider:SetValue(newMax) -- calls refreshPreview(true) if it changed
		end
	end
	local offset = floor(f.slider:GetValue() + 0.5)
	for i = 1, rows do
		local r = f.rows[i]
		local record = records[offset + i]
		r.number, r.record = offset + i, record
		r.text:SetText(record and recordText(offset + i, record, f.options.uiEscapes) or "")
	end
end

-- Records added while the preview shows them are drawn a moment later, a few at a time instead of one by one
function ui.scheduleRefresh(capture, rowsOnly)
	local f = ui.preview
	if not f or f.capture ~= capture or not f:IsShown() then return end
	if f.plain then rowsOnly = false end
	if ui.refreshPending then
		ui.refreshRowsOnly = ui.refreshRowsOnly and rowsOnly
		return
	end
	ui.refreshPending = true
	ui.refreshRowsOnly = rowsOnly
	C_Timer.After(0.25, function()
		ui.refreshPending = false
		local onlyRows = ui.refreshRowsOnly
		ui.refreshRowsOnly = nil
		ui.refreshPreview(onlyRows)
	end)
end

---Opens a window with the records as plain text, the capture's settings and an export button. atEnd: show the last
---records (and follow new ones) instead of the first; width and rows: its size (900, 22); uiEscapes: colours and
---textures in public strings show; plainText: what its plain-text export uses (Write's options).
---@param options {atEnd: boolean?, width: number?, rows: number?, uiEscapes: boolean?, plainText: table?}?
function Capture:Preview(options)
	if not UIParent then return end
	if not ui.preview then
		buildPreview()
	end
	local f = ui.preview
	options = options or {}
	f.options = {width = options.width or 900, rows = options.rows or 22, uiEscapes = options.uiEscapes}
	f.plainOptions = {plain = true}
	for key, value in pairs(options.plainText or {}) do
		f.plainOptions[key] = value
	end
	f.plainOptions.plain = true
	if f.capture ~= self then
		f.status:SetText("")
		f.slider:SetMinMaxValues(0, 0)
		f.slider:SetValue(0)
	end
	f.capture = self
	f:Show()
	ui.refreshPreview(nil, options and options.atEnd)
end

function Capture:HidePreview()
	if ui.preview and ui.preview.capture == self then
		ui.preview:Hide()
	end
end

---Whether the preview window is open and shows this capture
function Capture:PreviewShown()
	return ui.preview and ui.preview.capture == self and ui.preview:IsShown() or false
end

-- The first SetFont of an addon font in a session can fail and works a moment later
local function preload()
	denseFont()
	if not ui.monoFont then
		ui.monoFont = CreateFont("LibExfiltratorMono" .. MINOR)
	end
	ui.monoFont:SetFont(lib.monoFile, 12, PLAIN_FLAGS)
end
preload()
if C_Timer and C_Timer.After then
	C_Timer.After(3, preload)
end
