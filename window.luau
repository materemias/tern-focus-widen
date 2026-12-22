--!strict
-- Widen the focused column from the configured number of columns. Plugin-only
-- columns keep their width and don't count. Cap the focus at half the row at 4+.
-- Each divider gets its ratio from `cx.layout:set_ratio` (Tern 1.0.2).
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
local POLL_MS = 1000
local EVEN_MIN, EVEN_MAX = 2, 3
local EVEN_TOLERANCE = 0.02 -- of a split; a divider this close to even counts as evened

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

local function isRow(n: TabTree): boolean
	return val(n.split) == "right"
end

local function ratio(n: TabTree): number
	return val(n.ratio) or 0.5
end

local function contains(n: TabTree, pane: number): boolean
	local p = val(n.pane)
	if p then
		return p == pane
	end
	return (n[1] ~= nil and contains(n[1], pane)) or (n[2] ~= nil and contains(n[2], pane))
end

-- Columns of a run of side-by-side splits (every maximal non-row subtree, left to right) with
-- their current share of the run's width.
local function flatten(n: TabTree, share: number, out: { { node: TabTree, share: number } })
	if isRow(n) then
		local r = ratio(n)
		flatten(n[1], share * r, out)
		flatten(n[2], share * (1 - r), out)
	else
		table.insert(out, { node = n, share = share })
	end
	return out
end

-- Whether `n` holds only plugin blocks: such a column keeps its width and doesn't count.
local function pluginOnly(n: TabTree): boolean
	if val(n.pane) then
		return val(n.kind) == "plugin"
	end
	return pluginOnly(n[1]) and pluginOnly(n[2])
end

-- The outermost run of side-by-side splits around `pane` with enough countable columns.
local function findGroup(n: TabTree, pane: number, minimum: number): TabTree?
	if val(n.pane) then
		return nil
	end
	if isRow(n) then
		local count, focusCol = 0, nil
		for _, c in flatten(n, 1, {}) do
			if not pluginOnly(c.node) then
				count += 1
			end
			if contains(c.node, pane) then
				focusCol = c.node
			end
		end
		if focusCol and count >= minimum and not pluginOnly(focusCol) then
			return n
		end
	end
	for i = 1, 2 do
		local child = n[i]
		if child and contains(child, pane) then
			return findGroup(child, pane, minimum)
		end
	end
	return nil
end

-- Per tab, what auto-even last saw: the pane count (0 outside the 2-3 range) and whether a
-- divider was dragged since. Kept in `tern.kv` under one key per tab and read fresh each time, so
-- a reload or Tern update keeps it and windows (which share the store) don't overwrite each
-- other's tabs.
type EvenState = { n: number, manual: boolean }
local OUTSIDE: EvenState = { n = 0, manual = false }

local function getEven(tab: number): EvenState?
	local v = tern.kv.get("even:" .. tostring(tab))
	if type(v) ~= "table" then
		return nil
	end
	return { n = v.n, manual = v.manual == true }
end

local function setEven(tab: number, st: EvenState?)
	tern.kv.set("even:" .. tostring(tab), st)
end

local function hasPlugin(n: TabTree): boolean
	if val(n.pane) then
		return val(n.kind) == "plugin"
	end
	return hasPlugin(n[1]) or hasPlugin(n[2])
end

-- `pane`'s tab and that tab's layout; nil when there is none.
local function tabLayout(cx: any, pane: number?): (any, any)
	local tab = pane and cx.session:tab_of(pane)
	return tab, tab and cx.session:layout(tab)
end

local function leaves(n: TabTree, out: { number }): { number }
	local p = val(n.pane)
	if p then
		table.insert(out, p)
	else
		leaves(n[1], out)
		leaves(n[2], out)
	end
	return out
end

local function splitRatios(n: TabTree, out: { number }): { number }
	if not val(n.pane) then
		table.insert(out, ratio(n))
		splitRatios(n[1], out)
		splitRatios(n[2], out)
	end
	return out
end

-- Columns (or rows) `n` spans along `axis`, as Tern's `even` weighs each split's sides: a subtree
-- split the other way counts as one, so `A | (B / C)` evens to halves and `A | B | C` to thirds.
local function span(n: TabTree, axis: string?): number
	if val(n.split) == axis then
		return span(n[1], axis) + span(n[2], axis)
	end
	return 1
end

-- Whether every split is within EVEN_TOLERANCE of what `even` would set: Tern's own even, or a
-- divider dragged back by eye.
local function isEven(n: TabTree): boolean
	if val(n.pane) then
		return true
	end
	local axis = val(n.split)
	local a, b = span(n[1], axis), span(n[2], axis)
	return math.abs(ratio(n) - a / (a + b)) <= EVEN_TOLERANCE and isEven(n[1]) and isEven(n[2])
end

local function evenTab(cx: any, tab: number, n: number)
	cx.layout:even(tab)
	setEven(tab, { n = n, manual = false })
end

-- Evens the focused tab when its pane count changed, unless a divider in it was dragged.
local function autoEven(cx: any)
	local tab, layout = tabLayout(cx, cx.session:focused())
	if not layout or layout.zoomed then
		return
	end
	local n = #leaves(layout.root, {})
	local st = getEven(tab)
	if n < EVEN_MIN or n > EVEN_MAX or hasPlugin(layout.root) then
		if not st or st.n ~= 0 then
			setEven(tab, OUTSIDE)
		end
		return
	end
	if not st then
		-- Never seen: Tern opens every split at exactly one half, so anything else was dragged.
		local untouched = true
		for _, r in splitRatios(layout.root, {}) do
			untouched = untouched and r == 0.5
		end
		if untouched then
			evenTab(cx, tab, n)
		else
			setEven(tab, { n = n, manual = not isEven(layout.root) })
		end
	elseif st.n ~= n then
		if st.manual then
			setEven(tab, { n = n, manual = not isEven(layout.root) })
		else
			evenTab(cx, tab, n)
		end
	end
end

-- `cx.layout:set_ratio` came with Tern 1.0.2: an older Tern gets one notice per load, no widening.
local support: boolean? = nil
local function supported(cx: any): boolean
	if support == nil then
		local ok, f = pcall(function()
			return cx.layout.set_ratio
		end)
		support = ok and f ~= nil
		if not support then
			cx:toast("warning", "Focus widen needs Tern 1.0.2 or later", "It changes nothing until Tern is updated")
		end
	end
	return support == true
end

-- Widens `pane`'s column in its row. `releaseOnly`: act only on a row that fell below `minimum`
-- from `previous`, evening it. False only when nothing could act: no layout, the tab is zoomed,
-- or Tern is too old.
local function widen(cx: any, pane: number?, minimum: number, w: number, previous: number?, releaseOnly: boolean?): boolean
	local tab, layout = tabLayout(cx, pane)
	if not pane or not layout or layout.zoomed or not supported(cx) then
		return false
	end
	local group = findGroup(layout.root, pane, minimum)
	if group and releaseOnly then
		return true
	end
	if not group and previous and previous < minimum then
		-- Release only a row that just fell below the threshold.
		group = findGroup(layout.root, pane, previous)
		minimum, w = previous, 1
	end
	if not group then
		return true
	end

	-- Fixed columns keep their share; the rest share the remainder by weight, the focused one capped.
	local columns = flatten(group, 1, {})
	local free, others = 1, 0
	for _, c in columns do
		if pluginOnly(c.node) then
			free -= c.share
		elseif not contains(c.node, pane) then
			others += 1
		end
	end
	local focusShare = free * w / (others + w)
	if others >= 3 then
		focusShare = math.min(focusShare, MAX_SHARE)
	end
	local target: { [TabTree]: number } = {}
	for _, c in columns do
		target[c.node] = if pluginOnly(c.node)
			then c.share
			elseif contains(c.node, pane) then focusShare
			else (free - focusShare) / others
	end
	local function sum(n: TabTree): number
		return target[n] or (sum(n[1]) + sum(n[2]))
	end

	-- Outermost split first: setting one fits the splits inside it to Tern's minimum pane size,
	-- so below a split that was set every split is set too, its old ratio no longer to be trusted.
	local changed = false
	local function apply(n: TabTree, forced: boolean)
		if target[n] then
			return
		end
		local a, b = sum(n[1]), sum(n[2])
		local want = a / (a + b)
		if forced or math.abs(want - ratio(n)) > 1e-5 then
			cx.layout:set_ratio(tab, val(n.id) :: number, want)
			forced, changed = true, true
		end
		apply(n[1], forced)
		apply(n[2], forced)
	end
	apply(group, false)
	-- `set_ratio` sends no `split_resized`: a dragged tab this left even counts as not dragged.
	local st = if changed then getEven(tab) else nil
	if st and st.manual then
		local now = cx.session:layout(tab)
		if now and isEven(now.root) then
			setEven(tab, { n = st.n, manual = false })
		end
	end
	return true
end

-- Re-widens when the focused pane or its tab's tiled pane count changes, so a divider dragged by
-- hand stays until then. Tern's focus, pane and zoom events start it at once; the poll catches a
-- pane count that changed without one, as when a pane is parked or moved to another tab.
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
		widen(cx, p, minimum, 1, old, true)
	end
	return true
end

local function check(cx: any, force: boolean?)
	if cx and enabled() and supported(cx) then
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

-- `float_moved` covers a float docked by drag, which changes the tiled pane count.
for _, event in { "focus", "pane_created", "pane_closed", "zoom_changed", "float_moved" } do
	tern.on(event, function(_, cx)
		check(cx)
	end)
end

-- A divider the user moved (dragged, a resize chord, Even out splits); `set_ratio` and `even`
-- calls, the plugin's own, don't send this. A tab moved back to even counts as not dragged. The
-- count comes from the layout, as a pane parked or moved away since sent no event.
tern.on("split_resized", function(ev, cx)
	local layout = cx.session:layout(ev.tab)
	if not layout then
		return
	end
	local n = #leaves(layout.root, {})
	if n < EVEN_MIN or n > EVEN_MAX or hasPlugin(layout.root) then
		return
	end
	local manual = not isEven(layout.root)
	local st = getEven(ev.tab)
	if not st or st.n ~= n or st.manual ~= manual then
		setEven(ev.tab, { n = n, manual = manual })
	end
end)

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
		local zoomed, can = false, supported(cx)
		if on then
			check(cx, true)
		elseif can then
			-- Weight 1 evens every row widen works on; unlike Tern's even, plugin columns keep their
			-- width and stacked panes their heights.
			local minimum = minColumns()
			for _, t in cx.session:tabs() do
				local layout = cx.session:layout(t.id)
				if layout and layout.zoomed then
					zoomed = true
				elseif layout then
					for _, p in leaves(layout.root, {}) do
						widen(cx, p, minimum, 1)
					end
				end
			end
		end
		cx:toast(
			"info",
			if on
				then `Focus widen on from {minColumns()} columns`
				elseif not can then "Focus widen off"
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
