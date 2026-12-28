--!strict
-- Persistent plugin settings, defaults, category change counts, input history, and agy discovery.

local util = require("./util")

local M = {}

export type Prefs = {
	-- 01 Appearance
	composer_shape: "floating" | "docked" | "minimal",
	color_blind_diffs: boolean,
	show_durations: boolean,
	show_status_strip: boolean,

	-- 02 Model & Defaults
	default_model: string,
	default_thought_level: string,
	show_gen_rate: boolean,
	show_equiv_cost: boolean,
	show_context_meter: boolean,
	context_warn_pct: number,
	auto_compact_tokens: number,

	-- 03 Interaction
	submit_key: "enter" | "ctrl_enter",
	queue_while_busy: boolean,
	show_skills_in_slash: boolean,
	show_recent_on_welcome: boolean,
	clean_external_wrappers: boolean,

	-- 04 Transcript & Tools
	expand_thinking: boolean,
	stream_thinking_preview: boolean,
	tool_density: "standard" | "compact",
	auto_expand_diffs: boolean,
	code_block_run: boolean,
	tool_output_cap: number,

	-- 05 Permissions & Mode
	default_mode: string,
	skip_permissions: boolean,
	sandbox_mode: boolean,

	-- 06 Workspace & Context
	default_extra_dirs: { string },
	file_scan_depth: number,
	include_dotfiles: boolean,
	max_attach_kb: number,

	-- 07 Antigravity CLI
	agy_path: string,
	disable_telemetry: boolean,
	include_default_customizations: boolean,
	process_per_session: boolean,
	max_log_entries: number,
}

local DEFAULTS: Prefs = {
	-- 01 Appearance
	composer_shape = "floating",
	color_blind_diffs = false,
	show_durations = true,
	show_status_strip = true,

	-- 02 Model & Defaults
	default_model = "",
	default_thought_level = "",
	show_gen_rate = true,
	show_equiv_cost = true,
	show_context_meter = true,
	context_warn_pct = 75,
	auto_compact_tokens = 450000,

	-- 03 Interaction
	submit_key = "enter",
	queue_while_busy = true,
	show_skills_in_slash = false,
	show_recent_on_welcome = true,
	clean_external_wrappers = true,

	-- 04 Transcript & Tools
	expand_thinking = false,
	stream_thinking_preview = true,
	tool_density = "standard",
	auto_expand_diffs = true,
	code_block_run = true,
	tool_output_cap = 6000,

	-- 05 Permissions & Mode
	default_mode = "",
	skip_permissions = false,
	sandbox_mode = false,

	-- 06 Workspace & Context
	default_extra_dirs = {},
	file_scan_depth = 2,
	include_dotfiles = false,
	max_attach_kb = 512,

	-- 07 Antigravity CLI
	agy_path = "",
	disable_telemetry = false,
	include_default_customizations = true,
	process_per_session = false,
	max_log_entries = 250,
}

local PREFS_KEY = "prefs"
local HISTORY_KEY = "input_history"
local ACTIVE_PANES_KEY = "active_panes"
local DRAFTS_KEY = "session_drafts"
local RECENT_MODELS_KEY = "recent_models"
local MAX_HISTORY = 100
local MAX_HISTORY_ENTRY_BYTES = 16 * 1024
local MAX_DRAFTS = 100
local MAX_DRAFT_BYTES = 64 * 1024
local MAX_RECENT_MODELS = 24

function M.defaults(): Prefs
	local copy: any = table.clone(DEFAULTS)
	copy.default_extra_dirs = {}
	return copy :: Prefs
end

function M.is_modified(prefs: Prefs, key: string): boolean
	local cur = (prefs :: any)[key]
	local def = (DEFAULTS :: any)[key]
	if type(cur) == "table" and type(def) == "table" then
		if #cur ~= #def then
			return true
		end
		for i = 1, #cur do
			if cur[i] ~= def[i] then
				return true
			end
		end
		return false
	end
	return cur ~= def
end

local CATEGORY_KEYS: { [string]: { string } } = {
	appearance = { "composer_shape", "color_blind_diffs", "show_durations", "show_status_strip" },
	model = { "default_model", "default_thought_level", "show_gen_rate", "show_equiv_cost", "show_context_meter", "context_warn_pct", "auto_compact_tokens" },
	interaction = { "submit_key", "queue_while_busy", "show_skills_in_slash", "show_recent_on_welcome", "clean_external_wrappers" },
	transcript = { "expand_thinking", "stream_thinking_preview", "tool_density", "auto_expand_diffs", "code_block_run", "tool_output_cap" },
	permissions = { "default_mode", "skip_permissions", "sandbox_mode" },
	workspace = { "default_extra_dirs", "file_scan_depth", "include_dotfiles", "max_attach_kb" },
	cli = { "agy_path", "disable_telemetry", "include_default_customizations", "process_per_session", "max_log_entries" },
}

function M.category_modified_count(prefs: Prefs, category_id: string): number
	local keys = CATEGORY_KEYS[category_id]
	if not keys then
		return 0
	end
	if category_id == "permissions" then
		-- `default_mode` and `skip_permissions` share a single unified Approval Mode row in Settings.
		local n = 0
		if M.is_modified(prefs, "default_mode") or M.is_modified(prefs, "skip_permissions") then
			n += 1
		end
		if M.is_modified(prefs, "sandbox_mode") then
			n += 1
		end
		return n
	end
	local n = 0
	for _, k in ipairs(keys) do
		if M.is_modified(prefs, k) then
			n += 1
		end
	end
	return n
end

function M.reset_category(prefs: Prefs, category_id: string): ()
	local keys = CATEGORY_KEYS[category_id]
	if not keys then
		return
	end
	local def = M.defaults()
	for _, k in ipairs(keys) do
		(prefs :: any)[k] = (def :: any)[k]
	end
end

function M.load_prefs(): Prefs
	local ok, raw = pcall(tern.kv.get, PREFS_KEY)
	local prefs: any = M.defaults()
	if ok and type(raw) == "table" then
		for k, def_val in pairs(DEFAULTS :: any) do
			local v = raw[k]
			if v ~= nil and v ~= tern.json.null then
				if type(def_val) == "boolean" and type(v) == "boolean" then
					prefs[k] = v
				elseif type(def_val) == "string" and type(v) == "string" then
					prefs[k] = v
				elseif type(def_val) == "number" and type(v) == "number" then
					prefs[k] = v
				elseif type(def_val) == "table" and type(v) == "table" then
					local arr: { string } = {}
					for _, item in ipairs(v) do
						if type(item) == "string" and item ~= "" then
							table.insert(arr, util.normalize_path(item))
						end
					end
					prefs[k] = arr
				end
			end
		end
		-- Backward-compat migration from v1 `compact_tools`
		if type(raw.compact_tools) == "boolean" and raw.tool_density == nil then
			prefs.tool_density = if raw.compact_tools then "compact" else "standard"
		end
	end
	return prefs :: Prefs
end

function M.save_prefs(prefs: Prefs): ()
	local out: any = table.clone(prefs)
	out.default_extra_dirs = tern.json.array(prefs.default_extra_dirs or {})
	pcall(tern.kv.set, PREFS_KEY, out)
end

--- Discovers the agy executable across Windows, macOS, and Linux.
function M.find_agy_executable(prefs: Prefs?): string
	if prefs and prefs.agy_path ~= "" then
		return prefs.agy_path
	end
	local env_path = tern.getenv("AGY_PATH") or tern.getenv("ANTIGRAVITY_PATH")
	if env_path and env_path ~= "" then
		return env_path
	end

	local candidates: { string } = {}
	if tern.runtime.os == "windows" then
		local local_app = tern.getenv("LOCALAPPDATA")
		local user_profile = tern.getenv("USERPROFILE")
		if local_app and local_app ~= "" then
			table.insert(candidates, util.join_path(local_app, "agy\\bin\\agy.exe"))
			table.insert(candidates, util.join_path(local_app, "Programs\\agy\\agy.exe"))
		end
		if user_profile and user_profile ~= "" then
			table.insert(candidates, util.join_path(user_profile, ".local\\bin\\agy.exe"))
		end
	else
		local home = tern.getenv("HOME")
		if home and home ~= "" then
			table.insert(candidates, home .. "/.local/bin/agy")
			table.insert(candidates, home .. "/.agy/bin/agy")
		end
		table.insert(candidates, "/usr/local/bin/agy")
		table.insert(candidates, "/opt/homebrew/bin/agy")
	end

	for _, candidate in ipairs(candidates) do
		local ok, exists = pcall(tern.fs.exists, candidate)
		if ok and exists then
			return candidate
		end
	end

	return if tern.runtime.os == "windows" then "agy.exe" else "agy"
end

function M.load_history(): { string }
	local ok, raw = pcall(tern.kv.get, HISTORY_KEY)
	local out: { string } = {}
	if ok and type(raw) == "table" then
		for _, item in ipairs(raw) do
			if type(item) == "string" and item ~= "" then
				table.insert(out, item)
			end
		end
	end
	return out
end

function M.push_history(entry: string): { string }
	local trimmed = util.trim(entry)
	local hist = M.load_history()
	if trimmed == "" then
		return hist
	end
	if #trimmed > MAX_HISTORY_ENTRY_BYTES then
		trimmed = util.utf8_prefix_bytes(trimmed, MAX_HISTORY_ENTRY_BYTES)
	end
	if hist[#hist] == trimmed then
		return hist
	end
	table.insert(hist, trimmed)
	while #hist > MAX_HISTORY do
		table.remove(hist, 1)
	end
	pcall(tern.kv.set, HISTORY_KEY, tern.json.array(hist))
	return hist
end

local function draft_key_for(session_id: string?, cwd: string?): string?
	if session_id and session_id ~= "" then
		return "sid:" .. session_id
	elseif cwd and cwd ~= "" then
		return "cwd:" .. util.path_key(cwd)
	end
	return nil
end

--- Loads any unsent composer draft saved for `session_id` (falling back to `cwd`).
function M.load_draft(session_id: string?, cwd: string?): string
	local ok, raw = pcall(tern.kv.get, DRAFTS_KEY)
	if not ok or type(raw) ~= "table" then
		return ""
	end
	if session_id and session_id ~= "" then
		local e = raw["sid:" .. session_id]
		if type(e) == "table" and type(e.text) == "string" then
			return e.text
		elseif type(e) == "string" then
			return e
		end
	end
	if cwd and cwd ~= "" then
		local e = raw["cwd:" .. util.path_key(cwd)]
		if type(e) == "table" and type(e.text) == "string" then
			return e.text
		elseif type(e) == "string" then
			return e
		end
	end
	return ""
end

--- Persists (or clears when empty) an unsent composer draft for `session_id` / `cwd`.
function M.save_draft(session_id: string?, cwd: string?, text: string): ()
	local key = draft_key_for(session_id, cwd)
	if not key then
		return
	end
	local ok, raw = pcall(tern.kv.get, DRAFTS_KEY)
	local map: { [string]: any } = if ok and type(raw) == "table" then raw else {}
	if text == "" then
		map[key] = nil
		if session_id and session_id ~= "" and cwd and cwd ~= "" then
			map["cwd:" .. util.path_key(cwd)] = nil
		end
	else
		local capped = if #text > MAX_DRAFT_BYTES then util.utf8_prefix_bytes(text, MAX_DRAFT_BYTES) else text
		map[key] = { text = capped, at = tern.now() }
		-- Once a draft is bound to a real session ID, clear any pre-session cwd draft so future chats don't inherit it.
		if session_id and session_id ~= "" and cwd and cwd ~= "" then
			map["cwd:" .. util.path_key(cwd)] = nil
		end
	end
	-- Trim oldest entries past MAX_DRAFTS
	local keys_with_at: { { k: string, at: number } } = {}
	for k, v in pairs(map) do
		local at = if type(v) == "table" and type(v.at) == "number" then v.at else 0
		table.insert(keys_with_at, { k = k, at = at })
	end
	if #keys_with_at > MAX_DRAFTS then
		table.sort(keys_with_at, function(a, b)
			return a.at < b.at
		end)
		for i = 1, #keys_with_at - MAX_DRAFTS do
			map[keys_with_at[i].k] = nil
		end
	end
	pcall(tern.kv.set, DRAFTS_KEY, map)
end

--- Loads recently used model IDs (most recent first) for OMP's `/switch` Recent group.
function M.load_recent_models(): { string }
	local ok, raw = pcall(tern.kv.get, RECENT_MODELS_KEY)
	local out: { string } = {}
	if ok and type(raw) == "table" then
		for _, v in ipairs(raw) do
			if type(v) == "string" and v ~= "" then
				table.insert(out, v)
			end
		end
	end
	return out
end

--- Records `model_id` at the head of recently used models.
function M.push_recent_model(model_id: string): { string }
	local cur = M.load_recent_models()
	if model_id == "" then
		return cur
	end
	local out: { string } = { model_id }
	for _, v in ipairs(cur) do
		if v ~= model_id and #out < MAX_RECENT_MODELS then
			table.insert(out, v)
		end
	end
	pcall(tern.kv.set, RECENT_MODELS_KEY, tern.json.array(out))
	return out
end

export type PaneSummary = {
	pane: number,
	session_id: string?,
	title: string,
	cwd: string,
	state: string,
	model: string,
	mode: string,
	updated_at: number,
}

function M.publish_pane_summary(summary: PaneSummary): ()
	local ok, all = pcall(tern.kv.get, ACTIVE_PANES_KEY)
	local map: { [string]: any } = if ok and type(all) == "table" then all else {}
	map[tostring(summary.pane)] = summary
	pcall(tern.kv.set, ACTIVE_PANES_KEY, map)
end

function M.remove_pane_summary(pane: number): ()
	local ok, all = pcall(tern.kv.get, ACTIVE_PANES_KEY)
	if ok and type(all) == "table" then
		all[tostring(pane)] = nil
		pcall(tern.kv.set, ACTIVE_PANES_KEY, all)
	end
end

function M.clear_all_pane_summaries(): ()
	pcall(tern.kv.set, ACTIVE_PANES_KEY, {})
end

function M.prune_pane_summaries(live_panes: { [number]: boolean }): ()
	local ok, all = pcall(tern.kv.get, ACTIVE_PANES_KEY)
	if not ok or type(all) ~= "table" then
		return
	end
	local changed = false
	for k, v in pairs(all) do
		local pid = if type(v) == "table" and type(v.pane) == "number" then v.pane else tonumber(k)
		if not pid or not live_panes[pid] then
			all[k] = nil
			changed = true
		end
	end
	if changed then
		pcall(tern.kv.set, ACTIVE_PANES_KEY, all)
	end
end

function M.list_pane_summaries(): { PaneSummary }
	local ok, all = pcall(tern.kv.get, ACTIVE_PANES_KEY)
	local out: { PaneSummary } = {}
	if ok and type(all) == "table" then
		for _, v in pairs(all) do
			if type(v) == "table" and type(v.pane) == "number" then
				table.insert(out, v :: PaneSummary)
			end
		end
	end
	table.sort(out, function(a, b)
		return (a.updated_at or 0) > (b.updated_at or 0)
	end)
	return out
end

return M
