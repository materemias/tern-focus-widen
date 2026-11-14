--!strict
-- Focus widen: in a tab with MIN_COLUMNS or more side-by-side columns, the focused column gets
-- `weight` shares of the width and every other column one share, but never more than MAX_SHARE of
-- the row. Columns holding only a plugin block (the agents dashboard) keep their width and don't
-- count toward MIN_COLUMNS.
--
-- The plugin API reads split ratios but resizes in cells, and `cx.layout:resize` scales the
-- lever pane's side of a split by cells / that side's width at the last frame (stale until the
-- next frame, so repeated moves compound). Each divider gets a one-cell nudge that measures this
-- rate, then one move computed from it.

local MIN_COLUMNS = 4
local MAX_SHARE = 0.5
local DEFAULT_WEIGHT = 2
local WEIGHT_STEP = 0.25
local MAX_WEIGHT = 4
local POLL_MS = 150
local DEAD_BAND = 1 -- cells; a divider closer than this to its target stays put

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

-- The outermost run of side-by-side splits around `pane` with MIN_COLUMNS countable columns, and
-- its path of child indices from `n`.
local function findGroup(n: Tree, pane: number, fixed: (Tree) -> boolean, path: { number }): (Tree?, { number })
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
		if focusCol and count >= MIN_COLUMNS and not fixed(focusCol) then
			return n, path
		end
	end
	for i = 1, 2 do
		local child = n[i]
		if child and contains(child, pane) then
			local sub = table.clone(path)
			table.insert(sub, i)
			return findGroup(child, pane, fixed, sub)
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

-- Per tab, the width in cells of the run last resized, measured by a nudge. It only gates moves
-- under DEAD_BAND; after a window resize the threshold is off by the resize factor until the next
-- nudge measures it again.
local runCells: { [number]: number } = {}

local function widen(cx: any, normalized: boolean?)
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
	local group, groupPath = findGroup(layout.root, pane, fixed, {})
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
		widen(cx, true)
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
	local w = weight()
	local focusShare = math.min(free * w / (others + w), MAX_SHARE)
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
		-- Each widen rounds to whole cells again, so chasing a remainder under a cell would move a
		-- divider by a cell on every revisit. Skip those, before the nudge once the width is known.
		local known = runCells[tab]
		local close = known ~= nil and math.abs(want - now) * (a + b) * known < DEAD_BAND
		if lever and not close and math.abs(want - now) > 1e-3 then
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
					-- One cell is `rate` of the side, so the run spans about this many cells.
					runCells[tab] = 1 / (math.abs(rate) * side(now) * (a + b))
					if (side(want) / side(now) - 1) / rate < DEAD_BAND then
						-- Undone in the same frame: no visible move, no pty resize.
						cx.layout:resize(lever, "right", -step)
					else
						local cells = math.round((side(want) / side(moved) - 1) / rate * step)
						if cells ~= 0 then
							cx.layout:resize(lever, "right", cells)
						end
					end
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
		local sig = tostring(cx.session:focused()) .. ":" .. #cx.session:panes()
		if sig ~= seen then
			seen = sig
			widen(cx)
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

local function rewiden()
	seen = ""
end

tern.command({
	id = "toggle",
	title = "Focus widen: Toggle",
	run = function(cx)
		local on = not enabled()
		tern.kv.set("enabled", on)
		if on then
			rewiden()
		else
			local pane = cx.session:focused()
			local tab = pane and cx.session:tab_of(pane)
			if tab then
				cx.layout:even(tab)
			end
		end
		cx:toast("info", if on then "Focused column widens in tabs with 4+ columns" else "Focus widen off; columns evened")
	end,
})

local function setWeight(cx: any, w: number)
	w = math.clamp(w, 1, MAX_WEIGHT)
	tern.kv.set("weight", w)
	cx:toast("info", string.format("Focused column: %.2f× the others (at most half the row)", w))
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

-- A timer rather than `window_start`: that hook fires once per window, not again after a plugin reload.
tern.timer(0, poll)
