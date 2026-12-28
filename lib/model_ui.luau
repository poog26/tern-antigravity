--!strict
-- The model catalogue and OMP's model picker: Tern's native `picker` node anchored to the composer, with the
-- provider rail, Recent group, ctx/price columns and the thinking-level strip. `/model`, `/switch` and Alt+P
-- all open it, as in OMP.

local composer_edit = require("./composer_edit")
local pricing = require("./pricing")
local state_mod = require("./state")
local util = require("./util")

local ui = tern.ui

local M = {}

export type ModelEntry = {
	value: string,
	name: string,
	provider_id: string,
	provider_label: string,
	provider_icon: string,
	provider_short: string,
	context_tokens: number,
	tags: { string },
	efforts: { { value: string, label: string } },
	reasoning: boolean,
	vision: boolean,
	price_short: string,
	price_dot: string,
	price_detail: string,
	tier: string,
	is_current: boolean,
	is_default: boolean,
}


local EFFORT_ORDER: { { id: string, label: string } } = {
	{ id = "minimal", label = "Minimal" },
	{ id = "low", label = "Low" },
	{ id = "medium", label = "Medium" },
	{ id = "high", label = "High" },
	{ id = "xhigh", label = "Extra" },
	{ id = "max", label = "Max" },
}

local function normalize_effort_id(raw: string): string
	local v = string.lower(raw)
	if v == "extra" or v == "x-high" or v == "extra_high" then
		return "xhigh"
	end
	return v
end

local function effort_rank(id: string): number
	local norm = normalize_effort_id(id)
	for i, e in ipairs(EFFORT_ORDER) do
		if e.id == norm then
			return i
		end
	end
	return 3
end


local function format_price_num(n: number): string
	if n == math.floor(n) then
		return string.format("%d", n)
	elseif math.abs(n * 10 - math.floor(n * 10 + 0.5)) < 0.01 then
		return string.format("%.1f", n)
	end
	return string.format("%.2f", n)
end

local function classify_provider(model_id: string): (string, string, string, string)
	local m = string.lower(model_id)
	if string.find(m, "claude", 1, true) then
		return "anthropic", "Anthropic", "provider-anthropic", "AN"
	elseif
		string.find(m, "gpt", 1, true)
		or string.find(m, "codex", 1, true)
		or string.match(m, "^o[134][%-%._]?") ~= nil
		or string.match(m, "[%-_/]o[134][%-%._]?") ~= nil
	then
		return "openai", "OpenAI / OSS", "provider-openai", "OA"
	end
	return "google", "Google", "provider-google-antigravity", "GO"
end

--- Returns the best known context window size for `model_id` (preferring live observed `usage_size`).
function M.context_for_model(s: state_mod.ChatState, model_id: string?): number
	local mid = model_id or ""
	if mid ~= "" and s.model_context_sizes and s.model_context_sizes[mid] and s.model_context_sizes[mid] > 0 then
		return s.model_context_sizes[mid]
	end
	local cur_opt = state_mod.get_config_option(s, "model")
	if cur_opt and cur_opt.currentValue == mid and s.usage_size > 0 then
		return s.usage_size
	end
	return pricing.context_for_model(mid)
end

local function infer_tags(model_id: string, name: string): { string }
	local m = string.lower(model_id .. " " .. name)
	local tags: { string } = {}
	if string.find(m, "orchestrator", 1, true) then
		table.insert(tags, "orchestrator")
		table.insert(tags, "reasoning")
	elseif
		string.find(m, "carbon", 1, true)
		or string.find(m, "helium", 1, true)
		or string.find(m, "hydrogen", 1, true)
		or string.find(m, "flash", 1, true)
		or string.match(m, "[%-_/ ]lite") ~= nil
		or string.find(m, "haiku", 1, true)
	then
		table.insert(tags, "fast")
		table.insert(tags, "reasoning")
	else
		table.insert(tags, "flagship")
		table.insert(tags, "reasoning")
	end
	return tags
end

local function has_tag(tags: { string }, target: string): boolean
	for _, t in ipairs(tags) do
		if t == target then
			return true
		end
	end
	return false
end

--- Discovers supported thinking levels for a base model using `s.available_models` when present.
function M.efforts_for_model(s: state_mod.ChatState, model_value: string): { { value: string, label: string } }
	local found: { [string]: boolean } = {}
	local prefix = string.lower(model_value) .. "-"
	for _, am in ipairs(s.available_models) do
		local aid = string.lower(am.modelId)
		if string.sub(aid, 1, #prefix) == prefix then
			local suffix = normalize_effort_id(string.sub(aid, #prefix + 1))
			found[suffix] = true
		end
	end

	local list: { { value: string, label: string } } = {}
	for _, e in ipairs(EFFORT_ORDER) do
		if found[e.id] then
			table.insert(list, { value = e.id, label = e.label })
		end
	end
	if #list > 0 then
		return list
	end

	-- Model-family fallback when `available_models` hasn't enumerated effort variants (or after session/resume)
	local m = string.lower(model_value)
	if string.find(m, "orchestrator", 1, true) or string.find(m, "gpt-oss", 1, true) then
		return {}
	end
	if string.find(m, "neon", 1, true) or string.find(m, "helium", 1, true) or string.find(m, "hydrogen", 1, true) then
		return {
			{ value = "low", label = "Low" },
			{ value = "medium", label = "Medium" },
			{ value = "high", label = "High" },
			{ value = "xhigh", label = "Extra" },
		}
	end
	if string.find(m, "carbon", 1, true) or string.find(m, "claude", 1, true) then
		return {
			{ value = "low", label = "Low" },
			{ value = "medium", label = "Medium" },
			{ value = "high", label = "High" },
		}
	end
	local topt = state_mod.get_config_option(s, "thought_level")
	if topt and #topt.options > 0 then
		for _, ch in ipairs(topt.options) do
			table.insert(list, { value = ch.value, label = ch.name })
		end
	end
	return list
end

--- Resolves `desired` thinking level against `entry.efforts`, clamping to the nearest supported rank.
function M.resolve_effort(s: state_mod.ChatState, entry: ModelEntry, desired: string?): string?
	if #entry.efforts == 0 then
		return nil
	end
	local topt = state_mod.get_config_option(s, "thought_level")
	local target = desired
	if not target or target == "" then
		target = if topt and topt.currentValue ~= "" then topt.currentValue else entry.efforts[#entry.efforts].value
	end
	local norm_target = normalize_effort_id(target)
	for _, eff in ipairs(entry.efforts) do
		if normalize_effort_id(eff.value) == norm_target then
			return eff.value
		end
	end
	-- Clamp to the nearest supported effort rank (e.g., xhigh -> high when moving from Neon to Carbon/Claude)
	local want_r = effort_rank(norm_target)
	local best = entry.efforts[#entry.efforts].value
	local best_dist = 999
	for _, eff in ipairs(entry.efforts) do
		local d = math.abs(effort_rank(eff.value) - want_r)
		if d < best_dist then
			best_dist = d
			best = eff.value
		end
	end
	return best
end

function M.all_models(s: state_mod.ChatState): { ModelEntry }
	local opt = state_mod.get_config_option(s, "model")
	if not opt then
		return {}
	end
	local cur_val = opt.currentValue
	local def_val = s.prefs.default_model
	local out: { ModelEntry } = {}

	for _, ch in ipairs(opt.options) do
		local pid, plabel, picon, pshort = classify_provider(ch.value)
		local ctx = M.context_for_model(s, ch.value)
		local rates = pricing.rates_for_model(ch.value, 0)
		local efforts = M.efforts_for_model(s, ch.value)
		local tags = infer_tags(ch.value, ch.name)
		local price_short = "$" .. format_price_num(rates.input) .. "–" .. format_price_num(rates.output)
		local price_dot = "$" .. format_price_num(rates.input) .. "·" .. format_price_num(rates.output)
		local price_detail = string.format(
			"$%s in · $%s out · $%s cache per 1M",
			format_price_num(rates.input),
			format_price_num(rates.output),
			format_price_num(rates.cached)
		)
		local vision = not string.find(string.lower(ch.value), "gpt-oss", 1, true)
		table.insert(out, {
			value = ch.value,
			name = ch.name,
			provider_id = pid,
			provider_label = plabel,
			provider_icon = picon,
			provider_short = pshort,
			context_tokens = ctx,
			tags = tags,
			efforts = efforts,
			reasoning = true,
			vision = vision,
			price_short = price_short,
			price_dot = price_dot,
			price_detail = price_detail,
			tier = rates.tier,
			is_current = (ch.value == cur_val),
			is_default = (def_val ~= "" and ch.value == def_val),
		})
	end
	return out
end


local SWITCHER_COLUMNS = {
	{ id = "ctx", head = "Ctx", format = "num", priority = 1 },
	{ id = "price", head = "$/M", format = "price", priority = 2 },
}

local function switcher_mark(entry: ModelEntry): { [string]: any }
	return {
		text = entry.provider_short,
		seed = entry.provider_id,
		icon = entry.provider_icon,
	}
end

local function scopes_from_all(all: { ModelEntry }): { { id: string, label: string, mark: { [string]: any }, count: number } }
	local counts: { [string]: number } = {}
	local order: { { id: string, label: string, mark: { [string]: any } } } = {}
	local seen: { [string]: boolean } = {}
	for _, e in ipairs(all) do
		counts[e.provider_id] = (counts[e.provider_id] or 0) + 1
		if not seen[e.provider_id] then
			seen[e.provider_id] = true
			table.insert(order, {
				id = e.provider_id,
				label = e.provider_label,
				mark = switcher_mark(e),
			})
		end
	end
	local out: { { id: string, label: string, mark: { [string]: any }, count: number } } = {}
	for _, p in ipairs(order) do
		table.insert(out, {
			id = p.id,
			label = p.label,
			mark = p.mark,
			count = counts[p.id] or 0,
		})
	end
	return out
end

--- Returns provider scopes for the `/switch` left vertical icon rail.
function M.switcher_scopes(s: state_mod.ChatState): { { id: string, label: string, mark: { [string]: any }, count: number } }
	return scopes_from_all(M.all_models(s))
end

local function entries_from_all(s: state_mod.ChatState, all: { ModelEntry }): ({ ModelEntry }, { ModelEntry }, boolean)
	local raw_q = util.trim(s.overlay_filter or "")
	local is_role = string.sub(raw_q, 1, 1) == "@"
	local scope = s.switch_scope or "all"

	local recent_rank: { [string]: number } = {}
	for idx, mid in ipairs(s.recent_models or {}) do
		recent_rank[mid] = idx
	end
	-- Always ensure the active model appears in Recent
	for _, e in ipairs(all) do
		if e.is_current and not recent_rank[e.value] then
			recent_rank[e.value] = 0
		end
	end

	local role_q = if is_role then string.lower(string.sub(raw_q, 2)) else ""

	local matched: { { entry: ModelEntry, score: number, idx: number } } = {}
	for idx, e in ipairs(all) do
		local ok = true
		local sc = 0
		if not is_role and scope ~= "all" and scope ~= "" then
			ok = (e.provider_id == scope)
		end
		if ok then
			if is_role then
				local role_hay = table.concat(e.tags, " ") .. (if e.is_default then " default" else "") .. (if e.is_current then " current" else "")
				if role_q ~= "" then
					local s_val = util.fuzzy_score(role_hay, role_q)
					ok = s_val ~= nil
					sc = s_val or 0
				else
					ok = e.is_default or has_tag(e.tags, "flagship") or has_tag(e.tags, "fast") or has_tag(e.tags, "orchestrator")
				end
			elseif raw_q ~= "" then
				local hay = e.name .. " " .. e.value .. " " .. e.provider_label .. " " .. table.concat(e.tags, " ")
				local s_val = util.fuzzy_score(hay, raw_q)
				ok = s_val ~= nil
				sc = s_val or 0
			end
		end
		if ok then
			table.insert(matched, { entry = e, score = sc, idx = idx })
		end
	end

	local has_query = (not is_role and raw_q ~= "") or (is_role and role_q ~= "")

	-- Split into Recent and Rest, ranking by fuzzy score when searching
	local recent_scored: { { entry: ModelEntry, score: number, idx: number } } = {}
	local rest_scored: { { entry: ModelEntry, score: number, idx: number } } = {}
	for _, m in ipairs(matched) do
		if recent_rank[m.entry.value] ~= nil then
			table.insert(recent_scored, m)
		else
			table.insert(rest_scored, m)
		end
	end
	if has_query then
		local function by_score(a: { entry: ModelEntry, score: number, idx: number }, b: { entry: ModelEntry, score: number, idx: number })
			if a.score ~= b.score then
				return a.score > b.score
			end
			return a.idx < b.idx
		end
		table.sort(recent_scored, by_score)
		table.sort(rest_scored, by_score)
	else
		table.sort(recent_scored, function(a, b)
			return (recent_rank[a.entry.value] or 999) < (recent_rank[b.entry.value] or 999)
		end)
	end

	local recent: { ModelEntry } = {}
	for _, m in ipairs(recent_scored) do
		table.insert(recent, m.entry)
	end
	local rest: { ModelEntry } = {}
	for _, m in ipairs(rest_scored) do
		table.insert(rest, m.entry)
	end

	return recent, rest, is_role
end

--- Returns filtered model entries for the `/switch` quick switcher (supports `@role` queries & provider rail scope).
function M.switcher_entries(s: state_mod.ChatState): ({ ModelEntry }, { ModelEntry }, boolean)
	return entries_from_all(s, M.all_models(s))
end

function M.switcher_flat(s: state_mod.ChatState): { ModelEntry }
	local recent, rest = M.switcher_entries(s)
	local flat: { ModelEntry } = {}
	for _, e in ipairs(recent) do
		table.insert(flat, e)
	end
	for _, e in ipairs(rest) do
		table.insert(flat, e)
	end
	return flat
end

function M.switcher_selected_entry(s: state_mod.ChatState): ModelEntry?
	local flat = M.switcher_flat(s)
	if #flat == 0 then
		return nil
	end
	if s.switch_selected_id and s.switch_selected_id ~= "" then
		for _, e in ipairs(flat) do
			if e.value == s.switch_selected_id then
				return e
			end
		end
	end
	local idx = math.clamp(s.overlay_index, 1, #flat)
	return flat[idx]
end

--- Renders Tern's native OMP floating `/switch` quick switcher anchored directly above the composer.
function M.render_switcher(s: state_mod.ChatState): Node
	local all = M.all_models(s)
	local recent, rest, is_role = entries_from_all(s, all)
	local flat: { ModelEntry } = {}
	for _, e in ipairs(recent) do
		table.insert(flat, e)
	end
	for _, e in ipairs(rest) do
		table.insert(flat, e)
	end

	-- Resolve selected entry
	local selected: ModelEntry? = nil
	if s.switch_selected_id and s.switch_selected_id ~= "" then
		for _, e in ipairs(flat) do
			if e.value == s.switch_selected_id then
				selected = e
				break
			end
		end
	end
	if not selected and #flat > 0 then
		selected = flat[math.clamp(s.overlay_index, 1, #flat)]
	end

	local cur_id = ""
	for _, e in ipairs(all) do
		if e.is_current then
			cur_id = e.value
			break
		end
	end

	-- Build native Tern `picker` item descriptors matching OMP's `#ce()` format 1:1
	local items: { any } = {}
	for _, e in ipairs(all) do
		-- OMP's role chips: lit for roles the model holds (here: the pinned startup default), dim for fits.
		local chips: { any } = {}
		if e.is_default then
			table.insert(chips, { text = "default", on = true })
		end
		if has_tag(e.tags, "fast") then
			table.insert(chips, { text = "fast", on = false, auto = true })
		elseif has_tag(e.tags, "orchestrator") then
			table.insert(chips, { text = "orch", on = false, auto = true })
		elseif has_tag(e.tags, "flagship") then
			table.insert(chips, { text = "flagship", on = false, auto = true })
		end
		local item: { [string]: any } = {
			id = e.value,
			label = e.name,
			mark = switcher_mark(e),
			mono = true,
			title = e.provider_label .. " · " .. e.price_detail,
			facts = {
				ctx = e.context_tokens,
				price = e.price_dot,
			},
		}
		if #chips > 0 then
			item.chips = chips
		end
		table.insert(items, item)
	end

	-- Build grouped `order` array (Recent N, then All/Matches)
	local order: { any } = {}
	local q_trimmed = util.trim(s.overlay_filter or "")
	if is_role then
		for _, e in ipairs(flat) do
			table.insert(order, e.value)
		end
	else
		if #recent > 0 then
			table.insert(order, { group = "recent", label = "Recent", count = #recent })
			for _, e in ipairs(recent) do
				table.insert(order, e.value)
			end
		end
		if #rest > 0 then
			if #recent > 0 then
				table.insert(order, {
					group = "rest",
					label = if q_trimmed ~= "" then "Matches" else "All",
					count = #rest,
				})
			end
			for _, e in ipairs(rest) do
				table.insert(order, e.value)
			end
		end
	end

	-- Build bottom glowing Thinking level strip (matches OMP's `#A()` 1:1!)
	local level_prop: { [string]: any }? = nil
	if selected then
		if #selected.efforts > 0 then
			local steps: { { id: string, label: string } } = {}
			local active_val = M.resolve_effort(s, selected, s.model_selected_thought) or selected.efforts[#selected.efforts].value
			for _, eff in ipairs(selected.efforts) do
				table.insert(steps, { id = eff.value, label = string.lower(eff.label) })
			end
			level_prop = {
				label = "Thinking",
				steps = steps,
				value = active_val,
				detail = selected.provider_label,
				icon = "brain",
				keys = { "left", "right" },
			}
		else
			level_prop = {
				label = "Thinking",
				steps = { { id = "fixed", label = "fixed" } },
				value = "fixed",
				detail = selected.provider_label,
				icon = "brain",
				disabled = "Fixed thinking level",
			}
		end
	end

	local scopes = scopes_from_all(all)
	local filter_cur = math.clamp(s.overlay_filter_cursor or #s.overlay_filter, 0, #s.overlay_filter)
	local props: { [string]: any } = {
		key = "switch_picker",
		icon = "cpu",
		noun = if is_role then "roles" else "models",
		size = "md",
		anchor = "composer",
		search = "list",
		density = "snug",
		layout = "rows",
		preview = "none",
		placeholder = "Search, @ for roles…",
		query = s.overlay_filter,
		cursor = composer_edit.byte_to_utf16(s.overlay_filter, filter_cur),
		columns = SWITCHER_COLUMNS,
		items = tern.json.array(items),
		order = tern.json.array(order),
		selected = if selected then selected.value else nil,
		current = if cur_id ~= "" then tern.json.array({ cur_id }) else nil,
		total = #all,
		empty = if is_role then "No matching roles" else "No models available",
	}
	if not is_role and #scopes > 1 then
		props.scopes = tern.json.array(scopes)
		props.scope = if s.switch_scope ~= "all" then s.switch_scope else nil
		props.scopeStyle = "rail"
	end
	if level_prop then
		props.level = level_prop
	end
	if selected then
		-- OMP's head action slot: pin the highlighted model as the startup default (and unpin).
		props.actions = tern.json.array({
			{ head = true, id = "pin_default", icon = "pin", label = "Default", on = selected.is_default },
		})
	end

	return ui.node("picker", props)
end

return M
