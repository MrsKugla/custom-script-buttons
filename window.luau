--!strict
-- Widget `custom-script-buttons/run`: the buttons of the current session's
-- `script-buttons.json` in the widget bar's card, one row each (a colored
-- dot for the button's color, its name, Avvia). Above them, one row per
-- launch of this session (newest first) with Input and Ferma while it runs,
-- Rilancia and Pulisci once it ends, and Output to open its whole output in
-- a floating canvas; the newest launch's last lines show under the rows.
--
-- The widget only launches: the buttons are added, edited and reordered in
-- the block, which "Apri blocco" opens floating over the focused block.
--
-- Each session keeps its own folder (`tern.kv` "widget-dirs", by session
-- name); a session without one uses the focused pane's directory until a
-- `script-buttons.json` is found there, then remembers it.
--
-- Launches belong to this window and to the session they started in (other
-- sessions' keep running, out of sight), polled once a second while one
-- runs. Closing the window or reloading the plugin loses track of them.

local common = require("./common")

type Button = common.Button
type Row = { [string]: any }
type Run = {
	key: string,
	-- The session it was launched in: the card shows only the current one's.
	session: string,
	-- Its full-output canvas, while one is open.
	pane: number?,
	id: string,
	label: string,
	path: string,
	args: { string },
	started: number,
	took: number?,
	status: number?,
	stopped: boolean,
	out: string,
	log: string,
	pidfile: string,
	input: string,
}

local WIDGET = "run"
local BLOCK_KIND = "custom-script-buttons.board"
local KV_DIRS = "widget-dirs"
local KV_COMPACT = "widget-compact"
local POLL_MS = 1000
-- Launches kept per session: past this the oldest finished ones go.
local MAX_RUNS = 4
local OUT_LINES = 40
local POPUP_SIZE = { 720, 420 }
local MAX_OUT = 64 * 1024
local MAX_TEXT = 200
-- A card shows 32 rows: two are the block and folder rows on top.
local MAX_ROWS = 32
-- The card's rows, for the generated sheet that colors the button rows.
local CARD_ROWS = ".wgc[data-widget='custom-script-buttons/run'] .wgc-plugin-rows > .wgc-plugin-row"

local session = "" -- the current session's name
local dir: string? = nil -- its folder
local remembered = false -- whether dir comes from tern.kv
local buttons: { Button } = {}
local err: string? = nil
local runs: { Run } = {} -- newest first
local shown: string? = nil -- the launch whose output the card shows
local seq = 0
local polling = false
local view: { [string]: any }? = nil
-- Compact card: only the block and folder rows (tern.kv, every session).
local compact = false
-- The board this widget opened floating, while it is open, and whether it
-- is in the active tab (the button closes it then; reload keeps it current).
local board: number? = nil
local boardshown = false
local sheet = "" -- the generated button colors last installed

-- Text helpers.

local function clip(s: string, max: number): string
	if not utf8.len(s) then
		s = (string.gsub(s, "[\128-\255]", "?"))
	end
	if (utf8.len(s) or #s) <= max then
		return s
	end
	return string.sub(s, 1, (utf8.offset(s, max) or (#s + 1)) - 1) .. "…"
end

local function duration(ms: number): string
	local s = math.floor(ms / 1000)
	if s >= 3600 then
		return string.format("%d:%02d:%02d", s // 3600, (s // 60) % 60, s % 60)
	end
	return string.format("%d:%02d", s // 60, s % 60)
end

-- `\\?\C:\…` (the extended-length form some shells report) as a plain path.
local function plain(path: string): string
	return (string.gsub(path, "^\\\\%?\\", ""))
end

-- The last output lines as card rows: ANSI colors dropped, stderr (red in
-- run.ps1's log) and the input lines sent (cyan) toned.
local function outrows(out: string, max: number): { Row }
	local lines = {}
	for line in string.gmatch(out, "([^\n]*)\n?") do
		table.insert(lines, line)
	end
	while #lines > 0 and string.match(lines[#lines], "^%s*$") do
		table.remove(lines)
	end
	local rows: { Row } = {}
	if #lines == 0 then
		table.insert(rows, { text = "(nessun output)", tone = "muted" })
		return rows
	end
	for i = math.max(1, #lines - max + 1), #lines do
		local line = string.match(lines[i], "^([^\r]*)") or ""
		local tone = if string.find(line, "\27[31m", 1, true) then "error"
			elseif string.find(line, "\27[36m", 1, true) then "accent"
			else "muted"
		local text = string.gsub(line, "\27%[[%d;]*%a", "")
		table.insert(rows, { text = clip(if text == "" then " " else text, MAX_TEXT), tone = tone })
	end
	return rows
end

local function findrun(key: string): Run?
	for _, r in runs do
		if r.key == key then
			return r
		end
	end
	return nil
end

-- This session's launches, newest first.
local function mine(): { Run }
	local out = {}
	for _, r in runs do
		if r.session == session then
			table.insert(out, r)
		end
	end
	return out
end

local function running(list: { Run }): number
	local n = 0
	for _, r in list do
		if r.status == nil then
			n += 1
		end
	end
	return n
end

-- The full output of a launch in a canvas (a native panel), with its colors.
local function popupview(r: Run): (Node, string)
	local elapsed = r.took or (tern.now() - r.started)
	local word = if r.status == nil then "in esecuzione"
		elseif r.stopped then "fermato"
		elseif r.status == 0 then "completato"
		else "errore · exit " .. tostring(r.status)
	local title = clip(r.label .. " · " .. word .. " · " .. duration(elapsed), 80)
	local body = tern.ui.node("ansi", { key = "out", text = if r.out ~= "" then r.out else "(nessun output)\n", follow = true })
	return tern.ui.col({ body }), title
end

-- Draws a launch's open canvas again; forgets it once the user closed it.
local function popuprefresh(cx: WindowCx, r: Run)
	local pane = r.pane
	if not pane then
		return
	end
	if not cx.canvas:get(pane) then
		r.pane = nil
		return
	end
	local view, title = popupview(r)
	pcall(function()
		cx.canvas:set(pane, { title = title, view = view })
	end)
end

-- The widget's view, built when something changes; render only returns it.

-- Card rows grouped into one framed box: a launch's row and the output
-- lines under it, in the color of its state.
type Group = { from: number, to: number, color: string }

-- The generated sheet: each button row of the card (rows `first`.. in
-- order) as a colored button as wide as its label, side by side and
-- wrapping (the rows container wraps: styles.css), its whole surface Avvia;
-- each launch boxed with its output. Installed only when it changes.
local function paint(first: number, list: { Button }, groups: { Group })
	local rules, sel = {}, {}
	for _, g in groups do
		for i = g.from, g.to do
			local box = if g.from == g.to then "border-width: 1px; border-radius: 8px;"
				elseif i == g.from then "border-width: 1px 1px 0; border-radius: 8px 8px 0 0;"
				elseif i == g.to then "border-width: 0 1px 1px; border-radius: 0 0 8px 8px; margin-top: -6px; padding-bottom: 6px;"
				else "border-width: 0 1px; margin-top: -6px;"
			table.insert(rules, string.format(
				"%s:nth-child(%d) { border-style: solid; border-color: %s; background: color-mix(in srgb, %s %d%%, transparent); padding-left: 10px; padding-right: 10px; %s }",
				CARD_ROWS, i, g.color, g.color, if i == g.from then 16 else 7, box
			))
		end
	end
	for i, b in list do
		local s = string.format("%s:nth-child(%d)", CARD_ROWS, first + i - 1)
		table.insert(sel, s)
		table.insert(rules, string.format("%s { --csb-b: %s; }", s, b.color))
	end
	if #sel > 0 then
		table.insert(
			rules,
			table.concat(sel, ",\n")
				.. [[ {
	position: relative;
	flex: 0 1 auto;
	max-width: 100%;
	min-height: 28px;
	padding: 0 12px;
	border: 1.5px solid var(--csb-b);
	border-radius: 7px;
	background: color-mix(in srgb, var(--csb-b) 18%, transparent);
	transition: background-color 120ms ease-out;
	.wgc-plugin-v {
		flex: 0 1 auto;
		text-align: center;
		color: var(--t1);
		font-weight: 500;
		font-size: 12px;
	}
	.wgc-btn {
		position: absolute;
		inset: 0;
		width: 100%;
		height: 100%;
		opacity: 0;
	}
	&:hover {
		background: color-mix(in srgb, var(--csb-b) 34%, transparent);
	}
}]]
		)
	end
	local text = table.concat(rules, "\n")
	if text ~= sheet then
		sheet = text
		tern.css("buttons", text)
	end
end

local function rebuild()
	-- On top, always: the floating block (open/close) with the compact
	-- toggle, then the folder with Cambia.
	local rows: { Row } = {
		{
			id = "top",
			text = " ",
			actions = {
				{ id = "block", label = if boardshown then "Chiudi blocco" else "Apri blocco" },
				{ id = "compact", label = if compact then "▾" else "▴" },
			},
		},
		{
			id = "dir",
			text = "📁 " .. (if not dir then "nessuna cartella" elseif compact then common.basename(dir) else clip(dir, MAX_TEXT - 2)),
			tone = if remembered then nil else "muted",
			actions = { { id = "pick", label = "Cambia" } },
		},
	}
	local here = mine()
	local shownbuttons: { Button } = {}
	if not compact then
		-- Rows left for the output once the buttons and launches have theirs.
		local budget = MAX_ROWS - #rows - #buttons - #here - (if err or #buttons == 0 then 1 else 0)
		-- The launch whose last lines show: the one picked, else the newest.
		local shownrun = if shown then findrun(shown) else nil
		if shownrun and shownrun.session ~= session then
			shownrun = here[1]
		end
		-- Each launch row, the shown one followed by its output lines, boxed
		-- together in its state's color.
		local groups: { Group } = {}
		for _, r in here do
			local elapsed = r.took or (tern.now() - r.started)
			local label, tone, actions, color
			if r.status == nil then
				label, tone, color = "⟳", "accent", "var(--accent)"
				actions = { { id = "input", label = "Input" }, { id = "stop", label = "Ferma" } }
			else
				if r.stopped then
					label, tone, color = "■", "warn", "var(--warn)"
				elseif r.status == 0 then
					label, tone, color = "✓", "ok", "var(--ok)"
				else
					label, tone, color = "✗ " .. tostring(r.status), "error", "var(--bad)"
				end
				actions = { { id = "again", label = "Rilancia" }, { id = "clear", label = "Pulisci" } }
			end
			table.insert(actions, { id = "popup", label = "Output" })
			table.insert(rows, { id = r.key, label = label, text = clip(r.label .. " · " .. duration(elapsed), MAX_TEXT), tone = tone, actions = actions })
			local from = #rows
			if r == shownrun and budget > 0 then
				for _, row in outrows(r.out, math.min(OUT_LINES, budget)) do
					table.insert(rows, row)
				end
			end
			table.insert(groups, { from = from, to = #rows, color = color })
		end
		if err then
			table.insert(rows, { text = clip(err, MAX_TEXT), tone = "error" })
		elseif dir and #buttons == 0 then
			table.insert(rows, { text = "Nessun bottone: aggiungili dal blocco", tone = "muted" })
		elseif not dir then
			table.insert(rows, { text = "Nessuna cartella: scegline una con Cambia", tone = "muted" })
		end
		-- The buttons last, each a colored button (paint).
		local first = #rows + 1
		for _, b in buttons do
			if #rows >= MAX_ROWS then
				break
			end
			table.insert(shownbuttons, b)
			table.insert(rows, {
				id = "b:" .. string.sub(b.id, 1, 62),
				text = clip(b.label, MAX_TEXT),
				actions = { { id = "launch", label = "Avvia" } },
			})
		end
		paint(first, shownbuttons, groups)
	else
		paint(0, shownbuttons, {})
	end

	-- The bar: this session's newest launch, and how many more run.
	local text, icon, tone = "Script", nil, nil
	local top = here[1]
	if top then
		local elapsed = top.took or (tern.now() - top.started)
		if top.status == nil then
			text, icon, tone = top.label .. " " .. duration(elapsed), "play", "accent"
		elseif top.stopped then
			text, icon, tone = top.label .. " fermato", "stop", "warn"
		elseif top.status == 0 then
			text, icon, tone = top.label .. " " .. duration(elapsed), "check", "ok"
		else
			text, icon, tone = top.label .. " errore", "x-circle", "error"
		end
		local others = running(here) - (if top.status == nil then 1 else 0)
		if others > 0 then
			text ..= " +" .. tostring(others)
		end
	end
	view = { text = clip(text, 40), icon = icon, tone = tone, card = rows }
end

local function redraw()
	rebuild()
	tern.chrome.refresh()
end

-- Session folder.

local function dirs(): { [string]: string }
	local ok, v = pcall(tern.kv.get, KV_DIRS)
	return if ok and type(v) == "table" then v else {}
end

local function remember(name: string, path: string)
	local all = dirs()
	all[name] = path
	tern.kv.set(KV_DIRS, all)
end

-- Whether the board this widget opened is open in tab `tab` (the active
-- one): closed (its X) it is forgotten; left in another tab or session, a
-- click here opens a new one in this tab.
local function boardin(cx: WindowCx, tab: number?): boolean
	if not board then
		return false
	end
	if not cx.session:pane(board) then
		board = nil
		return false
	end
	return tab ~= nil and cx.session:tab_of(board) == tab
end

-- The active tab, from the focused pane.
local function activetab(cx: WindowCx): number?
	local focused = cx.session:focused()
	return if focused then cx.session:tab_of(focused) else nil
end

-- Reads the session's folder and its buttons again.
local function reload(cx: WindowCx, tab: number?)
	boardshown = boardin(cx, tab or activetab(cx))
	local okc, cur = pcall(function()
		return cx.sessions:current()
	end)
	session = if okc and cur then cur.name else ""
	local saved = dirs()[session]
	if type(saved) == "string" and common.isdir(saved) then
		dir, remembered = saved, true
	else
		dir, remembered = nil, false
		local focused = cx.session:focused()
		local info = if focused then cx.session:pane(focused) else nil
		local cwd = if info and info.cwd and info.cwd ~= "" then plain(info.cwd) else nil
		if cwd and common.isdir(cwd) then
			dir = cwd
			-- The first folder with a config file: this session keeps it.
			if session ~= "" and tern.fs.exists(common.join(cwd, common.CONFIG_NAME)) then
				remember(session, cwd)
				remembered = true
			end
		end
	end
	if dir then
		buttons, err = common.load(dir)
	else
		buttons, err = {}, nil
	end
	redraw()
end

-- Launches.

local function readlog(r: Run)
	local ok, text = pcall(tern.fs.read, r.log, MAX_OUT * 4)
	if ok then
		r.out = if #text > MAX_OUT then string.sub(text, #text - MAX_OUT + 1) else text
	end
end

-- One timer for every launch, running while one does: reads the logs shown
-- (in the card or in an open canvas) and redraws.
local function poll()
	if polling then
		return
	end
	polling = true
	local function tick(cx: WindowCx?)
		if running(runs) == 0 then
			polling = false
			return
		end
		for _, r in runs do
			if r.status == nil and (r.key == shown or r.pane) then
				readlog(r)
				if cx then
					popuprefresh(cx, r)
				end
			end
		end
		redraw()
		tern.timer(POLL_MS, tick)
	end
	tern.timer(POLL_MS, tick)
end

-- Drops the oldest finished launches of a session past MAX_RUNS.
local function prune(name: string)
	local count = 0
	for _, r in runs do
		if r.session == name then
			count += 1
		end
	end
	local i = #runs
	while count > MAX_RUNS and i >= 1 do
		local r = runs[i]
		if r.session == name and r.status ~= nil then
			table.remove(runs, i)
			count -= 1
		end
		i -= 1
	end
end

local function start(cx: WindowCx, b: Button, args: { string })
	if b.path == "" or not tern.fs.exists(b.path) then
		cx:toast("error", "Script non trovato", if b.path ~= "" then b.path else "Nessun percorso: modifica il bottone dal blocco")
		return
	end
	seq += 1
	-- Per window and per launch; this window's earlier files go, except those
	-- of launches still running.
	local key = cx:window_key()
	local prefix = "widget-" .. (if key == "" then "0" else (string.gsub(key, "[^%w]", "_"))) .. "-"
	local keep: { [string]: boolean } = {}
	for _, r in runs do
		if r.status == nil then
			keep[common.basename(r.log)] = true
		end
	end
	for _, name in ipairs(tern.fs.list(tern.plugin.data)) do
		if string.sub(name, 1, #prefix) == prefix and not keep[string.match(name, "^(.-%.log)") or name] then
			pcall(tern.fs.remove, common.join(tern.plugin.data, name))
		end
	end
	local log = common.join(tern.plugin.data, string.format("%s%d-%d.log", prefix, math.floor(tern.now()), seq))
	local r: Run = {
		key = "r" .. tostring(seq),
		session = session,
		id = b.id,
		label = b.label,
		path = b.path,
		args = args,
		started = tern.now(),
		stopped = false,
		out = "",
		log = log,
		pidfile = log .. ".pid",
		input = log .. ".in",
	}
	table.insert(runs, 1, r)
	shown = r.key
	prune(session)
	pcall(tern.fs.write, r.input, "")
	pcall(tern.fs.write, log, "")
	local env = common.runenv(b.path, args, log, r.pidfile, r.input)
	local ok, perr = pcall(tern.process.run, common.ps("run.ps1"), { cwd = common.dirname(b.path), env = env }, function(res, ncx)
		readlog(r)
		local extra = common.trim(res.stderr)
		if extra ~= "" then
			r.out ..= "\27[31m" .. extra .. "\27[0m\n"
		end
		r.status = res.status
		r.took = tern.now() - r.started
		if ncx then
			popuprefresh(ncx, r)
		end
		if findrun(r.key) then
			redraw()
		end
	end)
	if not ok then
		r.status, r.took = -1, 0
		r.out = "\27[31m" .. tostring(perr) .. "\27[0m\n"
	end
	redraw()
	poll()
end

-- Asks each `{?Nome}` in turn (prefilled with its last value), keeps the
-- values as the button's last ones in the config file, then launches.
local function askandstart(cx: WindowCx, b: Button, args: { string })
	local names = common.placeholders(b.params)
	local values: { [string]: string } = {}
	local folder = dir
	local function ask(i: number, wcx: WindowCx)
		if i > #names then
			if #names > 0 and folder then
				pcall(function()
					local fresh = common.load(folder)
					local _, fb = common.find(fresh, b.id)
					if fb then
						for name, v in values do
							fb.last[name] = v
						end
						common.store(folder, fresh)
					end
				end)
			end
			start(wcx, b, common.expand(args, values))
			return
		end
		local name = names[i]
		wcx:prompt({ value = b.last[name] or "", placeholder = b.label .. ": " .. name, icon = "run", action = "avanti" })
			:next(function(text, _e, ncx)
				if text ~= nil and ncx ~= nil then
					values[name] = text
					ask(i + 1, ncx)
				end
			end)
	end
	ask(1, cx)
end

-- A click on Avvia: as in the block, a button whose script already runs asks
-- before a second copy starts.
local function launch(cx: WindowCx, id: string)
	if not dir then
		return
	end
	local list, lerr = common.load(dir)
	local _, b = common.find(list, id)
	if lerr or not b then
		reload(cx)
		return
	end
	local args, perr = common.splitparams(b.params)
	if not args then
		cx:toast("error", "Parametri non validi", (perr or "") .. ": modifica il bottone dal blocco")
		return
	end
	local btn, argv = b, args
	for _, r in runs do
		if r.id == id and r.status == nil then
			cx:pick({
				items = {
					{ label = "Avvia un'altra copia", icon = "play", go = true },
					{ label = "Annulla", icon = "x" },
				},
				placeholder = "«" .. b.label .. "» è già in esecuzione",
				icon = "run",
			}):next(function(item, _e, ncx)
				if item and item.go and ncx then
					askandstart(ncx, btn, argv)
				end
			end)
			return
		end
	end
	askandstart(cx, b, args)
end

local function sendinput(cx: WindowCx, r: Run)
	if r.status ~= nil then
		return
	end
	cx:prompt({ placeholder = "Input per «" .. r.label .. "»", icon = "keyboard", action = "invia" }):next(function(text, _e, ncx)
		if text == nil or r.status ~= nil then
			return
		end
		local line = string.gsub(text, "[\r\n]", " ")
		local ok, prev = pcall(tern.fs.read, r.input)
		local wok, werr = pcall(tern.fs.write, r.input, (if ok then prev else "") .. line .. "\n")
		if not wok and ncx then
			ncx:toast("error", "Input non inviato", tostring(werr))
		end
	end)
end

local function stop(cx: WindowCx, r: Run)
	if r.status ~= nil then
		return
	end
	local ok, pid = pcall(tern.fs.read, r.pidfile)
	pid = if ok then common.trim(pid) else ""
	if not string.match(pid, "^%d+$") then
		cx:toast("error", "Impossibile fermare lo script", "PID non disponibile")
		return
	end
	r.stopped = true
	tern.process.run({ "taskkill.exe", "/PID", pid, "/T", "/F" }, {}, function(_r) end)
end

local function pickdir(_cx: WindowCx)
	local name = session
	local argv = common.ps("pick.ps1")
	table.insert(argv, "folder")
	tern.process.run(argv, { env = { CSB_INITIAL = dir or "" } }, function(res, ncx)
		if res.status ~= 0 then
			if ncx then
				ncx:toast("error", "Selettore non riuscito", common.trim(res.stderr))
			end
			return
		end
		local choice = common.trim(res.stdout)
		if choice == "" or name == "" then
			return
		end
		remember(name, choice)
		if ncx then
			reload(ncx)
		end
	end)
end

-- The block on this session's folder, floating over the focused block of
-- the active tab; a second click closes it.
local function toggleblock(cx: WindowCx)
	if boardin(cx, activetab(cx)) then
		cx.layout:close(board :: number)
		board, boardshown = nil, false
		redraw()
		return
	end
	local over = cx.session:focused()
	local pane = cx:new_block(BLOCK_KIND, if dir then { dir } else nil, "beside", { focus = true })
	if not pane then
		cx:toast("error", "Impossibile aprire il blocco Script Buttons")
		return
	end
	board, boardshown = pane, true
	cx.layout:float(pane, over, "br", { focus = true })
	redraw()
end

-- The launch's full output in a canvas floating over the focused block,
-- kept up to date while it runs; a second click brings the same one back.
local function openpopup(cx: WindowCx, r: Run)
	readlog(r)
	shown = r.key
	if r.pane and cx.canvas:get(r.pane) then
		popuprefresh(cx, r)
		cx.layout:focus(r.pane)
		redraw()
		return
	end
	local over = cx.session:focused()
	local view, title = popupview(r)
	local pane, perr = cx.canvas:open({
		title = title,
		about = "Output completo di uno script lanciato dal widget Script Buttons.",
		view = view,
		how = "beside",
		focus = true,
	})
	if not pane then
		cx:toast("error", "Impossibile aprire l'output", perr)
		return
	end
	r.pane = pane
	cx.layout:float(pane, over, "br", { focus = true, size = POPUP_SIZE })
	redraw()
end

-- Registrations.

tern.chrome.widget(WIDGET, {
	name = "Script Buttons",
	description = "Lancia gli script dei bottoni della sessione e mostra l'output",
	icon = "run",
	render = function(_pane)
		return view
	end,
})

tern.on("widget_action", function(ev, cx)
	if ev.widget ~= WIDGET then
		return false
	end
	local r = findrun(ev.row)
	if ev.act == "launch" and string.sub(ev.row, 1, 2) == "b:" then
		local short = string.sub(ev.row, 3)
		for _, b in buttons do
			if string.sub(b.id, 1, 62) == short then
				launch(cx, b.id)
				break
			end
		end
	elseif ev.act == "pick" then
		pickdir(cx)
	elseif ev.act == "block" then
		toggleblock(cx)
	elseif ev.act == "compact" then
		compact = not compact
		tern.kv.set(KV_COMPACT, compact)
		redraw()
	elseif r then
		if ev.act == "input" then
			sendinput(cx, r)
		elseif ev.act == "stop" then
			stop(cx, r)
		elseif ev.act == "popup" then
			openpopup(cx, r)
		elseif ev.act == "again" then
			local _, b = common.find(buttons, r.id)
			start(cx, b or { id = r.id, label = r.label, path = r.path, color = "", note = "", params = "", last = {} }, r.args)
		elseif ev.act == "clear" and r.status ~= nil then
			table.remove(runs, table.find(runs, r) :: number)
			if shown == r.key then
				local here = mine()
				shown = if here[1] then here[1].key else nil
			end
			redraw()
		end
	end
	return true
end)

-- Focus moves with every session switch: read the folder and buttons again.
tern.on("focus", function(ev, cx)
	reload(cx, ev.tab)
end)

-- The board closed with its own X: the button offers to open it again.
tern.on("pane_closed", function(ev, _cx)
	if ev.pane == board then
		board, boardshown = nil, false
		redraw()
	end
end)

tern.command({
	id = "open-board",
	title = "Script Buttons: apri o chiudi il blocco mobile",
	icon = "run",
	run = function(cx)
		reload(cx)
		toggleblock(cx)
	end,
})

compact = tern.kv.get(KV_COMPACT) == true
rebuild()

-- window_start runs once per window, not after a plugin reload: a timer
-- reads the folder in both cases.
tern.timer(0, function(cx)
	if cx then
		reload(cx)
	end
end)
