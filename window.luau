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
local POLL_MS = 1000
-- Launches kept per session: past this the oldest finished ones go.
local MAX_RUNS = 4
local OUT_LINES = 40
local POPUP_SIZE = { 720, 420 }
local MAX_OUT = 64 * 1024
local MAX_TEXT = 200
-- A card shows 32 rows; the folder row is always the last.
local MAX_ROWS = 32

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

local function rebuild()
	local rows: { Row } = {}
	local here = mine()
	for _, r in here do
		local elapsed = r.took or (tern.now() - r.started)
		local label, tone, actions
		if r.status == nil then
			label, tone = "⟳", "accent"
			actions = { { id = "input", label = "Input" }, { id = "stop", label = "Ferma" } }
		else
			if r.stopped then
				label, tone = "■", "warn"
			elseif r.status == 0 then
				label, tone = "✓", "ok"
			else
				label, tone = "✗ " .. tostring(r.status), "error"
			end
			actions = { { id = "again", label = "Rilancia" }, { id = "clear", label = "Pulisci" } }
		end
		table.insert(actions, { id = "popup", label = "Output" })
		table.insert(rows, { id = r.key, label = label, text = clip(r.label .. " · " .. duration(elapsed), MAX_TEXT), tone = tone, actions = actions })
	end
	local r = if shown then findrun(shown) else nil
	if r and r.session ~= session then
		r = here[1]
	end
	if r then
		for _, row in outrows(r.out, OUT_LINES) do
			table.insert(rows, row)
		end
	end
	if err then
		table.insert(rows, { text = clip(err, MAX_TEXT), tone = "error" })
	elseif dir and #buttons == 0 then
		table.insert(rows, { text = "Nessun bottone: aggiungili dal blocco", tone = "muted" })
	elseif not dir then
		table.insert(rows, { text = "Nessuna cartella: scegline una con Cambia", tone = "muted" })
	end
	for _, b in buttons do
		if #rows >= MAX_ROWS - 1 then
			break
		end
		table.insert(rows, {
			id = "b:" .. string.sub(b.id, 1, 62),
			text = clip(common.dot(b.color) .. " " .. b.label, MAX_TEXT),
			actions = { { id = "launch", label = "Avvia" } },
		})
	end
	table.insert(rows, {
		id = "dir",
		text = "📁 " .. (if dir then clip(dir, MAX_TEXT - 2) else "nessuna cartella"),
		tone = if remembered then nil else "muted",
		actions = { { id = "pick", label = "Cambia" }, { id = "block", label = "Apri blocco" } },
	})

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

-- Reads the session's folder and its buttons again.
local function reload(cx: WindowCx)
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

-- The block on this session's folder, floating over the focused block.
local function openblock(cx: WindowCx)
	local over = cx.session:focused()
	local pane = cx:new_block(BLOCK_KIND, if dir then { dir } else nil, "beside", { focus = true })
	if not pane then
		cx:toast("error", "Impossibile aprire il blocco Script Buttons")
		return
	end
	cx.layout:float(pane, over, "br", { focus = true })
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
		openblock(cx)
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
tern.on("focus", function(_ev, cx)
	reload(cx)
end)

tern.command({
	id = "open-board",
	title = "Script Buttons: apri il blocco mobile",
	icon = "run",
	run = function(cx)
		reload(cx)
		openblock(cx)
	end,
})

rebuild()

-- window_start runs once per window, not after a plugin reload: a timer
-- reads the folder in both cases.
tern.timer(0, function(cx)
	if cx then
		reload(cx)
	end
end)
