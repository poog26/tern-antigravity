--!strict
-- Local equivalent public API pricing estimator & OMP-style context breakdown analyzer.
-- Purely local math from ACP-reported token usage + transcript lengths (no extra API calls).

local M = {}

export type ModelRates = {
	input: number, -- USD per 1M uncached input tokens
	cached: number, -- USD per 1M cached input tokens
	output: number, -- USD per 1M output/thinking tokens
	tier: string,
}

export type TurnCostEstimate = {
	cost_usd: number,
	input_tokens: number,
	cached_tokens: number,
	output_tokens: number,
}

export type ContextRow = {
	id: string,
	label: string,
	tokens: number,
	pct: number,
	color_role: string, -- "accent" | "muted" | "ok" | "warn" | "info" | "text" | "buffer" | "free"
	indent: boolean?,
}

export type ContextBreakdown = {
	used: number,
	size: number,
	pct: number,
	compact_at: number,
	compact_left: number,
	rows: { ContextRow },
	parts: { { value: number, themeToken: string } },
}

--- Infers a sensible default context window size (tokens) before the first live `usage_update`.
function M.context_for_model(model_id: string?): number
	local m = string.lower(model_id or "")
	if string.find(m, "claude", 1, true) then
		return 200000
	elseif string.find(m, "gpt-oss", 1, true) then
		return 131072
	end
	return 1048576
end

--- Public list-price equivalent rates (USD per 1M tokens) for subscription-backed estimation.
function M.rates_for_model(model_id: string?, context_tokens: number?): ModelRates
	local m = string.lower(model_id or "")
	local long_ctx = (context_tokens or 0) > 200000

	if string.find(m, "flash-lite", 1, true) or string.match(m, "[%-_/]lite") ~= nil then
		return { input = 0.10, cached = 0.025, output = 0.40, tier = "Flash-Lite equiv." }
	elseif string.find(m, "hydrogen", 1, true) then
		return { input = 0.15, cached = 0.03, output = 0.60, tier = "Gemini Hydrogen equiv." }
	elseif string.find(m, "carbon", 1, true) then
		return { input = 0.30, cached = 0.075, output = 2.50, tier = "Gemini Carbon equiv." }
	elseif string.find(m, "helium", 1, true) then
		return { input = 0.50, cached = 0.05, output = 3.00, tier = "Gemini Helium equiv." }
	elseif string.find(m, "flash", 1, true) then
		return { input = 0.30, cached = 0.075, output = 2.50, tier = "Flash equiv." }
	elseif string.find(m, "opus", 1, true) then
		if long_ctx then
			return { input = 10.00, cached = 1.00, output = 37.50, tier = "Opus >200K equiv." }
		end
		return { input = 5.00, cached = 0.50, output = 25.00, tier = "Opus equiv." }
	elseif string.find(m, "sonnet", 1, true) then
		if long_ctx then
			return { input = 6.00, cached = 0.60, output = 22.50, tier = "Sonnet >200K equiv." }
		end
		return { input = 3.00, cached = 0.30, output = 15.00, tier = "Sonnet equiv." }
	elseif string.find(m, "haiku", 1, true) then
		return { input = 1.00, cached = 0.10, output = 5.00, tier = "Haiku equiv." }
	elseif string.find(m, "gpt-oss", 1, true) then
		return { input = 0.15, cached = 0.04, output = 0.60, tier = "GPT-OSS equiv." }
	elseif string.find(m, "gpt", 1, true) or string.find(m, "codex", 1, true) then
		return { input = 2.50, cached = 0.625, output = 10.00, tier = "GPT equiv." }
	elseif string.find(m, "orchestrator", 1, true) then
		if long_ctx then
			return { input = 2.50, cached = 0.25, output = 15.00, tier = "Orchestrator >200K equiv." }
		end
		return { input = 1.25, cached = 0.125, output = 10.00, tier = "Orchestrator equiv." }
	elseif string.find(m, "neon", 1, true) then
		if long_ctx then
			return { input = 2.50, cached = 0.25, output = 15.00, tier = "Gemini Neon >200K equiv." }
		end
		return { input = 1.25, cached = 0.125, output = 10.00, tier = "Gemini Neon equiv." }
	end

	-- Gemini Pro family (standard Gemini Pro public pricing)
	if long_ctx then
		return { input = 2.50, cached = 0.25, output = 15.00, tier = "Gemini Pro >200K equiv." }
	end
	return { input = 1.25, cached = 0.125, output = 10.00, tier = "Gemini Pro equiv." }
end

--- Estimates equivalent API cost for a completed turn or live usage update.
function M.estimate_turn_cost(
	model_id: string?,
	prev_used: number,
	new_used: number,
	output_chars: number,
	thought_chars: number,
	server_cost: number?
): TurnCostEstimate
	local est_out = math.max(0, math.floor((output_chars + thought_chars) / 4 + 0.5))
	local cached = math.max(0, math.min(prev_used, new_used))
	local delta = math.max(0, new_used - prev_used)
	local uncached_in = math.max(0, delta - est_out)
	-- If this is the first turn in a fresh session and usage_update jumped, count prompt input properly
	if prev_used == 0 and new_used > 0 then
		cached = 0
		uncached_in = math.max(0, new_used - est_out)
	end

	if type(server_cost) == "number" and server_cost >= 0 then
		return {
			cost_usd = server_cost,
			input_tokens = uncached_in,
			cached_tokens = cached,
			output_tokens = est_out,
		}
	end

	local rates = M.rates_for_model(model_id, new_used)
	local cost = (uncached_in / 1000000) * rates.input
		+ (cached / 1000000) * rates.cached
		+ (est_out / 1000000) * rates.output

	return {
		cost_usd = cost,
		input_tokens = uncached_in,
		cached_tokens = cached,
		output_tokens = est_out,
	}
end

function M.format_cost(usd: number): string
	if usd <= 0 then
		return "0.00"
	elseif usd < 0.01 then
		return string.format("%.3f", usd)
	elseif usd < 10 then
		return string.format("%.2f", usd)
	else
		return string.format("%.1f", usd)
	end
end

local function approx_tokens(chars: number): number
	if chars <= 0 then
		return 0
	end
	return math.max(1, math.floor(chars / 4 + 0.5))
end

--- Builds an OMP-inspired proportional context breakdown from live state.
function M.build_context_breakdown(
	used: number,
	size: number,
	turns: { any },
	num_commands: number,
	agents_md_bytes: number,
	auto_compact_tokens: number?,
	fallback_size: number?
): ContextBreakdown
	local safe_size = math.max(1, if size > 0 then size else (fallback_size or 1048576))
	local safe_used = math.max(0, math.min(used, safe_size))
	local default_compact = math.floor(safe_size * 0.90)
	local compact_threshold = if auto_compact_tokens and auto_compact_tokens > 0
		then math.min(auto_compact_tokens, default_compact)
		else default_compact
	local compact_buf = math.max(0, safe_size - compact_threshold)
	local compact_left = math.max(0, compact_threshold - safe_used)

	-- Measure raw character shares across transcript components
	local user_chars = 0
	local asst_chars = 0
	local thought_chars = 0
	local tool_call_chars = 0
	local tool_out_chars = 0
	local per_tool_chars: { [string]: number } = {}

	for _, t in ipairs(turns) do
		if t.role == "user" then
			user_chars += #(t.text or "")
		elseif t.role == "assistant" then
			asst_chars += #(t.text or "")
			if type(t.parts) == "table" then
				for _, p in ipairs(t.parts) do
					if p.kind == "thought" then
						thought_chars += #(p.text or "")
					elseif p.kind == "tool" and p.tool then
						local tc = p.tool
						local in_len = #(tc.title or "") + #(tc.target or "")
						if type(tc.raw_input) == "string" then
							in_len += #tc.raw_input
						end
						tool_call_chars += math.max(40, in_len)
						local out_len = 0
						if type(tc.contents) == "table" then
							for _, c in ipairs(tc.contents) do
								if c.text then
									out_len += #c.text
								elseif c.new_text then
									out_len += #(c.old_text or "") + #c.new_text
								end
							end
						end
						tool_out_chars += out_len
						if out_len > 0 then
							local tname = string.lower(tc.name or tc.kind or "tool")
							per_tool_chars[tname] = (per_tool_chars[tname] or 0) + out_len
						end
					end
				end
			end
		end
	end

	local raw_instr = approx_tokens(agents_md_bytes)
	local raw_skills = num_commands * 38 -- ~38 tokens per advertised skill/command summary
	local raw_user = approx_tokens(user_chars)
	local raw_asst = approx_tokens(asst_chars)
	local raw_thought = approx_tokens(thought_chars)
	local raw_tool_calls = approx_tokens(tool_call_chars)
	local raw_tool_out = approx_tokens(tool_out_chars)

	-- Compute residual system prompt / built-in tools overhead when usage_used > measured sum,
	-- or proportionally scale down to fit safe_used if measured > safe_used.
	local measured_sum = raw_instr + raw_skills + raw_user + raw_asst + raw_thought + raw_tool_calls + raw_tool_out
	local sys_toks = 0
	local scale = 1.0

	if safe_used == 0 then
		-- Fresh session before first turn: show baseline static estimates without inflating used
		sys_toks = 0
		raw_instr = 0
		raw_skills = 0
	elseif measured_sum < safe_used then
		sys_toks = safe_used - measured_sum
	elseif measured_sum > 0 then
		scale = (safe_used * 0.88) / measured_sum
		sys_toks = math.max(0, safe_used - math.floor(measured_sum * scale))
	end

	local function scaled(v: number): number
		return math.floor(v * scale + 0.5)
	end

	local instr_toks = scaled(raw_instr)
	local skills_toks = scaled(raw_skills)
	local user_toks = scaled(raw_user)
	local asst_toks = scaled(raw_asst)
	local thought_toks = scaled(raw_thought)
	local tc_toks = scaled(raw_tool_calls)
	local to_toks = scaled(raw_tool_out)

	local function pct_of(toks: number): number
		return (toks / safe_size) * 100
	end

	local rows: { ContextRow } = {
		{ id = "sys", label = "System Prompt & Built-in Tools", tokens = sys_toks, pct = pct_of(sys_toks), color_role = "accent" },
		{ id = "instr", label = "Instruction Files (AGENTS.md)", tokens = instr_toks, pct = pct_of(instr_toks), color_role = "muted" },
		{ id = "skills", label = "Skills & Commands", tokens = skills_toks, pct = pct_of(skills_toks), color_role = "ok" },
		{ id = "user", label = "User Messages", tokens = user_toks, pct = pct_of(user_toks), color_role = "info" },
		{ id = "asst", label = "Assistant Messages", tokens = asst_toks, pct = pct_of(asst_toks), color_role = "text" },
		{ id = "thought", label = "Assistant Thinking", tokens = thought_toks, pct = pct_of(thought_toks), color_role = "accent" },
		{ id = "tcalls", label = "Tool Calls", tokens = tc_toks, pct = pct_of(tc_toks), color_role = "warn" },
		{ id = "tout", label = "Tool Output", tokens = to_toks, pct = pct_of(to_toks), color_role = "muted" },
	}

	-- Add top per-tool sub-rows under Tool Output
	if to_toks > 0 then
		local sub_list: { { name: string, toks: number } } = {}
		for k, ch in pairs(per_tool_chars) do
			table.insert(sub_list, { name = k, toks = scaled(approx_tokens(ch)) })
		end
		table.sort(sub_list, function(a, b)
			return a.toks > b.toks
		end)
		for i = 1, math.min(4, #sub_list) do
			local sub = sub_list[i]
			if sub.toks > 0 then
				table.insert(rows, {
					id = "tout_" .. sub.name,
					label = sub.name,
					tokens = sub.toks,
					pct = pct_of(sub.toks),
					color_role = "muted",
					indent = true,
				})
			end
		end
	end

	local buf_pct_int = math.floor((compact_buf / safe_size) * 100 + 0.5)
	table.insert(rows, {
		id = "buffer",
		label = string.format("Auto-Compact Reserve (%d%%)", buf_pct_int),
		tokens = compact_buf,
		pct = pct_of(compact_buf),
		color_role = "buffer",
	})
	table.insert(rows, {
		id = "free",
		label = "Free Space",
		tokens = compact_left,
		pct = pct_of(compact_left),
		color_role = "free",
	})

	-- Stacked proportional parts for the visual bar
	local parts: { { value: number, themeToken: string } } = {}
	local function add_part(toks: number, token: string)
		if toks > 0 then
			table.insert(parts, { value = toks / safe_size, themeToken = token })
		end
	end
	add_part(sys_toks, "accent")
	add_part(instr_toks, "muted")
	add_part(skills_toks, "ok")
	add_part(user_toks + asst_toks + thought_toks, "info")
	add_part(tc_toks + to_toks, "warn")

	return {
		used = safe_used,
		size = safe_size,
		pct = math.min(100, math.floor((safe_used / safe_size) * 100 + 0.5)),
		compact_at = compact_threshold,
		compact_left = compact_left,
		rows = rows,
		parts = parts,
	}
end

return M
