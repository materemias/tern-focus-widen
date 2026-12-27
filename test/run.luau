-- Runs window.luau against the fake Tern in harness.luau. test/check.sh passes the sources:
--   luau test/run.luau -a "$(cat window.luau)" "$(cat plugin.toml)"
-- Prints one line per case and raises (a nonzero exit) when any case fails.

local H = require("./harness")

local SOURCE, MANIFEST = ...
assert(type(SOURCE) == "string" and type(MANIFEST) == "string", "usage: luau test/run.luau -a <window.luau> <plugin.toml>")

local POLL = 1000
local TICK = 10 * 60 * 1000

local function new(linked: boolean?, manifest: string?)
	return H.new({ source = SOURCE, manifest = manifest or MANIFEST, linked = if linked == nil then true else linked })
end

local function show(t: { any }): string
	local parts = {}
	for i, v in t do
		parts[i] = if type(v) == "number" and v % 1 ~= 0 then string.format("%.4f", v) else tostring(v)
	end
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function same(actual: { number }, expected: { number }, what: string)
	local ok = #actual == #expected
	for i = 1, #expected do
		ok = ok and actual[i] == expected[i]
	end
	if not ok then
		error(`{what}: expected {show(expected)}, got {show(actual)}`, 2)
	end
end

local function near(actual: number, expected: number, tolerance: number, what: string)
	if math.abs(actual - expected) > tolerance then
		error(`{what}: expected {string.format("%.5f", expected)}, got {string.format("%.5f", actual)}`, 2)
	end
end

local function eq(actual: any, expected: any, what: string)
	if actual ~= expected then
		error(`{what}: expected {tostring(expected)}, got {tostring(actual)}`, 2)
	end
end

local cells = H.cells

local cases: { { name: string, run: () -> () } } = {}
local function case(name: string, run: () -> ())
	table.insert(cases, { name = name, run = run })
end

-- Each case's harness, checked for raised callbacks after the case unless the case cleared them.
local current: any = nil
local function window(linked: boolean?, manifest: string?)
	current = new(linked, manifest)
	return current
end

case("4 columns: the focused one gets weight x the others, capped at half the row", function()
	local w = window()
	local tab, p = w.tab(w.columns(4))
	w.advance(POLL)
	local s = w.shares(tab)
	near(s[1], 0.4, 1e-4, "focused share")
	for i = 2, 4 do
		near(s[i], 0.2, 1e-4, `column {i} share`)
	end
	same(w.widths(tab), { cells(0.4), cells(0.2), cells(0.2), cells(0.2) }, "widths")

	local before = w.widths(tab)
	w.focus(p[2])
	local after = w.widths(tab)
	same(after, { cells(0.2), cells(0.4), cells(0.2), cells(0.2) }, "widths after the focus moved")
	eq(after[3], before[3], "column 3 keeps its width")
	eq(after[4], before[4], "column 4 keeps its width")

	for _ = 1, 9 do
		w.run("wider") -- past the 4x maximum: 4/7 of the row, capped at a half
	end
	near(w.shares(tab)[2], 0.5, 1e-4, "capped share")
	eq(w.widgetText("width"), "3+ · 4.00×", "weight stops at 4x")
end)

case("3 columns widen by default, even at Min columns 4, stay auto-even on close", function()
	local w = window()
	local tab, p = w.tab(w.columns(3))
	w.advance(POLL)
	eq(w.widgetText("width"), "3+ · 2.00×", "default widget text")
	same(w.widths(tab), { cells(0.5), cells(0.25), cells(0.25) }, "A widened by default")

	w.widgetAction("width", "columns", "more")
	same(w.widths(tab), { 72, 72, 72 }, "evened under Min columns 4")

	w.widgetAction("width", "columns", "less")
	eq(w.widgetText("width"), "3+ · 2.00×", "widget text")
	same(w.widths(tab), { cells(0.5), cells(0.25), cells(0.25) }, "A widened at once")
	w.focus(p[2])
	same(w.widths(tab), { cells(0.25), cells(0.5), cells(0.25) }, "B widened")

	w.advance(POLL * 4)
	same(w.widths(tab), { cells(0.25), cells(0.5), cells(0.25) }, "polls keep the widening")

	-- Had a poll taken the widening for a drag, the tab would stay at A 1/4, B 3/4.
	w.close(p[3], p[2])
	same(w.widths(tab), { 108, 108 }, "A and B even after C closed")
end)

case("2-3 panes: auto-even on open and close, a drag kept, Even tab clears it", function()
	local w = window()
	local tab, p = w.tab("t")
	w.advance(POLL)
	w.widgetAction("width", "columns", "more") -- Min columns 4: three columns stay even
	local b = w.split(p[1])
	same(w.widths(tab), { 108, 108 }, "two panes")
	local c = w.split(b)
	same(w.widths(tab), { 72, 72, 72 }, "three panes evened")

	w.drag(p[1], 0.6)
	w.advance(POLL * 4)
	same(w.widths(tab), { cells(0.6), cells(0.2), cells(0.2) }, "drag kept across polls")

	w.drag(p[1], 1 / 3)
	w.close(c, b)
	same(w.widths(tab), { 108, 108 }, "a drag back to even counts as not dragged")
	c = w.split(b)
	w.drag(p[1], 0.6)

	w.close(c, b)
	same(w.widths(tab), { cells(0.6), cells(0.4) }, "drag kept when a pane closes")

	w.run("even")
	same(w.widths(tab), { 108, 108 }, "Even tab")
	eq(w.toasts[#w.toasts].title, "Tab evened; auto-even is back on for it", "toast")
	w.split(b)
	same(w.widths(tab), { 72, 72, 72 }, "auto-even back on after Even tab")
end)

case("Zoomed tab: a weight change while zoomed applies after unzoom", function()
	local w = window()
	local tab, p = w.tab(w.columns(4))
	w.advance(POLL)
	local widened = w.widths(tab)
	w.zoom(tab, true)
	w.run("wider")
	w.advance(POLL * 3)
	same(w.widths(tab), widened, "unchanged while zoomed")

	w.zoom(tab, false)
	local s = w.shares(tab)
	near(s[1], 2.25 / 5.25, 1e-4, "A at the new weight")
	near(s[2], 1 / 5.25, 1e-4, "B narrowed")

	-- Focusing another pane ends the zoom in Tern, so it widens at once.
	w.zoom(tab, true)
	w.focus(p[2])
	near(w.shares(tab)[2], 2.25 / 5.25, 1e-4, "B widened after the focus unzoomed the tab")
end)

case("Min columns 4 -> 5 evens a widened 4-column tab elsewhere", function()
	local w = window()
	local t1, p1 = w.tab(w.columns(4))
	w.advance(POLL)
	near(w.shares(t1)[1], 0.4, 1e-4, "tab 1 widened")
	local _, p2 = w.tab(w.columns(2))
	w.focus(p2[1])
	w.advance(POLL)

	w.widgetAction("width", "columns", "more")
	near(w.shares(t1)[1], 0.4, 1e-4, "tab 1 still widened at Min columns 4")
	w.widgetAction("width", "columns", "more")
	same(w.widths(t1), { 54, 54, 54, 54 }, "tab 1 evened")
	w.focus(p1[2])
	same(w.widths(t1), { 54, 54, 54, 54 }, "tab 1 stays even under Min columns 5")
end)

case("Min columns 4 -> 5 evens a zoomed widened tab once it is unzoomed", function()
	local w = window()
	local t1, p1 = w.tab(w.columns(4))
	w.advance(POLL)
	local widened = w.widths(t1)
	local _, p2 = w.tab(w.columns(2))
	w.focus(p2[1])
	w.advance(POLL)
	w.zoom(t1, true)

	w.widgetAction("width", "columns", "more")
	w.widgetAction("width", "columns", "more")
	same(w.widths(t1), widened, "zoomed tab untouched")

	w.zoom(t1, false)
	w.focus(p1[1])
	same(w.widths(t1), { 54, 54, 54, 54 }, "evened after unzoom")
end)

case("Toggle off evens widened rows in every tab, plugin column kept; on widens again", function()
	local w = window()
	-- Four terminals in 7/10 of the row, a plugin block in the rest: Tern's own even would give it 1/5.
	local t1, p1 = w.tab({ "right", w.columns(4), "p", 0.7 })
	local t2, p2 = w.tab(w.columns(4))
	w.focus(p2[1])
	w.advance(POLL)
	w.focus(p1[1])
	local plugin = w.widths(t1)[5]
	eq(plugin, cells(0.3), "plugin column width")
	near(w.shares(t1)[1], 0.7 * 2 / 5, 1e-4, "tab 1 widened beside the plugin column")
	near(w.shares(t2)[1], 0.4, 1e-4, "tab 2 widened")

	w.run("toggle")
	eq(w.toasts[#w.toasts].title, "Focus widen off; rows evened", "toast")
	eq(w.widgetText("width"), "Off", "widget text")
	local even = cells(0.7 / 4)
	same(w.widths(t1), { even, even, even, even, plugin }, "tab 1 evened")
	same(w.widths(t2), { 54, 54, 54, 54 }, "tab 2 evened")
	w.focus(p1[2])
	w.advance(POLL * 3)
	same(w.widths(t1), { even, even, even, even, plugin }, "off: focus changes nothing")

	w.run("toggle")
	near(w.shares(t1)[2], 0.7 * 2 / 5, 1e-4, "on: B widened again at once")
	eq(w.widths(t1)[5], plugin, "plugin column still at its width")
end)

case("Nested dividers: each is set directly, order and the plugin column's share kept", function()
	local w = window()
	-- (A | B) | ((C | D) | P): no single pane moves the root divider. P has a fifth of the row.
	local tab, p = w.tab({ "right", { "right", "t", "t" }, { "right", { "right", "t", "t" }, "p", 0.6 } })
	near(w.shares(tab)[5], 0.2, 1e-6, "plugin share before")
	w.advance(POLL)
	same(w.order(tab), p, "columns keep their order")
	eq(w.focused(), p[1], "focus stays on A")
	local s = w.shares(tab)
	near(s[5], 0.2, 1e-4, "plugin share after")
	near(s[1], 0.8 * 2 / 5, 1e-4, "A widened")
	for i = 2, 4 do
		near(s[i], 0.8 / 5, 1e-4, `column {i}`)
	end
	eq(w.widths(tab)[5], cells(0.2), "plugin width in cells")
end)

case("Stacked columns widen too, their panes keeping their heights", function()
	local w = window()
	-- (A | (B / C)) | ((D / E) | F): four columns, two of them stacked, B and D above the middle.
	local tab, p = w.tab({ "right", { "right", "t", { "down", "t", "t", 0.7 } }, { "right", { "down", "t", "t", 0.3 }, "t" } })
	w.advance(POLL)
	local s = w.shares(tab)
	near(s[1], 0.4, 1e-4, "A widened")
	for i = 2, 6 do
		near(s[i], 0.2, 1e-4, `pane {i}`)
	end
	w.focus(p[4])
	s = w.shares(tab)
	near(s[4], 0.4, 1e-4, "D's column widened")
	near(s[5], 0.4, 1e-4, "E beside it, in the same column")
	near(s[1], 0.2, 1e-4, "A narrowed")
	local h = w.heights(tab)
	near(h[2], 0.7, 1e-4, "B's height kept")
	near(h[4], 0.3, 1e-4, "D's height kept")
end)

case("Min columns 3 -> 4 evens a dragged 3-column tab, which auto-evens again", function()
	local w = window()
	local tab, p = w.tab(w.columns(3))
	w.advance(POLL)
	w.drag(p[1], 0.6)
	w.widgetAction("width", "columns", "more")
	same(w.widths(tab), { 72, 72, 72 }, "evened by the raised threshold")
	w.close(p[3], p[2])
	same(w.widths(tab), { 108, 108 }, "even again after a pane closed")
end)

case("Tern 1.0.1 without set_ratio: one notice, nothing widened or evened", function()
	current = H.new({ source = SOURCE, manifest = MANIFEST, linked = true, old = true })
	local w = current
	local tab, p = w.tab(w.columns(4))
	w.advance(POLL * 3)
	w.focus(p[2])
	same(w.widths(tab), { 108, 54, 27, 27 }, "row as opened: each split at a half")
	local t2, q = w.tab(w.columns(3))
	w.advance(POLL)
	w.close(q[3], q[2])
	w.split(q[2])
	same(w.widths(t2), { 108, 54, 54 }, "3 panes not auto-evened")
	w.run("toggle")
	eq(w.toasts[#w.toasts].title, "Focus widen off", "toggle off claims no evening")
	eq(#w.toasts, 2, "one notice, then the toggle")
	eq(w.toasts[1].title, "Focus widen needs Tern 1.0.2 or later", "notice")
end)

case("Wider and Narrower apply at once and a later poll leaves them", function()
	local w = window()
	local tab = w.tab(w.columns(4))
	w.advance(POLL)
	w.run("wider")
	local wider = { cells(2.25 / 5.25), cells(1 / 5.25), cells(1 / 5.25), cells(1 / 5.25) }
	same(w.widths(tab), wider, "wider at once")
	w.advance(POLL * 4)
	same(w.widths(tab), wider, "wider after polls")
	near(w.shares(tab)[1], 2.25 / 5.25, 1e-4, "wider share after polls")

	w.run("narrower")
	w.run("narrower")
	local narrower = { cells(1.75 / 4.75), cells(1 / 4.75), cells(1 / 4.75), cells(1 / 4.75) }
	same(w.widths(tab), narrower, "narrower at once")
	w.advance(POLL * 4)
	same(w.widths(tab), narrower, "narrower after polls")
end)

case("The poll keeps running after a check raises", function()
	local w = window()
	local tab, p = w.tab(w.columns(4))
	w.advance(POLL)
	-- The focus event's check and the next poll's both raise; the poll after them widens C.
	w.failKv(2)
	w.focus(p[3])
	w.advance(POLL)
	eq(#w.errors, 2, "both checks raised")
	near(w.shares(tab)[1], 0.4, 1e-4, "nothing moved while checks raised")
	w.advance(POLL)
	near(w.shares(tab)[3], 0.4, 1e-4, "the next poll widened C")
	table.clear(w.errors)
end)

-- The real manifest at a fixed version, so the expected notices don't change with each release.
local manifest100, versions = string.gsub(MANIFEST, '\nversion = "[^"]+"', '\nversion = "1.0.0"')
assert(versions == 1, "plugin.toml: no `version = \"…\"` line after the first")
local RELEASE = '{"tag_name":"v1.1.0","html_url":"https://github.com/materemias/tern-focus-widen/releases/tag/v1.1.0","body":null}'
local OK = { status = 200, body = RELEASE, headers = {} }

case("Update check: a failure retries in an hour, a success waits a day", function()
	local w = window(false, manifest100)
	eq(w.hasCommand("update"), true, "installed copy offers Update")
	w.advance(10000)
	eq(#w.fetches, 1, "first check 10 s after start")
	w.respond(1, { status = 500, body = "", headers = {} })
	w.advance(5 * TICK)
	eq(#w.fetches, 1, "no retry 50 min after the failure")
	w.advance(TICK)
	eq(#w.fetches, 2, "retried an hour after the failure")

	w.respond(2, OK)
	eq(#w.toasts, 1, "one notice")
	eq(w.toasts[1].title, "Focus widen 1.1.0 is out (you have 1.0.0)", "notice")
	-- The next tick comes 10 min later: with this skew, one second short of a day after the check.
	w.skew(24 * 3600 - 600 - 1)
	w.advance(TICK)
	eq(#w.fetches, 2, "no check within the day")
	w.advance(TICK)
	eq(#w.fetches, 3, "checked again after a day")
	w.respond(3, OK)
	eq(#w.toasts, 1, "the same version is not announced twice")

	w.run("release-notes")
	eq(w.opened[1], "https://github.com/materemias/tern-focus-widen/releases/tag/v1.1.0", "What's new opens the release")
end)

case("Update check: an answer no window heard retries in an hour", function()
	local w = window(false, manifest100)
	w.advance(10000)
	w.respond(1, OK, false)
	eq(#w.toasts, 0, "no window, no notice")
	w.advance(5 * TICK)
	eq(#w.fetches, 1, "no retry 50 min later")
	w.advance(TICK)
	eq(#w.fetches, 2, "retried an hour later")
	w.respond(2, OK)
	eq(#w.toasts, 1, "announced once a window hears it")
end)

case("Update check: a linked copy never checks", function()
	local w = window(true, manifest100)
	w.advance(10000 + 3 * TICK)
	w.skew(3 * 24 * 3600)
	w.advance(TICK)
	eq(#w.fetches, 0, "no fetch")
	eq(w.hasCommand("update"), false, "no Update command")
end)

local failed = 0
for _, c in cases do
	current = nil
	local ok, err = pcall(c.run)
	if ok and current and #current.errors > 0 then
		ok, err = false, "callback raised: " .. current.errors[1]
	end
	if ok then
		print("ok   " .. c.name)
	else
		failed += 1
		print("FAIL " .. c.name .. "\n     " .. tostring(err))
	end
end
print(`{#cases - failed}/{#cases} passed`)
if failed > 0 then
	error(`{failed} case(s) failed`, 0)
end
