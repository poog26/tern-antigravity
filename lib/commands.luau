--!strict
-- Slash command registry, filtering, and dispatch (plugin commands + Antigravity core commands + skills).

local state_mod = require("./state")
local util = require("./util")

local M = {}

export type SlashEntry = {
	name: string,
	description: string,
	group: "plugin" | "core" | "skill",
	usage: string?,
}

local PLUGIN_COMMANDS: { SlashEntry } = {
	{ name = "new", description = "Start a fresh Antigravity session", group = "plugin" },
	{ name = "fork", description = "Fork the active session into a new native branch", group = "plugin" },
	{ name = "sessions", description = "Browse and resume sessions (this folder or all)", group = "plugin" },
	{ name = "resume", description = "Alias for /sessions (or /resume <id>)", group = "plugin", usage = "[session_id]" },
	{ name = "model", description = "Pick a model and thinking level (or /model <name>)", group = "plugin", usage = "[query]" },
	{ name = "switch", description = "Quick-switch model & thinking level (OMP floating menu)", group = "plugin", usage = "[query]" },
	{ name = "thinking", description = "Change thinking level (Low / Medium / High / Extra)", group = "plugin", usage = "[level]" },
	{ name = "mode", description = "Switch approval mode (Default / Accept edits / Auto / Plan / Full Access)", group = "plugin", usage = "[mode]" },
	{ name = "context", description = "Inspect context window breakdown & equivalent API cost", group = "plugin" },
	{ name = "info", description = "Session info, model, & equivalent API usage dashboard", group = "plugin" },
	{ name = "usage", description = "Alias for /info (session usage & pricing dashboard)", group = "plugin" },
	{ name = "image", description = "Insert a positional image (clipboard or /image <path>)", group = "plugin", usage = "[path]" },
	{ name = "attach", description = "Attach a workspace file to the next prompt", group = "plugin", usage = "<path>" },
	{ name = "add-dir", description = "Manage extra workspace directories (--add-dir)", group = "plugin", usage = "[path]" },
	{ name = "thoughts", description = "Toggle expanding all thinking blocks (Ctrl+O)", group = "plugin" },
	{ name = "skills", description = "Browse & invoke installed Antigravity skills", group = "plugin" },
	{ name = "copy", description = "Copy the latest assistant reply to clipboard", group = "plugin" },
	{ name = "login", description = "Authenticate or switch Antigravity login method", group = "plugin" },
	{ name = "reconnect", description = "Restart the agy ACP process cleanly", group = "plugin" },
	{ name = "log", description = "Inspect live ACP JSON-RPC traffic", group = "plugin" },
	{ name = "settings", description = "Configure plugin preferences", group = "plugin" },
	{ name = "hotkeys", description = "Show grouped keyboard shortcuts and slash commands", group = "plugin" },
	{ name = "help", description = "Show keyboard shortcuts and commands", group = "plugin" },
}

local PLUGIN_COMMAND_SET: { [string]: boolean } = {}
for _, c in ipairs(PLUGIN_COMMANDS) do
	PLUGIN_COMMAND_SET[c.name] = true
end

function M.is_plugin_command(name: string): boolean
	return PLUGIN_COMMAND_SET[name] == true
end

--- Builds the ranked slash command list for inline autocomplete.
function M.match_slash(s: state_mod.ChatState, query: string, limit: number?): { SlashEntry }
	local max_items = limit or 12
	local scored: { { entry: SlashEntry, score: number } } = {}

	local function consider(entry: SlashEntry, bonus: number)
		local sc = util.fuzzy_score(entry.name, query)
		if not sc and query ~= "" then
			-- Only plain substring match on description (avoid noisy subsequence matches)
			local pos = string.find(string.lower(entry.description), string.lower(query), 1, true)
			if pos then
				sc = math.max(1, 60 - pos)
			end
		end
		if sc then
			table.insert(scored, { entry = entry, score = sc + bonus })
		end
	end

	-- 1. Built-in plugin commands
	for _, c in ipairs(PLUGIN_COMMANDS) do
		consider(c, 300)
	end

	-- 2. Antigravity core slash commands (/goal, /compact, /plan, /schedule, /browser, /boost, ...)
	for _, c in ipairs(s.available_commands) do
		if c.is_core and not PLUGIN_COMMAND_SET[c.name] then
			consider({
				name = c.name,
				description = c.description or "Antigravity command",
				group = "core",
			}, 200)
		end
	end

	-- 3. Skills: always searchable once the user types >=2 chars, or always shown if preference is on
	if s.prefs.show_skills_in_slash or #query >= 2 then
		for _, c in ipairs(s.available_commands) do
			if not c.is_core and not PLUGIN_COMMAND_SET[c.name] then
				consider({
					name = c.name,
					description = c.description or "Antigravity skill",
					group = "skill",
				}, 50)
			end
		end
	end

	table.sort(scored, function(a, b)
		if a.score ~= b.score then
			return a.score > b.score
		end
		return a.entry.name < b.entry.name
	end)

	local out: { SlashEntry } = {}
	for i = 1, math.min(max_items, #scored) do
		table.insert(out, scored[i].entry)
	end
	return out
end

--- Returns all non-core Antigravity skills filtered by a search string (for /skills overlay).
function M.match_skills(s: state_mod.ChatState, query: string): { state_mod.AvailableCommand }
	local out: { state_mod.AvailableCommand } = {}
	local q = util.trim(query)
	for _, c in ipairs(s.available_commands) do
		if not c.is_core then
			if q == "" or util.fuzzy_score(c.name .. " " .. (c.description or ""), q) ~= nil then
				table.insert(out, c)
			end
		end
	end
	table.sort(out, function(a, b)
		return a.name < b.name
	end)
	return out
end

--- Returns fuzzy-matched workspace files for @file inline autocomplete.
function M.match_files(s: state_mod.ChatState, query: string, limit: number?): { string }
	local max_items = limit or 10
	local scored: { { path: string, score: number } } = {}
	for _, rel in ipairs(s.file_cache) do
		local sc = util.fuzzy_score(rel, query)
		if sc then
			table.insert(scored, { path = rel, score = sc })
		end
	end
	table.sort(scored, function(a, b)
		if a.score ~= b.score then
			return a.score > b.score
		end
		return a.path < b.path
	end)
	local out: { string } = {}
	for i = 1, math.min(max_items, #scored) do
		table.insert(out, scored[i].path)
	end
	return out
end

export type CommandActions = {
	new_session: () -> (),
	fork_session: () -> (),
	open_sessions: () -> (),
	load_session: (session_id: string, cwd: string?) -> (),
	open_overlay: (kind: state_mod.OverlayKind) -> (),
	set_model_by_query: (query: string) -> (),
	set_thought_by_query: (query: string) -> (),
	set_mode_by_query: (query: string) -> (),
	attach_image: (path: string?) -> (),
	toggle_thoughts: () -> (),
	add_extra_dir: (path: string) -> (),
	reconnect: () -> (),
	copy_last_reply: () -> (),
	send_prompt_to_acp: (text: string) -> (),
	notify: (msg: string, level: ToastLevel?) -> (),
}

--- Parses and executes a slash command line; returns true if handled locally.
function M.execute(s: state_mod.ChatState, raw_line: string, actions: CommandActions): boolean
	local trimmed = util.trim(raw_line)
	if string.sub(trimmed, 1, 1) ~= "/" then
		return false
	end

	local cmd, rest = string.match(trimmed, "^/([^%s]+)%s*(.*)$")
	if not cmd then
		return false
	end
	cmd = string.lower(cmd)
	rest = util.trim(rest or "")

	if cmd == "new" or cmd == "clear" then
		actions.new_session()
		return true
	elseif cmd == "fork" or cmd == "branch" then
		actions.fork_session()
		return true
	elseif cmd == "sessions" or cmd == "history" then
		actions.open_sessions()
		return true
	elseif cmd == "resume" then
		if rest ~= "" then
			actions.load_session(rest, s.cwd)
		else
			actions.open_sessions()
		end
		return true
	elseif cmd == "model" then
		if rest ~= "" then
			actions.set_model_by_query(rest)
		else
			actions.open_overlay("switch")
		end
		return true
	elseif cmd == "switch" then
		if rest ~= "" then
			actions.set_model_by_query(rest)
		else
			actions.open_overlay("switch")
		end
		return true
	elseif cmd == "thinking" or cmd == "effort" then
		if rest ~= "" then
			actions.set_thought_by_query(rest)
		else
			actions.open_overlay("thought")
		end
		return true
	elseif cmd == "mode" then
		if rest ~= "" then
			actions.set_mode_by_query(rest)
		else
			actions.open_overlay("mode")
		end
		return true
	elseif cmd == "context" or cmd == "cost" then
		actions.open_overlay("context")
		return true
	elseif cmd == "info" or cmd == "status" or cmd == "usage" then
		actions.open_overlay("info")
		return true
	elseif cmd == "image" or cmd == "img" or cmd == "paste-image" then
		actions.attach_image(if rest ~= "" then rest else nil)
		return true
	elseif cmd == "attach" or cmd == "file" then
		local clean_p = string.gsub(string.gsub(rest, '^"(.*)"$', "%1"), "^'(.*)'$", "%1")
		if clean_p == "" then
			actions.notify("Usage: /attach <path>", "info")
		else
			if state_mod.attach_file(s, clean_p) then
				actions.notify("Attached " .. util.display_path(clean_p, s.cwd), "success")
			else
				actions.notify("File not found (or is a directory): " .. clean_p, "error")
			end
		end
		return true
	elseif cmd == "add-dir" or cmd == "adddir" then
		local clean_d = string.gsub(string.gsub(rest, '^"(.*)"$', "%1"), "^'(.*)'$", "%1")
		if clean_d ~= "" then
			actions.add_extra_dir(clean_d)
		else
			actions.open_overlay("add_dir")
		end
		return true
	elseif cmd == "thoughts" then
		actions.toggle_thoughts()
		return true
	elseif cmd == "skills" then
		actions.open_overlay("skills")
		return true
	elseif cmd == "copy" then
		actions.copy_last_reply()
		return true
	elseif cmd == "login" or cmd == "auth" then
		actions.open_overlay("auth")
		return true
	elseif cmd == "reconnect" or cmd == "restart" then
		actions.reconnect()
		return true
	elseif cmd == "log" or cmd == "traffic" then
		actions.open_overlay("log")
		return true
	elseif cmd == "settings" or cmd == "config" or cmd == "prefs" then
		actions.open_overlay("settings")
		return true
	elseif cmd == "help" or cmd == "?" or cmd == "hotkeys" or cmd == "keys" then
		actions.open_overlay("help")
		return true
	end

	-- Not a local plugin command: forward Antigravity's own slash commands & skills (/goal, /compact, /plan, /<skill>, ...)
	actions.send_prompt_to_acp(trimmed)
	return true
end

function M.plugin_commands(): { SlashEntry }
	return PLUGIN_COMMANDS
end

return M
