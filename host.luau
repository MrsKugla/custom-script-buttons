--!strict
-- Block `custom-script-buttons.board`: colored buttons that launch local
-- scripts. Several can run at once, each in its own folding card under them.
--
-- The button list lives in `script-buttons.json`, in a folder chosen per
-- block (the pane's directory when the block opens, else asked first). The
-- file is re-read before every change, so blocks sharing a folder don't undo
-- each other's edits.
--
-- The buttons are one SVG (exact hex colors, alpha fill, solid border), with
-- a grid of transparent hit areas laid over it in the same proportions, so it
-- stays aligned when it scales. Moving a button: its dot picks it up, then
-- each button offers a "before" and an "after" half; hovering one draws the
-- insertion bar (CSS only: plugins never see the pointer), a click drops it.

local ui = tern.ui

local CONFIG_NAME = "script-buttons.json"

-- The version shown in the block, read from the manifest so plugin.toml stays
-- the only place that holds it.
local VERSION = (function(): string
	local ok, text = pcall(tern.fs.read, "plugin.toml", 64 * 1024)
	return if ok then string.match(text, '\nversion%s*=%s*"([^"]+)"') or "?" else "?"
end)()
local CELL_W, CELL_H, LANE, BTN_H, INSET = 200, 84, 28, 48, 6
local FILL_ALPHA = 0.22
local POLL_MS = 250
local MAX_OUT = 256 * 1024
local SAVED_OUT = 16 * 1024
-- Cards kept in the block: past this the oldest finished ones go.
local MAX_RUNS = 12
-- Finished cards kept across a reload or restart, newest first.
local MAX_SAVED = 8
local PRESETS = { "#7c6cf0", "#3b82f6", "#14b8a6", "#22c55e", "#eab308", "#f97316", "#ef4444", "#ec4899" }

-- `params` is appended to the launch command; `{?Nome}` in it is asked at each
-- launch, and `last` keeps the last value given for each name.
type Button = {
	id: string,
	label: string,
	path: string,
	color: string,
	note: string,
	params: string,
	last: { [string]: string },
}
type Field = { text: string, caret: number }
type FormKey = "label" | "path" | "params" | "note" | "color"
type Form = {
	id: string?,
	focus: FormKey,
	label: Field,
	path: Field,
	params: Field,
	note: Field,
	color: Field,
	errs: { [string]: string },
}
type Run = {
	-- Identity of the card among the block's runs ("r1", "r2", …).
	key: string,
	id: string,
	label: string,
	started: number,
	took: number?,
	status: number?,
	out: string,
	log: string,
	pidfile: string,
	stopped: boolean,
	-- The launch arguments, for Rilancia; nil for a run restored from an older save.
	args: { string }?,
	-- Script file name and arguments, shown above the output.
	cmd: string,
	input: string,
	-- Unfolded card: only these read their log while running and send their output.
	open: boolean,
	stdin: Field,
}
-- A launch of a button that is already running, waiting for confirmation.
-- `args` is set for Rilancia; nil means the normal launch (placeholders asked).
type Dup = { id: string, args: { string }? }
type State = {
	dir: string?,
	dirField: Field,
	buttons: { Button },
	err: string?,
	-- The button being moved: picked up by its dot, dropped by a click.
	carry: string?,
	form: Form?,
	confirm: string?,
	ask: Ask?,
	dup: Dup?,
	-- Newest first.
	runs: { Run },
	seq: number,
	-- The card whose input field has the keys.
	stdinRun: string?,
	-- Whether the log poller is armed.
	ticking: boolean,
	picking: boolean,
}

-- The values asked before launching a button whose parameters hold `{?Nome}`.
type Ask = {
	id: string,
	names: { string },
	fields: { Field },
	focus: number,
}

-- Text fields: caret counted in code points, sent to Tern in UTF-16 units.

local function cplen(text: string): number
	return utf8.len(text) or #text
end

local function byteat(text: string, cp: number): number
	return utf8.offset(text, cp + 1) or (#text + 1)
end

local function units(text: string, cp: number): number
	local n, i = 0, 0
	for _, code in utf8.codes(text) do
		if i >= cp then
			break
		end
		n += if code > 0xFFFF then 2 else 1
		i += 1
	end
	return n
end

local function field(text: string): Field
	return { text = text, caret = cplen(text) }
end

-- Code point index at a UTF-16 offset (Tern's native editing counts in UTF-16).
local function cpat(text: string, u: number): number
	local n, i = 0, 0
	for _, code in utf8.codes(text) do
		if n >= u then
			break
		end
		n += if code > 0xFFFF then 2 else 1
		i += 1
	end
	return i
end

-- Applies a native edit event: replaces from..to (UTF-16) with text, caret at cursor.
-- An edit computed against another text (len differs) is stale and dropped.
local function fsplice(f: Field, ev: { [string]: any }, multiline: boolean)
	if ev.len ~= units(f.text, cplen(f.text)) or utf8.len(ev.text or "") == nil then
		return
	end
	local raw = string.gsub(ev.text or "", "\r\n?", "\n")
	local text = if multiline then raw else (string.gsub(raw, "\n+", " "))
	local a, b = cpat(f.text, ev.from), cpat(f.text, ev.to)
	if a > b then
		a, b = b, a
	end
	f.text = string.sub(f.text, 1, byteat(f.text, a) - 1) .. text .. string.sub(f.text, byteat(f.text, b))
	-- Tern's cursor counts the text as it sent it; after joining lines, put the caret after the insert.
	local caret = if text == ev.text and type(ev.cursor) == "number" then cpat(f.text, ev.cursor) else a + cplen(text)
	f.caret = math.clamp(caret, 0, cplen(f.text))
end

local function finsert(f: Field, s: string)
	if utf8.len(s) == nil then
		return
	end
	local b = byteat(f.text, f.caret)
	f.text = string.sub(f.text, 1, b - 1) .. s .. string.sub(f.text, b)
	f.caret += cplen(s)
end

local function fedit(f: Field, key: Key): boolean
	local name = key.name
	if name == "backspace" then
		if f.caret > 0 then
			local a, b = byteat(f.text, f.caret - 1), byteat(f.text, f.caret)
			f.text = string.sub(f.text, 1, a - 1) .. string.sub(f.text, b)
			f.caret -= 1
		end
	elseif name == "delete" then
		if f.caret < cplen(f.text) then
			local a, b = byteat(f.text, f.caret), byteat(f.text, f.caret + 1)
			f.text = string.sub(f.text, 1, a - 1) .. string.sub(f.text, b)
		end
	elseif name == "left" then
		f.caret = math.max(0, f.caret - 1)
	elseif name == "right" then
		f.caret = math.min(cplen(f.text), f.caret + 1)
	elseif name == "home" then
		f.caret = 0
	elseif name == "end" then
		f.caret = cplen(f.text)
	elseif name == "paste" then
		finsert(f, (string.gsub(key.text or "", "[\r\n]+", " ")))
	elseif key.text and key.text ~= "" and not key.meta and (key.ctrl == key.alt) then
		-- ctrl+alt together is AltGr on European layouts (# @ [ ] on Italian).
		finsert(f, key.text)
	else
		return false
	end
	return true
end

local function input(key: string, f: Field, focused: boolean, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.key = key
	p.text = f.text
	p.cursor = if focused then units(f.text, f.caret) else nil
	return ui.node("input", p)
end

-- Paths and config file.

local function join(dir: string, name: string): string
	if string.match(dir, "[\\/]$") then
		return dir .. name
	end
	return dir .. "\\" .. name
end

local function basename(path: string): string
	return string.match(path, "([^\\/]+)[\\/]*$") or path
end

local function dirname(path: string): string?
	return string.match(path, "^(.*)[\\/][^\\/]*$")
end

local function trim(s: string): string
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function normhex(s: string): string?
	local t = string.lower(trim(s))
	if string.sub(t, 1, 1) ~= "#" then
		t = "#" .. t
	end
	if string.match(t, "^#%x%x%x%x%x%x$") then
		return t
	end
	local r, g, b = string.match(t, "^#(%x)(%x)(%x)$")
	if r and g and b then
		return "#" .. r .. r .. g .. g .. b .. b
	end
	return nil
end

local function isdir(path: string): boolean
	local ok, _ = pcall(tern.fs.list, path)
	return ok
end

-- Saved launch arguments: the strings of a JSON array.
local function lastargs(v: { any }): { string }
	local out = {}
	for _, x in ipairs(v) do
		if type(x) == "string" then
			table.insert(out, x)
		end
	end
	return out
end

-- The `last` object of a button in the JSON: string values only.
local function lastvalues(v: any): { [string]: string }
	local out: { [string]: string } = {}
	if type(v) == "table" then
		for k, x in pairs(v) do
			if type(k) == "string" and type(x) == "string" then
				out[k] = x
			end
		end
	end
	return out
end

-- Launch parameters: split into arguments as a console would, double quotes
-- grouping spaces (and dropped). A `{?Nome}` placeholder is kept whole, even
-- with spaces in its name, and stays inside its argument. Returns the
-- arguments, or nil and why.
local function splitparams(text: string): ({ string }?, string?)
	local args: { string } = {}
	local cur, has, quoted = {}, false, false
	local i = 1
	while i <= #text do
		local c = string.sub(text, i, i)
		if string.sub(text, i, i + 1) == "{?" then
			local close = string.find(text, "}", i + 2, true)
			if not close then
				return nil, "Segnaposto senza } di chiusura"
			end
			if trim(string.sub(text, i + 2, close - 1)) == "" then
				return nil, "Segnaposto senza nome: scrivi {?Nome}"
			end
			table.insert(cur, string.sub(text, i, close))
			has = true
			i = close
		elseif c == '"' then
			quoted = not quoted
			has = true
		elseif not quoted and string.match(c, "%s") then
			if has then
				table.insert(args, table.concat(cur))
			end
			cur, has = {}, false
		else
			table.insert(cur, c)
			has = true
		end
		i += 1
	end
	if quoted then
		return nil, "Virgolette non chiuse"
	end
	if has then
		table.insert(args, table.concat(cur))
	end
	return args, nil
end

-- The placeholder names in `text`, each once, in order of appearance.
local function placeholders(text: string): { string }
	local names, seen = {}, {}
	for raw in string.gmatch(text, "{%?([^}]*)}") do
		local name = trim(raw)
		if name ~= "" and not seen[name] then
			seen[name] = true
			table.insert(names, name)
		end
	end
	return names
end

-- The arguments with every placeholder replaced by its value.
local function expand(args: { string }, values: { [string]: string }): { string }
	local out = {}
	for i, a in ipairs(args) do
		out[i] = (string.gsub(a, "{%?([^}]*)}", function(raw)
			return values[trim(raw)] or ""
		end))
	end
	return out
end

-- Arguments as one readable line, quoting the ones with spaces.
local function showargs(args: { string }): string
	local parts = {}
	for i, a in ipairs(args) do
		parts[i] = if a == "" or string.find(a, "%s") then '"' .. a .. '"' else a
	end
	return table.concat(parts, " ")
end

local function load(dir: string): ({ Button }, string?)
	local path = join(dir, CONFIG_NAME)
	if not tern.fs.exists(path) then
		return {}, nil
	end
	local ok, text = pcall(tern.fs.read, path, 1024 * 1024)
	if not ok then
		return {}, "Impossibile leggere " .. path
	end
	if string.sub(text, 1, 3) == "\239\187\191" then
		text = string.sub(text, 4)
	end
	local okj, data = pcall(tern.json.decode, text)
	if not okj or type(data) ~= "table" or type(data.buttons) ~= "table" then
		return {}, CONFIG_NAME .. " non è un JSON valido: correggilo o cancellalo, poi premi Ricarica"
	end
	local list: { Button } = {}
	local seen: { [string]: boolean } = {}
	for _, b in ipairs(data.buttons) do
		if type(b) == "table" and type(b.id) == "string" and not seen[b.id] then
			seen[b.id] = true
			table.insert(list, {
				id = b.id,
				label = if type(b.label) == "string" then b.label else "?",
				path = if type(b.path) == "string" then b.path else "",
				color = (if type(b.color) == "string" then normhex(b.color) else nil) or PRESETS[1],
				note = if type(b.note) == "string" then b.note else "",
				params = if type(b.params) == "string" then b.params else "",
				last = lastvalues(b.last),
			})
		end
	end
	return list, nil
end

local function store(dir: string, list: { Button })
	local out = {}
	for i, b in ipairs(list) do
		local last = if next(b.last) then b.last else nil
		out[i] = {
			id = b.id,
			label = b.label,
			path = b.path,
			color = b.color,
			note = if b.note ~= "" then b.note else nil,
			params = if b.params ~= "" then b.params else nil,
			last = last,
		}
	end
	tern.fs.write(join(dir, CONFIG_NAME), tern.json.encode({ version = 1, buttons = tern.json.array(out) }, true) .. "\n")
end

local function find(list: { Button }, id: string): (number?, Button?)
	for i, b in ipairs(list) do
		if b.id == id then
			return i, b
		end
	end
	return nil, nil
end

-- Re-reads the file, applies `change` to the fresh list and writes it back.
-- Returns false (and shows why) when the file can't be used.
local function mutate(state: State, cx: BlockCx, change: ({ Button }) -> ()): boolean
	local dir = state.dir
	if not dir then
		return false
	end
	local list, err = load(dir)
	if err then
		state.err = err
		return false
	end
	change(list)
	local ok, werr = pcall(store, dir, list)
	if not ok then
		cx:toast("error", "Salvataggio non riuscito", tostring(werr))
		state.buttons = list
		return false
	end
	state.buttons, state.err = list, nil
	return true
end

local function usedir(state: State, cx: BlockCx, dir: string)
	state.dir = dir
	state.carry, state.form, state.confirm, state.ask = nil, nil, nil, nil
	local list, err = load(dir)
	state.buttons, state.err = list, err
	if not err and not tern.fs.exists(join(dir, CONFIG_NAME)) then
		local ok, werr = pcall(store, dir, list)
		if not ok then
			state.err = "Impossibile creare " .. join(dir, CONFIG_NAME) .. ": " .. tostring(werr)
		end
	end
end

-- Processes.

local function alive(pane: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == pane then
			return true
		end
	end
	return false
end

local function ps(script: string): { string }
	return {
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-ExecutionPolicy",
		"Bypass",
		"-WindowStyle",
		"Hidden",
		"-File",
		join(tern.plugin.dir, script),
	}
end

-- How each kind of Windows script is started, by extension.
local function argv_for(path: string): { string }
	local ext = string.lower(string.match(path, "%.([%w]+)$") or "")
	if ext == "ps1" then
		return { "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", path }
	elseif ext == "py" or ext == "pyw" then
		return { "python", "-u", path }
	elseif ext == "exe" or ext == "com" then
		return { path }
	elseif ext == "vbs" or ext == "vbe" or ext == "js" or ext == "jse" or ext == "wsf" then
		return { "cscript.exe", "//nologo", path }
	end
	-- .bat, .cmd and anything else: cmd runs it, through its file association if needed.
	return { "cmd.exe", "/d", "/c", path }
end

-- Runs pick.ps1 (`file`, `folder` or `color`) and hands back the choice, or nil.
local function picker(state: State, cx: BlockCx, mode: string, env: { [string]: string }, done: (string?) -> ())
	if state.picking then
		return
	end
	state.picking = true
	local argv = ps("pick.ps1")
	table.insert(argv, mode)
	tern.process.run(argv, { env = env }, function(r)
		state.picking = false
		if not alive(cx.pane) then
			return
		end
		local choice = trim(r.stdout)
		if r.status ~= 0 then
			cx:toast("error", "Selettore non riuscito", trim(r.stderr))
			cx:render()
			return
		end
		done(if choice ~= "" then choice else nil)
		cx:render()
	end)
end

local function readlog(run: Run)
	local ok, text = pcall(tern.fs.read, run.log)
	if ok then
		if #text > MAX_OUT then
			text = "…\n" .. string.sub(text, #text - MAX_OUT + 1)
		end
		run.out = text
	end
end

local function findrun(state: State, key: string): Run?
	for _, run in ipairs(state.runs) do
		if run.key == key then
			return run
		end
	end
	return nil
end

local function isrunning(state: State, id: string): boolean
	for _, run in ipairs(state.runs) do
		if run.id == id and run.status == nil then
			return true
		end
	end
	return false
end

-- Drops the oldest finished cards past MAX_RUNS; running ones always stay.
local function prune(state: State)
	while #state.runs > MAX_RUNS do
		local drop = nil
		for i = #state.runs, 1, -1 do
			if state.runs[i].status ~= nil then
				drop = i
				break
			end
		end
		if not drop then
			return
		end
		table.remove(state.runs, drop)
	end
end

-- One timer for every run of the block: reads the logs of the open running
-- cards and redraws once per tick. Folded cards skip the read; their log is
-- read when they open or end.
local function poll(state: State, cx: BlockCx)
	if state.ticking then
		return
	end
	state.ticking = true
	local function tick()
		if not alive(cx.pane) then
			state.ticking = false
			return
		end
		local live, changed = false, false
		for _, run in ipairs(state.runs) do
			if run.status == nil then
				live = true
				if run.open then
					local before = run.out
					readlog(run)
					changed = changed or run.out ~= before
				end
			end
		end
		if changed then
			cx:render()
		end
		if live then
			tern.timer(POLL_MS, tick)
		else
			state.ticking = false
		end
	end
	tern.timer(POLL_MS, tick)
end

local function start(state: State, cx: BlockCx, b: Button, args: { string }): Run?
	if b.path == "" or not tern.fs.exists(b.path) then
		cx:toast("error", "Script non trovato", if b.path ~= "" then b.path else "Nessun percorso: modifica il bottone")
		return nil
	end
	state.seq += 1
	-- Per run, not per pane: a script left running by a plugin reload must not
	-- read the next run's input or write into its log.
	local log = join(tern.plugin.data, string.format("run-%d-%d-%d.log", cx.pane, math.floor(tern.now()), state.seq))
	-- This pane's files from earlier runs go, except those of runs still going.
	local keep: { [string]: boolean } = {}
	for _, r in ipairs(state.runs) do
		if r.status == nil then
			keep[basename(r.log)] = true
		end
	end
	for _, name in ipairs(tern.fs.list(tern.plugin.data)) do
		if string.match(name, "^run%-" .. tostring(cx.pane) .. "[%-.]") and not keep[string.match(name, "^(.-%.log)") or name] then
			pcall(tern.fs.remove, join(tern.plugin.data, name))
		end
	end
	local run: Run = {
		key = "r" .. tostring(state.seq),
		id = b.id,
		label = b.label,
		started = tern.now(),
		out = "",
		log = log,
		pidfile = log .. ".pid",
		input = log .. ".in",
		stopped = false,
		args = args,
		cmd = basename(b.path) .. (if #args > 0 then " " .. showargs(args) else ""),
		open = true,
		stdin = field(""),
	}
	table.insert(state.runs, 1, run)
	prune(state)
	pcall(tern.fs.write, run.input, "")
	pcall(tern.fs.write, log, "")
	local argv = argv_for(b.path)
	table.move(args, 1, #args, #argv + 1, argv)
	local env = {
		CSB_ARGV = tern.json.encode(tern.json.array(argv)),
		CSB_LOG = log,
		CSB_PIDFILE = run.pidfile,
		CSB_INPUT = run.input,
		PYTHONUNBUFFERED = "1",
		-- Python's pipes default to the ANSI code page: ask for UTF-8 both ways.
		PYTHONIOENCODING = "utf-8",
		CSB_UTF8 = if string.match(string.lower(b.path), "%.pyw?$") then "1" else "0",
	}
	local ok, err = pcall(tern.process.run, ps("run.ps1"), { cwd = dirname(b.path), env = env }, function(r)
		if not alive(cx.pane) then
			return
		end
		readlog(run)
		local extra = trim(r.stderr)
		if extra ~= "" then
			run.out ..= "\27[31m" .. extra .. "\27[0m\n"
		end
		run.status = r.status
		run.took = tern.now() - run.started
		if findrun(state, run.key) == run then
			cx:render()
		end
	end)
	if not ok then
		run.status, run.took = -1, 0
		run.out = "\27[31m" .. tostring(err) .. "\27[0m\n"
		return run
	end
	poll(state, cx)
	return run
end

-- Sends the run's input line: run.ps1 forwards every new complete line of
-- the input file. The file only grows while the run lasts.
local function send(cx: BlockCx, run: Run)
	if run.status ~= nil then
		return
	end
	local line = string.gsub(run.stdin.text, "[\r\n]", " ")
	local ok, prev = pcall(tern.fs.read, run.input)
	local wok, err = pcall(tern.fs.write, run.input, (if ok then prev else "") .. line .. "\n")
	if not wok then
		cx:toast("error", "Input non inviato", tostring(err))
		return
	end
	run.stdin = field("")
end

local function stop(cx: BlockCx, run: Run)
	if run.status ~= nil then
		return
	end
	local ok, pid = pcall(tern.fs.read, run.pidfile)
	pid = if ok then trim(pid) else ""
	if not string.match(pid, "^%d+$") then
		cx:toast("error", "Impossibile fermare lo script", "PID non disponibile")
		return
	end
	run.stopped = true
	tern.process.run({ "taskkill.exe", "/PID", pid, "/T", "/F" }, {}, function(_r) end)
end

-- SVG drawing.

local function xml(s: string): string
	local t = string.gsub(s, "&", "&amp;")
	t = string.gsub(t, "<", "&lt;")
	t = string.gsub(t, ">", "&gt;")
	t = string.gsub(t, '"', "&quot;")
	return t
end

local function clip(s: string, max: number): string
	if cplen(s) <= max then
		return s
	end
	return string.sub(s, 1, byteat(s, max - 1) - 1) .. "…"
end

local function n(x: number): string
	return string.format("%.1f", x)
end

local function rect(x: number, y: number, label: string, color: string, dot: boolean?, running: boolean?, note: boolean?, carried: boolean?): string
	local w = CELL_W - 2 * INSET
	local parts = {
		string.format(
			'<rect class="%s" x="%s" y="%s" width="%d" height="%d" rx="8" fill="%s" fill-opacity="%s" stroke="%s" stroke-width="2"%s/>',
			if running then "csb-btn csb-running" else "csb-btn",
			n(x + INSET + 1),
			n(y + 1),
			w - 2,
			BTN_H - 2,
			color,
			if running then "0.42" elseif carried then "0.08" else tostring(FILL_ALPHA),
			color,
			if carried then ' stroke-dasharray="6 4"' else ""
		),
		string.format(
			'<text class="csb-label" x="%s" y="%s" text-anchor="middle" font-family="Segoe UI, system-ui, sans-serif" font-size="14" font-weight="500" fill="#e8e8ea">%s</text>',
			n(x + CELL_W / 2),
			n(y + BTN_H / 2 + 5),
			xml(clip(label, 21))
		),
	}
	if note then
		-- Three short lines: "this button has a note", in its own color.
		local nx, ny = x + CELL_W - INSET - 17, y + BTN_H - 15
		table.insert(
			parts,
			string.format(
				'<path d="M%s %sh8M%s %sh8M%s %sh5" stroke="%s" stroke-width="1.6" stroke-linecap="round" opacity="0.85"/>',
				n(nx),
				n(ny),
				n(nx),
				n(ny + 3.5),
				n(nx),
				n(ny + 7),
				color
			)
		)
	end
	if dot ~= nil then
		table.insert(
			parts,
			string.format(
				'<circle class="%s" cx="%s" cy="%s" r="5" fill="%s" stroke="%s" stroke-width="1.5"/>',
				if dot then "csb-dot on" else "csb-dot",
				n(x + CELL_W - INSET - 13),
				n(y + 13),
				if dot then "#ef4444" else "none",
				if dot then "#ef4444" else "#9aa0a6"
			)
		)
	end
	return table.concat(parts)
end

local function gridsvg(state: State, cols: number): (string, number, number)
	local rows = math.ceil(#state.buttons / cols)
	local w, h = cols * CELL_W, rows * CELL_H
	local parts = {}
	local running: { [string]: boolean } = {}
	for _, run in ipairs(state.runs) do
		if run.status == nil then
			running[run.id] = true
		end
	end
	for i, b in ipairs(state.buttons) do
		local c, r = (i - 1) % cols, (i - 1) // cols
		local carried = state.carry == b.id
		table.insert(parts, rect(c * CELL_W, r * CELL_H + LANE, b.label, b.color, carried, running[b.id], b.note ~= "", carried))
	end
	local svg = string.format(
		'<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">%s</svg>',
		w,
		h,
		w,
		h,
		table.concat(parts)
	)
	return svg, w, h
end

-- A keyed line of spans (the `text` builder takes no props).
local function textline(key: string, spans: { Span }): Node
	local node = ui.text(spans)
	local p: { [string]: any } = node.p or {}
	p.key = key
	node.p = p
	return node
end

local blobs: { [string]: string } = {}
local blobCount = 0

local function blob(cx: BlockCx, svg: string): string
	local id = blobs[svg]
	if not id then
		if blobCount > 64 then
			blobs, blobCount = {}, 0
		end
		id = cx:blob(svg, "image/svg+xml")
		blobs[svg] = id
		blobCount += 1
	end
	return id
end

-- Views.

local FORM_INPUTS: { [FormKey]: string } = {
	label = "layer.form.f_label.label",
	path = "layer.form.f_path.r.path",
	params = "layer.form.f_params.params",
	note = "layer.form.f_note.note",
	color = "layer.form.f_color.r.color",
}
local SETUP_INPUT = "main.setup.f.r.dir"
local function stdinid(key: string): string
	return "main.runs." .. key .. ".stdin.line"
end
local FORM_ORDER: { FormKey } = { "label", "path", "params", "note", "color" }

-- The node id of the prompt's field for the i-th placeholder.
local function askinput(i: number): string
	return "layer.ask.f" .. i .. ".v"
end

local function focus(cx: BlockCx, id: string)
	cx:render()
	cx:frame({ { "focus", id } })
end

local function menu(b: Button, i: number, total: number): { any }
	return {
		{ header = b.label },
		{ id = "edit=" .. b.id, label = "Modifica…", icon = "pen" },
		{ id = "left=" .. b.id, label = "Sposta indietro", icon = "arrow-left", disabled = i == 1 },
		{ id = "right=" .. b.id, label = "Sposta avanti", icon = "arrow-right", disabled = i == total },
		"-",
		{ id = "del=" .. b.id, label = "Elimina", icon = "trash", danger = true },
	}
end

local function gridview(state: State, cx: BlockCx): Node
	local count = #state.buttons
	local fit = math.max(1, math.min(12, (cx.cols * 8 - 16) // CELL_W))
	local cols = math.max(1, math.min(count, fit))
	local svg, w, h = gridsvg(state, cols)
	local cells = {}
	for i, b in ipairs(state.buttons) do
		local card = { ui.text({ ui.span(b.label, "strong") }) }
		if b.note ~= "" then
			table.insert(card, ui.md(b.note))
		end
		table.insert(card, ui.text({ ui.span(b.path, "muted path") }))
		if b.params ~= "" then
			table.insert(card, ui.text({ ui.span("Parametri: ", "muted"), ui.span(b.params, "code") }))
		end
		table.insert(card, ui.text({ ui.span("tasto destro: modifica", "dim") }))
		local parts = {
			ui.el("div", {
				key = "hit",
				class = "csb-hit",
				role = "csb.hit",
				hovercard = ui.col(card),
				actions = { click = "run=" .. b.id, menu = menu(b, i, count) },
			}),
			ui.el("div", {
				key = "dot",
				class = "csb-dothit",
				role = "csb.dot",
				title = if state.carry == b.id then "Annulla lo spostamento" else "Sposta questo bottone",
				actions = { click = "carry=" .. b.id },
			}),
		}
		if state.carry then
			-- Two halves over the whole cell: dropping on the left half puts the
			-- carried button before this one, on the right half after it.
			table.insert(parts, ui.el("div", { key = "before", class = "csb-drop csb-before", actions = { click = "drop=" .. i } }))
			table.insert(parts, ui.el("div", { key = "after", class = "csb-drop csb-after", actions = { click = "drop=" .. (i + 1) } }))
		end
		table.insert(cells, ui.el("div", { key = b.id, class = "csb-cell" }, parts))
	end
	return ui.node("image", {
		key = "grid",
		role = "csb.grid",
		blob = blob(cx, svg),
		alt = "Bottoni script",
		w = w,
		h = h,
		actions = { click = "noop" },
	}, {
		ui.el("div", { key = "hits", class = "csb-hits csb-n" .. tostring(cols) .. (if state.carry then " csb-carrying" else "") }, cells),
	})
end

-- One run's card: label and status in the head, so a folded card still says
-- how it went; the command, output and input field in the body, sent only
-- while the card is open.
local function runview(state: State, run: Run): Node
	local status: Node
	local tone, icon, chip
	local controls = {}
	local key = run.key
	if run.status == nil then
		tone, icon, chip = "pending", "play", "running"
		status = ui.node("row", { key = "st", gap = "sm" }, {
			ui.node("spinner", { style = "dots", label = { ui.span("In esecuzione", "pending") } }),
			ui.node("elapsed", { age = tern.now() - run.started }),
		})
		table.insert(controls, ui.button("Ferma", { size = "sm", variant = "danger", icon = "stop", actions = { click = "stop=" .. key } }))
	else
		local secs = string.format("%.1fs", (run.took or 0) / 1000)
		local word
		if run.status == 0 then
			tone, icon, chip, word = "success", "check", "done", "Completato"
		elseif run.stopped then
			tone, icon, chip, word = "warning", "stop", "cancelled", "Fermato"
		elseif run.status == -2 then
			tone, icon, chip, word = "warning", "warn", "cancelled", "Interrotto (plugin ricaricato)"
		else
			tone, icon, chip, word = "error", "x-circle", "error", "Errore · exit " .. tostring(run.status)
		end
		status = ui.node("row", { key = "st", gap = "sm" }, {
			ui.badge(word, tone),
			ui.text({ ui.span(if run.status == -2 then "" else secs, "muted mono") }),
		})
		table.insert(controls, ui.button("Rilancia", { size = "sm", icon = "repeat", actions = { click = "rerun=" .. key } }))
		table.insert(controls, ui.button("Pulisci", { size = "sm", variant = "quiet", icon = "eraser", actions = { click = "clear=" .. key } }))
	end
	local id = "main.runs." .. key
	local parts: { Node } = {
		ui.node("row", { key = "head", gap = "md" }, { ui.text({ ui.span(run.label, "strong") }), status }),
		ui.node("row", { key = "end", gap = "xs" }, controls),
	}
	if run.open then
		table.insert(parts, textline("cmd", { ui.span(run.cmd, "muted mono") }))
		table.insert(
			parts,
			if run.out == ""
				then textline("wait", { ui.span(if run.status == nil then "In attesa di output…" else "(nessun output)", "muted") })
				else ui.node("ansi", { key = "out", text = run.out, follow = true, max = { h = "18lines" } })
		)
		if run.status == nil then
			table.insert(
				parts,
				ui.node("row", { key = "stdin", align = "start" }, {
					ui.node("editor", {
						key = "line",
						text = run.stdin.text,
						cursor = if state.stdinRun == key then units(run.stdin.text, run.stdin.caret) else nil,
						prompt = { ui.span("› ", "accent") },
						placeholder = "Input per lo script: scrivi e premi Invio",
						grow = 1,
						basis = 0,
						role = "csb.stdin",
					}),
					ui.button("Invia", { size = "sm", icon = "send", actions = { click = "send=" .. key } }),
				})
			)
		end
	end
	return ui.node("card", {
		key = key,
		head = id .. ".head",
		["end"] = id .. ".end",
		icon = icon,
		tone = tone,
		status = chip,
		collapsible = true,
		collapsed = not run.open,
	}, parts)
end

-- Every run, newest first, under a line that counts them.
local function runsview(state: State): { Node }
	if #state.runs == 0 then
		return {}
	end
	local live, done = 0, 0
	local cards = {}
	for _, run in ipairs(state.runs) do
		if run.status == nil then
			live += 1
		else
			done += 1
		end
		table.insert(cards, runview(state, run))
	end
	local tools = {}
	if done > 0 then
		table.insert(tools, ui.button("Pulisci finiti", { size = "sm", variant = "quiet", icon = "eraser", actions = { click = "clearall" } }))
	end
	return {
		ui.node("row", { key = "runshead", justify = "between" }, {
			ui.text({
				ui.span("Esecuzioni", "strong"),
				ui.span("  " .. tostring(live) .. " in corso · " .. tostring(done) .. " finite", "muted"),
			}),
			ui.node("row", { key = "tools", gap = "xs" }, tools),
		}),
		ui.node("col", { key = "runs", gap = "sm" }, cards),
	}
end

local function setupview(state: State): Node
	return ui.node("col", { key = "setup", gap = "md" }, {
		ui.node("empty", {
			key = "e",
			icon = "folder",
			title = "Dove salvo la configurazione?",
			text = "Scegli la cartella in cui creare " .. CONFIG_NAME .. ".",
		}, {
			ui.button("Scegli cartella…", {
				variant = "primary",
				icon = "folder-open",
				busy = state.picking,
				actions = { click = "pickdir" },
			}),
		}),
		ui.node("field", { key = "f", label = "Oppure scrivi il percorso", error = state.err }, {
			ui.node("row", { key = "r", role = "csb.fieldrow" }, {
				input("dir", state.dirField, true, { placeholder = "C:\\percorso\\cartella", grow = 1, basis = 0, role = "csb.wide", mono = true }),
				ui.button("Usa", { icon = "check", keys = { "enter" }, actions = { click = "setdir" } }),
			}),
		}),
		textline("ver", { ui.span("Script Buttons v" .. VERSION, "dim mono") }),
	})
end

local function formview(state: State, cx: BlockCx): Node?
	local f = state.form
	if not f then
		return nil
	end
	local color = normhex(f.color.text)
	local swatches = {}
	for i, hex in ipairs(PRESETS) do
		table.insert(
			swatches,
			ui.el("div", {
				key = "s" .. i,
				class = "csb-sw csb-sw-" .. i .. (if color == hex then " on" else ""),
				role = "csb.swatch",
				title = hex,
				actions = { click = "preset=" .. hex },
			})
		)
	end
	local preview: Node
	if color then
		local svg = string.format(
			'<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">%s</svg>',
			CELL_W,
			BTN_H,
			CELL_W,
			BTN_H,
			rect(0, 0, if trim(f.label.text) ~= "" then f.label.text else "Anteprima", color)
		)
		preview = ui.node("image", { key = "preview", blob = blob(cx, svg), alt = "Anteprima", w = CELL_W, h = BTN_H, actions = { click = "noop" } })
	else
		preview = textline("preview", { ui.span("Anteprima: colore non valido", "muted") })
	end
	return ui.node("overlay", {
		key = "form",
		head = if f.id then "Modifica bottone" else "Nuovo bottone",
		icon = if f.id then "pen" else "plus",
		size = "md",
		modal = true,
		foot = "layer.form.foot",
	}, {
		ui.node("field", { key = "f_label", label = "Etichetta", required = true, error = f.errs.label }, {
			input("label", f.label, f.focus == "label", { placeholder = "Backup NAS" }),
		}),
		ui.node("field", {
			key = "f_path",
			label = "Script",
			required = true,
			error = f.errs.path,
			hint = ".ps1, .bat, .cmd, .py, .exe, .vbs, .js, .wsf",
		}, {
			ui.node("row", { key = "r", role = "csb.fieldrow" }, {
				input("path", f.path, f.focus == "path", { placeholder = "C:\\script\\backup.ps1", grow = 1, basis = 0, role = "csb.wide", mono = true }),
				ui.button("Sfoglia…", { icon = "folder-open", busy = state.picking, actions = { click = "browse" } }),
			}),
		}),
		ui.node("field", {
			key = "f_params",
			label = "Parametri",
			error = f.errs.params,
			hint = "Aggiunti dopo lo script. {?Nome} chiede il valore a ogni lancio",
		}, {
			input("params", f.params, f.focus == "params", { placeholder = "-AgentVersion {?Versione}", mono = true }),
		}),
		ui.node("field", { key = "f_note", label = "Note", hint = "Quando lanciarlo, cosa fa… Maiusc+Invio per andare a capo" }, {
			ui.node("editor", {
				key = "note",
				text = f.note.text,
				cursor = if f.focus == "note" then units(f.note.text, f.note.caret) else nil,
				placeholder = "Da lanciare a fine mese, dopo la chiusura contabile",
				maxLines = 5,
			}),
		}),
		ui.node("field", { key = "f_color", label = "Colore", error = f.errs.color }, {
			ui.node("row", { key = "r" }, {
				ui.node("row", { key = "sw", gap = "xs" }, swatches),
				input("color", f.color, f.focus == "color", { mono = true, min = { w = "9ch" }, max = { w = "11ch" } }),
				ui.button("Scegli…", { icon = "palette", busy = state.picking, actions = { click = "colorpick" } }),
			}),
		}),
		preview,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Annulla", { variant = "quiet", keys = { "esc" }, actions = { click = "cancel" } }),
			ui.button("Salva", { variant = "primary", keys = { "enter" }, actions = { click = "save" } }),
		}),
	})
end

local function confirmview(state: State): Node?
	if not state.confirm then
		return nil
	end
	local _, b = find(state.buttons, state.confirm)
	if not b then
		return nil
	end
	return ui.node("overlay", {
		key = "confirm",
		icon = "trash",
		head = "Eliminare «" .. b.label .. "»?",
		size = "sm",
		modal = true,
		foot = "layer.confirm.foot",
	}, {
		ui.text({ ui.span("Lo script resta sul disco: si toglie solo il bottone.", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Annulla", { variant = "quiet", keys = { "esc" }, actions = { click = "canceldel" } }),
			ui.button("Elimina", { variant = "danger", keys = { "enter" }, actions = { click = "confirmdel" } }),
		}),
	})
end

-- A launch of a button already running: some scripts take a second copy,
-- others clash (same port, same files), so the user decides each time.
local function dupview(state: State): Node?
	local d = state.dup
	if not d then
		return nil
	end
	local _, b = find(state.buttons, d.id)
	if not b then
		return nil
	end
	return ui.node("overlay", {
		key = "dup",
		icon = "warn",
		head = "«" .. b.label .. "» è già in esecuzione",
		size = "sm",
		modal = true,
		foot = "layer.dup.foot",
	}, {
		ui.text({ ui.span("Una seconda copia gira accanto alla prima, nel suo riquadro. Alcuni script non lo reggono (stessa porta, stessi file).", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Annulla", { variant = "quiet", keys = { "esc" }, actions = { click = "canceldup" } }),
			ui.button("Lancia un'altra copia", { variant = "primary", icon = "play", keys = { "enter" }, actions = { click = "confirmdup" } }),
		}),
	})
end

-- The values for a button's `{?Nome}` placeholders, asked before launching.
local function askview(state: State): Node?
	local a = state.ask
	if not a then
		return nil
	end
	local _, b = find(state.buttons, a.id)
	if not b then
		return nil
	end
	local values = {}
	for i, name in ipairs(a.names) do
		values[name] = a.fields[i].text
	end
	local args = splitparams(b.params) or {}
	local children: { Node } = {}
	for i, name in ipairs(a.names) do
		local f = a.fields[i]
		table.insert(
			children,
			ui.node("field", { key = "f" .. i, label = name }, {
				input("v", f, a.focus == i, { mono = true }),
			})
		)
	end
	table.insert(children, textline("cmd", { ui.span(basename(b.path) .. " " .. showargs(expand(args, values)), "muted mono") }))
	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Annulla", { variant = "quiet", keys = { "esc" }, actions = { click = "cancelask" } }),
			ui.button("Lancia", { variant = "primary", icon = "play", keys = { "enter" }, actions = { click = "confirmask" } }),
		})
	)
	return ui.node("overlay", {
		key = "ask",
		icon = "play",
		head = b.label,
		meta = "valori per questo lancio",
		size = "sm",
		modal = true,
		foot = "layer.ask.foot",
	}, children)
end

local function hint(state: State): Node
	if state.carry then
		local _, b = find(state.buttons, state.carry)
		return textline("hint", {
			ui.span("Clicca dove mettere «" .. (if b then b.label else "?") .. "»: metà sinistra = prima, metà destra = dopo  ", "accent"),
			ui.span("esc", "key"),
			ui.span(" annulla", "muted"),
		})
	end
	return textline("hint", {
		ui.span("Clic: lancia · pallino: sposta · tasto destro: modifica, sposta, elimina", "muted"),
	})
end

local function mainview(state: State, cx: BlockCx): Node
	local dir = state.dir
	if not dir then
		return ui.col({ setupview(state) })
	end
	local children = {
		ui.node("row", { key = "head", justify = "between" }, {
			ui.text({
				ui.span("Script", "title"),
				ui.span("  v" .. VERSION, "dim mono"),
				ui.span("  "),
				ui.span(join(dir, CONFIG_NAME), "muted path"),
			}),
			ui.node("row", { key = "tools", gap = "xs" }, {
				ui.button("Nuovo", { icon = "plus", variant = "primary", size = "sm", actions = { click = "new" } }),
				ui.button("", { icon = "repeat", size = "sm", variant = "quiet", title = "Ricarica il file", actions = { click = "reload" } }),
				ui.button("", {
					icon = "folder",
					size = "sm",
					variant = "quiet",
					title = "Cambia cartella",
					busy = state.picking and state.form == nil,
					actions = { click = "pickdir" },
				}),
			}),
		}),
	}
	if state.err then
		table.insert(
			children,
			ui.node("empty", { key = "err", variant = "inline", frame = true, tone = "error", icon = "warn", text = state.err }, {
				ui.button("Ricarica", { variant = "quiet", size = "sm", actions = { click = "reload" } }),
			})
		)
	elseif #state.buttons == 0 then
		table.insert(
			children,
			ui.node("empty", {
				key = "none",
				icon = "run",
				title = "Nessun bottone",
				text = "Aggiungi un bottone per lanciare uno script.",
			}, {
				ui.button("Nuovo bottone", { variant = "primary", icon = "plus", actions = { click = "new" } }),
			})
		)
	else
		table.insert(children, hint(state))
		table.insert(children, gridview(state, cx))
	end
	for _, node in ipairs(runsview(state)) do
		table.insert(children, node)
	end
	return ui.node("col", { gap = "md" }, children)
end

-- Handlers.

local function openform(state: State, cx: BlockCx, b: Button?)
	local color = if b then b.color else PRESETS[(#state.buttons % #PRESETS) + 1]
	state.form = {
		id = if b then b.id else nil,
		focus = "label",
		label = field(if b then b.label else ""),
		path = field(if b then b.path else ""),
		params = field(if b then b.params else ""),
		note = field(if b then b.note else ""),
		color = field(color),
		errs = {},
	}
	focus(cx, FORM_INPUTS.label)
end

local function saveform(state: State, cx: BlockCx)
	local f = state.form
	if not f then
		return
	end
	local label, path = trim(f.label.text), trim(f.path.text)
	local note, params = trim(f.note.text), trim(f.params.text)
	path = string.gsub(path, '^"(.*)"$', "%1")
	local color = normhex(f.color.text)
	f.errs = {}
	if label == "" then
		f.errs.label = "Scrivi un'etichetta"
	end
	if path == "" then
		f.errs.path = "Scegli lo script"
	elseif not tern.fs.exists(path) then
		f.errs.path = "File non trovato"
	end
	if not color then
		f.errs.color = "Colore hex, ad esempio #7c6cf0"
	end
	local _, perr = splitparams(params)
	if perr then
		f.errs.params = perr
	end
	if next(f.errs) then
		return
	end
	local id = f.id
	local ok = mutate(state, cx, function(list)
		local b: Button? = nil
		if id then
			_, b = find(list, id)
		end
		if b then
			b.label, b.path, b.color, b.note, b.params = label, path, color :: string, note, params
			return
		end
		local top = 0
		for _, x in ipairs(list) do
			top = math.max(top, tonumber(string.match(x.id, "^b(%d+)$")) or 0)
		end
		table.insert(list, {
			id = "b" .. tostring(top + 1),
			label = label,
			path = path,
			color = color :: string,
			note = note,
			params = params,
			last = {},
		})
	end)
	if ok then
		state.form = nil
	end
end

-- After a launch: the new run's input field takes the keys.
local function stdinfocus(state: State, cx: BlockCx, run: Run?)
	if run and run.status == nil then
		state.stdinRun = run.key
		focus(cx, stdinid(run.key))
	end
end

-- A click on a button: launches it, first asking the values of its
-- `{?Nome}` placeholders, prefilled with the last ones used. `args` skips the
-- asking (Rilancia). A button already running asks for confirmation first,
-- unless `again` says it was given.
local function launch(state: State, cx: BlockCx, id: string, args: { string }?, again: boolean?)
	local _, b = find(state.buttons, id)
	if not b then
		cx:toast("error", "Bottone non trovato", "È stato eliminato o la cartella è cambiata")
		return
	end
	if not again and isrunning(state, b.id) then
		state.dup = { id = b.id, args = args }
		return
	end
	if args then
		stdinfocus(state, cx, start(state, cx, b, args))
		return
	end
	local parsed, err = splitparams(b.params)
	if not parsed then
		cx:toast("error", "Parametri non validi", (err or "") .. ": modifica il bottone")
		return
	end
	local names = placeholders(b.params)
	if #names == 0 then
		stdinfocus(state, cx, start(state, cx, b, parsed))
		return
	end
	local fields = {}
	for i, name in ipairs(names) do
		fields[i] = field(b.last[name] or "")
	end
	state.ask = { id = b.id, names = names, fields = fields, focus = 1 }
	focus(cx, askinput(1))
end

local function confirmdup(state: State, cx: BlockCx)
	local d = state.dup
	state.dup = nil
	if d then
		launch(state, cx, d.id, d.args, true)
	end
end

-- Launches the asked button with the values given, and keeps them as its
-- last values in the config file.
local function confirmask(state: State, cx: BlockCx)
	local a = state.ask
	if not a then
		return
	end
	state.ask = nil
	local values: { [string]: string } = {}
	for i, name in ipairs(a.names) do
		values[name] = a.fields[i].text
	end
	mutate(state, cx, function(list)
		local _, b = find(list, a.id)
		if b then
			for name, v in pairs(values) do
				b.last[name] = v
			end
		end
	end)
	local _, b = find(state.buttons, a.id)
	local args = if b then splitparams(b.params) else nil
	if b and args then
		stdinfocus(state, cx, start(state, cx, b, expand(args, values)))
	end
end

local function askkey(state: State, a: Ask, key: Key, cx: BlockCx): boolean
	if key.name == "escape" then
		state.ask = nil
	elseif key.name == "enter" then
		confirmask(state, cx)
	elseif key.name == "tab" then
		local step = if key.shift then -1 else 1
		a.focus = ((a.focus - 1 + step) % #a.fields) + 1
		focus(cx, askinput(a.focus))
	else
		return fedit(a.fields[a.focus], key)
	end
	return true
end

-- Moves the carried button to slot `at` (1 = first, #list + 1 = last), as
-- counted before it is taken out.
local function drop(state: State, cx: BlockCx, at: number)
	local id = state.carry
	state.carry = nil
	if not id then
		return
	end
	mutate(state, cx, function(list)
		local from = find(list, id)
		if not from then
			return
		end
		local b = table.remove(list, from)
		local to = if at > from then at - 1 else at
		table.insert(list, math.clamp(to, 1, #list + 1), b)
	end)
end

local function formkey(state: State, f: Form, key: Key, cx: BlockCx): boolean
	if key.name == "escape" then
		state.form = nil
	elseif key.name == "enter" and key.shift and f.focus == "note" then
		finsert(f.note, "\n")
	elseif key.name == "paste" and f.focus == "note" then
		finsert(f.note, (string.gsub(key.text or "", "\r\n?", "\n")))
	elseif key.name == "enter" then
		saveform(state, cx)
	elseif key.name == "tab" then
		local at = table.find(FORM_ORDER, f.focus) or 1
		local step = if key.shift then -1 else 1
		f.focus = FORM_ORDER[((at - 1 + step) % #FORM_ORDER) + 1]
		focus(cx, FORM_INPUTS[f.focus])
	else
		local fld = f[f.focus] :: Field
		return fedit(fld, key)
	end
	return true
end

local board: BlockDef<State> = {
	font = "sans",
	-- Tern keeps the selection in our fields (Ctrl+A, Shift+arrows, Ctrl+C/X/V) and sends edits.
	features = { "edit" },
	init = function(cx, args, saved)
		local state: State = {
			dir = nil,
			dirField = field(""),
			buttons = {},
			err = nil,
			carry = nil,
			form = nil,
			confirm = nil,
			ask = nil,
			dup = nil,
			runs = {},
			seq = 0,
			stdinRun = nil,
			ticking = false,
			picking = false,
		}
		local dir: string? = nil
		if type(saved) == "table" and type(saved.dir) == "string" then
			dir = saved.dir
		elseif type(args[1]) == "string" and isdir(args[1]) then
			dir = args[1]
		elseif cx.cwd and isdir(cx.cwd) then
			dir = cx.cwd
		end
		if dir then
			usedir(state, cx, dir)
		end
		-- `runs` since 0.5.0; `last` is the single run saved by older versions.
		local list = {}
		if type(saved) == "table" and type(saved.runs) == "table" then
			list = saved.runs
		elseif type(saved) == "table" and type(saved.last) == "table" then
			list = { saved.last }
		end
		for _, l in ipairs(list) do
			if type(l) == "table" and #state.runs < MAX_SAVED then
				state.seq += 1
				table.insert(state.runs, {
					key = "r" .. tostring(state.seq),
					id = if type(l.id) == "string" then l.id else "",
					label = if type(l.label) == "string" then l.label else "?",
					started = 0,
					took = if type(l.took) == "number" then l.took else 0,
					status = if type(l.status) == "number" then l.status else -2,
					out = if type(l.out) == "string" then l.out else "",
					log = "",
					pidfile = "",
					input = "",
					stopped = l.stopped == true,
					args = if type(l.args) == "table" then lastargs(l.args) else nil,
					cmd = if type(l.cmd) == "string" then l.cmd else "",
					open = l.open ~= false,
					stdin = field(""),
				})
			end
		end
		return state
	end,
	title = function(state)
		local live: Run? = nil
		local count = 0
		for _, run in ipairs(state.runs) do
			if run.status == nil then
				live = live or run
				count += 1
			end
		end
		if live and count == 1 then
			return "▶ " .. live.label
		elseif count > 1 then
			return "▶ " .. tostring(count) .. " script"
		end
		return if state.dir then "Script · " .. basename(state.dir) else "Script Buttons"
	end,
	view = function(state, cx)
		local layer = formview(state, cx) or confirmview(state) or askview(state) or dupview(state)
		return {
			main = mainview(state, cx),
			layer = if layer then ui.col({ layer }) else nil,
		}
	end,
	key = function(state, key, cx)
		local f = state.form
		if f then
			return formkey(state, f, key, cx)
		end
		local a = state.ask
		if a then
			return askkey(state, a, key, cx)
		end
		if state.dup then
			if key.name == "escape" then
				state.dup = nil
			elseif key.name == "enter" then
				confirmdup(state, cx)
			else
				return false
			end
			return true
		end
		if state.confirm then
			if key.name == "escape" then
				state.confirm = nil
			elseif key.name == "enter" then
				local id = state.confirm
				state.confirm = nil
				mutate(state, cx, function(list)
					local i = find(list, id :: string)
					if i then
						table.remove(list, i)
					end
				end)
			else
				return false
			end
			return true
		end
		if not state.dir then
			if key.name == "enter" then
				local dir = trim(state.dirField.text)
				if isdir(dir) then
					usedir(state, cx, dir)
				else
					state.err = "Cartella non trovata"
				end
				return true
			end
			return fedit(state.dirField, key)
		end
		local run = if state.stdinRun then findrun(state, state.stdinRun) else nil
		if run and run.status == nil and run.open then
			if key.name == "enter" then
				send(cx, run)
				return true
			end
			if key.name ~= "escape" and fedit(run.stdin, key) then
				return true
			end
		end
		if key.name == "escape" and state.carry then
			state.carry = nil
			return true
		end
		return false
	end,
	event = function(state, ev, cx)
		if ev.ev == "toggle" then
			local run = if type(ev.key) == "string" then findrun(state, ev.key) else nil
			if run then
				run.open = ev.collapsed ~= true
				if run.open and run.status == nil then
					readlog(run)
				end
			end
			return
		end
		-- The run whose input field the event is about, if any.
		local stdinkey = if type(ev.id) == "string" then string.match(ev.id, "^main%.runs%.(r%d+)%.stdin%.line$") else nil
		local stdinrun = if stdinkey then findrun(state, stdinkey) else nil
		if ev.ev == "focus" then
			local f = state.form
			if f then
				for k, id in pairs(FORM_INPUTS) do
					if id == ev.id then
						f.focus = k
						focus(cx, id)
					end
				end
			elseif state.ask then
				for i in ipairs(state.ask.fields) do
					if ev.id == askinput(i) then
						state.ask.focus = i
						focus(cx, ev.id)
					end
				end
			elseif stdinrun then
				state.stdinRun = stdinrun.key
				focus(cx, ev.id)
			elseif ev.id == SETUP_INPUT then
				focus(cx, SETUP_INPUT)
			end
			return
		end
		if ev.ev == "edit" then
			local f, a = state.form, state.ask
			if f then
				for k, id in pairs(FORM_INPUTS) do
					if id == ev.id then
						f.focus = k
						fsplice(f[k] :: Field, ev, k == "note")
					end
				end
			elseif a then
				for i, fld in ipairs(a.fields) do
					if ev.id == askinput(i) then
						a.focus = i
						fsplice(fld, ev, false)
					end
				end
			elseif stdinrun then
				state.stdinRun = stdinrun.key
				fsplice(stdinrun.stdin, ev, false)
			elseif ev.id == SETUP_INPUT then
				fsplice(state.dirField, ev, false)
			end
			return
		end
		if ev.ev ~= "action" then
			return
		end
		local act, value = ev.act, ev.value
		if act == "noop" then
			return
		elseif act == "send" then
			local run = findrun(state, value or "")
			if run then
				send(cx, run)
			end
		elseif act == "run" then
			state.carry = nil
			launch(state, cx, value)
		elseif act == "rerun" then
			local run = findrun(state, value or "")
			if run then
				launch(state, cx, run.id, run.args)
			end
		elseif act == "confirmdup" then
			confirmdup(state, cx)
		elseif act == "canceldup" then
			state.dup = nil
		elseif act == "confirmask" then
			confirmask(state, cx)
		elseif act == "cancelask" then
			state.ask = nil
		elseif act == "carry" then
			-- The carried button's dot puts it back; another dot picks that one up.
			state.carry = if state.carry == value then nil else value
		elseif act == "drop" then
			drop(state, cx, tonumber(value) or 0)
		elseif act == "new" then
			openform(state, cx, nil)
		elseif act == "edit" then
			local _, b = find(state.buttons, value)
			if b then
				openform(state, cx, b)
			end
		elseif act == "left" or act == "right" then
			mutate(state, cx, function(list)
				local i = find(list, value)
				local j = if i then (if act == "left" then i - 1 else i + 1) else nil
				if i and j and j >= 1 and j <= #list then
					list[i], list[j] = list[j], list[i]
				end
			end)
		elseif act == "del" then
			state.confirm = value
		elseif act == "confirmdel" then
			local id = state.confirm
			state.confirm = nil
			if id then
				mutate(state, cx, function(list)
					local i = find(list, id)
					if i then
						table.remove(list, i)
					end
				end)
			end
		elseif act == "canceldel" then
			state.confirm = nil
		elseif act == "reload" then
			if state.dir then
				usedir(state, cx, state.dir)
			end
		elseif act == "pickdir" then
			picker(state, cx, "folder", { CSB_INITIAL = state.dir or cx.cwd or "" }, function(dir)
				if dir then
					usedir(state, cx, dir)
				end
			end)
		elseif act == "setdir" then
			local dir = trim(state.dirField.text)
			if isdir(dir) then
				usedir(state, cx, dir)
			else
				state.err = "Cartella non trovata"
			end
		elseif act == "stop" then
			local run = findrun(state, value or "")
			if run then
				stop(cx, run)
			end
		elseif act == "clear" then
			local run = findrun(state, value or "")
			if run and run.status ~= nil then
				table.remove(state.runs, table.find(state.runs, run) :: number)
			end
		elseif act == "clearall" then
			local keep = {}
			for _, run in ipairs(state.runs) do
				if run.status == nil then
					table.insert(keep, run)
				end
			end
			state.runs = keep
		elseif act == "save" then
			saveform(state, cx)
		elseif act == "cancel" then
			state.form = nil
		elseif act == "preset" then
			local f = state.form
			if f and value then
				f.color = field(value)
				f.errs.color = nil
			end
		elseif act == "browse" then
			local f = state.form
			if f then
				picker(state, cx, "file", { CSB_INITIAL = trim(f.path.text), CSB_DIR = state.dir or "" }, function(path)
					if path and state.form == f then
						f.path = field(path)
						f.errs.path = nil
						if trim(f.label.text) == "" then
							f.label = field((string.gsub(basename(path), "%.[^.]*$", "")))
						end
					end
				end)
			end
		elseif act == "colorpick" then
			local f = state.form
			if f then
				picker(state, cx, "color", { CSB_INITIAL = normhex(f.color.text) or "" }, function(hex)
					if hex and state.form == f then
						f.color = field(hex)
						f.errs.color = nil
					end
				end)
			end
		end
	end,
	save = function(state)
		local runs = {}
		for _, run in ipairs(state.runs) do
			if #runs >= MAX_SAVED then
				break
			end
			local out = run.out
			if #out > SAVED_OUT then
				out = "…\n" .. string.sub(out, #out - SAVED_OUT + 1)
			end
			-- Still running: a reload or restart loses the process callback, so it
			-- comes back as interrupted (no status), with the output read so far.
			table.insert(runs, {
				id = run.id,
				label = run.label,
				status = run.status,
				took = run.took,
				out = out,
				stopped = run.stopped,
				args = if run.args then tern.json.array(run.args) else nil,
				cmd = run.cmd,
				open = run.open,
			})
		end
		return { dir = state.dir, runs = tern.json.array(runs) }
	end,
}

tern.block.define("board", board)
