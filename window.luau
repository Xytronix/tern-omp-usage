-- Widgets `omp-usage/usage`, `usage-2` …: one per agent pane (omp, claude,
-- codex, copilot, agy) of the shown tab, each centered in the bar under its composer.
-- probe.py does the lookup; this half decides when to run it and draws it.

local REFRESH_MS = 60000 -- age at which a shown pane's numbers are read again
local SETTLE_MS = 10000 -- least age for a read an agent's state change asks for
local TICK_MS = 2000 -- also how soon a grown neighbor in the bar is noticed
local GAP = 14 -- px kept clear beside an entry
local LEAST = 230 -- px, with both gaps, below which an entry says too little
local STALE_MS = 1800000 -- omp serves its last report when a provider stops answering
local RESET_SOON_MS = 3 * 86400000 -- a usable reset that expires this soon stands out
local CONFIRM_MS = 15000 -- how long "Use" waits for its second click
local REMIND_MS = 86400000 -- a usable reset that expires this soon gets one reminder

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
type Reset = {
	target: string, -- as `omp usage reset` takes it
	kind: string, -- "Full", "Fable" …; "" if the provider doesn't say
	usable: boolean, -- Claude unlocks some only once another is used
	expiresAt: number?,
	count: number,
}
type Account = {
	provider: string,
	name: string,
	current: boolean,
	limits: { Limit },
	credential: string, -- `provider/credential id` on the usage host
	resets: { Reset }, -- usable ones first
}
type Usage = {
	error: string?,
	provider: string,
	model: string,
	account: string?,
	plan: string?,
	note: string?, -- why there are no limits
	inferred: boolean?,
	fetchedAt: number?,
	limits: { Limit },
	otherLimits: { Limit }?, -- of model families the pane doesn't use
	accounts: { Account }, -- of every provider, the pane's own first
}
type Entry = { key: string, at: number, usage: Usage?, error: string?, failures: number? }
type Pane = {
	pane: number,
	key: string, -- what its numbers belong to: the session and its model
	title: string,
	cwd: string,
	program: string,
	model: any,
	host: any,
	session: string?, -- omp's session file on the pane's host
}
type Column = { left: number, width: number } -- shares of the tab's width
type Slot = { pane: Pane, focused: boolean }

local entries: { [number]: Entry } = {}
local slots: { [number]: Slot } = {}
local tabs: { [string]: string } = {} -- the card tab each widget shows
local browsed: { [string]: string } = {} -- the provider each widget's Accounts tab shows, if not the pane's
local running = false
local placed = "" -- the installed placement sheet
local measuring = false
-- The saved reset last chosen in a card.
local spending: { target: string, stage: "confirm" | "running" | "done" | "failed", message: string? }? = nil
-- On Windows `python3` is often only the Microsoft Store's placeholder.
local PYTHONS = if tern.runtime.os == "windows" then { { "py", "-3" }, { "python" } } else { { "python3" } }
local shown = "" -- the panes, their sessions and focus last drawn
local bar_width = 0 -- px; 0 until measured
local busy: { { number } } = {} -- px from the bar's left: where other widgets are
-- An on/off choice made in the card's Settings tab.
type Toggle = {
	id: string, -- its row and its key in tern.kv
	field: string,
	value: boolean,
	label: string,
	on: { string }, -- the text when on, and the button that turns it on
	off: { string },
}
local function choice(key: string, field: string): any
	local ok, saved = pcall(tern.kv.get, key)
	return if ok and type(saved) == "table" then saved[field] else nil
end

-- Chosen in the hover card.
local only: string? = choice("bar_limit", "only") -- "5h" or "7d"; nil shows the tightest first
local function toggle(id: string, field: string, default: boolean, label: string, on: { string }, off: { string }): Toggle
	local saved = choice(id, field)
	return { id = id, field = field, value = if type(saved) == "boolean" then saved else default, label = label, on = on, off = off }
end
local SHOW, HIDE = { "Shown", "Show" }, { "Hidden", "Hide" }
local show_account = toggle("bar_account", "show", false, "Account", SHOW, HIDE)
local bar_time = toggle("bar_time", "show", true, "Time left", SHOW, HIDE)
local show_resets = toggle("card_resets", "show", true, "Saved resets", SHOW, HIDE)
local all_models = toggle("card_models", "all", false, "Other models' limits", { "Always", "Always" }, { "From 80%", "From 80%" })
local account_time = toggle("card_accounts", "time", true, "Accounts", { "Time left", "Time left" }, { "All limits", "All limits" })
local reminder = toggle("reset_reminder", "on", true, "Reset expires", { "On", "Turn on" }, { "Off", "Turn off" })
local details = toggle("card_details", "all", true, "Details", { "All", "All" }, { "Compact", "Compact" })
local TOGGLES = { show_account, bar_time, details, show_resets, all_models, account_time, reminder }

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
	return if entry and entry.key == pane.key then entry else nil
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
			local model, session = agents[id].model, agents[id].omp_session_file
			-- omp's model may be followed by a note that changes on its own.
			local model_id = if model then model:match("^%S+/%S+") or model else ""
			table.insert(panes, {
				pane = id,
				key = `{session or info.title}\n{model_id}`,
				title = info.title,
				cwd = info.cwd or "",
				program = info.program,
				model = model or tern.json.null,
				host = hosts[id] or "",
				session = session,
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
			table.insert(parts, if slot then `{slot.pane.pane} {slot.pane.key} {slot.focused}` else "")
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

-- Runs a verb of probe.py; false and the reason if Python can't be started.
local function run_probe(verb: string, input: any, timeout_ms: number, finished: (any, any) -> ()): (boolean, any)
	-- Without UTF-8 mode, Python on Windows reads pipes in the system's code page.
	local opts = { stdin = tern.json.encode(input), timeout_ms = timeout_ms, env = { PYTHONUTF8 = "1" } }
	local started, why = false, nil
	for _, python in PYTHONS do
		local argv = table.clone(python)
		table.insert(argv, tern.plugin.dir .. "/probe.py")
		table.insert(argv, verb)
		started, why = pcall(tern.process.run, argv, opts, finished)
		if started then
			break
		end
	end
	return started, why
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
				key = pane.key,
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
	local started, why = run_probe("show", panes, 60000, finished)
	if not started then
		running = false
		for _, pane in panes do
			local last = entry_of(pane)
			entries[pane.pane] = {
				key = pane.key,
				at = tern.now(),
				error = "can't run Python 3: " .. tostring(why),
				failures = (last and last.failures or 0) + 1,
			}
		end
		tern.chrome.refresh()
	end
end

local function spend_reset(target: string)
	spending = { target = target, stage = "running" }
	local started, why = run_probe("spend", target, 90000, function(result, cx)
		if result.timed_out then
			spending = { target = target, stage = "failed", message = "No answer. Check `omp usage reset` before trying again." }
		elseif result.status ~= 0 then
			spending = { target = target, stage = "failed", message = result.stderr:sub(-200) }
		else
			local done = { target = target, stage = "done" }
			spending = done
			tern.timer(REFRESH_MS, function()
				if spending == done then
					spending = nil
					tern.chrome.refresh()
				end
			end)
		end
		-- Every pane of the account has new numbers.
		for _, entry in entries do
			entry.at = -math.huge
		end
		tern.chrome.refresh()
		if cx then
			poll(cx, REFRESH_MS)
		end
	end)
	if not started then
		spending = { target = target, stage = "failed", message = "can't run Python 3: " .. tostring(why) }
	end
	tern.chrome.refresh()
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

-- Whether `a` stops the session before `b` does: a used-up limit first, then the one
-- that runs out soonest before its reset, then the fullest.
local function tighter(a: Limit, b: Limit): boolean
	local a_out, b_out = a.exhausted or a.used >= 1, b.exhausted or b.used >= 1
	if a_out ~= b_out then
		return a_out
	elseif a_out then
		return (a.resetsAt or math.huge) > (b.resetsAt or math.huge) -- it blocks longest
	end
	local a_eta = if a.lasts == false then a.etaSeconds or math.huge else math.huge
	local b_eta = if b.lasts == false then b.etaSeconds or math.huge else math.huge
	return if a_eta ~= b_eta then a_eta < b_eta else a.used > b.used
end

-- The limits the bar shows; the ring draws the first.
local function bar_limits(limits: { Limit }): { Limit }
	local ranked = sorted(limits, tighter)
	for _, limit in ranked do
		-- A model family's own limit reads "opus 7d".
		if only and limit.short:match("%S+$") == only then
			return { limit }
		end
	end
	return { ranked[1], ranked[2] }
end

local function reset_name(reset: Reset): string
	local name = if reset.kind == "" then "Reset" else reset.kind .. " reset"
	return if reset.count > 1 then `{name} ×{reset.count}` else name
end

-- An account's saved resets, the confirmation, or how using one went. `brief` only
-- counts the locked ones behind the first usable one.
local function reset_rows(card, account: Account, index: number, brief: boolean)
	local mine = if spending and spending.target:sub(1, #account.credential + 1) == account.credential .. ":" then spending else nil
	if mine and mine.stage == "done" then
		table.insert(card, { label = "Reset used", text = "limits cleared", tone = "ok" })
	elseif mine and mine.stage == "failed" then
		table.insert(card, { label = "Reset not confirmed", text = (mine.message or ""):sub(1, 200), tone = "error" })
	end
	if not show_resets.value then
		return
	end
	local locked = {}
	if brief and account.resets[1] and account.resets[1].usable then
		for _, reset in account.resets do
			if not reset.usable then
				table.insert(locked, `+{reset.count} {if reset.kind == "" then "more" else reset.kind}`)
			end
		end
	end
	for at, reset in account.resets do
		local stage = if mine and mine.target == reset.target then mine.stage else nil
		-- A used one stays listed until the next read.
		if stage == "done" or (#locked > 0 and not reset.usable) then
			continue
		end
		local left = if reset.expiresAt then reset.expiresAt - os.time() * 1000 else nil
		local row: any = {
			label = reset_name(reset),
			text = if left then span(left) .. " left" else "no expiry",
			tone = if left and left < RESET_SOON_MS then "warn" else "accent",
		}
		if at == 1 and #locked > 0 then
			row.label ..= ` ({table.concat(locked, ", ")})`
		end
		if stage == "confirm" then
			row.id, row.tone = "spend", "warn"
			row.label = `{if reset.kind == "" then "Reset" else reset.kind}: {short_name(account.name)}?`
			row.text = "no undo"
			-- Cancel comes last: it lands where the first click was.
			row.actions = { { id = "yes", label = "Use" }, { id = "no", label = "Cancel" } }
		elseif stage == "running" then
			row.text, row.tone = "using it…", "muted"
		elseif not reset.usable then
			row.text, row.tone = "locked · " .. row.text, "muted"
		elseif #reset.target <= 64 then -- what an action's id holds
			row.id = `reset_{index}_{at}`
			row.actions = { { id = reset.target, label = "Use" } }
		end
		table.insert(card, row)
	end
end

-- A limit on one line, for the compact card.
local function limit_row(limit: Limit): any
	local glyph, words, tone = pace(limit)
	local left = reset_line(limit)
	return {
		label = `{limit.short} {percent(limit.used)}{glyph}`,
		text = if limit.used == 0 or glyph == "" then left else `{words}, {left}`,
		tone = tone,
		meter = limit.used,
	}
end

local function session_rows(card, slot: Slot, usage: Usage)
	local account = usage.account
	local who = if account then (if usage.inferred then "≈ " else "") .. account else "not identified"
	if details.value then
		table.insert(card, { label = "Model", text = usage.model })
		table.insert(card, { label = "Account", text = who })
		if usage.plan then
			table.insert(card, { label = "Plan", text = usage.plan })
		end
		if slot.pane.host ~= "" then
			table.insert(card, { label = "Host", text = slot.pane.host.name })
		end
	else
		table.insert(card, { label = usage.model, text = who })
	end
	for _, limit in usage.limits do
		if not details.value then
			table.insert(card, limit_row(limit))
			continue
		end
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
	for _, limit in usage.otherLimits or {} do
		if all_models.value or limit.used >= 0.8 then
			local left = reset_line(limit)
			if details.value then
				table.insert(card, { heading = true, text = limit.label, label = percent(limit.used) })
				table.insert(card, { label = "Other model", text = left, tone = "muted" })
			else
				table.insert(card, { label = `{limit.short} {percent(limit.used)}`, text = left, tone = "muted" })
			end
		end
	end
	for index, other in usage.accounts do
		if other.current then
			reset_rows(card, other, index, not details.value)
		end
	end
end

-- The accounts of one provider, and a row to go to the next one.
local function account_rows(card, usage: Usage, id: string)
	local providers: { string }, at = {}, 1
	for _, account in usage.accounts do
		if account.provider ~= providers[#providers] then
			table.insert(providers, account.provider)
			at = if account.provider == browsed[id] then #providers else at
		end
	end
	local accounts = {}
	for _, account in usage.accounts do
		if account.provider == providers[at] then
			table.insert(accounts, account)
		end
	end
	table.sort(accounts, function(a, b)
		return fullest(a.limits) < fullest(b.limits)
	end)
	for index, account in accounts do
		local parts = {}
		for _, limit in account.limits do
			table.insert(parts, `{limit.short} {percent(limit.used)}`)
		end
		local used = fullest(account.limits)
		local text = if #parts > 0 then table.concat(parts, " · ") else "no limits"
		local worst = sorted(account.limits, tighter)[1]
		if worst and worst.resetsAt then
			local left = span(worst.resetsAt - os.time() * 1000)
			if worst.exhausted or worst.used >= 1 then
				text = `{worst.short} used up · back in {left}`
			elseif account_time.value then
				text = `{worst.short} {percent(worst.used)} · resets in {left}`
			end
		end
		table.insert(card, {
			label = (if account.current then "● " else "") .. short_name(account.name),
			text = text,
			meter = if not details.value then nil elseif account_time.value and worst then worst.used else used,
			tone = if used >= 1 then "error" elseif used >= 0.9 then "warn" else nil,
		})
		reset_rows(card, account, index, true)
	end
	if #providers > 1 then
		local previous, following = providers[(at - 2) % #providers + 1], providers[at % #providers + 1]
		table.insert(card, {
			id = "provider",
			label = "Provider",
			text = `{providers[at]} ({at}/{#providers})`,
			-- The sign keeps the two ids apart when there are only two providers.
			actions = { { id = "<" .. previous, label = "‹" }, { id = ">" .. following, label = "›" } },
		})
	end
end

local function toggle_row(card, item: Toggle)
	table.insert(card, {
		id = item.id,
		label = item.label,
		text = if item.value then item.on[1] else item.off[1],
		tone = "muted",
		actions = { { id = "toggle", label = if item.value then item.off[2] else item.on[2] } },
	})
end

local function settings_rows(card)
	table.insert(card, { heading = true, text = "In the bar" })
	table.insert(card, {
		id = "bar_limit",
		tabs = true,
		actions = {
			{ id = "auto", label = "Auto", selected = only == nil },
			{ id = "5h", label = "Only 5h", selected = only == "5h" },
			{ id = "7d", label = "Only 7d", selected = only == "7d" },
		},
	})
	toggle_row(card, show_account)
	toggle_row(card, bar_time)
	table.insert(card, { heading = true, text = "In this card" })
	toggle_row(card, details)
	toggle_row(card, account_time)
	toggle_row(card, show_resets)
	toggle_row(card, all_models)
	table.insert(card, { heading = true, text = "Remind me a day before" })
	toggle_row(card, reminder)
end

-- A limit in the bar. With `timed`, when a used-up one is back or a fast one runs out.
local function bar_text(limit: Limit, timed: boolean): string
	local left = if limit.resetsAt then limit.resetsAt - os.time() * 1000 else 0
	local text = `{limit.short} {percent(limit.used)}{(pace(limit))}`
	if timed and (limit.exhausted or limit.used >= 1) and left > 0 then
		return `{limit.short} back in {span(left)}`
	elseif timed and limit.used > 0 and limit.lasts == false and limit.etaSeconds then
		return `{text} empty in {span(limit.etaSeconds * 1000)}`
	end
	return text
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

	local parts, limits = { (usage.model:gsub("^claude%-", "")) }, bar_limits(usage.limits)
	if show_account.value and usage.account then
		table.insert(parts, (if usage.inferred then "≈" else "") .. short_name(usage.account))
	end
	if usage.note then
		table.insert(parts, "no limits")
	end
	for index, limit in limits do
		table.insert(parts, bar_text(limit, index == 1 and bar_time.value))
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
	local pages = { { id = "session", label = "Session", selected = tab == "session" } }
	if #usage.accounts > 1 then
		table.insert(pages, { id = "accounts", label = "Accounts", selected = tab == "accounts" })
	elseif tab == "accounts" then
		tab, pages[1].selected = "session", true
	end
	table.insert(pages, { id = "settings", label = "Settings", selected = tab == "settings" })
	if tab == "settings" then
		settings_rows(card)
	elseif tab == "accounts" then
		account_rows(card, usage, id)
	else
		session_rows(card, slot, usage)
		if details.value or stale then
			table.insert(card, {
				id = "read",
				label = "Updated",
				text = if usage.fetchedAt then span(age) .. " ago" else "–",
				tone = if stale then "warn" else "muted",
				actions = { { id = "refresh", label = if running then "Reading…" else "Refresh" } },
			})
		end
	end
	if entry.error then
		table.insert(card, { label = "Last read failed", text = entry.error:sub(1, 200), tone = "error" })
	end
	-- Last, so the tabs stay under the pointer: the card grows upwards from the bar.
	table.insert(card, { id = "tab", tabs = true, actions = pages })
	return {
		text = table.concat(parts, " · "),
		icon = "provider:" .. usage.provider,
		value = if limits[1] then limits[1].used else 0,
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

-- One reminder per usable saved reset, of any provider.
local function remind(cx)
	tern.timer(REFRESH_MS, remind)
	if not reminder.value then
		return
	end
	local now = os.time() * 1000
	local reminded, due, first = {}, {}, math.huge
	for target, expires in choice("reminded", "resets") or {} do
		if expires > now then
			reminded[target] = expires
		end
	end
	for _, entry in entries do
		-- Panes out of sight keep old numbers; a reset listed there may be used by now.
		if entry.usage and entry.error == nil and tern.now() - entry.at < 2 * REFRESH_MS then
			for _, account in entry.usage.accounts do
				for _, reset in account.resets do
					local expires = reset.expiresAt
					if reset.usable and expires and expires > now and expires - now <= REMIND_MS and not reminded[reset.target] then
						reminded[reset.target] = expires
						first = math.min(first, expires)
						table.insert(due, `{short_name(account.name)} ({reset_name(reset)})`)
					end
				end
			end
		end
	end
	if #due == 0 then
		return
	end
	pcall(tern.kv.set, "reminded", { resets = reminded })
	local title = `{if #due == 1 then "A saved reset expires" else `{#due} saved resets expire`} in {span(first - now)}`
	local body = table.concat(due, ", ")
	if not cx:notify({ title = title, body = body, id = "resets" }) then
		cx:toast("warning", title, body)
	end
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
	for _, item in TOGGLES do
		if ev.row == item.id then
			item.value = not item.value
			pcall(tern.kv.set, item.id, { [item.field] = item.value })
			tern.chrome.refresh()
			return true
		end
	end
	if ev.row == "provider" then
		browsed[ev.widget] = ev.act:sub(2)
		tern.chrome.refresh()
		return true
	end
	if ev.row == "tab" then
		tabs[ev.widget] = ev.act
		tern.chrome.refresh()
		return true
	elseif ev.row == "bar_limit" then
		only = if ev.act == "auto" then nil else ev.act
		pcall(tern.kv.set, "bar_limit", { only = only })
		tern.chrome.refresh()
		return true
	elseif ev.row == "spend" then
		if ev.act == "yes" and spending and spending.stage == "confirm" then
			spend_reset(spending.target)
		else
			spending = nil
			tern.chrome.refresh()
		end
		return true
	elseif ev.row:match("^reset_") then
		if spending == nil or spending.stage ~= "running" then
			local chosen = { target = ev.act, stage = "confirm" }
			spending = chosen
			tern.timer(CONFIRM_MS, function()
				if spending == chosen then
					spending = nil
					tern.chrome.refresh()
				end
			end)
			tern.chrome.refresh()
		end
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
tern.timer(REFRESH_MS, remind)
