-- Runs LibExfiltrator outside the game with stubbed frames: lua5.1 tests/harness.lua <dump file> <width> <height> <command>
-- <command> is what /exfil gets, e.g. "export 2000". Simulates frames, timers and screenshot events, writes every text
-- on screen at each Screenshot() to the dump file, and opens the preview once to exercise that code.
-- Under a Lua with WoW's taint and secret values (elune with secret-value support) the library runs as addon code and the
-- test's secrets are real: any comparison or measurement of one is an error. Under plain Lua 5.1 nothing is secret.
-- elune's debug library: Lua's plus taint and secret controls
---@class EluneDebuglib: debuglib
---@field setstacktaint fun(taint: string?)
---@field resettaint fun()
---@field secretunwrap fun(value: any): any
local vm = debug --[[@as EluneDebuglib]]

local root = arg[0]:match("^(.*)tests/harness%.lua$") or "./"
local out = assert(io.open(arg[1], "w"))
local SW, SH = tonumber(arg[2] or 1920), tonumber(arg[3] or 1080)
local strings, frames, timers, pendingEvents = {}, {}, {}, {}
local now, frameNo, shots = 1000, 0, 0

local function object(kind)
	local self = {kind = kind, shown = true, scripts = {}}
	return setmetatable(self, {__index = function(_, key)
		if key == "SetText" then return function(o, text) o.text = text end end
		if key == "GetText" then return function(o) return rawget(o, "text") end end
		if key == "SetFont" then return function(o, file, size) o.font = file; o.size = size; return true end end
		if key == "GetFont" then return function(o) return rawget(o, "font"), rawget(o, "size"), "" end end
		if key == "SetFontObject" then return function(o, f) o.font = type(f) == "table" and f.font or f end end
		if key == "CreateFontString" then return function(o) local t = object("FontString"); t.parent = o; strings[#strings + 1] = t; return t end end
		if key == "CreateTexture" then return function() return object("Texture") end end
		if key == "SetShown" then return function(o, v) o.shown = v end end
		if key == "Show" then return function(o) o.shown = true end end
		if key == "Hide" then return function(o) o.shown = false end end
		if key == "IsShown" then return function(o) return o.shown end end
		if key == "SetScript" then return function(o, name, f) o.scripts[name] = f end end
		if key == "GetFrameLevel" then return function() return 101 end end
		if key == "GetStringWidth" or key == "GetUnboundedStringWidth" then return function(o) return #tostring(rawget(o, "text") or "") * (rawget(o, "size") or 12) * 0.6 end end
		if key == "GetStringHeight" then return function(o) local _, lines = tostring(rawget(o, "text") or ""):gsub("\n", "") return (lines + 1) * (rawget(o, "size") or 12) * 1.2 end end
		if key == "SetValue" then return function(o, v) o.value = v end end
		if key == "SetWidth" then return function(o, v) o.width = v end end
		if key == "SetSize" then return function(o, w, h) o.width, o.height = w, h end end
		if key == "GetWidth" then return function(o) return rawget(o, "width") or 0 end end
		if key == "SetMinMaxValues" then return function(o, a, b) o.minValue, o.maxValue = a, b end end
		if key == "GetMinMaxValues" then return function(o) return rawget(o, "minValue") or 0, rawget(o, "maxValue") or 0 end end
		if key == "GetValue" then return function(o) return rawget(o, "value") or 0 end end
		if key == "SetChecked" then return function(o, v) o.checked = v end end
		if key == "GetChecked" then return function(o) return rawget(o, "checked") end end
		if key == "SetEnabled" then return function(o, v) o.enabled = v end end
		if key == "SetTextColor" then return function(o, ...) o.color = {...} end end
		return function() end
	end})
end
function CreateFrame(kind, _, parent) local f = object(kind); f.parent = parent; frames[#frames + 1] = f; return f end
_G.CreateFont = function() return object("Font") end
UIParent, GameFontHighlight, GameTooltip = object("Frame"), object("Font"), object("Frame")
_G.UISpecialFrames, _G.SlashCmdList, _G.BackdropTemplateMixin = {}, {}, {}
tinsert, date, strmatch = table.insert, os.date, string.match
_G.debugstack = function() return "[Interface/AddOns/LibExfiltrator/LibExfiltrator.lua]:1: in main chunk" end
function GetPhysicalScreenSize() return SW, SH end
function GetTime() return now end
-- Every call takes a millisecond, so preparing a page takes several frames
local profileMs = 0
function debugprofilestop() profileMs = profileMs + 1 return profileMs end
function time() return math.floor(now) end
local cvars = {screenshotFormat = "jpeg"}
function GetCVar(k) return cvars[k] end
function SetCVar(k, v) cvars[k] = v end
-- Code run as an addon: tainted, so secrets can't be read
local enforcing = secretwrap ~= nil and securecall ~= nil and vm.setstacktaint ~= nil
local function asAddon(fn, ...)
	if not enforcing then return fn(...) end
	local args, n = {...}, select("#", ...)
	return securecall(function()
		vm.setstacktaint("LibExfiltrator")
		return fn(unpack(args, 1, n))
	end)
end
-- The harness's own checks read what the addon code wrote: secure() first (reading tainted values taints the reader,
-- and tainted code can't unwrap), then plain() on values read after it.
local function secure()
	if enforcing then vm.resettaint() end
end
local function plain(value)
	if enforcing and issecretvalue(value) then
		return vm.secretunwrap(value)
	end
	return value
end
-- Secrets made by the test, counted
local madeSecrets = 0
local wrap = secretwrap
local emulatedSecrets = {}
if enforcing then
	secretwrap = function(value)
		madeSecrets = madeSecrets + 1
		return wrap(value)
	end
else
	secretwrap = function(v) return v end
	issecretvalue = function(v) return emulatedSecrets[v] == true end
end
C_Timer = {After = function(delay, f) timers[#timers + 1] = {at = now + delay, f = f} end}
-- Any-Hex/XML10 with the sets the library asks for
_G.C_Intl = {Transliterate = function(text, id)
	-- the game does this in C; here the stand-in steps out of the addon's taint to read the secret, and back in
	local secret = issecretvalue(text)
	if secret then
		vm.resettaint()
		text = vm.secretunwrap(text)
		vm.setstacktaint("LibExfiltrator")
	end
	local keep = id:find("u0020", 1, true) and "^[ -{}~]$" or id:find("0-9.\\-", 1, true) and "^[%w%.%-]$" or id:find("\\-", 1, true) and "^[%w%-]$" or "^%w$"
	local parts, i = {}, 1
	while i <= #text do
		local b = text:byte(i)
		local n = b < 0x80 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or 4
		local code = n == 1 and b or n == 2 and b % 0x20 or n == 3 and b % 0x10 or b % 0x08
		for k = 1, n - 1 do code = code * 0x40 + text:byte(i + k) % 0x40 end
		local ch = text:sub(i, i + n - 1)
		parts[#parts + 1] = (n == 1 and ch:find(keep)) and ch or ("&#%d;"):format(code)
		i = i + n
	end
	if secret then
		return wrap(table.concat(parts))
	end
	return table.concat(parts)
end}
local screenshotCalled = false
function Screenshot()
	shots = shots + 1
	screenshotCalled = true -- what is on screen is written by the frame loop: this runs as addon code
	pendingEvents[#pendingEvents + 1] = frameNo + 4
end
local function writeScreen()
	secure()
	for _, t in ipairs(strings) do
		local p, visible = rawget(t, "parent"), true
		while p do if rawget(p, "shown") == false then visible = false end p = rawget(p, "parent") end
		local text = plain(t.text)
		if visible and text and text ~= "" then
			out:write(("SHOT %d %s\n"):format(shots, table.concat(t.color or {}, ",")), text, "\nEND\n")
		end
	end
end

local ns = {}
asAddon(assert(loadfile(root .. "LibStub/LibStub.lua")), "LibExfiltrator", ns)
asAddon(assert(loadfile(root .. "LibExfiltrator.lua")), "LibExfiltrator", ns)
asAddon(assert(loadfile(root .. "TestData.lua")), "LibExfiltrator", ns)
asAddon(assert(loadfile(root .. "Test.lua")), "LibExfiltrator", ns)
local lib = LibStub("LibExfiltrator")

-- Replacement preserves numbering, secret accounting and the old record on failure.
asAddon(function()
	local capture = lib:New("replace")
	assert(capture:Add("before") == 1)
	assert(capture:Add(secretwrap("secret")) == 2)
	assert(capture:Replace(1, "after", nil) == 1 and capture:Count() == 2)
	local secrets = capture.secrets
	assert(capture:Replace(2, "public") == 2)
	assert(capture.secrets == secrets - (enforcing and 1 or 0))
	local record = capture.records[1]
	local result = capture:Replace(1, string.rep("x", 8000))
	assert(not result and capture.records[1] == record and capture:Count() == 2)
	assert(not pcall(capture.Replace, capture, 0, "invalid"))
	assert(not pcall(capture.Replace, capture, 3, "invalid"))
	assert(not pcall(capture.Replace, capture, 1.5, "invalid"))
end)

if not enforcing then
	local nativeType = type
	local opaque = setmetatable({}, {
		__index = function() error("inspected opaque value") end,
		__tostring = function() error("converted opaque value") end,
		__eq = function() error("compared opaque value") end,
	})
	emulatedSecrets[opaque] = true
	type = function(value) return rawequal(value, opaque) and "string" or nativeType(value) end
	asAddon(function()
		local capture = lib:New("opaque")
		assert(capture:Add(lib.Max(opaque, 100)) == 1 and capture.secrets == 1)
		assert(capture:Pages() == 1)
		assert(capture:Replace(1, lib.Max(opaque, 200)) == 1 and capture.secrets == 1)
		assert(capture:Pages() == 1)
		local old = capture.records[1]
		assert(not capture:Replace(1, lib.Max(opaque, 8000)) and capture.records[1] == old and capture.secrets == 1)
		assert(not capture:Add(lib.Max(opaque, 8000)) and capture:Count() == 1 and capture.secrets == 1)
		assert(capture:Replace(1, "public") == 1 and capture.secrets == 0)
	end)
	type = nativeType
	emulatedSecrets[opaque] = nil
end

-- the preview, with a capture of its own
asAddon(SlashCmdList.LIBEXFILTRATOR, "50")
secure()
local preview = lib.ui.preview
assert(preview and preview.shown and preview.capture:Count() == 2 * #ns.TestData.cases + 50, "preview did not open")
assert(plain(preview.rows[1].text.text):find("^1%. "), "preview rows are not filled")
asAddon(preview.slider.scripts.OnValueChanged, preview.slider)
secure()
assert(preview.checks[1] and preview.checks[1].checked == true and preview.checks[2].checked == false, "settings are not shown")
-- the choice and the button in the row at the top
assert(#preview.tools == 2 and preview.tools[1].shown and preview.tools[2].shown, "choice and button are not shown")
local before = preview.capture:Count()
asAddon(preview.tools[2].scripts.OnClick, preview.tools[2])
assert(preview.capture:Count() == before + 10, "the button did not run")
_G.MenuUtil = nil -- without a menu library a choice picks the next value
asAddon(preview.tools[1].scripts.OnClick, preview.tools[1])
assert(preview.options.rows == 40 and #preview.rows >= 40, "the choice did not change the preview")
-- a preview showing the end follows new records
asAddon(function() preview.capture:Preview({atEnd = true}) end)
secure()
local atEnd = preview.slider.value
asAddon(preview.tools[2].scripts.OnClick, preview.tools[2])
for i = #timers, 1, -1 do asAddon(table.remove(timers, i).f) end -- the refresh it scheduled
secure()
assert(atEnd > 0 and preview.slider.value == atEnd + 10, "the preview does not follow new records")
assert(#preview.modes == 2 and preview.modes[2].checked == true and preview.modes[1].checked == false, "binary is not the default export")
asAddon(preview.modes[1].scripts.OnClick, preview.modes[1])
assert(preview.plain == true and preview.modes[1].checked == true and preview.modes[2].checked == false, "choosing plain text does not stick")
asAddon(preview.modes[2].scripts.OnClick, preview.modes[2])
preview.checks[2].checked = true
asAddon(preview.checks[2].scripts.OnClick, preview.checks[2])
secure()
print("preview: " .. preview.info.text .. " | " .. plain(preview.header.text):match("^[^\n]*") .. " | settings " .. #preview.checks .. " | row 2 secret: "
	.. tostring(issecretvalue(preview.rows[2].text.text)))
if os.getenv("SHOW_PREVIEW") then
	asAddon(function() preview.slider.value = 0 lib.ui.refreshPreview(true) end)
	secure()
	for i = 1, 22 do print("  row: " .. plain(preview.rows[i].text.text)) end
end
asAddon(function()
	local capture = lib:New("replacement-preview")
	capture:Add("before")
	capture:Preview()
	local calls, pages = 0, capture.Pages
	capture.Pages = function(self, ...) calls = calls + 1 return pages(self, ...) end
	capture:Replace(1, "afterX")
	for i = #timers, 1, -1 do table.remove(timers, i).f() end
	assert(calls > 0, "same-size replacement did not refresh the preview")
	assert(preview.rows[1].text.text:find("afterX", 1, true), "replacement did not update preview")
	calls = 0
	capture:Replace(1, "longer replacement")
	for i = #timers, 1, -1 do table.remove(timers, i).f() end
	assert(calls > 0, "size-changing replacement did not recalculate pages")
end)
asAddon(function()
	local originalW, originalH = SW, SH
	SW, SH = 1280, 720
	local capture
	capture = lib:New("dynamic-header", {
		header = function()
			return capture.records[1].values[1] == "before" and "before" or "afterX" .. string.rep("\nsecond line", 40)
		end,
	})
	capture:Add("before")
	for _ = 1, 5000 do capture:Add(string.rep("x", 400)) end
	capture:Preview()
	local beforePages = capture:Pages()
	local calls, pages = 0, capture.Pages
	capture.Pages = function(self, ...) calls = calls + 1 return pages(self, ...) end
	capture:Replace(1, "afterX")
	for i = #timers, 1, -1 do table.remove(timers, i).f() end
	assert(preview.header.text == "afterX" .. string.rep("\nsecond line", 40), "replacement did not update dynamic header")
	assert(calls > 0, "dynamic header replacement did not recalculate pages")
	local afterPages = capture:Pages()
	assert(afterPages ~= beforePages, "test header did not change page count")
	assert(preview.info.text:find(afterPages .. " screenshot", 1, true), "replacement left the screenshot estimate stale")

	capture:SetHeader("before")
	capture:Preview()
	beforePages = capture:Pages()
	local newHeader = "afterX" .. string.rep("\nsecond line", 40)
	capture:SetHeader(newHeader)
	capture:Replace(1, "before")
	for i = #timers, 1, -1 do table.remove(timers, i).f() end
	assert(preview.header.text == newHeader, "replacement did not update changed static header")
	afterPages = capture:Pages()
	assert(afterPages ~= beforePages, "test static header did not change page count")
	assert(preview.info.text:find(afterPages .. " screenshot", 1, true), "replacement left the static-header estimate stale")
	SW, SH = originalW, originalH
end)
asAddon(function()
	local capture
	local function changed() return capture.records[1].values[1] == "afterX" end
	capture = lib:New("dynamic-settings", {settings = {
		{label = "Changed", get = changed, set = function() end},
		{kind = "button", label = function() return changed() and "After" or "Before" end,
			enabled = changed, onClick = function() end},
	}})
	capture:Add("before")
	capture:Preview()
	capture:Replace(1, "afterX")
	for i = #timers, 1, -1 do table.remove(timers, i).f() end
	assert(preview.checks[1].checked, "replacement did not update checkbox")
	assert(preview.tools[1].text == "After" and preview.tools[1].enabled, "replacement did not update button")
end)
preview.shown = false

asAddon(function()
	local capture = lib:New("page-cache")
	for _ = 1, 1400 do capture:Add(string.rep("x", 200)) end
	capture:Pages()
	local reads = 0
	for _, record in ipairs(capture.records) do
		local size, count = record.size, record.count
		record.size, record.count = nil, nil
		setmetatable(record, {__index = function(_, key)
			if key == "size" then reads = reads + 1 return size end
			if key == "count" then reads = reads + 1 return count end
		end})
	end
	capture:Add("added")
	reads = 0
	capture:Pages()
	assert(reads < 100, "appending rescanned the entire capture")
	capture:Replace(capture:Count() - 1, string.rep("y", 201))
	reads = 0
	capture:Pages()
	assert(reads < 100, "recent replacement rescanned the entire capture")
	reads = 0
	capture:Replace(5, string.rep("y", 201))
	capture:Pages()
	assert(reads < 100, "size-changing replacement with unchanged chunk boundaries rescanned the capture")
	reads = 0
	capture:Pages({plain = true, singleLine = true, columns = 1})
	assert(reads < 100, "single-line page estimate scanned the entire capture")

	local function checkExport(target, options)
		local expected = target:Pages(options)
		target:Write(nil, options)
		assert(lib.running and lib.running.pageCount == expected, "page estimate differs from the export plan")
		target:CancelWrite()
		lib.ui.driver.scripts.OnUpdate()
	end
	local function checkFresh()
		local fresh = lib:New("page-reference", {header = capture.header})
		for _, record in ipairs(capture.records) do
			fresh:Add(unpack(record.values, 1, record.count))
		end
		assert(capture:Pages() == fresh:Pages(), "cached dense page count differs from a fresh plan")
		local cached, reference = capture.pageCache.chunks, fresh.pageCache.chunks
		assert(#cached == #reference, "cached chunk count differs from a fresh plan")
		for i, chunk in ipairs(cached) do
			local expected = reference[i]
			assert(chunk.first == expected.first and chunk.last == expected.last and chunk.used == expected.used,
				"cached chunk boundaries differ from a fresh plan")
		end
		checkExport(capture)
	end
	checkFresh()
	capture:Replace(1, string.rep("z", 500))
	checkFresh()
	for _, index in ipairs({40, 41, 79, 80, 81, 400, 800}) do
		capture:Replace(index, string.rep("z", index % 2 == 0 and 1 or 600))
	end
	capture:Add("after replacements")
	checkFresh()
	capture:Replace(capture.pageCache.chunks[2].first, "z")
	checkFresh()
	capture:Replace(capture.pageCache.chunks[4].first, "z")
	capture:Replace(capture.pageCache.chunks[2].first, "z")
	checkFresh()
	for i = 1, 80 do
		local index = (i * 83) % 1400 + 1
		capture:Replace(index, string.rep("v", (i * 137) % 700 + 1))
		if i % 4 == 0 then checkFresh() end
	end
	local oldW = SW
	SW = 1280
	checkFresh()
	SW = oldW
	for _, columns in ipairs({1, 2, 3}) do
		checkExport(capture, {plain = true, singleLine = true, columns = columns})
	end
	capture:Clear()
	capture:Add("new")
	checkFresh()
	checkExport(capture, {plain = true, singleLine = true, columns = 1})
end)
asAddon(function()
	local capture = lib:New("plain-page-boundaries", {header = "one\ntwo\nthree"})
	for i = 1, 150 do
		capture:Add("line")
		if i == 1 or i == 37 or i == 38 or i == 74 or i == 75 or i == 150 then
			for _, columns in ipairs({1, 2}) do
				local options = {plain = true, singleLine = true, columns = columns}
				local expected = capture:Pages(options)
				capture:Write(nil, options)
				assert(lib.running and lib.running.pageCount == expected, "single-line boundary estimate differs from export")
				capture:CancelWrite()
				lib.ui.driver.scripts.OnUpdate()
			end
		end
	end
end)

madeSecrets = 0
asAddon(SlashCmdList.LIBEXFILTRATOR, arg[4] or "export 2000")
-- two exports queued behind each other, then the test capture again as plain text
local done = {}
asAddon(function()
	local second = lib:New("queued")
	second:Add("one", 2, true, nil)
	second:Write(function(ok, pages, problem) done[#done + 1] = tostring(ok) .. " " .. pages .. " " .. tostring(problem) end)
	SlashCmdList.LIBEXFILTRATOR("plain " .. (arg[4] or "export 500"):match("%d+$"))
	SlashCmdList.LIBEXFILTRATOR("lines " .. (arg[4] or "export 500"):match("%d+$"))
	-- single-line plain text: one row per record, however long its bounds
	local lines = lib:New("lines")
	local wrapped = lib:New("wrapped")
	for i = 1, 300 do
		lines:Add(lib.Max(secretwrap("secret line " .. i), 1200))
		wrapped:Add(lib.Max(secretwrap("secret line " .. i), 1200))
	end
	local single = lines:Pages({plain = true, singleLine = true, columns = 1})
	local multi = wrapped:Pages({plain = true, columns = 1})
	print(("plain text, 300 secret lines of bound 1200: %d screenshots in single-line mode, %d wrapped"):format(single, multi))
	assert(single < 300 and (not enforcing or single < multi), "single-line mode doesn't put one record per row")
end)
local idle = 0
while idle < 600 do
	frameNo, now = frameNo + 1, now + 1 / 60
	local busy = false
	for i = #timers, 1, -1 do
		if timers[i].at <= now then asAddon(table.remove(timers, i).f) busy = true end
	end
	for i = #pendingEvents, 1, -1 do
		if pendingEvents[i] <= frameNo then
			table.remove(pendingEvents, i)
			for _, f in ipairs(frames) do
				if f.scripts.OnEvent then asAddon(f.scripts.OnEvent, f, "SCREENSHOT_SUCCEEDED") end
			end
			busy = true
		end
	end
	for _, f in ipairs(frames) do
		if f.scripts.OnUpdate then asAddon(f.scripts.OnUpdate, f, 1 / 60) busy = true end
	end
	if screenshotCalled then
		screenshotCalled = false
		writeScreen()
	end
	idle = (busy or #timers > 0 or #pendingEvents > 0) and 0 or idle + 1
end

-- A running export uses its original records even if the capture changes between pages.
for _, plainExport in ipairs({false, true}) do
	local capture, doneSnapshot
	asAddon(function()
		capture = lib:New("snapshot")
		capture:Add("SnapshotBefore")
		capture:Write(function(ok) doneSnapshot = ok end, plainExport and {plain = true, singleLine = true} or nil)
		capture:Replace(1, "SnapshotAfter")
		capture:Add("AddedAfter")
	end)
	local foundBefore, foundAfter = false, false
	for _ = 1, 1200 do
		if doneSnapshot then break end
		frameNo, now = frameNo + 1, now + 1 / 60
		for i = #timers, 1, -1 do
			if timers[i].at <= now then asAddon(table.remove(timers, i).f) end
		end
		for i = #pendingEvents, 1, -1 do
			if pendingEvents[i] <= frameNo then
				table.remove(pendingEvents, i)
				for _, f in ipairs(frames) do
					if f.scripts.OnEvent then asAddon(f.scripts.OnEvent, f, "SCREENSHOT_SUCCEEDED") end
				end
			end
		end
		for _, f in ipairs(frames) do
			if f.scripts.OnUpdate then asAddon(f.scripts.OnUpdate, f, 1 / 60) end
		end
		if screenshotCalled then
			screenshotCalled = false
			secure()
			for _, text in ipairs(strings) do
				local parent, visible = rawget(text, "parent"), true
				while parent do if rawget(parent, "shown") == false then visible = false end parent = rawget(parent, "parent") end
				local value = plain(text.text)
				if visible and value then
					foundBefore = foundBefore or value:find("SnapshotBefore", 1, true) ~= nil
					foundAfter = foundAfter or value:find("SnapshotAfter", 1, true) ~= nil or value:find("AddedAfter", 1, true) ~= nil
				end
			end
		end
	end
	assert(doneSnapshot and foundBefore and not foundAfter, "running export did not retain its original records")
end
out:close()
secure()
print(("screenshots %d, format restored to %s, queued export: %s, font %s, secrets enforced: %s (%d made)"):format(shots, cvars.screenshotFormat,
	tostring(done[1]), lib.fontFile, tostring(enforcing), madeSecrets))
