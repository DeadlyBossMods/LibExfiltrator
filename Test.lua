-- Test for LibExfiltrator, only loaded when the library is installed as an addon of its own.
--   /exfil [events]               the test capture in the preview window (500 events by default)
--   /exfil export [events|full]   the same, exported right away ("full": about as many events as one screenshot holds)
--   /exfil plain [events]         the same, exported as plain text
--   /exfil lines [events]         the same, as plain text with one row per record
-- The capture: every case in TestData.lua (scripts, separators, escapes, numbers, booleans, nils) once with public
-- values and once with secret ones, then events like a boss mod's. tools/decode.py --test checks the screenshots;
-- both sides take the content from tests/cases.py.
local _, ns = ...
local lib = LibStub("LibExfiltrator")
local secretwrap = secretwrap or function(value) return value end
local data = ns.TestData

local function secretString(value, bound)
	return lib.Max(secretwrap(value), bound or lib.DrawnLength(value))
end

local function addCase(capture, case, secret)
	local values = {}
	for i = 1, case.n do
		local value = case[i]
		if secret and value ~= nil then
			value = type(value) == "string" and secretString(value) or secretwrap(value)
		end
		values[i] = value
	end
	capture:Add(case.label .. (secret and " (secret)" or ""), unpack(values, 1, case.n))
end

-- Mirrored in tests/cases.py (records)
local function addEvent(capture, i)
	local t = 1000 + i * 0.125
	local kind = i % 4
	local bounds = data.bounds
	local boss = data.bosses[i % #data.bosses + 1]
	if kind == 0 then
		capture:Add(t, data.kinds[1], secretString(boss, bounds.guid), secretwrap(data.spells[i % #data.spells + 1]),
			secretString(data.names[(i * 7) % #data.names + 1], bounds.name))
	elseif kind == 1 then
		capture:Add(t, data.kinds[2], "nameplate" .. (i % 20 + 1), secretString(boss, bounds.guid),
			secretString(data.players[(i * 3) % #data.players + 1], bounds.guid))
	elseif kind == 2 then
		capture:Add(t, data.kinds[3], "boss1", secretwrap(1000000 - i * 37), secretwrap(1000000))
	else
		capture:Add(t, data.kinds[4], secretString(data.yells[i % #data.yells + 1], bounds.yell),
			secretString(data.bossNames[i % #data.bossNames + 1], bounds.name))
	end
end

local settings = {open = true, auto = false, size = "normal"}

SLASH_LIBEXFILTRATOR1 = "/exfil"
SlashCmdList.LIBEXFILTRATOR = function(msg)
	local words = {}
	for word in (msg or ""):lower():gmatch("%S+") do
		words[#words + 1] = word
	end
	local export = words[1] == "export" and "dense" or (words[1] == "plain" or words[1] == "lines") and words[1]
	local count = words[export and 2 or 1]
	local capture
	capture = lib:New("test", {
		header = function()
			return ("LibExfiltrator test capture, %s, %d records. Decode with tools/decode.py --test.\n"
				.. "Header font check: J\195\164ger \195\137lodie Stra\195\159e, \208\147\209\128\208\190\208\188\208\188\208\176\209\136, "
				.. "\233\163\142\232\161\140\232\128\133, \236\139\164\235\176\148\235\130\152\236\138\164"):format(date("%Y-%m-%d %H:%M:%S"), capture:Count())
		end,
		headerFontSize = 14,
		settings = {
			{label = "Open automatically (demo)", tooltip = "Does nothing; shows how a caller's setting looks.",
				get = function() return settings.open end, set = function(on) settings.open = on end},
			{label = "Take screenshots automatically (demo)", get = function() return settings.auto end, set = function(on) settings.auto = on end},
			{kind = "choice", tooltip = "Demo: a choice between values.", values = {{value = "normal", text = "Size: normal"}, {value = "wide", text = "Size: wide"}},
				get = function() return settings.size end, set = function(value)
					settings.size = value
					capture:Preview(value == "wide" and {width = 1300, rows = 40} or nil)
				end},
			{kind = "button", label = "Add 10 events", tooltip = "Demo: records added while the preview is open.", onClick = function()
				local first = capture:Count() - 2 * #data.cases
				for i = first + 1, first + 10 do
					addEvent(capture, i)
				end
			end},
		},
		onExport = function(ok, pages, problem)
			print("|cff69ccf0LibExfiltrator test:|r " .. (ok and pages .. " screenshot(s) saved" or "export failed: " .. tostring(problem)))
		end,
	})
	for _, case in ipairs(data.cases) do
		addCase(capture, case, false)
		addCase(capture, case, true)
	end
	local events = tonumber(count) or 500
	if count == "full" then
		-- about what one screenshot holds, from the sizes of the first events
		local first = capture:Count()
		for i = 1, 400 do
			addEvent(capture, i)
		end
		local size = 0
		for n = first + 1, capture:Count() do
			size = size + capture.records[n].size
		end
		local before = capture:Pages()
		capture:Clear()
		if not before then
			print("|cff69ccf0LibExfiltrator test:|r the window is too small")
			return
		end
		local w, h = GetPhysicalScreenSize()
		events = math.floor((w - 16) * (h - 60) / 8 * 9 * 0.8 / (size / 400))
		for _, case in ipairs(data.cases) do
			addCase(capture, case, false)
			addCase(capture, case, true)
		end
	end
	for i = 1, events do
		addEvent(capture, i)
	end
	if export then
		capture:Write(nil, export ~= "dense" and {plain = true, singleLine = export == "lines", columns = export == "lines" and 1 or nil} or nil)
	else
		capture:Preview()
	end
end
