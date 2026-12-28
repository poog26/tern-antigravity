--!strict
-- Polished two-pane Antigravity Settings overlay:
-- - Sidebar navigation + single crisp search pill (multi-word search across all sections)
-- - Modified-setting dots (●), sidebar badges, section/global reset
-- - Real Flyover Dropdown menus for all multi-choice settings (with descriptions & ✓ checkmark)
-- - Deferred "Apply & Reconnect" banner when CLI flags change (never closes Settings mid-edit!)
-- - Unified Approval Mode (including Full Access with explicit destructive-command warning)
-- - Live ~/.gemini/antigravity-cli/settings.json & Hooks / MCP inspector
-- - Click-outside dismissal (lightDismiss)

local composer_edit = require("./composer_edit")
local config = require("./config")
local state_mod = require("./state")
local util = require("./util")

local M = {}

local ui = tern.ui

export type CategoryDef = {
	id: string,
	num: string,
	label: string,
	icon: string,
	subtitle: string,
	section: "plugin" | "antigravity",
}

export type DropdownOption = {
	value: string,
	label: string,
	description: string?,
	tone: string?,
}

export type DropdownSpec = {
	key: string,
	title: string,
	current: string,
	options: { DropdownOption },
}

local CATEGORIES: { CategoryDef } = {
	{
		id = "appearance",
		num = "01",
		label = "Appearance",
		icon = "palette",
		subtitle = "Composer style, hairline context meter, elapsed timings and diff colors.",
		section = "plugin",
	},
	{
		id = "model",
		num = "02",
		label = "Model",
		icon = "cpu",
		subtitle = "Default model, thinking effort, live tok/s, equivalent API cost and context meter.",
		section = "plugin",
	},
	{
		id = "interaction",
		num = "03",
		label = "Interaction",
		icon = "keyboard",
		subtitle = "Submit shortcuts, follow-up queueing, slash commands and session replay.",
		section = "plugin",
	},
	{
		id = "transcript",
		num = "04",
		label = "Transcript & Tools",
		icon = "list-checks",
		subtitle = "Thinking blocks, tool card density, diffs and code execution buttons.",
		section = "plugin",
	},
	{
		id = "permissions",
		num = "05",
		label = "Permissions",
		icon = "shield",
		subtitle = "Approval mode, sandbox flags and Antigravity CLI workspace trust.",
		section = "plugin",
	},
	{
		id = "workspace",
		num = "06",
		label = "Workspace",
		icon = "folder",
		subtitle = "Extra --add-dir folders and @file context discovery limits.",
		section = "plugin",
	},
	{
		id = "cli",
		num = "07",
		label = "Antigravity CLI",
		icon = "terminal",
		subtitle = "agy executable path, ACP launch flags and protocol log retention.",
		section = "plugin",
	},
	{
		id = "extensions",
		num = "08",
		label = "Hooks & MCP",
		icon = "plug",
		subtitle = "Live ~/.gemini hooks, MCP servers, plugins and AGENTS.md status.",
		section = "antigravity",
	},
}

function M.categories(): { CategoryDef }
	return CATEGORIES
end

local function with_props(node: Node, extra: { [string]: any }): Node
	local p: { [string]: any } = if node.p then table.clone(node.p) else {}
	for k, v in pairs(extra) do
		p[k] = v
	end
	node.p = p
	return node
end

local function icon_node(name: string, props: { [string]: any }?): Node
	local p: { [string]: any } = if props then table.clone(props) else {}
	p.name = name
	return ui.node("icon", p)
end

local function matches_search(hay: string, query: string): boolean
	if query == "" then
		return true
	end
	local low_h = string.lower(hay)
	for word in string.gmatch(string.lower(query), "%S+") do
		if not string.find(low_h, word, 1, true) then
			return false
		end
	end
	return true
end

-- ============================================================================
-- Option catalogs for Flyover Dropdowns
-- ============================================================================

local COMPOSER_OPTIONS: { DropdownOption } = {
	{ value = "floating", label = "Floating Glass", description = "Rounded floating card with subtle ambient glow" },
	{ value = "docked", label = "Top Rule Dock", description = "Full-width bottom dock separated by a clean top rule" },
	{ value = "minimal", label = "Minimal Flat", description = "Clean outlined composer with zero drop shadow" },
}

local SUBMIT_OPTIONS: { DropdownOption } = {
	{ value = "enter", label = "Enter sends", description = "Enter submits prompt; Shift+Enter inserts a newline" },
	{ value = "ctrl_enter", label = "Ctrl+Enter sends", description = "Ctrl+Enter submits prompt; Enter inserts a newline" },
}

local DENSITY_OPTIONS: { DropdownOption } = {
	{ value = "standard", label = "Standard", description = "Spacious tool cards with clear icons and metadata" },
	{ value = "compact", label = "Compact", description = "Dense single-line tool rows for tool-heavy sessions" },
}

local TOOL_CAP_OPTIONS: { DropdownOption } = {
	{ value = "3000", label = "3,000 chars", description = "Short inline output preview" },
	{ value = "6000", label = "6,000 chars", description = "Balanced inline output preview (default)" },
	{ value = "16000", label = "16,000 chars", description = "Extended inline output preview" },
}

local WARN_PCT_OPTIONS: { DropdownOption } = {
	{ value = "70", label = "70%", description = "Early context warning" },
	{ value = "75", label = "75%", description = "Balanced warning threshold (default)" },
	{ value = "80", label = "80%", description = "Late context warning" },
	{ value = "85", label = "85%", description = "Warning right before auto-compaction" },
}

local AUTO_COMPACT_OPTIONS: { DropdownOption } = {
	{ value = "0", label = "Off (Antigravity default)", description = "Let Antigravity compact automatically near 90% of context" },
	{ value = "300000", label = "300k tokens", description = "Auto-run /compact after any turn reaching 300k tokens" },
	{ value = "450000", label = "450k tokens", description = "Auto-run /compact after any turn reaching 450k tokens (recommended)" },
	{ value = "600000", label = "600k tokens", description = "Auto-run /compact after any turn reaching 600k tokens" },
	{ value = "800000", label = "800k tokens", description = "Auto-run /compact after any turn reaching 800k tokens" },
}

local SCAN_DEPTH_OPTIONS: { DropdownOption } = {
	{ value = "2", label = "2 levels", description = "Fastest scan for large folders (default)" },
	{ value = "3", label = "3 levels", description = "Balanced project tree depth" },
	{ value = "4", label = "4 levels", description = "Deep nested file search" },
}

local ATTACH_KB_OPTIONS: { DropdownOption } = {
	{ value = "128", label = "128 KB", description = "Keep prompts lean; link larger files" },
	{ value = "512", label = "512 KB", description = "Embed medium source files directly (default)" },
	{ value = "1024", label = "1 MB", description = "Embed large files directly in context" },
}

local LOG_CAP_OPTIONS: { DropdownOption } = {
	{ value = "100", label = "100 msgs", description = "Minimal memory footprint" },
	{ value = "250", label = "250 msgs", description = "Standard ACP traffic history (default)" },
	{ value = "500", label = "500 msgs", description = "Extended debugging buffer" },
	{ value = "1000", label = "1,000 msgs", description = "Deep session protocol capture" },
}

local CLI_PERM_OPTIONS: { DropdownOption } = {
	{ value = "always-proceed", label = "Always proceed", description = "CLI native setting: proceed without per-tool prompts" },
	{ value = "auto-decide", label = "Auto decide", description = "CLI native setting: auto-approve safe tools, ask on risky ones" },
	{ value = "ask-every-time", label = "Ask every time", description = "CLI native setting: prompt before every tool execution" },
}

--- Returns the full DropdownSpec for a setting key (used both for labels and the Flyover menu).
function M.get_dropdown_spec(s: state_mod.ChatState, key: string): DropdownSpec?
	local p = s.prefs
	if key == "composer_shape" then
		return { key = key, title = "Composer Shape", current = p.composer_shape, options = COMPOSER_OPTIONS }
	elseif key == "submit_key" then
		return { key = key, title = "Send Shortcut", current = p.submit_key, options = SUBMIT_OPTIONS }
	elseif key == "tool_density" then
		return { key = key, title = "Tool Card Density", current = p.tool_density, options = DENSITY_OPTIONS }
	elseif key == "tool_output_cap" then
		return { key = key, title = "Tool Output Preview Limit", current = tostring(p.tool_output_cap), options = TOOL_CAP_OPTIONS }
	elseif key == "context_warn_pct" then
		return { key = key, title = "Context Warning Threshold", current = tostring(p.context_warn_pct), options = WARN_PCT_OPTIONS }
	elseif key == "auto_compact_tokens" then
		return { key = key, title = "Auto-Compact Threshold", current = tostring(p.auto_compact_tokens), options = AUTO_COMPACT_OPTIONS }
	elseif key == "file_scan_depth" then
		return { key = key, title = "@file Scan Depth", current = tostring(p.file_scan_depth), options = SCAN_DEPTH_OPTIONS }
	elseif key == "max_attach_kb" then
		return { key = key, title = "Max Embedded File Size", current = tostring(p.max_attach_kb), options = ATTACH_KB_OPTIONS }
	elseif key == "max_log_entries" then
		return { key = key, title = "ACP Protocol Log Buffer", current = tostring(p.max_log_entries), options = LOG_CAP_OPTIONS }
	elseif key == "default_model" then
		local opts: { DropdownOption } = {
			{ value = "", label = "(Antigravity default)", description = "Let agy choose its default model" },
		}
		local seen_m: { [string]: boolean } = { [""] = true }
		local mopt = state_mod.get_config_option(s, "model")
		if mopt then
			for _, ch in ipairs(mopt.options) do
				seen_m[ch.value] = true
				table.insert(opts, { value = ch.value, label = ch.name, description = ch.value })
			end
		end
		if p.default_model ~= "" and not seen_m[p.default_model] then
			table.insert(opts, { value = p.default_model, label = p.default_model, description = "Saved default (currently not advertised)" })
		end
		return { key = key, title = "Default Model", current = p.default_model, options = opts }
	elseif key == "default_thought_level" then
		local opts: { DropdownOption } = {
			{ value = "", label = "(Model default)", description = "Use each model's default reasoning effort" },
		}
		local seen_t: { [string]: boolean } = { [""] = true }
		local topt = state_mod.get_config_option(s, "thought_level")
		if topt and #topt.options > 0 then
			for _, ch in ipairs(topt.options) do
				seen_t[ch.value] = true
				table.insert(opts, { value = ch.value, label = ch.name, description = ch.description or ch.value })
			end
		else
			-- Standard fallback when currently on a fixed-thinking model (e.g. Orchestrator) or disconnected
			for _, std in ipairs({
				{ value = "low", label = "Low", description = "Lightest reasoning effort" },
				{ value = "medium", label = "Medium", description = "Balanced reasoning effort" },
				{ value = "high", label = "High", description = "Deep reasoning effort" },
				{ value = "xhigh", label = "Extra", description = "Maximum reasoning effort (where supported)" },
			}) do
				seen_t[std.value] = true
				table.insert(opts, std)
			end
		end
		if p.default_thought_level ~= "" and not seen_t[p.default_thought_level] then
			table.insert(opts, { value = p.default_thought_level, label = p.default_thought_level, description = "Saved default" })
		end
		return { key = key, title = "Default Thinking Level", current = p.default_thought_level, options = opts }
	elseif key == "default_mode" then
		local opts: { DropdownOption } = {
			{ value = "", label = "(Antigravity default)", description = "Use Antigravity's built-in default mode" },
		}
		local mopt = state_mod.get_config_option(s, "mode")
		if mopt and #mopt.options > 0 then
			for _, ch in ipairs(mopt.options) do
				local desc = ch.description
				if ch.value == "auto" then
					desc = "Approve edits & safe commands; still asks before irreversible actions like rm -rf"
				end
				table.insert(opts, { value = ch.value, label = ch.name, description = desc })
			end
		else
			for _, m in ipairs(s.modes) do
				table.insert(opts, { value = m.id, label = m.name, description = m.description })
			end
		end
		table.insert(opts, {
			value = "full-access",
			label = "Full Access (Bypass Prompts)",
			description = "Launches with --dangerously-skip-permissions. Auto-approves ALL commands with NO confirmation before destructive actions (e.g. rm -rf).",
			tone = "warning",
		})
		local cur = if p.skip_permissions then "full-access" else p.default_mode
		return { key = key, title = "Default Approval Mode", current = cur, options = opts }
	elseif key == "cli_tool_perm" then
		local cur = if s.agy_env then s.agy_env.cli_settings.toolPermission else "ask-every-time"
		return { key = key, title = "Native Tool Permission Policy", current = cur, options = CLI_PERM_OPTIONS }
	end
	return nil
end

local function label_for_dropdown(s: state_mod.ChatState, key: string): string
	local spec = M.get_dropdown_spec(s, key)
	if not spec then
		return key
	end
	for _, opt in ipairs(spec.options) do
		if opt.value == spec.current then
			return opt.label
		end
	end
	return if spec.current ~= "" then spec.current else "(Default)"
end

-- ============================================================================
-- Reusable setting row primitives
-- ============================================================================

local function setting_row(
	key: string,
	title: string,
	desc: string,
	modified: boolean,
	control: Node,
	search_query: string
): Node?
	if search_query ~= "" then
		if not matches_search(title .. " " .. desc, search_query) then
			return nil
		end
	end

	local title_spans: { Span | string } = {}
	if modified then
		table.insert(title_spans, ui.span("● ", "accent"))
	end
	table.insert(title_spans, ui.span(title, "strong"))

	local left = with_props(
		ui.col({
			ui.text(title_spans),
			ui.text(ui.span(desc, "muted")),
		}),
		{ role = "agy.pf.row_text" }
	)

	local right = with_props(ui.row({ control }), { role = "agy.pf.row_ctl", align = "center" })

	return with_props(
		ui.row({ left, right }),
		{ key = "sr_" .. key, role = "agy.pf.row", justify = "between", align = "center" }
	)
end

local function switch_control(pref_key: string, on: boolean, act_prefix: string?): Node
	local act = (act_prefix or "pref_toggle") .. "=" .. pref_key
	return ui.node("switch", {
		key = "sw_" .. pref_key,
		on = on,
		actions = {
			toggle = act,
			change = act,
		},
	})
end

local function dropdown_control(s: state_mod.ChatState, key: string, tooltip: string?): Node
	local label = label_for_dropdown(s, key)
	local is_open = s.settings_dropdown == key
	return with_props(
		ui.button(label .. "  ▾", {
			key = "dd_" .. key,
			size = "sm",
			on = is_open,
			title = tooltip or "Click to choose an option",
			actions = { click = "settings_dd_open=" .. key },
		}),
		{ role = if is_open then "agy.pf.pill agy.pf.pill_open" else "agy.pf.pill" }
	)
end

local function setting_group(key: string, heading: string, rows: { Node? }): Node?
	local visible: { Node } = {}
	for _, r in ipairs(rows) do
		if r ~= nil then
			table.insert(visible, r)
		end
	end
	if #visible == 0 then
		return nil
	end
	local box = with_props(ui.col(visible), { role = "agy.pf.card" })
	return with_props(
		ui.col({
			with_props(ui.text(ui.span(heading, "muted")), { role = "agy.pf.group_head" }),
			box,
		}),
		{ key = "grp_" .. key, role = "agy.pf.group" }
	)
end

-- ============================================================================
-- Category content builders
-- ============================================================================

local function build_appearance_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}
	local g1 = setting_group("welcome_style", "Surface", {
		setting_row(
			"color_blind_diffs",
			"Color-Blind Diff Mode",
			"Use blue instead of green for added lines in file diffs",
			config.is_modified(p, "color_blind_diffs"),
			switch_control("color_blind_diffs", p.color_blind_diffs),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	local g2 = setting_group("composer_style", "Composer & Status", {
		setting_row(
			"composer_shape",
			"Composer Shape",
			"Visual chrome of the prompt editor and bottom controls bar",
			config.is_modified(p, "composer_shape"),
			dropdown_control(s, "composer_shape"),
			q
		),
		setting_row(
			"show_status_strip",
			"Hairline Context Usage Line",
			"Show the clickable OMP-style context usage hairline meter along the top of the composer",
			config.is_modified(p, "show_status_strip"),
			switch_control("show_status_strip", p.show_status_strip),
			q
		),
		setting_row(
			"show_durations",
			"Show Elapsed Timings",
			"Display live turn durations and tool call timings (never shown on replayed history)",
			config.is_modified(p, "show_durations"),
			switch_control("show_durations", p.show_durations),
			q
		),
	})
	if g2 then
		table.insert(groups, g2)
	end
	return groups
end

local function build_model_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}

	local g1 = setting_group("model_defaults", "New Session Defaults", {
		setting_row(
			"default_model",
			"Default Model",
			"Applied automatically whenever a new Antigravity chat opens",
			config.is_modified(p, "default_model"),
			dropdown_control(s, "default_model", "Choose default Antigravity model"),
			q
		),
		setting_row(
			"default_thought_level",
			"Default Thinking Level",
			"Preferred reasoning effort applied to new sessions when supported by the model",
			config.is_modified(p, "default_thought_level"),
			dropdown_control(s, "default_thought_level"),
			q
		),
		setting_row(
			"pin_current_model",
			"Use Active Session as Default",
			"Pin the current session's model (" .. state_mod.current_option_label(s, "model", "none") .. ") and thinking level as your new-chat defaults",
			false,
			ui.button("Pin current", {
				icon = "check",
				size = "sm",
				actions = { click = "pref_pin_current_model" },
			}),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	local g2 = setting_group("model_telemetry", "Telemetry & Readouts", {
		setting_row(
			"show_gen_rate",
			"Live Generation Rate",
			"Show an estimated tok/s streaming readout in the composer bar and keep the last reading between turns",
			config.is_modified(p, "show_gen_rate"),
			switch_control("show_gen_rate", p.show_gen_rate),
			q
		),
		setting_row(
			"show_equiv_cost",
			"Equivalent API Pricing",
			"Show local estimated API cost (e.g. ~$0.05) in the composer bar for subscription-covered usage",
			config.is_modified(p, "show_equiv_cost"),
			switch_control("show_equiv_cost", p.show_equiv_cost),
			q
		),
		setting_row(
			"show_context_meter",
			"Context Window Meter",
			"Show live context usage percentage and clickable breakdown menu",
			config.is_modified(p, "show_context_meter"),
			switch_control("show_context_meter", p.show_context_meter),
			q
		),
		setting_row(
			"context_warn_pct",
			"Context Warning Threshold",
			"Percentage of context window where the meter shifts to amber warning tone",
			config.is_modified(p, "context_warn_pct"),
			dropdown_control(s, "context_warn_pct"),
			q
		),
		setting_row(
			"auto_compact_tokens",
			"Auto-Compact Threshold",
			"Automatically send /compact after a completed turn once context usage reaches this token limit",
			config.is_modified(p, "auto_compact_tokens"),
			dropdown_control(s, "auto_compact_tokens"),
			q
		),
	})
	if g2 then
		table.insert(groups, g2)
	end
	return groups
end

local function build_interaction_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}
	local g1 = setting_group("input_behavior", "Composer & Keyboard", {
		setting_row(
			"submit_key",
			"Send Shortcut",
			"Choose whether Enter sends immediately (Shift+Enter newline) or Ctrl+Enter sends (Enter newline)",
			config.is_modified(p, "submit_key"),
			dropdown_control(s, "submit_key"),
			q
		),
		setting_row(
			"queue_while_busy",
			"Queue Follow-ups While Busy",
			"Submitting a message during an active turn queues it to send automatically when the turn finishes",
			config.is_modified(p, "queue_while_busy"),
			switch_control("queue_while_busy", p.queue_while_busy),
			q
		),
		setting_row(
			"show_skills_in_slash",
			"Show Skills Immediately in / Menu",
			"When off, type at least two characters to find skills or use /skills to browse them",
			config.is_modified(p, "show_skills_in_slash"),
			switch_control("show_skills_in_slash", p.show_skills_in_slash),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	local g2 = setting_group("session_ux", "Sessions & Replay", {
		setting_row(
			"show_recent_on_welcome",
			"Show Recent Sessions on Welcome",
			"List up to 5 recent conversations in the current folder for one-click resume",
			config.is_modified(p, "show_recent_on_welcome"),
			switch_control("show_recent_on_welcome", p.show_recent_on_welcome),
			q
		),
		setting_row(
			"clean_external_wrappers",
			"Clean T3 Code XML Wrappers on Replay",
			"Extract the real user prompt cleanly when loading sessions originally started in T3 Code",
			config.is_modified(p, "clean_external_wrappers"),
			switch_control("clean_external_wrappers", p.clean_external_wrappers),
			q
		),
	})
	if g2 then
		table.insert(groups, g2)
	end
	return groups
end

local function build_transcript_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}
	local g1 = setting_group("thinking_display", "Thinking & Reasoning", {
		setting_row(
			"expand_thinking",
			"Expand Thinking by Default",
			"Open Antigravity thought blocks automatically instead of collapsing them (toggle anytime with Ctrl+O)",
			config.is_modified(p, "expand_thinking"),
			switch_control("expand_thinking", p.expand_thinking),
			q
		),
		setting_row(
			"stream_thinking_preview",
			"Live Thinking Summary Line",
			"Show the latest line of active reasoning beside the Thinking header while streaming",
			config.is_modified(p, "stream_thinking_preview"),
			switch_control("stream_thinking_preview", p.stream_thinking_preview),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	local g2 = setting_group("tool_rendering", "Tool Calls & Code Blocks", {
		setting_row(
			"tool_density",
			"Tool Card Density",
			"Standard spacious cards or compact single-line rows for tool-heavy sessions",
			config.is_modified(p, "tool_density"),
			dropdown_control(s, "tool_density"),
			q
		),
		setting_row(
			"auto_expand_diffs",
			"Auto-Expand Live Edit Diffs",
			"Automatically open diff previews on newly completed file edits during a live turn",
			config.is_modified(p, "auto_expand_diffs"),
			switch_control("auto_expand_diffs", p.auto_expand_diffs),
			q
		),
		setting_row(
			"code_block_run",
			"Code Block Run Buttons",
			"Show Tern's executable Run button on shell code blocks inside Antigravity replies",
			config.is_modified(p, "code_block_run"),
			switch_control("code_block_run", p.code_block_run),
			q
		),
		setting_row(
			"tool_output_cap",
			"Tool Output Preview Limit",
			"Maximum characters rendered inline inside an expanded tool card before truncating",
			config.is_modified(p, "tool_output_cap"),
			dropdown_control(s, "tool_output_cap"),
			q
		),
	})
	if g2 then
		table.insert(groups, g2)
	end
	return groups
end

local function build_permissions_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}

	local mode_modified = config.is_modified(p, "default_mode") or config.is_modified(p, "skip_permissions")
	local g1 = setting_group("acp_perms", "Session Approval & Sandbox", {
		setting_row(
			"default_mode",
			"Default Approval Mode",
			"Choose Default, Accept edits, Auto (safe commands; still asks before rm -rf), Plan, or Full Access (--dangerously-skip-permissions)",
			mode_modified,
			dropdown_control(s, "default_mode"),
			q
		),
		setting_row(
			"sandbox_mode",
			"Terminal Sandbox (--sandbox)",
			"Runs agy acp with terminal sandbox restrictions enabled (applied on reconnect)",
			config.is_modified(p, "sandbox_mode"),
			switch_control("sandbox_mode", p.sandbox_mode),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	-- Live Antigravity CLI ~/.gemini/antigravity-cli/settings.json controls
	local env_info = s.agy_env
	if env_info then
		local cli = env_info.cli_settings
		local g2 = setting_group("agy_cli_perms", "Antigravity Native Policy (~/.gemini/antigravity-cli/settings.json)", {
			setting_row(
				"cli_allow_non_ws",
				"Allow Non-Workspace Access",
				"Native agy setting: allow reading/writing files outside the active workspace folder",
				false,
				switch_control("allowNonWorkspaceAccess", cli.allowNonWorkspaceAccess, "cli_toggle"),
				q
			),
			setting_row(
				"cli_tool_perm",
				"Native Tool Permission Policy",
				"Default permission policy stored in Antigravity CLI's own settings.json",
				false,
				dropdown_control(s, "cli_tool_perm", "Choose native agy toolPermission"),
				q
			),
		})
		if g2 then
			table.insert(groups, g2)
		end

		if matches_search("trusted workspaces folders", q) then
			local ws_rows: { Node } = {}
			if #cli.trustedWorkspaces == 0 then
				table.insert(ws_rows, with_props(ui.text(ui.span("No trusted workspaces saved yet.", "muted")), { role = "agy.pf.row" }))
			else
				for idx, ws in ipairs(cli.trustedWorkspaces) do
					table.insert(
						ws_rows,
						with_props(
							ui.row({
								ui.row({ icon_node("folder", { tone = "accent" }), ui.text(ui.span(ws, "mono")) }),
								ui.button("Remove", {
									icon = "x",
									size = "sm",
									variant = "quiet",
									actions = { click = "cli_untrust_ws=" .. tostring(idx) },
								}),
							}),
							{ key = "tws_" .. tostring(idx), role = "agy.pf.row", justify = "between", align = "center" }
						)
					)
				end
			end
			table.insert(
				ws_rows,
				with_props(
					ui.row({
						ui.text(ui.span("Current folder: " .. util.display_path(s.cwd, nil), "muted mono")),
						ui.button("Trust Current Folder", {
							icon = "plus",
							size = "sm",
							actions = { click = "cli_trust_cwd" },
						}),
					}),
					{ key = "tws_add", role = "agy.pf.row", justify = "between", align = "center" }
				)
			)
			local g3 = setting_group("trusted_ws", "Trusted Workspaces", ws_rows)
			if g3 then
				table.insert(groups, g3)
			end
		end
	end

	return groups
end

local function build_workspace_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}
	local g1 = setting_group("at_files", "@file Discovery & Context", {
		setting_row(
			"file_scan_depth",
			"@file Scan Depth",
			"Directory depth scanned when typing @ in the composer",
			config.is_modified(p, "file_scan_depth"),
			dropdown_control(s, "file_scan_depth"),
			q
		),
		setting_row(
			"include_dotfiles",
			"Include Dotfiles in @ Picker",
			"Show hidden dotfiles (e.g. .env, .github) when searching files with @",
			config.is_modified(p, "include_dotfiles"),
			switch_control("include_dotfiles", p.include_dotfiles),
			q
		),
		setting_row(
			"max_attach_kb",
			"Max Embedded File Size",
			"Files larger than this send as a resource_link instead of embedding full text",
			config.is_modified(p, "max_attach_kb"),
			dropdown_control(s, "max_attach_kb"),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	if matches_search("additional workspace directories add-dir multi-directory", q) then
		local dir_rows: { Node } = {
			with_props(
				ui.row({
					ui.col({
						ui.text(ui.span("Session Workspace Directories", "strong")),
						ui.text(ui.span("Primary: " .. util.display_path(s.cwd, nil) .. string.format(" · %d extra", #s.extra_dirs), "muted mono")),
					}),
					ui.button("Manage --add-dir…", {
						icon = "folder",
						size = "sm",
						actions = { click = "open_overlay=add_dir" },
					}),
				}),
				{ key = "ws_manage", role = "agy.pf.row", justify = "between", align = "center" }
			),
		}
		local g2 = setting_group("extra_dirs", "Multi-Directory Workspaces", dir_rows)
		if g2 then
			table.insert(groups, g2)
		end
	end

	return groups
end

local function build_cli_groups(s: state_mod.ChatState, q: string): { Node }
	local p = s.prefs
	local groups: { Node } = {}
	local detected = config.find_agy_executable(p)

	local g1 = setting_group("cli_flags", "ACP Process Flags (applied when you click Apply & Reconnect)", {
		setting_row(
			"include_default_customizations",
			"Include Default Customizations",
			"Passes --include-default-customizations to agy acp (built-in skills, rules and defaults)",
			config.is_modified(p, "include_default_customizations"),
			switch_control("include_default_customizations", p.include_default_customizations),
			q
		),
		setting_row(
			"disable_telemetry",
			"Disable Telemetry (--disable-telemetry)",
			"Passes --disable-telemetry when launching agy acp",
			config.is_modified(p, "disable_telemetry"),
			switch_control("disable_telemetry", p.disable_telemetry),
			q
		),
		setting_row(
			"process_per_session",
			"Isolate Worker Per Session (--process-per-session)",
			"Serve each ACP session from its own worker process",
			config.is_modified(p, "process_per_session"),
			switch_control("process_per_session", p.process_per_session),
			q
		),
		setting_row(
			"max_log_entries",
			"ACP Protocol Log Buffer",
			"Number of JSON-RPC frames kept in memory for the /log inspector",
			config.is_modified(p, "max_log_entries"),
			dropdown_control(s, "max_log_entries"),
			q
		),
	})
	if g1 then
		table.insert(groups, g1)
	end

	if matches_search("executable runtime session version reconnect log reset agy path", q) then
		local rt_btns: { Node } = {
			ui.button("Reconnect agy", {
				icon = "refresh",
				size = "sm",
				variant = "primary",
				actions = { click = "apply_reconnect" },
			}),
			ui.button("Open ACP Log", {
				icon = "list",
				size = "sm",
				actions = { click = "open_overlay=log" },
			}),
			ui.button("Copy Path", {
				icon = "copy",
				size = "sm",
				variant = "quiet",
				actions = { click = "copy_exe_path" },
			}),
		}
		if p.agy_path ~= "" then
			table.insert(rt_btns, ui.button("Clear Custom Path", {
				icon = "x",
				size = "sm",
				variant = "quiet",
				actions = { click = "pref_clear_agy_path" },
			}))
		end
		table.insert(rt_btns, ui.button("Reset All Plugin Settings", {
			icon = "revert",
			size = "sm",
			variant = "danger",
			actions = { click = "pref_reset_all" },
		}))
		local info_card = with_props(
			ui.col({
				ui.kv({
					{ ui.span("Executable", "muted"), ui.span(detected, "mono") },
					{ ui.span("Agent", "muted"), ui.span(s.agent_name .. (if s.agent_version ~= "" then (" " .. s.agent_version) else ""), "mono") },
					{ ui.span("Session ID", "muted"), ui.span(s.session_id or "(none)", "mono") },
				}),
				with_props(ui.row(rt_btns), { wrap = true }),
			}),
			{ role = "agy.pf.card agy.pf.pad" }
		)
		table.insert(
			groups,
			with_props(
				ui.col({
					with_props(ui.text(ui.span("Runtime & Diagnostics", "muted")), { role = "agy.pf.group_head" }),
					info_card,
				}),
				{ key = "grp_runtime", role = "agy.pf.group" }
			)
		)
	end

	return groups
end

local function build_extensions_groups(s: state_mod.ChatState, q: string): { Node }
	local env_info = s.agy_env
	local groups: { Node } = {}
	if not env_info then
		table.insert(groups, ui.text(ui.span("Could not inspect ~/.gemini configuration.", "muted")))
		return groups
	end

	-- MCP Servers
	local mcp_rows: { Node } = {}
	if #env_info.mcp_servers == 0 then
		if q == "" then
			table.insert(mcp_rows, with_props(ui.text(ui.span("No MCP servers configured in ~/.gemini/config/mcp_config.json", "muted")), { role = "agy.pf.row" }))
		end
	else
		for idx, srv in ipairs(env_info.mcp_servers) do
			local tools_str = if #srv.tools > 0 then ("Tools: " .. table.concat(srv.tools, ", ")) else "All tools"
			local r = setting_row(
				"mcp_" .. tostring(idx),
				srv.name,
				srv.endpoint .. " · " .. tools_str,
				false,
				ui.badge(if srv.timeout then (tostring(srv.timeout) .. "s") else "active", "accent"),
				q
			)
			if r then
				table.insert(mcp_rows, r)
			end
		end
	end
	if q == "" then
		table.insert(
			mcp_rows,
			with_props(
				ui.row({
					ui.text(ui.span(util.display_path(env_info.mcp_path, nil), "muted mono")),
					ui.button("Open mcp_config.json", {
						icon = "file",
						size = "sm",
						actions = { click = "open_file=" .. env_info.mcp_path },
					}),
				}),
				{ key = "mcp_open", role = "agy.pf.row", justify = "between", align = "center" }
			)
		)
	end
	local gm = setting_group("mcp_servers", "MCP Servers", mcp_rows)
	if gm then
		table.insert(groups, gm)
	end

	-- Hooks
	local hook_rows: { Node } = {}
	if #env_info.hooks == 0 then
		if q == "" then
			table.insert(hook_rows, with_props(ui.text(ui.span("No lifecycle hooks configured in ~/.gemini/config/hooks.json", "muted")), { role = "agy.pf.row" }))
		end
	else
		for idx, h in ipairs(env_info.hooks) do
			local r = setting_row(
				"hook_" .. tostring(idx),
				h.plugin .. " · " .. h.event,
				util.truncate(h.command, 72),
				false,
				ui.badge(if h.timeout then (tostring(h.timeout) .. "s") else "hook", "success"),
				q
			)
			if r then
				table.insert(hook_rows, r)
			end
		end
	end
	if q == "" then
		table.insert(
			hook_rows,
			with_props(
				ui.row({
					ui.text(ui.span(util.display_path(env_info.hooks_path, nil), "muted mono")),
					ui.button("Open hooks.json", {
						icon = "file",
						size = "sm",
						actions = { click = "open_file=" .. env_info.hooks_path },
					}),
				}),
				{ key = "hooks_open", role = "agy.pf.row", justify = "between", align = "center" }
			)
		)
	end
	local gh = setting_group("hooks", "Lifecycle Hooks", hook_rows)
	if gh then
		table.insert(groups, gh)
	end

	-- Plugins & AGENTS.md
	local extra_rows: { Node } = {}
	for idx, pl in ipairs(env_info.plugins) do
		local r = setting_row(
			"agypl_" .. tostring(idx),
			"Plugin: " .. pl.name,
			"Configured in ~/.gemini/config/config.json",
			false,
			ui.badge(if pl.enabled then "enabled" else "disabled", if pl.enabled then "success" else "muted"),
			q
		)
		if r then
			table.insert(extra_rows, r)
		end
	end
	local md_row = setting_row(
		"agents_md",
		"Global Persona & Rules (AGENTS.md)",
		if env_info.agents_md_exists then util.display_path(env_info.agents_md_path, nil) else "Not found",
		false,
		ui.button(if env_info.agents_md_exists then "Open AGENTS.md" else "Missing", {
			icon = "file",
			size = "sm",
			disabled = if not env_info.agents_md_exists then "File does not exist" else false,
			actions = { click = "open_file=" .. env_info.agents_md_path },
		}),
		q
	)
	if md_row then
		table.insert(extra_rows, md_row)
	end
	local ge = setting_group("agy_extras", "Antigravity Plugins & Persona", extra_rows)
	if ge then
		table.insert(groups, ge)
	end

	return groups
end

local function groups_for_category(s: state_mod.ChatState, cat_id: string, q: string): { Node }
	if cat_id == "appearance" then
		return build_appearance_groups(s, q)
	elseif cat_id == "model" then
		return build_model_groups(s, q)
	elseif cat_id == "interaction" then
		return build_interaction_groups(s, q)
	elseif cat_id == "transcript" then
		return build_transcript_groups(s, q)
	elseif cat_id == "permissions" then
		return build_permissions_groups(s, q)
	elseif cat_id == "workspace" then
		return build_workspace_groups(s, q)
	elseif cat_id == "cli" then
		return build_cli_groups(s, q)
	elseif cat_id == "extensions" then
		return build_extensions_groups(s, q)
	end
	return {}
end

-- ============================================================================
-- Flyover Choice Menu (rendered cleanly over Settings when a dropdown is open)
-- ============================================================================

local function render_flyover_menu(s: state_mod.ChatState): Node?
	local dd_key = s.settings_dropdown
	if not dd_key or dd_key == "" then
		return nil
	end
	local spec = M.get_dropdown_spec(s, dd_key)
	if not spec then
		return nil
	end

	local opt_nodes: { Node } = {}
	local dd_sel = math.clamp(s.settings_dd_index or 1, 1, math.max(1, #spec.options))
	for idx, opt in ipairs(spec.options) do
		local is_cur = opt.value == spec.current
		local is_sel = idx == dd_sel
		local left_parts: { Node } = {
			ui.text(ui.span(opt.label, if opt.tone == "warning" then "strong warning" elseif is_cur then "strong accent" else "strong")),
		}
		if opt.description and opt.description ~= "" then
			table.insert(left_parts, ui.text(ui.span(opt.description, "muted")))
		end
		local right_parts: { Node } = {}
		if is_cur then
			table.insert(right_parts, icon_node("check", { tone = "accent" }))
		end
		local opt_role = "agy.pf.fly_opt"
		if is_cur then
			opt_role ..= " agy.pf.fly_on"
		end
		if is_sel then
			opt_role ..= " agy.pf.fly_sel"
		end
		table.insert(
			opt_nodes,
			with_props(
				ui.row({
					with_props(ui.col(left_parts), { role = "agy.pf.fly_text" }),
					ui.row(right_parts),
				}),
				{
					key = "flyopt_" .. tostring(idx),
					role = opt_role,
					justify = "between",
					align = "center",
					actions = { click = "settings_dd_pick=" .. dd_key .. "|" .. opt.value },
				}
			)
		)
	end

	local fly_card = with_props(
		ui.col({
			with_props(
				ui.row({
					ui.text(ui.span(spec.title, "strong")),
					ui.button("", {
						icon = "x",
						size = "sm",
						variant = "quiet",
						title = "Close menu (Esc)",
						actions = { click = "settings_dd_close" },
					}),
				}),
				{ role = "agy.pf.fly_head", justify = "between", align = "center" }
			),
			with_props(ui.col(opt_nodes), { role = "agy.pf.fly_list" }),
		}),
		{ key = "pf_fly_card", role = "agy.pf.fly_card" }
	)

	-- Backdrop scrim inside Settings that closes the flyover without closing Settings
	local scrim = with_props(
		ui.el("div", {
			key = "pf_fly_scrim",
			actions = { click = "settings_dd_close" },
		}),
		{ role = "agy.pf.fly_scrim" }
	)

	return with_props(ui.col({ scrim, fly_card }), { key = "pf_fly_wrap", role = "agy.pf.fly_wrap" })
end

-- ============================================================================
-- Full two-pane Settings window renderer
-- ============================================================================

function M.render(s: state_mod.ChatState): Node
	local active_id = s.settings_category or "appearance"
	local q = util.trim(s.overlay_filter)

	local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)

	-- 1. Left navigation sidebar
	local nav_children: { Node } = {
		with_props(
			ui.row({
				icon_node("provider-google-antigravity", { role = "agy.pf.brand_ico" }),
				ui.text(ui.span("Antigravity settings", "strong")),
			}),
			{ key = "pf_brand", role = "agy.pf.brand", align = "center" }
		),
		with_props(
			ui.row({
				icon_node("search", { tone = "muted" }),
				ui.node("editor", {
					key = "ov_filter",
					text = s.overlay_filter,
					cursor = composer_edit.byte_to_utf16(s.overlay_filter, fc),
					placeholder = "Search settings…",
					maxLines = 1,
					transparent = true,
				}),
			}),
			{ key = "pf_search", role = "agy.pf.search", align = "center" }
		),
	}

	local added_divider = false
	for _, cat in ipairs(CATEGORIES) do
		if cat.section == "antigravity" and not added_divider then
			added_divider = true
			table.insert(nav_children, with_props(ui.text(ui.span("Environment", "muted")), { role = "agy.pf.nav_sec" }))
		end
		local is_active = (cat.id == active_id) and (q == "")
		local mod_count = config.category_modified_count(s.prefs, cat.id)
		local row_items: { Node } = {
			ui.row({
				icon_node(cat.icon, { tone = if is_active then "accent" else "muted" }),
				ui.text(ui.span(cat.label, if is_active then "strong" else nil)),
			}),
		}
		if mod_count > 0 then
			table.insert(row_items, ui.text(ui.span(tostring(mod_count), "accent mono")))
		elseif cat.id == "extensions" and s.agy_env then
			local cnt = #s.agy_env.hooks + #s.agy_env.mcp_servers
			if cnt > 0 then
				table.insert(row_items, ui.text(ui.span(tostring(cnt), "muted mono")))
			end
		end
		local nav_btn = with_props(
			ui.row(row_items),
			{
				key = "nav_" .. cat.id,
				role = if is_active then "agy.pf.nav_item agy.pf.nav_on" else "agy.pf.nav_item",
				justify = "between",
				align = "center",
				actions = { click = "settings_cat=" .. cat.id },
			}
		)
		table.insert(nav_children, nav_btn)
	end

	local sidebar = with_props(ui.col(nav_children), { key = "pf_sidebar", role = "agy.pf.sidebar" })

	-- 2. Right main pane
	local right_children: { Node } = {}

	-- Deferred reconnect banner (when CLI launch flags changed — never kicks user out of Settings!)
	if s.needs_reconnect then
		table.insert(
			right_children,
			with_props(
				ui.row({
					ui.row({
						icon_node("refresh", { tone = "warning" }),
						ui.text(ui.span("CLI launch flags changed — reconnect agy when you're done editing.", "warning")),
					}),
					ui.button("Apply & Reconnect", {
						icon = "refresh",
						size = "sm",
						variant = "primary",
						actions = { click = "apply_reconnect" },
					}),
				}),
				{ key = "pf_reconn_bar", role = "agy.pf.reconn", justify = "between", align = "center" }
			)
		)
	end

	if q ~= "" then
		local header_row = with_props(
			ui.row({
				ui.col({
					ui.text(ui.span("SEARCH RESULTS", "accent mono")),
					with_props(ui.text(ui.span("Matches for \"" .. q .. "\"", "strong")), { role = "agy.pf.title" }),
				}),
				ui.button("", {
					icon = "x",
					size = "sm",
					variant = "quiet",
					title = "Close settings (Esc)",
					actions = { click = "close_overlay" },
				}),
			}),
			{ role = "agy.pf.head", justify = "between", align = "start" }
		)
		table.insert(right_children, header_row)

		local total_found = 0
		for _, cat in ipairs(CATEGORIES) do
			local cgroups = groups_for_category(s, cat.id, q)
			if #cgroups > 0 then
				total_found += #cgroups
				table.insert(
					right_children,
					with_props(ui.text(ui.span(cat.num .. " · " .. cat.label, "accent mono")), { role = "agy.pf.eyebrow" })
				)
				for _, g in ipairs(cgroups) do
					table.insert(right_children, g)
				end
			end
		end
		if total_found == 0 then
			table.insert(
				right_children,
				ui.text(ui.span("No settings match \"" .. q .. "\". Press Esc or Backspace to clear search.", "muted"))
			)
		end
	else
		local cur_cat = CATEGORIES[1]
		for _, cat in ipairs(CATEGORIES) do
			if cat.id == active_id then
				cur_cat = cat
				break
			end
		end
		local mod_count = config.category_modified_count(s.prefs, cur_cat.id)

		local top_actions: { Node } = {}
		if mod_count > 0 then
			table.insert(
				top_actions,
				ui.button("Reset section", {
					icon = "revert",
					size = "sm",
					variant = "quiet",
					actions = { click = "pref_reset_cat=" .. cur_cat.id },
				})
			)
		end
		if cur_cat.id == "extensions" then
			table.insert(
				top_actions,
				ui.button("Reload", {
					icon = "refresh",
					size = "sm",
					variant = "quiet",
					actions = { click = "agy_env_reload" },
				})
			)
		end
		table.insert(
			top_actions,
			ui.button("", {
				icon = "x",
				size = "sm",
				variant = "quiet",
				title = "Close settings (Esc)",
				actions = { click = "close_overlay" },
			})
		)

		local head_block = with_props(
			ui.row({
				ui.col({
					with_props(
						ui.text(ui.span(cur_cat.num .. " · " .. cur_cat.label, "accent mono")),
						{ role = "agy.pf.eyebrow" }
					),
					with_props(ui.text(ui.span(cur_cat.label, "strong")), { role = "agy.pf.title" }),
					ui.text(ui.span(cur_cat.subtitle, "muted")),
				}),
				ui.row(top_actions),
			}),
			{ role = "agy.pf.head", justify = "between", align = "start" }
		)
		table.insert(right_children, head_block)

		for _, g in ipairs(groups_for_category(s, cur_cat.id, "")) do
			table.insert(right_children, g)
		end
	end

	local main_pane = with_props(ui.col(right_children), { key = "pf_main", role = "agy.pf.main" })

	local shell_children: { Node } = { sidebar, main_pane }
	local fly = render_flyover_menu(s)
	if fly then
		table.insert(shell_children, fly)
	end

	local shell = with_props(ui.row(shell_children), { key = "pf_shell", role = "agy.pf.shell" })

	return ui.node("overlay", {
		key = "active_overlay",
		anchor = "center",
		size = "full",
		modal = true,
		lightDismiss = true,
		role = "agy.pf.overlay",
		actions = { dismiss = "close_overlay", close = "close_overlay" },
	}, { shell })
end

return M
