--!strict
-- Host-side entry for the Antigravity Tern plugin (`antigravity.chat` block).

local acp = require("./lib/acp")
local agy_config = require("./lib/agy_config")
local commands = require("./lib/commands")
local composer_edit = require("./lib/composer_edit")
local config = require("./lib/config")
local model_ui = require("./lib/model_ui")
local pricing = require("./lib/pricing")
local render = require("./lib/render")
local sessions_ui = require("./lib/sessions_ui")
local settings_ui = require("./lib/settings_ui")
local state_mod = require("./lib/state")
local transcript_fallback = require("./lib/transcript_fallback")
local util = require("./lib/util")
local word_predict = require("./lib/word_predict")

type ChatState = state_mod.ChatState

-- Track live blocks so unload() can cleanly terminate every spawned agy process.
local live_blocks: { [number]: ChatState } = {}
-- Wipe any ghost pane entries left behind if Tern crashed before pane_exited/unload ran.
config.clear_all_pane_summaries()

-- Forward declarations for mutually-recursive helpers
local connect_acp: (s: ChatState, cx: BlockCx) -> ()
local send_prompt_blocks: (
	s: ChatState,
	cx: BlockCx,
	text: string,
	attachments: { string },
	images: { state_mod.ImageAttachment }?,
	skip_history: boolean?
) -> boolean
local drain_queue: (s: ChatState, cx: BlockCx) -> ()
local load_session_by_id: (s: ChatState, cx: BlockCx, session_id: string, cwd: string?) -> ()
local fork_active_session: (s: ChatState, cx: BlockCx, target_sid: string?, target_cwd: string?) -> ()
local cancel_active_turn: (s: ChatState, cx: BlockCx) -> ()
local fetch_sessions_list: (s: ChatState, cx: BlockCx, for_welcome_only: boolean, append_cursor: string?) -> ()
local push_undo: (s: ChatState, kind: string?) -> ()
local schedule_draft_save: (s: ChatState, cx: BlockCx) -> ()

local function refresh_agents_md_size(s: ChatState)
	local env_info = agy_config.load_environment()
	s.agy_env = env_info
	if env_info.agents_md_exists then
		local ok, raw = pcall(tern.fs.read, env_info.agents_md_path, 524288)
		if ok and type(raw) == "string" then
			s.agents_md_bytes = #raw
		end
	else
		s.agents_md_bytes = 0
	end
end

local function infer_image_mime(path: string): string?
	local low = string.lower(path)
	if string.sub(low, -4) == ".png" then
		return "image/png"
	elseif string.sub(low, -4) == ".jpg" or string.sub(low, -5) == ".jpeg" then
		return "image/jpeg"
	elseif string.sub(low, -5) == ".webp" then
		return "image/webp"
	elseif string.sub(low, -4) == ".gif" then
		return "image/gif"
	end
	return nil
end

local function attach_image_from_path(s: ChatState, cx: BlockCx, raw_path: string): boolean
	local trimmed = util.trim(raw_path)
	-- Strip surrounding quotes if pasted from Explorer "Copy as path"
	trimmed = string.gsub(trimmed, '^"(.*)"$', "%1")
	trimmed = string.gsub(trimmed, "^'(.*)'$", "%1")
	local mime = infer_image_mime(trimmed)
	if not mime then
		return false
	end
	local target = trimmed
	local is_abs = string.match(target, "^[A-Za-z]:[\\/]") ~= nil or string.sub(target, 1, 1) == "/"
	if not is_abs then
		target = util.join_path(s.cwd, target)
	end
	target = util.normalize_path(target)
	local ok_e, exists = pcall(tern.fs.exists, target)
	if not ok_e or not exists then
		return false
	end
	local ok_r, bytes = pcall(tern.fs.read, target, 12 * 1024 * 1024)
	if not ok_r or type(bytes) ~= "string" or #bytes == 0 then
		cx:toast("error", "Could not read image (max 12 MB)", target)
		return false
	end
	push_undo(s, "paste")
	local added = state_mod.add_image_attachment(s, cx, bytes, mime, target)
	if added then
		s.input_anchor = nil
		s.input_preferred_col = nil
		schedule_draft_save(s, cx)
		cx:toast("success", string.format("Inserted Image #%d at cursor", added.index), added.label)
		return true
	end
	return false
end

local function attach_clipboard_image(s: ChatState, cx: BlockCx, silent_if_empty: boolean?)
	if tern.runtime.os ~= "windows" then
		if not silent_if_empty then
			cx:toast("info", "Use /image <path> to insert a positional image")
		end
		return
	end
	if s.clipboard_probe_in_flight then
		return
	end
	s.clipboard_probe_in_flight = true
	local orig_sid = s.session_id
	local orig_gen = s.session_gen
	local ps_script = table.concat({
		"Add-Type -AssemblyName System.Windows.Forms;",
		"Add-Type -AssemblyName System.Drawing;",
		"if ([System.Windows.Forms.Clipboard]::ContainsImage()) {",
		"  $img = [System.Windows.Forms.Clipboard]::GetImage();",
		"  $ms = New-Object System.IO.MemoryStream;",
		"  try { $img.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); [Convert]::ToBase64String($ms.ToArray()); }",
		"  finally { $ms.Dispose(); $img.Dispose(); }",
		"}",
	}, " ")
	local ok_run = pcall(tern.process.run, { "powershell", "-NoProfile", "-STA", "-Command", ps_script }, { timeout_ms = 3500 }, function(res)
		s.clipboard_probe_in_flight = false
		if live_blocks[cx.pane] ~= s or s.session_gen ~= orig_gen or (orig_sid ~= nil and s.session_id ~= orig_sid) then
			return
		end
		if res.status ~= 0 or res.timed_out then
			if not silent_if_empty then
				cx:toast("error", "Clipboard image probe failed")
			end
			return
		end
		local b64 = util.trim(res.stdout or "")
		if b64 == "" then
			if not silent_if_empty then
				cx:toast("info", "No image found on clipboard", "Copy a screenshot or use /image <path>")
			end
			return
		end
		local ok_d, bytes = pcall(tern.base64.decode, b64)
		if not ok_d or type(bytes) ~= "string" or #bytes == 0 then
			if not silent_if_empty then
				cx:toast("error", "Failed to decode clipboard image")
			end
			return
		end
		push_undo(s, "paste")
		local added = state_mod.add_image_attachment(s, cx, bytes, "image/png", nil, b64)
		if added then
			s.input_anchor = nil
			s.input_preferred_col = nil
			schedule_draft_save(s, cx)
			cx:toast("success", string.format("Inserted Image #%d at cursor", added.index))
			pcall(function()
				cx:render()
			end)
		end
	end)
	if not ok_run then
		s.clipboard_probe_in_flight = false
	end
end

--- Publishes status to Tern's pane indicator (OSC 7501 equivalent) and shared kv for window widgets.
local function sync_status(s: ChatState, cx: BlockCx)
	local model_label = state_mod.current_option_label(s, "model", "Antigravity")
	local mode_label = state_mod.current_mode_label(s)

	if s.pending_permission then
		pcall(function()
			cx:status("blocked", {
				kind = "permission",
				msg = s.pending_permission.tool_name .. " · " .. s.pending_permission.target,
			})
		end)
	elseif s.phase == "auth_required" then
		pcall(function()
			cx:status("blocked", { kind = "auth", msg = "Sign in to Antigravity" })
		end)
	elseif s.phase == "working" or s.phase == "loading_session" or s.phase == "starting" or s.phase == "initializing" then
		pcall(function()
			cx:status("working", { msg = s.phase_detail })
		end)
	elseif s.phase == "error" or s.phase == "disconnected" then
		pcall(function()
			cx:status("error", { msg = util.truncate(s.phase_detail, 200) })
		end)
	else
		pcall(function()
			cx:status("idle", { msg = model_label })
		end)
	end

	config.publish_pane_summary({
		pane = s.pane,
		session_id = s.session_id,
		title = s.session_title or "Antigravity",
		cwd = s.cwd,
		state = if s.pending_permission then "waiting_input" else s.phase,
		model = model_label,
		mode = mode_label,
		updated_at = tern.now(),
	})
end

local COMPOSER_EDITOR_ID = "dock.composer.editor.line.input"
local SWITCH_PICKER_ID = "layer.switch_picker"
local SESSIONS_FILTER_ID = "layer.active_overlay.ses_shell.ses_head.ses_search.ov_filter"
local SETTINGS_FILTER_ID = "layer.active_overlay.pf_shell.pf_sidebar.pf_search.ov_filter"
local OVERLAY_FILTER_ID = "layer.active_overlay.ov_filter"

local function desired_focus_id(s: ChatState): string?
	if s.overlay == "none" then
		return COMPOSER_EDITOR_ID
	elseif s.overlay == "switch" then
		return SWITCH_PICKER_ID
	elseif s.overlay == "sessions" then
		return SESSIONS_FILTER_ID
	elseif s.overlay == "settings" and s.settings_dropdown == nil then
		return SETTINGS_FILTER_ID
	elseif s.overlay == "skills" or s.overlay == "add_dir" or s.overlay == "log" then
		return OVERLAY_FILTER_ID
	end
	return nil
end

--- Synchronizes Tern's native TSP focus op so `.sf-editor.focused`, cursor glide/trail/pulse effects,
--- and native hosted editing (`features = { "edit", "undo", "send" }`) stay attached to the active field.
local function sync_focus(s: ChatState, cx: BlockCx, force: boolean?)
	local target = desired_focus_id(s)
	if force or target ~= s.focused_node_id then
		s.focused_node_id = target
		pcall(function()
			cx:frame({ { "focus", if target ~= nil then target else tern.json.null } })
		end)
	end
end

local function flush_draft_save(s: ChatState)
	if s.draft_save_timer then
		pcall(function()
			(s.draft_save_timer :: TimerHandle):cancel()
		end)
		s.draft_save_timer = nil
	end
	config.save_draft(s.session_id, s.cwd, s.input_text)
end

schedule_draft_save = function(s: ChatState, cx: BlockCx)
	if s.draft_save_timer then
		pcall(function()
			(s.draft_save_timer :: TimerHandle):cancel()
		end)
		s.draft_save_timer = nil
	end
	s.draft_save_timer = tern.timer(220, function()
		s.draft_save_timer = nil
		if live_blocks[cx.pane] ~= s then
			return
		end
		config.save_draft(s.session_id, s.cwd, s.input_text)
		pcall(function()
			cx:save()
		end)
	end)
end

local function cancel_render_timer(s: ChatState)
	if s.render_timer then
		pcall(function()
			(s.render_timer :: TimerHandle):cancel()
		end)
		s.render_timer = nil
	end
	s.render_scheduled = false
end

--- Schedules a throttled render (~33ms, scaling gently for long transcripts) for high-frequency streaming deltas.
local function schedule_render(s: ChatState, cx: BlockCx, immediate: boolean?)
	if immediate then
		cancel_render_timer(s)
		pcall(function()
			cx:render()
		end)
		sync_focus(s, cx, false)
		return
	end
	if s.render_scheduled then
		return
	end
	s.render_scheduled = true
	local delay_ms = if #s.turns > 24 then 65 else 33
	s.render_timer = tern.timer(delay_ms, function()
		s.render_timer = nil
		if not s.render_scheduled or live_blocks[cx.pane] ~= s then
			s.render_scheduled = false
			return
		end
		s.render_scheduled = false
		pcall(function()
			cx:render()
		end)
		sync_focus(s, cx, false)
	end)
end

local function is_auth_error(err: any): boolean
	if type(err) ~= "table" then
		return false
	end
	local code = err.code
	local msg = string.lower(tostring(err.message or ""))
	if code == -32000 or code == 401 then
		if string.find(msg, "auth", 1, true) or string.find(msg, "login", 1, true) or string.find(msg, "sign in", 1, true) then
			return true
		end
	end
	return string.find(msg, "not authenticated", 1, true) ~= nil
		or string.find(msg, "unauthenticated", 1, true) ~= nil
		or string.find(msg, "login required", 1, true) ~= nil
end

local function format_rpc_error(err: any): string
	if type(err) == "table" then
		local msg = tostring(err.message or "Unknown ACP error")
		if err.data ~= nil and not util.is_null(err.data) then
			local extra = if type(err.data) == "string" then err.data else util.safe_json(err.data)
			if extra ~= "" and extra ~= "{}" then
				return msg .. " (" .. util.truncate(extra, 200) .. ")"
			end
		end
		return msg
	end
	return tostring(err)
end

--- Applies saved model/thinking/mode preferences sequentially to a freshly opened session.
local function apply_saved_session_prefs(s: ChatState, cx: BlockCx, on_done: (() -> ())?)
	local client = s.client
	local sid = s.session_id
	if not client or not sid then
		if on_done then
			on_done()
		end
		return
	end
	local gen = s.session_gen

	local steps: { { id: string, desired: string? } } = {
		{ id = "model", desired = s.saved_model },
		{ id = "thought_level", desired = s.saved_thought },
		{ id = "mode", desired = s.saved_mode },
	}

	local function run_step(idx: number)
		if s.client ~= client or s.session_gen ~= gen or s.session_id ~= sid then
			return
		end
		if idx > #steps then
			if on_done then
				on_done()
			end
			return
		end
		local step = steps[idx]
		local desired = step.desired
		if not desired or desired == "" then
			run_step(idx + 1)
			return
		end
		local opt = state_mod.get_config_option(s, step.id)
		if not opt or opt.currentValue == desired then
			run_step(idx + 1)
			return
		end
		local valid = false
		for _, ch in ipairs(opt.options) do
			if ch.value == desired then
				valid = true
				break
			end
		end
		if not valid then
			run_step(idx + 1)
			return
		end
		client:set_config_option(sid, opt.id, desired, function(res, _err)
			if s.client ~= client or s.session_gen ~= gen or s.session_id ~= sid then
				return
			end
			if type(res) == "table" and type(res.configOptions) == "table" then
				s.config_options = state_mod.parse_config_options(res.configOptions)
				local mode_opt = state_mod.get_config_option(s, "mode")
				if mode_opt and mode_opt.currentValue ~= "" then
					s.current_mode_id = mode_opt.currentValue
				end
				schedule_render(s, cx, true)
			end
			run_step(idx + 1)
		end)
	end

	run_step(1)
end

local function set_config_value(
	s: ChatState,
	cx: BlockCx,
	config_id: string,
	value: string,
	label_hint: string?,
	on_done: ((ok: boolean) -> ())?
)
	local client = s.client
	local sid = s.session_id
	if not client or not sid then
		cx:toast("error", "No active Antigravity session")
		if on_done then
			on_done(false)
		end
		return
	end
	local gen = s.session_gen

	local opt = state_mod.get_config_option(s, config_id)
	if opt then
		client:set_config_option(sid, opt.id, value, function(res, err)
			if s.client ~= client or s.session_gen ~= gen or s.session_id ~= sid then
				if on_done then
					on_done(false)
				end
				return
			end
			if err then
				cx:toast("error", "Failed to update " .. opt.name, format_rpc_error(err))
				if on_done then
					on_done(false)
				end
				return
			end
			if type(res) == "table" and type(res.configOptions) == "table" then
				s.config_options = state_mod.parse_config_options(res.configOptions)
			else
				opt.currentValue = value
			end
			if opt.id == "mode" or opt.category == "mode" then
				s.current_mode_id = value
				s.saved_mode = value
			elseif opt.id == "model" or opt.category == "model" then
				s.saved_model = value
				s.recent_models = config.push_recent_model(value)
			elseif opt.id == "thought_level" or opt.category == "thought_level" then
				s.saved_thought = value
			end
			sync_status(s, cx)
			pcall(function()
				cx:save()
			end)
			schedule_render(s, cx, true)
			if label_hint then
				cx:toast("info", opt.name .. ": " .. label_hint)
			end
			if on_done then
				on_done(true)
			end
		end)
	elseif config_id == "mode" then
		client:set_mode(sid, value, function(_res, err)
			if s.client ~= client or s.session_gen ~= gen or s.session_id ~= sid then
				if on_done then
					on_done(false)
				end
				return
			end
			if err then
				cx:toast("error", "Failed to set mode", format_rpc_error(err))
				if on_done then
					on_done(false)
				end
				return
			end
			s.current_mode_id = value
			s.saved_mode = value
			sync_status(s, cx)
			pcall(function()
				cx:save()
			end)
			schedule_render(s, cx, true)
			if on_done then
				on_done(true)
			end
		end)
	elseif on_done then
		on_done(false)
	end
end

local function cycle_config_option(s: ChatState, cx: BlockCx, config_id: string)
	local opt = state_mod.get_config_option(s, config_id)
	if opt and #opt.options > 1 then
		local cur_idx = 1
		for idx, ch in ipairs(opt.options) do
			if ch.value == opt.currentValue then
				cur_idx = idx
				break
			end
		end
		-- If leaving Full Access (--dangerously-skip-permissions) via Shift+Tab, clear skip_permissions & reconnect!
		if config_id == "mode" and s.prefs.skip_permissions then
			local target_choice = opt.options[cur_idx] or opt.options[1]
			s.prefs.skip_permissions = false
			s.prefs.default_mode = target_choice.value
			s.saved_mode = target_choice.value
			config.save_prefs(s.prefs)
			s.pending_launch_resume = s.session_id
			cx:toast("info", "Exited Full Access → " .. target_choice.name .. " (reconnecting agy…)")
			connect_acp(s, cx)
			return
		end
		local next_choice = opt.options[(cur_idx % #opt.options) + 1]
		set_config_value(s, cx, opt.id, next_choice.value, next_choice.name)
	elseif config_id == "mode" and #s.modes > 1 then
		local cur_idx = 1
		for idx, m in ipairs(s.modes) do
			if m.id == s.current_mode_id then
				cur_idx = idx
				break
			end
		end
		if s.prefs.skip_permissions then
			local target_m = s.modes[cur_idx] or s.modes[1]
			s.prefs.skip_permissions = false
			s.prefs.default_mode = target_m.id
			s.saved_mode = target_m.id
			config.save_prefs(s.prefs)
			s.pending_launch_resume = s.session_id
			cx:toast("info", "Exited Full Access → " .. target_m.name .. " (reconnecting agy…)")
			connect_acp(s, cx)
			return
		end
		local next_m = s.modes[(cur_idx % #s.modes) + 1]
		set_config_value(s, cx, "mode", next_m.id, next_m.name)
	elseif config_id == "thought_level" then
		cx:toast("info", "Current model uses a fixed thinking level")
	end
end

--- Leaves the current session: cancels all pending permissions and any running turn,
--- so `agy` isn't left waiting, and marks it left so its late updates and reply are ignored.
local function leave_session(s: ChatState)
	local sid = s.session_id
	local client = s.client
	local perms = state_mod.clear_permissions(s)
	if client and client.alive then
		for _, perm in ipairs(perms) do
			client:respond(perm.rpc_id, { outcome = { outcome = "cancelled" } })
		end
	end
	if not sid then
		return
	end
	s.left_sessions[sid] = true
	if client and client.alive and s.phase == "working" then
		client:session_cancel(sid)
	end
end

cancel_active_turn = function(s: ChatState, cx: BlockCx)
	local client = s.client
	local sid = s.session_id
	if not client or not client.alive or not sid then
		return
	end
	local perms = state_mod.clear_permissions(s)
	for _, perm in ipairs(perms) do
		client:respond(perm.rpc_id, { outcome = { outcome = "cancelled" } })
	end
	client:session_cancel(sid)
	s.phase_detail = "Stopping…"
	sync_status(s, cx)
	cx:toast("info", "Stopping Antigravity…")
	schedule_render(s, cx, true)
end

fork_active_session = function(s: ChatState, cx: BlockCx, target_sid: string?, target_cwd: string?)
	local client = s.client
	local sid = target_sid or s.session_id
	if not client or not client.alive or not sid or sid == "" then
		cx:toast("error", "No active Antigravity session to fork")
		return
	end
	if s.phase == "working" then
		cx:toast("info", "Wait for the current turn to finish before forking")
		return
	end
	local cwd_use = if target_cwd and target_cwd ~= "" then util.normalize_path(target_cwd) else s.cwd
	local gen = s.session_gen
	s.overlay = "none"
	s.overlay_filter = ""
	s.overlay_filter_cursor = 0
	s.phase = "loading_session"
	s.phase_detail = "Forking session…"
	sync_status(s, cx)
	schedule_render(s, cx, true)

	client:session_fork(sid, cwd_use, function(res, err)
		if s.client ~= client or s.session_gen ~= gen then
			return
		end
		if err or type(res) ~= "table" or type(res.sessionId) ~= "string" then
			s.phase = "ready"
			s.phase_detail = "Ready"
			cx:toast("error", "Couldn't fork session", format_rpc_error(err or "session/fork failed"))
			sync_status(s, cx)
			schedule_render(s, cx, true)
			return
		end
		local new_sid = res.sessionId :: string
		if target_sid and target_sid ~= s.session_id then
			-- Forked a different session from /sessions: load its transcript cleanly
			load_session_by_id(s, cx, new_sid, cwd_use)
			cx:toast("success", "Forked session into a new branch")
			return
		end
		if s.session_id and s.session_id ~= new_sid then
			s.left_sessions[s.session_id] = true
			client:session_close(s.session_id, nil)
		end
		state_mod.apply_session_metadata(s, res)
		s.session_id = new_sid
		s.ide_readonly_session = false
		s.fork_reason = nil
		s.phase = "ready"
		s.phase_detail = "Ready"
		state_mod.add_notice(s, "Forked conversation into branch " .. string.sub(new_sid, 1, 8))
		sync_status(s, cx)
		pcall(function()
			cx:save()
		end)
		cx:toast("success", "Forked session into a new branch")
		schedule_render(s, cx, true)
		sync_focus(s, cx, true)
	end)
end

local function start_new_session(s: ChatState, cx: BlockCx)
	local client = s.client
	if not client or not client.alive then
		connect_acp(s, cx)
		return
	end
	flush_draft_save(s)
	if s.session_id then
		local old_id = s.session_id
		leave_session(s)
		client:session_close(old_id, nil)
	end
	s.session_gen += 1
	local gen = s.session_gen
	state_mod.clear_transcript(s)
	s.session_id = nil
	s.is_replaying = false
	if s.overlay ~= "settings" then
		s.overlay = "none"
	end
	s.phase = "initializing"
	s.phase_detail = "Starting new session…"
	sync_status(s, cx)
	schedule_render(s, cx, true)

	client:session_new(s.cwd, {}, function(res, err)
		if s.client ~= client or s.session_gen ~= gen then
			return
		end
		if err then
			if not client.alive then
				return
			end
			if is_auth_error(err) then
				s.phase = "auth_required"
				s.phase_detail = "Authentication required"
				s.overlay = "auth"
			else
				s.phase = "error"
				s.phase_detail = format_rpc_error(err)
			end
			sync_status(s, cx)
			schedule_render(s, cx, true)
			return
		end
		state_mod.apply_session_metadata(s, res)
		if s.input_text == "" then
			local restored = config.load_draft(s.session_id, s.cwd)
			if restored ~= "" then
				s.input_text = restored
				s.input_cursor = #restored
				s.input_anchor = nil
				state_mod.sync_autocomplete(s)
			end
		end
		s.phase = "ready"
		s.phase_detail = "Ready"
		apply_saved_session_prefs(s, cx)
		sync_status(s, cx)
		pcall(function()
			cx:save()
		end)
		fetch_sessions_list(s, cx, true)
		schedule_render(s, cx, true)
		sync_focus(s, cx, true)

		if s.pending_open_sessions then
			s.pending_open_sessions = false
			s.overlay = "sessions"
			s.overlay_filter = ""
			s.overlay_index = 1
			fetch_sessions_list(s, cx, false)
			schedule_render(s, cx, true)
		elseif s.pending_launch_prompt and s.pending_launch_prompt ~= "" then
			local p = s.pending_launch_prompt
			s.pending_launch_prompt = nil
			local atts = util.clone_array(s.attachments)
			s.attachments = {}
			send_prompt_blocks(s, cx, p, atts)
		end
	end)
end

load_session_by_id = function(s: ChatState, cx: BlockCx, session_id: string, cwd: string?)
	local client = s.client
	if not client or not client.alive then
		s.pending_launch_resume = session_id
		connect_acp(s, cx)
		return
	end
	-- Save any unsent draft for the session we're leaving before switching!
	if s.session_id and s.session_id ~= session_id then
		flush_draft_save(s)
		s.input_text = ""
		s.input_cursor = 0
		s.input_anchor = nil
		s.input_preferred_col = nil
	end
	local prev_sid = s.session_id
	if prev_sid ~= session_id then
		leave_session(s)
		if prev_sid and prev_sid ~= "" then
			client:session_close(prev_sid, nil)
		end
	end
	s.session_gen += 1
	local gen = s.session_gen
	s.session_id = nil
	s.left_sessions[session_id] = nil
	local target_cwd = if cwd and cwd ~= "" then util.normalize_path(cwd) else s.cwd
	state_mod.clear_transcript(s)
	if s.overlay ~= "settings" then
		s.overlay = "none"
	end
	s.phase = "loading_session"
	s.phase_detail = "Loading session history…"
	s.is_replaying = true
	sync_status(s, cx)
	schedule_render(s, cx, true)

	local function restore_target_draft()
		if s.input_text == "" then
			local restored = config.load_draft(session_id, target_cwd)
			if restored ~= "" then
				s.input_text = restored
				s.input_cursor = #restored
				s.input_anchor = nil
				state_mod.sync_autocomplete(s)
			end
		end
	end

	client:session_load(session_id, target_cwd, {}, function(res, err)
		if s.client ~= client or s.session_gen ~= gen then
			return
		end
		s.is_replaying = false
		if err then
			-- If the agy child exited mid-load, let on_exit surface disconnected cleanly instead of looping
			if not client.alive then
				return
			end
			-- Fallback to session/resume if session/load fails
			client:session_resume(session_id, target_cwd, function(rres, rerr)
				if s.client ~= client or s.session_gen ~= gen then
					return
				end
				if rerr then
					if not client.alive then
						return
					end
					s.pending_launch_prompt = nil
					local load_err_msg = format_rpc_error(err)
					cx:toast("error", "Couldn't load session " .. string.sub(session_id, 1, 8), load_err_msg)
					start_new_session(s, cx)
					return
				end
				state_mod.apply_session_metadata(s, rres)
				s.session_id = session_id
				s.cwd = target_cwd
				local loaded = if #s.turns == 0 then transcript_fallback.load_if_available(s, cx, session_id) else #s.turns
				if loaded > 0 then
					s.ide_readonly_session = true
					s.fork_reason = "ide"
				else
					state_mod.add_notice(s, "Resumed session " .. session_id .. " (earlier history wasn't replayed).")
				end
				restore_target_draft()
				s.phase = "ready"
				s.phase_detail = "Ready"
				sync_status(s, cx)
				pcall(function()
					cx:save()
				end)
				schedule_render(s, cx, true)
				sync_focus(s, cx, true)

				if s.pending_launch_prompt and s.pending_launch_prompt ~= "" then
					local p = s.pending_launch_prompt
					s.pending_launch_prompt = nil
					local atts = util.clone_array(s.attachments)
					s.attachments = {}
					send_prompt_blocks(s, cx, p, atts)
				end
			end)
			return
		end
		state_mod.finish_assistant_turn(s, nil)
		state_mod.apply_session_metadata(s, res)
		s.session_id = session_id
		s.cwd = target_cwd
		-- Fallback: Antigravity IDE sessions succeed in `session/load` with 0 ACP replay notifications;
		-- hydrate transcript from Antigravity's local `~/.gemini/antigravity/brain/<id>` log if present.
		if #s.turns == 0 then
			local loaded = transcript_fallback.load_if_available(s, cx, session_id)
			if loaded > 0 then
				s.ide_readonly_session = true
				s.fork_reason = "ide"
			end
		end
		restore_target_draft()
		s.phase = "ready"
		s.phase_detail = "Ready"
		sync_status(s, cx)
		pcall(function()
			cx:save()
		end)
		schedule_render(s, cx, true)
		sync_focus(s, cx, true)

		if s.pending_launch_prompt and s.pending_launch_prompt ~= "" then
			local p = s.pending_launch_prompt
			s.pending_launch_prompt = nil
			local atts = util.clone_array(s.attachments)
			s.attachments = {}
			send_prompt_blocks(s, cx, p, atts)
		end
	end)
end

fetch_sessions_list = function(s: ChatState, cx: BlockCx, for_welcome_only: boolean, append_cursor: string?)
	local client = s.client
	if not client or not client.alive then
		return
	end
	if for_welcome_only then
		-- Targeted 1-page cwd fetch for Welcome screen; never clobbers a full `/sessions` list
		client:session_list(s.cwd, nil, function(res, err)
			if s.client ~= client or err or type(res) ~= "table" or type(res.sessions) ~= "table" then
				return
			end
			local recent_cwd: { state_mod.SessionSummary } = {}
			local seen: { [string]: boolean } = {}
			for _, item in ipairs(res.sessions) do
				if type(item) == "table" and type(item.sessionId) == "string" and not seen[item.sessionId] then
					seen[item.sessionId] = true
					local norm_cwd = util.normalize_path(if type(item.cwd) == "string" then item.cwd else "")
					if norm_cwd == "" or util.same_path(norm_cwd, s.cwd) then
						table.insert(recent_cwd, {
							session_id = item.sessionId,
							cwd = if norm_cwd ~= "" then norm_cwd else s.cwd,
							title = if type(item.title) == "string" then item.title else "",
							updated_at = if type(item.updatedAt) == "string" then item.updatedAt else "",
						})
					end
				end
			end
			table.sort(recent_cwd, function(a, b)
				return (a.updated_at or "") > (b.updated_at or "")
			end)
			while #recent_cwd > 5 do
				table.remove(recent_cwd)
			end
			s.recent_sessions = recent_cwd
			schedule_render(s, cx, true)
		end)
		return
	end

	s.sessions_fetch_gen += 1
	local fetch_gen = s.sessions_fetch_gen
	local collected: { state_mod.SessionSummary } = {}
	local seen: { [string]: boolean } = {}
	if append_cursor then
		for _, existing in ipairs(s.sessions_list) do
			seen[existing.session_id] = true
			table.insert(collected, existing)
		end
	else
		sessions_ui.clear_preview_cache()
		s.sessions_next_cursor = nil
	end
	s.sessions_loading = true
	schedule_render(s, cx, true)

	local max_pages = if append_cursor then 3 else 5

	local function fetch_page(cursor: string?, page: number)
		client:session_list(nil, cursor, function(res, err)
			if s.client ~= client or s.sessions_fetch_gen ~= fetch_gen then
				return
			end
			if err or type(res) ~= "table" or type(res.sessions) ~= "table" then
				s.sessions_loading = false
				schedule_render(s, cx, true)
				return
			end
			for _, item in ipairs(res.sessions) do
				if type(item) == "table" and type(item.sessionId) == "string" and not seen[item.sessionId] then
					seen[item.sessionId] = true
					local norm_cwd = util.normalize_path(if type(item.cwd) == "string" then item.cwd else "")
					table.insert(collected, {
						session_id = item.sessionId,
						cwd = norm_cwd,
						title = if type(item.title) == "string" then item.title else "",
						updated_at = if type(item.updatedAt) == "string" then item.updatedAt else "",
					})
				end
			end
			local next_cur = if type(res.nextCursor) == "string" and res.nextCursor ~= "" then res.nextCursor else nil
			if next_cur and page < max_pages and client.alive then
				fetch_page(next_cur, page + 1)
				return
			end
			s.sessions_loading = false
			s.sessions_list = collected
			s.sessions_next_cursor = next_cur
			-- Also refresh recent_sessions for current folder from full list
			local recent_cwd: { state_mod.SessionSummary } = {}
			for _, item in ipairs(collected) do
				if util.same_path(item.cwd, s.cwd) then
					table.insert(recent_cwd, item)
				end
			end
			table.sort(recent_cwd, function(a, b)
				return (a.updated_at or "") > (b.updated_at or "")
			end)
			while #recent_cwd > 5 do
				table.remove(recent_cwd)
			end
			s.recent_sessions = recent_cwd
			schedule_render(s, cx, true)
		end)
	end

	fetch_page(append_cursor, 1)
end

local BINARY_EXTS: { [string]: boolean } = {
	exe = true, dll = true, so = true, dylib = true, bin = true,
	zip = true, tar = true, gz = true, ["7z"] = true, rar = true,
	pdf = true, png = true, jpg = true, jpeg = true, gif = true, webp = true, ico = true, bmp = true,
	mp3 = true, wav = true, mp4 = true, mov = true, mkv = true, webm = true,
	db = true, sqlite = true, sqlite3 = true, wasm = true, class = true, jar = true,
	woff = true, woff2 = true, ttf = true, otf = true,
}

local function looks_binary(path: string, content: string): boolean
	local ext = string.lower(string.match(path, "%.([A-Za-z0-9]+)$") or "")
	if BINARY_EXTS[ext] then
		return true
	end
	local sample = if #content > 8192 then string.sub(content, 1, 8192) else content
	return string.find(sample, "\0", 1, true) ~= nil
end

--- Builds ACP prompt content blocks from user text + attached @files + positional [Image #N] blocks.
local function build_prompt_blocks(
	s: ChatState,
	text: string,
	attachments: { string },
	images: { state_mod.ImageAttachment }?
): { any }
	local blocks: { any } = {}
	local max_bytes = (s.prefs.max_attach_kb or 512) * 1024
	for _, abs_path in ipairs(attachments) do
		local ok, content = pcall(tern.fs.read, abs_path, max_bytes)
		if ok and type(content) == "string" and not looks_binary(abs_path, content) then
			table.insert(blocks, {
				type = "resource",
				resource = {
					uri = util.path_to_uri(abs_path),
					mimeType = "text/plain",
					text = content,
				},
			})
		else
			-- Fallback to a resource_link if binary or oversize (tern.fs.read rejects files > max_bytes)
			table.insert(blocks, {
				type = "resource_link",
				uri = util.path_to_uri(abs_path),
				name = util.display_path(abs_path, s.cwd),
			})
		end
	end

	-- Index attached images by their positional `#N` number
	local img_by_idx: { [number]: state_mod.ImageAttachment } = {}
	local used_idx: { [number]: boolean } = {}
	if images then
		for _, img in ipairs(images) do
			img_by_idx[img.index] = img
		end
	end

	if images and #images > 0 then
		local segs = composer_edit.parse_positional_segments(text)
		for _, seg in ipairs(segs) do
			if seg.kind == "text" then
				if seg.text ~= "" then
					table.insert(blocks, { type = "text", text = seg.text })
				end
			elseif seg.kind == "image" then
				local img = img_by_idx[seg.index]
				if img then
					used_idx[seg.index] = true
					table.insert(blocks, { type = "text", text = seg.raw })
					table.insert(blocks, {
						type = "image",
						data = img.b64,
						mimeType = img.mime,
					})
				else
					table.insert(blocks, { type = "text", text = seg.raw })
				end
			end
		end
		-- Append any attached image whose token was edited out of the text so it is still included
		for _, img in ipairs(images) do
			if not used_idx[img.index] then
				table.insert(blocks, {
					type = "image",
					data = img.b64,
					mimeType = img.mime,
				})
			end
		end
	else
		table.insert(blocks, {
			type = "text",
			text = text,
		})
	end

	return blocks
end

drain_queue = function(s: ChatState, cx: BlockCx)
	if s.phase ~= "ready" or #s.queued_prompts == 0 then
		return
	end
	local next_item = table.remove(s.queued_prompts, 1)
	if next_item then
		send_prompt_blocks(s, cx, next_item.text, next_item.attachments, next_item.images)
	end
end

local function build_continuation_preamble(s: ChatState): string
	-- Build a compact recap of recent prior turns (excluding the newly appended current user turn)
	local lines: { string } = {}
	local total_chars = 0
	local max_chars = 14000
	local last_idx = math.max(0, #s.turns - 1)
	local start_idx = math.max(1, last_idx - 11)
	for i = start_idx, last_idx do
		local t = s.turns[i]
		if t and (t.role == "user" or t.role == "assistant") then
			local body = util.trim(t.text or "")
			if body ~= "" then
				if #body > 2200 then
					body = util.utf8_prefix_bytes(body, 2200) .. "… [truncated]"
				end
				local prefix = if t.role == "user" then "User: " else "Assistant: "
				local entry = prefix .. body
				if total_chars + #entry > max_chars then
					break
				end
				table.insert(lines, entry)
				total_chars += #entry
			end
		end
	end
	if #lines == 0 then
		return ""
	end
	local header = if s.fork_reason == "rewind"
		then "Continuing a rewound conversation in a new ACP CLI session. Recent transcript:"
		else "Continuing an Antigravity IDE conversation in a new ACP CLI session. Recent transcript:"
	return "<prior_conversation>\n"
		.. header .. "\n\n"
		.. table.concat(lines, "\n\n")
		.. "\n</prior_conversation>\n\n"
end

local function is_trajectory_not_found(err: any): boolean
	local msg = string.lower(format_rpc_error(err))
	return string.find(msg, "trajectory not found", 1, true) ~= nil
end

send_prompt_blocks = function(
	s: ChatState,
	cx: BlockCx,
	text: string,
	attachments: { string },
	images: { state_mod.ImageAttachment }?,
	skip_history: boolean?
): boolean
	local client = s.client
	local sid = s.session_id
	if not client or not client.alive or not sid then
		cx:toast("error", "Antigravity is not connected", "Run /reconnect to restart")
		return false
	end
	local gen = s.session_gen

	-- Queue cleanly if a turn is already running
	if s.phase == "working" then
		if not s.prefs.queue_while_busy then
			cx:toast("info", "Wait for the current turn to finish", "Or enable Queue Follow-ups in /settings")
			return false
		end
		table.insert(s.queued_prompts, {
			id = state_mod.next_id(s, "q"),
			text = text,
			attachments = attachments,
			images = if images and #images > 0 then util.clone_array(images) else nil,
		})
		schedule_render(s, cx, true)
		return true
	end

	s.gen_chars = 0
	s.gen_started_at = nil
	s.turn_output_chars = 0
	s.turn_thought_chars = 0
	s.last_prompt_text = text
	if not skip_history then
		s.history = config.push_history(text)
	end
	s.history_index = nil
	s.history_draft = ""
	state_mod.add_user_turn(s, text, attachments, nil, images)
	s.phase = "working"
	s.phase_detail = "Thinking…"
	sync_status(s, cx)
	schedule_render(s, cx, true)

	local blocks = build_prompt_blocks(s, text, attachments, images)

	local dispatch_prompt: (target_sid: string, prompt_blocks: { any }, allow_fork: boolean) -> ()
	local function fork_and_send()
		local reason = s.fork_reason or "ide"
		s.phase_detail = if reason == "rewind"
			then "Branching rewound conversation…"
			else "Continuing in new CLI trajectory…"
		sync_status(s, cx)
		schedule_render(s, cx, true)
		local old_sid = s.session_id
		client:session_new(s.cwd, {}, function(nres, nerr)
			if s.client ~= client or s.session_gen ~= gen or s.left_sessions[sid] then
				return
			end
			if nerr or type(nres) ~= "table" or type(nres.sessionId) ~= "string" then
				s.phase = "ready"
				s.phase_detail = "Ready"
				state_mod.add_error(s, "Failed to continue session: " .. format_rpc_error(nerr or "session/new failed"), text, attachments, images)
				sync_status(s, cx)
				schedule_render(s, cx, true)
				return
			end
			if old_sid and old_sid ~= nres.sessionId then
				s.left_sessions[old_sid] = true
				client:session_close(old_sid, nil)
			end
			state_mod.apply_session_metadata(s, nres)
			local new_sid = nres.sessionId :: string
			s.session_id = new_sid
			s.ide_readonly_session = false
			s.usage_used = 0
			s.auto_compacted_at_usage = 0
			s.auto_compact_last_attempt_at = 0
			pcall(function()
				cx:save()
			end)
			cx:toast(
				"info",
				if reason == "rewind"
					then "Branched rewound conversation into a new trajectory"
					else "Continued Antigravity IDE session in a new CLI trajectory"
			)

			local preamble = build_continuation_preamble(s)
			s.fork_reason = nil
			local forked_blocks: { any } = {}
			if preamble ~= "" then
				table.insert(forked_blocks, { type = "text", text = preamble })
			end
			for _, b in ipairs(blocks) do
				table.insert(forked_blocks, b)
			end
			-- Wait for saved model/effort/mode prefs to land on the new session before sending the prompt!
			apply_saved_session_prefs(s, cx, function()
				if s.client ~= client or s.session_gen ~= gen or s.session_id ~= new_sid then
					return
				end
				s.phase_detail = "Thinking…"
				sync_status(s, cx)
				schedule_render(s, cx, true)
				dispatch_prompt(new_sid, forked_blocks, false)
			end)
		end)
	end

	dispatch_prompt = function(target_sid: string, prompt_blocks: { any }, allow_fork: boolean)
		client:session_prompt(target_sid, prompt_blocks, function(res, err)
			-- The pane moved to another session or reconnected while this turn ran; ignore stale reply.
			if s.client ~= client or s.session_gen ~= gen or s.left_sessions[target_sid] then
				return
			end
			state_mod.clear_permissions(s)
			if err then
				if allow_fork and is_trajectory_not_found(err) then
					fork_and_send()
					return
				end
				state_mod.finish_assistant_turn(s, "error")
				local msg = format_rpc_error(err)
				if is_auth_error(err) then
					s.phase = "auth_required"
					s.phase_detail = msg
					s.overlay = "auth"
				else
					s.phase = "ready"
					s.phase_detail = "Ready"
					state_mod.add_error(s, msg, text, attachments, images)
				end
				sync_status(s, cx)
				schedule_render(s, cx, true)
				return
			end

			local stop_reason = if type(res) == "table" and type(res.stopReason) == "string" then res.stopReason else "end_turn"
			state_mod.finish_assistant_turn(s, stop_reason)
			s.phase = "ready"
			s.phase_detail = "Ready"

			-- Emit "done" status so Tern's turn-finished notification fires when backgrounded
			pcall(function()
				cx:status("done", { msg = s.session_title or "Reply complete" })
			end)
			config.publish_pane_summary({
				pane = s.pane,
				session_id = s.session_id,
				title = s.session_title or "Antigravity",
				cwd = s.cwd,
				state = "idle",
				model = state_mod.current_option_label(s, "model", "Antigravity"),
				mode = state_mod.current_mode_label(s),
				updated_at = tern.now(),
			})
			pcall(function()
				cx:save()
			end)
			schedule_render(s, cx, true)

			-- Plugin-side early auto-compaction (clamped to 90% of context window for 200K models too!)
			local compact_limit = s.prefs.auto_compact_tokens or 0
			local mopt = state_mod.get_config_option(s, "model")
			local ctx_size = if s.usage_size > 0 then s.usage_size else pricing.context_for_model(if mopt then mopt.currentValue else nil)
			local effective_limit = if compact_limit > 0
				then math.min(compact_limit, math.floor(ctx_size * 0.90))
				else 0
			local was_compact = string.lower(util.trim(text)) == "/compact"
				or string.sub(string.lower(util.trim(text)), 1, 9) == "/compact "
			local now_ms = tern.now()
			if
				not was_compact
				and stop_reason ~= "cancelled"
				and effective_limit > 0
				and s.usage_used >= effective_limit
				and s.usage_used > s.auto_compacted_at_usage
				and (now_ms - s.auto_compact_last_attempt_at) >= 60000
				and #s.queued_prompts == 0
			then
				s.auto_compacted_at_usage = s.usage_used
				s.auto_compact_last_attempt_at = now_ms
				cx:toast(
					"info",
					string.format("Context reached %s — auto-compacting via /compact…", util.format_tokens(s.usage_used))
				)
				send_prompt_blocks(s, cx, "/compact", {}, nil, true)
				return
			end

			-- Never auto-drain queued follow-ups right after the user explicitly cancelled a turn!
			if stop_reason ~= "cancelled" then
				drain_queue(s, cx)
			end
		end)
	end

	if s.ide_readonly_session then
		fork_and_send()
	else
		dispatch_prompt(sid, blocks, true)
	end
	return true
end

local function answer_permission(s: ChatState, cx: BlockCx, option_index: number?)
	local perm = state_mod.pop_permission(s)
	local client = s.client
	if not perm or not client then
		return
	end
	if option_index and perm.options[option_index] then
		local opt = perm.options[option_index]
		client:respond(perm.rpc_id, {
			outcome = {
				outcome = "selected",
				optionId = opt.optionId,
			},
		})
	else
		client:respond(perm.rpc_id, {
			outcome = {
				outcome = "cancelled",
			},
		})
	end
	s.phase_detail = if s.pending_permission then "Waiting for approval…" else "Working…"
	sync_status(s, cx)
	schedule_render(s, cx, true)
end

connect_acp = function(s: ChatState, cx: BlockCx)
	if s.client then
		s.client:stop()
	end
	s.session_gen += 1
	local gen = s.session_gen
	s.phase = "starting"
	s.phase_detail = "Launching Antigravity ACP…"
	state_mod.clear_permissions(s)
	state_mod.finish_assistant_turn(s, "cancelled")
	s.left_sessions = {}
	s.stderr_tail = {}
	sync_status(s, cx)
	schedule_render(s, cx, true)

	local exe = config.find_agy_executable(s.prefs)
	local client: acp.Client
	client = acp.new({
		on_notification = function(method: string, params: any)
			-- A replaced `agy` process (after /reconnect) can still deliver a few late lines.
			if s.client ~= client then
				return
			end
			if method == "session/update" and type(params) == "table" then
				if type(params.sessionId) == "string" then
					if s.left_sessions[params.sessionId] then
						return
					end
					if s.session_id and s.phase ~= "loading_session" and params.sessionId ~= s.session_id then
						return
					end
				end
				local urgent = state_mod.apply_session_update(s, params.update, cx)
				if type(params.update) == "table" and params.update.sessionUpdate == "tool_call" then
					s.phase_detail = "Running " .. tostring(params.update.name or params.update.kind or "tool") .. "…"
					sync_status(s, cx)
				elseif type(params.update) == "table" and params.update.sessionUpdate == "session_info_update" then
					sync_status(s, cx)
					pcall(function()
						cx:save()
					end)
				end
				schedule_render(s, cx, urgent)
			end
		end,
		on_request = function(id: any, method: string, params: any)
			if s.client ~= client then
				return
			end
			if method == "session/request_permission" then
				local psid = if type(params) == "table" then params.sessionId else nil
				if type(psid) == "string" and (s.left_sessions[psid] or (s.session_id and psid ~= s.session_id)) then
					client:respond(id, { outcome = { outcome = "cancelled" } })
					return
				end
				state_mod.enqueue_permission(s, state_mod.parse_permission_request(id, params, s.cwd))
				sync_status(s, cx)
				schedule_render(s, cx, true)
			else
				-- Gracefully decline unsupported server->client methods (e.g. fs/terminal when disabled)
				client:respond(id, nil, { code = -32601, message = "Method not supported by tern-antigravity: " .. method })
			end
		end,
		on_stderr = function(line: string)
			if s.client ~= client then
				return
			end
			table.insert(s.stderr_tail, line)
			while #s.stderr_tail > 20 do
				table.remove(s.stderr_tail, 1)
			end
		end,
		on_exit = function(status: number, stderr: string)
			if s.client ~= client then
				return
			end
			state_mod.clear_permissions(s)
			state_mod.finish_assistant_turn(s, "disconnected")
			s.phase = "disconnected"
			local detail = string.format("agy acp exited (%d)", status)
			if stderr ~= "" then
				detail ..= ": " .. util.truncate(stderr, 180)
			elseif #s.stderr_tail > 0 then
				detail ..= ": " .. util.truncate(s.stderr_tail[#s.stderr_tail], 180)
			end
			s.phase_detail = detail
			sync_status(s, cx)
			schedule_render(s, cx, true)
		end,
	}, s.prefs.max_log_entries)

	s.client = client
	local ok, err = client:start({
		executable = exe,
		cwd = s.cwd,
		extra_dirs = s.extra_dirs,
		skip_permissions = s.prefs.skip_permissions,
		sandbox_mode = s.prefs.sandbox_mode,
		disable_telemetry = s.prefs.disable_telemetry,
		include_default_customizations = s.prefs.include_default_customizations,
		process_per_session = s.prefs.process_per_session,
		max_log_entries = s.prefs.max_log_entries,
	})
	if not ok then
		s.phase = "error"
		s.phase_detail = "Failed to spawn `" .. exe .. " acp`: " .. tostring(err)
		sync_status(s, cx)
		schedule_render(s, cx, true)
		return
	end

	s.phase = "initializing"
	s.phase_detail = "Initializing ACP handshake…"
	sync_status(s, cx)
	schedule_render(s, cx, true)

	client:initialize(function(res, init_err)
		if s.client ~= client or s.session_gen ~= gen then
			return
		end
		if init_err then
			s.phase = "error"
			s.phase_detail = "ACP initialize failed: " .. format_rpc_error(init_err)
			sync_status(s, cx)
			schedule_render(s, cx, true)
			return
		end
		if type(res) == "table" then
			if type(res.agentInfo) == "table" then
				s.agent_name = if type(res.agentInfo.name) == "string" then res.agentInfo.name else "Antigravity"
				s.agent_version = if type(res.agentInfo.version) == "string" then res.agentInfo.version else ""
			end
			s.capabilities = res.agentCapabilities
			if type(res.authMethods) == "table" then
				local methods: { { id: string, name: string, description: string? } } = {}
				for _, m in ipairs(res.authMethods) do
					if type(m) == "table" and type(m.id) == "string" then
						table.insert(methods, {
							id = m.id,
							name = if type(m.name) == "string" then m.name else m.id,
							description = if type(m.description) == "string" then m.description else nil,
						})
					end
				end
				s.auth_methods = methods
			end
		end

		if s.pending_launch_resume and s.pending_launch_resume ~= "" then
			local target = s.pending_launch_resume
			s.pending_launch_resume = nil
			load_session_by_id(s, cx, target, s.cwd)
		else
			start_new_session(s, cx)
		end
	end)
end

-- ============================================================================
-- Composer submission & slash command wiring
-- ============================================================================

local function init_switch_overlay_state(s: ChatState)
	s.switch_scope = "all"
	s.overlay_filter = ""
	s.overlay_filter_cursor = 0
	local topt = state_mod.get_config_option(s, "thought_level")
	s.model_selected_thought = if topt and topt.currentValue ~= "" then topt.currentValue else nil
	local mopt = state_mod.get_config_option(s, "model")
	s.switch_selected_id = if mopt and mopt.currentValue ~= "" then mopt.currentValue else nil
	local flat = model_ui.switcher_flat(s)
	s.overlay_index = 1
	for idx, entry in ipairs(flat) do
		if entry.value == s.switch_selected_id or entry.is_current then
			s.overlay_index = idx
			s.switch_selected_id = entry.value
			break
		end
	end
end

local FULL_ACCESS_ALIASES: { [string]: boolean } = {
	["full"] = true,
	["full-access"] = true,
	["full access"] = true,
	["full_access"] = true,
	["bypass"] = true,
	["skip"] = true,
	["skip-permissions"] = true,
	["dangerously-skip-permissions"] = true,
}

local function build_command_actions(s: ChatState, cx: BlockCx): commands.CommandActions
	return {
		new_session = function()
			start_new_session(s, cx)
		end,
		fork_session = function()
			fork_active_session(s, cx, nil, nil)
		end,
		open_sessions = function()
			s.overlay = "sessions"
			s.overlay_filter = ""
			s.overlay_filter_cursor = 0
			s.overlay_index = 1
			fetch_sessions_list(s, cx, false)
			schedule_render(s, cx, true)
		end,
		load_session = function(session_id: string, cwd: string?)
			load_session_by_id(s, cx, session_id, cwd)
		end,
		open_overlay = function(kind: state_mod.OverlayKind)
			s.overlay = kind
			s.overlay_filter = ""
			s.overlay_filter_cursor = 0
			s.overlay_index = 1
			s.settings_dropdown = nil
			s.settings_dd_index = 1
			if kind == "sessions" then
				fetch_sessions_list(s, cx, false)
			elseif kind == "switch" then
				init_switch_overlay_state(s)
			elseif kind == "settings" or kind == "context" then
				refresh_agents_md_size(s)
			end
			schedule_render(s, cx, true)
		end,
		set_model_by_query = function(query: string)
			local opt = state_mod.get_config_option(s, "model")
			if not opt then
				cx:toast("error", "No models available")
				return
			end
			local best: state_mod.ConfigSelectOption? = nil
			local best_sc = -100000
			for _, ch in ipairs(opt.options) do
				local sc = util.fuzzy_score(ch.name .. " " .. ch.value, query)
				if sc and sc > best_sc then
					best_sc = sc
					best = ch
				end
			end
			if best then
				set_config_value(s, cx, opt.id, best.value, best.name)
			else
				cx:toast("error", "No model matching \"" .. query .. "\"")
			end
		end,
		set_thought_by_query = function(query: string)
			local opt = state_mod.get_config_option(s, "thought_level")
			if not opt then
				cx:toast("error", "Current model does not expose thinking levels")
				return
			end
			local best: state_mod.ConfigSelectOption? = nil
			local best_sc = -100000
			for _, ch in ipairs(opt.options) do
				local sc = util.fuzzy_score(ch.name .. " " .. ch.value, query)
				if sc and sc > best_sc then
					best_sc = sc
					best = ch
				end
			end
			if best then
				set_config_value(s, cx, opt.id, best.value, best.name)
				return
			end
			cx:toast("error", "No thinking level matching \"" .. query .. "\"")
		end,
		set_mode_by_query = function(query: string)
			-- Never trigger `--dangerously-skip-permissions` on loose subsequence matches (like `/mode ask` or `/mode d`)!
			local low_q = string.lower(util.trim(query))
			if FULL_ACCESS_ALIASES[low_q] then
				s.prefs.skip_permissions = true
				config.save_prefs(s.prefs)
				cx:toast("info", "Switching to Full Access (--dangerously-skip-permissions)…")
				s.pending_launch_resume = s.session_id
				connect_acp(s, cx)
				return
			end
			local opt = state_mod.get_config_option(s, "mode")
			local matched_val: string? = nil
			local matched_name: string? = nil
			local best_sc = -100000
			if opt and #opt.options > 0 then
				for _, ch in ipairs(opt.options) do
					local sc = util.fuzzy_score(ch.name .. " " .. ch.value, query)
					if sc and sc > best_sc then
						best_sc = sc
						matched_val = ch.value
						matched_name = ch.name
					end
				end
			else
				for _, m in ipairs(s.modes) do
					local sc = util.fuzzy_score(m.name .. " " .. m.id, query)
					if sc and sc > best_sc then
						best_sc = sc
						matched_val = m.id
						matched_name = m.name
					end
				end
			end
			if matched_val then
				if s.prefs.skip_permissions then
					s.prefs.skip_permissions = false
					s.saved_mode = matched_val
					config.save_prefs(s.prefs)
					cx:toast("info", "Leaving Full Access → " .. (matched_name or matched_val))
					s.pending_launch_resume = s.session_id
					connect_acp(s, cx)
				else
					set_config_value(s, cx, "mode", matched_val, matched_name)
				end
				return
			end
			cx:toast("error", "No approval mode matching \"" .. query .. "\"")
		end,
		attach_image = function(path: string?)
			if path and path ~= "" then
				if not attach_image_from_path(s, cx, path) then
					cx:toast("error", "Image not found or unsupported format", path)
				end
			else
				attach_clipboard_image(s, cx, false)
			end
		end,
		toggle_thoughts = function()
			s.all_thoughts_open = not s.all_thoughts_open
			for _, turn in ipairs(s.turns) do
				if turn.parts then
					for _, part in ipairs(turn.parts) do
						if part.kind == "thought" then
							part.collapsed = not s.all_thoughts_open
						end
					end
				end
			end
			state_mod.bump_render_rev(s)
			cx:toast("info", if s.all_thoughts_open then "Expanded all thinking blocks" else "Collapsed thinking blocks")
			schedule_render(s, cx, true)
		end,
		add_extra_dir = function(path: string)
			local norm = util.normalize_path(path)
			local ok, exists = pcall(tern.fs.exists, norm)
			if not ok or not exists then
				cx:toast("error", "Directory not found", norm)
				return
			end
			for _, existing in ipairs(s.extra_dirs) do
				if util.same_path(existing, norm) then
					cx:toast("info", "Directory already added", norm)
					return
				end
			end
			table.insert(s.extra_dirs, norm)
			pcall(function()
				cx:save()
			end)
			cx:toast("success", "Added workspace directory", norm)
			s.pending_launch_resume = s.session_id
			connect_acp(s, cx)
		end,
		reconnect = function()
			s.pending_launch_resume = s.session_id
			connect_acp(s, cx)
		end,
		copy_last_reply = function()
			for i = #s.turns, 1, -1 do
				local t = s.turns[i]
				if t.role == "assistant" then
					state_mod.materialize_turn(t)
					if t.text ~= "" then
						cx:copy(t.text)
						cx:toast("success", "Copied latest reply")
						return
					end
				end
			end
			cx:toast("info", "No assistant reply to copy yet")
		end,
		send_prompt_to_acp = function(text: string)
			local atts = util.clone_array(s.attachments)
			local imgs = util.clone_array(s.images)
			if send_prompt_blocks(s, cx, text, atts, imgs) then
				s.attachments = {}
				s.images = {}
				s.next_image_index = 1
			end
		end,
		notify = function(msg: string, level: ToastLevel?)
			cx:toast(level or "info", msg)
		end,
	}
end

local function submit_text(s: ChatState, cx: BlockCx, raw_text: string)
	local text = util.trim(raw_text)
	if text == "" and #s.attachments == 0 and #s.images == 0 then
		return
	end

	-- Local slash commands can run even while disconnected (e.g. /reconnect, /settings, /log, /help)
	if string.sub(text, 1, 1) == "/" then
		local cmd_name = string.match(text, "^/([^%s]+)")
		local is_local = cmd_name ~= nil and commands.is_plugin_command(string.lower(cmd_name))
		if not is_local then
			if not s.client or not s.client.alive or not s.session_id then
				cx:toast("error", "Antigravity is not connected", "Run /reconnect to restart")
				return
			end
			if s.phase == "working" and not s.prefs.queue_while_busy then
				cx:toast("info", "Wait for the current turn to finish", "Or enable Queue Follow-ups in /settings")
				return
			end
		end
		push_undo(s, "submit")
		s.input_text = ""
		s.input_cursor = 0
		s.input_anchor = nil
		s.input_preferred_col = nil
		s.ac_mode = "none"
		s.ac_query = ""
		s.ac_at_start = nil
		s.ac_index = 1
		flush_draft_save(s)
		commands.execute(s, text, build_command_actions(s, cx))
		schedule_render(s, cx, true)
		return
	end

	-- Validate connection & busy/queueability BEFORE wiping unsent prompt, attachments, and images!
	local atts = util.clone_array(s.attachments)
	local imgs = util.clone_array(s.images)
	if not send_prompt_blocks(s, cx, text, atts, imgs) then
		return
	end
	push_undo(s, "submit")
	s.input_text = ""
	s.input_cursor = 0
	s.input_anchor = nil
	s.input_preferred_col = nil
	s.ac_mode = "none"
	s.ac_query = ""
	s.ac_at_start = nil
	s.ac_index = 1
	s.attachments = {}
	s.images = {}
	s.next_image_index = 1
	flush_draft_save(s)
	word_predict.ingest_text(text, 4)
	schedule_render(s, cx, true)
end

-- ============================================================================
-- Autocomplete & overlay selection acceptance
-- ============================================================================

local function accept_autocomplete(s: ChatState, cx: BlockCx, index_override: number?, by_enter: boolean?): boolean
	if s.ac_mode == "slash" then
		local matches = commands.match_slash(s, s.ac_query, 10)
		local idx = math.clamp(index_override or s.ac_index, 1, math.max(1, #matches))
		local chosen = matches[idx]
		if not chosen then
			return false
		end
		push_undo(s, "autocomplete")
		s.ac_mode = "none"
		s.ac_query = ""
		s.ac_index = 1
		s.input_anchor = nil
		s.input_preferred_col = nil
		local has_required_arg = chosen.usage ~= nil and string.sub(chosen.usage, 1, 1) == "<"
		local run_immediately = (chosen.group == "plugin") and (not has_required_arg) and (by_enter == true or chosen.usage == nil)
		if run_immediately then
			s.input_text = ""
			s.input_cursor = 0
			commands.execute(s, "/" .. chosen.name, build_command_actions(s, cx))
		else
			s.input_text = "/" .. chosen.name .. " "
			s.input_cursor = #s.input_text
		end
		schedule_draft_save(s, cx)
		schedule_render(s, cx, true)
		return true
	elseif s.ac_mode == "file" then
		local matches = commands.match_files(s, s.ac_query, 10)
		local idx = math.clamp(index_override or s.ac_index, 1, math.max(1, #matches))
		local chosen = matches[idx]
		if not chosen then
			return false
		end
		push_undo(s, "autocomplete")
		-- Replace the active `@query` right before cursor cleanly
		if s.ac_at_start ~= nil then
			local nt, nc = composer_edit.replace_range(s.input_text, s.ac_at_start, s.input_cursor, "")
			s.input_text = nt
			s.input_cursor = nc
		else
			local stripped = string.gsub(s.input_text, "@[^%s@]*$", "")
			s.input_text = stripped
			s.input_cursor = #stripped
		end
		s.input_anchor = nil
		s.input_preferred_col = nil
		s.ac_mode = "none"
		s.ac_query = ""
		s.ac_at_start = nil
		s.ac_index = 1
		if not state_mod.attach_file(s, chosen) then
			cx:toast("warning", "File no longer exists", chosen)
			s.file_cache_at = 0
		end
		schedule_draft_save(s, cx)
		schedule_render(s, cx, true)
		return true
	end
	return false
end

local function apply_model_choice(s: ChatState, cx: BlockCx, chosen: model_ui.ModelEntry)
	local opt = state_mod.get_config_option(s, "model")
	if not opt then
		return
	end
	s.overlay = "none"
	s.overlay_filter = ""
	s.overlay_filter_cursor = 0
	local desired_thought = model_ui.resolve_effort(s, chosen, s.model_selected_thought)
	s.model_selected_thought = desired_thought

	local function apply_thought_if_needed()
		if not desired_thought or desired_thought == "" or #chosen.efforts == 0 then
			return
		end
		local topt = state_mod.get_config_option(s, "thought_level")
		if topt and topt.currentValue ~= desired_thought then
			for _, ch in ipairs(topt.options) do
				if ch.value == desired_thought then
					set_config_value(s, cx, topt.id, desired_thought, ch.name)
					break
				end
			end
		end
	end

	if not chosen.is_current then
		-- Chain thought_level after model switch resolves so the fresh model's configOptions are present
		set_config_value(s, cx, opt.id, chosen.value, chosen.name, function(ok: boolean)
			if ok then
				apply_thought_if_needed()
			end
		end)
	else
		s.recent_models = config.push_recent_model(chosen.value)
		apply_thought_if_needed()
	end
	schedule_render(s, cx, true)
end

local function activate_overlay_selection(s: ChatState, cx: BlockCx, index_override: number?)
	local idx = index_override or s.overlay_index
	if s.overlay == "switch" then
		local chosen = model_ui.switcher_selected_entry(s)
		if index_override then
			local flat = model_ui.switcher_flat(s)
			chosen = flat[math.clamp(index_override, 1, math.max(1, #flat))]
		end
		if chosen then
			apply_model_choice(s, cx, chosen)
		end
	elseif s.overlay == "thought" then
		local opt = state_mod.get_config_option(s, "thought_level")
		if not opt then
			return
		end
		local chosen = opt.options[math.clamp(idx, 1, math.max(1, #opt.options))]
		if chosen then
			s.overlay = "none"
			set_config_value(s, cx, opt.id, chosen.value, chosen.name)
		end
	elseif s.overlay == "mode" then
		local opt = state_mod.get_config_option(s, "mode")
		local base_count = if opt and #opt.options > 0 then #opt.options else #s.modes
		local total = base_count + 1 -- +1 for unified Full Access (Bypass Prompts)
		local clamped = math.clamp(idx, 1, math.max(1, total))
		s.overlay = "none"
		if clamped == total then
			-- Selected Full Access (Bypass Prompts)
			if not s.prefs.skip_permissions then
				s.prefs.skip_permissions = true
				config.save_prefs(s.prefs)
				cx:toast("info", "Switching to Full Access (--dangerously-skip-permissions)…")
				s.pending_launch_resume = s.session_id
				connect_acp(s, cx)
			else
				schedule_render(s, cx, true)
			end
		elseif opt and #opt.options > 0 then
			local chosen = opt.options[clamped]
			if chosen then
				if s.prefs.skip_permissions then
					s.prefs.skip_permissions = false
					s.saved_mode = chosen.value
					config.save_prefs(s.prefs)
					cx:toast("info", "Leaving Full Access → " .. chosen.name)
					s.pending_launch_resume = s.session_id
					connect_acp(s, cx)
				else
					set_config_value(s, cx, opt.id, chosen.value, chosen.name)
				end
			end
		elseif #s.modes > 0 then
			local chosen = s.modes[clamped]
			if chosen then
				if s.prefs.skip_permissions then
					s.prefs.skip_permissions = false
					s.saved_mode = chosen.id
					config.save_prefs(s.prefs)
					cx:toast("info", "Leaving Full Access → " .. chosen.name)
					s.pending_launch_resume = s.session_id
					connect_acp(s, cx)
				else
					set_config_value(s, cx, "mode", chosen.id, chosen.name)
				end
			end
		end
	elseif s.overlay == "sessions" then
		local list = state_mod.filtered_sessions(s)
		local chosen = list[math.clamp(idx, 1, math.max(1, #list))]
		if chosen then
			load_session_by_id(s, cx, chosen.session_id, chosen.cwd)
		end
	elseif s.overlay == "skills" then
		local list = commands.match_skills(s, s.overlay_filter)
		local chosen = list[math.clamp(idx, 1, math.max(1, #list))]
		if chosen then
			s.overlay = "none"
			s.overlay_filter = ""
			s.overlay_filter_cursor = 0
			s.input_text = "/" .. chosen.name .. " "
			s.input_cursor = #s.input_text
			schedule_render(s, cx, true)
		end
	elseif s.overlay == "add_dir" then
		local p = util.trim(s.overlay_filter)
		if p ~= "" then
			s.overlay = "none"
			s.overlay_filter = ""
			s.overlay_filter_cursor = 0
			build_command_actions(s, cx).add_extra_dir(p)
		end
	elseif s.overlay == "log" then
		local entries = state_mod.filtered_traffic(s)
		local chosen = entries[math.clamp(idx, 1, math.max(1, #entries))]
		if chosen then
			s.log_selected = chosen.seq
			cx:copy(chosen.raw)
			cx:toast("success", "Copied ACP message #" .. tostring(chosen.seq))
		end
	elseif s.overlay == "auth" then
		local chosen = s.auth_methods[math.clamp(idx, 1, math.max(1, #s.auth_methods))]
		local client = s.client
		if chosen and client and client.alive then
			local gen = s.session_gen
			s.overlay = "none"
			s.phase = "initializing"
			s.phase_detail = "Authenticating via " .. chosen.name .. "…"
			sync_status(s, cx)
			schedule_render(s, cx, true)
			client:authenticate(chosen.id, function(_res, err)
				if s.client ~= client or s.session_gen ~= gen or not client.alive then
					return
				end
				if err then
					s.phase = "auth_required"
					s.phase_detail = format_rpc_error(err)
					cx:toast("error", "Authentication failed", s.phase_detail)
					s.overlay = "auth"
					sync_status(s, cx)
					schedule_render(s, cx, true)
					return
				end
				cx:toast("success", "Signed in to Antigravity")
				start_new_session(s, cx)
			end)
		end
	end
end

local function overlay_item_count(s: ChatState): number
	if s.overlay == "switch" then
		return #model_ui.switcher_flat(s)
	elseif s.overlay == "thought" then
		local opt = state_mod.get_config_option(s, "thought_level")
		return if opt then #opt.options else 0
	elseif s.overlay == "mode" then
		local opt = state_mod.get_config_option(s, "mode")
		return (if opt and #opt.options > 0 then #opt.options else #s.modes) + 1
	elseif s.overlay == "sessions" then
		return #state_mod.filtered_sessions(s)
	elseif s.overlay == "skills" then
		return #commands.match_skills(s, s.overlay_filter)
	elseif s.overlay == "auth" then
		return #s.auth_methods
	elseif s.overlay == "log" then
		return #state_mod.filtered_traffic(s)
	end
	return 0
end

-- ============================================================================
-- Native editor text synchronization, selection, and word-coalesced undo/redo
-- ============================================================================

push_undo = function(s: ChatState, kind: string?)
	local now = tern.now()
	local k = kind or "edit"
	-- Coalesce consecutive single-word typing (within 1.2s) just like OMP so Ctrl+Z undoes clean chunks!
	if k == "type-word" and s.last_undo_kind == "type-word" and (now - s.last_undo_at) < 1200 and #s.undo_stack > 0 then
		s.last_undo_at = now
		s.redo_stack = {}
		return
	end
	local top = s.undo_stack[#s.undo_stack]
	local img_snap: { state_mod.ImageAttachment }? = if #s.images > 0 then util.clone_array(s.images) else nil
	if not top or top.text ~= s.input_text or (top.images == nil) ~= (img_snap == nil) then
		table.insert(s.undo_stack, { text = s.input_text, cursor = s.input_cursor, images = img_snap })
		while #s.undo_stack > 100 do
			table.remove(s.undo_stack, 1)
		end
	end
	s.redo_stack = {}
	s.last_undo_kind = k
	s.last_undo_at = now
end

local function restore_images_snapshot(s: ChatState, snap_imgs: { state_mod.ImageAttachment }?)
	if snap_imgs and #snap_imgs > 0 then
		s.images = util.clone_array(snap_imgs)
		local max_idx = 0
		for _, img in ipairs(s.images) do
			if img.index > max_idx then
				max_idx = img.index
			end
		end
		s.next_image_index = max_idx + 1
	else
		s.images = {}
		s.next_image_index = 1
	end
	state_mod.prune_removed_images(s)
end

local function perform_undo(s: ChatState): boolean
	local snap = table.remove(s.undo_stack)
	if not snap then
		return false
	end
	local cur_imgs: { state_mod.ImageAttachment }? = if #s.images > 0 then util.clone_array(s.images) else nil
	table.insert(s.redo_stack, { text = s.input_text, cursor = s.input_cursor, images = cur_imgs })
	while #s.redo_stack > 100 do
		table.remove(s.redo_stack, 1)
	end
	s.input_text = snap.text
	s.input_cursor = math.clamp(snap.cursor, 0, #snap.text)
	s.input_anchor = nil
	s.input_preferred_col = nil
	s.last_undo_kind = nil
	restore_images_snapshot(s, snap.images)
	state_mod.sync_autocomplete(s)
	return true
end

local function perform_redo(s: ChatState): boolean
	local snap = table.remove(s.redo_stack)
	if not snap then
		return false
	end
	local cur_imgs: { state_mod.ImageAttachment }? = if #s.images > 0 then util.clone_array(s.images) else nil
	table.insert(s.undo_stack, { text = s.input_text, cursor = s.input_cursor, images = cur_imgs })
	while #s.undo_stack > 100 do
		table.remove(s.undo_stack, 1)
	end
	s.input_text = snap.text
	s.input_cursor = math.clamp(snap.cursor, 0, #snap.text)
	s.input_anchor = nil
	s.input_preferred_col = nil
	s.last_undo_kind = nil
	restore_images_snapshot(s, snap.images)
	state_mod.sync_autocomplete(s)
	return true
end

--- Applies a native Tern `edit` event cleanly (matching OMP's UTF-16 range & anchor semantics!).
--- Returns `(next_text, next_cursor_byte, next_anchor_byte?, applied, changed)`.
local function apply_editor_event(current: string, cursor: number, ev: UiEvent): (string, number, number?, boolean, boolean)
	-- IMPORTANT: Check range edits (`from`/`to`) FIRST!
	-- Clicking inside Tern's `sf-editor` sends `{ ev = "edit", from = pos, to = pos, text = "", cursor = pos, len = cur_len }`.
	-- Checking `ev.text` before `from`/`to` would wipe the entire prompt to `""` on click!
	if type(ev.from) == "number" and type(ev.to) == "number" then
		local ins = if type(ev.text) == "string"
			then ev.text
			elseif type(ev.insert) == "string" then ev.insert
			else ""
		local cur_u16: number? = if type(ev.cursor) == "number" then ev.cursor else nil
		local exp_len: number? = if type(ev.len) == "number" then ev.len else nil
		local next_t, next_c, applied, changed = composer_edit.apply_range_edit(current, cursor, ev.from, ev.to, ins, cur_u16, exp_len)
		local next_a: number? = nil
		if applied and type(ev.anchor) == "number" then
			local ab = composer_edit.utf16_to_byte(next_t, math.floor(ev.anchor))
			if ab ~= next_c then
				next_a = ab
			end
		end
		return next_t, next_c, next_a, applied, changed
	elseif type(ev.value) == "string" then
		local norm = string.gsub(string.gsub(ev.value, "\r\n", "\n"), "\r", "\n")
		local next_cur = if type(ev.cursor) == "number"
			then composer_edit.utf16_to_byte(norm, ev.cursor)
			else #norm
		local next_a: number? = nil
		if type(ev.anchor) == "number" then
			local ab = composer_edit.utf16_to_byte(norm, math.floor(ev.anchor))
			if ab ~= next_cur then
				next_a = ab
			end
		end
		return norm, next_cur, next_a, true, (norm ~= current)
	elseif type(ev.text) == "string" then
		local norm = string.gsub(string.gsub(ev.text, "\r\n", "\n"), "\r", "\n")
		local next_cur = if type(ev.cursor) == "number"
			then composer_edit.utf16_to_byte(norm, ev.cursor)
			else #norm
		local next_a: number? = nil
		if type(ev.anchor) == "number" then
			local ab = composer_edit.utf16_to_byte(norm, math.floor(ev.anchor))
			if ab ~= next_cur then
				next_a = ab
			end
		end
		return norm, next_cur, next_a, true, (norm ~= current)
	end
	return current, cursor, nil, false, false
end

local function replace_selection_or_insert(s: ChatState, ins: string, undo_kind: string)
	local sel_s, sel_e = composer_edit.selection_bounds(s.input_cursor, s.input_anchor)
	if sel_s ~= nil and sel_e ~= nil then
		push_undo(s, "replace")
		s.input_text, s.input_cursor = composer_edit.replace_range(s.input_text, sel_s, sel_e, ins)
		s.input_anchor = nil
	else
		push_undo(s, undo_kind)
		s.input_text, s.input_cursor = composer_edit.insert(s.input_text, s.input_cursor, ins)
	end
	s.input_preferred_col = nil
end

local function delete_selection_if_any(s: ChatState): boolean
	local sel_s, sel_e = composer_edit.selection_bounds(s.input_cursor, s.input_anchor)
	if sel_s ~= nil and sel_e ~= nil then
		push_undo(s, "delete")
		s.input_text, s.input_cursor = composer_edit.replace_range(s.input_text, sel_s, sel_e, "")
		s.input_anchor = nil
		s.input_preferred_col = nil
		return true
	end
	return false
end

local function step_switcher_level(s: ChatState, delta: number): boolean
	local sel = model_ui.switcher_selected_entry(s)
	if not sel or #sel.efforts == 0 then
		return false
	end
	local topt = state_mod.get_config_option(s, "thought_level")
	local cur = s.model_selected_thought or (if topt then topt.currentValue else sel.efforts[#sel.efforts].value)
	local cur_idx = #sel.efforts
	for i, eff in ipairs(sel.efforts) do
		if eff.value == cur then
			cur_idx = i
			break
		end
	end
	local next_idx = math.clamp(cur_idx + delta, 1, #sel.efforts)
	local next_val = sel.efforts[next_idx].value
	if next_val == s.model_selected_thought then
		return false
	end
	s.model_selected_thought = next_val
	return true
end

local function cycle_switcher_scope(s: ChatState, delta: number): boolean
	local scopes = model_ui.switcher_scopes(s)
	if #scopes <= 1 then
		return false
	end
	local ids: { string } = { "all" }
	for _, sc in ipairs(scopes) do
		table.insert(ids, sc.id)
	end
	local cur_idx = 1
	for i, id in ipairs(ids) do
		if id == s.switch_scope then
			cur_idx = i
			break
		end
	end
	local next_idx = ((cur_idx - 1 + delta) % #ids) + 1
	s.switch_scope = ids[next_idx]
	local flat = model_ui.switcher_flat(s)
	s.overlay_index = 1
	s.switch_selected_id = if #flat > 0 then flat[1].value else nil
	return true
end

-- ============================================================================
-- Block definition registration (`antigravity.chat`)
-- ============================================================================

tern.block.define("chat", {
	chat = true,
	font = "sans",
	mode = "inline",
	features = { "edit", "undo", "send" },

	init = function(cx: BlockCx, args: { string }, saved: any): ChatState
		local s = state_mod.new(cx, args, saved)
		live_blocks[cx.pane] = s
		pcall(refresh_agents_md_size, s)
		connect_acp(s, cx)
		-- Ensure Tern focuses the native composer editor after initial mount so cursor effects & hosted editing attach immediately!
		tern.timer(80, function()
			if live_blocks[cx.pane] == s then
				sync_focus(s, cx, true)
			end
		end)
		return s
	end,

	title = function(s: ChatState): string?
		if s.session_title and s.session_title ~= "" then
			return "Antigravity · " .. util.truncate(s.session_title, 42)
		end
		return "Antigravity"
	end,

	unmount = function(s: ChatState, _cx: BlockCx)
		cancel_render_timer(s)
		flush_draft_save(s)
		if s.client then
			s.client:stop()
			s.client = nil
		end
		live_blocks[s.pane] = nil
		config.remove_pane_summary(s.pane)
	end,

	view = function(s: ChatState, cx: BlockCx): BlockView
		return render.view(s, cx)
	end,

	save = function(s: ChatState): any
		return state_mod.to_saved(s)
	end,

	event = function(s: ChatState, ev: UiEvent, cx: BlockCx)
		local kind = ev.ev

		local function close_active_overlay()
			local was_settings = (s.overlay == "settings")
			s.overlay = "none"
			s.overlay_filter = ""
			s.overlay_filter_cursor = 0
			s.settings_dropdown = nil
			if was_settings and s.needs_reconnect then
				cx:toast("info", "CLI launch flags updated — run /reconnect when ready to apply")
			end
		end

		-- Focus transfer when clicking any unfocused editor (`ov_filter`, `switch_picker`, or main composer)
		if kind == "focus" then
			local fid = if type(ev.id) == "string" and ev.id ~= "" then ev.id else desired_focus_id(s)
			s.focused_node_id = fid
			pcall(function()
				cx:frame({ { "focus", if fid ~= nil then fid else tern.json.null } })
			end)
			return
		end

		-- Light-dismiss from clicking outside any modal overlay
		if kind == "dismiss" then
			if s.settings_dropdown then
				s.settings_dropdown = nil
			else
				close_active_overlay()
			end
			schedule_render(s, cx, true)
			return
		end

		-- Native prompt submission from Tern / Carly / cx.agents:ask
		if kind == "send" then
			local ev_id = tostring(ev.id or "")
			local txt = if type(ev.text) == "string" then ev.text else s.input_text
			local is_external = (type(ev.text) == "string" and ev.text ~= s.input_text)
				or (ev_id ~= "" and ev_id ~= COMPOSER_EDITOR_ID)
			if is_external then
				-- External ask (`cx.agents:ask`, Carly, Ask About Selection): never wipe user's unrelated composer draft/attachments!
				local clean_ext = util.trim(txt)
				if clean_ext ~= "" then
					send_prompt_blocks(s, cx, clean_ext, {}, nil)
					schedule_render(s, cx, true)
				end
				return
			end
			if s.ac_mode ~= "none" and accept_autocomplete(s, cx, nil, true) then
				return
			end
			submit_text(s, cx, txt)
			return
		end

		-- Native editor text edits
		if kind == "edit" then
			local id_str = tostring(ev.id or "")
			if s.overlay ~= "none" then
				if string.find(id_str, "ov_filter", 1, true) or string.find(id_str, "switch_picker", 1, true) then
					local cur_f = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
					local next_f, next_fc, _, applied, changed = apply_editor_event(s.overlay_filter, cur_f, ev)
					if applied then
						s.overlay_filter = next_f
						s.overlay_filter_cursor = next_fc
						if changed then
							s.overlay_index = 1
							if s.overlay == "switch" then
								local flat = model_ui.switcher_flat(s)
								s.switch_selected_id = if #flat > 0 then flat[1].value else nil
							end
						end
					end
					schedule_render(s, cx, true)
				end
				return
			end

			local next_t, next_c, next_a, applied, changed = apply_editor_event(s.input_text, s.input_cursor, ev)
			if applied then
				if changed then
					local ins_str = if type(ev.text) == "string" then ev.text else ""
					-- Hosted paste of a single local image path -> convert into positional `[Image #N]`
					if #ins_str > 4 and not string.find(ins_str, "[\r\n]") and infer_image_mime(util.trim(ins_str)) then
						if attach_image_from_path(s, cx, ins_str) then
							schedule_render(s, cx, true)
							return
						end
					end
					local is_word = #ins_str > 0 and #ins_str <= 4 and not string.match(ins_str, "%s")
					push_undo(s, if is_word then "type-word" else "edit")
					s.input_text = next_t
					schedule_draft_save(s, cx)
				else
					-- Caret move breaks undo word coalescing so disjoint edits don't merge
					s.last_undo_kind = nil
				end
				s.input_cursor = next_c
				s.input_anchor = next_a
				s.input_preferred_col = nil
				if changed then
					state_mod.prune_removed_images(s)
				end
				state_mod.sync_autocomplete(s)
			end
			schedule_render(s, cx, true)
			return
		end

		if kind == "undo" then
			if s.overlay == "none" and perform_undo(s) then
				schedule_draft_save(s, cx)
				schedule_render(s, cx, true)
			end
			return
		end

		if kind == "redo" then
			if s.overlay == "none" and perform_redo(s) then
				schedule_draft_save(s, cx)
				schedule_render(s, cx, true)
			end
			return
		end

		-- Helper to dispatch settings toggles / cycles from `toggle`, `change`, and `action` events
		local function handle_pref_toggle(val: string, explicit_val: boolean?)
			local need_reconnect = false
			local function next_bool(cur: boolean): boolean
				if type(explicit_val) == "boolean" then
					return explicit_val
				end
				return not cur
			end
			if val == "color_blind_diffs" then
				s.prefs.color_blind_diffs = next_bool(s.prefs.color_blind_diffs)
			elseif val == "show_durations" then
				s.prefs.show_durations = next_bool(s.prefs.show_durations)
			elseif val == "show_status_strip" then
				s.prefs.show_status_strip = next_bool(s.prefs.show_status_strip)
			elseif val == "show_gen_rate" then
				s.prefs.show_gen_rate = next_bool(s.prefs.show_gen_rate)
			elseif val == "show_equiv_cost" then
				s.prefs.show_equiv_cost = next_bool(s.prefs.show_equiv_cost)
			elseif val == "show_context_meter" then
				s.prefs.show_context_meter = next_bool(s.prefs.show_context_meter)
			elseif val == "queue_while_busy" then
				s.prefs.queue_while_busy = next_bool(s.prefs.queue_while_busy)
			elseif val == "show_skills_in_slash" then
				s.prefs.show_skills_in_slash = next_bool(s.prefs.show_skills_in_slash)
			elseif val == "show_recent_on_welcome" then
				s.prefs.show_recent_on_welcome = next_bool(s.prefs.show_recent_on_welcome)
			elseif val == "clean_external_wrappers" then
				s.prefs.clean_external_wrappers = next_bool(s.prefs.clean_external_wrappers)
			elseif val == "expand_thinking" then
				s.prefs.expand_thinking = next_bool(s.prefs.expand_thinking)
				s.all_thoughts_open = s.prefs.expand_thinking
			elseif val == "stream_thinking_preview" then
				s.prefs.stream_thinking_preview = next_bool(s.prefs.stream_thinking_preview)
			elseif val == "auto_expand_diffs" then
				s.prefs.auto_expand_diffs = next_bool(s.prefs.auto_expand_diffs)
			elseif val == "code_block_run" then
				s.prefs.code_block_run = next_bool(s.prefs.code_block_run)
			elseif val == "include_dotfiles" then
				s.prefs.include_dotfiles = next_bool(s.prefs.include_dotfiles)
				s.file_cache_at = 0
			elseif val == "skip_permissions" then
				s.prefs.skip_permissions = next_bool(s.prefs.skip_permissions)
				need_reconnect = true
			elseif val == "sandbox_mode" then
				s.prefs.sandbox_mode = next_bool(s.prefs.sandbox_mode)
				need_reconnect = true
			elseif val == "disable_telemetry" then
				s.prefs.disable_telemetry = next_bool(s.prefs.disable_telemetry)
				need_reconnect = true
			elseif val == "include_default_customizations" then
				s.prefs.include_default_customizations = next_bool(s.prefs.include_default_customizations)
				need_reconnect = true
			elseif val == "process_per_session" then
				s.prefs.process_per_session = next_bool(s.prefs.process_per_session)
				need_reconnect = true
			end
			config.save_prefs(s.prefs)
			state_mod.bump_render_rev(s)
			if need_reconnect then
				if s.overlay == "settings" then
					-- Never kick the user out of Settings mid-edit; show the Apply & Reconnect banner!
					s.needs_reconnect = true
				else
					s.pending_launch_resume = s.session_id
					connect_acp(s, cx)
				end
			end
			schedule_render(s, cx, true)
		end

		local function handle_dropdown_pick(dd_key: string, val: string)
			s.settings_dropdown = nil
			local need_reconnect = false

			if dd_key == "composer_shape" then
				if val == "floating" or val == "docked" or val == "minimal" then
					s.prefs.composer_shape = val :: any
				end
			elseif dd_key == "submit_key" then
				if val == "enter" or val == "ctrl_enter" then
					s.prefs.submit_key = val :: any
				end
			elseif dd_key == "tool_density" then
				if val == "standard" or val == "compact" then
					s.prefs.tool_density = val :: any
				end
			elseif dd_key == "tool_output_cap" then
				local n = tonumber(val)
				if n then
					s.prefs.tool_output_cap = n
				end
			elseif dd_key == "context_warn_pct" then
				local n = tonumber(val)
				if n then
					s.prefs.context_warn_pct = n
				end
			elseif dd_key == "auto_compact_tokens" then
				local n = tonumber(val)
				if n then
					s.prefs.auto_compact_tokens = n
					s.auto_compacted_at_usage = 0
				end
			elseif dd_key == "file_scan_depth" then
				local n = tonumber(val)
				if n then
					s.prefs.file_scan_depth = n
					s.file_cache_at = 0
				end
			elseif dd_key == "max_attach_kb" then
				local n = tonumber(val)
				if n then
					s.prefs.max_attach_kb = n
				end
			elseif dd_key == "max_log_entries" then
				local n = tonumber(val)
				if n then
					s.prefs.max_log_entries = n
					if s.client then
						s.client.max_log = n
					end
				end
			elseif dd_key == "default_model" then
				s.prefs.default_model = val
				s.saved_model = if val ~= "" then val else nil
			elseif dd_key == "default_thought_level" then
				s.prefs.default_thought_level = val
				s.saved_thought = if val ~= "" then val else nil
			elseif dd_key == "default_mode" then
				if val == "full-access" then
					if not s.prefs.skip_permissions then
						s.prefs.skip_permissions = true
						need_reconnect = true
					end
				else
					if s.prefs.skip_permissions then
						s.prefs.skip_permissions = false
						need_reconnect = true
					end
					s.prefs.default_mode = val
					s.saved_mode = if val ~= "" then val else nil
				end
			elseif dd_key == "cli_tool_perm" then
				if not s.agy_env then
					refresh_agents_md_size(s)
				end
				if s.agy_env then
					s.agy_env.cli_settings.toolPermission = val
					local ok_s, err_s = agy_config.save_cli_settings(s.agy_env.cli_settings)
					if ok_s then
						cx:toast("success", "Updated Antigravity toolPermission: " .. val)
					else
						cx:toast("error", "Failed to save Antigravity settings", tostring(err_s))
					end
				end
				schedule_render(s, cx, true)
				return
			end

			config.save_prefs(s.prefs)
			state_mod.bump_render_rev(s)
			if need_reconnect then
				s.needs_reconnect = true
			end
			schedule_render(s, cx, true)
		end

		local function cycle_in_list(cur: any, choices: { any }): any
			for idx, v in ipairs(choices) do
				if v == cur then
					return choices[(idx % #choices) + 1]
				end
			end
			return choices[1]
		end

		local function handle_pref_cycle(val: string)
			if val == "composer_shape" then
				s.prefs.composer_shape = cycle_in_list(s.prefs.composer_shape, { "floating", "docked", "minimal" })
			elseif val == "submit_key" then
				s.prefs.submit_key = cycle_in_list(s.prefs.submit_key, { "enter", "ctrl_enter" })
			elseif val == "tool_density" then
				s.prefs.tool_density = cycle_in_list(s.prefs.tool_density, { "standard", "compact" })
			elseif val == "tool_output_cap" then
				s.prefs.tool_output_cap = cycle_in_list(s.prefs.tool_output_cap, { 3000, 6000, 16000 })
			elseif val == "context_warn_pct" then
				s.prefs.context_warn_pct = cycle_in_list(s.prefs.context_warn_pct, { 70, 75, 80, 85 })
			elseif val == "file_scan_depth" then
				s.prefs.file_scan_depth = cycle_in_list(s.prefs.file_scan_depth, { 2, 3, 4 })
				s.file_cache_at = 0
			elseif val == "max_attach_kb" then
				s.prefs.max_attach_kb = cycle_in_list(s.prefs.max_attach_kb, { 128, 512, 1024 })
			elseif val == "max_log_entries" then
				s.prefs.max_log_entries = cycle_in_list(s.prefs.max_log_entries, { 100, 250, 500, 1000 })
				if s.client then
					s.client.max_log = s.prefs.max_log_entries
				end
			elseif val == "default_model" then
				local opts: { string } = { "" }
				local mopt = state_mod.get_config_option(s, "model")
				if mopt then
					for _, ch in ipairs(mopt.options) do
						table.insert(opts, ch.value)
					end
				end
				s.prefs.default_model = cycle_in_list(s.prefs.default_model, opts)
				s.saved_model = if s.prefs.default_model ~= "" then s.prefs.default_model else nil
			elseif val == "default_thought_level" then
				local opts: { string } = { "" }
				local topt = state_mod.get_config_option(s, "thought_level")
				if topt then
					for _, ch in ipairs(topt.options) do
						table.insert(opts, ch.value)
					end
				end
				s.prefs.default_thought_level = cycle_in_list(s.prefs.default_thought_level, opts)
				s.saved_thought = if s.prefs.default_thought_level ~= "" then s.prefs.default_thought_level else nil
			elseif val == "default_mode" then
				local opts: { string } = { "" }
				local mopt = state_mod.get_config_option(s, "mode")
				if mopt then
					for _, ch in ipairs(mopt.options) do
						table.insert(opts, ch.value)
					end
				else
					for _, m in ipairs(s.modes) do
						table.insert(opts, m.id)
					end
				end
				s.prefs.default_mode = cycle_in_list(s.prefs.default_mode, opts)
				s.saved_mode = if s.prefs.default_mode ~= "" then s.prefs.default_mode else nil
			end
			config.save_prefs(s.prefs)
			schedule_render(s, cx, true)
		end

		local function handle_cli_toggle(val: string, explicit_val: boolean?)
			if not s.agy_env then
				s.agy_env = agy_config.load_environment()
			end
			local env_info = s.agy_env :: agy_config.AgyEnvironment
			if val == "allowNonWorkspaceAccess" then
				if type(explicit_val) == "boolean" then
					env_info.cli_settings.allowNonWorkspaceAccess = explicit_val
				else
					env_info.cli_settings.allowNonWorkspaceAccess = not env_info.cli_settings.allowNonWorkspaceAccess
				end
				local ok_s, err_s = agy_config.save_cli_settings(env_info.cli_settings)
				if ok_s then
					cx:toast("success", "Updated ~/.gemini/antigravity-cli/settings.json")
				else
					cx:toast("error", "Failed to save Antigravity settings", tostring(err_s))
				end
			end
			schedule_render(s, cx, true)
		end

		local function dispatch_switch_event(ev_tbl: UiEvent): boolean
			local id_str = tostring(ev_tbl.id or "")
			local act = tostring(ev_tbl.act or "")
			local val = if type(ev_tbl.value) == "string" then ev_tbl.value else ""
			local explicit: boolean? = if type(ev_tbl.on) == "boolean"
				then ev_tbl.on
				elseif type(ev_tbl.checked) == "boolean" then ev_tbl.checked
				elseif type(ev_tbl.value) == "boolean" then ev_tbl.value
				else nil
			if act == "pref_toggle" and val ~= "" then
				handle_pref_toggle(val, explicit)
				return true
			elseif act == "cli_toggle" and val ~= "" then
				handle_cli_toggle(val, explicit)
				return true
			end
			local sw_key = string.match(id_str, "sw_([a-zA-Z0-9_]+)$")
			if sw_key then
				if sw_key == "allowNonWorkspaceAccess" then
					handle_cli_toggle(sw_key, explicit)
				else
					handle_pref_toggle(sw_key, explicit)
				end
				return true
			end
			return false
		end

		-- Toggle native switches & collapsible thought / tool cards
		if kind == "toggle" then
			if dispatch_switch_event(ev) then
				return
			end
			local act = tostring(ev.act or "")
			local val = tostring(ev.value or "")
			local id_str = tostring(ev.id or "")
			local function next_collapsed(cur: boolean): boolean
				if type(ev.open) == "boolean" then
					return not ev.open
				end
				if type(ev.collapsed) == "boolean" then
					return ev.collapsed
				end
				return not cur
			end
			if act == "toggle_thought" then
				for _, turn in ipairs(s.turns) do
					if turn.parts then
						for _, part in ipairs(turn.parts) do
							if part.kind == "thought" and part.id == val then
								part.collapsed = next_collapsed(part.collapsed)
								turn._cached_nodes = nil
								schedule_render(s, cx, true)
								return
							end
						end
					end
				end
			elseif act == "toggle_tool" then
				local tc = s.tools_by_id[val]
				if tc then
					tc.collapsed = next_collapsed(tc.collapsed)
					state_mod.bump_render_rev(s)
					schedule_render(s, cx, true)
					return
				end
			elseif act == "toggle_plan" or string.match(id_str, "active_plan$") then
				s.plan_collapsed = next_collapsed(s.plan_collapsed)
				schedule_render(s, cx, true)
				return
			else
				-- Native disclosure toggles name the node; its last id segment is the part's key.
				local key = string.match(id_str, "([^%.]+)$") or ""
				for _, turn in ipairs(s.turns) do
					if turn.parts then
						for _, part in ipairs(turn.parts) do
							if part.kind == "thought" and part.id == key then
								part.collapsed = next_collapsed(part.collapsed)
								turn._cached_nodes = nil
								schedule_render(s, cx, true)
								return
							elseif part.kind == "tool" and part.tool.id == key then
								part.tool.collapsed = next_collapsed(part.tool.collapsed)
								turn._cached_nodes = nil
								schedule_render(s, cx, true)
								return
							end
						end
					end
				end
			end
			return
		end

		-- List & native picker row select & activate (autocomplete, `/switch` picker, & modal overlays)
		if kind == "select" or kind == "activate" then
			local id_str = tostring(ev.id or "")
			if s.overlay == "switch" or string.find(id_str, "switch_picker", 1, true) then
				local item_id = if type(ev.item) == "string" then ev.item else nil
				if item_id and item_id ~= "" then
					s.switch_selected_id = item_id
					local flat = model_ui.switcher_flat(s)
					for i, entry in ipairs(flat) do
						if entry.value == item_id then
							s.overlay_index = i
							if kind == "activate" then
								apply_model_choice(s, cx, entry)
								return
							end
							break
						end
					end
				elseif kind == "activate" then
					activate_overlay_selection(s, cx, nil)
					return
				end
				schedule_render(s, cx, true)
				return
			end

			local raw_idx: number? = nil
			if type(ev.item) == "string" then
				local one_based = string.match(ev.item, "^i(%d+)$")
				if one_based then
					raw_idx = tonumber(one_based)
				else
					local n = tonumber(string.match(ev.item, "%d+"))
					if n then
						raw_idx = n + 1
					end
				end
			elseif type(ev.index) == "number" then
				raw_idx = ev.index + 1
			elseif type(ev.item) == "number" then
				raw_idx = ev.item + 1
			end

			if string.find(id_str, "ac_", 1, true) then
				if raw_idx then
					s.ac_index = raw_idx
				end
				if kind == "activate" then
					accept_autocomplete(s, cx, raw_idx)
				else
					schedule_render(s, cx, true)
				end
				return
			elseif string.find(id_str, "ov_list", 1, true) then
				if raw_idx then
					s.overlay_index = raw_idx
					if s.overlay == "log" then
						local entries = state_mod.filtered_traffic(s)
						if entries[raw_idx] then
							s.log_selected = entries[raw_idx].seq
						end
					end
				end
				if kind == "activate" then
					activate_overlay_selection(s, cx, raw_idx)
				else
					schedule_render(s, cx, true)
				end
				return
			end
		end

		-- Native switch / checkbox `change` events
		if kind == "change" then
			dispatch_switch_event(ev)
			return
		end

		-- Button / link actions
		if kind == "action" then
			local act = tostring(ev.act or "")
			local val = tostring(ev.value or "")
			-- Long-press (hold) menu items arrive with their whole `act=value` id as `act`.
			if val == "" then
				local a, v = string.match(act, "^([%w_]+)=(.*)$")
				if a then
					act, val = a, v
				end
			end

			if act == "submit_composer" then
				submit_text(s, cx, s.input_text)
			elseif act == "cancel_turn" then
				cancel_active_turn(s, cx)
			elseif act == "open_overlay" then
				s.overlay = val :: any
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				s.overlay_index = 1
				s.settings_dropdown = nil
				s.settings_dd_index = 1
				if val == "sessions" then
					fetch_sessions_list(s, cx, false)
				elseif val == "switch" then
					init_switch_overlay_state(s)
				elseif val == "settings" or val == "context" then
					refresh_agents_md_size(s)
				end
				schedule_render(s, cx, true)
			elseif act == "scope" and s.overlay == "switch" then
				-- Native Tern `picker` left provider rail click (toggles back to "all" if clicking active scope!)
				local target_scope = if val == "" or val == s.switch_scope then "all" else val
				s.switch_scope = target_scope
				local flat = model_ui.switcher_flat(s)
				s.overlay_index = 1
				s.switch_selected_id = if #flat > 0 then flat[1].value else nil
				schedule_render(s, cx, true)
			elseif act == "level" and s.overlay == "switch" then
				-- Native Tern `picker` bottom glowing Thinking-level bar click!
				if val ~= "" and val ~= "fixed" then
					s.model_selected_thought = val
					local sel = model_ui.switcher_selected_entry(s)
					if sel and sel.is_current then
						local topt = state_mod.get_config_option(s, "thought_level")
						if topt and topt.currentValue ~= val then
							set_config_value(s, cx, topt.id, val, nil)
						end
					end
					schedule_render(s, cx, true)
				end
			elseif act == "clear" and s.overlay == "switch" then
				if s.overlay_filter ~= "" then
					s.overlay_filter = ""
					s.overlay_filter_cursor = 0
					local flat = model_ui.switcher_flat(s)
					s.overlay_index = 1
					s.switch_selected_id = if #flat > 0 then flat[1].value else nil
					schedule_render(s, cx, true)
				end
			elseif act == "close" and s.overlay == "switch" then
				close_active_overlay()
				schedule_render(s, cx, true)
			elseif act == "pin_default" and s.overlay == "switch" then
				-- Picker head action: pin the highlighted model (and its thinking level when applicable) as startup default.
				local sel = model_ui.switcher_selected_entry(s)
				if sel then
					if s.prefs.default_model == sel.value then
						s.prefs.default_model = ""
						s.saved_model = nil
						cx:toast("info", "Cleared startup default model")
					else
						s.prefs.default_model = sel.value
						s.saved_model = sel.value
						if #sel.efforts > 0 then
							local resolved = model_ui.resolve_effort(s, sel, s.model_selected_thought)
							if resolved and resolved ~= "" then
								s.prefs.default_thought_level = resolved
								s.saved_thought = resolved
							end
						end
						cx:toast("success", "Pinned " .. sel.name .. " as startup default")
					end
					config.save_prefs(s.prefs)
					schedule_render(s, cx, true)
				end
			elseif act == "close_overlay" or act == "dismiss" then
				if s.settings_dropdown then
					s.settings_dropdown = nil
				else
					close_active_overlay()
				end
				schedule_render(s, cx, true)
			elseif act == "settings_dd_open" then
				if s.settings_dropdown == val then
					s.settings_dropdown = nil
				else
					s.settings_dropdown = val
					s.settings_dd_index = 1
					local spec = settings_ui.get_dropdown_spec(s, val)
					if spec then
						for i, opt in ipairs(spec.options) do
							if opt.value == spec.current then
								s.settings_dd_index = i
								break
							end
						end
					end
				end
				schedule_render(s, cx, true)
			elseif act == "settings_dd_close" then
				s.settings_dropdown = nil
				schedule_render(s, cx, true)
			elseif act == "settings_dd_pick" then
				local sep = string.find(val, "|", 1, true)
				if sep then
					local dd_k = string.sub(val, 1, sep - 1)
					local dd_v = string.sub(val, sep + 1)
					handle_dropdown_pick(dd_k, dd_v)
				end
			elseif act == "apply_reconnect" then
				s.needs_reconnect = false
				s.settings_dropdown = nil
				s.overlay = "none"
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				s.pending_launch_resume = s.session_id
				cx:toast("info", "Reconnecting Antigravity with updated flags…")
				connect_acp(s, cx)
			elseif act == "compact_now" then
				s.overlay = "none"
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				send_prompt_blocks(s, cx, "/compact", {}, nil, true)
			elseif act == "fork_session" then
				if val ~= "" then
					-- Fork a specific session selected in `/sessions`
					local list = state_mod.filtered_sessions(s)
					local target_cwd: string? = nil
					for _, item in ipairs(list) do
						if item.session_id == val then
							target_cwd = item.cwd
							break
						end
					end
					fork_active_session(s, cx, val, target_cwd)
				else
					fork_active_session(s, cx, nil, nil)
				end
			elseif act == "load_more_sessions" then
				if s.sessions_next_cursor and not s.sessions_loading then
					fetch_sessions_list(s, cx, false, s.sessions_next_cursor)
				end
			elseif act == "dismiss_plan" then
				s.plan = {}
				s.plan_collapsed = false
				schedule_render(s, cx, true)
			elseif act == "insert_slash" and val ~= "" then
				close_active_overlay()
				push_undo(s, "autocomplete")
				s.input_text = val
				s.input_cursor = #val
				s.input_anchor = nil
				s.input_preferred_col = nil
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				schedule_render(s, cx, true)
				sync_focus(s, cx, true)
			elseif act == "pref_clear_agy_path" then
				s.prefs.agy_path = ""
				config.save_prefs(s.prefs)
				s.needs_reconnect = true
				cx:toast("info", "Reset custom agy path to auto-detect")
				schedule_render(s, cx, true)
			elseif act == "attach_clipboard_image" then
				attach_clipboard_image(s, cx, false)
			elseif act == "unattach_image" then
				local idx = tonumber(val)
				if idx then
					push_undo(s, "delete")
					state_mod.remove_image_attachment(s, idx)
					schedule_draft_save(s, cx)
					schedule_render(s, cx, true)
				end
			elseif act == "settings_cat" then
				s.settings_category = val
				s.settings_dropdown = nil
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				if val == "permissions" or val == "extensions" then
					refresh_agents_md_size(s)
				end
				schedule_render(s, cx, true)
			elseif act == "ov_activate" then
				activate_overlay_selection(s, cx, nil)
			elseif act == "new_session" then
				start_new_session(s, cx)
			elseif act == "reconnect" then
				s.overlay = "none"
				s.pending_launch_resume = s.session_id
				connect_acp(s, cx)
			elseif act == "cycle_thought" then
				cycle_config_option(s, cx, "thought_level")
			elseif act == "cycle_mode" then
				cycle_config_option(s, cx, "mode")
			elseif act == "perm_choose" then
				local idx = tonumber(val)
				if idx then
					answer_permission(s, cx, idx)
				end
			elseif act == "perm_cancel" then
				answer_permission(s, cx, nil)
			elseif act == "unattach" then
				local idx = tonumber(val)
				if idx then
					state_mod.remove_attachment(s, idx)
					schedule_render(s, cx, true)
				end
			elseif act == "dequeue" then
				local idx = tonumber(val)
				if idx and s.queued_prompts[idx] then
					table.remove(s.queued_prompts, idx)
					schedule_render(s, cx, true)
				end
			elseif act == "edit_queued" then
				local idx = tonumber(val)
				if idx and s.queued_prompts[idx] then
					local q = table.remove(s.queued_prompts, idx)
					if q then
						push_undo(s)
						s.input_text = q.text
						s.input_cursor = #q.text
						s.input_anchor = nil
						s.input_preferred_col = nil
						s.attachments = if q.attachments and #q.attachments > 0 then util.clone_array(q.attachments) else {}
						s.images = if q.images and #q.images > 0 then util.clone_array(q.images) else {}
						local max_idx = 0
						for _, img in ipairs(s.images) do
							if img.index > max_idx then
								max_idx = img.index
							end
						end
						s.next_image_index = max_idx + 1
						state_mod.sync_autocomplete(s)
						schedule_draft_save(s, cx)
					end
					schedule_render(s, cx, true)
					sync_focus(s, cx, true)
				end
			elseif act == "resume_recent" then
				local idx = tonumber(val)
				local sess = if idx then s.recent_sessions[idx] else nil
				if sess then
					load_session_by_id(s, cx, sess.session_id, sess.cwd)
				end
			elseif act == "session_select" then
				local idx = tonumber(val)
				if idx then
					if s.overlay_index == idx then
						activate_overlay_selection(s, cx, idx)
					else
						s.overlay_index = idx
						schedule_render(s, cx, true)
					end
				end
			elseif act == "session_resume_selected" then
				activate_overlay_selection(s, cx, s.overlay_index)
			elseif act == "sessions_scope" then
				s.sessions_scope = if val == "all" then "all" else "cwd"
				s.overlay_index = 1
				schedule_render(s, cx, true)
			elseif act == "sessions_refresh" or act == "refresh_sessions" then
				fetch_sessions_list(s, cx, false)
			elseif act == "rewind_turn" then
				if s.phase == "working" then
					cx:toast("info", "Wait for the current turn to finish before rewinding")
				else
					local target_idx: number? = nil
					for i, turn in ipairs(s.turns) do
						if turn.id == val and turn.role == "user" then
							target_idx = i
							break
						end
					end
					if target_idx then
						local chosen = s.turns[target_idx]
						local kept: { state_mod.Turn } = {}
						local kept_tools: { [string]: state_mod.ToolCallItem } = {}
						for i = 1, target_idx - 1 do
							local t = s.turns[i]
							table.insert(kept, t)
							if t.parts then
								for _, part in ipairs(t.parts) do
									if part.kind == "tool" and part.tool then
										kept_tools[part.tool.id] = part.tool
									end
								end
							end
						end
						s.turns = kept
						s.tools_by_id = kept_tools
						s.active_assistant_turn = nil
						s.plan = {}
						s.plan_collapsed = false
						s.queued_prompts = {}
						state_mod.bump_render_rev(s)
						push_undo(s)
						s.input_text = chosen.text
						s.input_cursor = #chosen.text
						s.input_anchor = nil
						s.input_preferred_col = nil
						s.attachments = if chosen.attachments and #chosen.attachments > 0 then util.clone_array(chosen.attachments) else {}
						local restored_imgs: { state_mod.ImageAttachment } = {}
						local max_idx = 0
						if chosen.images and #chosen.images > 0 then
							for _, img in ipairs(chosen.images) do
								local copy = table.clone(img)
								if copy.b64 == "" and copy.source_path and copy.source_path ~= "" then
									local ok_r, raw_bytes = pcall(tern.fs.read, copy.source_path, 12 * 1024 * 1024)
									if ok_r and type(raw_bytes) == "string" and #raw_bytes > 0 then
										copy.b64 = tern.base64.encode(raw_bytes)
									end
								end
								if copy.b64 ~= "" then
									table.insert(restored_imgs, copy)
									if copy.index > max_idx then
										max_idx = copy.index
									end
								end
							end
						end
						s.images = restored_imgs
						s.next_image_index = max_idx + 1
						-- Mark session to seamlessly branch into a fresh ACP trajectory on next Send!
						s.ide_readonly_session = true
						s.fork_reason = "rewind"
						state_mod.sync_autocomplete(s)
						schedule_draft_save(s, cx)
						cx:toast("info", "Rewound to turn — edit and send to branch from here")
						schedule_render(s, cx, true)
						sync_focus(s, cx, true)
					end
				end
			elseif act == "edit_turn" then
				for _, turn in ipairs(s.turns) do
					if turn.id == val then
						push_undo(s)
						s.input_text = turn.text
						s.input_cursor = #turn.text
						s.input_anchor = nil
						s.input_preferred_col = nil
						s.attachments = if turn.attachments and #turn.attachments > 0 then util.clone_array(turn.attachments) else {}
						local restored_imgs: { state_mod.ImageAttachment } = {}
						local max_idx = 0
						if turn.images and #turn.images > 0 then
							for _, img in ipairs(turn.images) do
								local copy = table.clone(img)
								if copy.b64 == "" and copy.source_path and copy.source_path ~= "" then
									local ok_r, raw_bytes = pcall(tern.fs.read, copy.source_path, 12 * 1024 * 1024)
									if ok_r and type(raw_bytes) == "string" and #raw_bytes > 0 then
										copy.b64 = tern.base64.encode(raw_bytes)
									end
								end
								if copy.b64 ~= "" then
									table.insert(restored_imgs, copy)
									if copy.index > max_idx then
										max_idx = copy.index
									end
								end
							end
						end
						s.images = restored_imgs
						s.next_image_index = max_idx + 1
						state_mod.sync_autocomplete(s)
						schedule_draft_save(s, cx)
						schedule_render(s, cx, true)
						sync_focus(s, cx, true)
						break
					end
				end
			elseif act == "copy_turn" then
				for _, turn in ipairs(s.turns) do
					if turn.id == val then
						state_mod.materialize_turn(turn)
						cx:copy(turn.text)
						cx:toast("success", "Copied to clipboard")
						break
					end
				end
			elseif act == "retry_turn" then
				for _, turn in ipairs(s.turns) do
					if turn.id == val and turn.retry_prompt and turn.retry_prompt ~= "" then
						local atts = if turn.retry_attachments then util.clone_array(turn.retry_attachments) else {}
						local imgs = if turn.retry_images then util.clone_array(turn.retry_images) else nil
						send_prompt_blocks(s, cx, turn.retry_prompt, atts, imgs)
						break
					end
				end
			elseif act == "remove_extra_dir" then
				local idx = tonumber(val)
				if idx and s.extra_dirs[idx] then
					table.remove(s.extra_dirs, idx)
					pcall(function()
						cx:save()
					end)
					s.overlay = "none"
					s.overlay_filter = ""
					s.overlay_filter_cursor = 0
					s.pending_launch_resume = s.session_id
					connect_acp(s, cx)
				end
			elseif act == "pref_toggle" then
				handle_pref_toggle(val, nil)
			elseif act == "pref_cycle" then
				handle_pref_cycle(val)
			elseif act == "pref_pin_current_model" then
				local mopt = state_mod.get_config_option(s, "model")
				local topt = state_mod.get_config_option(s, "thought_level")
				if mopt and mopt.currentValue ~= "" then
					s.prefs.default_model = mopt.currentValue
					s.saved_model = mopt.currentValue
				end
				if topt and topt.currentValue ~= "" then
					s.prefs.default_thought_level = topt.currentValue
					s.saved_thought = topt.currentValue
				end
				config.save_prefs(s.prefs)
				cx:toast("success", "Pinned current model & thinking level as defaults")
				schedule_render(s, cx, true)
			elseif act == "copy_exe_path" then
				cx:copy(config.find_agy_executable(s.prefs))
				cx:toast("success", "Copied agy executable path")
			elseif act == "pref_reset_cat" then
				local prev_skip = s.prefs.skip_permissions
				local prev_sb = s.prefs.sandbox_mode
				local prev_tel = s.prefs.disable_telemetry
				local prev_defc = s.prefs.include_default_customizations
				local prev_pps = s.prefs.process_per_session
				local prev_exe = s.prefs.agy_path
				config.reset_category(s.prefs, val)
				config.save_prefs(s.prefs)
				s.all_thoughts_open = s.prefs.expand_thinking
				if val == "model" then
					s.saved_model = nil
					s.saved_thought = nil
					s.auto_compacted_at_usage = 0
				elseif val == "permissions" then
					s.saved_mode = nil
				elseif val == "workspace" then
					s.file_cache_at = 0
				elseif val == "cli" and s.client then
					s.client.max_log = s.prefs.max_log_entries
				end
				state_mod.bump_render_rev(s)
				if
					s.prefs.skip_permissions ~= prev_skip
					or s.prefs.sandbox_mode ~= prev_sb
					or s.prefs.disable_telemetry ~= prev_tel
					or s.prefs.include_default_customizations ~= prev_defc
					or s.prefs.process_per_session ~= prev_pps
					or s.prefs.agy_path ~= prev_exe
				then
					s.needs_reconnect = true
				end
				cx:toast("info", "Reset section to defaults")
				schedule_render(s, cx, true)
			elseif act == "pref_reset_all" then
				local prev_skip = s.prefs.skip_permissions
				local prev_sb = s.prefs.sandbox_mode
				local prev_tel = s.prefs.disable_telemetry
				local prev_defc = s.prefs.include_default_customizations
				local prev_pps = s.prefs.process_per_session
				local prev_exe = s.prefs.agy_path
				s.prefs = config.defaults()
				config.save_prefs(s.prefs)
				s.all_thoughts_open = s.prefs.expand_thinking
				s.saved_model = nil
				s.saved_thought = nil
				s.saved_mode = nil
				s.auto_compacted_at_usage = 0
				s.file_cache_at = 0
				state_mod.bump_render_rev(s)
				if s.client then
					s.client.max_log = s.prefs.max_log_entries
				end
				if
					s.prefs.skip_permissions ~= prev_skip
					or s.prefs.sandbox_mode ~= prev_sb
					or s.prefs.disable_telemetry ~= prev_tel
					or s.prefs.include_default_customizations ~= prev_defc
					or s.prefs.process_per_session ~= prev_pps
					or s.prefs.agy_path ~= prev_exe
				then
					s.needs_reconnect = true
				end
				cx:toast("info", "Reset all Antigravity plugin settings to defaults")
				schedule_render(s, cx, true)
			elseif act == "cli_toggle" then
				handle_cli_toggle(val, nil)
			elseif act == "cli_cycle" then
				if not s.agy_env then
					s.agy_env = agy_config.load_environment()
				end
				local env_info = s.agy_env :: agy_config.AgyEnvironment
				if val == "toolPermission" then
					env_info.cli_settings.toolPermission = cycle_in_list(
						env_info.cli_settings.toolPermission,
						{ "always-proceed", "auto-decide", "ask-every-time" }
					)
					local ok_s, err_s = agy_config.save_cli_settings(env_info.cli_settings)
					if ok_s then
						cx:toast("success", "Updated Antigravity toolPermission: " .. env_info.cli_settings.toolPermission)
					else
						cx:toast("error", "Failed to save Antigravity settings", tostring(err_s))
					end
				end
				schedule_render(s, cx, true)
			elseif act == "cli_trust_cwd" then
				if not s.agy_env then
					s.agy_env = agy_config.load_environment()
				end
				local env_info = s.agy_env :: agy_config.AgyEnvironment
				local exists = false
				for _, w in ipairs(env_info.cli_settings.trustedWorkspaces) do
					if util.same_path(w, s.cwd) then
						exists = true
						break
					end
				end
				if not exists then
					table.insert(env_info.cli_settings.trustedWorkspaces, s.cwd)
					local ok_s, err_s = agy_config.save_cli_settings(env_info.cli_settings)
					if ok_s then
						cx:toast("success", "Trusted workspace", s.cwd)
					else
						cx:toast("error", "Failed to save trusted workspace", tostring(err_s))
					end
				else
					cx:toast("info", "Workspace is already trusted")
				end
				schedule_render(s, cx, true)
			elseif act == "cli_untrust_ws" then
				local idx = tonumber(val)
				if s.agy_env and idx and s.agy_env.cli_settings.trustedWorkspaces[idx] then
					local removed = table.remove(s.agy_env.cli_settings.trustedWorkspaces, idx)
					local ok_s, err_s = agy_config.save_cli_settings(s.agy_env.cli_settings)
					if ok_s then
						cx:toast("info", "Removed trusted workspace")
					else
						if removed then
							table.insert(s.agy_env.cli_settings.trustedWorkspaces, idx, removed)
						end
						cx:toast("error", "Failed to save Antigravity settings", tostring(err_s))
					end
					schedule_render(s, cx, true)
				end
			elseif act == "agy_env_reload" then
				s.agy_env = agy_config.load_environment()
				cx:toast("info", "Reloaded ~/.gemini configuration")
				schedule_render(s, cx, true)
			elseif act == "open_file" and val ~= "" then
				s.overlay = "none"
				schedule_render(s, cx, true)
				pcall(function()
					cx:open(val)
				end)
			elseif act == "copy_log_entry" then
				local entries = state_mod.filtered_traffic(s)
				local chosen: acp.TrafficEntry? = nil
				if s.log_selected then
					for _, e in ipairs(entries) do
						if e.seq == s.log_selected then
							chosen = e
							break
						end
					end
				end
				if not chosen then
					chosen = entries[math.clamp(s.overlay_index, 1, math.max(1, #entries))]
				end
				if chosen then
					cx:copy(chosen.raw)
					cx:toast("success", "Copied ACP message #" .. tostring(chosen.seq))
				end
			elseif act == "copy_log_all" then
				if s.client then
					-- Compact JSON (capped to newest 250 entries) so copying never exceeds Tern's 2s Luau budget
					local all = s.client.traffic
					local slice: { acp.TrafficEntry } = {}
					local start_i = math.max(1, #all - 249)
					for i = start_i, #all do
						table.insert(slice, all[i])
					end
					cx:copy(util.safe_json(tern.json.array(slice), false))
					cx:toast("success", string.format("Copied %d ACP log entries", #slice))
				end
			elseif act == "copy_session_id" then
				if s.session_id and s.session_id ~= "" then
					cx:copy(s.session_id)
					cx:toast("success", "Copied session ID", s.session_id)
				else
					cx:toast("info", "No active session ID yet")
				end
			elseif act == "copy_plan" then
				if #s.plan > 0 then
					local lines: { string } = {}
					for idx, entry in ipairs(s.plan) do
						local mark = if entry.status == "completed"
							then "[x]"
							elseif entry.status == "in_progress" then "[~]"
							else "[ ]"
						table.insert(lines, string.format("%d. %s %s", idx, mark, entry.content))
					end
					cx:copy(table.concat(lines, "\n"))
					cx:toast("success", "Copied plan to clipboard")
				end
			elseif act == "plan_approve" then
				submit_text(s, cx, "Approved — proceed with the plan.")
			elseif act == "plan_feedback" then
				push_undo(s)
				s.input_text = "Feedback on the plan: "
				s.input_cursor = #s.input_text
				s.input_anchor = nil
				s.input_preferred_col = nil
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				schedule_render(s, cx, true)
				sync_focus(s, cx, true)
			end
		end
	end,

	key = function(s: ChatState, key: Key, cx: BlockCx): boolean?
		local name = string.lower(key.name)
		local is_mac = tern.runtime.os == "macos"
		local primary = if is_mac then (key.meta and not key.ctrl and not key.alt) else (key.ctrl and not key.meta and not key.alt)

		-- 1. Escape closes flyover first, then clears search filter, then closes overlay/autocomplete/permission/turn
		if name == "escape" then
			if s.settings_dropdown then
				s.settings_dropdown = nil
				return true
			end
			if (s.overlay == "settings" or s.overlay == "switch" or s.overlay == "sessions") and s.overlay_filter ~= "" then
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				s.overlay_index = 1
				if s.overlay == "switch" then
					local flat = model_ui.switcher_flat(s)
					s.switch_selected_id = if #flat > 0 then flat[1].value else nil
				end
				return true
			end
			if s.overlay ~= "none" then
				local was_settings = (s.overlay == "settings")
				s.overlay = "none"
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				if was_settings and s.needs_reconnect then
					cx:toast("info", "CLI launch flags updated — run /reconnect when ready to apply")
				end
				schedule_render(s, cx, true)
				sync_focus(s, cx, true)
				return true
			end
			if s.ac_mode ~= "none" then
				s.ac_mode = "none"
				s.ac_query = ""
				return true
			end
			if s.pending_permission then
				answer_permission(s, cx, nil)
				return true
			end
			if s.phase == "working" and s.client and s.session_id then
				cancel_active_turn(s, cx)
				return true
			end
			return false
		end

		-- 2. Modal overlay & `/switch` quick switcher keyboard navigation
		if s.overlay ~= "none" then
			-- When a Settings flyover dropdown is open, capture Up/Down/Enter and block stray typing into background search!
			if s.overlay == "settings" and s.settings_dropdown then
				local spec = settings_ui.get_dropdown_spec(s, s.settings_dropdown)
				local count = if spec then #spec.options else 0
				if name == "up" and count > 0 then
					s.settings_dd_index = if s.settings_dd_index <= 1 then count else (s.settings_dd_index - 1)
					return true
				elseif name == "down" and count > 0 then
					s.settings_dd_index = if s.settings_dd_index >= count then 1 else (s.settings_dd_index + 1)
					return true
				elseif name == "enter" and spec and count > 0 then
					local chosen = spec.options[math.clamp(s.settings_dd_index, 1, count)]
					if chosen then
						local dd_k = s.settings_dropdown
						s.settings_dropdown = nil
						-- Reuse existing dropdown handler by dispatching settings_dd_pick
						local sep_val = dd_k .. "|" .. chosen.value
						if dd_k == "composer_shape" then
							s.prefs.composer_shape = chosen.value :: any
						elseif dd_k == "submit_key" then
							s.prefs.submit_key = chosen.value :: any
						elseif dd_k == "tool_density" then
							s.prefs.tool_density = chosen.value :: any
						elseif dd_k == "tool_output_cap" then
							s.prefs.tool_output_cap = tonumber(chosen.value) or s.prefs.tool_output_cap
						elseif dd_k == "context_warn_pct" then
							s.prefs.context_warn_pct = tonumber(chosen.value) or s.prefs.context_warn_pct
						elseif dd_k == "auto_compact_tokens" then
							s.prefs.auto_compact_tokens = tonumber(chosen.value) or s.prefs.auto_compact_tokens
							s.auto_compacted_at_usage = 0
						elseif dd_k == "file_scan_depth" then
							s.prefs.file_scan_depth = tonumber(chosen.value) or s.prefs.file_scan_depth
							s.file_cache_at = 0
						elseif dd_k == "max_attach_kb" then
							s.prefs.max_attach_kb = tonumber(chosen.value) or s.prefs.max_attach_kb
						elseif dd_k == "max_log_entries" then
							local n = tonumber(chosen.value)
							if n then
								s.prefs.max_log_entries = n
								if s.client then
									s.client.max_log = n
								end
							end
						elseif dd_k == "default_model" then
							s.prefs.default_model = chosen.value
							s.saved_model = if chosen.value ~= "" then chosen.value else nil
						elseif dd_k == "default_thought_level" then
							s.prefs.default_thought_level = chosen.value
							s.saved_thought = if chosen.value ~= "" then chosen.value else nil
						elseif dd_k == "default_mode" then
							if chosen.value == "full-access" then
								if not s.prefs.skip_permissions then
									s.prefs.skip_permissions = true
									s.needs_reconnect = true
								end
							else
								if s.prefs.skip_permissions then
									s.prefs.skip_permissions = false
									s.needs_reconnect = true
								end
								s.prefs.default_mode = chosen.value
								s.saved_mode = if chosen.value ~= "" then chosen.value else nil
							end
						elseif dd_k == "cli_tool_perm" then
							if not s.agy_env then
								refresh_agents_md_size(s)
							end
							if s.agy_env then
								s.agy_env.cli_settings.toolPermission = chosen.value
								local ok_s, err_s = agy_config.save_cli_settings(s.agy_env.cli_settings)
								if ok_s then
									cx:toast("success", "Updated Antigravity toolPermission: " .. chosen.value)
								else
									cx:toast("error", "Failed to save Antigravity settings", tostring(err_s))
								end
							end
							return true
						end
						local _ = sep_val
						config.save_prefs(s.prefs)
						state_mod.bump_render_rev(s)
					end
					return true
				end
				return true -- Swallow other keys while flyover modal is open
			end

			if s.overlay == "switch" then
				if name == "up" then
					local flat = model_ui.switcher_flat(s)
					if #flat > 0 then
						s.overlay_index = if s.overlay_index <= 1 then #flat else (s.overlay_index - 1)
						s.switch_selected_id = flat[s.overlay_index].value
						return true
					end
					return false
				elseif name == "down" then
					local flat = model_ui.switcher_flat(s)
					if #flat > 0 then
						s.overlay_index = if s.overlay_index >= #flat then 1 else (s.overlay_index + 1)
						s.switch_selected_id = flat[s.overlay_index].value
						return true
					end
					return false
				elseif name == "left" and not key.ctrl and not key.alt and not key.meta then
					return step_switcher_level(s, -1)
				elseif name == "right" and not key.ctrl and not key.alt and not key.meta then
					return step_switcher_level(s, 1)
				elseif name == "tab" then
					return cycle_switcher_scope(s, if key.shift then -1 else 1)
				elseif name == "enter" then
					activate_overlay_selection(s, cx, nil)
					return true
				elseif name == "backspace" or (key.ctrl and name == "w") then
					local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
					if fc > 0 then
						local nf, nfc
						if key.ctrl or key.alt then
							nf, nfc = composer_edit.delete_back_word(s.overlay_filter, fc)
						else
							nf, nfc = composer_edit.delete_back_char(s.overlay_filter, fc)
						end
						s.overlay_filter = nf
						s.overlay_filter_cursor = nfc
						local flat = model_ui.switcher_flat(s)
						s.overlay_index = 1
						s.switch_selected_id = if #flat > 0 then flat[1].value else nil
						return true
					end
					return false
				elseif key.ctrl and name == "u" then
					if #s.overlay_filter > 0 then
						s.overlay_filter = ""
						s.overlay_filter_cursor = 0
						local flat = model_ui.switcher_flat(s)
						s.overlay_index = 1
						s.switch_selected_id = if #flat > 0 then flat[1].value else nil
						return true
					end
					return false
				elseif name == "paste" and type(key.text) == "string" then
					local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
					local clean = string.gsub(key.text, "[\r\n]+", " ")
					s.overlay_filter, s.overlay_filter_cursor = composer_edit.insert(s.overlay_filter, fc, clean)
					local flat = model_ui.switcher_flat(s)
					s.overlay_index = 1
					s.switch_selected_id = if #flat > 0 then flat[1].value else nil
					return true
				elseif key.text and #key.text > 0 and not key.ctrl and not key.alt and not key.meta then
					local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
					s.overlay_filter, s.overlay_filter_cursor = composer_edit.insert(s.overlay_filter, fc, key.text)
					local flat = model_ui.switcher_flat(s)
					s.overlay_index = 1
					s.switch_selected_id = if #flat > 0 then flat[1].value else nil
					return true
				end
				return false
			end

			if name == "up" then
				local n = overlay_item_count(s)
				if n > 0 then
					s.overlay_index = if s.overlay_index <= 1 then n else (s.overlay_index - 1)
					if s.overlay == "log" then
						local entries = state_mod.filtered_traffic(s)
						s.log_selected = if entries[s.overlay_index] then entries[s.overlay_index].seq else nil
					end
					return true
				end
				return false
			elseif name == "down" then
				local n = overlay_item_count(s)
				if n > 0 then
					s.overlay_index = if s.overlay_index >= n then 1 else (s.overlay_index + 1)
					if s.overlay == "log" then
						local entries = state_mod.filtered_traffic(s)
						s.log_selected = if entries[s.overlay_index] then entries[s.overlay_index].seq else nil
					end
					return true
				end
				return false
			elseif name == "left" and not key.ctrl and not key.alt and not key.meta then
				local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
				if fc > 0 then
					s.overlay_filter_cursor = composer_edit.prev_char(s.overlay_filter, fc)
					return true
				end
				return false
			elseif name == "right" and not key.ctrl and not key.alt and not key.meta then
				local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
				if fc < #s.overlay_filter then
					s.overlay_filter_cursor = composer_edit.next_char(s.overlay_filter, fc)
					return true
				end
				return false
			elseif name == "tab" and s.overlay == "sessions" then
				s.sessions_scope = if s.sessions_scope == "cwd" then "all" else "cwd"
				s.overlay_index = 1
				return true
			elseif name == "enter" then
				activate_overlay_selection(s, cx, nil)
				return true
			elseif name == "backspace" or (key.ctrl and name == "w") then
				local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
				if fc > 0 then
					local nf, nfc
					if key.ctrl or key.alt then
						nf, nfc = composer_edit.delete_back_word(s.overlay_filter, fc)
					else
						nf, nfc = composer_edit.delete_back_char(s.overlay_filter, fc)
					end
					s.overlay_filter = nf
					s.overlay_filter_cursor = nfc
					s.overlay_index = 1
					return true
				end
				return false
			elseif key.ctrl and name == "u" then
				if #s.overlay_filter > 0 then
					s.overlay_filter = ""
					s.overlay_filter_cursor = 0
					s.overlay_index = 1
					return true
				end
				return false
			elseif name == "paste" and type(key.text) == "string" then
				local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
				local clean = string.gsub(key.text, "[\r\n]+", " ")
				s.overlay_filter, s.overlay_filter_cursor = composer_edit.insert(s.overlay_filter, fc, clean)
				s.overlay_index = 1
				return true
			elseif key.text and #key.text > 0 and not key.ctrl and not key.alt and not key.meta then
				local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
				s.overlay_filter, s.overlay_filter_cursor = composer_edit.insert(s.overlay_filter, fc, key.text)
				s.overlay_index = 1
				return true
			end
			return false
		end

		-- 3. Permission quick-pick keys (1..4) when input is empty
		if s.pending_permission and s.input_text == "" and not key.ctrl and not key.alt and not key.meta then
			local digit = tonumber(name)
			if digit and digit >= 1 and digit <= #s.pending_permission.options then
				answer_permission(s, cx, digit)
				return true
			end
		end

		-- 4. Global chat shortcuts (exact OMP bindings!)
		-- Shift+Tab cycles Thinking level (Low / Medium / High / Extra) just like OMP!
		if name == "tab" and key.shift and not key.ctrl and not key.alt and not key.meta then
			cycle_config_option(s, cx, "thought_level")
			return true
		end
		-- Alt+P opens OMP's floating `/switch` quick model switcher!
		if key.alt and not key.ctrl and not key.meta and name == "p" then
			s.overlay = "switch"
			init_switch_overlay_state(s)
			schedule_render(s, cx, true)
			sync_focus(s, cx, true)
			return true
		end
		if primary then
			if name == "z" then
				if key.shift then
					if perform_redo(s) then
						schedule_draft_save(s, cx)
						return true
					end
				else
					if perform_undo(s) then
						schedule_draft_save(s, cx)
						return true
					end
				end
				return false
			elseif name == "y" and not is_mac then
				if perform_redo(s) then
					schedule_draft_save(s, cx)
					return true
				end
				return false
			elseif name == "a" then
				if #s.input_text > 0 then
					s.input_anchor = 0
					s.input_cursor = #s.input_text
					s.input_preferred_col = nil
					s.last_undo_kind = nil
					return true
				end
				return false
			elseif name == "x" then
				local sel_s, sel_e = composer_edit.selection_bounds(s.input_cursor, s.input_anchor)
				if sel_s ~= nil and sel_e ~= nil then
					cx:copy(string.sub(s.input_text, sel_s + 1, sel_e))
					delete_selection_if_any(s)
					state_mod.prune_removed_images(s)
					state_mod.sync_autocomplete(s)
					schedule_draft_save(s, cx)
					return true
				end
				return false
			elseif name == "c" then
				local sel_s, sel_e = composer_edit.selection_bounds(s.input_cursor, s.input_anchor)
				if sel_s ~= nil and sel_e ~= nil then
					cx:copy(string.sub(s.input_text, sel_s + 1, sel_e))
					return true
				elseif not is_mac and s.phase == "working" and s.client and s.session_id then
					cancel_active_turn(s, cx)
					return true
				end
			end
		end
		if key.ctrl and not key.alt and not key.meta then
			if name == "o" then
				build_command_actions(s, cx).toggle_thoughts()
				return true
			elseif name == "m" and key.shift then
				s.overlay = "switch"
				init_switch_overlay_state(s)
				schedule_render(s, cx, true)
				sync_focus(s, cx, true)
				return true
			elseif name == "s" and key.shift then
				s.overlay = "sessions"
				s.overlay_filter = ""
				s.overlay_filter_cursor = 0
				s.overlay_index = 1
				fetch_sessions_list(s, cx, false)
				schedule_render(s, cx, true)
				sync_focus(s, cx, true)
				return true
			elseif is_mac and name == "c" and s.phase == "working" and s.client and s.session_id then
				cancel_active_turn(s, cx)
				return true
			end
		end

		-- 5. Inline autocomplete navigation
		if s.ac_mode ~= "none" and not key.shift then
			local count = if s.ac_mode == "slash"
				then #commands.match_slash(s, s.ac_query, 10)
				else #commands.match_files(s, s.ac_query, 10)
			if count > 0 then
				if name == "up" then
					s.ac_index = if s.ac_index <= 1 then count else (s.ac_index - 1)
					return true
				elseif name == "down" then
					s.ac_index = if s.ac_index >= count then 1 else (s.ac_index + 1)
					return true
				elseif name == "tab" or name == "enter" then
					local accepted = accept_autocomplete(s, cx, nil, name == "enter")
					if accepted then
						s.input_anchor = nil
						s.input_preferred_col = nil
						schedule_draft_save(s, cx)
					end
					return accepted
				end
			end
		end

		-- 5b. Inline OMP-style next-word ghost completion (Tab or Right at end of prompt)
		if s.ac_mode == "none" and s.input_anchor == nil and not key.ctrl and not key.alt and not key.meta and not key.shift then
			if s.input_cursor == #s.input_text and (name == "tab" or name == "right") then
				local ghost, q = word_predict.predict(s)
				if ghost and ghost ~= "" then
					replace_selection_or_insert(s, ghost, "paste")
					if q then
						word_predict.feedback(q.before, q.prefix, ghost, true)
					end
					state_mod.sync_autocomplete(s)
					schedule_draft_save(s, cx)
					return true
				end
			end
		end

		-- 6. Enter to send (or Ctrl+Enter when configured)
		if name == "enter" then
			local should_send = if s.prefs.submit_key == "ctrl_enter"
				then (key.ctrl or key.meta)
				else (not key.shift and not key.alt)
			if should_send then
				submit_text(s, cx, s.input_text)
				return true
			else
				replace_selection_or_insert(s, "\n", "newline")
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
		end

		-- 7. Full Up / Down multiline caret navigation, Shift+Up/Down selection, & history recall
		if name == "up" or name == "down" then
			if key.shift then
				local prev_cur = s.input_cursor
				s.input_anchor = s.input_anchor or prev_cur
				if name == "up" then
					local nc, col, moved = composer_edit.move_up(s.input_text, s.input_cursor, s.input_preferred_col)
					s.input_cursor = if moved then nc else 0
					s.input_preferred_col = if moved then col else nil
				else
					local nc, col, moved = composer_edit.move_down(s.input_text, s.input_cursor, s.input_preferred_col)
					s.input_cursor = if moved then nc else #s.input_text
					s.input_preferred_col = if moved then col else nil
				end
				if s.input_anchor == s.input_cursor then
					s.input_anchor = nil
				end
				state_mod.sync_autocomplete(s)
				return true
			end

			s.input_anchor = nil
			local has_nl = string.find(s.input_text, "\n", 1, true) ~= nil
			if has_nl then
				if name == "up" then
					local nc, col, moved = composer_edit.move_up(s.input_text, s.input_cursor, s.input_preferred_col)
					if moved then
						s.input_cursor = nc
						s.input_preferred_col = col
						state_mod.sync_autocomplete(s)
						return true
					elseif s.history_index == nil and s.input_cursor > 0 then
						s.input_cursor = 0
						s.input_preferred_col = nil
						state_mod.sync_autocomplete(s)
						return true
					end
				else
					local nc, col, moved = composer_edit.move_down(s.input_text, s.input_cursor, s.input_preferred_col)
					if moved then
						s.input_cursor = nc
						s.input_preferred_col = col
						state_mod.sync_autocomplete(s)
						return true
					elseif s.history_index == nil and s.input_cursor < #s.input_text then
						s.input_cursor = #s.input_text
						s.input_preferred_col = nil
						state_mod.sync_autocomplete(s)
						return true
					end
				end
			end

			-- History recall at top/bottom boundary or on single-line prompt
			if #s.history > 0 then
				if name == "up" then
					if s.history_index == nil then
						push_undo(s, "history")
						s.history_draft = s.input_text
						s.history_index = #s.history
					elseif s.history_index > 1 then
						s.history_index -= 1
					end
					s.input_text = s.history[s.history_index :: number] or ""
					s.input_cursor = #s.input_text
					s.input_preferred_col = nil
					s.last_undo_kind = nil
					state_mod.sync_autocomplete(s)
					schedule_draft_save(s, cx)
					return true
				elseif name == "down" and s.history_index ~= nil then
					if s.history_index < #s.history then
						s.history_index += 1
						s.input_text = s.history[s.history_index :: number] or ""
					else
						s.history_index = nil
						s.input_text = s.history_draft
					end
					s.input_cursor = #s.input_text
					s.input_preferred_col = nil
					s.last_undo_kind = nil
					state_mod.sync_autocomplete(s)
					schedule_draft_save(s, cx)
					return true
				end
			end

			-- Single-line Up -> line start, Down -> line end when not recalling history
			if name == "up" and s.input_cursor > 0 then
				s.input_cursor = 0
				s.input_preferred_col = nil
				state_mod.sync_autocomplete(s)
				return true
			elseif name == "down" and s.input_cursor < #s.input_text then
				s.input_cursor = #s.input_text
				s.input_preferred_col = nil
				state_mod.sync_autocomplete(s)
				return true
			end
			return false
		end

		-- 8. Full OMP-grade composer editing (selection-aware delete/insert, Shift+Arrows, Ctrl+Shift+Arrows, word jump, line kill, image paste!)
		if name == "backspace" then
			if delete_selection_if_any(s) then
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			if s.input_cursor > 0 then
				push_undo(s, "delete")
				if key.ctrl or key.alt or key.meta then
					s.input_text, s.input_cursor = composer_edit.delete_back_word(s.input_text, s.input_cursor)
				else
					s.input_text, s.input_cursor = composer_edit.delete_back_char(s.input_text, s.input_cursor)
				end
				s.input_preferred_col = nil
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			return false
		elseif name == "delete" then
			if delete_selection_if_any(s) then
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			if s.input_cursor < #s.input_text then
				push_undo(s, "delete")
				if key.ctrl or key.alt or key.meta then
					s.input_text, s.input_cursor = composer_edit.delete_fwd_word(s.input_text, s.input_cursor)
				else
					s.input_text, s.input_cursor = composer_edit.delete_fwd_char(s.input_text, s.input_cursor)
				end
				s.input_preferred_col = nil
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			return false
		elseif key.ctrl and not key.alt and not key.meta and name == "w" then
			if delete_selection_if_any(s) then
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			if s.input_cursor > 0 then
				push_undo(s, "delete")
				s.input_text, s.input_cursor = composer_edit.delete_back_word(s.input_text, s.input_cursor)
				s.input_preferred_col = nil
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			return false
		elseif key.ctrl and not key.alt and not key.meta and name == "u" then
			if delete_selection_if_any(s) then
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			if s.input_cursor > 0 then
				push_undo(s, "delete")
				s.input_text, s.input_cursor = composer_edit.kill_to_line_start(s.input_text, s.input_cursor)
				s.input_preferred_col = nil
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			return false
		elseif key.ctrl and not key.alt and not key.meta and name == "k" then
			if delete_selection_if_any(s) then
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			if s.input_cursor < #s.input_text then
				push_undo(s, "delete")
				s.input_text, s.input_cursor = composer_edit.kill_to_line_end(s.input_text, s.input_cursor)
				s.input_preferred_col = nil
				state_mod.prune_removed_images(s)
				state_mod.sync_autocomplete(s)
				schedule_draft_save(s, cx)
				return true
			end
			return false
		elseif name == "left" then
			s.input_preferred_col = nil
			s.last_undo_kind = nil
			if key.shift then
				s.input_anchor = s.input_anchor or s.input_cursor
				if key.ctrl or key.alt then
					s.input_cursor = composer_edit.prev_word(s.input_text, s.input_cursor)
				else
					s.input_cursor = composer_edit.prev_char(s.input_text, s.input_cursor)
				end
				if s.input_anchor == s.input_cursor then
					s.input_anchor = nil
				end
			else
				local sel_s, _ = composer_edit.selection_bounds(s.input_cursor, s.input_anchor)
				if sel_s ~= nil and not key.ctrl and not key.alt then
					s.input_cursor = sel_s
				elseif key.ctrl or key.alt then
					s.input_cursor = composer_edit.prev_word(s.input_text, s.input_cursor)
				else
					s.input_cursor = composer_edit.prev_char(s.input_text, s.input_cursor)
				end
				s.input_anchor = nil
			end
			state_mod.sync_autocomplete(s)
			return true
		elseif name == "right" then
			s.input_preferred_col = nil
			s.last_undo_kind = nil
			if key.shift then
				s.input_anchor = s.input_anchor or s.input_cursor
				if key.ctrl or key.alt then
					s.input_cursor = composer_edit.next_word(s.input_text, s.input_cursor)
				else
					s.input_cursor = composer_edit.next_char(s.input_text, s.input_cursor)
				end
				if s.input_anchor == s.input_cursor then
					s.input_anchor = nil
				end
			else
				local _, sel_e = composer_edit.selection_bounds(s.input_cursor, s.input_anchor)
				if sel_e ~= nil and not key.ctrl and not key.alt then
					s.input_cursor = sel_e
				elseif key.ctrl or key.alt then
					s.input_cursor = composer_edit.next_word(s.input_text, s.input_cursor)
				else
					s.input_cursor = composer_edit.next_char(s.input_text, s.input_cursor)
				end
				s.input_anchor = nil
			end
			state_mod.sync_autocomplete(s)
			return true
		elseif name == "home" or (tern.runtime.os ~= "windows" and key.ctrl and not key.alt and not key.meta and name == "a") then
			s.input_preferred_col = nil
			s.last_undo_kind = nil
			local target = if key.ctrl and name == "home" then 0 else composer_edit.line_start(s.input_text, s.input_cursor)
			if key.shift then
				s.input_anchor = s.input_anchor or s.input_cursor
				s.input_cursor = target
				if s.input_anchor == s.input_cursor then
					s.input_anchor = nil
				end
			else
				s.input_anchor = nil
				s.input_cursor = target
			end
			state_mod.sync_autocomplete(s)
			return true
		elseif name == "end" or (tern.runtime.os ~= "windows" and key.ctrl and not key.alt and not key.meta and name == "e") then
			s.input_preferred_col = nil
			s.last_undo_kind = nil
			local target = if key.ctrl and name == "end" then #s.input_text else composer_edit.line_end(s.input_text, s.input_cursor)
			if key.shift then
				s.input_anchor = s.input_anchor or s.input_cursor
				s.input_cursor = target
				if s.input_anchor == s.input_cursor then
					s.input_anchor = nil
				end
			else
				s.input_anchor = nil
				s.input_cursor = target
			end
			state_mod.sync_autocomplete(s)
			return true
		elseif name == "paste" then
			local txt = if type(key.text) == "string" then key.text else ""
			if txt == "" then
				-- Empty text paste means an image is on the clipboard (avoids spawning PowerShell on text Ctrl+V!)
				attach_clipboard_image(s, cx, true)
				return false
			end
			-- If user pasted a single existing local image path, insert as positional `[Image #N]`!
			if not string.find(txt, "[\r\n]") and infer_image_mime(util.trim(txt)) then
				if attach_image_from_path(s, cx, txt) then
					schedule_draft_save(s, cx)
					return true
				end
			end
			txt = string.gsub(txt, "\r\n", "\n")
			txt = string.gsub(txt, "\r", "\n")
			replace_selection_or_insert(s, txt, "paste")
			state_mod.sync_autocomplete(s)
			schedule_draft_save(s, cx)
			return true
		elseif key.text and #key.text > 0 and not key.ctrl and not key.alt and not key.meta then
			local is_ws = string.match(key.text, "%s") ~= nil
			replace_selection_or_insert(s, key.text, if is_ws then "space" else "type-word")
			state_mod.sync_autocomplete(s)
			schedule_draft_save(s, cx)
			return true
		end

		return false
	end,
})

-- Clean up pane summary and flush any unsent draft when a pane exits
tern.on("pane_exited", function(ev: PaneExitedEvent, _cx: EffectCx)
	local s = live_blocks[ev.pane]
	if s then
		cancel_render_timer(s)
		flush_draft_save(s)
		if s.client then
			s.client:stop()
		end
		live_blocks[ev.pane] = nil
	end
	config.remove_pane_summary(ev.pane)
end)

-- Stop all supervised agy child processes & flush all unsent drafts cleanly on plugin reload / unload
tern.on("unload", function()
	for pane, s in pairs(live_blocks) do
		cancel_render_timer(s)
		flush_draft_save(s)
		if s.client then
			s.client:stop()
		end
		config.remove_pane_summary(pane)
	end
	live_blocks = {}
end)
