--!strict
-- Local Antigravity transcript fallback for sessions whose history is not replayed
-- by `agy acp`'s `session/load` (for example, conversations created in Antigravity IDE
-- and stored under `~/.gemini/antigravity/brain/<session-id>/.system_generated/logs/`).

local pricing = require("./pricing")
local state_mod = require("./state")
local util = require("./util")

local M = {}

local MAX_TRANSCRIPT_BYTES = 2 * 1024 * 1024
local MAX_MEDIA_BYTES = 4 * 1024 * 1024
local MAX_TOTAL_MEDIA_BYTES = 12 * 1024 * 1024

local function antigravity_brain_dir(): string
	local home = tern.getenv("USERPROFILE") or tern.getenv("HOME") or ""
	if home == "" then
		return ""
	end
	return util.join_path(util.join_path(util.join_path(home, ".gemini"), "antigravity"), "brain")
end

local function clean_user_request_text(raw: string, clean_external: boolean): string
	-- Extract inner <USER_REQUEST>...</USER_REQUEST> block when present
	local inner = string.match(raw, "<USER_REQUEST>%s*(.-)%s*</USER_REQUEST>")
	if inner then
		local cleaned = util.trim(inner)
		if clean_external then
			cleaned = (util.clean_replayed_user_text(cleaned))
		end
		return cleaned
	end
	-- Otherwise strip trailing Antigravity metadata / settings XML blocks
	local cleaned = string.gsub(raw, "<ADDITIONAL_METADATA>.-</ADDITIONAL_METADATA>", "")
	cleaned = string.gsub(cleaned, "<USER_SETTINGS_CHANGE>.-</USER_SETTINGS_CHANGE>", "")
	cleaned = util.trim(cleaned)
	if clean_external then
		cleaned = (util.clean_replayed_user_text(cleaned))
	end
	return cleaned
end

local function unquote_arg_value(v: any): any
	if type(v) ~= "string" then
		return v
	end
	-- transcript.jsonl sometimes JSON-encodes individual string argument values (wrapped in quotes)
	if #v >= 2 and string.sub(v, 1, 1) == '"' and string.sub(v, -1) == '"' then
		local ok, decoded = pcall(tern.json.decode, v)
		if ok and type(decoded) == "string" then
			return decoded
		end
	end
	return v
end

local function clean_tool_args(args: any): any
	if type(args) ~= "table" then
		return args
	end
	local out: { [string]: any } = {}
	for k, v in pairs(args) do
		out[tostring(k)] = unquote_arg_value(v)
	end
	return out
end

local function infer_tool_kind(name: string): string
	local low = string.lower(name)
	if string.find(low, "command", 1, true) or low == "bash" or low == "exec" or low == "run_workflow" then
		return "execute"
	elseif low == "read_file" or low == "view_file" or low == "read_resource" or low == "view_file_outline" then
		return "read"
	elseif low == "edit_file" or low == "write_file" or string.find(low, "edit", 1, true) or string.find(low, "write", 1, true) then
		return "edit"
	elseif string.find(low, "search", 1, true) or string.find(low, "grep", 1, true) or string.find(low, "find", 1, true) or string.find(low, "list", 1, true) then
		return "search"
	elseif string.find(low, "web", 1, true) or string.find(low, "fetch", 1, true) or string.find(low, "url", 1, true) then
		return "fetch"
	end
	return "other"
end

local function uri_to_local_path(uri: string): string
	local p = uri
	if string.sub(p, 1, 8) == "file:///" then
		p = string.sub(p, 9)
	elseif string.sub(p, 1, 7) == "file://" then
		p = string.sub(p, 8)
	end
	return util.normalize_path(util.percent_decode(p))
end

local function infer_mime(path: string, fallback: string?): string
	local low = string.lower(path)
	if string.sub(low, -4) == ".jpg" or string.sub(low, -5) == ".jpeg" then
		return "image/jpeg"
	elseif string.sub(low, -4) == ".png" then
		return "image/png"
	elseif string.sub(low, -5) == ".webp" then
		return "image/webp"
	elseif string.sub(low, -4) == ".gif" then
		return "image/gif"
	end
	return if fallback and fallback ~= "" then fallback else "image/png"
end

local function load_user_media(media_list: any, cx: BlockCx, cwd: string, budget: { remaining: number }): { state_mod.ImageAttachment }?
	if type(media_list) ~= "table" or #media_list == 0 or budget.remaining <= 0 then
		return nil
	end
	local imgs: { state_mod.ImageAttachment } = {}
	local idx = 1
	for _, m in ipairs(media_list) do
		if budget.remaining <= 0 then
			break
		end
		if type(m) == "table" and type(m.uri) == "string" and m.uri ~= "" then
			local path = uri_to_local_path(m.uri)
			local ok_e, exists = pcall(tern.fs.exists, path)
			if ok_e and exists then
				local limit = math.min(MAX_MEDIA_BYTES, budget.remaining)
				local ok_r, bytes = pcall(tern.fs.read, path, limit)
				if ok_r and type(bytes) == "string" and #bytes > 0 then
					budget.remaining -= #bytes
					local mime = infer_mime(path, if type(m.mime_type) == "string" then m.mime_type else nil)
					local ok_b, blob_id = pcall(function()
						return cx:blob(bytes, mime)
					end)
					if ok_b and type(blob_id) == "string" then
						table.insert(imgs, {
							index = idx,
							mime = mime,
							b64 = "",
							blob_id = blob_id,
							size_bytes = #bytes,
							label = util.display_path(path, cwd),
							source_path = path,
						})
						idx += 1
					end
				end
			end
		end
	end
	return if #imgs > 0 then imgs else nil
end

--- Attempts to load local transcript history for `session_id` into `s` when ACP `session/load`
--- did not replay any message turns. Returns the number of turns loaded (0 if unavailable).
function M.load_if_available(s: state_mod.ChatState, cx: BlockCx, session_id: string): number
	if session_id == "" or string.find(session_id, "[^%w_%-]") then
		return 0
	end
	local brain = antigravity_brain_dir()
	if brain == "" then
		return 0
	end
	local logs_dir = util.join_path(util.join_path(util.join_path(brain, session_id), ".system_generated"), "logs")
	local full_path = util.join_path(logs_dir, "transcript_full.jsonl")
	local compact_path = util.join_path(logs_dir, "transcript.jsonl")

	local raw: string? = nil
	local truncated_large = false
	-- Prefer transcript_full.jsonl when it fits cleanly under MAX_TRANSCRIPT_BYTES;
	-- otherwise fall back to compact transcript.jsonl so long IDE conversations don't silently fail or drop recent turns.
	for _, candidate in ipairs({ full_path, compact_path }) do
		local ok_e, exists = pcall(tern.fs.exists, candidate)
		if ok_e and exists then
			local ok_r, content = pcall(tern.fs.read, candidate, MAX_TRANSCRIPT_BYTES)
			if ok_r and type(content) == "string" and #content > 0 then
				raw = content
				break
			else
				truncated_large = true
			end
		end
	end
	if not raw then
		if truncated_large then
			state_mod.add_notice(s, "IDE transcript exceeds 2 MB preview limit; sending a message will continue in a new CLI trajectory.")
		end
		return 0
	end

	local prev_replaying = s.is_replaying
	s.is_replaying = true

	local last_tool_ids: { string } = {}
	local tool_id_by_raw: { [string]: string } = {}
	local pending_tool_cursor = 1
	local last_ctx_used = 0
	local total_in = 0
	local total_cached = 0
	local total_out = 0
	local total_cost = 0
	local step_seq = 0
	local media_budget = { remaining = MAX_TOTAL_MEDIA_BYTES }

	for line in string.gmatch(raw, "[^\r\n]+") do
		if string.sub(line, 1, 1) == "{" then
			local ok_d, obj = pcall(tern.json.decode, line)
			if ok_d and type(obj) == "table" then
				step_seq += 1
				local stype = if type(obj.type) == "string" then obj.type else ""
				local source = if type(obj.source) == "string" then obj.source else ""

				if stype == "USER_INPUT" and source ~= "SYSTEM" and source ~= "SYSTEM_SDK" then
					state_mod.finish_assistant_turn(s, nil)
					last_tool_ids = {}
					tool_id_by_raw = {}
					pending_tool_cursor = 1
					local raw_content = if type(obj.content) == "string" then obj.content else ""
					local clean = clean_user_request_text(raw_content, s.prefs.clean_external_wrappers)
					local imgs = load_user_media(obj.media, cx, s.cwd, media_budget)
					if clean ~= "" or (imgs and #imgs > 0) then
						state_mod.add_user_turn(s, clean, nil, nil, imgs)
					end
				elseif stype == "PLANNER_RESPONSE" then
					last_tool_ids = {}
					tool_id_by_raw = {}
					pending_tool_cursor = 1

					if type(obj.thinking) == "string" and obj.thinking ~= "" then
						state_mod.apply_session_update(s, {
							sessionUpdate = "agent_thought_chunk",
							content = { text = obj.thinking },
						}, cx)
					end

					if type(obj.tool_calls) == "table" then
						for idx, tc in ipairs(obj.tool_calls) do
							if type(tc) == "table" and type(tc.name) == "string" and tc.name ~= "" then
								local cid = string.format("tr_%d_%d", step_seq, idx)
								local cleaned = clean_tool_args(tc.args)
								local title = ""
								if type(cleaned) == "table" and type(cleaned.toolSummary) == "string" then
									title = cleaned.toolSummary
								end
								state_mod.apply_session_update(s, {
									sessionUpdate = "tool_call",
									toolCallId = cid,
									name = tc.name,
									kind = infer_tool_kind(tc.name),
									title = title,
									status = "completed",
									rawInput = cleaned,
								}, cx)
								table.insert(last_tool_ids, cid)
								local raw_cid = tc.id or tc.call_id or tc.tool_call_id
								if type(raw_cid) == "string" and raw_cid ~= "" then
									tool_id_by_raw[raw_cid] = cid
								end
							end
						end
					end

					if type(obj.content) == "string" and obj.content ~= "" then
						state_mod.apply_session_update(s, {
							sessionUpdate = "agent_message_chunk",
							content = { text = obj.content },
						}, cx)
					end

					-- Accumulate real token & equivalent API pricing stats from the recorded planner steps
					local in_tok = if type(obj.input_tokens) == "number" then obj.input_tokens else 0
					local cache_tok = if type(obj.cache_read_tokens) == "number" then obj.cache_read_tokens else 0
					local out_tok = if type(obj.output_tokens) == "number" then obj.output_tokens else 0
					if in_tok > 0 or cache_tok > 0 or out_tok > 0 then
						local ctx = in_tok + cache_tok + out_tok
						last_ctx_used = ctx
						total_in += in_tok
						total_cached += cache_tok
						total_out += out_tok
						local model_id = if type(obj.model) == "string" then obj.model else nil
						local rates = pricing.rates_for_model(model_id, ctx)
						local step_cost = (in_tok / 1000000) * rates.input
							+ (cache_tok / 1000000) * rates.cached
							+ (out_tok / 1000000) * rates.output
						total_cost += step_cost
						local aturn = s.active_assistant_turn
						if aturn then
							aturn.turn_input_tokens = (aturn.turn_input_tokens or 0) + in_tok + cache_tok
							aturn.turn_output_tokens = (aturn.turn_output_tokens or 0) + out_tok
							aturn.turn_cost_usd = (aturn.turn_cost_usd or 0) + step_cost
							aturn.usage_used = ctx
						end
					end
				elseif stype == "GENERIC" and #last_tool_ids > 0 then
					-- Prefer matching by explicit tool call ID when present, else sequential cursor
					local raw_cid = obj.tool_call_id or obj.call_id or obj.id
					local cid: string? = if type(raw_cid) == "string" then tool_id_by_raw[raw_cid] else nil
					if not cid and pending_tool_cursor <= #last_tool_ids then
						cid = last_tool_ids[pending_tool_cursor]
						pending_tool_cursor += 1
					end
					if cid then
						local out_txt = if type(obj.content) == "string" then obj.content else ""
						if out_txt ~= "" then
							local cap = math.max(1000, s.prefs.tool_output_cap or 6000)
							if #out_txt > cap then
								out_txt = util.utf8_prefix_bytes(out_txt, cap) .. "\n… (truncated)"
							end
							local st = if obj.status == "ERROR" then "failed" else "completed"
							state_mod.apply_session_update(s, {
								sessionUpdate = "tool_call_update",
								toolCallId = cid,
								status = st,
								content = {
									{ type = "content", content = { type = "text", text = out_txt } },
								},
							}, cx)
						end
					end
				end
			end
		end
	end

	state_mod.finish_assistant_turn(s, nil)
	s.is_replaying = prev_replaying

	if last_ctx_used > 0 and s.usage_used == 0 then
		s.usage_used = last_ctx_used
		if s.usage_size <= 0 then
			local mopt = state_mod.get_config_option(s, "model")
			s.usage_size = pricing.context_for_model(if mopt then mopt.currentValue else nil)
		end
	end
	if total_cost > 0 and s.session_cost_usd == 0 then
		s.session_cost_usd = total_cost
		s.session_input_tokens = total_in
		s.session_cached_tokens = total_cached
		s.session_output_tokens = total_out
	end

	return #s.turns
end

return M
