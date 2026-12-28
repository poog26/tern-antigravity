--!strict
-- Window-side entry for the Antigravity Tern plugin:
-- Command Palette entries, keybinds, Files pane button, status widget, program icon, and Carly exports.

local config = require("./lib/config")
local util = require("./lib/util")

local BLOCK_KIND = "antigravity.chat"

--- Returns the focused pane's working directory (or home fallback).
local function focused_cwd(cx: WindowCx): string
	local focused_id = cx.session:focused()
	if focused_id then
		local info = cx.session:pane(focused_id)
		if info and info.cwd and info.cwd ~= "" then
			return info.cwd
		end
	end
	return tern.getenv("USERPROFILE") or tern.getenv("HOME") or "."
end

--- Opens a new Antigravity chat block with optional arguments and placement.
local function open_chat(cx: WindowCx, args: { string }?, how: How?): number?
	local launch_args: { string } = util.clone_array(args)
	-- Ensure --cwd is supplied so the host block starts in the focused pane's folder
	local has_cwd = false
	for _, a in ipairs(launch_args) do
		if a == "--cwd" then
			has_cwd = true
			break
		end
	end
	if not has_cwd then
		table.insert(launch_args, 1, "--cwd")
		table.insert(launch_args, 2, focused_cwd(cx))
	end

	local pane = cx:new_block(BLOCK_KIND, launch_args, how or "beside", { focus = true })
	if not pane then
		cx:toast("error", "Could not open Antigravity block", "Check `tern plugin list` to ensure the host half loaded.")
	end
	return pane
end

--- Finds an existing Antigravity chat pane in this window (preferring the current tab).
local function find_antigravity_pane(cx: WindowCx): number?
	local focused_id = cx.session:focused()
	local focused_info = if focused_id then cx.session:pane(focused_id) else nil
	local current_tab = if focused_info then focused_info.tab else nil

	local fallback: number? = nil
	local panes = cx.session:panes()
	for _, p in ipairs(panes) do
		if p.block == BLOCK_KIND and not p.parked then
			if current_tab and p.tab == current_tab then
				return p.pane
			end
			if not fallback then
				fallback = p.pane
			end
		end
	end
	return fallback
end

--- Sends a prompt to an existing Antigravity pane in this tab if available & idle, else opens one beside focus.
local function ask_or_open(cx: WindowCx, prompt_text: string, cwd_override: string?, attach_paths: { string }?)
	if not attach_paths or #attach_paths == 0 then
		local existing = find_antigravity_pane(cx)
		if existing then
			local ok_res, res = pcall(function()
				return cx.agents:try_ask(existing, prompt_text)
			end)
			if ok_res and type(res) == "table" and (res.status == "accepted" or res.status == "queued") then
				cx.layout:focus(existing)
				return
			end
		end
	end
	local args: { string } = {}
	if cwd_override and cwd_override ~= "" then
		table.insert(args, "--cwd")
		table.insert(args, cwd_override)
	end
	if attach_paths then
		for _, p in ipairs(attach_paths) do
			table.insert(args, "--attach")
			table.insert(args, p)
		end
	end
	table.insert(args, "--prompt")
	table.insert(args, prompt_text)
	open_chat(cx, args, "beside")
end

--- Dispatches an internal block action to the currently focused Antigravity pane.
local function send_block_action(cx: WindowCx, act: string, value: string?)
	local pid = cx.session:focused()
	if not pid then
		return
	end
	local ev: { [string]: any } = { ev = "action", id = "main", act = act }
	if value ~= nil then
		ev.value = value
	end
	pcall(function()
		cx.session:event(pid, ev)
	end)
end

-- ============================================================================
-- 1. Program Icon
-- ============================================================================

pcall(tern.chrome.program_icon, "agy", "provider-google-antigravity")

-- ============================================================================
-- 2. Command Palette Actions & Keybinds
-- ============================================================================

tern.command({
	id = "new_chat",
	title = "New Antigravity Chat",
	icon = "provider-google-antigravity",
	group = "Antigravity",
	keys = { "ctrl+alt+a" },
	run = function(cx: WindowCx)
		open_chat(cx, {}, "beside")
	end,
})

tern.command({
	id = "new_tab",
	title = "New Antigravity Tab",
	icon = "provider-google-antigravity",
	group = "Antigravity",
	run = function(cx: WindowCx)
		open_chat(cx, {}, "tab")
	end,
})

tern.command({
	id = "resume",
	title = "Resume Antigravity Session…",
	icon = "history",
	group = "Antigravity",
	run = function(cx: WindowCx)
		open_chat(cx, { "--sessions" }, "beside")
	end,
})

tern.command({
	id = "ask_selection",
	title = "Ask Antigravity About Selection",
	icon = "provider-google-antigravity",
	group = "Antigravity",
	available = function(cx: WindowCx): boolean
		local sel = cx.session:selection()
		return sel ~= nil and util.trim(sel.text) ~= ""
	end,
	run = function(cx: WindowCx)
		local sel = cx.session:selection(nil, { max_chars = 12000 })
		if not sel or util.trim(sel.text) == "" then
			cx:toast("info", "Select some text first")
			return
		end
		local snippet = sel.text
		if sel.chars_clipped or #snippet > 12000 then
			snippet = util.utf8_prefix_bytes(snippet, 12000) .. "\n… (clipped)"
		end
		local info = cx.session:pane(sel.pane)
		local origin = if info and info.path
			then info.path
			elseif info and info.title ~= "" then info.title
			else sel.kind

		-- Pick a markdown fence longer than any run of backticks inside `snippet`
		local max_ticks = 2
		for run in string.gmatch(snippet, "`+") do
			if #run > max_ticks then
				max_ticks = #run
			end
		end
		local fence = string.rep("`", max_ticks + 1)

		cx:prompt({
			placeholder = "What would you like to ask Antigravity about this selection?",
			icon = "provider-google-antigravity",
			action = "ask",
		}):next(function(question: string?, _err: string?, fcx: WindowCx?)
			if not question or util.trim(question) == "" or not fcx then
				return
			end
			local combined = string.format("%s\n\nContext from %s:\n%s\n%s\n%s", util.trim(question), origin, fence, snippet, fence)
			ask_or_open(fcx, combined, nil, nil)
		end)
	end,
})

-- Block-scoped Command Palette entries (shown only when an Antigravity chat pane has focus)
tern.command({
	id = "switch_model",
	title = "Antigravity: Switch Model & Effort",
	icon = "cpu",
	group = "Antigravity",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_block_action(cx, "open_overlay", "switch")
	end,
})

tern.command({
	id = "browse_sessions",
	title = "Antigravity: Browse Sessions",
	icon = "history",
	group = "Antigravity",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_block_action(cx, "open_overlay", "sessions")
	end,
})

tern.command({
	id = "fork_session",
	title = "Antigravity: Fork Session Branch",
	icon = "git-branch",
	group = "Antigravity",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_block_action(cx, "fork_session", "")
	end,
})

tern.command({
	id = "open_settings",
	title = "Antigravity: Settings",
	icon = "sliders",
	group = "Antigravity",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_block_action(cx, "open_overlay", "settings")
	end,
})

tern.command({
	id = "open_acp_log",
	title = "Antigravity: Inspect ACP Protocol Log",
	icon = "list",
	group = "Antigravity",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_block_action(cx, "open_overlay", "log")
	end,
})

tern.command({
	id = "reconnect_acp",
	title = "Antigravity: Reconnect agy ACP",
	icon = "refresh",
	group = "Antigravity",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_block_action(cx, "reconnect", "")
	end,
})

-- ============================================================================
-- 3. Files Pane & Git Block Integrations (Tern 1.0.4)
-- ============================================================================

tern.files.button({
	id = "open",
	title = "Open Antigravity in this folder (with selected files attached)",
	icon = "provider-google-antigravity",
	run = function(files: FilesInfo, cx: WindowCx)
		local args: { string } = {}
		if files.root and files.root ~= "" then
			table.insert(args, "--cwd")
			table.insert(args, files.root)
		end
		for _, p in ipairs(files.selection) do
			table.insert(args, "--attach")
			table.insert(args, p)
		end
		open_chat(cx, args, "beside")
	end,
})

pcall(tern.git.file_item, {
	id = "ask_file",
	title = "Ask Antigravity about this file",
	icon = "provider-google-antigravity",
	run = function(info: GitFileInfo, cx: WindowCx)
		local abs_path = util.join_path(info.root, info.path)
		cx:prompt({
			placeholder = "Ask Antigravity about " .. info.path .. "…",
			icon = "provider-google-antigravity",
			action = "ask",
		}):next(function(question: string?, _err: string?, fcx: WindowCx?)
			if not question or util.trim(question) == "" or not fcx then
				return
			end
			ask_or_open(fcx, util.trim(question), info.root, { abs_path })
		end)
	end,
})

pcall(tern.git.line_item, {
	id = "ask_diff_lines",
	title = "Ask Antigravity about these diff lines",
	icon = "provider-google-antigravity",
	run = function(info: GitLinesInfo, cx: WindowCx)
		local range_lbl = if info.from == info.to
			then string.format("%s:%d (%s)", info.path, info.from, info.side)
			else string.format("%s:%d-%d (%s)", info.path, info.from, info.to, info.side)
		cx:prompt({
			placeholder = "Ask Antigravity about " .. range_lbl .. "…",
			icon = "provider-google-antigravity",
			action = "ask",
		}):next(function(question: string?, _err: string?, fcx: WindowCx?)
			if not question or util.trim(question) == "" or not fcx then
				return
			end
			local abs_path = util.join_path(info.root, info.path)
			local prompt_text = string.format("%s\n\nFocus on `%s`.", util.trim(question), range_lbl)
			ask_or_open(fcx, prompt_text, info.root, { abs_path })
		end)
	end,
})

-- ============================================================================
-- 4. Widget Bar Status Widget (`antigravity/status`)
-- ============================================================================

local cached_summaries: { config.PaneSummary } = {}

local function refresh_widget_cache(cx: WindowCx?)
	if cx then
		local ok_p, panes = pcall(function()
			return cx.session:panes()
		end)
		if ok_p and type(panes) == "table" then
			local live: { [number]: boolean } = {}
			for _, p in ipairs(panes) do
				if p.block == BLOCK_KIND then
					live[p.pane] = true
				end
			end
			config.prune_pane_summaries(live)
		end
	end
	cached_summaries = config.list_pane_summaries()
	pcall(tern.chrome.refresh)
end

local function human_state(st: string): string
	if st == "waiting_input" then
		return "Approval needed"
	elseif st == "auth_required" then
		return "Sign-in required"
	elseif st == "working" then
		return "Working"
	elseif st == "loading_session" then
		return "Loading session"
	elseif st == "starting" or st == "initializing" then
		return "Starting"
	elseif st == "disconnected" then
		return "Disconnected"
	elseif st == "error" then
		return "Error"
	elseif st == "ready" or st == "idle" then
		return "Ready"
	end
	return st
end

tern.chrome.widget("status", {
	name = "Antigravity",
	description = "Active Antigravity chats and approval status",
	icon = "provider-google-antigravity",
	styles = { "text" },
	render = function(_pane: StatusPaneInfo?): WidgetView?
		local working = 0
		local waiting = 0
		local total = #cached_summaries
		local rows: { WidgetCardRow } = {}

		for _, s in ipairs(cached_summaries) do
			if s.state == "working" or s.state == "loading_session" or s.state == "starting" or s.state == "initializing" then
				working += 1
			elseif s.state == "waiting_input" or s.state == "auth_required" then
				waiting += 1
			end
			if #rows < 12 then
				local row_tone = if s.state == "waiting_input" or s.state == "auth_required"
					then "warn"
					elseif s.state == "working" or s.state == "loading_session" then "accent"
					elseif s.state == "error" or s.state == "disconnected" then "error"
					else "muted"
				table.insert(rows, {
					id = tostring(s.pane),
					label = util.truncate(s.title, 28),
					text = s.model .. " · " .. human_state(s.state),
					tone = row_tone,
					actions = {
						{ id = "focus", label = "Focus" },
					},
				})
			end
		end

		table.insert(rows, {
			id = "new",
			label = "Antigravity",
			text = "Open a new chat pane",
			actions = {
				{ id = "new_chat", label = "New Chat" },
				{ id = "resume", label = "Sessions" },
			},
		})

		local text = "Antigravity"
		local tone: string? = "muted"
		if waiting > 0 then
			text = string.format("AGY · %d waiting", waiting)
			tone = "warn"
		elseif working > 0 then
			text = string.format("AGY · %d working", working)
			tone = "accent"
		elseif total > 0 then
			text = string.format("AGY · %d", total)
			tone = nil
		end

		return {
			text = text,
			icon = "provider-google-antigravity",
			tone = tone,
			command = if total > 0 then "plugin.antigravity.focus_or_new" else "plugin.antigravity.new_chat",
			card = rows,
		}
	end,
})

tern.command({
	id = "focus_or_new",
	title = "Focus Antigravity Chat (or Open New)",
	icon = "provider-google-antigravity",
	group = "Antigravity",
	run = function(cx: WindowCx)
		-- Prefer a waiting pane first, then an existing pane in this window, else open a new one
		for _, s in ipairs(cached_summaries) do
			if s.state == "waiting_input" or s.state == "auth_required" then
				local ok_f = pcall(function()
					cx.layout:focus(s.pane)
				end)
				if ok_f then
					return
				end
			end
		end
		local existing = find_antigravity_pane(cx)
		if existing then
			cx.layout:focus(existing)
		else
			open_chat(cx, {}, "beside")
		end
	end,
})

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx): boolean?
	if ev.widget ~= "status" then
		return nil
	end
	if ev.act == "new_chat" then
		open_chat(cx, {}, "beside")
		return true
	elseif ev.act == "resume" then
		open_chat(cx, { "--sessions" }, "beside")
		return true
	elseif ev.act == "focus" then
		local pid = tonumber(ev.row)
		if pid then
			pcall(function()
				cx.layout:focus(pid)
			end)
		end
		return true
	end
	return nil
end)

local function summary_for_pane(pane_id: number): config.PaneSummary?
	for _, s in ipairs(cached_summaries) do
		if s.pane == pane_id then
			return s
		end
	end
	return nil
end

-- Keep widget synced & post native OS notifications when Tern is backgrounded!
tern.on("window_start", function(cx: WindowCx)
	refresh_widget_cache(cx)
end)
tern.on("agent_state", function(ev: AgentStateEvent, cx: WindowCx)
	refresh_widget_cache(cx)
	local pinfo = cx.session:pane(ev.pane)
	if not pinfo or pinfo.block ~= BLOCK_KIND then
		return
	end
	if ev.new == "waiting_input" and ev.old ~= "waiting_input" then
		local sum = summary_for_pane(ev.pane)
		pcall(function()
			cx:notify({
				id = "agy-perm-" .. tostring(ev.pane),
				title = "Antigravity needs approval",
				body = if sum then (sum.title .. " (" .. sum.model .. ")") else pinfo.title,
				pane = ev.pane,
			})
		end)
	elseif ev.old == "waiting_input" and ev.new ~= "waiting_input" then
		pcall(function()
			cx:remove_notification("agy-perm-" .. tostring(ev.pane))
		end)
	end
end)
tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	refresh_widget_cache(cx)
	local pinfo = cx.session:pane(ev.pane)
	if not pinfo or pinfo.block ~= BLOCK_KIND then
		return
	end
	if ev.result == "done" or ev.result == "failed" then
		local sum = summary_for_pane(ev.pane)
		pcall(function()
			cx:notify({
				id = "agy-done-" .. tostring(ev.pane),
				title = if ev.result == "failed" then "Antigravity turn failed" else "Antigravity finished",
				body = if sum then sum.title else pinfo.title,
				pane = ev.pane,
			})
		end)
	end
end)
tern.on("notification_action", function(ev: NotificationActionEvent, cx: WindowCx)
	if ev.pane then
		pcall(function()
			cx.layout:focus(ev.pane)
		end)
	end
end)
tern.on("title", function(ev: TitleEvent, cx: WindowCx)
	local pinfo = cx.session:pane(ev.pane)
	if pinfo and pinfo.block == BLOCK_KIND then
		refresh_widget_cache(cx)
	end
end)
tern.on("pane_created", function(_ev: PaneLifecycleEvent, cx: WindowCx)
	refresh_widget_cache(cx)
end)
tern.on("pane_closed", function(ev: PaneLifecycleEvent, cx: WindowCx)
	config.remove_pane_summary(ev.pane)
	pcall(function()
		cx:remove_notification("agy-perm-" .. tostring(ev.pane))
	end)
	refresh_widget_cache(cx)
end)

-- ============================================================================
-- 5. Carly Exports & Context
-- ============================================================================

tern.carly.export("open", {
	sig = "open(cwd?: string, prompt?: string, how?: How) -> number?",
	doc = "Opens an Antigravity chat pane in Tern, optionally in a specific folder and with an initial prompt.",
}, function(...: any)
	-- Tern passes positional args followed by `(cx, ExportCall)`; extract from the tail so 0..3 args all work!
	local n = select("#", ...)
	local cx: WindowCx = select(n - 1, ...)
	local user_n = math.max(0, n - 2)
	local cwd = if user_n >= 1 then select(1, ...) else nil
	local prompt = if user_n >= 2 then select(2, ...) else nil
	local how = if user_n >= 3 then select(3, ...) else nil

	local args: { string } = {}
	if type(cwd) == "string" and cwd ~= "" then
		table.insert(args, "--cwd")
		table.insert(args, cwd)
	end
	if type(prompt) == "string" and prompt ~= "" then
		table.insert(args, "--prompt")
		table.insert(args, prompt)
	end
	return open_chat(cx, args, if type(how) == "string" then (how :: any) else "beside")
end)

tern.carly.export("sessions", {
	sig = "sessions() -> { PaneSummary }",
	doc = "Lists currently active Antigravity chat panes in Tern along with their model, mode, folder, and state.",
}, function(...: any)
	return tern.json.array(config.list_pane_summaries())
end)

tern.carly.context(function(_cx: WindowCx): string?
	if #cached_summaries == 0 then
		return nil
	end
	local bits: { string } = {}
	for _, s in ipairs(cached_summaries) do
		table.insert(bits, string.format("pane %d (%s, %s, %s)", s.pane, util.truncate(s.title, 32), s.model, human_state(s.state)))
	end
	local out = "Active Antigravity chats: " .. table.concat(bits, "; ")
	if #out > 395 then
		out = util.utf8_prefix_bytes(out, 392) .. "…"
	end
	return out
end)
