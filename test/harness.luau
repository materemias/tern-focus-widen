-- A fake Tern window for window.luau: a fresh `tern` global and `cx` per `new()`, the plugin's source
-- run against them with `loadstring`. The split tree follows Tern's own model in
-- app/tern/src/layout.rs (cited per function below) closely enough that ratios and column widths
-- come out as Tern computes them. Deliberate simplifications:
-- - Pane widths in cells are the pane's share of the tab times `TAB_COLS`, floored (Tern's grid fits
--   whole cells; padding, borders and pixel rounding are ignored). A terminal's `cols`, which
--   `cx.layout:resize` reads, is refreshed only by `frame()`: once before a batch of events is handed
--   to the plugin and once after it, and after each command, widget action and timer callback.
--   Within one plugin call it is stale, as in Tern until the next frame. A zoomed tab's focused
--   terminal fills the tab. Plugin panes have no terminal, so resize uses 80 x 24 for them
--   (plugins/cx/layout.rs resize).
-- - `focus` fires only when the focused pane changes (session.rs `touch`); focusing another pane of
--   a zoomed tab, or moving a pane in it, unzooms it (session.rs `focus`, `move_pane`).
-- - The floor is `MIN_COLS` x `MIN_ROWS` cells (view/stage.rs floor) without the pane header height.
-- - New panes come only from an explicit split (layout.rs `split_in`, at one half); Tern's automatic
--   placement (`Node::place`, which can even a run as it inserts) is not modelled.
-- - No depth limit (`keep_shallow`), floats, spaces, hosts or cross-tab moves; one window.
-- - Ratios are stored as f32, as Tern's `Split::ratio` is; arithmetic around them runs in f64.

local TAB_COLS, TAB_ROWS = 216, 60
local MIN_COLS, MIN_ROWS = 12, 3 -- view/stage.rs
local MIN_RATIO = 0.1 -- layout.rs
-- Float noise on a share must not drop a whole cell: covers the plugin's own 1e-5 ratio tolerance.
local CELL_EPS = 0.01

local H = {}

-- A share of the tab's width (or height, with `total`) in whole cells.
function H.cells(share: number, total: number?): number
	return math.max(1, math.floor(share * (total or TAB_COLS) + CELL_EPS))
end
local cellsOf = H.cells

local function f32(x: number): number
	return (string.unpack("f", string.pack("f", x)))
end

local NULL = setmetatable({}, { __tostring = function()
	return "null"
end })

-- tern.kv stores JSON: tables are copied in and out, so the plugin never shares one with the store.
local function deepCopy(v: any): any
	if type(v) ~= "table" or v == NULL then
		return v
	end
	local out = {}
	for k, x in v do
		out[k] = deepCopy(x)
	end
	return out
end

-- A minimal JSON decoder for fetch bodies: objects, arrays, strings (no \u escapes), numbers,
-- booleans; null members are dropped, as tern.json.decode drops them.
local function decode(s: string): any
	local i = 1
	local function ws()
		i = string.find(s, "[^ \t\r\n]", i) or #s + 1
	end
	local value
	function value(): any
		ws()
		local c = string.sub(s, i, i)
		if c == "{" then
			i += 1
			local t = {}
			ws()
			if string.sub(s, i, i) == "}" then
				i += 1
				return t
			end
			while true do
				local k = value()
				ws()
				assert(string.sub(s, i, i) == ":", "json: expected ':'")
				i += 1
				local v = value()
				if v ~= NULL then
					t[k] = v
				end
				ws()
				local d = string.sub(s, i, i)
				i += 1
				if d == "}" then
					return t
				end
				assert(d == ",", "json: expected ','")
			end
		elseif c == "[" then
			i += 1
			local t = {}
			ws()
			if string.sub(s, i, i) == "]" then
				i += 1
				return t
			end
			while true do
				table.insert(t, value())
				ws()
				local d = string.sub(s, i, i)
				i += 1
				if d == "]" then
					return t
				end
				assert(d == ",", "json: expected ','")
			end
		elseif c == '"' then
			local j = i + 1
			local out = {}
			while true do
				local ch = string.sub(s, j, j)
				assert(ch ~= "", "json: unterminated string")
				if ch == '"' then
					break
				elseif ch == "\\" then
					local e = string.sub(s, j + 1, j + 1)
					table.insert(out, ({ n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" })[e] or e)
					j += 2
				else
					table.insert(out, ch)
					j += 1
				end
			end
			i = j + 1
			return table.concat(out)
		elseif string.sub(s, i, i + 3) == "true" then
			i += 4
			return true
		elseif string.sub(s, i, i + 4) == "false" then
			i += 5
			return false
		elseif string.sub(s, i, i + 3) == "null" then
			i += 4
			return NULL
		end
		local num = string.match(s, "^-?%d+%.?%d*[eE]?[-+]?%d*", i)
		assert(num and num ~= "", "json: unexpected input at " .. i)
		i += #num
		return tonumber(num)
	end
	local v = value()
	ws()
	assert(i > #s, "json: trailing input")
	return if v == NULL then nil else v
end

---------------------------------------------------------------------------------------------------
-- Split tree (layout.rs). A node is a leaf `{ pane = id }` or a split
-- `{ id, axis = "right"|"down", ratio, a, b }`; rects are fractions of the tab.

local function isSplit(n): boolean
	return n.axis ~= nil
end

-- layout.rs `cut`
local function cut(r, axis: string, ratio: number)
	if axis == "right" then
		local w = r.w * ratio
		return { x = r.x, y = r.y, w = w, h = r.h }, { x = r.x + w, y = r.y, w = r.w - w, h = r.h }
	end
	local h = r.h * ratio
	return { x = r.x, y = r.y, w = r.w, h = h }, { x = r.x, y = r.y + h, w = r.w, h = r.h - h }
end

-- layout.rs `extent`
local function extent(r, axis: string): number
	return if axis == "right" then r.w else r.h
end

local FULL = { x = 0, y = 0, w = 1, h = 1 }

-- layout.rs `Node::lay_out`: every pane's rect, in reading order.
local function layOut(n, area, out)
	if isSplit(n) then
		local a, b = cut(area, n.axis, n.ratio)
		layOut(n.a, a, out)
		layOut(n.b, b, out)
	else
		table.insert(out, { pane = n.pane, rect = area })
	end
	return out
end

local function contains(n, pane: number): boolean
	if isSplit(n) then
		return contains(n.a, pane) or contains(n.b, pane)
	end
	return n.pane == pane
end

-- view/stage.rs `floor` (header height left out) through layout.rs `Floor::new`.
local FLOOR = { right = MIN_COLS / TAB_COLS, down = MIN_ROWS / TAB_ROWS }

-- layout.rs `Node::least`
local function least(n, axis: string): number
	if not isSplit(n) then
		return FLOOR[axis]
	elseif n.axis == axis then
		return least(n.a, axis) + least(n.b, axis)
	end
	return math.max(least(n.a, axis), least(n.b, axis))
end

-- layout.rs `Split::bounds`
local function bounds(s, ext: number): (number, number)
	local a, b = least(s.a, s.axis), least(s.b, s.axis)
	local lo, hi = a / ext, 1 - b / ext
	if ext <= 0 or lo >= hi then
		local r = if a + b > 0 then a / (a + b) else 0.5
		return r, r
	end
	local mlo, mhi = math.max(lo, MIN_RATIO), math.min(hi, 1 - MIN_RATIO)
	if mlo <= mhi then
		return mlo, mhi
	end
	return lo, hi
end

-- layout.rs `Split::fit` / `Node::fit_in`
local fitIn
local function fitSplit(s, area)
	local lo, hi = bounds(s, extent(area, s.axis))
	s.ratio = f32(math.clamp(s.ratio, lo, hi))
	local a, b = cut(area, s.axis, s.ratio)
	fitIn(s.a, a)
	fitIn(s.b, b)
end
function fitIn(n, area)
	if isSplit(n) then
		fitSplit(n, area)
	end
end

-- layout.rs `Node::set_ratio_in`
local function setRatioIn(n, area, split: number, ratio: number): boolean
	if not isSplit(n) then
		return false
	end
	if n.id == split then
		n.ratio = f32(ratio)
		fitSplit(n, area)
		return true
	end
	local a, b = cut(area, n.axis, n.ratio)
	return setRatioIn(n.a, a, split, ratio) or setRatioIn(n.b, b, split, ratio)
end

local function findSplit(n, split: number)
	if not isSplit(n) then
		return nil
	end
	if n.id == split then
		return n
	end
	return findSplit(n.a, split) or findSplit(n.b, split)
end

-- layout.rs `Node::nearest_split`: the deepest split along `axis` on the path to `pane`.
local function nearestSplit(n, pane: number, axis: string): number?
	if not isSplit(n) then
		return nil
	end
	local child = if contains(n.a, pane) then n.a elseif contains(n.b, pane) then n.b else nil
	if not child then
		return nil
	end
	return nearestSplit(child, pane, axis) or (if n.axis == axis then n.id else nil)
end

local AXIS = { left = "right", right = "right", up = "down", down = "down" }
local FORWARD = { right = true, down = true }
local OPPOSITE = { left = "right", right = "left", up = "down", down = "up" }

-- layout.rs `Node::resize`
local function resizeTree(root, pane: number, dir: string, step: number): boolean
	local split = nearestSplit(root, pane, AXIS[dir])
	if not split then
		return false
	end
	local delta = if FORWARD[dir] then step else -step
	return setRatioIn(root, FULL, split, f32(findSplit(root, split).ratio + delta))
end

-- layout.rs `Node::weight`
local function weight(n, axis: string): number
	if isSplit(n) and n.axis == axis then
		return weight(n.a, axis) + weight(n.b, axis)
	end
	return 1
end

-- layout.rs `Node::equalize_in`
local function equalizeIn(n, area)
	if not isSplit(n) then
		return
	end
	local a, b = weight(n.a, n.axis), weight(n.b, n.axis)
	local lo, hi = bounds(n, extent(area, n.axis))
	n.ratio = f32(math.clamp(a / (a + b), lo, hi))
	local ra, rb = cut(area, n.axis, n.ratio)
	equalizeIn(n.a, ra)
	equalizeIn(n.b, rb)
end

-- `*self = other` for a node table.
local function become(n, other)
	table.clear(n)
	for k, v in other do
		n[k] = v
	end
end

-- layout.rs `Node::remove`: the split holding `pane` collapses into its other child.
local function remove(n, pane: number): boolean
	if not isSplit(n) then
		return false
	end
	local keep = if n.a.pane == pane then n.b elseif n.b.pane == pane then n.a else nil
	if not keep then
		return remove(n.a, pane) or remove(n.b, pane)
	end
	become(n, keep)
	return true
end

-- layout.rs `Node::insert_in` (and `split_in`, the same for `right`/`down`): a new split at 0.5.
local function insertIn(n, target: number, pane: number, split: number, dir: string): boolean
	if not isSplit(n) then
		if n.pane ~= target then
			return false
		end
		local a, b = { pane = target }, { pane = pane }
		if not FORWARD[dir] then
			a, b = b, a
		end
		become(n, { id = split, axis = AXIS[dir], ratio = 0.5, a = a, b = b })
		return true
	end
	return insertIn(n.a, target, pane, split, dir) or insertIn(n.b, target, pane, split, dir)
end

-- plugins/cx/layout_ext.rs `tree_table`: what `cx.session:layout(tab).root` returns.
local function treeTable(n)
	if isSplit(n) then
		return { split = n.axis, ratio = n.ratio, treeTable(n.a), treeTable(n.b) }
	end
	return { pane = n.pane }
end

---------------------------------------------------------------------------------------------------

function H.new(opts: { source: string, manifest: string, linked: boolean? })
	local w = {
		errors = {}, -- raised by timer callbacks and handlers, as Tern logs them
		toasts = {},
		opened = {},
		fetches = {},
	}
	local ids = 0
	local function nextId(): number
		ids += 1
		return ids
	end
	local panes = {} -- id -> { kind, cols, rows }
	local tabs = {} -- in order: { id, root, zoomed, focus }
	local focused: number? = nil
	local announced: number? = nil -- the focus the plugin last heard of
	local kv = {}
	local kvFailures = 0
	local timers = {} -- { due, seq, fn }
	local seq = 0
	local nowMs = 0
	local skew = 0
	local T0 = 1_766_000_000
	local handlers = {}
	local commands = {}
	local widgets = {}
	local plugin = { dir = "/plugins/focuswiden" }

	local function tabOf(pane: number)
		for _, t in tabs do
			if contains(t.root, pane) then
				return t
			end
		end
		return nil
	end
	local function tabById(id: number)
		for _, t in tabs do
			if t.id == id then
				return t
			end
		end
		return nil
	end
	local function rectOf(pane: number)
		local t = tabOf(pane)
		if not t then
			return nil
		end
		for _, r in layOut(t.root, FULL, {}) do
			if r.pane == pane then
				return r.rect
			end
		end
		return nil
	end

	-- What the next frame does: every terminal's grid fits its pane again (a zoomed pane, the tab).
	local function frame()
		for _, t in tabs do
			for _, r in layOut(t.root, FULL, {}) do
				local p = panes[r.pane]
				if p.kind ~= "plugin" then
					local rect = if t.zoomed and r.pane == t.focus then FULL else r.rect
					p.cols, p.rows = cellsOf(rect.w, TAB_COLS), cellsOf(rect.h, TAB_ROWS)
				end
			end
		end
	end

	-- session.rs `focus`: zoom holds only while its pane keeps focus.
	local function setFocus(pane: number)
		local t = tabOf(pane)
		if t.focus ~= pane then
			t.zoomed = false
		end
		t.focus = pane
		focused = pane
	end

	local session = {}
	function session:focused(): number?
		return focused
	end
	function session:layout(tab: number)
		local t = tabById(tab)
		if not t then
			return nil
		end
		return { tab = t.id, root = treeTable(t.root), focus = t.focus, zoomed = t.zoomed, floats = {} }
	end
	function session:pane(p: number)
		local info = panes[p]
		return info and { id = p, kind = info.kind }
	end
	function session:tab_of(p: number): number?
		local t = tabOf(p)
		return t and t.id
	end
	function session:tabs()
		local out = {}
		for i, t in tabs do
			table.insert(out, { id = t.id, pane = t.focus, position = i, panes = #layOut(t.root, FULL, {}) })
		end
		return out
	end

	local layout = {}
	-- plugins/cx/layout.rs `resize`: `cells` of the pane's own cells, read from its terminal's grid.
	function layout:resize(pane: number, side: string, cells: number): boolean
		if cells < 0 then
			side = OPPOSITE[side]
		end
		local t = tabOf(pane)
		local rect = rectOf(pane)
		if not t or not rect then
			return false
		end
		local p = panes[pane]
		local cols, rows = 80, 24
		if p.kind ~= "plugin" then
			cols, rows = p.cols, p.rows
		end
		local share, count = rect.w, cols
		if AXIS[side] == "down" then
			share, count = rect.h, rows
		end
		return resizeTree(t.root, pane, side, f32(math.abs(cells) * share / math.max(count, 1)))
	end
	-- plugins/cx/layout.rs `move` -> session.rs `move_pane` for an edge in one tab: layout.rs
	-- `Node::move_pane` (remove, then insert at 0.5), the tab unzoomed, the moved pane focused unless
	-- `focus = false`.
	function layout:move(pane: number, target: number, side: string, mopts: { focus: boolean? }?): boolean
		local from, to = tabOf(pane), tabOf(target)
		if pane == target or not from or not to or from ~= to then
			return false
		end
		local ok = remove(from.root, pane) and insertIn(from.root, target, pane, nextId(), side)
		if ok then
			from.zoomed = false
			if not (mopts and mopts.focus == false) then
				setFocus(pane)
			end
		end
		return ok
	end
	-- session.rs `equalize` -> layout.rs `Node::equalize`
	function layout:even(tab: number)
		local t = tabById(tab)
		if t then
			equalizeIn(t.root, FULL)
		end
	end

	local cx = { session = session, layout = layout }
	function cx:toast(level: string, title: string, body: string?)
		table.insert(w.toasts, { level = level, title = title, body = body })
	end
	function cx:open(url: string)
		table.insert(w.opened, url)
	end

	local function call(fn, ...)
		local ok, err = pcall(fn, ...)
		if not ok then
			table.insert(w.errors, tostring(err))
		end
	end

	-- Hands `events` ({ name, ev } pairs) to the plugin after one frame, a `focus` added when the
	-- focused pane changed, then frames again; repeats while the plugin itself moved focus.
	local function deliver(events: { { any } })
		for _ = 1, 4 do
			if focused ~= announced then
				announced = focused
				table.insert(events, { "focus", { pane = focused, tab = focused and tabOf(focused).id } })
			end
			if #events == 0 then
				return
			end
			frame()
			for _, e in events do
				for _, fn in handlers[e[1]] or {} do
					call(fn, e[2], cx)
				end
			end
			frame()
			events = {}
		end
		error("focus keeps moving")
	end

	-- A command, widget action or timer callback: run, then a frame and any focus it moved.
	local function hook(fn, ...)
		call(fn, ...)
		frame()
		deliver({})
	end

	local tern = {
		json = {
			null = NULL,
			decode = decode,
		},
		kv = {
			get = function(key: string): any
				if kvFailures > 0 then
					kvFailures -= 1
					error("kv: store unavailable")
				end
				return deepCopy(kv[key])
			end,
			set = function(key: string, value: any)
				kv[key] = deepCopy(value)
			end,
		},
		timer = function(ms: number, fn)
			seq += 1
			table.insert(timers, { due = nowMs + ms, seq = seq, fn = fn })
		end,
		on = function(event: string, fn)
			handlers[event] = handlers[event] or {}
			table.insert(handlers[event], fn)
		end,
		command = function(spec)
			commands[spec.id] = spec
		end,
		chrome = {
			widget = function(id: string, spec)
				widgets[id] = spec
			end,
			refresh = function() end,
		},
		fetch = function(url: string, fopts, cb)
			table.insert(w.fetches, { url = url, opts = fopts, cb = cb })
		end,
		process = {
			run = function()
				error("tern.process.run: no case runs a process")
			end,
		},
		fs = {
			exists = function(path: string): boolean
				return opts.linked == true and path == plugin.dir .. "/.git"
			end,
			read = function(path: string): string
				if path == plugin.dir .. "/plugin.toml" then
					return opts.manifest
				end
				error("no such file: " .. path)
			end,
		},
		getenv = function(name: string): string?
			return if name == "HOME" then "/home/tester" else nil
		end,
		plugin = plugin,
		runtime = { os = "linux" },
	}
	local fakeOs = setmetatable({
		time = function(): number
			return T0 + skew + nowMs // 1000
		end,
	}, { __index = os })

	local chunk = assert(loadstring(opts.source, "window.luau"))
	setfenv(chunk, setmetatable({ tern = tern, os = fakeOs }, { __index = getfenv(0) }))
	chunk()

	-- Test controls ----------------------------------------------------------------------------

	-- A tab from a spec: `"t"` / `"p"` for a terminal / plugin pane, `{ "right"|"down", a, b, ratio? }`
	-- for a split (default 0.5). Returns the tab id and its pane ids in reading order. Unless `focus`
	-- is false its first pane has focus. Either way the tab was already there: no event fires.
	function w.tab(spec, focus: boolean?): (number, { number })
		local list = {}
		local function build(s)
			if type(s) == "string" then
				local id = nextId()
				panes[id] = { kind = if s == "p" then "plugin" else "terminal", cols = 80, rows = 24 }
				table.insert(list, id)
				return { pane = id }
			end
			local a = build(s[2])
			local b = build(s[3])
			return { id = nextId(), axis = s[1], ratio = f32(s[4] or 0.5), a = a, b = b }
		end
		local root = build(spec)
		local t = { id = nextId(), root = root, zoomed = false, focus = list[1] }
		table.insert(tabs, t)
		if focus ~= false then
			focused, announced = list[1], list[1]
		end
		frame()
		return t.id, list
	end

	-- `n` columns as panes split off one after another: `t | (t | (t | ...))`.
	function w.columns(n: number)
		local function chain(i)
			if i == n then
				return "t"
			end
			return { "right", "t", chain(i + 1) }
		end
		return chain(1)
	end

	-- Focus moves to `pane` (its tab comes forward).
	function w.focus(pane: number)
		setFocus(pane)
		deliver({})
	end

	-- `split right|down` on `pane`: a new pane beside it at half its area, focused.
	function w.split(pane: number, dir: string?): number
		local id = nextId()
		panes[id] = { kind = "terminal", cols = 80, rows = 24 }
		insertIn(tabOf(pane).root, pane, id, nextId(), dir or "right")
		setFocus(id)
		deliver({ { "pane_created", { pane = id } } })
		return id
	end

	-- Closes `pane`; focus goes to `nextFocus` (default: the first pane left in its tab).
	function w.close(pane: number, nextFocus: number?)
		local t = tabOf(pane)
		remove(t.root, pane)
		panes[pane] = nil
		if t.focus == pane then
			t.focus = layOut(t.root, FULL, {})[1].pane
		end
		if focused == pane or nextFocus then
			setFocus(nextFocus or t.focus)
		end
		deliver({ { "pane_closed", { pane = pane } } })
	end

	-- A divider dragged by hand: the deepest side-by-side split whose left side holds `pane` gets
	-- `ratio`, clamped as Tern clamps a drag. No event fires.
	function w.drag(pane: number, ratio: number)
		local t = tabOf(pane)
		local function find(n)
			if not isSplit(n) then
				return nil
			end
			local inner = find(n.a) or find(n.b)
			if inner then
				return inner
			end
			if n.axis == "right" and contains(n.a, pane) then
				return n
			end
			return nil
		end
		local s = assert(find(t.root), "no divider to drag")
		setRatioIn(t.root, FULL, s.id, ratio)
		frame()
	end

	-- Zooms the tab's focused pane, or back. No event fires.
	function w.zoom(tab: number, on: boolean)
		tabById(tab).zoomed = on
		frame()
	end

	-- Runs every timer due within the next `ms`, in due order, each callback with a `cx`.
	function w.advance(ms: number)
		local target = nowMs + ms
		while true do
			table.sort(timers, function(a, b)
				return if a.due == b.due then a.seq < b.seq else a.due < b.due
			end)
			local first = timers[1]
			if not first or first.due > target then
				break
			end
			table.remove(timers, 1)
			nowMs = first.due
			hook(first.fn, cx)
		end
		nowMs = target
	end

	-- The wall clock jumps by `seconds` (a sleeping machine): no timer runs for it.
	function w.skew(seconds: number)
		skew += seconds
	end

	function w.run(id: string)
		hook(assert(commands[id], "no command " .. id).run, cx)
	end
	function w.hasCommand(id: string): boolean
		return commands[id] ~= nil
	end

	function w.widgetAction(widget: string, row: string, act: string)
		deliver({ { "widget_action", { widget = widget, row = row, act = act } } })
	end
	function w.widgetText(id: string): string
		return widgets[id].render().text
	end

	-- The next `n` reads of tern.kv raise.
	function w.failKv(n: number)
		kvFailures = n
	end

	-- Answers fetch `i` (1-based) with `result`; `withCx` false: no window heard it.
	function w.respond(i: number, result, withCx: boolean?)
		hook(w.fetches[i].cb, result, if withCx == false then nil else cx)
	end

	function w.focused(): number?
		return focused
	end

	-- A tab's panes in reading order, with each one's share of the tab's width and those in cells.
	function w.order(tab: number): { number }
		local out = {}
		for _, r in layOut(tabById(tab).root, FULL, {}) do
			table.insert(out, r.pane)
		end
		return out
	end
	function w.shares(tab: number): { number }
		local out = {}
		for _, r in layOut(tabById(tab).root, FULL, {}) do
			table.insert(out, r.rect.w)
		end
		return out
	end
	function w.widths(tab: number): { number }
		local out = {}
		for i, s in w.shares(tab) do
			out[i] = cellsOf(s)
		end
		return out
	end

	return w
end

return H
