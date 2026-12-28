--!strict
-- Complete chat state machine, ACP session update handler, @file scanner, and overlay state.

local acp = require("./acp")
local agy_config = require("./agy_config")
local composer_edit = require("./composer_edit")
local config = require("./config")
local pricing = require("./pricing")
local util = require("./util")

local M = {}

export type ConfigSelectOption = {
	value: string,
	name: string,
	description: string?,
}

export type ConfigOption = {
	id: string,
	name: string,
	category: string?,
	type: string?,
	currentValue: string,
	options: { ConfigSelectOption },
}

export type ModeOption = {
	id: string,
	name: string,
	description: string?,
}

export type AvailableCommand = {
	name: string,
	description: string?,
	is_core: boolean,
}

export type ToolContentBlock = {
	kind: "text" | "diff" | "code" | "image",
	text: string?,
	path: string?,
	old_text: string?,
	new_text: string?,
	cached_added: number?,
	cached_removed: number?,
	cached_udiff: string?,
	lang: string?,
	mime: string?,
	blob_id: string?,
}

export type ToolCallItem = {
	id: string,
	kind: string,
	name: string,
	raw_name: string,
	title: string,
	target: string,
	status: "pending" | "in_progress" | "completed" | "failed" | "cancelled",
	locations: { string },
	raw_input: any?,
	raw_output: any?,
	contents: { ToolContentBlock },
	cached_output_text: string?,
	cached_output_valid: boolean?,
	cached_input_json: string?,
	started_at: number,
	ended_at: number?,
	replayed: boolean,
	collapsed: boolean,
}

export type AssistantPart =
	{ kind: "thought", id: string, text: string, _chunks: { string }?, started_at: number, ended_at: number?, replayed: boolean, collapsed: boolean, live: boolean }
	| { kind: "text", id: string, text: string, _chunks: { string }? }
	| { kind: "tool", id: string, tool: ToolCallItem }

export type ImageAttachment = {
	index: number,
	mime: string,
	b64: string,
	blob_id: string,
	size_bytes: number,
	label: string,
	source_path: string?,
}

export type Turn = {
	id: string,
	role: "user" | "assistant" | "notice" | "error",
	text: string,
	raw_text: string?,
	source_tag: string?,
	attachments: { string }?,
	images: { ImageAttachment }?,
	parts: { AssistantPart }?,
	started_at: number,
	wall_time: number?,
	ended_at: number?,
	replayed: boolean?,
	stop_reason: string?,
	usage_used: number?,
	usage_size: number?,
	turn_input_tokens: number?,
	turn_output_tokens: number?,
	turn_cost_usd: number?,
	retry_prompt: string?,
	retry_attachments: { string }?,
	retry_images: { ImageAttachment }?,
	_text_chunks: { string }?,
	_cached_nodes: { Node }?,
	_cached_rev: number?,
}

export type PlanEntry = {
	id: string?,
	content: string,
	status: string,
	priority: string?,
}

export type PermissionOption = {
	optionId: string,
	name: string,
	kind: string?,
	description: string?,
}

export type PendingPermission = {
	rpc_id: any,
	session_id: string?,
	tool_call_id: string?,
	title: string,
	tool_name: string,
	kind: string,
	target: string,
	raw_input: any?,
	diff_path: string?,
	diff_old: string?,
	diff_new: string?,
	cached_udiff: string?,
	cached_input_json: string?,
	options: { PermissionOption },
}

export type SessionSummary = {
	session_id: string,
	cwd: string,
	title: string,
	updated_at: string,
}

export type OverlayKind =
	"none"
	| "switch"
	| "thought"
	| "mode"
	| "sessions"
	| "add_dir"
	| "auth"
	| "log"
	| "settings"
	| "context"
	| "info"
	| "help"
	| "skills"

export type ChatState = {
	pane: number,
	cwd: string,
	extra_dirs: { string },
	prefs: config.Prefs,
	client: acp.Client?,

	-- Connection & agent metadata
	phase: "starting" | "initializing" | "auth_required" | "loading_session" | "ready" | "working" | "error" | "disconnected",
	phase_detail: string,
	agent_name: string,
	agent_version: string,
	auth_methods: { { id: string, name: string, description: string? } },
	capabilities: any?,
	stderr_tail: { string },

	-- Active session
	session_id: string?,
	session_gen: number,
	session_title: string?,
	tier_name: string?,
	tier_id: string?,
	config_options: { ConfigOption },
	modes: { ModeOption },
	current_mode_id: string,
	available_commands: { AvailableCommand },
	usage_used: number,
	usage_size: number,
	model_context_sizes: { [string]: number },
	plan: { PlanEntry },
	plan_collapsed: boolean,

	-- Transcript & active turn
	turns: { Turn },
	active_assistant_turn: Turn?,
	tools_by_id: { [string]: ToolCallItem },
	next_seq: number,
	is_replaying: boolean,
	ide_readonly_session: boolean,
	fork_reason: ("ide" | "rewind")?,
	thinking_expanded_default: boolean,
	all_thoughts_open: boolean,

	-- Interactive prompts / queue / attachments
	pending_permission: PendingPermission?,
	pending_permissions: { PendingPermission },
	-- Sessions this pane moved away from; their late updates, permission requests and replies are ignored.
	left_sessions: { [string]: boolean },
	queued_prompts: { { id: string, text: string, attachments: { string }, images: { ImageAttachment }? } },
	attachments: { string },
	images: { ImageAttachment },
	next_image_index: number,

	-- Composer
	input_text: string,
	input_cursor: number,
	input_anchor: number?,
	input_preferred_col: number?,
	undo_stack: { { text: string, cursor: number, images: { ImageAttachment }? } },
	redo_stack: { { text: string, cursor: number, images: { ImageAttachment }? } },
	last_undo_at: number,
	last_undo_kind: string?,
	history: { string },
	history_index: number?,
	history_draft: string,
	last_prompt_text: string?,

	-- Inline autocomplete (/ commands or @ files)
	ac_mode: "none" | "slash" | "file",
	ac_query: string,
	ac_at_start: number?,
	ac_index: number,
	file_cache_cwd: string,
	file_cache: { string },
	file_cache_at: number,

	-- Modal overlays
	overlay: OverlayKind,
	overlay_filter: string,
	overlay_filter_cursor: number,
	overlay_index: number,
	model_selected_thought: string?,
	switch_scope: string,
	switch_selected_id: string?,
	recent_models: { string },
	available_models: { { modelId: string, name: string } },
	settings_category: string,
	settings_dropdown: string?,
	settings_dd_index: number,
	needs_reconnect: boolean,
	agy_env: agy_config.AgyEnvironment?,
	agents_md_bytes: number,
	sessions_list: { SessionSummary },
	sessions_next_cursor: string?,
	sessions_fetch_gen: number,
	sessions_selected_id: string?,
	sessions_loading: boolean,
	sessions_scope: "cwd" | "all",
	log_selected: number?,
	recent_sessions: { SessionSummary },

	-- Live generation speed & equivalent API cost telemetry
	gen_chars: number,
	gen_started_at: number?,
	last_tok_per_sec: number?,
	session_cost_usd: number,
	session_input_tokens: number,
	session_cached_tokens: number,
	session_output_tokens: number,
	turn_start_usage_used: number,
	turn_output_chars: number,
	turn_thought_chars: number,

	-- Render & launch flags
	render_rev: number,
	settled_turn_ids: { [string]: boolean },
	render_scheduled: boolean,
	render_timer: TimerHandle?,
	logo_blob: string?,
	focused_node_id: string?,
	draft_save_timer: TimerHandle?,
	clipboard_probe_in_flight: boolean,
	auto_compacted_at_usage: number,
	auto_compact_last_attempt_at: number,
	pending_launch_resume: string?,
	pending_launch_prompt: string?,
	pending_open_sessions: boolean,
	saved_model: string?,
	saved_thought: string?,
	saved_mode: string?,
}

local CORE_COMMANDS: { [string]: boolean } = {
	goal = true,
	compact = true,
	schedule = true,
	browser = true,
	plan = true,
	["grill-me"] = true,
	teamwork = true,
	learn = true,
	boost = true,
}

function M.next_id(s: ChatState, prefix: string): string
	s.next_seq += 1
	return prefix .. "_" .. tostring(s.next_seq)
end

function M.new(cx: BlockCx, args: { string }, saved: any): ChatState
	local prefs = config.load_prefs()
	local cwd = util.normalize_path(cx.cwd or tern.getenv("USERPROFILE") or tern.getenv("HOME") or ".")

	local extra_dirs: { string } = {}
	local function add_unique_dir(raw_d: string)
		local norm = util.normalize_path(raw_d)
		if norm == "" then
			return
		end
		for _, existing in ipairs(extra_dirs) do
			if util.same_path(existing, norm) then
				return
			end
		end
		table.insert(extra_dirs, norm)
	end
	for _, d in ipairs(prefs.default_extra_dirs or {}) do
		add_unique_dir(d)
	end
	local attachments: { string } = {}
	local pending_resume: string? = nil
	local pending_prompt: string? = nil
	local pending_open_sessions = false
	local saved_model: string? = if prefs.default_model ~= "" then prefs.default_model else nil
	local saved_thought: string? = if prefs.default_thought_level ~= "" then prefs.default_thought_level else nil
	local saved_mode: string? = if prefs.default_mode ~= "" then prefs.default_mode else nil
	local saved_title: string? = nil
	local saved_draft: string? = nil
	local saved_cursor: number? = nil

	-- Restore persisted state after Tern restart
	if type(saved) == "table" then
		if type(saved.cwd) == "string" and saved.cwd ~= "" then
			cwd = util.normalize_path(saved.cwd)
		end
		if type(saved.session_id) == "string" and saved.session_id ~= "" then
			pending_resume = saved.session_id
		end
		if type(saved.session_title) == "string" and saved.session_title ~= "" then
			saved_title = saved.session_title
		end
		if type(saved.model) == "string" and saved.model ~= "" then
			saved_model = saved.model
		end
		if type(saved.thought_level) == "string" and saved.thought_level ~= "" then
			saved_thought = saved.thought_level
		end
		if type(saved.mode) == "string" and saved.mode ~= "" then
			saved_mode = saved.mode
		end
		if type(saved.input_text) == "string" and saved.input_text ~= "" then
			saved_draft = saved.input_text
			if type(saved.input_cursor) == "number" then
				saved_cursor = math.clamp(saved.input_cursor, 0, #saved.input_text)
			end
		end
		if type(saved.extra_dirs) == "table" then
			for _, d in ipairs(saved.extra_dirs) do
				if type(d) == "string" and d ~= "" then
					add_unique_dir(d)
				end
			end
		end
	end

	-- Parse launch args from window.luau / CLI / Files pane button
	local i = 1
	while i <= #args do
		local a = args[i]
		if a == "--cwd" and args[i + 1] then
			cwd = util.normalize_path(args[i + 1])
			i += 2
		elseif a == "--resume" and args[i + 1] then
			pending_resume = args[i + 1]
			i += 2
		elseif a == "--sessions" then
			pending_open_sessions = true
			i += 1
		elseif a == "--prompt" and args[i + 1] then
			pending_prompt = args[i + 1]
			i += 2
		elseif a == "--attach" and args[i + 1] then
			table.insert(attachments, util.normalize_path(args[i + 1]))
			i += 2
		elseif a == "--add-dir" and args[i + 1] then
			add_unique_dir(args[i + 1])
			i += 2
		elseif a == "--model" and args[i + 1] then
			saved_model = args[i + 1]
			i += 2
		elseif a == "--mode" and args[i + 1] then
			saved_mode = args[i + 1]
			i += 2
		else
			i += 1
		end
	end

	local initial_draft = saved_draft or config.load_draft(pending_resume, cwd)
	local initial_cursor = if saved_cursor ~= nil then math.clamp(saved_cursor, 0, #initial_draft) else #initial_draft

	local st: ChatState = {
		pane = cx.pane,
		cwd = cwd,
		extra_dirs = extra_dirs,
		prefs = prefs,
		client = nil,

		phase = "starting",
		phase_detail = "Launching Antigravity ACP…",
		agent_name = "Antigravity",
		agent_version = "",
		auth_methods = {},
		capabilities = nil,
		stderr_tail = {},

		session_id = nil,
		session_gen = 0,
		session_title = saved_title,
		tier_name = nil,
		tier_id = nil,
		config_options = {},
		modes = {},
		current_mode_id = "default",
		available_commands = {},
		usage_used = 0,
		usage_size = 0,
		model_context_sizes = {},
		plan = {},
		plan_collapsed = false,

		turns = {},
		active_assistant_turn = nil,
		tools_by_id = {},
		next_seq = 0,
		is_replaying = false,
		ide_readonly_session = false,
		fork_reason = nil,
		thinking_expanded_default = prefs.expand_thinking,
		all_thoughts_open = prefs.expand_thinking,

		pending_permission = nil,
		pending_permissions = {},
		left_sessions = {},
		queued_prompts = {},
		attachments = attachments,
		images = {},
		next_image_index = 1,

		input_text = initial_draft,
		input_cursor = initial_cursor,
		input_anchor = nil,
		input_preferred_col = nil,
		undo_stack = {},
		redo_stack = {},
		last_undo_at = 0,
		last_undo_kind = nil,
		history = config.load_history(),
		history_index = nil,
		history_draft = "",
		last_prompt_text = nil,

		ac_mode = "none",
		ac_query = "",
		ac_at_start = nil,
		ac_index = 1,
		file_cache_cwd = "",
		file_cache = {},
		file_cache_at = 0,

		overlay = "none",
		overlay_filter = "",
		overlay_filter_cursor = 0,
		overlay_index = 1,
		model_selected_thought = nil,
		switch_scope = "all",
		switch_selected_id = nil,
		recent_models = config.load_recent_models(),
		available_models = {},
		settings_category = "appearance",
		settings_dropdown = nil,
		settings_dd_index = 1,
		needs_reconnect = false,
		agy_env = nil,
		agents_md_bytes = 0,
		sessions_list = {},
		sessions_next_cursor = nil,
		sessions_fetch_gen = 0,
		sessions_selected_id = nil,
		sessions_loading = false,
		sessions_scope = "cwd",
		log_selected = nil,
		recent_sessions = {},

		gen_chars = 0,
		gen_started_at = nil,
		last_tok_per_sec = nil,
		session_cost_usd = 0,
		session_input_tokens = 0,
		session_cached_tokens = 0,
		session_output_tokens = 0,
		turn_start_usage_used = 0,
		turn_output_chars = 0,
		turn_thought_chars = 0,

		render_rev = 1,
		settled_turn_ids = {},
		logo_blob = nil,
		render_scheduled = false,
		render_timer = nil,
		focused_node_id = nil,
		draft_save_timer = nil,
		clipboard_probe_in_flight = false,
		auto_compacted_at_usage = 0,
		auto_compact_last_attempt_at = 0,
		pending_launch_resume = pending_resume,
		pending_launch_prompt = pending_prompt,
		pending_open_sessions = pending_open_sessions,
		saved_model = saved_model,
		saved_thought = saved_thought,
		saved_mode = saved_mode,
	}
	return st
end

function M.to_saved(s: ChatState): { [string]: any }
	local model_opt = M.get_config_option(s, "model")
	local thought_opt = M.get_config_option(s, "thought_level")
	local mode_opt = M.get_config_option(s, "mode")
	return {
		session_id = s.session_id,
		session_title = s.session_title,
		cwd = s.cwd,
		extra_dirs = tern.json.array(s.extra_dirs),
		model = if model_opt then model_opt.currentValue else s.saved_model,
		thought_level = if thought_opt then thought_opt.currentValue else s.saved_thought,
		mode = if mode_opt then mode_opt.currentValue else s.current_mode_id,
		input_text = s.input_text,
		input_cursor = s.input_cursor,
	}
end

function M.get_config_option(s: ChatState, id_or_cat: string): ConfigOption?
	for _, opt in ipairs(s.config_options) do
		if opt.id == id_or_cat or opt.category == id_or_cat then
			return opt
		end
	end
	return nil
end

function M.current_option_label(s: ChatState, id_or_cat: string, fallback: string): string
	local opt = M.get_config_option(s, id_or_cat)
	if not opt then
		return fallback
	end
	for _, choice in ipairs(opt.options) do
		if choice.value == opt.currentValue then
			return choice.name
		end
	end
	return if opt.currentValue ~= "" then opt.currentValue else fallback
end

function M.current_mode_label(s: ChatState): string
	if s.prefs.skip_permissions then
		return "Full Access"
	end
	local opt = M.get_config_option(s, "mode")
	if opt then
		return M.current_option_label(s, "mode", s.current_mode_id)
	end
	for _, m in ipairs(s.modes) do
		if m.id == s.current_mode_id then
			return m.name
		end
	end
	return s.current_mode_id
end

function M.parse_config_options(raw_list: any): { ConfigOption }
	local out: { ConfigOption } = {}
	if type(raw_list) ~= "table" then
		return out
	end
	for _, item in ipairs(raw_list) do
		if type(item) == "table" and type(item.id) == "string" then
			local choices: { ConfigSelectOption } = {}
			if type(item.options) == "table" then
				for _, ch in ipairs(item.options) do
					if type(ch) == "table" and type(ch.value) == "string" then
						table.insert(choices, {
							value = ch.value,
							name = if type(ch.name) == "string" then ch.name else ch.value,
							description = if type(ch.description) == "string" then ch.description else nil,
						})
					elseif type(ch) == "table" and type(ch.options) == "table" then
						-- Grouped select options (flatten while keeping group context)
						local grp = if type(ch.name) == "string" then ch.name else ""
						for _, sub in ipairs(ch.options) do
							if type(sub) == "table" and type(sub.value) == "string" then
								table.insert(choices, {
									value = sub.value,
									name = if type(sub.name) == "string" then sub.name else sub.value,
									description = if type(sub.description) == "string"
										then sub.description
										elseif grp ~= "" then grp
										else nil,
								})
							end
						end
					end
				end
			end
			table.insert(out, {
				id = item.id,
				name = if type(item.name) == "string" then item.name else item.id,
				category = if type(item.category) == "string" then item.category else nil,
				type = if type(item.type) == "string" then item.type else "select",
				currentValue = if type(item.currentValue) == "string" then item.currentValue else "",
				options = choices,
			})
		end
	end
	return out
end

function M.apply_session_metadata(s: ChatState, result: any): ()
	if type(result) ~= "table" then
		return
	end
	if type(result.sessionId) == "string" and result.sessionId ~= "" then
		s.session_id = result.sessionId
	end
	if type(result.configOptions) == "table" then
		s.config_options = M.parse_config_options(result.configOptions)
		local mode_opt = M.get_config_option(s, "mode")
		if mode_opt and mode_opt.currentValue ~= "" then
			s.current_mode_id = mode_opt.currentValue
		end
	end
	if type(result.models) == "table" and type(result.models.availableModels) == "table" then
		local am: { { modelId: string, name: string } } = {}
		for _, m in ipairs(result.models.availableModels) do
			if type(m) == "table" and type(m.modelId) == "string" then
				table.insert(am, {
					modelId = m.modelId,
					name = if type(m.name) == "string" then m.name else m.modelId,
				})
			end
		end
		if #am > 0 then
			s.available_models = am
		end
	end
	if type(result.modes) == "table" then
		if type(result.modes.currentModeId) == "string" then
			s.current_mode_id = result.modes.currentModeId
		end
		if type(result.modes.availableModes) == "table" then
			local modes: { ModeOption } = {}
			for _, m in ipairs(result.modes.availableModes) do
				if type(m) == "table" and type(m.id) == "string" then
					table.insert(modes, {
						id = m.id,
						name = if type(m.name) == "string" then m.name else m.id,
						description = if type(m.description) == "string" then m.description else nil,
					})
				end
			end
			s.modes = modes
		end
	end
	if type(result._meta) == "table" and type(result._meta.antigravity) == "table" then
		local tier = result._meta.antigravity.tier
		if type(tier) == "table" then
			if type(tier.name) == "string" and tier.name ~= "" then
				s.tier_name = tier.name
			end
			if type(tier.id) == "string" and tier.id ~= "" then
				s.tier_id = tier.id
			end
		end
	end
end

function M.bump_render_rev(s: ChatState): ()
	s.render_rev += 1
end

function M.enqueue_permission(s: ChatState, perm: PendingPermission): ()
	table.insert(s.pending_permissions, perm)
	s.pending_permission = s.pending_permissions[1]
end

function M.pop_permission(s: ChatState): PendingPermission?
	local popped = table.remove(s.pending_permissions, 1)
	s.pending_permission = s.pending_permissions[1]
	return popped
end

function M.clear_permissions(s: ChatState): { PendingPermission }
	local old = s.pending_permissions
	s.pending_permissions = {}
	s.pending_permission = nil
	return old
end

--- Flushes buffered streaming chunks on an assistant turn into contiguous strings cleanly.
function M.materialize_turn(turn: Turn): ()
	if turn._text_chunks and #turn._text_chunks > 0 then
		if turn.text ~= "" then
			turn.text ..= table.concat(turn._text_chunks)
		else
			turn.text = table.concat(turn._text_chunks)
		end
		turn._text_chunks = nil
	end
	if turn.parts then
		for _, part in ipairs(turn.parts) do
			if (part.kind == "text" or part.kind == "thought") and part._chunks and #part._chunks > 0 then
				if part.text ~= "" then
					part.text ..= table.concat(part._chunks)
				else
					part.text = table.concat(part._chunks)
				end
				part._chunks = nil
			end
		end
	end
end

function M.add_notice(s: ChatState, text: string): ()
	table.insert(s.turns, {
		id = M.next_id(s, "notice"),
		role = "notice",
		text = text,
		started_at = tern.now(),
	})
end

function M.add_error(
	s: ChatState,
	text: string,
	retry_prompt: string?,
	retry_attachments: { string }?,
	retry_images: { ImageAttachment }?
): ()
	table.insert(s.turns, {
		id = M.next_id(s, "err"),
		role = "error",
		text = text,
		started_at = tern.now(),
		retry_prompt = retry_prompt,
		retry_attachments = if retry_attachments and #retry_attachments > 0 then util.clone_array(retry_attachments) else nil,
		retry_images = if retry_images and #retry_images > 0 then util.clone_array(retry_images) else nil,
	})
end

function M.add_user_turn(
	s: ChatState,
	text: string,
	attachments: { string }?,
	source_tag: string?,
	images: { ImageAttachment }?
): Turn
	local img_copy: { ImageAttachment }? = nil
	if images and #images > 0 then
		local slim: { ImageAttachment } = {}
		for _, img in ipairs(images) do
			local c = table.clone(img)
			-- Drop multi-MB base64 strings from historical turns when reloadable from disk (blob_id renders the image).
			if c.source_path and c.source_path ~= "" then
				c.b64 = ""
			end
			table.insert(slim, c)
		end
		img_copy = slim
	end
	local turn: Turn = {
		id = M.next_id(s, "user"),
		role = "user",
		text = text,
		source_tag = source_tag,
		attachments = if attachments and #attachments > 0 then util.clone_array(attachments) else nil,
		images = img_copy,
		started_at = tern.now(),
		wall_time = if s.is_replaying then nil else os.time(),
	}
	table.insert(s.turns, turn)
	s.active_assistant_turn = nil
	return turn
end

function M.ensure_assistant_turn(s: ChatState): Turn
	if s.active_assistant_turn then
		return s.active_assistant_turn
	end
	local turn: Turn = {
		id = M.next_id(s, "asst"),
		role = "assistant",
		text = "",
		parts = {},
		started_at = tern.now(),
		replayed = s.is_replaying,
	}
	table.insert(s.turns, turn)
	s.active_assistant_turn = turn
	return turn
end

local function close_live_thoughts(turn: Turn?)
	if not turn or not turn.parts then
		return
	end
	local now = tern.now()
	for _, part in ipairs(turn.parts) do
		if part.kind == "thought" and part.live then
			part.live = false
			if not part.ended_at then
				part.ended_at = now
			end
		end
	end
end

function M.finish_assistant_turn(s: ChatState, stop_reason: string?): ()
	local turn = s.active_assistant_turn
	if turn then
		M.materialize_turn(turn)
		close_live_thoughts(turn)
		turn.ended_at = tern.now()
		turn.stop_reason = stop_reason
		turn._cached_nodes = nil
		if s.usage_used > 0 then
			turn.usage_used = s.usage_used
			turn.usage_size = s.usage_size
		end
	end
	s.active_assistant_turn = nil
	s.turn_output_chars = 0
	s.turn_thought_chars = 0
end

--- Extracts a clean display title & target for any agy tool call.
local function describe_tool(name: string, kind: string, raw_title: string?, raw_input: any?, locations: { string }, cwd: string): (string, string)
	local inp = if type(raw_input) == "table" then raw_input else {}
	local summary = if type(inp.toolSummary) == "string" and inp.toolSummary ~= "" then inp.toolSummary else nil

	if name == "read_file" or kind == "read" then
		local p = inp.Path or inp.path or locations[1]
		local label = if type(p) == "string" then util.display_path(p, cwd) else util.clean_title_paths(raw_title, cwd)
		if type(inp.StartLine) == "number" and type(inp.EndLine) == "number" then
			label = string.format("%s:%d-%d", label, inp.StartLine, inp.EndLine)
		elseif type(inp.StartLine) == "number" then
			label = string.format("%s:%d+", label, inp.StartLine)
		elseif type(inp.EndLine) == "number" then
			label = string.format("%s:1-%d", label, inp.EndLine)
		end
		return "Read", label
	elseif name == "edit_file" or name == "write_file" or kind == "edit" then
		local p = inp.Path or inp.path or locations[1]
		local verb = if name == "write_file" then "Write" else "Edit"
		local label = if type(p) == "string" then util.display_path(p, cwd) else util.clean_title_paths(raw_title, cwd)
		return verb, label
	elseif name == "run_command" or kind == "execute" then
		local cmd = inp.CommandLine or inp.command or raw_title or ""
		local target = summary or util.truncate(tostring(cmd), 76)
		return "Run", target
	elseif name == "search_web" or kind == "search" then
		local q = inp.query or inp.Query or inp.Pattern or inp.pattern or raw_title or ""
		return "Search", util.truncate(tostring(q), 76)
	elseif kind == "fetch" then
		local u = inp.url or inp.Url or raw_title or ""
		return "Fetch", util.truncate(tostring(u), 76)
	elseif name == "invoke_subagent" then
		local role = inp.Role or inp.TypeName or "Subagent"
		return "Subagent", tostring(role)
	elseif name ~= "" then
		local target = summary or util.clean_title_paths(raw_title, cwd)
		if target == "" and locations[1] then
			target = util.display_path(locations[1], cwd)
		end
		return name, util.truncate(target, 76)
	else
		return "Tool", util.truncate(util.clean_title_paths(raw_title, cwd), 76)
	end
end

local function parse_tool_contents(raw_contents: any, cx: BlockCx?): { ToolContentBlock }
	local out: { ToolContentBlock } = {}
	if type(raw_contents) ~= "table" then
		return out
	end
	for _, item in ipairs(raw_contents) do
		if type(item) == "table" then
			local t = item.type
			if t == "diff" then
				table.insert(out, {
					kind = "diff",
					path = if type(item.path) == "string" then util.normalize_path(item.path) else nil,
					old_text = if type(item.oldText) == "string" then item.oldText else "",
					new_text = if type(item.newText) == "string" then item.newText else "",
				})
			elseif t == "content" and type(item.content) == "table" then
				local c = item.content
				if c.type == "text" and type(c.text) == "string" and c.text ~= "" then
					table.insert(out, { kind = "text", text = c.text })
				elseif c.type == "image" and type(c.data) == "string" and cx then
					local ok_dec, bytes = pcall(tern.base64.decode, c.data)
					if ok_dec and type(bytes) == "string" then
						local mime = if type(c.mimeType) == "string" then c.mimeType else "image/png"
						local ok_blob, blob_id = pcall(function()
							return cx:blob(bytes, mime)
						end)
						if ok_blob and type(blob_id) == "string" then
							table.insert(out, { kind = "image", mime = mime, blob_id = blob_id })
						end
					end
				end
			elseif t == "text" and type(item.text) == "string" and item.text ~= "" then
				table.insert(out, { kind = "text", text = item.text })
			elseif t == "terminal" and type(item.terminalId) == "string" then
				table.insert(out, { kind = "text", text = "Terminal: " .. item.terminalId })
			end
		end
	end
	return out
end

local function extract_locations(raw_locs: any): { string }
	local out: { string } = {}
	if type(raw_locs) ~= "table" then
		return out
	end
	for _, loc in ipairs(raw_locs) do
		if type(loc) == "table" and type(loc.path) == "string" and loc.path ~= "" then
			table.insert(out, util.normalize_path(loc.path))
		elseif type(loc) == "string" and loc ~= "" then
			table.insert(out, util.normalize_path(loc))
		end
	end
	return out
end

--- Applies an incoming ACP `session/update` payload to ChatState.
--- Returns true when the update warrants an immediate (unthrottled) render.
function M.apply_session_update(s: ChatState, update: any, cx: BlockCx?): boolean
	if type(update) ~= "table" then
		return false
	end
	local kind = update.sessionUpdate
	if type(kind) ~= "string" then
		return false
	end

	if kind == "user_message_chunk" then
		local chunk_text = ""
		if type(update.content) == "table" and type(update.content.text) == "string" then
			chunk_text = update.content.text
		end
		if chunk_text == "" then
			return false
		end
		-- Append to previous user turn if replaying consecutive chunks
		local last = s.turns[#s.turns]
		if s.is_replaying and last and last.role == "user" then
			local acc = (last.raw_text or last.text) .. chunk_text
			last.raw_text = acc
			if s.prefs.clean_external_wrappers then
				local cleaned, tag = util.clean_replayed_user_text(acc)
				last.text = cleaned
				if tag then
					last.source_tag = tag
				end
			else
				last.text = acc
			end
		else
			if s.prefs.clean_external_wrappers then
				local cleaned, tag = util.clean_replayed_user_text(chunk_text)
				local t = M.add_user_turn(s, cleaned, nil, tag)
				t.raw_text = chunk_text
			else
				local t = M.add_user_turn(s, chunk_text, nil, nil)
				t.raw_text = chunk_text
			end
		end
		return false
	elseif kind == "agent_thought_chunk" then
		local chunk_text = ""
		if type(update.content) == "table" and type(update.content.text) == "string" then
			chunk_text = update.content.text
		end
		if chunk_text == "" then
			return false
		end
		if not s.is_replaying then
			if not s.gen_started_at then
				s.gen_started_at = tern.now()
			end
			s.gen_chars += #chunk_text
			s.turn_thought_chars += #chunk_text
			local dt = (tern.now() - (s.gen_started_at :: number)) / 1000
			if dt >= 0.25 then
				s.last_tok_per_sec = math.floor(((s.gen_chars / 4) / dt) + 0.5)
			end
		end
		local turn = M.ensure_assistant_turn(s)
		local parts = turn.parts :: { AssistantPart }
		local last = parts[#parts]
		if last and last.kind == "thought" then
			if not last._chunks then
				last._chunks = { chunk_text }
			else
				table.insert(last._chunks, chunk_text)
			end
		else
			table.insert(parts, {
				kind = "thought",
				id = M.next_id(s, "th"),
				text = chunk_text,
				started_at = tern.now(),
				ended_at = if s.is_replaying then tern.now() else nil,
				replayed = s.is_replaying,
				collapsed = not s.all_thoughts_open,
				live = not s.is_replaying,
			})
		end
		return false
	elseif kind == "agent_message_chunk" then
		local chunk_text = ""
		if type(update.content) == "table" and type(update.content.text) == "string" then
			chunk_text = update.content.text
		end
		if chunk_text == "" then
			return false
		end
		if not s.is_replaying then
			if not s.gen_started_at then
				s.gen_started_at = tern.now()
			end
			s.gen_chars += #chunk_text
			s.turn_output_chars += #chunk_text
			local dt = (tern.now() - (s.gen_started_at :: number)) / 1000
			if dt >= 0.25 then
				s.last_tok_per_sec = math.floor(((s.gen_chars / 4) / dt) + 0.5)
			end
		end
		local turn = M.ensure_assistant_turn(s)
		close_live_thoughts(turn)
		if not turn._text_chunks then
			turn._text_chunks = { chunk_text }
		else
			table.insert(turn._text_chunks, chunk_text)
		end
		local parts = turn.parts :: { AssistantPart }
		local last = parts[#parts]
		if last and last.kind == "text" then
			if not last._chunks then
				last._chunks = { chunk_text }
			else
				table.insert(last._chunks, chunk_text)
			end
		else
			table.insert(parts, {
				kind = "text",
				id = M.next_id(s, "tx"),
				text = chunk_text,
			})
		end
		return false
	elseif kind == "tool_call" or kind == "tool_call_update" then
		local turn = M.ensure_assistant_turn(s)
		close_live_thoughts(turn)
		local call_id = tostring(update.toolCallId or M.next_id(s, "tc"))
		local existing = s.tools_by_id[call_id]
		local locs = extract_locations(update.locations)
		local raw_in = if not util.is_null(update.rawInput)
			then update.rawInput
			elseif not util.is_null(update.args) then update.args
			else nil
		local parsed_contents = parse_tool_contents(update.content, cx)

		local function append_synthesized_diffs(dest: { ToolContentBlock }, tname: string, rin: any, loc_list: { string })
			if tname ~= "edit_file" or type(rin) ~= "table" then
				return
			end
			local fpath = util.normalize_path(rin.Path or rin.path or loc_list[1] or "")
			if type(rin.Target) == "string" and type(rin.Replacement) == "string" then
				table.insert(dest, {
					kind = "diff",
					path = fpath,
					old_text = rin.Target,
					new_text = rin.Replacement,
				})
			elseif type(rin.Edits) == "table" then
				for _, ed in ipairs(rin.Edits) do
					if type(ed) == "table" and type(ed.Target) == "string" and type(ed.Replacement) == "string" then
						table.insert(dest, {
							kind = "diff",
							path = fpath,
							old_text = ed.Target,
							new_text = ed.Replacement,
						})
					end
				end
			end
		end

		if not existing then
			local tname = if type(update.name) == "string" then update.name else ""
			local tkind = if type(update.kind) == "string" then update.kind else "other"
			local raw_title = if type(update.title) == "string" then update.title else ""
			local label, target = describe_tool(tname, tkind, raw_title, raw_in, locs, s.cwd)

			-- Synthesize diff(s) from edit_file rawInput if ACP didn't include a diff content block
			if #parsed_contents == 0 then
				append_synthesized_diffs(parsed_contents, tname, raw_in, locs)
			end

			local status_str = tostring(update.status or "in_progress")
			local status: any = if status_str == "completed"
					or status_str == "failed"
					or status_str == "cancelled"
					or status_str == "pending"
				then status_str
				else "in_progress"

			local item: ToolCallItem = {
				id = call_id,
				kind = tkind,
				name = label,
				raw_name = tname,
				title = raw_title,
				target = target,
				status = status,
				locations = locs,
				raw_input = raw_in,
				raw_output = if not util.is_null(update.rawOutput) then update.rawOutput else nil,
				contents = parsed_contents,
				cached_output_text = nil,
				cached_output_valid = false,
				cached_input_json = nil,
				started_at = tern.now(),
				ended_at = if status == "completed" or status == "failed" or status == "cancelled" then tern.now() else nil,
				replayed = s.is_replaying,
				-- Auto-expand diffs for live edits if enabled; collapse in compact mode
				collapsed = if s.prefs.tool_density == "compact"
					then true
					else not (s.prefs.auto_expand_diffs and tkind == "edit" and #parsed_contents > 0 and not s.is_replaying),
			}
			s.tools_by_id[call_id] = item
			table.insert(turn.parts :: { AssistantPart }, {
				kind = "tool",
				id = M.next_id(s, "tp"),
				tool = item,
			})
		else
			local dirty_meta = false
			if type(update.status) == "string" then
				local st = update.status
				if st == "pending" or st == "in_progress" or st == "completed" or st == "failed" or st == "cancelled" then
					existing.status = st :: any
					if (st == "completed" or st == "failed" or st == "cancelled") and not existing.ended_at then
						existing.ended_at = tern.now()
					end
				end
			end
			if type(update.name) == "string" and update.name ~= "" then
				existing.raw_name = update.name
				dirty_meta = true
			end
			if type(update.kind) == "string" and update.kind ~= "" then
				existing.kind = update.kind
				dirty_meta = true
			end
			if raw_in ~= nil then
				existing.raw_input = raw_in
				existing.cached_input_json = nil
				dirty_meta = true
			end
			if not util.is_null(update.rawOutput) then
				existing.raw_output = update.rawOutput
				existing.cached_output_valid = false
			end
			if #locs > 0 then
				existing.locations = locs
				dirty_meta = true
			end
			if type(update.title) == "string" and update.title ~= "" then
				existing.title = update.title
				dirty_meta = true
			end
			if dirty_meta then
				local effective_raw = if existing.raw_name ~= "" then existing.raw_name else existing.name
				local label, target = describe_tool(
					effective_raw,
					existing.kind,
					existing.title,
					existing.raw_input,
					existing.locations,
					s.cwd
				)
				if existing.name == "Tool" or existing.name == "" or existing.raw_name ~= "" then
					existing.name = label
				end
				if target ~= "" then
					existing.target = target
				end
			end
			if #parsed_contents == 0 and raw_in ~= nil then
				local has_existing_diff = false
				for _, c in ipairs(existing.contents) do
					if c.kind == "diff" then
						has_existing_diff = true
						break
					end
				end
				if not has_existing_diff then
					append_synthesized_diffs(parsed_contents, existing.raw_name, raw_in, existing.locations)
				end
			end
			if #parsed_contents > 0 then
				existing.cached_output_valid = false
				-- Preserve any existing diff blocks if a completion update only sends a summary text block
				local new_has_diff = false
				for _, c in ipairs(parsed_contents) do
					if c.kind == "diff" then
						new_has_diff = true
						break
					end
				end
				if new_has_diff then
					existing.contents = parsed_contents
					if s.prefs.auto_expand_diffs and s.prefs.tool_density ~= "compact" and not s.is_replaying then
						existing.collapsed = false
					end
				else
					local merged: { ToolContentBlock } = {}
					for _, c in ipairs(existing.contents) do
						if c.kind == "diff" then
							table.insert(merged, c)
						end
					end
					for _, c in ipairs(parsed_contents) do
						table.insert(merged, c)
					end
					existing.contents = merged
				end
			end
		end
		return true
	elseif kind == "plan" or kind == "plan_update" then
		local entries: { PlanEntry } = {}
		local all_done = true
		if type(update.entries) == "table" then
			for _, e in ipairs(update.entries) do
				if type(e) == "table" and type(e.content) == "string" then
					local st = if type(e.status) == "string" then e.status else "pending"
					if st ~= "completed" then
						all_done = false
					end
					table.insert(entries, {
						id = if type(e.id) == "string" then e.id else nil,
						content = e.content,
						status = st,
						priority = if type(e.priority) == "string" then e.priority else nil,
					})
				end
			end
		end
		s.plan = entries
		s.plan_collapsed = (#entries > 0) and all_done
		return true
	elseif kind == "plan_removed" then
		s.plan = {}
		s.plan_collapsed = false
		return true
	elseif kind == "usage_update" then
		local prev_used = s.usage_used
		if type(update.used) == "number" then
			s.usage_used = update.used
		end
		if type(update.size) == "number" and update.size > 0 then
			s.usage_size = update.size
			local mopt = M.get_config_option(s, "model")
			if mopt and mopt.currentValue ~= "" then
				s.model_context_sizes[mopt.currentValue] = update.size
			end
		end
		if not s.is_replaying then
			local srv_cost = if type(update.cost) == "table" and type(update.cost.amount) == "number"
				then update.cost.amount
				elseif type(update.cost) == "number" then update.cost
				else nil
			local srv_delta = if srv_cost ~= nil then math.max(0, srv_cost - s.session_cost_usd) else nil
			if s.usage_used > prev_used or (srv_delta ~= nil and srv_delta > 0) then
				local mopt = M.get_config_option(s, "model")
				local model_id = if mopt then mopt.currentValue else nil
				local est = pricing.estimate_turn_cost(
					model_id,
					prev_used,
					s.usage_used,
					s.turn_output_chars,
					s.turn_thought_chars,
					srv_delta
				)
				s.session_cost_usd += est.cost_usd
				s.session_input_tokens += est.input_tokens
				s.session_cached_tokens += est.cached_tokens
				s.session_output_tokens += est.output_tokens

				-- Attribute per-turn usage & equivalent cost onto the active (or latest) assistant turn for hover metadata!
				local target_turn = s.active_assistant_turn
				if not target_turn then
					for i = #s.turns, 1, -1 do
						if s.turns[i].role == "assistant" then
							target_turn = s.turns[i]
							break
						end
					end
				end
				if target_turn then
					target_turn.turn_input_tokens = (target_turn.turn_input_tokens or 0) + est.input_tokens + est.cached_tokens
					target_turn.turn_output_tokens = (target_turn.turn_output_tokens or 0) + est.output_tokens
					target_turn.turn_cost_usd = (target_turn.turn_cost_usd or 0) + est.cost_usd
					target_turn.usage_used = s.usage_used
					target_turn.usage_size = s.usage_size
					target_turn._cached_nodes = nil
				end
			end
			s.turn_output_chars = 0
			s.turn_thought_chars = 0
		end
		local mopt_c = M.get_config_option(s, "model")
		local ctx_size = if s.usage_size > 0 then s.usage_size else pricing.context_for_model(if mopt_c then mopt_c.currentValue else nil)
		local effective_limit = if (s.prefs.auto_compact_tokens or 0) > 0
			then math.min(s.prefs.auto_compact_tokens, math.floor(ctx_size * 0.90))
			else 0
		if effective_limit > 0 and s.usage_used < effective_limit then
			s.auto_compacted_at_usage = 0
		end
		return false
	elseif kind == "current_mode_update" then
		if type(update.currentModeId) == "string" then
			s.current_mode_id = update.currentModeId
			local mode_opt = M.get_config_option(s, "mode")
			if mode_opt then
				mode_opt.currentValue = update.currentModeId
			end
		end
		return true
	elseif kind == "config_option_update" then
		if type(update.configOptions) == "table" then
			s.config_options = M.parse_config_options(update.configOptions)
			local mode_opt = M.get_config_option(s, "mode")
			if mode_opt and mode_opt.currentValue ~= "" then
				s.current_mode_id = mode_opt.currentValue
			end
		end
		return true
	elseif kind == "session_info_update" then
		if type(update.title) == "string" and update.title ~= "" then
			s.session_title = update.title
		end
		return true
	elseif kind == "available_commands_update" then
		local cmds: { AvailableCommand } = {}
		if type(update.availableCommands) == "table" then
			local seen: { [string]: boolean } = {}
			for _, c in ipairs(update.availableCommands) do
				if type(c) == "table" and type(c.name) == "string" and not seen[c.name] then
					seen[c.name] = true
					table.insert(cmds, {
						name = c.name,
						description = if type(c.description) == "string" then c.description else nil,
						is_core = CORE_COMMANDS[c.name] == true,
					})
				end
			end
		end
		s.available_commands = cmds
		return false
	end

	return false
end

--- Builds a PendingPermission from a server->client `session/request_permission` call.
function M.parse_permission_request(rpc_id: any, params: any, cwd: string): PendingPermission
	local tc = if type(params) == "table" and type(params.toolCall) == "table" then params.toolCall else {}
	local tname = if type(tc.name) == "string" then tc.name else ""
	local tkind = if type(tc.kind) == "string" then tc.kind else "other"
	local raw_title = if type(tc.title) == "string" then tc.title else "Tool approval requested"
	local locs = extract_locations(tc.locations)
	local raw_in = if not util.is_null(tc.rawInput) then tc.rawInput elseif not util.is_null(tc.args) then tc.args else nil
	local label, target = describe_tool(tname, tkind, raw_title, raw_in, locs, cwd)

	local diff_path: string? = nil
	local diff_old: string? = nil
	local diff_new: string? = nil
	if type(tc.content) == "table" then
		for _, item in ipairs(tc.content) do
			if type(item) == "table" and item.type == "diff" then
				diff_path = if type(item.path) == "string" then util.normalize_path(item.path) else locs[1]
				diff_old = if type(item.oldText) == "string" then item.oldText else ""
				diff_new = if type(item.newText) == "string" then item.newText else ""
				break
			end
		end
	end
	if not diff_path and tname == "edit_file" and type(raw_in) == "table" then
		if type(raw_in.Target) == "string" and type(raw_in.Replacement) == "string" then
			diff_path = util.normalize_path(raw_in.Path or locs[1] or "")
			diff_old = raw_in.Target
			diff_new = raw_in.Replacement
		end
	end

	local options: { PermissionOption } = {}
	if type(params) == "table" and type(params.options) == "table" then
		for _, opt in ipairs(params.options) do
			if type(opt) == "table" and type(opt.optionId) == "string" then
				table.insert(options, {
					optionId = opt.optionId,
					name = if type(opt.name) == "string" then opt.name else opt.optionId,
					kind = if type(opt.kind) == "string" then opt.kind else nil,
					description = if type(opt.description) == "string" then opt.description else nil,
				})
			end
		end
	end

	return {
		rpc_id = rpc_id,
		session_id = if type(params) == "table" and type(params.sessionId) == "string" then params.sessionId else nil,
		tool_call_id = if type(tc.toolCallId) == "string" then tc.toolCallId else nil,
		title = util.clean_title_paths(raw_title, cwd),
		tool_name = label,
		kind = tkind,
		target = target,
		raw_input = raw_in,
		diff_path = diff_path,
		diff_old = diff_old,
		diff_new = diff_new,
		options = options,
	}
end

--- Scans up to 2 levels of the current workspace for fast @file autocomplete (cached for 10s).
local IGNORE_DIRS: { [string]: boolean } = {
	[".git"] = true,
	["node_modules"] = true,
	["target"] = true,
	["dist"] = true,
	["build"] = true,
	[".venv"] = true,
	["venv"] = true,
	["__pycache__"] = true,
	[".next"] = true,
	[".cache"] = true,
	[".vscode"] = true,
	[".idea"] = true,
	["bin"] = true,
	["obj"] = true,
	["out"] = true,
	["vendor"] = true,
	[".pytest_cache"] = true,
	[".ruff_cache"] = true,
	[".turbo"] = true,
}

function M.refresh_file_cache(s: ChatState): { string }
	local now = tern.now()
	if s.file_cache_cwd == s.cwd and s.file_cache_at > 0 and (now - s.file_cache_at) < 10000 then
		return s.file_cache
	end
	local results: { string } = {}
	local max_depth = math.clamp(s.prefs.file_scan_depth or 2, 1, 5)
	local include_dots = s.prefs.include_dotfiles == true
	local deadline = now + 150 -- Stay well inside Tern's 2s Luau turn budget
	local function scan(dir: string, rel_prefix: string, depth: number, pre_entries: { string }?)
		if #results >= 350 or tern.now() >= deadline then
			return
		end
		local entries = pre_entries
		if not entries then
			local ok, listed = pcall(tern.fs.list, dir)
			if not ok or type(listed) ~= "table" then
				return
			end
			entries = listed
		end
		for _, name in ipairs(entries :: { string }) do
			if #results >= 350 or tern.now() >= deadline then
				break
			end
			local is_dot = string.sub(name, 1, 1) == "."
			local allow_entry = (not IGNORE_DIRS[name]) and (include_dots or not is_dot or name == ".gitignore")
			if allow_entry then
				local full = util.join_path(dir, name)
				local rel = if rel_prefix == "" then name else (rel_prefix .. "/" .. name)
				if depth < max_depth then
					local sub_ok, sub_entries = pcall(tern.fs.list, full)
					if sub_ok and type(sub_entries) == "table" then
						scan(full, rel, depth + 1, sub_entries)
					else
						table.insert(results, rel)
					end
				else
					-- At max_depth, avoid redundant directory recursion; still skip subdirectories cleanly
					local sub_ok, sub_entries = pcall(tern.fs.list, full)
					if not (sub_ok and type(sub_entries) == "table") then
						table.insert(results, rel)
					end
				end
			end
		end
	end

	scan(s.cwd, "", 0, nil)
	s.file_cache_cwd = s.cwd
	s.file_cache = results
	s.file_cache_at = now
	return results
end

--- Updates inline autocomplete mode based on current input_text and cursor.
function M.sync_autocomplete(s: ChatState): ()
	local text = s.input_text
	-- Slash command completion when the line starts with "/" and has no whitespace/newline yet
	if string.sub(text, 1, 1) == "/" and not string.find(text, "[\r\n]") then
		local cmd_part = string.match(text, "^/([^%s]*)$")
		if cmd_part ~= nil then
			if s.ac_mode ~= "slash" or s.ac_query ~= cmd_part then
				s.ac_index = 1
			end
			s.ac_mode = "slash"
			s.ac_query = cmd_part
			s.ac_at_start = nil
			return
		end
	end

	-- @file completion anywhere before the current cursor position!
	local at_query, at_start = composer_edit.at_query_before_cursor(text, s.input_cursor)
	if at_query ~= nil then
		if s.ac_mode ~= "file" or s.ac_query ~= at_query then
			s.ac_index = 1
		end
		s.ac_mode = "file"
		s.ac_query = at_query
		s.ac_at_start = at_start
		M.refresh_file_cache(s)
		return
	end

	s.ac_mode = "none"
	s.ac_query = ""
	s.ac_at_start = nil
	s.ac_index = 1
end

--- Attaches an image and inserts its positional `[Image #N]` token right at the current caret.
function M.add_image_attachment(
	s: ChatState,
	cx: BlockCx,
	bytes: string,
	mime: string,
	source_path: string?,
	pre_encoded_b64: string?
): ImageAttachment?
	if #bytes == 0 then
		return nil
	end
	local ok_b, blob_id = pcall(function()
		return cx:blob(bytes, mime)
	end)
	if not ok_b or type(blob_id) ~= "string" then
		return nil
	end
	local b64 = if pre_encoded_b64 and pre_encoded_b64 ~= "" then pre_encoded_b64 else tern.base64.encode(bytes)
	local idx = s.next_image_index
	s.next_image_index += 1
	local label = if source_path and source_path ~= "" then util.display_path(source_path, s.cwd) else ("Image #" .. tostring(idx))
	local item: ImageAttachment = {
		index = idx,
		mime = mime,
		b64 = b64,
		blob_id = blob_id,
		size_bytes = #bytes,
		label = label,
		source_path = source_path,
	}
	table.insert(s.images, item)

	-- Insert positional token `[Image #N]` at current caret with clean spacing
	local tok = composer_edit.image_token(idx)
	local c = math.clamp(s.input_cursor, 0, #s.input_text)
	local prefix = if c > 0 and not string.match(string.sub(s.input_text, c, c), "%s") then " " else ""
	local suffix = " "
	s.input_text, s.input_cursor = composer_edit.insert(s.input_text, c, prefix .. tok .. suffix)
	M.sync_autocomplete(s)
	return item
end

function M.remove_image_attachment(s: ChatState, img_index: number): ()
	for i, img in ipairs(s.images) do
		if img.index == img_index then
			table.remove(s.images, i)
			break
		end
	end
	local pat = "[ \t]*%[Image #" .. tostring(img_index) .. "%]"
	local next_t = string.gsub(s.input_text, pat, "")
	s.input_text = next_t
	s.input_cursor = #util.utf8_prefix_bytes(next_t, math.min(s.input_cursor, #next_t))
	s.input_anchor = nil
	if #s.images == 0 then
		s.next_image_index = 1
	end
end

--- Removes any pending image whose `[Image #N]` token was deleted from `s.input_text` via keyboard editing.
function M.prune_removed_images(s: ChatState): ()
	if #s.images == 0 then
		return
	end
	local kept: { ImageAttachment } = {}
	for _, img in ipairs(s.images) do
		local tok = composer_edit.image_token(img.index)
		if string.find(s.input_text, tok, 1, true) ~= nil then
			table.insert(kept, img)
		end
	end
	if #kept ~= #s.images then
		s.images = kept
		if #s.images == 0 then
			s.next_image_index = 1
		end
	end
end

--- Adds a file path to pending prompt attachments without duplicates (rejects directories).
function M.attach_file(s: ChatState, raw_path: string): boolean
	local target = util.trim(raw_path)
	target = string.gsub(target, '^"(.*)"$', "%1")
	target = string.gsub(target, "^'(.*)'$", "%1")
	if target == "" then
		return false
	end
	-- Resolve relative paths against s.cwd
	local is_abs = string.match(target, "^[A-Za-z]:[\\/]") ~= nil or string.sub(target, 1, 1) == "/"
	if not is_abs then
		target = util.join_path(s.cwd, target)
	end
	target = util.normalize_path(target)
	local ok, exists = pcall(tern.fs.exists, target)
	if not ok or not exists then
		return false
	end
	-- Reject directories (cannot be read as file attachments)
	local ok_dir, dir_entries = pcall(tern.fs.list, target)
	if ok_dir and type(dir_entries) == "table" then
		return false
	end
	for _, existing in ipairs(s.attachments) do
		if util.same_path(existing, target) then
			return true
		end
	end
	table.insert(s.attachments, target)
	return true
end

function M.remove_attachment(s: ChatState, idx: number): ()
	if idx >= 1 and idx <= #s.attachments then
		table.remove(s.attachments, idx)
	end
end

--- Filters sessions list according to scope ("cwd" or "all") and search filter, canonically sorted newest-first.
function M.filtered_sessions(s: ChatState): { SessionSummary }
	local out: { SessionSummary } = {}
	local q = util.trim(s.overlay_filter)
	for _, item in ipairs(s.sessions_list) do
		local scope_ok = s.sessions_scope == "all" or util.same_path(item.cwd, s.cwd)
		if scope_ok then
			if q == "" then
				table.insert(out, item)
			else
				local hay = (item.title or "") .. " " .. (item.cwd or "") .. " " .. item.session_id
				if util.fuzzy_score(hay, q) ~= nil then
					table.insert(out, item)
				end
			end
		end
	end
	table.sort(out, function(a, b)
		if (a.updated_at or "") ~= (b.updated_at or "") then
			return (a.updated_at or "") > (b.updated_at or "")
		end
		return a.session_id < b.session_id
	end)
	return out
end

--- Builds filtered ACP traffic log entries.
function M.filtered_traffic(s: ChatState): { acp.TrafficEntry }
	local out: { acp.TrafficEntry } = {}
	if not s.client then
		return out
	end
	local q = util.trim(s.overlay_filter)
	local all = s.client.traffic
	for i = #all, 1, -1 do
		local e = all[i]
		if q == "" then
			table.insert(out, e)
		else
			local hay = e.dir .. " " .. e.method .. " " .. e.summary
			if util.fuzzy_score(hay, q) ~= nil then
				table.insert(out, e)
			end
		end
	end
	return out
end

--- Resets transcript state for a brand new or newly loaded session.
function M.clear_transcript(s: ChatState): ()
	s.turns = {}
	s.active_assistant_turn = nil
	s.tools_by_id = {}
	s.plan = {}
	s.plan_collapsed = false
	s.pending_permission = nil
	s.pending_permissions = {}
	s.queued_prompts = {}
	s.usage_used = 0
	s.usage_size = 0
	s.session_title = nil
	s.ide_readonly_session = false
	s.fork_reason = nil
	s.gen_chars = 0
	s.gen_started_at = nil
	s.last_tok_per_sec = nil
	s.session_cost_usd = 0
	s.session_input_tokens = 0
	s.session_cached_tokens = 0
	s.session_output_tokens = 0
	s.turn_output_chars = 0
	s.turn_thought_chars = 0
	s.auto_compacted_at_usage = 0
	s.auto_compact_last_attempt_at = 0
	s.settled_turn_ids = {}
	s.render_rev += 1
end

return M
