# LibExfiltrator

A World of Warcraft library to extract secret values from the game via screenshots.

Addon code can't read secret values, compare them or save them, but it can draw them. LibExfiltrator draws records in a font whose glyphs are bit patterns, takes a screenshot, and `tools/decode.py` reads the records back from the picture.

LibExfiltrator stores about one byte per pixel, that's 2 MiB for a 1920x1080 screenshot, here's what that looks like:

![](./example.png)

Tested on World of Warcraft: Forever 1.60.1 on macOS and Windows. It relies on how that client renders text, blends colours and takes screenshots; see the comment at the top of `LibExfiltrator.lua`. The two systems blend colours differently, to avoid surprises we include a calibration chart and limit ourselves to 512 different colors per pixel which yields a 4 bit minimum difference on the tested systems.


## Use

```lua
local lib = LibStub("LibExfiltrator")

local capture = lib:New("label", {
	-- all optional
	header = function() return "My addon, " .. date() end,  -- plain text at the top of every screenshot; a string works too
	headerFontSize = 14,                                    -- in pixels
	settings = {                                            -- controls for the preview window, each with an optional tooltip
		{label = "Open after every fight", get = function() return db.open end, set = function(on) db.open = on end},  -- checkbox
		{kind = "choice", values = {{value = 1, text = "Level 1"}, {value = 2, text = "Level 2"}},  -- values may be a function
			get = function() return db.level end, set = function(value) db.level = value end},
		{kind = "button", label = "Clear", onClick = function() end, enabled = function() return true end},  -- label may be a function
	},
	onExport = function(ok, pages, problem) end,            -- after every export of this capture
})

local number = capture:Add(GetTime(), "cast", UnitGUID(unit), spellID)  -- a record; returns its number, or nil and the
                                                                        -- problem if it is too long to export
capture:Replace(number, GetTime(), "updated")          -- replace that record, preserving its number
capture:Add("target", lib.Max(UnitSpellTargetName(unit), 60))           -- a secret string of at most 60 drawn characters

capture:Write(function(ok, pages, problem) end)      -- export as screenshots for the decoder
capture:Write(callback, {plain = true, fontSize = 12, singleLine = true, columns = 1})  -- as plain text, for people to read
capture:Pages(options)                               -- how many screenshots a Write with these options takes

-- a window with the header (or the label) at the top, the records as text, the controls and an export button (binary
-- or plain text); records added while it is open appear in it
capture:Preview({atEnd = true, width = 900, rows = 22,
	uiEscapes = true,                                -- colours and textures in public strings show
	plainText = {singleLine = true, columns = 1}})   -- the options of its plain-text export
capture:PreviewShown()   capture:HidePreview()   capture:Count()   capture:Clear()
capture:CancelWrite()                                -- stop this capture's exports: queued ones and the rest of a running one
capture:SetHeader(text, fontSize)   capture:AddSetting(setting)
```

- **Records** are tuples of strings, numbers, booleans and `nil`, secret or not. They live in memory only: a reload loses them.
- `Replace(number, ...)` accepts the same values as `Add` and returns the record number, or nil and a problem if it is too long. An oversized replacement leaves the original intact; an invalid record number is an error. A running export uses the records as they were when it started.
- **Secret strings need a bound.** How long a secret is can't be read, so pages are filled by the most characters a value can take. Secret numbers and booleans have fixed bounds; a secret string counts as 128 characters unless `lib.Max(value, n)` says otherwise. `n` counts characters as drawn: letters, digits, `-` and `.` take one, anything else up to nine. `lib.DrawnLength("Creature-0-1234-...")` gives that number for a public string of the same shape. A value over its bound can cut off the end of its chunk; the decoder reports that.
- **An export** covers the screen for one frame per screenshot, switches the screenshot format to PNG for its duration and restores it. Exports of several captures run one after the other. The window must be at least 616 px wide.
- **Numbers** come back exactly: public ones with the fewest of 14 to 17 significant digits that do, secret ones with 17 (Forever 1.60.1 formats secret numbers with `%.17g`; a client that refused would get 14, as `tostring` writes them).
- **The preview** is for the player: what is about to be exported, in plain text (secret values in orange), with the caller's controls: checkboxes at the bottom, choices (a menu of values) and buttons in a row at the top. After a control is used the preview is drawn again, so a caller can change the records or show another capture from it. A `|` in a secret string starts a UI escape there, as it would anywhere; in public strings it is shown as it is. What the settings do is up to the caller, e.g. opening the preview or exporting automatically after a fight.
- **Plain text** is for players who want to see what they share before they upload a screenshot: the records as the dense format carries them, every value escaped the same way (only ASCII; everything but letters, digits, `-` and `.` as `&#<code point>;`), values separated by ` / `, in a monospace font (Fira Code) without anti-aliasing, in columns, with the header and "page k of n". Colours are as in the preview: secret values orange, `nil` grey, colour codes in public strings shown; textures and other UI escapes stay escaped, so the pages are easy to OCR. The decoder doesn't read these pages (they have no marker, so it skips them). Public records take the room they need; a record with secrets gets room for its bounds; a secret longer than its bound ends in "...". It takes far more screenshots than the dense format. With `singleLine` every record is one row and nothing is reserved, so a page holds as many records as it has rows; a record too long for its row is cut off with "...", so the screenshot no longer shows all of it. A row never wraps, so it escapes less: only what isn't printable ASCII, and `|`. `columns` sets the columns per page (default: as many of at least 600 px as fit).
- **The header** is for whoever looks at the screenshot, not for the decoder: it is drawn as it is, in the game's standard font (characters that font lacks show as that client draws them). The top right corner of every page says how many pixels it takes, so the decoder skips it.

To embed the library, load `LibStub`, then `LibExfiltrator.lua`; `LibExfiltrator.ttf`, `FiraCode-Regular.ttf` and `FiraCode-LICENSE.txt` have to be in the same folder.

`FiraCode-Regular.ttf` is [Fira Code](https://github.com/tonsky/FiraCode) 6.2, unmodified, under the SIL Open Font License 1.1 (`FiraCode-LICENSE.txt`). `Test.lua` is only for the library installed as an addon of its own.

## Decode

```
python3 -I tools/decode.py [page.png ...]   # needs Pillow; without files: the newest capture in the screenshots folder
```

prints one JSON object per record:

```json
{"capture": "6941a3f01", "label": "label", "record": 17, "values": [1234.56, "cast", "Creature-0-...", 12345], "secret": [false, false, true, true]}
```

Missing pages, cut-off chunks, missing records and pages of more than one capture are reported on stderr, with exit status 1; then nothing is printed unless `--partial` asks for the records that could be read. Without files it decodes the newest capture, and reports newer screenshots that look like damaged capture pages. `LEX_SCREENSHOTS` sets the screenshots folder.

## Test

- The test capture (`tests/cases.py`, which writes `TestData.lua`): each case once with public values and once with secret ones, covering scripts (accents, Cyrillic, Greek, Chinese, Korean, Japanese, emoji, combining marks), names with spaces and apostrophes, the format's own separators and escapes, UI escapes, control characters, empty strings, GUIDs, integers, fractions, very large and small numbers, infinities, booleans and nils. Then events shaped like a boss mod's (casts, target changes, health, yells) with realistic bounds.
- In game: `/exfil [events]` opens it in the preview, `/exfil export [events|full]` exports it right away, `/exfil plain [events]` as plain text. `python3 -I tools/decode.py --test` checks the screenshots and names the cases that failed.
- Outside the game: `tests/run.sh` (`LUA51=`, `PYTHON=` to choose the interpreters) runs the library as addon code in a Lua 5.1 with WoW's taint and secret values, with stubbed frames, compares what it drew with the decoder's model, and decodes rendered pages. `tools/decode.py --render DIR [WxH] [events] [header pixels]` draws such pages.
- `tools/make_font.py` builds the font (needs fontTools).
