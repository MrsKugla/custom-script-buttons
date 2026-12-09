--!strict
-- Helpers both halves require: the block (host.luau) and the widget
-- (window.luau). The button list in `script-buttons.json`, launch parameters
-- with `{?Nome}` placeholders, how each kind of script is started, and the
-- run.ps1 launcher's environment.

local common = {}

common.CONFIG_NAME = "script-buttons.json"
common.PRESETS = { "#7c6cf0", "#3b82f6", "#14b8a6", "#22c55e", "#eab308", "#f97316", "#ef4444", "#ec4899" }

-- `params` is appended to the launch command; `{?Nome}` in it is asked at each
-- launch, and `last` keeps the last value given for each name.
export type Button = {
	id: string,
	label: string,
	path: string,
	color: string,
	note: string,
	params: string,
	last: { [string]: string },
}

-- Paths.

function common.join(dir: string, name: string): string
	if string.match(dir, "[\\/]$") then
		return dir .. name
	end
	return dir .. "\\" .. name
end

function common.basename(path: string): string
	return string.match(path, "([^\\/]+)[\\/]*$") or path
end

function common.dirname(path: string): string?
	return string.match(path, "^(.*)[\\/][^\\/]*$")
end

function common.trim(s: string): string
	return string.match(s, "^%s*(.-)%s*$") or ""
end

function common.isdir(path: string): boolean
	local ok, _ = pcall(tern.fs.list, path)
	return ok
end

-- Colors.

function common.normhex(s: string): string?
	local t = string.lower(common.trim(s))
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

-- The colored-circle emoji standing for a button's color where only text can
-- be drawn (the widget's card), by hue range; dark oranges are brown,
-- near-grays white or black by lightness, an invalid color white.
function common.dot(hex: string): string
	local h = common.normhex(hex)
	if not h then
		return "⚪"
	end
	local r, g, b = tonumber(string.sub(h, 2, 3), 16) :: number, tonumber(string.sub(h, 4, 5), 16) :: number, tonumber(string.sub(h, 6, 7), 16) :: number
	local hi, lo = math.max(r, g, b), math.min(r, g, b)
	local span = hi - lo
	if span < 40 then
		return if hi + lo >= 256 then "⚪" else "⚫"
	end
	local hue
	if hi == r then
		hue = (60 * (g - b) / span) % 360
	elseif hi == g then
		hue = 60 * (b - r) / span + 120
	else
		hue = 60 * (r - g) / span + 240
	end
	if hue < 15 or hue >= 345 then
		return "🔴"
	elseif hue < 40 then
		return if hi < 170 then "🟤" else "🟠"
	elseif hue < 70 then
		return if hi < 140 then "🟤" else "🟡"
	elseif hue < 180 then
		return "🟢"
	elseif hue < 240 then
		return "🔵"
	end
	return "🟣"
end

-- Launch parameters.

-- Split into arguments as a console would, double quotes grouping spaces (and
-- dropped). A `{?Nome}` placeholder is kept whole, even with spaces in its
-- name, and stays inside its argument. Returns the arguments, or nil and why.
function common.splitparams(text: string): ({ string }?, string?)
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
			if common.trim(string.sub(text, i + 2, close - 1)) == "" then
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
function common.placeholders(text: string): { string }
	local names, seen = {}, {}
	for raw in string.gmatch(text, "{%?([^}]*)}") do
		local name = common.trim(raw)
		if name ~= "" and not seen[name] then
			seen[name] = true
			table.insert(names, name)
		end
	end
	return names
end

-- The arguments with every placeholder replaced by its value.
function common.expand(args: { string }, values: { [string]: string }): { string }
	local out = {}
	for i, a in ipairs(args) do
		out[i] = (string.gsub(a, "{%?([^}]*)}", function(raw)
			return values[common.trim(raw)] or ""
		end))
	end
	return out
end

-- Arguments as one readable line, quoting the ones with spaces.
function common.showargs(args: { string }): string
	local parts = {}
	for i, a in ipairs(args) do
		parts[i] = if a == "" or string.find(a, "%s") then '"' .. a .. '"' else a
	end
	return table.concat(parts, " ")
end

-- Config file.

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

function common.load(dir: string): ({ Button }, string?)
	local path = common.join(dir, common.CONFIG_NAME)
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
		return {}, common.CONFIG_NAME .. " non è un JSON valido: correggilo o cancellalo, poi premi Ricarica"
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
				color = (if type(b.color) == "string" then common.normhex(b.color) else nil) or common.PRESETS[1],
				note = if type(b.note) == "string" then b.note else "",
				params = if type(b.params) == "string" then b.params else "",
				last = lastvalues(b.last),
			})
		end
	end
	return list, nil
end

function common.store(dir: string, list: { Button })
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
	tern.fs.write(common.join(dir, common.CONFIG_NAME), tern.json.encode({ version = 1, buttons = tern.json.array(out) }, true) .. "\n")
end

function common.find(list: { Button }, id: string): (number?, Button?)
	for i, b in ipairs(list) do
		if b.id == id then
			return i, b
		end
	end
	return nil, nil
end

-- Processes.

-- A PowerShell script shipped with the plugin, run hidden.
function common.ps(script: string): { string }
	return {
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-ExecutionPolicy",
		"Bypass",
		"-WindowStyle",
		"Hidden",
		"-File",
		common.join(tern.plugin.dir, script),
	}
end

-- How each kind of Windows script is started, by extension.
function common.argv_for(path: string): { string }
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

-- The environment run.ps1 reads: what to start, where to log, where to write
-- its pid and where the input lines arrive.
function common.runenv(path: string, args: { string }, log: string, pidfile: string, input: string): { [string]: string }
	local argv = common.argv_for(path)
	table.move(args, 1, #args, #argv + 1, argv)
	return {
		CSB_ARGV = tern.json.encode(tern.json.array(argv)),
		CSB_LOG = log,
		CSB_PIDFILE = pidfile,
		CSB_INPUT = input,
		PYTHONUNBUFFERED = "1",
		-- Python's pipes default to the ANSI code page: ask for UTF-8 both ways.
		PYTHONIOENCODING = "utf-8",
		CSB_UTF8 = if string.match(string.lower(path), "%.pyw?$") then "1" else "0",
	}
end

return common
