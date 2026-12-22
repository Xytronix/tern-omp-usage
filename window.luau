-- Widgets `omp-usage/usage`, `usage-2` … `usage-4`: one per agent pane (omp, claude,
-- codex, copilot, agy) of the shown tab, each centered in the bar under its composer.
-- probe.py does the lookup; this half decides when to run it and draws it.

local SLOTS = 4
local REFRESH_MS = 60000 -- age at which a shown pane's numbers are read again
local SETTLE_MS = 10000 -- least age for a read an agent's state change asks for
local TICK_MS = 5000 -- also how soon a grown neighbor in the bar is noticed
local BAR_LIMITS = 3
local GAP = 14 -- px kept clear beside an entry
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
type Entry = { title: string, at: number, usage: Usage?, error: string? }
type Pane = { pane: number, title: string, cwd: string, program: string, model: any, host: any }
type Column = { left: number, width: number } -- shares of the tab's width
type Slot = { pane: Pane, focused: boolean }

local entries: { [number]: Entry } = {}
local slots: { Slot } = {}
local tabs: { [string]: string } = {} -- the card tab each widget shows
local running = false
local placed = "" -- the installed placement sheet
local measuring = false
-- On Windows `python3` is often only the Microsoft Store's placeholder.
local PYTHONS = if tern.runtime.os == "windows" then { { "py", "-3" }, { "python" } } else { { "python3" } }
local shown = "" -- the panes, titles and focus last drawn
local free = { room = 0, left = 100, right = 200 } -- px: left of the bar, then its covered ends
local show_account: boolean = (function()
	local ok, saved = pcall(tern.kv.get, "bar_account")
	if ok and type(saved) == "table" and type(saved.show) == "boolean" then
		return saved.show
	end
	return true
end)()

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

-- The widest stretch of the bar no other widget covers, as insets from its ends.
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
		table.sort(widgets, function(a, b)
			return a[1] < b[1]
		end)
		local bar_end = bar[1] + bar[3]
		table.insert(widgets, { bar_end, bar_end })
		local from, best = bar[1], 0
		for _, widget in widgets do
			if widget[1] - from > best then
				best = widget[1] - from
				free = { room = bar[1], left = from - bar[1], right = bar_end - widget[1] }
			end
			from = math.max(from, widget[2])
		end
		done()
	end)
	measuring = measuring and started
end

-- Centers each entry under its pane, moved only as far as its column and the bar's
-- other widgets ask, then cut short. Panes above one another share their column.
local function place(panes: { Pane }, columns: { [number]: Column })
	local sharing, seen = {}, {}
	local function key(pane: Pane): string
		local column = columns[pane.pane]
		return string.format("%.4f %.4f", column.left, column.width)
	end
	for index = 1, math.min(#panes, SLOTS) do
		local at = key(panes[index])
		sharing[at] = (sharing[at] or 0) + 1
	end
	local rules = {}
	for index = 1, math.min(#panes, SLOTS) do
		local at, column = key(panes[index]), columns[panes[index].pane]
		local share = column.width / sharing[at]
		local left = column.left + share * (seen[at] or 0)
		seen[at] = (seen[at] or 0) + 1
		-- Measured lengths are window px; the bar's own px are scaled by the font size.
		local function px(length: number): string
			return string.format("%.1fpx / var(--tn-zoom, 1)", length)
		end
		local function across(fraction: number): string
			return string.format("(100vw - %s) * %.4f", px(free.room), fraction)
		end
		local low = `max({px(free.left + GAP)}, {across(left)} + {px(GAP)})`
		local high = `min({across(1)} - {px(free.right + GAP)}, {across(left + share)} - {px(GAP)})`
		table.insert(
			rules,
			`#widgetbar .wg[data-widget="omp-usage/{widget_id(index)}"] \{ position: absolute; top: 2.5px; left: 0; `
				.. `max-width: max(0px, calc({high} - {low})); overflow: hidden; `
				.. `transform: translateX(max({low}, min({across(left + share / 2)} - 50%, {high} - 100%))); }`
		)
	end
	local sheet = table.concat(rules, "\n")
	if sheet ~= placed then
		placed = sheet
		tern.css("place", sheet)
	end
end

local function arrange(cx, panes: { Pane }, columns: { [number]: Column }, focus: number?)
	slots = {}
	local parts = {}
	for _, pane in panes do
		table.insert(slots, { pane = pane, focused = pane.pane == focus })
		table.insert(parts, `{pane.pane} {pane.title} {pane.pane == focus}`)
	end
	place(panes, columns)
	-- A redraw closes an open card, so only a changed tab asks for one.
	local now_shown = table.concat(parts, "\n")
	if now_shown ~= shown then
		shown = now_shown
		tern.chrome.refresh()
	end
	measure(cx, function()
		place(panes, columns)
	end)
end

local function poll(cx, max_age: number)
	local panes, columns, focus = shown_panes(cx)
	arrange(cx, panes, columns, focus)
	local due = false
	for _, pane in panes do
		local entry = entry_of(pane)
		local age_limit = if entry and entry.usage == nil then math.min(max_age, SETTLE_MS) else max_age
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
			entries[pane.pane] = { title = pane.title, at = tern.now(), error = "can't run Python 3: " .. tostring(why) }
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

tern.timer(500, tick)
