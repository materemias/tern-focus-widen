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

-- `pane`'s tab and that tab's layout; nil when there is none.
local function tabLayout(cx: any, pane: number?): (any, any)
	local tab = pane and cx.session:tab_of(pane)
	return tab, tab and cx.session:layout(tab)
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

-- Columns (or rows) `n` spans along `axis`, as Tern's `even` weighs each split's sides: a subtree
-- split the other way counts as one, so `A | (B / C)` evens to halves and `A | B | C` to thirds.
local function span(n: Tree, axis: string): number
	if val(n.split) == axis then
		return span(n[1], axis) + span(n[2], axis)
	end
	return 1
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
	local tab, layout = tabLayout(cx, cx.session:focused())
	if not layout or layout.zoomed then
		return
	end
	local panes = leaves(layout.root, {})
	local n = #panes
	-- Pane kinds cost a call each, so only a count in range asks for them.
	local outside = n < EVEN_MIN or n > EVEN_MAX
	if not outside then
		for _, p in panes do
			if isPlugin(cx, p) then
				outside = true
				break
			end
		end
	end
	local st = getEven(tab)
	if outside then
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

-- Widens `pane`'s column in its row. `shares`: the fixed columns' shares from before a rebuild.
-- `releaseOnly`: act only on a row that fell below `minimum` from `previous`, evening it.
-- False only when nothing could act: no layout, or the tab is zoomed.
local function widen(cx: any, pane: number?, minimum: number, w: number, normalized: boolean?, previous: number?, shares: { [number]: number }?, releaseOnly: boolean?): boolean
	local tab, layout = tabLayout(cx, pane)
	if not pane or not layout or layout.zoomed then
		return false
	end
	local function fixed(c: Tree): boolean
		local p = val(c.pane)
		return p ~= nil and isPlugin(cx, p)
	end
	local group, groupPath = findGroup(layout.root, pane, fixed, {}, minimum)
	if group and releaseOnly then
		return true
	end
	if not group and previous and previous < minimum then
		-- Release only a row that just fell below the threshold.
		group, groupPath = findGroup(layout.root, pane, fixed, {}, previous)
		minimum, w = previous, 1
	end
	if not group then
		return true
	end

	-- A divider no pane reaches gets fixed by rebuilding the run as a chain, each column split off
	-- the previous one (visual order kept). `move` takes single panes, so a run with stacked columns
	-- is left alone: an immovable divider would push the focused column past MAX_SHARE.
	local columns = flatten(group, 1, {})
	if not reachable(group) then
		-- `move` opens each new split at one half, so the plugin columns' shares are taken first.
		local before: { [number]: number } = {}
		for _, c in columns do
			local p = val(c.node.pane)
			if normalized or not p then
				return true
			end
			if fixed(c.node) then
				before[p] = c.share
			end
		end
		for i = 2, #columns do
			cx.layout:move(columns[i].node.pane, columns[i - 1].node.pane, "right", { focus = false })
		end
		return widen(cx, pane, minimum, w, true, nil, before)
	end

	-- Fixed columns keep their share; the rest share the remainder by weight, the focused one capped.
	local function fixedShare(c: { node: Tree, share: number }): number
		return shares and shares[val(c.node.pane)] or c.share
	end
	local free, others = 1, 0
	for _, c in columns do
		if fixed(c.node) then
			free -= fixedShare(c)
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
			then fixedShare(c)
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
	-- Auto-even reads changed ratios at an unchanged pane count as a drag, and leaves a dragged tab
	-- alone when it gains or loses a pane: these ratios are ours, not a drag.
	local st = getEven(tab)
	if st and st.n >= EVEN_MIN and st.n <= EVEN_MAX and not st.manual then
		setEven(tab, { n = st.n, sig = signature(splitRatios(cx.session:layout(tab).root, {})), manual = false })
	end
	return true
end

-- Re-widens when the focused pane or its tab's tiled pane count changes, so a divider dragged by
-- hand stays until then. Tern's `focus` and pane events start it at once; the poll is there for
-- what has no event, chiefly a divider dragged by hand, which auto-even must notice.
local seen = ""

-- Raising Min columns evens the rows that fell below it, in every tab. A zoomed tab can't be
-- changed, so its lowest old threshold waits in `release:<tab>` until it is unzoomed.
local function release(cx: any, tab: number, layout: any, minimum: number, old: number): boolean
	if layout.zoomed then
		local pending = tern.kv.get("release:" .. tostring(tab))
		tern.kv.set("release:" .. tostring(tab), if type(pending) == "number" then math.min(pending, old) else old)
		return false
	end
	for _, p in leaves(layout.root, {}) do
		widen(cx, p, minimum, 1, true, old, nil, true)
	end
	return true
end

local function check(cx: any, force: boolean?)
	if cx and enabled() then
		autoEven(cx)
		local pane = cx.session:focused()
		local tab, layout = tabLayout(cx, pane)
		local pending = tab and tern.kv.get("release:" .. tostring(tab))
		if type(pending) == "number" and layout and not layout.zoomed then
			tern.kv.set("release:" .. tostring(tab), nil)
			release(cx, tab, layout, minColumns(), pending)
			seen = ""
		end
		local sig = if layout then `{pane}:{#leaves(layout.root, {})}` else ""
		if force or sig ~= seen then
			-- Left unconsumed when widen couldn't act (zoomed), so it applies once it can.
			seen = if widen(cx, pane, minColumns(), weight()) then sig else ""
		end
	end
end

-- Re-armed first, so a raising kv read, session call or budget trip does not end the polling.
local function poll(cx: any)
	tern.timer(POLL_MS, poll)
	check(cx)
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
	tern.kv.set("release:" .. tostring(ev.tab), nil)
end)

tern.command({
	id = "toggle",
	title = "Focus widen: Toggle",
	run = function(cx)
		local on = not enabled()
		tern.kv.set("enabled", on)
		tern.chrome.refresh()
		local zoomed = false
		if on then
			seen = "" -- widens at the next poll
		else
			-- Weight 1 evens every row widen works on; unlike Tern's even, plugin columns keep their
			-- width and stacked panes their heights.
			local minimum = minColumns()
			for _, t in cx.session:tabs() do
				local layout = cx.session:layout(t.id)
				if layout and layout.zoomed then
					zoomed = true
				elseif layout then
					for _, p in leaves(layout.root, {}) do
						widen(cx, p, minimum, 1, true)
					end
				end
			end
		end
		cx:toast(
			"info",
			if on
				then `Focus widen on from {minColumns()} columns`
				elseif zoomed then "Focus widen off; rows evened, except in zoomed tabs"
				else "Focus widen off; rows evened"
		)
	end,
})

tern.command({
	id = "even",
	title = "Focus widen: Even tab",
	run = function(cx)
		local tab, layout = tabLayout(cx, cx.session:focused())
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
	check(cx, true)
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
			} :: { WidgetCardRow },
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
			-- Every tab: rows widened under the old threshold may fall below the new one.
			local w = weight()
			for _, t in cx.session:tabs() do
				local layout = cx.session:layout(t.id)
				if layout and (minimum < old or release(cx, t.id, layout, minimum, old)) then
					widen(cx, t.pane, minimum, w)
				end
			end
		end
	end
	return true
end)

-- Updates, only for a copy installed with `tern plugin install`: one linked with `tern plugin link`
-- is a git checkout (an install never copies `.git`), which its owner updates with git, and
-- `--force` never replaces a linked copy anyway. At most once a day (an hour after a failed ask),
-- across windows, ask GitHub for the latest release, and toast a newer one once per version; the
-- palette's "Focus widen: Update" installs it, except on iOS, where plugins come from the Files
-- app and nothing runs a process.
local DAY_S = 24 * 60 * 60
local RETRY_S = 60 * 60
local TICK_MS = 10 * 60 * 1000 -- the timer's period; the stamp in `tern.kv` decides whether a tick asks
local SOURCE = "github.com/materemias/tern-focus-widen"
local UPDATE_TITLE = "Focus widen: Update"
local CAN_INSTALL = tern.runtime.os ~= "ios"

-- This copy's manifest `version`; nil when it can't be read.
local manifestRead, manifest = pcall(tern.fs.read, tern.plugin.dir .. "/plugin.toml")
local current: string? = if manifestRead then string.match(manifest, '\nversion = "([^"]+)"') else nil

local function semver(v: string): { number }?
	local a, b, c = string.match(v, "^v?(%d+)%.(%d+)%.(%d+)$")
	if a == nil then
		return nil
	end
	return { tonumber(a) :: number, tonumber(b) :: number, tonumber(c) :: number }
end

-- Whether release `a` is newer than `b`; false when either isn't `X.Y.Z` (a prerelease tag included).
local function isNewer(a: string, b: string): boolean
	local x, y = semver(a), semver(b)
	if x == nil or y == nil then
		return false
	end
	for i = 1, 3 do
		if x[i] ~= y[i] then
			return x[i] > y[i]
		end
	end
	return false
end

-- The last release GitHub named, kept so "What's new" can open its page after the toast is gone.
type Latest = { version: string, url: string? }

local function newerRelease(): Latest?
	local have, k = current, tern.kv.get("updateLatest")
	if have == nil or type(k) ~= "table" or type(k.version) ~= "string" or not isNewer(k.version, have) then
		return nil
	end
	return { version = k.version, url = if type(k.url) == "string" then k.url else nil }
end

local function checkForUpdate()
	local have = current
	if have == nil then
		return
	end
	local now = os.time()
	local checked = tern.kv.get("updateCheckedAt")
	if type(checked) == "number" and now - checked < DAY_S then
		return
	end
	-- Set before asking, so the other windows' timers skip this day instead of asking too.
	tern.kv.set("updateCheckedAt", now)
	-- A failed ask, or one no window heard, is retried in an hour instead of a day.
	local function retry()
		tern.kv.set("updateCheckedAt", now - DAY_S + RETRY_S)
	end
	tern.fetch("https://api.github.com/repos/materemias/tern-focus-widen/releases/latest", {
		headers = { Accept = "application/vnd.github+json", ["User-Agent"] = "tern-focus-widen" },
		timeout_ms = 10000,
	}, function(result: FetchResult, cx: WindowCx?)
		if result.status ~= 200 then
			retry()
			return
		end
		-- `tern.json.decode` drops null members, so a release without a page has a nil `html_url`.
		local decoded, body = pcall(tern.json.decode, result.body)
		local tag = decoded and type(body) == "table" and body.tag_name or nil
		if type(tag) ~= "string" then
			return
		end
		local latest = string.gsub(tag, "^v", "")
		local url = body.html_url
		tern.kv.set("updateLatest", { version = latest, url = if type(url) == "string" then url else nil })
		if cx == nil then
			retry()
			return
		end
		if not isNewer(latest, have) or tern.kv.get("updateNotified") == latest then
			return
		end
		tern.kv.set("updateNotified", latest)
		local how = if CAN_INSTALL then `Update: “{UPDATE_TITLE}” in the palette` else "Update it in Tern's plugins folder"
		cx:toast("info", `Focus widen {latest} is out (you have {have})`, how)
	end)
end

--- The `tern` CLI: a window started from the desktop may lack it on its PATH, so where Tern installs it
--- comes first.
local function ternExe(): string
	local home = tern.getenv("HOME") or ""
	for _, path in {
		home .. "/.local/bin/tern",
		"/Applications/Tern.app/Contents/MacOS/tern",
		home .. "/Applications/Tern.app/Contents/MacOS/tern",
	} do
		if tern.fs.exists(path) then
			return path
		end
	end
	return "tern"
end

if not tern.fs.exists(tern.plugin.dir .. "/.git") then
	-- Off the startup path, then every TICK_MS for a window left open, the stamp keeping the asks to
	-- one a day. Re-armed first, so a raising kv read does not end the chain.
	local function schedule(ms: number)
		tern.timer(ms, function()
			schedule(TICK_MS)
			checkForUpdate()
		end)
	end
	schedule(10000)

	-- However this copy was updated (the palette command below, an install by hand), the first window
	-- to load the new release on this machine says so.
	local loaded = tern.kv.get("loadedVersion")
	if current and loaded ~= current then
		tern.kv.set("loadedVersion", current)
		if type(loaded) == "string" then
			local now = current
			tern.timer(0, function(cx: WindowCx?)
				if cx then
					cx:toast("success", `Focus widen updated to {now}`, `It was {loaded}.`)
				end
			end)
		end
	end

	if CAN_INSTALL then
		tern.command({
			id = "update",
			title = UPDATE_TITLE,
			icon = "download",
			run = function(cx: WindowCx)
				cx:toast("info", "Updating Focus widen…", "A newer release says so once it loads")
				-- A successful install reloads this plugin, whose next VM reports it (above); this callback
				-- only hears of a failure, when the old VM is still there.
				local started, err = pcall(function()
					tern.process.run({ ternExe(), "plugin", "install", SOURCE, "--force" }, { timeout_ms = 120000 }, function(result: ProcessResult, done: WindowCx?)
						if done == nil or result.status == 0 then
							return
						end
						local why = if result.timed_out
							then "Timed out after 2 minutes"
							else string.match(result.stderr, "([^\n]+)\n*$")
								or string.match(result.stdout, "([^\n]+)\n*$")
								or `exit {result.status}`
						done:toast("error", "Updating Focus widen failed", why)
					end)
				end)
				if not started then
					-- `run` raises when the CLI can't start, and then never calls back.
					cx:toast("error", "Updating Focus widen failed", tostring(err))
				end
			end,
		})
	end

	tern.command({
		id = "release-notes",
		title = "Focus widen: What's new",
		icon = "info",
		available = function()
			local r = newerRelease()
			return r ~= nil and r.url ~= nil
		end,
		run = function(cx: WindowCx)
			local r = newerRelease()
			if r and r.url then
				cx:open(r.url)
			end
		end,
	})
end

-- A timer rather than `window_start`: that hook fires once per window, not again after a plugin reload.
tern.timer(0, poll)
