--!strict
-- OMP-grade UTF-8 composer text editing, word-boundary operations, inline @query detection,
-- and positional [Image #N] segment parser.

local M = {}

local function is_utf8_cont(b: number?): boolean
	return b ~= nil and b >= 0x80 and b < 0xC0
end

local function char_class(ch: string): number
	if ch == "" then
		return 0
	end
	if ch == "\n" or ch == "\r" then
		return 1 -- newline
	elseif string.match(ch, "^%s$") then
		return 2 -- whitespace
	elseif string.match(ch, "^[%w_]$") or (string.byte(ch, 1) or 0) >= 0x80 then
		return 3 -- word / unicode
	end
	return 4 -- punctuation
end

--- Step back one UTF-8 character from byte offset `cursor` (0-based).
function M.prev_char(text: string, cursor: number): number
	local c = math.clamp(cursor, 0, #text)
	if c <= 0 then
		return 0
	end
	local p = c - 1
	while p > 0 and is_utf8_cont(string.byte(text, p + 1)) do
		p -= 1
	end
	return p
end

--- Step forward one UTF-8 character from byte offset `cursor` (0-based).
function M.next_char(text: string, cursor: number): number
	local len = #text
	local c = math.clamp(cursor, 0, len)
	if c >= len then
		return len
	end
	local n = c + 1
	while n < len and is_utf8_cont(string.byte(text, n + 1)) do
		n += 1
	end
	return n
end

--- Jump back one word boundary (standard Ctrl+Left / Ctrl+Backspace behavior).
function M.prev_word(text: string, cursor: number): number
	local p = math.clamp(cursor, 0, #text)
	if p <= 0 then
		return 0
	end

	-- If sitting right after a positional `[Image #N]` token, treat the entire token as one unit!
	local before = string.sub(text, 1, p)
	local img_s = string.match(before, "()%[Image #%d+%]$")
	if img_s then
		return (img_s :: number) - 1
	end

	-- 1. If immediately preceded by a single newline, stop after deleting/crossing that newline
	local prev = M.prev_char(text, p)
	if string.sub(text, prev + 1, p) == "\n" then
		return prev
	end

	-- 2. Skip horizontal whitespace right before cursor
	while p > 0 do
		local q = M.prev_char(text, p)
		local ch = string.sub(text, q + 1, p)
		if char_class(ch) == 2 then
			p = q
		else
			break
		end
	end
	if p <= 0 then
		return 0
	end

	-- Check again if skipping spaces landed at the end of `[Image #N]`
	local before2 = string.sub(text, 1, p)
	local img_s2 = string.match(before2, "()%[Image #%d+%]$")
	if img_s2 then
		return (img_s2 :: number) - 1
	end

	-- 3. Consume contiguous run of the same class (word chars OR punctuation)
	local first_q = M.prev_char(text, p)
	local target_cls = char_class(string.sub(text, first_q + 1, p))
	if target_cls == 1 then
		return p -- don't cross newline after whitespace
	end
	p = first_q
	while p > 0 do
		local q = M.prev_char(text, p)
		local ch = string.sub(text, q + 1, p)
		if char_class(ch) == target_cls then
			p = q
		else
			break
		end
	end
	return p
end

--- Jump forward one word boundary (standard Ctrl+Right / Ctrl+Delete behavior).
function M.next_word(text: string, cursor: number): number
	local len = #text
	local p = math.clamp(cursor, 0, len)
	if p >= len then
		return len
	end

	-- Treat `[Image #N]` at cursor as one atomic unit
	local after = string.sub(text, p + 1)
	local img_end = string.match(after, "^%[Image #%d+%]()")
	if img_end then
		return p + (img_end :: number) - 1
	end

	local nxt = M.next_char(text, p)
	if string.sub(text, p + 1, nxt) == "\n" then
		return nxt
	end

	local start_cls = char_class(string.sub(text, p + 1, nxt))
	p = nxt
	if start_cls == 3 or start_cls == 4 then
		while p < len do
			local q = M.next_char(text, p)
			if char_class(string.sub(text, p + 1, q)) == start_cls then
				p = q
			else
				break
			end
		end
	end
	-- Skip trailing horizontal spaces after the word
	while p < len do
		local q = M.next_char(text, p)
		if char_class(string.sub(text, p + 1, q)) == 2 then
			p = q
		else
			break
		end
	end
	return p
end

function M.line_start(text: string, cursor: number): number
	local p = math.clamp(cursor, 0, #text)
	while p > 0 do
		if string.byte(text, p) == 10 then -- '\n'
			return p
		end
		p -= 1
	end
	return 0
end

function M.line_end(text: string, cursor: number): number
	local len = #text
	local p = math.clamp(cursor, 0, len)
	while p < len do
		if string.byte(text, p + 1) == 10 then -- '\n'
			return p
		end
		p += 1
	end
	return len
end

function M.insert(text: string, cursor: number, ins: string): (string, number)
	local c = math.clamp(cursor, 0, #text)
	return string.sub(text, 1, c) .. ins .. string.sub(text, c + 1), c + #ins
end

function M.delete_back_char(text: string, cursor: number): (string, number)
	local c = math.clamp(cursor, 0, #text)
	if c <= 0 then
		return text, 0
	end
	-- Backspacing right after `[Image #N]` deletes the whole positional token cleanly!
	local before = string.sub(text, 1, c)
	local img_s = string.match(before, "()%[Image #%d+%]$")
	local prev = if img_s then ((img_s :: number) - 1) else M.prev_char(text, c)
	return string.sub(text, 1, prev) .. string.sub(text, c + 1), prev
end

function M.delete_back_word(text: string, cursor: number): (string, number)
	local c = math.clamp(cursor, 0, #text)
	if c <= 0 then
		return text, 0
	end
	local prev = M.prev_word(text, c)
	return string.sub(text, 1, prev) .. string.sub(text, c + 1), prev
end

function M.delete_fwd_char(text: string, cursor: number): (string, number)
	local c = math.clamp(cursor, 0, #text)
	if c >= #text then
		return text, c
	end
	local after = string.sub(text, c + 1)
	local img_end = string.match(after, "^%[Image #%d+%]()")
	local nxt = if img_end then (c + (img_end :: number) - 1) else M.next_char(text, c)
	return string.sub(text, 1, c) .. string.sub(text, nxt + 1), c
end

function M.delete_fwd_word(text: string, cursor: number): (string, number)
	local c = math.clamp(cursor, 0, #text)
	if c >= #text then
		return text, c
	end
	local nxt = M.next_word(text, c)
	return string.sub(text, 1, c) .. string.sub(text, nxt + 1), c
end

function M.kill_to_line_start(text: string, cursor: number): (string, number)
	local c = math.clamp(cursor, 0, #text)
	local ls = M.line_start(text, c)
	return string.sub(text, 1, ls) .. string.sub(text, c + 1), ls
end

function M.kill_to_line_end(text: string, cursor: number): (string, number)
	local c = math.clamp(cursor, 0, #text)
	local le = M.line_end(text, c)
	return string.sub(text, 1, c) .. string.sub(text, le + 1), c
end

--- Finds an active `@query` right before `cursor` (works anywhere inside the prompt, not just the end).
--- Returns `(query, at_byte_offset_0based)` or `(nil, nil)`.
function M.at_query_before_cursor(text: string, cursor: number): (string?, number?)
	local c = math.clamp(cursor, 0, #text)
	local before = string.sub(text, 1, c)
	local pos, q = string.match(before, "()@([^%s@]*)$")
	if pos and q ~= nil then
		-- Only trigger at start of text or after whitespace / opening paren/quote
		local p = pos :: number
		if p == 1 or string.match(string.sub(before, p - 1, p - 1), "[%s%(%[{,\"']") then
			return q :: string, p - 1
		end
	end
	return nil, nil
end

function M.replace_range(text: string, from0: number, to0: number, replacement: string): (string, number)
	local a = math.clamp(from0, 0, #text)
	local b = math.clamp(to0, a, #text)
	return string.sub(text, 1, a) .. replacement .. string.sub(text, b + 1), a + #replacement
end

--- Returns the UTF-16 code unit length of a UTF-8 string (matching Tern/JS `sf-editor` offsets).
function M.utf16_len(text: string): number
	local len = #text
	local i = 1
	local units = 0
	while i <= len do
		local b = string.byte(text, i)
		if b < 0x80 then
			i += 1
			units += 1
		elseif b < 0xE0 then
			i += 2
			units += 1
		elseif b < 0xF0 then
			i += 3
			units += 1
		else
			i += 4
			units += 2
		end
	end
	return units
end

--- Converts a 0-based UTF-16 code unit offset to a 0-based UTF-8 byte offset on a valid char boundary.
function M.utf16_to_byte(text: string, u16: number): number
	if u16 <= 0 then
		return 0
	end
	local len = #text
	local i = 1
	local units = 0
	while i <= len and units < u16 do
		local b = string.byte(text, i)
		local step: number
		local u: number
		if b < 0x80 then
			step = 1
			u = 1
		elseif b < 0xE0 then
			step = 2
			u = 1
		elseif b < 0xF0 then
			step = 3
			u = 1
		else
			step = 4
			u = 2
		end
		if units + u > u16 then
			break
		end
		i += step
		units += u
	end
	return math.min(i - 1, len)
end

--- Converts a 0-based UTF-8 byte offset to a 0-based UTF-16 code unit offset.
function M.byte_to_utf16(text: string, byte_off: number): number
	local target = math.clamp(byte_off, 0, #text)
	local i = 1
	local units = 0
	while i <= target do
		local b = string.byte(text, i)
		if b < 0x80 then
			i += 1
			units += 1
		elseif b < 0xE0 then
			i += 2
			units += 1
		elseif b < 0xF0 then
			i += 3
			units += 1
		else
			i += 4
			units += 2
		end
	end
	return units
end

--- Applies a native Tern `edit` event (`from`, `to`, `text`, `cursor`, `len` in UTF-16 units) safely.
--- Returns `(next_text, next_cursor_byte, applied, changed)`.
function M.apply_range_edit(
	text: string,
	cursor: number,
	from_u16: number,
	to_u16: number,
	insert_text: string,
	cursor_u16: number?,
	expected_len_u16: number?
): (string, number, boolean, boolean)
	local cur_u16_len = M.utf16_len(text)
	if expected_len_u16 ~= nil and expected_len_u16 ~= cur_u16_len then
		return text, cursor, false, false
	end
	local f = math.clamp(math.floor(from_u16), 0, cur_u16_len)
	local t = math.clamp(math.floor(to_u16), 0, cur_u16_len)
	if t < f then
		f, t = t, f
	end
	local bf = M.utf16_to_byte(text, f)
	local bt = M.utf16_to_byte(text, t)
	local ins, cr_removed = string.gsub(insert_text, "\r\n", "\n")
	ins = string.gsub(ins, "\r", "\n")
	local changed = (bf ~= bt) or (ins ~= "")
	local next_text = if changed then (string.sub(text, 1, bf) .. ins .. string.sub(text, bt + 1)) else text
	local next_cursor: number
	if cursor_u16 ~= nil then
		local adj_u16 = math.floor(cursor_u16)
		if cr_removed > 0 and adj_u16 > f then
			local raw_ins_u16 = M.utf16_len(insert_text)
			if adj_u16 >= f + raw_ins_u16 then
				adj_u16 -= cr_removed
			else
				-- Cursor landed inside inserted text; count `\r\n` pairs before that offset
				local rel_byte = M.utf16_to_byte(insert_text, adj_u16 - f)
				local _, before_cr = string.gsub(string.sub(insert_text, 1, rel_byte), "\r\n", "\n")
				adj_u16 -= before_cr
			end
		end
		next_cursor = M.utf16_to_byte(next_text, math.max(0, adj_u16))
	else
		next_cursor = bf + #ins
	end
	return next_text, math.clamp(next_cursor, 0, #next_text), true, changed
end

--- Builds Tern `editor` UTF-16 `decor` ranges for `[Image #N]` tokens (with image blob for clipboard copy),
--- leading `/command`, and `@file` mentions.
function M.build_decorations(
	text: string,
	images: { { index: number, blob_id: string } }?
): { { from: number, to: number, s: string, blob: string? } }
	local decors: { { from: number, to: number, s: string, blob: string? } } = {}
	if text == "" then
		return decors
	end

	-- Leading slash command
	local cmd_s, cmd_e = string.find(text, "^/[A-Za-z0-9_%-]+")
	if cmd_s and cmd_e then
		table.insert(decors, {
			from = 0,
			to = M.byte_to_utf16(text, cmd_e),
			s = "accent",
		})
	end

	-- Positional `[Image #N]` tokens (carry blob_id so Tern copies the image on Ctrl+C!)
	local blob_by_idx: { [number]: string } = {}
	if images then
		for _, img in ipairs(images) do
			if img.blob_id and img.blob_id ~= "" then
				blob_by_idx[img.index] = img.blob_id
			end
		end
	end
	local pos = 1
	while pos <= #text do
		local s_idx, e_idx, num_str = string.find(text, "%[Image #(%d+)%]", pos)
		if not s_idx or not e_idx then
			break
		end
		local idx = tonumber(num_str) or 0
		table.insert(decors, {
			from = M.byte_to_utf16(text, s_idx - 1),
			to = M.byte_to_utf16(text, e_idx),
			s = "accent strong",
			blob = blob_by_idx[idx],
		})
		pos = e_idx + 1
	end

	return decors
end

--- Returns ordered `(sel_start, sel_end)` byte offsets when a non-empty selection is active, else `(nil, nil)`.
function M.selection_bounds(cursor: number, anchor: number?): (number?, number?)
	if anchor == nil or anchor == cursor then
		return nil, nil
	end
	if anchor < cursor then
		return anchor, cursor
	end
	return cursor, anchor
end

--- Counts UTF-8 characters from `start0` to `end0` (0-based byte offsets).
local function char_count_between(text: string, start0: number, end0: number): number
	local p = math.clamp(start0, 0, #text)
	local target = math.clamp(end0, p, #text)
	local count = 0
	while p < target do
		p = M.next_char(text, p)
		count += 1
	end
	return count
end

--- Advances `col` UTF-8 characters from `line_start0`, clamped to `line_end0`.
local function offset_at_col(text: string, line_start0: number, line_end0: number, col: number): number
	local p = math.clamp(line_start0, 0, #text)
	local limit = math.clamp(line_end0, p, #text)
	local i = 0
	while i < col and p < limit do
		p = M.next_char(text, p)
		i += 1
	end
	return p
end

--- Moves caret up one logical line, preserving `preferred_col`.
--- Returns `(new_cursor, effective_col, moved)`. If already on line 1, `moved` is false.
function M.move_up(text: string, cursor: number, preferred_col: number?): (number, number, boolean)
	local c = math.clamp(cursor, 0, #text)
	local cur_ls = M.line_start(text, c)
	local col = if preferred_col ~= nil then preferred_col else char_count_between(text, cur_ls, c)
	if cur_ls == 0 then
		return c, col, false
	end
	local prev_le = cur_ls - 1 -- position right before '\n'
	local prev_ls = M.line_start(text, prev_le)
	return offset_at_col(text, prev_ls, prev_le, col), col, true
end

--- Moves caret down one logical line, preserving `preferred_col`.
--- Returns `(new_cursor, effective_col, moved)`. If already on the last line, `moved` is false.
function M.move_down(text: string, cursor: number, preferred_col: number?): (number, number, boolean)
	local c = math.clamp(cursor, 0, #text)
	local cur_ls = M.line_start(text, c)
	local cur_le = M.line_end(text, c)
	local col = if preferred_col ~= nil then preferred_col else char_count_between(text, cur_ls, c)
	if cur_le >= #text then
		return c, col, false
	end
	local next_ls = cur_le + 1 -- position right after '\n'
	local next_le = M.line_end(text, next_ls)
	return offset_at_col(text, next_ls, next_le, col), col, true
end

function M.image_token(idx: number): string
	return "[Image #" .. tostring(idx) .. "]"
end

export type PromptSegment =
	{ kind: "text", text: string }
	| { kind: "image", index: number, raw: string }

--- Splits a user prompt into interleaved text and positional `[Image #N]` segments.
function M.parse_positional_segments(text: string): { PromptSegment }
	local out: { PromptSegment } = {}
	local pos = 1
	local len = #text
	while pos <= len do
		local s_idx, e_idx, num_str = string.find(text, "%[Image #(%d+)%]", pos)
		if not s_idx then
			table.insert(out, { kind = "text", text = string.sub(text, pos) })
			break
		end
		if s_idx > pos then
			table.insert(out, { kind = "text", text = string.sub(text, pos, s_idx - 1) })
		end
		local idx = tonumber(num_str) or 1
		table.insert(out, { kind = "image", index = idx, raw = string.sub(text, s_idx, e_idx :: number) })
		pos = (e_idx :: number) + 1
	end
	return out
end

return M
