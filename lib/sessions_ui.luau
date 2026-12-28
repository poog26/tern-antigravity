--!strict
-- 2-pane OMP-style `/sessions` browser:
-- Top search header + scope pill tabs, left date-grouped session list
-- (Today / Yesterday / This week / Earlier), right session inspector & preview.

local composer_edit = require("./composer_edit")
local state_mod = require("./state")
local util = require("./util")

local ui = tern.ui

local M = {}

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

local function antigravity_brain_dir(): string
	local home = tern.getenv("USERPROFILE") or tern.getenv("HOME") or ""
	if home == "" then
		return ""
	end
	return util.join_path(util.join_path(util.join_path(home, ".gemini"), "antigravity"), "brain")
end

local function find_ide_transcript_path(session_id: string): string?
	if session_id == "" or string.find(session_id, "[^%w_%-]") then
		return nil
	end
	local brain = antigravity_brain_dir()
	if brain == "" then
		return nil
	end
	local logs_dir = util.join_path(util.join_path(util.join_path(brain, session_id), ".system_generated"), "logs")
	for _, fname in ipairs({ "transcript.jsonl", "transcript_full.jsonl" }) do
		local p = util.join_path(logs_dir, fname)
		local ok, exists = pcall(tern.fs.exists, p)
		if ok and exists == true then
			return p
		end
	end
	return nil
end

type PreviewInfo = {
	source: "IDE" | "CLI",
	user_turns: number,
	first_prompt: string?,
	last_prompt: string?,
	large_omitted: boolean?,
}

local MAX_PREVIEW_CACHE = 128
local MAX_PREVIEW_BYTES = 4 * 1024 * 1024
local preview_cache: { [string]: PreviewInfo } = {}
local preview_cache_order: { string } = {}

function M.clear_preview_cache(): ()
	preview_cache = {}
	preview_cache_order = {}
end

local function inspect_session_preview(session_id: string): PreviewInfo
	local cached = preview_cache[session_id]
	if cached then
		return cached
	end

	local result: PreviewInfo = { source = "CLI", user_turns = 0, first_prompt = nil, last_prompt = nil, large_omitted = false }
	local p = find_ide_transcript_path(session_id)
	if p then
		result.source = "IDE"
		local ok, raw = pcall(tern.fs.read, p, MAX_PREVIEW_BYTES)
		if ok and type(raw) == "string" then
			local count = 0
			local first_p: string? = nil
			local last_p: string? = nil
			for line in string.gmatch(raw, "[^\r\n]+") do
				if string.find(line, '"USER_INPUT"', 1, true) then
					local ok_d, obj = pcall(tern.json.decode, line)
					if ok_d and type(obj) == "table" and obj.type == "USER_INPUT" and obj.source ~= "SYSTEM" and obj.source ~= "SYSTEM_SDK" then
						count += 1
						local txt = if type(obj.content) == "string" then obj.content else ""
						local inner = string.match(txt, "<USER_REQUEST>%s*(.-)%s*</USER_REQUEST>") or txt
						inner = util.trim((string.gsub(inner, "%s+", " ")))
						if inner ~= "" then
							if not first_p then
								first_p = util.truncate(inner, 140)
							end
							last_p = util.truncate(inner, 140)
						end
					end
				end
			end
			result.user_turns = count
			result.first_prompt = first_p
			result.last_prompt = last_p
		else
			result.large_omitted = true
		end
	end

	preview_cache[session_id] = result
	table.insert(preview_cache_order, session_id)
	while #preview_cache_order > MAX_PREVIEW_CACHE do
		local oldest = table.remove(preview_cache_order, 1)
		if oldest then
			preview_cache[oldest] = nil
		end
	end
	return result
end

local function format_iso_short(iso: string?): string
	return util.format_timestamp(iso)
end

--- Classifies an ISO timestamp into OMP's 4 local-calendar date buckets.
local function date_bucket(iso: string?, today_start: number, utc_offset: number): string
	local ts = util.parse_iso_epoch(iso, utc_offset)
	if not ts then
		return "Earlier"
	end
	if ts >= today_start then
		return "Today"
	elseif ts >= today_start - 86400 then
		return "Yesterday"
	elseif ts >= today_start - 6 * 86400 then
		return "This week"
	end
	return "Earlier"
end

function M.render(s: state_mod.ChatState): Node
	-- Canonically sorted descending by updated_at inside state_mod.filtered_sessions(s)
	local list = state_mod.filtered_sessions(s)
	local sel_idx = math.clamp(s.overlay_index, 1, math.max(1, #list))
	local selected = list[sel_idx]
	local fc = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)

	-- 1. Top Header Bar (OMP style: icon + "Sessions" | borderless search | scope pills | refresh + close)
	local top_bar = with_props(
		ui.row({
			with_props(
				ui.row({
					icon_node("history", { tone = "muted" }),
					ui.text(ui.span("Sessions", "strong")),
				}),
				{ key = "ses_brand", role = "agy.ses.brand", align = "center" }
			),
			with_props(
				ui.row({
					ui.node("editor", {
						key = "ov_filter",
						text = s.overlay_filter,
						cursor = composer_edit.byte_to_utf16(s.overlay_filter, fc),
						placeholder = "Search sessions by title or folder…",
						maxLines = 1,
						transparent = true,
					}),
				}),
				{ key = "ses_search", role = "agy.ses.search", align = "center" }
			),
			with_props(
				ui.row({
					with_props(
						ui.text(ui.span("This folder", if s.sessions_scope == "cwd" then "strong" else "muted")),
						{
							key = "ses_sc_cwd",
							role = if s.sessions_scope == "cwd" then "agy.ses.tab agy.ses.tab_on" else "agy.ses.tab",
							actions = { click = "sessions_scope=cwd" },
						}
					),
					with_props(
						ui.text(ui.span("All folders", if s.sessions_scope == "all" then "strong" else "muted")),
						{
							key = "ses_sc_all",
							role = if s.sessions_scope == "all" then "agy.ses.tab agy.ses.tab_on" else "agy.ses.tab",
							actions = { click = "sessions_scope=all" },
						}
					),
					ui.button("", {
						icon = "refresh",
						size = "sm",
						variant = "quiet",
						title = "Refresh sessions",
						actions = { click = "refresh_sessions" },
					}),
					ui.button("", {
						icon = "x",
						size = "sm",
						variant = "quiet",
						title = "Close (Esc)",
						actions = { click = "close_overlay" },
					}),
				}),
				{ role = "agy.ses.top_r", align = "center" }
			),
		}),
		{ key = "ses_head", role = "agy.ses.head", align = "center" }
	)

	-- 2. Left Pane: Date-grouped session list (Today / Yesterday / This week / Earlier)
	local left_nodes: { Node } = {}
	if s.sessions_loading and #list == 0 then
		table.insert(left_nodes, ui.progress(nil, ui.span("Loading sessions…", "muted")))
	elseif #list == 0 then
		local msg = if s.sessions_scope == "cwd"
			then "No Antigravity sessions in this folder yet. Switch to All folders or start a new session."
			else "No matching Antigravity sessions."
		table.insert(left_nodes, with_props(ui.text(ui.span(msg, "muted")), { role = "agy.ses.empty" }))
	else
		local now_sec = os.time()
		local local_dt = os.date("*t", now_sec) :: any
		local utc_offset = util.local_utc_offset(now_sec)
		local today_start = os.time({
			year = local_dt.year,
			month = local_dt.month,
			day = local_dt.day,
			hour = 0,
			min = 0,
			sec = 0,
		}) or now_sec
		local last_bucket = ""
		for idx, sess in ipairs(list) do
			local bucket = date_bucket(sess.updated_at, today_start, utc_offset)
			if bucket ~= last_bucket then
				last_bucket = bucket
				table.insert(left_nodes, with_props(ui.text(ui.span(bucket, "muted")), { role = "agy.ses.group" }))
			end

			local is_cur = (s.session_id == sess.session_id)
			local is_sel = (idx == sel_idx)
			local r_role = if is_sel then "agy.ses.row agy.ses.row_sel" else "agy.ses.row"

			local title = if sess.title ~= "" then sess.title else ("Session " .. string.sub(sess.session_id, 1, 8))
			local sub_parts: { string } = { string.sub(sess.session_id, 1, 8) }
			if s.sessions_scope == "all" and sess.cwd ~= "" then
				table.insert(sub_parts, util.display_path(sess.cwd, nil))
			end

			local right_bits: { Node } = {}
			if is_cur then
				table.insert(right_bits, ui.badge("active", "accent"))
			end
			if sess.updated_at and sess.updated_at ~= "" then
				table.insert(right_bits, ui.text(ui.span(format_iso_short(sess.updated_at), "muted mono")))
			end

			table.insert(
				left_nodes,
				with_props(
					ui.row({
						icon_node(if is_cur then "check" else "message-square", { tone = if is_cur then "accent" else "muted" }),
						with_props(
							ui.col({
								ui.node("text", {
									wrap = "none",
									truncate = "end",
									spans = { ui.span(title, if is_cur or is_sel then "strong" else nil) },
								}),
								ui.node("text", {
									wrap = "none",
									truncate = "middle",
									spans = { ui.span(table.concat(sub_parts, " · "), "muted mono") },
								}),
							}),
							{ role = "agy.ses.rtext" }
						),
						with_props(ui.row(right_bits), { role = "agy.ses.rtime", align = "center" }),
					}),
					{
						key = "ses_row_" .. tostring(idx),
						role = r_role,
						align = "center",
						actions = { click = "session_select=" .. tostring(idx) },
					}
				)
			)
		end
		if s.sessions_next_cursor then
			table.insert(
				left_nodes,
				with_props(
					ui.row({
						ui.button(if s.sessions_loading then "Loading more…" else "Load more sessions…", {
							icon = "refresh",
							size = "sm",
							variant = "quiet",
							busy = s.sessions_loading,
							actions = { click = "load_more_sessions" },
						}),
					}),
					{ key = "ses_more", role = "agy.ses.more", justify = "center" }
				)
			)
		end
	end

	local left_pane = with_props(ui.col(left_nodes), { key = "ses_left", role = "agy.ses.left" })

	-- 3. Right Preview / Inspector Pane
	local insp_children: { Node } = {}
	if selected then
		local title = if selected.title ~= "" then selected.title else ("Session " .. string.sub(selected.session_id, 1, 8))
		local is_cur = (s.session_id == selected.session_id)
		local preview = inspect_session_preview(selected.session_id)

		table.insert(
			insp_children,
			with_props(
				ui.col({
					with_props(ui.text(ui.span(title, "strong")), { role = "agy.ses.insp_title" }),
					ui.text(ui.span(selected.session_id, "muted mono")),
				}),
				{ role = "agy.ses.insp_head" }
			)
		)

		local badges: { Node } = {}
		if is_cur then
			table.insert(badges, ui.badge("active", "success"))
		end
		table.insert(
			badges,
			ui.badge(
				if preview.source == "IDE" then "Antigravity IDE" else "Antigravity CLI",
				if preview.source == "IDE" then "accent" else "muted"
			)
		)
		if preview.user_turns > 0 then
			table.insert(badges, ui.badge(tostring(preview.user_turns) .. " prompts", "muted"))
		end
		table.insert(insp_children, with_props(ui.row(badges), { role = "agy.ses.badges", wrap = true }))

		local function kv_row(k: string, v: string): Node
			return with_props(
				ui.row({
					ui.text(ui.span(k, "muted")),
					ui.text(ui.span(v, "mono")),
				}),
				{ role = "agy.ses.kv", justify = "between", align = "center" }
			)
		end

		local specs: { Node } = {
			kv_row("Folder", util.display_path(selected.cwd, nil)),
		}
		if selected.updated_at and selected.updated_at ~= "" then
			table.insert(specs, kv_row("Updated", format_iso_short(selected.updated_at)))
		end
		table.insert(insp_children, with_props(ui.col(specs), { role = "agy.ses.specs" }))

		if preview.first_prompt then
			table.insert(
				insp_children,
				with_props(
					ui.col({
						ui.text(ui.span("First prompt", "muted")),
						with_props(ui.text(ui.span(preview.first_prompt)), { role = "agy.ses.quote" }),
					}),
					{ role = "agy.ses.psec" }
				)
			)
		end
		if preview.last_prompt and preview.last_prompt ~= preview.first_prompt then
			table.insert(
				insp_children,
				with_props(
					ui.col({
						ui.text(ui.span("Latest prompt", "muted")),
						with_props(ui.text(ui.span(preview.last_prompt)), { role = "agy.ses.quote" }),
					}),
					{ role = "agy.ses.psec" }
				)
			)
		end
		if preview.large_omitted then
			table.insert(
				insp_children,
				ui.text(ui.span("Large IDE transcript (>4 MB) — preview omitted; Resume loads it directly.", "muted"))
			)
		elseif preview.source == "IDE" then
			table.insert(
				insp_children,
				ui.text(ui.span("Loads full IDE history locally; sending a message seamlessly continues in a new CLI trajectory.", "muted"))
			)
		end
	else
		table.insert(insp_children, ui.text(ui.span("Select a session to preview and resume.", "muted")))
	end

	local insp_body = with_props(ui.col(insp_children), { role = "agy.ses.insp_body" })
	local insp_foot = with_props(
		ui.row({
			ui.button("New Session", {
				icon = "plus",
				size = "sm",
				variant = "quiet",
				actions = { click = "new_session" },
			}),
			ui.row({
				ui.button("Fork", {
					icon = "git-branch",
					size = "sm",
					variant = "default",
					disabled = if not selected or s.phase == "working" then "Select an idle session to fork" else false,
					actions = { click = if selected then ("fork_session=" .. selected.session_id) else "close_overlay" },
				}),
				ui.button("Resume session", {
					size = "sm",
					variant = "primary",
					disabled = if not selected then "No session selected" else false,
					actions = { click = "session_resume_selected" },
				}),
			}),
		}),
		{ role = "agy.ses.foot", justify = "between", align = "center" }
	)

	local right_pane = with_props(ui.col({ insp_body, insp_foot }), { key = "ses_right", role = "agy.ses.right" })
	local body_row = with_props(ui.row({ left_pane, right_pane }), { role = "agy.ses.body" })
	local shell = with_props(ui.col({ top_bar, body_row }), { key = "ses_shell", role = "agy.ses.shell" })

	return ui.node("overlay", {
		key = "active_overlay",
		anchor = "center",
		size = "full",
		modal = true,
		lightDismiss = true,
		role = "agy.ses.overlay",
		actions = { dismiss = "close_overlay", close = "close_overlay" },
	}, { shell })
end

return M
