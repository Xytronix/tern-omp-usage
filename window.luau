-- Widgets `omp-usage/usage`, `usage-2` …: one per agent pane (omp, claude,
-- codex, copilot, agy) of the shown tab, each centered in the bar under its composer.
-- probe.py does the lookup; this half decides when to run it and draws it.

local REFRESH_MS = 60000 -- age at which a shown pane's numbers are read again
local SETTLE_MS = 10000 -- least age for a read an agent's state change asks for
local TICK_MS = 2000 -- also how soon a grown neighbor in the bar is noticed
local BAR_LIMITS = 3
local GAP = 14 -- px kept clear beside an entry
local LEAST = 230 -- px, with both gaps, below which an entry says too little
local STALE_MS = 1800000 -- omp serves its last report when a provider stops answering

type Limit = {
	label: string,
	short: string,
	used: number,
	exhausted: boolean,
	resetsAt: number?,
	delta: number?,
	lasts: boolean?,
	etaSeconds: number?,
}
type Account = { name: string, current: boolean, limits: { Limit } }
type Usage = {
	error: string?,
	provider: string,
	model: string,
	account: string?,
	plan: string?,
	note: string?, -- why there are no limits
	inferred: boolean?,
	fetchedAt: number?,
	resets: number?,
	limits: { Limit },
	accounts: { Account },
}
type Entry = { title: string, at: number, usage: Usage?, error: string?, failures: number? }
type Pane = { pane: number, title: string, cwd: string, program: string, model: any, host: any }
type Column = { left: number, width: number } -- shares of the tab's width
type Slot = { pane: Pane, focused: boolean }

local entries: { [number]: Entry } = {}
local slots: { [number]: Slot } = {}
local tabs: { [string]: string } = {} -- the card tab each widget shows
local running = false
local placed = "" -- the installed placement sheet
local measuring = false
-- On Windows `python3` is often only the Microsoft Store's placeholder.
local PYTHONS = if tern.runtime.os == "windows" then { { "py", "-3" }, { "python" } } else { { "python3" } }
local shown = "" -- the panes, titles and focus last drawn
local bar_width = 0 -- px; 0 until measured
local busy: { { number } } = {} -- px from the bar's left: where other widgets are
local show_account: boolean = (function()
	local ok, saved = pcall(tern.kv.get, "bar_account")
	if ok and type(saved) == "table" and type(saved.show) == "boolean" then
		return saved.show
	end
	return true
end)()

local function read_config(): { [string]: any }
	local ok, config = pcall(function()
		return tern.json.decode(tern.fs.read(tern.plugin.data .. "/config.json", 65536))
	end)
	return if ok and type(config) == "table" then config else {}
end

-- How many widgets there are. Tern takes them only while the plugin loads.
local SLOTS: number = (function()
	local wanted = read_config().max_entries
	-- NaN fails the comparison.
	return if type(wanted) == "number" and wanted == wanted then math.clamp(math.floor(wanted), 1, 18) else 8
end)()

-- Applies `colors` of config.json over the theme's own.
local function paint()
	local config = read_config()
	local colors = if type(config.colors) == "table" then config.colors else {}
	local vars = {}
	for name, targets in { ok = { "ok" }, warn = { "warn", "warn-mark" }, error = { "bad" } } do
		local color = colors[name]
		-- Only what a color can hold, so a typo can't break out of the rule.
		if type(color) == "string" and color:match("^[%w#%%%.,/ ()%-]+$") then
			table.insert(vars, `--{targets[1]}-ink: {color};`)
			for _, target in targets do
				table.insert(vars, `--{target}: {color};`)
			end
		end
	end
	table.sort(vars)
	local scope = '#widgetbar .wg[data-widget^="omp-usage/"], .wgc[data-widget^="omp-usage/"]'
	tern.css("colors", if #vars > 0 then `{scope} \{ {table.concat(vars, " ")} }` else "")
end

local function entry_of(pane: Pane): Entry?
	local entry = entries[pane.pane]
	return if entry and entry.title == pane.title then entry else nil
end

local function widget_id(index: number): string
	return if index == 1 then "usage" else `usage-{index}`
end

-- Agent panes of the shown tab, left to right, then its floats, and their columns.
local function shown_panes(cx): ({ Pane }, { [number]: Column }, number?)
	local focus = cx.session:focused()
	local tab = focus and cx.session:tab_of(focus)
	local layout = tab and cx.session:layout(tab)
	if not layout then
		return {}, {}, focus
	end
	local ids, columns = {}, {}
	local function add(id: number, column: Column)
		table.insert(ids, id)
		columns[id] = column
	end
	local function walk(tree, left: number, width: number)
		if tree.pane then
			add(tree.pane, { left = left, width = width })
		elseif tree.split == "right" then
			walk(tree[1], left, width * tree.ratio)
			walk(tree[2], left + width * tree.ratio, width * (1 - tree.ratio))
		else
			walk(tree[1], left, width)
			walk(tree[2], left, width)
		end
	end
	if layout.zoomed then
		add(layout.focus, { left = 0, width = 1 })
	else
		walk(layout.root, 0, 1)
		for _, float in layout.floats do
			add(float.pane, columns[float.over])
		end
	end

	local agents, hosts = {}, {}
	for _, agent in cx.agents:list() do
		agents[agent.pane] = agent
	end
	for _, host in cx.hosts:list() do
		if host.kind == "remote" then
			for _, id in host.panes do
				hosts[id] = { name = host.name, address = host.address }
			end
		end
	end
	local panes = {}
	for _, id in ids do
		local info = agents[id] and cx.session:pane(id)
		if info then
			table.insert(panes, {
				pane = id,
				title = info.title,
				cwd = info.cwd or "",
				program = info.program,
				model = agents[id].model or tern.json.null,
				host = hosts[id] or "",
			})
		end
	end
	return panes, columns, focus
end

-- Where this user's session daemon listens, as Tern itself looks for it.
local function daemon_socket(): string?
	local set = tern.getenv("TERN_DAEMON_SOCKET")
	if set and set ~= "" then
		return set
	elseif tern.runtime.os == "windows" then
		local user = tern.getenv("USERNAME")
		return user and "\\\\.\\pipe\\tern-" .. user
	elseif tern.runtime.os == "macos" then
		local base = tern.plugin.data:match("^(.*)/plugin%-data/")
		return base and base .. "/daemon.sock"
	end
	local runtime, config, home = tern.getenv("XDG_RUNTIME_DIR"), tern.getenv("XDG_CONFIG_HOME"), tern.getenv("HOME")
	if runtime and runtime ~= "" then
		return runtime .. "/tern/daemon.sock"
	elseif config and config ~= "" then
		return config .. "/tern/daemon.sock"
	end
	return home and home .. "/.config/tern/daemon.sock"
end

-- Where the bar's other widgets are.
local function measure(cx, done: () -> ())
	local socket = daemon_socket()
	if measuring or socket == nil then
		return
	end
	measuring = true
	local env = { TERN_PANE = string.format("%d", cx.session:focused() or 0), TERN_PANE_SOCKET = socket }
	local query = '#widgetbar, #widgetbar .wg:not([data-plugin="omp-usage"]):not([data-widget="spacer"])'
	local started = pcall(tern.process.run, { "tern", "ctl", "tree", query }, { timeout_ms = 5000, env = env }, function(result)
		measuring = false
		local ok, reply = pcall(tern.json.decode, result.stdout)
		-- No window here shows a remote pane's id: the last measure stands.
		if not ok or not reply.ok then
			return
		end
		local bar, widgets = nil, {}
		for _, node in reply.nodes do
			if node.id == "widgetbar" then
				bar = node.rect
			elseif node.rect[3] > 0 then
				table.insert(widgets, { node.rect[1], node.rect[1] + node.rect[3] })
			end
		end
		if bar == nil then
			return
		end
		for _, widget in widgets do
			widget[1] -= bar[1]
			widget[2] -= bar[1]
		end
		bar_width, busy = bar[3], widgets
		done()
	end)
	measuring = measuring and started
end

-- Which panes the bar's widgets show, and where. Panes whose columns overlap split the
-- bar above them evenly; where that leaves too little room beside other widgets, the
-- last ones give way. The focused pane goes first, and to any free stretch if need be.
local function place(panes: { Pane }, columns: { [number]: Column }, focus: number?, widgets: { number }): { [number]: Slot }
	type Spot = { pane: Pane, column: Column, rank: number, order: number, left: number, share: number, low: number, high: number }
	local spots: { Spot }, depth = {}, {}
	for order, pane in panes do
		local column = columns[pane.pane]
		local at = string.format("%.4f %.4f", column.left, column.width)
		depth[at] = (depth[at] or 0) + 1
		local rank = if pane.pane == focus then 0 else depth[at]
		table.insert(spots, { pane = pane, column = column, rank = rank, order = order, left = 0, share = 0, low = 0, high = 0 })
	end
	table.sort(spots, function(a, b)
		return if a.rank ~= b.rank then a.rank < b.rank else a.order < b.order
	end)
	while #spots > #widgets do
		table.remove(spots)
	end
	for priority, spot in spots do
		spot.rank = priority
	end

	-- The widest free stretch between two points, in px of the bar.
	local function widest(from: number, to: number, taken: { Spot }): (number, number)
		local covered = table.clone(busy)
		for _, spot in taken do
			table.insert(covered, { spot.low, spot.high })
		end
		table.insert(covered, { to, to })
		table.sort(covered, function(a, b)
			return a[1] < b[1]
		end)
		local low, high = from, from
		for _, span_px in covered do
			local stop = math.min(span_px[1], to)
			if stop - from > high - low then
				low, high = from, stop
			end
			from = math.max(from, span_px[2])
		end
		return low, high
	end

	local lost: Spot? = nil
	local settled = false
	while not settled do
		settled = true
		table.sort(spots, function(a, b)
			local x, y = a.column.left + a.column.width / 2, b.column.left + b.column.width / 2
			return if math.abs(x - y) > 0.001 then x < y else a.order < b.order
		end)
		local groups = {}
		for _, spot in spots do
			local group = { left = spot.column.left, right = spot.column.left + spot.column.width, spots = { spot } }
			for at = #groups, 1, -1 do
				local other = groups[at]
				if other.left < group.right - 0.001 and group.left < other.right - 0.001 then
					group.left, group.right = math.min(group.left, other.left), math.max(group.right, other.right)
					group.spots = table.move(group.spots, 1, #group.spots, #other.spots + 1, other.spots)
					table.remove(groups, at)
				end
			end
			table.insert(groups, group)
		end
		for _, group in groups do
			local last, cramped = group.spots[1], false
			for index, spot in group.spots do
				spot.share = (group.right - group.left) / #group.spots
				spot.left = group.left + spot.share * (index - 1)
				spot.low, spot.high = widest(spot.left * bar_width, (spot.left + spot.share) * bar_width, {})
				cramped = cramped or (bar_width > 0 and spot.high - spot.low < LEAST)
				last = if spot.rank > last.rank then spot else last
			end
			if cramped then
				table.remove(spots, table.find(spots, last) :: number)
				lost = if last.pane.pane == focus then last else lost
				settled = false
				break
			end
		end
	end
	if lost then
		lost.low, lost.high = widest(0, bar_width, spots)
		while lost.high - lost.low < LEAST and #spots > 0 do
			local last = 1
			for index, spot in spots do
				last = if spot.rank > spots[last].rank then index else last
			end
			table.remove(spots, last)
			lost.low, lost.high = widest(0, bar_width, spots)
		end
		if lost.high - lost.low >= LEAST then
			table.insert(spots, lost)
		end
	end

	local rules, chosen = {}, {}
	for index, spot in spots do
		local widget = widgets[index]
		chosen[widget] = { pane = spot.pane, focused = spot.pane.pane == focus }
		-- Measured lengths are window px; the bar's own px are scaled by the font size.
		local function px(length: number): string
			return string.format("(%.1fpx / var(--tn-zoom, 1))", length)
		end
		-- Shares of the bar follow a layout change at once; px only where a neighbor intrudes.
		local center, width = spot.left + spot.share / 2, string.format("%.3f%% - %s", spot.share * 100, px(2 * GAP))
		local shift = "-50%"
		if spot == lost or spot.low > spot.left * bar_width + 1 or spot.high < (spot.left + spot.share) * bar_width - 1 then
			local middle = center * bar_width
			width = px(spot.high - spot.low - 2 * GAP)
			shift = `max({px(spot.low + GAP - middle)}, min(-50%, {px(spot.high - GAP - middle)} - 100%))`
		end
		table.insert(
			rules,
			`#widgetbar .wg[data-widget="omp-usage/{widget_id(widget)}"] \{ position: absolute; top: 2.5px; `
				.. string.format("left: %.3f%%; ", center * 100)
				.. `max-width: max(0px, calc({width})); overflow: hidden; transform: translateX(calc({shift})); }`
		)
	end
	local sheet = table.concat(rules, "\n")
	if sheet ~= placed then
		placed = sheet
		tern.css("place", sheet)
	end
	return chosen
end

-- The numbers of this plugin's widgets that are in the bar.
local function placed_widgets(cx): { number }
	local there, widgets = {}, {}
	for _, widget in cx.settings:get("widgets") do
		there[widget.id] = true
	end
	for index = 1, SLOTS do
		if there["omp-usage/" .. widget_id(index)] then
			table.insert(widgets, index)
		end
	end
	return widgets
end

local function arrange(cx, panes: { Pane }, columns: { [number]: Column }, focus: number?)
	local widgets = placed_widgets(cx)
	local function draw()
		slots = place(panes, columns, focus, widgets)
		local parts = {}
		for index = 1, SLOTS do
			local slot = slots[index]
			table.insert(parts, if slot then `{slot.pane.pane} {slot.pane.title} {slot.focused}` else "")
		end
		-- A redraw closes an open card, so only a changed tab asks for one.
		local now_shown = table.concat(parts, "\n")
		if now_shown ~= shown then
			shown = now_shown
			tern.chrome.refresh()
		end
	end
	draw()
	if #widgets > 0 then
		measure(cx, draw)
	end
end

local function poll(cx, max_age: number)
	local panes, columns, focus = shown_panes(cx)
	arrange(cx, panes, columns, focus)
	local due = false
	for _, pane in panes do
		local entry = entry_of(pane)
		-- A pane without numbers is tried again after 10, 20, then 40 s, then at the usual pace.
		local age_limit = max_age
		if entry and entry.usage == nil then
			age_limit = math.min(max_age, SETTLE_MS * 2 ^ ((entry.failures or 1) - 1))
		end
		due = due or entry == nil or tern.now() - entry.at >= age_limit
	end
	if running or not due then
		return
	end

	running = true
	-- Without UTF-8 mode, Python on Windows reads pipes in the system's code page.
	local opts = { stdin = tern.json.encode(panes), timeout_ms = 60000, env = { PYTHONUTF8 = "1" } }
	local function finished(result, cx2)
		running = false
		local ok, usages = pcall(tern.json.decode, result.stdout)
		local failure: string? = nil
		if result.timed_out then
			failure = "timed out"
		elseif result.status ~= 0 or not ok then
			failure = result.stderr:sub(-150)
		end
		for _, pane in panes do
			local usage = if failure then nil else usages[tostring(pane.pane)]
			local problem = failure or usage.error
			-- A failed read keeps the last numbers of the same session.
			local last = entry_of(pane)
			entries[pane.pane] = {
				title = pane.title,
				at = tern.now(),
				usage = if problem then last and last.usage else usage,
				error = problem,
				failures = if problem then (last and last.failures or 0) + 1 else nil,
			}
		end
		tern.chrome.refresh()
		if cx2 then
			poll(cx2, REFRESH_MS) -- the shown panes may have changed meanwhile
		end
	end
	local started, why = false, nil
	for _, python in PYTHONS do
		local argv = table.clone(python)
		table.insert(argv, tern.plugin.dir .. "/probe.py")
		table.insert(argv, "show")
		started, why = pcall(tern.process.run, argv, opts, finished)
		if started then
			break
		end
	end
	if not started then
		running = false
		for _, pane in panes do
			local last = entry_of(pane)
			entries[pane.pane] = {
				title = pane.title,
				at = tern.now(),
				error = "can't run Python 3: " .. tostring(why),
				failures = (last and last.failures or 0) + 1,
			}
		end
		tern.chrome.refresh()
	end
end

local function soon(max_age: number)
	tern.timer(200, function(cx)
		poll(cx, max_age)
	end)
end

local function tick(cx)
	tern.timer(TICK_MS, tick)
	poll(cx, REFRESH_MS)
end

local function percent(fraction: number): string
	return string.format("%d%%", math.floor(fraction * 100 + 0.5))
end

local function span(ms: number): string
	local minutes = math.max(0, ms // 60000)
	if minutes >= 1440 then
		return string.format("%dd %dh", minutes // 1440, minutes % 1440 // 60)
	elseif minutes >= 60 then
		return string.format("%dh %dm", minutes // 60, minutes % 60)
	end
	return string.format("%dm", minutes)
end

-- Glyph, words and tone of a limit's pace. Never empty, so every limit reads alike.
local function pace(limit: Limit): (string, string, string?)
	if limit.exhausted or limit.used >= 1 then
		return "✕", "exhausted", "error"
	elseif limit.used == 0 then
		return "○", "unused", "muted"
	elseif limit.delta == nil then
		return "", "no pace yet", if limit.used >= 0.9 then "warn" else nil
	elseif limit.lasts == false and limit.etaSeconds then
		return "▲", "empty in " .. span(limit.etaSeconds * 1000), "warn"
	elseif limit.delta >= 5 then
		return "▲", string.format("%d%% over pace", limit.delta), "warn"
	elseif limit.delta <= -5 then
		return "▼", string.format("%d%% under pace", -limit.delta), "ok"
	end
	return "●", "on pace", "ok"
end

local function reset_line(limit: Limit): (string, string)
	if limit.resetsAt == nil then
		return "no open window", "–"
	end
	local seconds = limit.resetsAt // 1000
	local left = seconds - os.time()
	local clock = os.date(if left < 86400 then "%H:%M" else "%a %d %b %H:%M", seconds)
	return if left > 0 then "resets in " .. span(left * 1000) else "reset due", clock
end

local function short_name(account: string): string
	return account:match("^[^@]+") or account
end

local function fullest(limits: { Limit }): number
	local used = 0
	for _, limit in limits do
		used = math.max(used, limit.used)
	end
	return used
end

-- A sorted copy; `table.clone` refuses the lists tern.json.decode returns.
local function sorted<T>(list: { T }, before: (T, T) -> boolean): { T }
	local copy = {}
	for _, item in list do
		table.insert(copy, item)
	end
	table.sort(copy, before)
	return copy
end

-- The limits the bar has room for: the fullest ones, in their own order.
local function bar_limits(limits: { Limit }): { Limit }
	if #limits <= BAR_LIMITS then
		return limits
	end
	local ranked = sorted(limits, function(a, b)
		return a.used > b.used
	end)
	local kept = {}
	for _, limit in limits do
		if (table.find(ranked, limit) :: number) <= BAR_LIMITS then
			table.insert(kept, limit)
		end
	end
	return kept
end

local function session_rows(card, slot: Slot, usage: Usage)
	local account = usage.account
	table.insert(card, { label = "Model", text = usage.model })
	table.insert(card, {
		label = "Account",
		text = if account then (if usage.inferred then "≈ " else "") .. account else "not identified",
	})
	if usage.plan then
		table.insert(card, { label = "Plan", text = usage.plan })
	end
	if slot.pane.host ~= "" then
		table.insert(card, { label = "Host", text = slot.pane.host.name })
	end
	for _, limit in usage.limits do
		local glyph, words, tone = pace(limit)
		table.insert(card, { heading = true, text = limit.label, label = percent(limit.used) })
		table.insert(card, {
			label = "Pace",
			text = if glyph == "" then words else `{glyph} {words}`,
			tone = tone,
			meter = limit.used,
		})
		local left, clock = reset_line(limit)
		table.insert(card, { label = left, text = clock, tone = "muted" })
	end
	if #usage.limits == 0 then
		table.insert(card, { heading = true, text = "Limits", label = usage.note or "none reported" })
	end
	if usage.resets and usage.resets > 0 then
		table.insert(card, { label = "Saved resets", text = `{usage.resets} usable now`, tone = "accent" })
	end
end

local function account_rows(card, usage: Usage)
	local accounts = sorted(usage.accounts, function(a, b)
		return fullest(a.limits) < fullest(b.limits)
	end)
	for _, account in accounts do
		local parts = {}
		for _, limit in account.limits do
			table.insert(parts, `{limit.short} {percent(limit.used)}`)
		end
		local used = fullest(account.limits)
		table.insert(card, {
			label = (if account.current then "● " else "") .. short_name(account.name),
			text = if #parts > 0 then table.concat(parts, " · ") else "no limits",
			meter = used,
			tone = if used >= 1 then "error" elseif used >= 0.9 then "warn" else nil,
		})
	end
end

local function render(id: string, slot: Slot?)
	if slot == nil then
		return nil
	end
	local entry = entry_of(slot.pane)
	if entry == nil then
		return { text = slot.pane.program .. " …", tone = "muted" }
	end
	local usage = entry.usage
	if usage == nil then
		return { text = "usage unavailable", icon = "warn", tone = "muted", title = entry.error }
	end

	local parts = { (usage.model:gsub("^claude%-", "")) }
	if show_account and usage.account then
		table.insert(parts, (if usage.inferred then "≈" else "") .. short_name(usage.account))
	end
	if usage.note then
		table.insert(parts, "no limits")
	end
	for _, limit in bar_limits(usage.limits) do
		table.insert(parts, `{limit.short} {percent(limit.used)}{(pace(limit))}`)
	end
	local age = if usage.fetchedAt then os.time() * 1000 - usage.fetchedAt else 0
	local stale = age > STALE_MS
	if stale then
		table.insert(parts, span(age) .. " old")
	end
	-- The worst limit colors the entry; a healthy pane without focus is quiet.
	local tone: string? = if slot.focused then nil else "muted"
	for _, limit in usage.limits do
		local _, _, limit_tone = pace(limit)
		if limit_tone == "error" or (limit_tone == "warn" and tone ~= "error") then
			tone = limit_tone
		end
	end

	local card = {}
	local tab = tabs[id] or "session"
	if #usage.accounts > 1 then
		table.insert(card, {
			id = "tab",
			tabs = true,
			actions = {
				{ id = "session", label = "This session", selected = tab == "session" },
				{ id = "accounts", label = `All accounts ({#usage.accounts})`, selected = tab == "accounts" },
			},
		})
	end
	if tab == "accounts" and #usage.accounts > 1 then
		account_rows(card, usage)
	else
		session_rows(card, slot, usage)
	end
	table.insert(card, {
		id = "bar_account",
		label = "Account in bar",
		text = if show_account then "Shown" else "Hidden",
		tone = "muted",
		actions = { { id = "toggle", label = if show_account then "Hide" else "Show" } },
	})
	table.insert(card, {
		id = "read",
		label = "Updated",
		text = if usage.fetchedAt then span(age) .. " ago" else "–",
		tone = if stale then "warn" else "muted",
		actions = { { id = "refresh", label = if running then "Reading…" else "Refresh" } },
	})
	if entry.error then
		table.insert(card, { label = "Last read failed", text = entry.error:sub(1, 200), tone = "error" })
	end
	return {
		text = table.concat(parts, " · "),
		icon = "provider:" .. usage.provider,
		value = fullest(usage.limits),
		tone = tone,
		card = card,
	}
end

for index = 1, SLOTS do
	local id = widget_id(index)
	tern.chrome.widget(id, {
		name = if index == 1 then "Agent usage" else `Agent usage {index}`,
		description = `Account, limits and pace of agent pane {index} in the shown tab, centered under it`,
		icon = "gauge",
		styles = { "ring", "text", "bar" },
		render = function()
			return render(id, slots[index])
		end,
	})
end

tern.command({
	id = "add",
	title = "Add agent usage to the widget bar",
	icon = "gauge",
	run = function(cx)
		local widgets, there = {}, {}
		for _, widget in cx.settings:get("widgets") do
			table.insert(widgets, widget)
			there[widget.id] = true
		end
		for index = 1, SLOTS do
			local id = "omp-usage/" .. widget_id(index)
			if not there[id] then
				table.insert(widgets, { id = id, style = "ring" })
			end
		end
		cx.settings:set("widgets", widgets)
		soon(REFRESH_MS)
	end,
})

tern.on("widget_action", function(ev, cx)
	if ev.row == "tab" then
		tabs[ev.widget] = ev.act
		tern.chrome.refresh()
		return true
	elseif ev.row == "bar_account" then
		show_account = not show_account
		pcall(tern.kv.set, "bar_account", { show = show_account })
		tern.chrome.refresh()
		return true
	elseif ev.row == "read" then
		paint()
		poll(cx, 0)
		tern.chrome.refresh()
		return true
	end
	return nil
end)

for _, name in { "focus", "title", "pane_created", "cwd", "command_started", "command_finished" } do
	tern.on(name, function()
		soon(REFRESH_MS)
	end)
end
tern.on("agent_state", function()
	soon(SETTLE_MS)
end)
tern.on("pane_closed", function(ev)
	entries[ev.pane] = nil
	soon(REFRESH_MS)
end)

paint()
tern.timer(500, tick)
