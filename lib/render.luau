--!strict
-- Native-grade Tern Surface Protocol (TSP) renderer for Antigravity chat.

local commands = require("./commands")
local composer_edit = require("./composer_edit")
local model_ui = require("./model_ui")
local pricing = require("./pricing")
local sessions_ui = require("./sessions_ui")
local settings_ui = require("./settings_ui")
local state_mod = require("./state")
local util = require("./util")
local word_predict = require("./word_predict")

local M = {}

local ui = tern.ui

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

local function mode_tone(mode_id: string): string
	if mode_id == "auto" then
		return "warning"
	elseif mode_id == "accept-edits" then
		return "accent"
	elseif mode_id == "plan" then
		return "info"
	end
	return "muted"
end

local SHELL_LANG = if tern.platform == "windows" then "powershell" else "bash"

local function thought_glyph(level: string): string
	local v = string.lower(level)
	if v == "xhigh" or v == "extra" or v == "x-high" or v == "extra_high" or v == "max" then
		return "✦✦"
	elseif v == "high" then
		return "✦"
	elseif v == "medium" then
		return "◈"
	elseif v == "low" or v == "minimal" then
		return "◇"
	end
	return "◇"
end

-- ============================================================================
-- Transcript rendering (`main` region)
-- ============================================================================

local WELCOME_TIPS: { string } = {
	"Esc stops a turn · ⇧Tab cycles thinking · Alt+P switches models · @ attaches files",
	"Paste a screenshot with Ctrl+V — it lands in your prompt as [Image #1]",
	"/sessions resumes any Antigravity conversation, including ones started in the IDE",
	"Type / for Antigravity's own commands, your workspace skills and plugin commands",
	"Click the meter above the composer for a full context and cost breakdown",
	"/mode switches approval: ask every time, accept edits, or full access",
	"Hover a message for Copy and Rewind — rewinding branches a fresh session from there",
}

--- The Antigravity mark as an image blob (stored once per block, like OMP's builtin logo).
local function logo_blob(s: state_mod.ChatState, cx: BlockCx): string?
	if s.logo_blob == nil then
		local ok, id = pcall(function()
			return cx:blob(tern.fs.read("assets/antigravity.svg"), "image/svg+xml")
		end)
		s.logo_blob = if ok and type(id) == "string" then id else ""
	end
	return if s.logo_blob ~= "" then s.logo_blob else nil
end

local function render_welcome(s: state_mod.ChatState, cx: BlockCx): { Node }
	-- 1:1 OMP welcome card: lockup (logo + wordmark/version) and one tip; Tern centres it with the composer.
	local blob = logo_blob(s, cx)
	local logo: Node = if blob
		then ui.node("image", { key = "logo", blob = blob, alt = "Antigravity", w = 128, role = "omp.welcome.logo" })
		else icon_node("provider-google-antigravity", { key = "logo", role = "omp.welcome.logo" })
	local version = if s.agent_version ~= "" then ("v" .. s.agent_version) else "ACP"
	local lockup = ui.node("row", { key = "lockup", role = "omp.welcome.lockup", align = "center", gap = "md" }, {
		logo,
		ui.node("col", { key = "mark", role = "omp.welcome.mark" }, {
			ui.node("text", { key = "wordmark", role = "omp.welcome.wordmark", wrap = "none", spans = { ui.span("antigravity", "strong") } }),
			ui.node("text", { key = "version", role = "omp.welcome.version", wrap = "none", spans = { ui.span(version, "dim mono") } }),
		}),
	})

	local tip = WELCOME_TIPS[(s.pane % #WELCOME_TIPS) + 1]
	local tip_icon = "lightbulb"
	local tip_tone: string? = nil
	if s.phase == "starting" or s.phase == "initializing" or s.phase == "loading_session" then
		tip, tip_icon = s.phase_detail, "loader"
	elseif s.phase == "auth_required" then
		tip, tip_icon, tip_tone = "Antigravity needs Google sign-in before it can start — run /login", "lock", "warning"
	elseif s.phase == "error" or s.phase == "disconnected" then
		tip, tip_icon, tip_tone = s.phase_detail .. " — /reconnect to restart", "warn", "error"
	end
	local card_children: { Node } = {
		lockup,
		ui.node("row", { key = "tip", role = "omp.welcome.tip", align = "start", gap = "sm" }, {
			icon_node(tip_icon, { role = "omp.welcome.tip-icon", tone = tip_tone }),
			ui.node("text", { role = "omp.welcome.tip-text", wrap = "word", spans = { ui.span(tip, tip_tone) } }),
		}),
	}

	-- Recent sessions in this folder: one quiet line each under the tip (Settings › show recent sessions).
	if s.prefs.show_recent_on_welcome and #s.recent_sessions > 0 and s.phase == "ready" then
		local rows: { Node } = {}
		for idx = 1, math.min(5, #s.recent_sessions) do
			local sess = s.recent_sessions[idx]
			table.insert(
				rows,
				ui.node("row", {
					key = "r" .. tostring(idx),
					role = "agy.welcome.recent_row",
					align = "center",
					gap = "sm",
					title = "Resume " .. sess.session_id,
					actions = { click = "resume_recent=" .. tostring(idx) },
				}, {
					icon_node("history"),
					ui.node("text", {
						grow = 1,
						truncate = "end",
						wrap = "none",
						spans = { ui.span(if sess.title ~= "" then sess.title else sess.session_id) },
					}),
					ui.node("text", { wrap = "none", spans = { ui.span(util.format_timestamp(sess.updated_at), "dim mono") } }),
				})
			)
		end
		table.insert(card_children, ui.node("col", { key = "recent", role = "agy.welcome.recent" }, rows))
	end

	return {
		ui.node("spacer", { key = "o", size = "sm" }),
		ui.node("card", { key = "welcome", role = "omp.welcome", chatPart = "welcome" }, card_children),
		ui.node("spacer", { key = "p", size = "sm" }),
	}
end

local function render_user_turn(s: state_mod.ChatState, turn: state_mod.Turn): Node
	-- 1:1 OMP `omp.user`: hover tools (copy · rewind · time) above the prompt, long-press menu on the card.
	local tools: { Node } = {
		icon_node("copy", {
			key = "copy",
			role = "omp.user.tool",
			title = "Copy message",
			aria = "Copy message",
			actions = { click = "copy_turn=" .. turn.id },
		}),
		icon_node("rewind", {
			key = "rewind",
			role = "omp.user.tool",
			title = "Rewind the conversation to this message",
			aria = "Rewind",
			actions = { click = "rewind_turn=" .. turn.id },
		}),
	}
	if turn.source_tag then
		table.insert(tools, ui.node("text", { key = "srcdot", text = "·" }))
		table.insert(tools, ui.node("text", { key = "src", spans = { ui.span(turn.source_tag, "dim") } }))
	end
	if turn.wall_time then
		local clock = string.gsub(os.date("%I:%M %p", turn.wall_time), "^0", "")
		table.insert(tools, ui.node("text", { key = "dot", text = "·" }))
		table.insert(
			tools,
			ui.node("text", {
				key = "time",
				role = "omp.user.time",
				title = os.date("%Y-%m-%d %H:%M:%S", turn.wall_time),
				spans = { ui.span(clock, "dim mono") },
			})
		)
	end

	local body: { Node } = {
		ui.node("row", { key = "tools", role = "omp.user.tools", align = "center", gap = "xs" }, tools),
	}

	if turn.images and #turn.images > 0 then
		local img_nodes: { Node } = {}
		for _, img in ipairs(turn.images) do
			table.insert(
				img_nodes,
				ui.node("image", {
					key = "img" .. tostring(img.index),
					role = "agy.user.img",
					blob = img.blob_id,
					alt = "Image #" .. tostring(img.index),
				})
			)
		end
		table.insert(body, ui.node("row", { key = "imgs", role = "agy.user.imgs", wrap = true, gap = "sm" }, img_nodes))
	end

	if turn.attachments and #turn.attachments > 0 then
		local rows: { Node } = {}
		for idx, p in ipairs(turn.attachments) do
			table.insert(
				rows,
				ui.node("row", { key = "a" .. tostring(idx), role = "omp.tool.file" }, {
					icon_node("file"),
					ui.node("text", {
						lines = 1,
						shrink = 1,
						truncate = "middle",
						title = p,
						spans = { ui.path(p, s.cwd) },
					}),
				})
			)
		end
		table.insert(body, ui.node("col", { key = "files", role = "omp.user.attachments" }, rows))
	end

	local display_md = string.gsub(turn.text, "%[Image #(%d+)%]", "`Image #%1`")
	table.insert(body, with_props(ui.md(display_md, { cwd = s.cwd, run = false, icons = true }), { key = "text" }))

	return ui.node("card", {
		key = turn.id,
		role = "omp.user",
		tone = "user",
		chatPart = "prompt",
		actions = {
			hold = {
				{ id = "copy_turn=" .. turn.id, icon = "copy", label = "Copy message" },
				{ id = "edit_turn=" .. turn.id, icon = "edit", label = "Edit & resend", detail = "To composer" },
				{ id = "rewind_turn=" .. turn.id, icon = "rewind", label = "Rewind to here…", detail = "New session" },
			},
		},
	}, body)
end

--- OMP's "Thought for Ns" (whole seconds under a minute, then the long form).
local function thought_label(part: any): string
	if part.replayed or not part.ended_at then
		return "Thought"
	end
	local ms = part.ended_at - part.started_at
	if ms < 60000 then
		return string.format("Thought for %ds", math.max(1, math.floor(ms / 1000 + 0.5)))
	end
	return "Thought for " .. util.format_duration(ms)
end

local function latest_thinking_line(text: string): string?
	if text == "" then
		return nil
	end
	local lines = util.split_lines(text)
	for i = #lines, 1, -1 do
		local cleaned = util.trim(string.gsub(lines[i], "^[#>*%-%s`]+", ""))
		if cleaned ~= "" then
			return util.truncate(cleaned, 72)
		end
	end
	return nil
end

--- 1:1 OMP thinking section; `path` is the id of the parent column (the head is referenced by id).
local function render_thought_part(s: state_mod.ChatState, part: any, path: string): Node
	local children: { Node } = {}
	local props: { [string]: any } = {
		key = part.id,
		role = if part.live then "omp.thinking.live" else "omp.thinking",
		chatPart = "thought",
		live = part.live or nil,
		collapsible = true,
		collapsed = part.collapsed,
		actions = { toggle = "toggle_thought=" .. part.id },
	}
	if part.live then
		local head_items: { Node } = {
			ui.node("spinner", { style = "starburst", role = "omp.thinking.spin" }),
			ui.node("text", { spans = { ui.span("Thinking…", "muted") } }),
			ui.node("elapsed", { age = math.max(0, tern.now() - part.started_at), format = "short" }),
		}
		if part.collapsed and s.prefs.stream_thinking_preview then
			local snippet = latest_thinking_line(part.text)
			if snippet then
				table.insert(head_items, ui.node("text", { text = "·", spans = { ui.span("·", "dim") } }))
				table.insert(head_items, ui.node("text", {
					shrink = 1,
					lines = 1,
					truncate = "end",
					spans = { ui.span(snippet, "dim") },
				}))
			end
		end
		table.insert(children, ui.node("row", { key = "head", gap = "sm", align = "center" }, head_items))
		props.head = path .. "." .. part.id .. ".head"
	else
		props.head = { ui.span(thought_label(part), "muted") }
		if part.ended_at and not part.replayed then
			props.took = math.max(0, math.floor(part.ended_at - part.started_at + 0.5))
		end
	end
	if not part.collapsed then
		table.insert(
			children,
			with_props(ui.md(part.text, { run = false, icons = true }), { key = "body", stream = part.live or nil })
		)
	end
	return ui.node("section", props, children)
end

local TOOL_STATUS: { [string]: string } = {
	pending = "pending",
	in_progress = "running",
	completed = "done",
	failed = "error",
	cancelled = "cancelled",
}

local RUN_STATE: { [string]: { string } } = {
	pending = { "Pending", "muted" },
	in_progress = { "Running", "warning" },
	completed = { "Done", "success" },
	failed = { "Failed", "error" },
	cancelled = { "Cancelled", "muted" },
}

local function cap_text(s: state_mod.ChatState, text: string): string
	local max_chars = s.prefs.tool_output_cap or 6000
	if #text > max_chars then
		return util.utf8_prefix_bytes(text, max_chars) .. "\n… (output truncated)"
	end
	return text
end

--- The tool's text output: structured ACP text contents, else its rawOutput (memoized on the tool).
local function tool_output_text(tool: state_mod.ToolCallItem): string?
	if tool.cached_output_valid then
		return tool.cached_output_text
	end
	local result: string? = nil
	local chunks: { string } = {}
	for _, c in ipairs(tool.contents) do
		if c.kind == "text" and c.text and c.text ~= "" then
			table.insert(chunks, c.text)
		end
	end
	if #chunks > 0 then
		result = table.concat(chunks, "\n")
	elseif tool.raw_output ~= nil then
		local raw = if type(tool.raw_output) == "string" then tool.raw_output else util.safe_json(tool.raw_output, true)
		if raw ~= "" and raw ~= "{}" then
			result = raw
		end
	end
	tool.cached_output_text = result
	tool.cached_output_valid = true
	return result
end

local function tool_elapsed(tool: state_mod.ToolCallItem): number?
	if tool.replayed then
		return nil
	end
	return math.max(0, math.floor((tool.ended_at or tern.now()) - tool.started_at + 0.5))
end

--- OMP's run foot: state word and elapsed time under a command's output.
local function run_foot(tool: state_mod.ToolCallItem): Node
	local st = RUN_STATE[tool.status] or RUN_STATE.completed
	local items: { Node } = {
		ui.node("text", { key = "state", role = "omp.run.state", tone = st[2], text = st[1] }),
	}
	local ms = tool_elapsed(tool)
	if ms then
		local running = tool.status == "in_progress" or tool.status == "pending"
		table.insert(
			items,
			ui.node("elapsed", {
				key = "time",
				role = "omp.run.time",
				format = "short",
				age = ms,
				stopped = if running then nil else ms,
			})
		)
	end
	return ui.node("row", { key = "foot", role = "omp.run.foot", align = "center", gap = "sm" }, items)
end

local function file_href(path: string?): string?
	if not path or path == "" then
		return nil
	end
	return util.path_to_uri(path)
end

--- A native TSP `tool` node in OMP's shapes: run (command + output + foot), read, edit (diff), search, fetch, other.
local function render_tool_part(s: state_mod.ChatState, part: any): Node
	local tool: state_mod.ToolCallItem = part.tool
	local inp = if type(tool.raw_input) == "table" then tool.raw_input else {}
	local summary = if type(inp.toolSummary) == "string" and inp.toolSummary ~= "" then inp.toolSummary else nil
	local running = tool.status == "in_progress" or tool.status == "pending"
	local compact_density = s.prefs.tool_density == "compact"
	local out = tool_output_text(tool)
	local body: { Node } = {}
	local props: { [string]: any } = {
		key = tool.id,
		title = tool.name,
		target = if tool.target ~= "" then tool.target else nil,
		targetKind = "text",
		status = TOOL_STATUS[tool.status] or "done",
		frame = "inline",
		at = math.floor(tool.started_at),
		actions = { toggle = "toggle_tool=" .. tool.id },
	}
	local ms = tool_elapsed(tool)
	if ms then
		if running then
			props.age = ms
		else
			props.took = ms
		end
	end

	if tool.kind == "execute" or tool.name == "Run" then
		local cmd = inp.CommandLine or inp.command
		props.name = "bash"
		props.title = "Run"
		props.targetKind = "command"
		props.command = if type(cmd) == "string" and cmd ~= "" then cmd else nil
		props.intent = summary
		props.target = summary or (if type(cmd) == "string" then util.truncate(cmd, 76) else props.target)
		props.preview = if compact_density then "none" else "children"
		local run: { Node } = {}
		if type(cmd) == "string" and cmd ~= "" then
			table.insert(
				run,
				with_props(ui.code(cmd, SHELL_LANG), {
					key = "input",
					role = "omp.tool.bash.command",
					wrap = false,
					preview = { lines = 6 },
				})
			)
		end
		if out then
			table.insert(
				run,
				with_props(ui.ansi(cap_text(s, out)), {
					key = "output",
					role = "omp.tool.bash.output",
					follow = true,
					preview = { lines = 10 },
				})
			)
		end
		table.insert(run, run_foot(tool))
		table.insert(body, ui.node("col", { key = "run", role = "omp.run", gap = "none" }, run))
	elseif tool.kind == "read" or tool.name == "Read" then
		local path = inp.Path or inp.path or tool.locations[1]
		props.name = "read"
		props.title = "Read"
		props.targetKind = "path"
		props.href = file_href(if type(path) == "string" then path else nil)
		props.preview = "none"
		if out then
			local lang = if type(path) == "string" then util.lang_for_path(path) else "text"
			table.insert(body, with_props(ui.code(cap_text(s, out), lang), { key = "body" }))
		end
	elseif tool.kind == "edit" or tool.name == "Edit" or tool.name == "Write" then
		local path = inp.Path or inp.path or tool.locations[1]
		local added, removed = 0, 0
		for idx, c in ipairs(tool.contents) do
			if c.kind == "diff" then
				if c.cached_udiff == nil or c.cached_added == nil or c.cached_removed == nil then
					local a, d, udiff = util.compute_diff_summary(c.path, c.old_text, c.new_text)
					c.cached_added = a
					c.cached_removed = d
					c.cached_udiff = udiff
				end
				added += c.cached_added :: number
				removed += c.cached_removed :: number
				table.insert(
					body,
					with_props(ui.diff(c.cached_udiff :: string, c.path), {
						key = "d" .. tostring(idx),
						stream = running or nil,
					})
				)
			end
		end
		local change: { string } = {}
		if added > 0 then
			table.insert(change, "+" .. tostring(added))
		end
		if removed > 0 then
			table.insert(change, "−" .. tostring(removed))
		end
		props.name = "edit"
		props.title = if tool.name == "Write" then "Create" else "Edit"
		props.targetKind = "path"
		props.href = file_href(if type(path) == "string" then path else nil)
		props.meta = if #change > 0 then { table.concat(change, " ") } else nil
		props.frame = if compact_density then "inline" else "card"
		props.preview = if compact_density then "none" else nil
		if #body == 0 and out then
			table.insert(body, with_props(ui.md(cap_text(s, out), { cwd = s.cwd, run = false }), { key = "out" }))
		end
	else
		if tool.kind == "search" or tool.name == "Search" then
			props.name = "search"
			props.targetKind = "query"
		elseif tool.kind == "fetch" or tool.name == "Fetch" then
			props.name = "fetch"
			local url = inp.url or inp.Url
			props.href = if type(url) == "string" then url else nil
		elseif tool.name == "Subagent" then
			props.name = "task"
		else
			props.name = string.lower((string.gsub(tool.name, "[^%w_]", "_")))
			props.intent = summary
			-- Unknown tools show their arguments, memoized on the tool so streaming ticks stay O(1).
			if tool.cached_input_json == nil then
				local args: { [string]: any } = {}
				local any_arg = false
				for k, v in pairs(inp) do
					if k ~= "toolSummary" then
						args[k] = v
						any_arg = true
					end
				end
				tool.cached_input_json = if any_arg then util.safe_json(args, true) else ""
			end
			if tool.cached_input_json and tool.cached_input_json ~= "" then
				table.insert(
					body,
					with_props(ui.code(cap_text(s, tool.cached_input_json), "json"), { key = "args", preview = { lines = 6 } })
				)
			end
		end
		props.preview = if compact_density then "none" else "children"
		if out then
			local trimmed = util.trim(out)
			local is_json = (string.sub(trimmed, 1, 1) == "{" or string.sub(trimmed, 1, 1) == "[")
				and #trimmed <= 32768
				and pcall(tern.json.decode, trimmed)
			if is_json then
				table.insert(body, with_props(ui.code(cap_text(s, out), "json"), { key = "out", preview = { lines = 8 } }))
			else
				table.insert(body, with_props(ui.md(cap_text(s, out), { cwd = s.cwd, run = false, icons = true }), { key = "out" }))
			end
		end
	end

	for idx, c in ipairs(tool.contents) do
		if c.kind == "image" and c.blob_id then
			table.insert(body, ui.node("media", { key = "img" .. tostring(idx), blob = c.blob_id, max = { h = "20lines" } }))
		end
	end

	props.role = "omp.tool." .. props.name
	props.collapsible = #body > 0
	props.collapsed = if #body > 0 then tool.collapsed else nil
	if tool.status == "failed" then
		props.tone = "error"
	end
	return ui.node("tool", props, body)
end

local function format_omp_duration(ms: number): string
	if ms < 1000 then
		return string.format("%dms", math.floor(ms + 0.5))
	end
	local secs = ms / 1000
	if secs < 60 then
		return string.format("%.1fs", secs)
	end
	local mins = math.floor(secs / 60)
	local rem = math.floor(secs - mins * 60 + 0.5)
	if rem >= 60 then
		mins += 1
		rem = 0
	end
	return string.format("%dm%ds", mins, rem)
end

local function format_omp_tokens(n: number): string
	if n >= 1000000 then
		return string.format("%.1fM", n / 1000000)
	elseif n >= 10000 then
		return string.format("%dK", math.floor(n / 1000 + 0.5))
	elseif n >= 1000 then
		return string.format("%.1fK", n / 1000)
	end
	return tostring(math.floor(n + 0.5))
end

local function format_comma_int(n: number): string
	local out = tostring(math.floor(n + 0.5))
	while true do
		local next_s, count = string.gsub(out, "^(-?%d+)(%d%d%d)", "%1,%2")
		out = next_s
		if count == 0 then
			break
		end
	end
	return out
end

--- OMP's per-turn footer: `[copy] · 3m19s · 98K tok · $0.27 this turn`, with the detail in its title.
local function render_turn_usage(s: state_mod.ChatState, turn: state_mod.Turn): Node
	local items: { Node } = {
		icon_node("copy", {
			key = "copy",
			role = "omp.turn.copy",
			title = "Copy answer",
			aria = "Copy answer",
			actions = { click = "copy_turn=" .. turn.id },
		}),
	}
	local ended = turn.ended_at :: number
	local short_bits: { string } = {}
	local tip_bits: { string } = {}
	if s.prefs.show_durations and not turn.replayed and (ended - turn.started_at) >= 10 then
		local d = format_omp_duration(ended - turn.started_at)
		table.insert(short_bits, d)
		table.insert(tip_bits, d)
	end
	local t_in = turn.turn_input_tokens or 0
	local t_out = turn.turn_output_tokens or 0
	local t_total = t_in + t_out
	if t_total <= 0 and turn.usage_used and turn.usage_used > 0 then
		t_total = turn.usage_used
	end
	if t_total > 0 then
		table.insert(short_bits, format_omp_tokens(t_total) .. " tok")
		if t_in > 0 or t_out > 0 then
			table.insert(
				tip_bits,
				string.format("%s tokens (%s in · %s out)", format_comma_int(t_total), format_comma_int(t_in), format_comma_int(t_out))
			)
		else
			table.insert(tip_bits, format_comma_int(t_total) .. " tokens")
		end
	end
	local cost_str: string? = nil
	if s.prefs.show_equiv_cost and turn.turn_cost_usd and turn.turn_cost_usd > 0 then
		cost_str = if turn.turn_cost_usd < 0.005 then "<$0.01" else string.format("$%.2f", turn.turn_cost_usd)
		table.insert(short_bits, cost_str :: string)
		table.insert(tip_bits, (cost_str :: string) .. " equiv.")
	end
	if turn.stop_reason and turn.stop_reason ~= "end_turn" then
		table.insert(short_bits, turn.stop_reason)
		table.insert(tip_bits, turn.stop_reason)
	end
	local title: string? = nil
	if #short_bits > 0 then
		local line = table.concat(short_bits, " · ")
		if t_total > 0 or cost_str then
			line ..= " this turn"
		end
		table.insert(items, ui.node("text", { key = "dot", text = "·" }))
		table.insert(items, ui.node("text", { key = "text", text = line }))
		title = "This turn: " .. table.concat(tip_bits, " · ")
	end
	return ui.node("row", { key = "turn-usage", role = "omp.turn.usage", gap = "xs", align = "center", title = title }, items)
end

--- An assistant turn the way OMP lays it out: reply columns (prose + thinking) with tool calls as their own
--- transcript blocks between them, so Tern groups consecutive work under its native "Worked" fold.
local function render_assistant_turn(s: state_mod.ChatState, turn: state_mod.Turn, prompt_id: string?): { Node }
	state_mod.materialize_turn(turn)
	if turn.ended_at and turn._cached_nodes and turn._cached_rev == s.render_rev then
		return turn._cached_nodes
	end

	local out: { Node } = {}
	local col: { Node } = {}
	local col_n = 0
	local hold: { any } = {
		{ id = "copy_turn=" .. turn.id, icon = "copy", label = "Copy reply" },
	}
	if prompt_id then
		table.insert(hold, { id = "rewind_turn=" .. prompt_id, icon = "rewind", label = "Rewind to here…", detail = "New session" })
	end

	local function col_key(): string
		return turn.id .. "_" .. tostring(col_n + 1)
	end
	local function flush(is_final_col: boolean)
		if #col > 0 then
			col_n += 1
			table.insert(out, ui.node("col", {
				key = turn.id .. "_" .. tostring(col_n),
				role = "omp.assistant",
				chatPart = "reply",
				interrupted = (is_final_col and turn.stop_reason == "cancelled") or nil,
				actions = { hold = hold },
			}, col))
			col = {}
		end
	end

	local parts = turn.parts or {}
	local num_parts = #parts
	for idx, part in ipairs(parts) do
		if part.kind == "text" then
			if util.trim(part.text) ~= "" then
				local is_streaming_tail = (idx == num_parts) and (turn.ended_at == nil) and (not turn.replayed)
				local md = with_props(ui.md(part.text, { cwd = s.cwd, run = s.prefs.code_block_run, icons = true }), {
					key = part.id,
					stream = is_streaming_tail or nil,
				})
				table.insert(col, md)
			end
		elseif part.kind == "thought" then
			table.insert(col, render_thought_part(s, part, "main." .. col_key()))
		elseif part.kind == "tool" then
			flush(false)
			table.insert(out, render_tool_part(s, part))
		end
	end

	if turn.ended_at then
		table.insert(col, render_turn_usage(s, turn))
	end
	flush(true)

	if turn.ended_at then
		turn._cached_nodes = out
		turn._cached_rev = s.render_rev
	end
	return out
end

local function render_notice_turn(turn: state_mod.Turn): Node
	return with_props(
		ui.row({
			icon_node("info", { tone = "muted" }),
			ui.text(ui.span(turn.text, "muted")),
		}),
		{ key = turn.id, role = "omp.notice", chatPart = "notice", align = "center" }
	)
end

local function render_error_turn(turn: state_mod.Turn): Node
	local body: { Node } = {
		ui.text(ui.span(turn.text, "error")),
	}
	local btns: { Node } = {}
	if turn.retry_prompt and turn.retry_prompt ~= "" then
		table.insert(
			btns,
			ui.button("Retry", {
				icon = "refresh",
				size = "sm",
				variant = "primary",
				actions = { click = "retry_turn=" .. turn.id },
			})
		)
	end
	table.insert(
		btns,
		ui.button("ACP Log", {
			icon = "list",
			size = "sm",
			actions = { click = "open_overlay=log" },
		})
	)
	table.insert(body, ui.row(btns))
	return ui.card(ui.span("Error", "strong error"), body, {
		key = turn.id,
		icon = "warn",
		tone = "error",
		role = "omp.error",
		chatPart = "notice",
	})
end

local function render_plan_card(s: state_mod.ChatState): Node?
	if #s.plan == 0 then
		return nil
	end
	local done = 0
	local in_prog = 0
	local step_rows: { Node } = {}
	for idx, entry in ipairs(s.plan) do
		local st = entry.status
		if st == "completed" then
			done += 1
		elseif st == "in_progress" then
			in_prog += 1
		end
		local ico = if st == "completed" then "check" elseif st == "in_progress" then "play" else "clock"
		local tone = if st == "completed" then "success" elseif st == "in_progress" then "accent" else "muted"
		local style = if st == "completed" then "muted" elseif st == "in_progress" then "strong" else nil
		table.insert(
			step_rows,
			with_props(
				ui.row({
					icon_node(ico, { tone = tone }),
					ui.text(ui.span(entry.content, style)),
				}),
				{ key = "plan_" .. tostring(idx), align = "center", role = "agy.plan.row" }
			)
		)
	end

	local pct = math.floor((done / math.max(1, #s.plan)) * 100 + 0.5)
	local body: { Node } = {
		with_props(
			ui.node("meter", {
				key = "plan_meter",
				value = done / math.max(1, #s.plan),
				label = string.format("%d%%", pct),
				total = string.format("%d/%d", done, #s.plan),
			}),
			{ role = "agy.plan.meter" }
		),
		with_props(ui.col(step_rows), { role = "agy.plan.steps" }),
	}

	local footer_btns: { Node } = {
		ui.button("Dismiss", {
			icon = "x",
			size = "sm",
			variant = "quiet",
			actions = { click = "dismiss_plan" },
		}),
		ui.button("Copy Plan", {
			icon = "copy",
			size = "sm",
			variant = "quiet",
			actions = { click = "copy_plan" },
		}),
	}
	if done < #s.plan then
		table.insert(
			footer_btns,
			ui.button("Give Feedback", {
				icon = "pencil",
				size = "sm",
				variant = "default",
				actions = { click = "plan_feedback" },
			})
		)
		table.insert(
			footer_btns,
			ui.button("Approve & Proceed", {
				icon = "check",
				size = "sm",
				variant = "primary",
				actions = { click = "plan_approve" },
			})
		)
	end
	table.insert(
		body,
		with_props(ui.row(footer_btns), { role = "agy.plan.foot", justify = "end", align = "center" })
	)

	local meta_label = string.format("%d/%d done (%d%%)", done, #s.plan, pct)
	if in_prog > 0 and done < #s.plan then
		meta_label ..= " · in progress"
	end

	return ui.card(
		ui.span("Plan", "strong"),
		body,
		{
			key = "active_plan",
			icon = "list-checks",
			meta = ui.span(meta_label, "muted mono"),
			role = "agy.plan",
			collapsible = true,
			collapsed = s.plan_collapsed,
			actions = { toggle = "toggle_plan" },
		}
	)
end

-- ============================================================================
-- Composer dock (`dock` region)
-- ============================================================================

local function render_permission_card(s: state_mod.ChatState): Node?
	local perm = s.pending_permission
	if not perm then
		return nil
	end
	local body: { Node } = {}
	table.insert(
		body,
		ui.text({
			ui.span(perm.tool_name, "strong"),
			if perm.target ~= "" then ui.span("  " .. perm.target, "mono muted") else ui.span("", "muted"),
		})
	)

	if perm.diff_path and (perm.diff_old or perm.diff_new) then
		if perm.cached_udiff == nil then
			perm.cached_udiff = util.build_unified_diff(perm.diff_path, perm.diff_old, perm.diff_new)
		end
		table.insert(body, ui.diff(perm.cached_udiff :: string, perm.diff_path))
	elseif type(perm.raw_input) == "table" then
		local cmd = perm.raw_input.CommandLine or perm.raw_input.command
		if type(cmd) == "string" and cmd ~= "" then
			table.insert(body, ui.code(cmd, SHELL_LANG))
		else
			if perm.cached_input_json == nil then
				local j = util.safe_json(perm.raw_input, true)
				if #j > 1200 then
					j = util.utf8_prefix_bytes(j, 1200) .. "\n…"
				end
				perm.cached_input_json = j
			end
			table.insert(body, ui.code(perm.cached_input_json :: string, "json"))
		end
	end

	local btns: { Node } = {}
	for idx, opt in ipairs(perm.options) do
		local is_reject = opt.kind == "reject_once"
			or opt.kind == "reject_always"
			or string.find(string.lower(opt.name), "reject", 1, true) ~= nil
			or string.find(string.lower(opt.name), "deny", 1, true) ~= nil
		local is_allow_once = opt.kind == "allow_once" or idx == 1
		local variant: ButtonVariant = if is_reject then "danger" elseif is_allow_once then "primary" else "default"
		table.insert(
			btns,
			ui.button(opt.name, {
				size = "sm",
				variant = variant,
				keys = { tostring(idx) },
				title = opt.description,
				actions = { click = "perm_choose=" .. tostring(idx) },
			})
		)
	end
	table.insert(
		btns,
		ui.button("Cancel", {
			size = "sm",
			variant = "quiet",
			keys = { "Esc" },
			actions = { click = "perm_cancel" },
		})
	)
	table.insert(body, with_props(ui.row(btns), { role = "agy.perm.actions", wrap = true }))

	local queue_meta: Span? = if #s.pending_permissions > 1
		then ui.span(string.format("1 of %d pending", #s.pending_permissions), "muted mono")
		else nil

	return ui.card(ui.span("Approval needed", "strong"), body, {
		key = "perm_card",
		icon = "shield",
		meta = queue_meta,
		tone = "warning",
		role = "omp.overlay.permission",
	})
end

local function render_autocomplete_popup(s: state_mod.ChatState): Node?
	if s.overlay ~= "none" or s.ac_mode == "none" then
		return nil
	end

	if s.ac_mode == "slash" then
		local matches = commands.match_slash(s, s.ac_query, 10)
		if #matches == 0 then
			return nil
		end
		local items: { Item } = {}
		for idx, m in ipairs(matches) do
			local badge = if m.group == "plugin" then "tern" elseif m.group == "core" then "agy" else "skill"
			table.insert(items, {
				id = "i" .. tostring(idx),
				label = ui.span("/" .. m.name .. (if m.usage then (" " .. m.usage) else ""), "mono strong"),
				detail = ui.span(m.description, "muted"),
				value = ui.span(badge, "muted"),
				icon = if m.group == "skill" then "layers" else "terminal",
			} :: any)
		end
		local sel = math.clamp(s.ac_index, 1, #matches)
		local lst = with_props(ui.list(items), {
			key = "ac_slash_list",
			select = "single",
			selected = "i" .. tostring(sel),
			max = { lines = 8 },
			actions = {
				select = "ac_select",
				activate = "ac_accept",
			},
		})
		return ui.card(ui.span("Commands", "muted"), { lst }, {
			key = "ac_popup",
			meta = ui.span("Tab / Enter to select · Esc to close", "muted"),
			role = "agy.ac.popup",
		})
	elseif s.ac_mode == "file" then
		local matches = commands.match_files(s, s.ac_query, 10)
		if #matches == 0 then
			return nil
		end
		local items: { Item } = {}
		for idx, rel in ipairs(matches) do
			table.insert(items, {
				id = "i" .. tostring(idx),
				label = ui.span(rel, "mono"),
				icon = "file",
			} :: any)
		end
		local sel = math.clamp(s.ac_index, 1, #matches)
		local lst = with_props(ui.list(items), {
			key = "ac_file_list",
			select = "single",
			selected = "i" .. tostring(sel),
			max = { lines = 8 },
			actions = {
				select = "ac_select",
				activate = "ac_accept",
			},
		})
		return ui.card(ui.span("Attach workspace file", "muted"), { lst }, {
			key = "ac_popup",
			meta = ui.span("Tab / Enter to attach · Esc to close", "muted"),
			role = "agy.ac.popup",
		})
	end

	return nil
end

--- What the agent is doing right now, in OMP's working-row words (the running tool's intent first).
local function working_label(s: state_mod.ChatState): string
	if s.pending_permission then
		return "Waiting for your approval"
	elseif s.phase == "loading_session" then
		return "Loading session"
	end
	local turn = s.active_assistant_turn
	local parts = if turn then turn.parts else nil
	if parts then
		for i = #parts, 1, -1 do
			local part = parts[i]
			if part.kind == "tool" then
				local tool = part.tool
				if tool.status == "in_progress" or tool.status == "pending" then
					return if tool.target ~= "" then tool.target else tool.name
				end
				break
			elseif part.kind == "thought" then
				if part.live then
					return "Thinking"
				end
				break
			elseif part.kind == "text" then
				return "Writing"
			end
		end
	end
	return "Working"
end

--- Milliseconds since the prompt that started the running turn.
local function working_age(s: state_mod.ChatState): number
	for i = #s.turns, 1, -1 do
		local turn = s.turns[i]
		if turn.role == "user" then
			return math.max(0, tern.now() - turn.started_at)
		end
	end
	return 0
end

local function render_working_bar(s: state_mod.ChatState): Node?
	if s.phase ~= "working" and s.phase ~= "loading_session" then
		return nil
	end
	-- 1:1 OMP `omp.hud.activity` › `omp.working`: starburst, elapsed, shimmering label, Stop on the right.
	local working = ui.node("row", { key = "working", role = "omp.working", align = "center", gap = "sm" }, {
		ui.node("spinner", { key = "spinner", style = "starburst", tone = "accent" }),
		ui.node("elapsed", { key = "elapsed", age = working_age(s), format = "short" }),
		ui.node("text", { key = "sep", role = "omp.working.sep", text = "·" }),
		ui.node("shimmer", {
			key = "label",
			role = "omp.working.label",
			mode = "classic",
			palette = { low = "dim", mid = "accent", high = "accent" },
			spans = { ui.span(working_label(s), "accent") },
		}),
		ui.node("row", { key = "fill", grow = 1 }),
		ui.node("row", {
			key = "stop",
			role = "omp.working.stop",
			align = "center",
			gap = "xs",
			title = "Stop  esc",
			actions = { click = "cancel_turn" },
		}, {
			ui.node("kbd", { keys = { "escape" } }),
			ui.node("text", { text = "Stop" }),
		}),
	})
	return ui.node("row", { key = "activity", role = "omp.hud.activity", chatPart = "working", align = "center", gap = "sm" }, {
		ui.node("col", { key = "status", role = "omp.hud.status" }, { working }),
	})
end

local function render_queue_strip(s: state_mod.ChatState): Node?
	if #s.queued_prompts == 0 then
		return nil
	end
	local rows: { Node } = {}
	for idx, q in ipairs(s.queued_prompts) do
		table.insert(
			rows,
			with_props(
				ui.row({
					ui.row({
						icon_node("corner-down-right", { tone = "accent" }),
						ui.badge("Queued", "accent"),
						ui.text(ui.span(util.truncate(q.text, 64), "muted")),
					}),
					ui.row({
						ui.button("", {
							icon = "pencil",
							size = "sm",
							variant = "quiet",
							title = "Edit queued prompt in composer",
							actions = { click = "edit_queued=" .. tostring(idx) },
						}),
						ui.button("", {
							icon = "x",
							size = "sm",
							variant = "quiet",
							title = "Remove queued prompt",
							actions = { click = "dequeue=" .. tostring(idx) },
						}),
					}),
				}),
				{ key = "q_" .. q.id, role = "omp.queue.item", justify = "between", align = "center" }
			)
		)
	end
	return with_props(ui.col(rows), { key = "queue_strip", role = "omp.queue", chatPart = "queue" })
end

--- OMP's effort glyph levels; Antigravity's "Extra" maps onto OMP's xhigh.
local function effort_level(value: string): string
	local v = string.lower(value)
	if v == "extra" or v == "x-high" or v == "extra_high" then
		return "xhigh"
	end
	return v
end

--- OMP's context meter: bar above the composer, compaction mark, warn/bad thresholds, multi-line title.
local function render_context_meter(s: state_mod.ChatState): Node
	local mopt = state_mod.get_config_option(s, "model")
	local model_id = if mopt then mopt.currentValue else nil
	local ctx_size = model_ui.context_for_model(s, model_id)
	local ctx_used = math.max(0, s.usage_used)
	local frac = math.clamp(ctx_used / ctx_size, 0, 1)
	local pct = math.min(100, math.floor(frac * 100 + 0.5))
	local compact_frac = if s.prefs.auto_compact_tokens > 0
		then math.clamp(s.prefs.auto_compact_tokens / ctx_size, 0.10, 0.90)
		else 0.90
	local compact_pct = math.floor(compact_frac * 100 + 0.5)
	local warn_frac = math.min((s.prefs.context_warn_pct or 75) / 100, compact_frac)
	return ui.node("meter", {
		key = "context",
		role = "omp.composer.context",
		style = "bar",
		value = frac,
		label = string.format("%d%%", pct),
		total = util.format_tokens(ctx_size),
		thresholds = { warn = warn_frac, bad = compact_frac },
		marks = {
			{ at = compact_frac, icon = "context.compaction", title = string.format("Auto-compact at %d%%", compact_pct) },
		},
		title = string.format(
			"Context %d%% used\n%s of %s tokens\nAuto-compact at %d%%",
			pct,
			util.format_tokens(ctx_used),
			util.format_tokens(ctx_size),
			compact_pct
		),
		actions = { click = "open_overlay=context" },
	})
end

--- Ghost completion at the caret: top /command, @file, or OMP's next-word prediction.
local function composer_ghost(s: state_mod.ChatState): string?
	if s.input_cursor ~= #s.input_text or s.input_text == "" or s.input_anchor ~= nil then
		return nil
	end
	if s.ac_mode == "slash" then
		local top = commands.match_slash(s, s.ac_query, 1)[1]
		if top then
			local full = "/" .. top.name
			if #full > #s.input_text and string.lower(string.sub(full, 1, #s.input_text)) == string.lower(s.input_text) then
				return string.sub(full, #s.input_text + 1)
			end
		end
		return nil
	elseif s.ac_mode == "file" then
		local top = if s.ac_query ~= "" then commands.match_files(s, s.ac_query, 1)[1] else nil
		if top and #top > #s.ac_query and string.lower(string.sub(top, 1, #s.ac_query)) == string.lower(s.ac_query) then
			return string.sub(top, #s.ac_query + 1)
		end
		return nil
	end
	return (word_predict.predict(s))
end

local function render_composer_chips(s: state_mod.ChatState): Node?
	if #s.images == 0 and #s.attachments == 0 then
		return nil
	end
	local chips: { Node } = {}
	for _, img in ipairs(s.images) do
		local kb = math.max(1, math.floor(img.size_bytes / 1024 + 0.5))
		table.insert(
			chips,
			ui.node("row", {
				key = "img" .. tostring(img.index),
				role = "omp.composer.chip",
				align = "center",
				gap = "xs",
				title = string.format("%s (%d KB) — click to remove", img.label, kb),
				actions = { click = "unattach_image=" .. tostring(img.index) },
			}, {
				icon_node("image"),
				ui.node("text", { wrap = "none", text = "Image #" .. tostring(img.index) }),
			})
		)
	end
	for idx, p in ipairs(s.attachments) do
		table.insert(
			chips,
			ui.node("row", {
				key = "att" .. tostring(idx),
				role = "omp.composer.chip",
				align = "center",
				gap = "xs",
				title = p .. " — click to remove",
				actions = { click = "unattach=" .. tostring(idx) },
			}, {
				icon_node("file"),
				ui.node("text", { wrap = "none", truncate = "middle", text = util.display_path(p, s.cwd) }),
			})
		)
	end
	return ui.node("row", { key = "chips", role = "omp.composer.chips", composerPart = "attachments", gap = "sm", wrap = true }, chips)
end

--- 1:1 OMP composer bar: model ▾ · effort · mode · rate · extras · usage · send / Stop.
local function render_composer_bar(s: state_mod.ChatState): Node
	local model_label = state_mod.current_option_label(s, "model", "Model")
	local items: { Node } = {
		ui.node("row", {
			key = "model",
			role = "omp.composer.model",
			align = "center",
			gap = "xs",
			title = "Switch model  Alt+P",
			actions = { click = "open_overlay=switch" },
		}, {
			icon_node("model", { key = "icon" }),
			ui.node("text", { key = "name", wrap = "none", spans = { ui.span(model_label) } }),
			icon_node("chev", { key = "chev" }),
		}),
	}

	local thought_opt = state_mod.get_config_option(s, "thought_level")
	if thought_opt and thought_opt.currentValue ~= "" then
		local tlabel = state_mod.current_option_label(s, "thought_level", thought_opt.currentValue)
		table.insert(
			items,
			ui.node("row", {
				key = "effort",
				role = "omp.composer.effort",
				align = "center",
				gap = "xs",
				title = "Thinking effort  ⇧⇥",
				actions = { click = "cycle_thought" },
			}, {
				ui.node("effort", { key = "glyph", level = effort_level(thought_opt.currentValue) }),
				ui.node("text", { key = "level", wrap = "none", text = string.lower(tlabel) }),
			})
		)
	end

	-- Approval mode: OMP's mode pill (native `omp.composer.mode` styling), warning-toned when unguarded.
	table.insert(
		items,
		ui.node("row", {
			key = "mode",
			role = "omp.composer.mode",
			align = "center",
			gap = "xs",
			tone = if s.prefs.skip_permissions then "warning" else mode_tone(s.current_mode_id),
			title = "Approval mode — click to choose (/mode)",
			actions = { click = "open_overlay=mode" },
		}, {
			icon_node("shield"),
			ui.node("text", { wrap = "none", text = state_mod.current_mode_label(s) }),
		})
	)

	if s.prefs.show_gen_rate and s.last_tok_per_sec and s.last_tok_per_sec > 0 then
		table.insert(
			items,
			ui.node("rate", {
				key = "rate",
				role = "omp.composer.rate",
				title = "Generation rate",
				unit = "tok/s",
				value = s.last_tok_per_sec,
			})
		)
	end

	-- Extras: OMP's transparent status strip for quiet facts (prompt-cache hit rate here).
	local facts: { Node } = {}
	if s.session_cached_tokens > 0 then
		-- Input tokens here exclude the cached ones, so the prompt total is their sum.
		local hit = math.floor(s.session_cached_tokens / (s.session_input_tokens + s.session_cached_tokens) * 100 + 0.5)
		table.insert(
			facts,
			ui.node("seg", { key = "cache", role = "omp.composer.fact", priority = 0, text = string.format("cache %d%%", hit) })
		)
	end
	table.insert(items, ui.node("status", { key = "extras", role = "omp.composer.extras", grow = 1, transparent = true }, facts))

	-- Usage: estimated equivalent API cost (covered by the active Antigravity Google subscription).
	if s.prefs.show_equiv_cost then
		local text = "$" .. pricing.format_cost(s.session_cost_usd)
		local tier_note = if s.tier_name and s.tier_name ~= ""
			then ("covered by " .. s.tier_name)
			else "covered by your Google subscription"
		table.insert(
			items,
			ui.node("text", {
				key = "usage",
				role = "omp.composer.usage",
				wrap = "none",
				text = text,
				title = "Session cost " .. text .. "  (equivalent API price; " .. tier_note .. ")",
				actions = { click = "open_overlay=context" },
			})
		)
	end

	if s.phase == "working" and util.trim(s.input_text) == "" then
		table.insert(
			items,
			ui.node("text", {
				key = "stop",
				role = "omp.composer.stop",
				tone = "error",
				text = "Stop",
				title = "Stop  esc",
				actions = { click = "cancel_turn" },
			})
		)
	else
		local ctrl = s.prefs.submit_key == "ctrl_enter"
		local queue_verb = if s.phase == "working" and s.prefs.queue_while_busy then "Queue  " else "Send  "
		table.insert(
			items,
			ui.node("kbd", {
				key = "send",
				role = "omp.composer.send",
				keys = if ctrl then { "ctrl", "enter" } else { "enter" },
				title = queue_verb .. (if ctrl then "⌃⏎" else "⏎"),
				actions = { click = "submit_composer" },
			})
		)
	end

	return ui.node("row", { key = "bar", role = "omp.composer.bar", composerPart = "bar", responsive = true, align = "center", gap = "sm" }, items)
end

local function render_connection_banner(s: state_mod.ChatState): Node?
	if #s.turns == 0 then
		return nil
	end
	if s.phase ~= "disconnected" and s.phase ~= "error" and s.phase ~= "auth_required" then
		return nil
	end
	local is_auth = s.phase == "auth_required"
	local msg = if is_auth
		then "Antigravity needs Google sign-in before continuing"
		elseif s.phase_detail ~= "" then s.phase_detail
		else "Disconnected from Antigravity"
	local btns: { Node } = {}
	if is_auth then
		table.insert(btns, ui.button("Sign in", {
			icon = "lock",
			size = "sm",
			variant = "primary",
			actions = { click = "open_overlay=auth" },
		}))
	else
		table.insert(btns, ui.button("Reconnect", {
			icon = "refresh",
			size = "sm",
			variant = "primary",
			actions = { click = "reconnect" },
		}))
	end
	table.insert(btns, ui.button("ACP Log", {
		icon = "list",
		size = "sm",
		variant = "quiet",
		actions = { click = "open_overlay=log" },
	}))
	return ui.node("row", {
		key = "conn_banner",
		role = "agy.dock.banner",
		tone = if is_auth then "warning" else "error",
		align = "center",
		justify = "between",
		gap = "sm",
	}, {
		ui.node("row", { align = "center", gap = "sm", shrink = 1 }, {
			icon_node(if is_auth then "lock" else "warn", { tone = if is_auth then "warning" else "error" }),
			ui.node("text", {
				shrink = 1,
				lines = 1,
				truncate = "end",
				spans = { ui.span(msg, if is_auth then "warning" else "error") },
			}),
		}),
		ui.node("row", { align = "center", gap = "xs" }, btns),
	})
end

local function render_dock(s: state_mod.ChatState): Node
	local dock_children: { Node } = {}

	local banner = render_connection_banner(s)
	if banner then
		table.insert(dock_children, banner)
	end

	local perm = render_permission_card(s)
	if perm then
		table.insert(dock_children, perm)
	end

	local ac = render_autocomplete_popup(s)
	if ac then
		table.insert(dock_children, ac)
	end

	local working = render_working_bar(s)
	if working then
		table.insert(dock_children, working)
	end

	local qstrip = render_queue_strip(s)
	if qstrip then
		table.insert(dock_children, qstrip)
	end

	-- OMP editor: context meter → attachment chips → editor line → bar.
	local editor_inner: { Node } = {}
	if s.prefs.show_status_strip and s.prefs.show_context_meter then
		table.insert(editor_inner, render_context_meter(s))
	end
	local chips = render_composer_chips(s)
	if chips then
		table.insert(editor_inner, chips)
	end

	local placeholder = if s.phase == "auth_required"
		then "Sign in first (/login)…"
		elseif s.phase == "error" or s.phase == "disconnected" then "Disconnected — /reconnect to restart…"
		elseif s.phase == "working" then (if s.prefs.queue_while_busy then "Queue a follow-up…" else "Antigravity is working…")
		else "What are we building?"
	local editor_props: { [string]: any } = {
		key = "input",
		text = s.input_text,
		cursor = composer_edit.byte_to_utf16(s.input_text, s.input_cursor),
		ghost = composer_ghost(s),
		decor = composer_edit.build_decorations(s.input_text, s.images),
		placeholder = placeholder,
		sendable = s.phase == "ready" or (s.phase == "working" and s.prefs.queue_while_busy),
		maxLines = 12,
		markdown = true,
	}
	if s.input_anchor ~= nil and s.input_anchor ~= s.input_cursor then
		editor_props.anchor = composer_edit.byte_to_utf16(s.input_text, s.input_anchor)
	end
	table.insert(
		editor_inner,
		ui.node("row", { key = "line", role = "omp.composer.line", align = "start", gap = "sm" }, {
			ui.node("editor", editor_props),
		})
	)
	table.insert(editor_inner, render_composer_bar(s))

	local shape_role = "omp.editor"
	if s.prefs.composer_shape == "docked" then
		shape_role = "omp.editor agy.editor.docked"
	elseif s.prefs.composer_shape == "minimal" then
		shape_role = "omp.editor agy.editor.minimal"
	end
	-- OMP wraps the editor in a role-less column: Tern's fresh layout centres it and draws the horizon from it.
	table.insert(
		dock_children,
		ui.node("col", { key = "composer" }, {
			ui.node("col", {
				key = "editor",
				role = shape_role,
				composerPart = "composer",
				foldUnfocused = true,
				folded = (s.overlay ~= "none") or nil,
				tone = if s.phase == "working" then "pending" else nil,
			}, editor_inner),
		})
	)

	return ui.node("col", {}, dock_children)
end

-- ============================================================================
-- Modal Overlays (`layer` region)
-- ============================================================================

local function overlay_frame(
	title: string,
	icon: string,
	meta: string?,
	body: { Node },
	foot_nodes: { Node }?,
	size: string?
): Node
	local children: { Node } = {}
	local close_btn = ui.button("", {
		key = "ov_close",
		icon = "x",
		size = "sm",
		variant = "quiet",
		title = "Close (Esc)",
		actions = { click = "close_overlay" },
	})
	table.insert(children, close_btn)
	for _, n in ipairs(body) do
		table.insert(children, n)
	end
	local foot_id: string? = nil
	if foot_nodes and #foot_nodes > 0 then
		foot_id = "layer.active_overlay.ov_foot"
		table.insert(children, with_props(ui.row(foot_nodes), { key = "ov_foot", justify = "end", align = "center" }))
	end

	local props: { [string]: any } = {
		key = "active_overlay",
		head = title,
		icon = icon,
		["end"] = "layer.active_overlay.ov_close",
		anchor = "center",
		size = size or "md",
		modal = true,
		lightDismiss = true,
		actions = { dismiss = "close_overlay", close = "close_overlay" },
	}
	if meta and meta ~= "" then
		props.meta = meta
	end
	if foot_id then
		props.foot = foot_id
	end
	return ui.node("overlay", props, children)
end

local function render_thought_overlay(s: state_mod.ChatState): Node
	local opt = state_mod.get_config_option(s, "thought_level")
	local body: { Node } = {}
	if not opt or #opt.options == 0 then
		table.insert(body, ui.text(ui.span("Current model does not expose thinking levels.", "muted")))
		return overlay_frame("Thinking Level", "brain", nil, body)
	end

	local items: { Item } = {}
	for idx, ch in ipairs(opt.options) do
		local is_cur = ch.value == opt.currentValue
		table.insert(items, {
			id = "i" .. tostring(idx),
			label = ui.span(thought_glyph(ch.value) .. "  " .. ch.name, if is_cur then "strong accent" else nil),
			detail = ui.span(ch.description or ch.value, "muted"),
			value = if is_cur then ui.span("active", "accent") else nil,
			icon = if is_cur then "check" else "brain",
		} :: any)
	end

	local sel = math.clamp(s.overlay_index, 1, #items)
	table.insert(
		body,
		with_props(ui.list(items), {
			key = "ov_list",
			select = "single",
			selected = "i" .. tostring(sel),
			max = { lines = 8 },
			actions = { select = "ov_select", activate = "ov_activate" },
		})
	)

	return overlay_frame("Thinking Level", "brain", state_mod.current_option_label(s, "model", ""), body)
end

local function render_mode_overlay(s: state_mod.ChatState): Node
	local opt = state_mod.get_config_option(s, "mode")
	local body: { Node } = {}
	local items: { Item } = {}

	if opt and #opt.options > 0 then
		for idx, ch in ipairs(opt.options) do
			local is_cur = (not s.prefs.skip_permissions) and (ch.value == opt.currentValue)
			local desc = ch.description or ch.value
			if ch.value == "auto" then
				desc = "Approve edits & safe commands; still asks before irreversible actions (e.g. rm -rf)."
			end
			table.insert(items, {
				id = "i" .. tostring(idx),
				label = ui.span(ch.name, if is_cur then "strong accent" else nil),
				detail = ui.span(desc, "muted"),
				value = if is_cur then ui.span("active", "accent") else nil,
				icon = if is_cur then "check" else "shield",
			} :: any)
		end
	else
		for idx, m in ipairs(s.modes) do
			local is_cur = (not s.prefs.skip_permissions) and (m.id == s.current_mode_id)
			table.insert(items, {
				id = "i" .. tostring(idx),
				label = ui.span(m.name, if is_cur then "strong accent" else nil),
				detail = ui.span(m.description or m.id, "muted"),
				value = if is_cur then ui.span("active", "accent") else nil,
				icon = if is_cur then "check" else "shield",
			} :: any)
		end
	end

	-- Unified Full Access (Bypass Prompts) option right inside Approval Modes!
	local is_full = s.prefs.skip_permissions == true
	table.insert(items, {
		id = "i" .. tostring(#items + 1),
		label = ui.span("Full Access (Bypass Prompts)", if is_full then "strong warning" else "warning"),
		detail = ui.span("--dangerously-skip-permissions · No prompt before destructive commands (e.g. rm -rf)", "muted"),
		value = if is_full then ui.span("active", "warning") else nil,
		icon = if is_full then "check" else "warn",
		tone = "warning",
	} :: any)

	if #items == 0 then
		table.insert(body, ui.text(ui.span("No approval modes available.", "muted")))
	else
		local sel = math.clamp(s.overlay_index, 1, #items)
		table.insert(
			body,
			with_props(ui.list(items), {
				key = "ov_list",
				select = "single",
				selected = "i" .. tostring(sel),
				max = { lines = 8 },
				actions = { select = "ov_select", activate = "ov_activate" },
			})
		)
	end

	return overlay_frame("Approval Mode", "shield", "Choose how Antigravity asks for tool approval (/mode)", body, nil, "lg")
end

local function render_skills_overlay(s: state_mod.ChatState): Node
	local body: { Node } = {
		ui.node("editor", {
			key = "ov_filter",
			text = s.overlay_filter,
			cursor = composer_edit.byte_to_utf16(s.overlay_filter, s.overlay_filter_cursor),
			placeholder = "Search installed skills…",
			maxLines = 1,
		}),
	}

	local skills = commands.match_skills(s, s.overlay_filter)
	if #skills == 0 then
		table.insert(body, ui.text(ui.span("No matching skills.", "muted")))
	else
		local items: { Item } = {}
		for idx, sk in ipairs(skills) do
			table.insert(items, {
				id = "i" .. tostring(idx),
				label = ui.span("/" .. sk.name, "mono strong"),
				detail = ui.span(util.truncate(sk.description or "", 72), "muted"),
				icon = "layers",
			} :: any)
		end
		local sel = math.clamp(s.overlay_index, 1, #items)
		table.insert(
			body,
			with_props(ui.list(items), {
				key = "ov_list",
				select = "single",
				selected = "i" .. tostring(sel),
				max = { lines = 12 },
				actions = { select = "ov_select", activate = "ov_activate" },
			})
		)
	end

	return overlay_frame("Antigravity Skills", "layers", string.format("%d skills", #skills), body, {
		ui.text(ui.span("Enter inserts /<skill> into the composer", "muted")),
	}, "lg")
end

local function render_add_dir_overlay(s: state_mod.ChatState): Node
	local body: { Node } = {
		ui.text(ui.span("Primary workspace: " .. util.display_path(s.cwd, nil), "muted mono")),
		ui.node("editor", {
			key = "ov_filter",
			text = s.overlay_filter,
			cursor = composer_edit.byte_to_utf16(s.overlay_filter, s.overlay_filter_cursor),
			placeholder = "Type an absolute folder path and press Enter to add…",
			maxLines = 1,
		}),
	}

	if #s.extra_dirs == 0 then
		table.insert(body, ui.text(ui.span("No additional directories configured.", "muted")))
	else
		for idx, dir in ipairs(s.extra_dirs) do
			table.insert(
				body,
				with_props(
					ui.row({
						icon_node("folder", { tone = "accent" }),
						ui.text(ui.span(dir, "mono")),
						ui.button("Remove", {
							icon = "x",
							size = "sm",
							variant = "quiet",
							actions = { click = "remove_extra_dir=" .. tostring(idx) },
						}),
					}),
					{ key = "edir_" .. tostring(idx), justify = "between", align = "center" }
				)
			)
		end
	end

	return overlay_frame("Workspace Directories", "folder", "Changes reconnect agy with --add-dir", body, {
		ui.button("Add Path", {
			icon = "plus",
			size = "sm",
			variant = "primary",
			actions = { click = "ov_activate" },
		}),
	})
end

local function render_auth_overlay(s: state_mod.ChatState): Node
	local body: { Node } = {
		ui.text(ui.span("Choose an Antigravity authentication method:", "muted")),
	}
	local items: { Item } = {}
	for idx, m in ipairs(s.auth_methods) do
		table.insert(items, {
			id = "i" .. tostring(idx),
			label = ui.span(m.name, "strong"),
			detail = ui.span(m.description or m.id, "muted"),
			value = ui.span(m.id, "muted mono"),
			icon = "key",
		} :: any)
	end
	if #items > 0 then
		local sel = math.clamp(s.overlay_index, 1, #items)
		table.insert(
			body,
			with_props(ui.list(items), {
				key = "ov_list",
				select = "single",
				selected = "i" .. tostring(sel),
				max = { lines = 6 },
				actions = { select = "ov_select", activate = "ov_activate" },
			})
		)
	end
	table.insert(
		body,
		ui.text(
			ui.span(
				"If browser sign-in is needed, you can also run `agy acp --login` in any Tern shell pane and then click Reconnect.",
				"muted"
			)
		)
	)
	return overlay_frame("Sign in to Antigravity", "lock", nil, body, {
		ui.button("Reconnect", {
			icon = "refresh",
			size = "sm",
			actions = { click = "reconnect" },
		}),
	})
end

local function render_log_overlay(s: state_mod.ChatState): Node
	local body: { Node } = {
		ui.node("editor", {
			key = "ov_filter",
			text = s.overlay_filter,
			cursor = composer_edit.byte_to_utf16(s.overlay_filter, s.overlay_filter_cursor),
			placeholder = "Filter ACP traffic (method, direction, text)…",
			maxLines = 1,
		}),
	}

	local entries = state_mod.filtered_traffic(s)
	if #entries == 0 then
		table.insert(body, ui.text(ui.span("No ACP traffic captured yet.", "muted")))
	else
		local items: { Item } = {}
		local matched_seq_idx: number? = nil
		for idx, e in ipairs(entries) do
			if s.log_selected ~= nil and e.seq == s.log_selected then
				matched_seq_idx = idx
			end
			local arrow = if e.dir == "out" then "→" elseif e.dir == "in" then "←" elseif e.dir == "err" then "!" else "•"
			local tone = if e.dir == "err" then "error" elseif e.dir == "out" then "accent" else nil
			table.insert(items, {
				id = "i" .. tostring(idx),
				label = ui.span(arrow .. " " .. e.method, "mono" .. (if e.dir == "err" then " error" else "")),
				detail = ui.span(util.truncate(e.summary, 60), "muted"),
				value = ui.span("#" .. tostring(e.seq), "muted mono"),
				tone = tone,
			} :: any)
		end
		local sel = matched_seq_idx or math.clamp(s.overlay_index, 1, #items)
		table.insert(
			body,
			with_props(ui.list(items), {
				key = "ov_list",
				select = "single",
				selected = "i" .. tostring(sel),
				max = { lines = 10 },
				actions = { select = "ov_select", activate = "ov_activate" },
			})
		)

		local chosen = entries[sel]
		if chosen then
			table.insert(body, ui.rule(ui.span("Payload #" .. tostring(chosen.seq), "muted")))
			local preview = chosen.raw
			if #preview > 4000 then
				preview = util.utf8_prefix_bytes(preview, 4000) .. "\n…"
			end
			table.insert(body, ui.code(preview, "json"))
		end
	end

	return overlay_frame(
		"ACP Protocol Log",
		"list",
		string.format("%d messages", #entries),
		body,
		{
			ui.button("Copy Selected", {
				icon = "copy",
				size = "sm",
				actions = { click = "copy_log_entry" },
			}),
			ui.button("Copy All JSON", {
				icon = "copy",
				size = "sm",
				variant = "quiet",
				actions = { click = "copy_log_all" },
			}),
		},
		"lg"
	)
end

local function render_context_overlay(s: state_mod.ChatState): Node
	local model_label = state_mod.current_option_label(s, "model", "Antigravity")
	local mopt = state_mod.get_config_option(s, "model")
	local model_id = if mopt then mopt.currentValue else nil
	local rates = pricing.rates_for_model(model_id, s.usage_used)
	local ctx_fallback = model_ui.context_for_model(s, model_id)
	local bd = pricing.build_context_breakdown(
		s.usage_used,
		s.usage_size,
		s.turns,
		#s.available_commands,
		s.agents_md_bytes,
		s.prefs.auto_compact_tokens,
		ctx_fallback
	)
	local warn_pct = (s.prefs.context_warn_pct or 75) / 100
	local compact_frac = math.clamp(bd.compact_at / math.max(1, bd.size), 0.10, 0.90)
	local compact_label = if s.prefs.auto_compact_tokens > 0
		then string.format("%s left before auto-compaction at %s", util.format_tokens(bd.compact_left), util.format_tokens(bd.compact_at))
		else string.format("%s left before auto-compaction at 90%%", util.format_tokens(bd.compact_left))

	local hero_row = with_props(
		ui.row({
			with_props(
				ui.row({
					with_props(ui.text(ui.span(util.format_tokens(bd.used), "strong")), { role = "agy.ctx.big" }),
					ui.text(
						ui.span(
							string.format("of %s tokens · %d%%", util.format_tokens(bd.size), bd.pct),
							"muted"
						)
					),
				}),
				{ align = "end", gap = "sm" }
			),
			ui.text(ui.span(compact_label, "muted")),
		}),
		{ role = "agy.ctx.hero", justify = "between", align = "end" }
	)

	-- Stacked proportional bar
	local bar_node = with_props(
		ui.node("meter", {
			key = "ctx_breakdown_bar",
			value = math.clamp(bd.used / bd.size, 0, 1),
			parts = bd.parts,
			thresholds = { warn = math.min(warn_pct, compact_frac), bad = compact_frac },
			marks = { { at = compact_frac, tone = "warning" } },
		}),
		{ role = "agy.ctx.bar" }
	)

	local row_nodes: { Node } = {}
	for _, r in ipairs(bd.rows) do
		local pct_str = if r.pct > 0 and r.pct < 0.1
			then "<0.1%"
			else string.format("%.1f%%", r.pct)
		local sw_role = "agy.ctx.sw agy.ctx.sw_" .. r.color_role
		local left = with_props(
			ui.row({
				with_props(ui.el("span", {}), { role = sw_role }),
				ui.text(ui.span(r.label, if r.indent then "muted" else "strong")),
			}),
			{ role = if r.indent then "agy.ctx.lbl agy.ctx.indent" else "agy.ctx.lbl", align = "center" }
		)
		local right = ui.text(ui.span(util.format_tokens(r.tokens) .. " · " .. pct_str, "muted mono"))
		table.insert(
			row_nodes,
			with_props(
				ui.row({ left, right }),
				{ key = "ctxr_" .. r.id, role = "agy.ctx.row", justify = "between", align = "center" }
			)
		)
	end

	-- Equivalent API Pricing card
	local cost_str = pricing.format_cost(s.session_cost_usd)
	local sub_label = if s.tier_name and s.tier_name ~= "" then s.tier_name else "Subscription-covered"
	local cost_card = with_props(
		ui.row({
			ui.col({
				ui.text(ui.span("Estimated Equivalent API Pricing (" .. rates.tier .. ")", "strong")),
				ui.text(
					ui.span(
						string.format(
							"%s · Est. %s in / %s cached / %s out ($%.2f / $%.2f per 1M)",
							sub_label,
							util.format_tokens(s.session_input_tokens),
							util.format_tokens(s.session_cached_tokens),
							util.format_tokens(s.session_output_tokens),
							rates.input,
							rates.output
						),
						"muted"
					)
				),
			}),
			with_props(ui.text(ui.span("~$" .. cost_str, "accent mono strong")), { role = "agy.ctx.cost_val" }),
		}),
		{ role = "agy.ctx.cost", justify = "between", align = "center" }
	)

	local body: { Node } = {
		hero_row,
		bar_node,
		with_props(ui.col(row_nodes), { role = "agy.ctx.list" }),
		cost_card,
		ui.text(
			ui.span(
				"Category totals split Antigravity's reported used tokens by measured share; entries are local estimates.",
				"muted"
			)
		),
	}

	return overlay_frame(
		"Context · " .. model_label,
		"layers",
		string.format("%d%% used", bd.pct),
		body,
		{
			ui.button("Compact Now (/compact)", {
				icon = "layers",
				size = "sm",
				actions = { click = "compact_now" },
			}),
			ui.button("Close", {
				size = "sm",
				variant = "quiet",
				actions = { click = "close_overlay" },
			}),
		},
		"lg"
	)
end

local function render_info_overlay(s: state_mod.ChatState): Node
	local model_label = state_mod.current_option_label(s, "model", "Antigravity")
	local mopt = state_mod.get_config_option(s, "model")
	local model_id = if mopt then mopt.currentValue else nil
	local topt = state_mod.get_config_option(s, "thought_level")
	local thought_label = if topt
		then state_mod.current_option_label(s, "thought_level", topt.currentValue)
		else "Default"
	local mode_label = state_mod.current_mode_label(s)
	local rates = pricing.rates_for_model(model_id, s.usage_used)

	local ctx_size = model_ui.context_for_model(s, model_id)
	local ctx_used = math.max(0, s.usage_used)
	local frac = math.clamp(ctx_used / ctx_size, 0, 1)
	local pct = math.min(100, math.floor(frac * 100 + 0.5))
	local compact_frac = if s.prefs.auto_compact_tokens > 0
		then math.clamp(s.prefs.auto_compact_tokens / ctx_size, 0.10, 0.90)
		else 0.90
	local warn_pct = math.min((s.prefs.context_warn_pct or 75) / 100, compact_frac)

	local user_turns = 0
	local assistant_turns = 0
	local tool_calls = 0
	for _, t in ipairs(s.turns) do
		if t.role == "user" then
			user_turns += 1
		elseif t.role == "assistant" then
			assistant_turns += 1
			if t.parts then
				for _, p in ipairs(t.parts) do
					if p.kind == "tool" then
						tool_calls += 1
					end
				end
			end
		end
	end

	local function kv_row(label: string, val_node: Node): Node
		return with_props(
			ui.row({
				ui.text(ui.span(label, "muted")),
				val_node,
			}),
			{ role = "agy.info.kv", justify = "between", align = "center" }
		)
	end

	local sid = s.session_id or "—"
	local sid_short = if #sid > 18 then (string.sub(sid, 1, 12) .. "…") else sid
	local source_badge = if s.ide_readonly_session then "Antigravity IDE" else "Antigravity ACP"
	local ver_str = if s.agent_version ~= "" then ("v" .. s.agent_version) else "connected"

	local left_rows: { Node } = {
		with_props(
			ui.row({
				ui.row({
					icon_node("terminal", { tone = "accent" }),
					ui.text(ui.span("Session Identity", "strong")),
				}),
				ui.badge(source_badge, if s.ide_readonly_session then "accent" else "muted"),
			}),
			{ role = "agy.info.card_head", justify = "between", align = "center" }
		),
		kv_row(
			"Session ID",
			with_props(
				ui.row({
					ui.text(ui.span(sid_short, "mono")),
					ui.button("", {
						icon = "copy",
						size = "sm",
						variant = "quiet",
						title = "Copy full session ID: " .. sid,
						actions = { click = "copy_session_id" },
					}),
				}),
				{ align = "center", role = "agy.info.inline" }
			)
		),
		kv_row("Title", ui.text(ui.span(util.truncate(s.session_title or "Untitled session", 36), "strong"))),
		kv_row("Folder", ui.text(ui.span(util.truncate(s.cwd, 34), "mono muted"))),
		kv_row("Model", ui.text(ui.span(model_label, "strong"))),
		kv_row("Thinking", ui.text(ui.span(thought_label))),
		kv_row("Approval", ui.text(ui.span(mode_label, if s.prefs.skip_permissions then "warning strong" else nil))),
		kv_row("Runtime", ui.text(ui.span(s.agent_name .. " " .. ver_str, "mono muted"))),
	}
	if s.tier_name and s.tier_name ~= "" then
		table.insert(left_rows, kv_row("Plan Tier", ui.text(ui.span(s.tier_name, "accent"))))
	end
	local left_card = with_props(ui.col(left_rows), { role = "agy.info.card" })

	local cost_str = pricing.format_cost(s.session_cost_usd)
	local rate_str = if s.last_tok_per_sec and s.last_tok_per_sec > 0
		then (if s.last_tok_per_sec >= 10 then string.format("%d tok/s", math.floor(s.last_tok_per_sec + 0.5)) else string.format("%.1f tok/s", s.last_tok_per_sec))
		else "—"
	local sub_note = if s.tier_name and s.tier_name ~= "" then s.tier_name else "subscription"

	local right_card = with_props(
		ui.col({
			with_props(
				ui.row({
					ui.row({
						icon_node("layers", { tone = "accent" }),
						ui.text(ui.span("Usage & Equivalent API", "strong")),
					}),
					ui.badge(rates.tier, "muted"),
				}),
				{ role = "agy.info.card_head", justify = "between", align = "center" }
			),
			with_props(
				ui.col({
					with_props(
						ui.row({
							ui.text(ui.span("Context Window", "muted")),
							ui.text(
								ui.span(
									string.format("%s / %s (%d%%)", util.format_tokens(ctx_used), util.format_tokens(ctx_size), pct),
									"mono strong"
								)
							),
						}),
						{ justify = "between", align = "center" }
					),
					ui.node("meter", {
						key = "info_ctx_meter",
						value = frac,
						thresholds = { warn = warn_pct, bad = compact_frac },
						marks = { { at = compact_frac, tone = "warning" } },
					}),
				}),
				{ role = "agy.info.meter_wrap" }
			),
			kv_row(
				"Equivalent API Cost",
				ui.text(ui.span("~$" .. cost_str .. " (" .. sub_note .. ")", "accent mono strong"))
			),
			kv_row(
				"Input / Cached",
				ui.text(
					ui.span(
						util.format_tokens(s.session_input_tokens) .. " / " .. util.format_tokens(s.session_cached_tokens),
						"mono"
					)
				)
			),
			kv_row("Output Tokens", ui.text(ui.span(util.format_tokens(s.session_output_tokens), "mono"))),
			kv_row("API Rate", ui.text(ui.span(string.format("$%.2f in · $%.2f out / 1M", rates.input, rates.output), "mono muted"))),
			kv_row("Speed", ui.text(ui.span(rate_str, "mono"))),
			kv_row(
				"Activity",
				ui.text(
					ui.span(
						string.format("%d prompts · %d replies · %d tools", user_turns, assistant_turns, tool_calls),
						"muted"
					)
				)
			),
		}),
		{ role = "agy.info.card" }
	)

	local body: { Node } = {
		with_props(ui.row({ left_card, right_card }), { role = "agy.info.grid", align = "stretch" }),
	}

	local info_foot: { Node } = {
		ui.button("Context Breakdown", {
			icon = "layers",
			size = "sm",
			actions = { click = "open_overlay=context" },
		}),
	}
	if s.session_id and s.session_id ~= "" then
		table.insert(info_foot, ui.button("Fork Branch", {
			icon = "git-branch",
			size = "sm",
			variant = "quiet",
			actions = { click = "fork_session" },
		}))
	end
	table.insert(info_foot, ui.button("Models", {
		icon = "cpu",
		size = "sm",
		variant = "quiet",
		actions = { click = "open_overlay=switch" },
	}))
	table.insert(info_foot, ui.button("ACP Log", {
		icon = "list",
		size = "sm",
		variant = "quiet",
		actions = { click = "open_overlay=log" },
	}))
	table.insert(info_foot, ui.button("Close", {
		size = "sm",
		variant = "primary",
		actions = { click = "close_overlay" },
	}))

	return overlay_frame("Session Info & Usage", "info", model_label, body, info_foot, "lg")
end

local function render_help_overlay(s: state_mod.ChatState): Node
	local function hk_group(title: string, rows: { { string } }): Node
		local items: { Node } = {
			with_props(ui.text(ui.span(title, "strong")), { role = "agy.hk.gtitle" }),
		}
		for idx, pair in ipairs(rows) do
			table.insert(
				items,
				with_props(
					ui.row({
						ui.text(ui.span(pair[1], "key")),
						ui.text(ui.span(pair[2], "muted")),
					}),
					{ key = "hk_" .. title .. "_" .. tostring(idx), role = "agy.hk.row", justify = "between", align = "center" }
				)
			)
		end
		return with_props(ui.col(items), { role = "agy.hk.card" })
	end

	local send_key = if s.prefs.submit_key == "ctrl_enter" then "Ctrl+Enter" else "Enter"
	local newline_key = if s.prefs.submit_key == "ctrl_enter" then "Enter" else "Shift+Enter"
	local mod_key = if tern.platform == "macos" then "Cmd" else "Ctrl"

	local g_composer = hk_group("Composer & Editing", {
		{ send_key, "Send prompt (or queue while working)" },
		{ newline_key, "Insert newline" },
		{ "Shift+Arrows", "Select text (" .. mod_key .. "+Shift+Arrows by word)" },
		{ mod_key .. "+Z / " .. mod_key .. "+Y", "Undo / Redo edit" },
		{ "Tab / →", "Accept ghost or popup completion" },
		{ mod_key .. "+V", "Paste text or positional [Image #N]" },
		{ "Up / Down", "Move across lines or recall history" },
	})

	local g_nav = hk_group("Navigation & Pickers", {
		{ "Alt+P / " .. mod_key .. "+Shift+M", "Model picker (/model, /switch)" },
		{ mod_key .. "+Shift+S", "Sessions browser (/sessions)" },
		{ mod_key .. "+O", "Expand / collapse thinking blocks" },
		{ "Esc", "Close overlay, or stop turn" },
	})

	local g_session = hk_group("Session & Approvals", {
		{ "Shift+Tab", "Cycle thinking level" },
		{ "1 – 4", "Quick-pick permission option" },
		{ mod_key .. "+C", "Copy selection, or stop turn" },
	})

	local cmd_rows: { Node } = {}
	for _, c in ipairs(commands.plugin_commands()) do
		table.insert(
			cmd_rows,
			with_props(
				ui.row({
					ui.text(ui.span("/" .. c.name .. (if c.usage then (" " .. c.usage) else ""), "mono strong")),
					ui.text(ui.span(c.description, "muted")),
				}),
				{
					key = "cmd_" .. c.name,
					role = "agy.hk.cmd_row",
					justify = "between",
					align = "center",
					title = "Click to insert /" .. c.name,
					actions = { click = "insert_slash=" .. c.name },
				}
			)
		)
	end

	local body: { Node } = {
		with_props(
			ui.row({
				g_composer,
				with_props(ui.col({ g_nav, g_session }), { role = "agy.hk.stack" }),
			}),
			{ role = "agy.hk.grid", align = "stretch" }
		),
		with_props(
			ui.col({
				with_props(ui.text(ui.span("Slash Commands", "strong")), { role = "agy.hk.gtitle" }),
				with_props(ui.col(cmd_rows), { role = "agy.hk.cmds" }),
			}),
			{ role = "agy.hk.card" }
		),
		ui.text(
			ui.span(
				"All native Antigravity commands (/goal, /compact, /plan, /schedule, /boost, …) and workspace skills also work directly.",
				"muted"
			)
		),
	}

	return overlay_frame(
		"Keyboard Shortcuts & Commands",
		"help",
		"/hotkeys · tern-antigravity",
		body,
		{
			ui.button("Session Info", {
				icon = "info",
				size = "sm",
				variant = "quiet",
				actions = { click = "open_overlay=info" },
			}),
			ui.button("Close", {
				size = "sm",
				variant = "primary",
				actions = { click = "close_overlay" },
			}),
		},
		"lg"
	)
end

local function render_layer(s: state_mod.ChatState): Node?
	if s.overlay == "none" then
		return nil
	end
	if s.overlay == "switch" then
		-- Tern's native `picker` node manages its own subtle backdrop scrim, light-dismiss & composer anchoring!
		return with_props(ui.col({ model_ui.render_switcher(s) }), { role = "agy.layer.picker" })
	end
	local node: Node
	if s.overlay == "thought" then
		node = render_thought_overlay(s)
	elseif s.overlay == "mode" then
		node = render_mode_overlay(s)
	elseif s.overlay == "sessions" then
		node = sessions_ui.render(s)
	elseif s.overlay == "skills" then
		node = render_skills_overlay(s)
	elseif s.overlay == "add_dir" then
		node = render_add_dir_overlay(s)
	elseif s.overlay == "auth" then
		node = render_auth_overlay(s)
	elseif s.overlay == "log" then
		node = render_log_overlay(s)
	elseif s.overlay == "settings" then
		node = settings_ui.render(s)
	elseif s.overlay == "context" then
		node = render_context_overlay(s)
	elseif s.overlay == "info" then
		node = render_info_overlay(s)
	elseif s.overlay == "help" then
		node = render_help_overlay(s)
	else
		return nil
	end
	-- Clickable full-viewport backdrop scrim (emits allowed `action: close_overlay` so clicking outside ANY modal always closes it!)
	local backdrop = with_props(
		ui.el("div", {
			key = "ov_backdrop",
			actions = { click = "close_overlay" },
		}),
		{ role = "agy.ov.backdrop" }
	)
	return with_props(ui.col({ backdrop, node }), { role = "agy.layer" })
end

-- ============================================================================
-- Top-level BlockView builder
-- ============================================================================

function M.view(s: state_mod.ChatState, cx: BlockCx): BlockView
	local main_children: { Node } = {}

	if #s.turns == 0 then
		main_children = render_welcome(s, cx)
	else
		local prompt_id: string? = nil
		for _, turn in ipairs(s.turns) do
			if turn.role == "user" then
				prompt_id = turn.id
				table.insert(main_children, render_user_turn(s, turn))
			elseif turn.role == "assistant" then
				for _, node in ipairs(render_assistant_turn(s, turn, prompt_id)) do
					table.insert(main_children, node)
				end
			elseif turn.role == "notice" then
				table.insert(main_children, render_notice_turn(turn))
			elseif turn.role == "error" then
				table.insert(main_children, render_error_turn(turn))
			end
		end
	end

	local plan_card = render_plan_card(s)
	if plan_card then
		table.insert(main_children, plan_card)
	end

	-- Bare `main` column like OMP's; Tern's chat reader owns spacing and the fresh (centred) layout.
	local main_props: { [string]: any } = {}
	local main_roles: { string } = {}
	if s.prefs.color_blind_diffs then
		table.insert(main_roles, "agy.cb-diffs")
	end
	if s.prefs.tool_density == "compact" then
		table.insert(main_roles, "agy.compact-tools")
	end
	if #main_roles > 0 then
		main_props.role = table.concat(main_roles, " ")
	end

	return {
		main = ui.node("col", main_props, main_children),
		dock = render_dock(s),
		layer = render_layer(s),
	}
end

return M
