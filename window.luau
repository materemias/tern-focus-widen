--!strict
-- Widen the focused column from the configured number of columns. Plugin-only
-- columns keep their width and don't count. Cap the focus at half the row at 4+.
--
-- The plugin API reads split ratios but resizes in cells, and `cx.layout:resize` scales the
-- lever pane's side of a split by cells / that side's width at the last frame (stale until the
-- next frame, so repeated moves compound). Each divider gets a one-cell nudge that measures this
-- rate, then one move computed from it.
--
-- Auto-even: a tab of EVEN_MIN to EVEN_MAX tiled panes gets equal shares whenever it gains or
-- loses a pane, unless a divider in it was dragged by hand. A dragged tab stays as it is until it
-- is even again (dragged back, Tern's even, or "Focus widen: Even tab") or leaves that pane range.
-- Tabs holding a plugin block are skipped.

local DEFAULT_COLUMNS = 4
local MAX_SHARE = 0.5
local DEFAULT_WEIGHT = 2
local WEIGHT_STEP = 0.25
local MAX_WEIGHT = 4
local POLL_MS = 150
local EVEN_MIN, EVEN_MAX = 2, 3
local EVEN_TOLERANCE = 0.02 -- of a split; a divider this close to even counts as evened

type Tree = { pane: number?, split: string?, ratio: number?, [number]: Tree }

-- Optional API fields arrive as tern.json.null.
local function val(x: any): any
	if x == nil or x == tern.json.null then
		return nil
	end
	return x
end

local function enabled(): boolean
	return tern.kv.get("enabled") ~= false
end

local function minColumns(): number
	local n = tern.kv.get("minColumns")
	return if type(n) == "number" and n >= 2 and n % 1 == 0 then n else DEFAULT_COLUMNS
end

local function weight(): number
	local w = tern.kv.get("weight")
	return if type(w) == "number" and w >= 1 then w else DEFAULT_WEIGHT
end

local function isRow(n: Tree): boolean
	return val(n.split) == "right"
end

local function ratio(n: Tree): number
	return val(n.ratio) or 0.5
end

local function contains(n: Tree, pane: number): boolean
	local p = val(n.pane)
	if p then
		return p == pane
	end
	return (n[1] ~= nil and contains(n[1], pane)) or (n[2] ~= nil and contains(n[2], pane))
end

-- Columns of a run of side-by-side splits (every maximal non-row subtree, left to right) with
-- their current share of the run's width.
local function flatten(n: Tree, share: number, out: { { node: Tree, share: number } })
	if isRow(n) then
		local r = ratio(n)
		flatten(n[1], share * r, out)
		flatten(n[2], share * (1 - r), out)
	else
		table.insert(out, { node = n, share = share })
	end
	return out
end

-- The outermost run of side-by-side splits around `pane` with enough countable columns, and
-- its path of child indices from `n`.
local function findGroup(n: Tree, pane: number, fixed: (Tree) -> boolean, path: { number }, minimum: number): (Tree?, { number })
	if val(n.pane) then
		return nil, path
	end
	if isRow(n) then
		local count, focusCol = 0, nil
		for _, c in flatten(n, 1, {}) do
			if not fixed(c.node) then
				count += 1
			end
			if contains(c.node, pane) then
				focusCol = c.node
			end
		end
		if focusCol and count >= minimum and not fixed(focusCol) then
			return n, path
		end
	end
	for i = 1, 2 do
		local child = n[i]
		if child and contains(child, pane) then
			local sub = table.clone(path)
			table.insert(sub, i)
			return findGroup(child, pane, fixed, sub, minimum)
		end
	end
	return nil, path
end

-- A pane whose nearest side-by-side split is `n`'s parent: reached through stacked splits only.
local function direct(n: Tree): number?
	local p = val(n.pane)
	if p then
		return p
	end
	if isRow(n) then
		return nil
	end
	return direct(n[1]) or direct(n[2])
end

-- The pane that moves divider `n`: `cx.layout:resize` moves a pane's nearest side-by-side divider,
-- `dir` being where the divider goes. Nil when both sides start with side-by-side splits.
local function handle(n: Tree): number?
	return direct(n[1]) or direct(n[2])
end

local function reachable(n: Tree): boolean
	if not isRow(n) then
		return true
	end
	return handle(n) ~= nil and reachable(n[1]) and reachable(n[2])
end

-- Per tab, what auto-even last saw: the pane count (0 outside the 2-3 range), the split ratios,
-- and whether a divider was dragged since. Kept in `tern.kv` under one key per tab and read fresh
-- each time, so a reload or Tern update keeps it and windows (which share the store) don't
-- overwrite each other's tabs.
type EvenState = { n: number, sig: string, manual: boolean }
local OUTSIDE: EvenState = { n = 0, sig = "", manual = false }

local function getEven(tab: number): EvenState?
	local v = tern.kv.get("even:" .. tostring(tab))
	if type(v) ~= "table" then
		return nil
	end
	return { n = v.n, sig = v.sig, manual = v.manual }
end

local function setEven(tab: number, st: EvenState?)
	tern.kv.set("even:" .. tostring(tab), st)
end

local function isPlugin(cx: any, p: number): boolean
	local info = cx.session:pane(p)
	return info ~= nil and val(info.kind) == "plugin"
end

local function leaves(n: Tree, out: { number }): { number }
	local p = val(n.pane)
	if p then
		table.insert(out, p)
	else
		leaves(n[1], out)
		leaves(n[2], out)
	end
	return out
end

local function splitRatios(n: Tree, out: { number }): { number }
	if not val(n.pane) then
		table.insert(out, ratio(n))
		splitRatios(n[1], out)
		splitRatios(n[2], out)
	end
	return out
end

local function signature(rs: { number }): string
	local parts = {}
	for i, r in rs do
		parts[i] = string.format("%.4f", r)
	end
	return table.concat(parts, ",")
end

-- Columns (or rows) `n` spans along `axis`: Tern's `even` gives each split's sides this many shares,
-- so `A | (B / C)` evens to one half and `A | B | C` to thirds.
local function span(n: Tree, axis: string): number
	if val(n.pane) then
		return 1
	end
	if val(n.split) == axis then
		return span(n[1], axis) + span(n[2], axis)
	end
	return math.max(span(n[1], axis), span(n[2], axis))
end

-- Whether every split is within EVEN_TOLERANCE of what `even` would set: Tern's own even, or a
-- divider dragged back by eye.
local function isEven(n: Tree): boolean
	if val(n.pane) then
		return true
	end
	local axis = val(n.split)
	local a, b = span(n[1], axis), span(n[2], axis)
	return math.abs(ratio(n) - a / (a + b)) <= EVEN_TOLERANCE and isEven(n[1]) and isEven(n[2])
end

local function evenTab(cx: any, tab: number, n: number)
	cx.layout:even(tab)
	setEven(tab, { n = n, sig = signature(splitRatios(cx.session:layout(tab).root, {})), manual = false })
end

-- Runs on every poll: a drag shows up as changed ratios at an unchanged pane count. A tab dragged
-- back to even counts as not dragged again.
local function autoEven(cx: any)
	local pane = cx.session:focused()
	local tab = pane and cx.session:tab_of(pane)
	local layout = tab and cx.session:layout(tab)
	if not layout or layout.zoomed then
		return
	end
	local panes = leaves(layout.root, {})
	local n = #panes
	local plugin = false
	for _, p in panes do
		plugin = plugin or isPlugin(cx, p)
	end
	local st = getEven(tab)
	if n < EVEN_MIN or n > EVEN_MAX or plugin then
		if not st or st.n ~= 0 then
			setEven(tab, OUTSIDE)
		end
		return
	end
	local rs = splitRatios(layout.root, {})
	local sig = signature(rs)
	if not st then
		-- Never seen: Tern opens every split at exactly one half, so anything else was dragged.
		local untouched = true
		for _, r in rs do
			untouched = untouched and r == 0.5
		end
		if untouched then
			evenTab(cx, tab, n)
		else
			setEven(tab, { n = n, sig = sig, manual = not isEven(layout.root) })
		end
	elseif st.manual or st.n == n then
		if sig ~= st.sig then
			setEven(tab, { n = n, sig = sig, manual = not isEven(layout.root) })
		end
	else
		evenTab(cx, tab, n)
	end
end

local function widen(cx: any, minimum: number, w: number, normalized: boolean?, previous: number?)
	local pane = cx.session:focused()
	local tab = pane and cx.session:tab_of(pane)
	local layout = tab and cx.session:layout(tab)
	if not layout or layout.zoomed then
		return
	end
	local function fixed(c: Tree): boolean
		local p = val(c.pane)
		local info = p and cx.session:pane(p)
		return info ~= nil and val(info.kind) == "plugin"
	end
	local group, groupPath = findGroup(layout.root, pane, fixed, {}, minimum)
	if not group and previous and previous < minimum then
		-- Release only a row that just fell below the threshold.
		group, groupPath = findGroup(layout.root, pane, fixed, {}, previous)
		minimum, w = previous, 1
	end
	if not group then
		return
	end

	-- A divider no pane reaches gets fixed by rebuilding the run as a chain, each column split off
	-- the previous one (visual order kept). `move` takes single panes, so a run with stacked columns
	-- is left alone: an immovable divider would push the focused column past MAX_SHARE.
	local columns = flatten(group, 1, {})
	if not reachable(group) then
		for _, c in columns do
			if normalized or not val(c.node.pane) then
				return
			end
		end
		for i = 2, #columns do
			cx.layout:move(columns[i].node.pane, columns[i - 1].node.pane, "right", { focus = false })
		end
		widen(cx, minimum, w, true)
		return
	end

	-- Fixed columns keep their share; the rest share the remainder by weight, the focused one capped.
	local free, others = 1, 0
	for _, c in columns do
		if fixed(c.node) then
			free -= c.share
		elseif not contains(c.node, pane) then
			others += 1
		end
	end
	local focusShare = free * w / (others + w)
	if others >= 3 then
		focusShare = math.min(focusShare, MAX_SHARE)
	end
	local target: { [Tree]: number } = {}
	for _, c in columns do
		target[c.node] = if fixed(c.node)
			then c.share
			elseif contains(c.node, pane) then focusShare
			else (free - focusShare) / others
	end
	local function sum(n: Tree): number
		return target[n] or (sum(n[1]) + sum(n[2]))
	end

	local function liveRatio(path: { number }): number
		local n = cx.session:layout(tab).root
		for _, i in path do
			n = n[i]
		end
		return ratio(n)
	end
	-- Outermost divider first: moving it rescales the inner splits, whose shares assume it moved.
	local function apply(n: Tree, path: { number })
		if target[n] then
			return
		end
		local lever = handle(n)
		local a, b = sum(n[1]), sum(n[2])
		local want, now = a / (a + b), liveRatio(path)
		if lever and math.abs(want - now) > 1e-5 then
			-- The lever's side: the ratio left of the divider, the rest right of it.
			local leftSide = direct(n[1]) == lever
			local function side(r: number): number
				return if leftSide then r else 1 - r
			end
			local step = if want > now then 1 else -1
			if cx.layout:resize(lever, "right", step) then
				local moved = liveRatio(path)
				local rate = side(moved) / side(now) - 1 -- the side's relative growth for `step`
				if math.abs(rate) > 1e-6 then
					-- Fractional, not rounded to whole cells: Tern rounds the finished layout to
					-- cells, and a divider left short of its share by a rounded move shifts every
					-- column nested behind it, resizing panes whose share never changed.
					cx.layout:resize(lever, "right", (side(want) / side(moved) - 1) / rate * step)
				end
			end
		end
		for i = 1, 2 do
			local sub = table.clone(path)
			table.insert(sub, i)
			apply(n[i], sub)
		end
	end
	apply(group, groupPath)
end

-- Re-widens when the focused pane or the pane count changes, so a divider dragged by hand stays
-- until then. Tern's `focus` and pane events start it at once; the poll catches anything they miss
-- (Tern 0.5.1 skipped `focus` for keyboard moves between columns), at up to POLL_MS of lag.
local seen = ""

local function check(cx: any)
	if cx and enabled() then
		autoEven(cx)
		local sig = tostring(cx.session:focused()) .. ":" .. #cx.session:panes()
		if sig ~= seen then
			seen = sig
			widen(cx, minColumns(), weight())
		end
	end
end

local function poll(cx: any)
	check(cx)
	tern.timer(POLL_MS, poll)
end

for _, event in { "focus", "pane_created", "pane_closed" } do
	tern.on(event, function(_, cx)
		check(cx)
	end)
end

tern.on("tab_closed", function(ev)
	if getEven(ev.tab) then
		setEven(ev.tab, nil)
	end
end)

local function rewiden()
	seen = ""
end

tern.command({
	id = "toggle",
	title = "Focus widen: Toggle",
	run = function(cx)
		local on = not enabled()
		tern.kv.set("enabled", on)
		tern.chrome.refresh()
		if on then
			rewiden()
		else
			local pane = cx.session:focused()
			local tab = pane and cx.session:tab_of(pane)
			if tab then
				cx.layout:even(tab)
			end
		end
		cx:toast("info", if on then `Focus widen on from {minColumns()} columns` else "Focus widen off; columns evened")
	end,
})

tern.command({
	id = "even",
	title = "Focus widen: Even tab",
	run = function(cx)
		local pane = cx.session:focused()
		local tab = pane and cx.session:tab_of(pane)
		local layout = tab and cx.session:layout(tab)
		if layout then
			-- Clears a drag: with 2-3 panes the tab is evened again when it gains or loses one.
			evenTab(cx, tab, #leaves(layout.root, {}))
			cx:toast("info", "Tab evened; auto-even is back on for it")
		end
	end,
})

local function setWeight(cx: any, w: number, quiet: boolean?)
	w = math.clamp(w, 1, MAX_WEIGHT)
	tern.kv.set("weight", w)
	tern.chrome.refresh()
	if not quiet then
		cx:toast("info", string.format("Focused column: %.2f× (half-row cap at 4+ columns)", w))
	end
	rewiden()
end

tern.command({
	id = "wider",
	title = "Focus widen: Wider focused column",
	run = function(cx)
		setWeight(cx, weight() + WEIGHT_STEP)
	end,
})

tern.command({
	id = "narrower",
	title = "Focus widen: Narrower focused column",
	run = function(cx)
		setWeight(cx, weight() - WEIGHT_STEP)
	end,
})

local buttons = { { id = "less", label = "−" }, { id = "more", label = "+" } }
tern.chrome.widget("width", {
	name = "Focus widen",
	icon = "columns",
	render = function()
		local n = minColumns()
		local factor = string.format("%.2f×", weight())
		return {
			text = if enabled() then `{n}+ · {factor}` else "Off",
			card = {
				{ id = "columns", label = "Min columns", text = tostring(n), actions = buttons },
				{ id = "weight", label = "Focus width", text = factor, actions = buttons },
				{ text = "Half-row cap at 4+ columns", tone = "muted" },
			},
		}
	end,
})

tern.on("widget_action", function(ev, cx)
	if ev.widget ~= "width" then
		return false
	end
	local delta = if ev.act == "more" then 1 else -1
	if ev.row == "weight" then
		setWeight(cx, weight() + delta * WEIGHT_STEP, true)
	elseif ev.row == "columns" then
		local old = minColumns()
		local minimum = math.max(2, old + delta)
		tern.kv.set("minColumns", minimum)
		tern.chrome.refresh()
		if enabled() and minimum ~= old then
			widen(cx, minimum, weight(), false, old)
		end
	end
	return true
end)

-- A timer rather than `window_start`: that hook fires once per window, not again after a plugin reload.
tern.timer(0, poll)
