--!strict
-- Pure utility helpers for path normalization, formatting, diffs, and text cleanup.

local M = {}

local IS_WINDOWS = tern.runtime.os == "windows"

--- Returns true when a decoded JSON value is absent or JSON null.
function M.is_null(v: any): boolean
	return v == nil or v == tern.json.null
end

--- Normalizes paths returned by agy.exe acp (which often prefixes Windows paths with "/C:/...").
function M.normalize_path(p: string?): string
	if not p or p == "" then
		return ""
	end
	local s = p
	-- Fix "/C:/..." or "/c:/..." -> "C:/..."
	if IS_WINDOWS then
		local drive, rest = string.match(s, "^/([A-Za-z]:)(.*)$")
		if drive then
			s = drive .. (rest or "")
		end
		s = string.gsub(s, "/", "\\")
		-- Strip trailing backslash except for drive roots like "C:\"
		if #s > 3 and string.sub(s, -1) == "\\" then
			s = string.sub(s, 1, -2)
		end
	else
		if #s > 1 and string.sub(s, -1) == "/" then
			s = string.sub(s, 1, -2)
		end
	end
	return s
end

--- Canonical lowercase key for comparing paths across slash/case differences.
function M.path_key(p: string?): string
	local norm = M.normalize_path(p)
	if IS_WINDOWS then
		return string.lower(norm)
	end
	return norm
end

function M.same_path(a: string?, b: string?): boolean
	if not a or not b or a == "" or b == "" then
		return false
	end
	return M.path_key(a) == M.path_key(b)
end

--- Converts a path to a file:// URI suitable for ACP embedded resources.
function M.path_to_uri(p: string): string
	local norm = M.normalize_path(p)
	local slashed = string.gsub(norm, "\\", "/")
	local is_unc = IS_WINDOWS and string.sub(slashed, 1, 2) == "//"
	local encoded = string.gsub(slashed, "([^A-Za-z0-9%-%._~/])", function(ch: string)
		local b = string.byte(ch)
		return string.format("%%%02X", b)
	end)
	-- Keep Windows drive colon unencoded (`C:/...`)
	encoded = string.gsub(encoded, "^([A-Za-z])%%3A/", "%1:/")
	if is_unc then
		return "file:" .. encoded
	end
	if string.sub(encoded, 1, 1) == "/" then
		return "file://" .. encoded
	end
	return "file:///" .. encoded
end

--- Decodes percent-encoded octets (%XX) in a URI path.
function M.percent_decode(s: string): string
	return (string.gsub(s, "%%(%x%x)", function(hex: string)
		local n = tonumber(hex, 16)
		return if n then string.char(n) else ("%" .. hex)
	end))
end

--- Joins two path segments cleanly for the host OS.
function M.join_path(base: string, child: string): string
	local b = M.normalize_path(base)
	if b == "" then
		return M.normalize_path(child)
	end
	local sep = if IS_WINDOWS then "\\" else "/"
	if string.sub(b, -1) == sep then
		return b .. child
	end
	return b .. sep .. child
end

--- Returns a display-friendly path relative to cwd (or ~ for home) when possible.
function M.display_path(p: string?, cwd: string?): string
	local norm = M.normalize_path(p)
	if norm == "" then
		return ""
	end
	if cwd and cwd ~= "" then
		local cnorm = M.normalize_path(cwd)
		local nkey = M.path_key(norm)
		local ckey = M.path_key(cnorm)
		if nkey == ckey then
			return "."
		end
		local sep = if IS_WINDOWS then "\\" else "/"
		local prefix = if string.sub(ckey, -1) == sep then ckey else (ckey .. sep)
		if string.sub(nkey, 1, #prefix) == prefix then
			return string.sub(norm, #prefix + 1)
		end
	end
	local home = tern.getenv("USERPROFILE") or tern.getenv("HOME")
	if home and home ~= "" then
		local hnorm = M.normalize_path(home)
		local nkey = M.path_key(norm)
		local hkey = M.path_key(hnorm)
		if nkey == hkey then
			return "~"
		end
		local sep = if IS_WINDOWS then "\\" else "/"
		local prefix = if string.sub(hkey, -1) == sep then hkey else (hkey .. sep)
		if string.sub(nkey, 1, #prefix) == prefix then
			return "~" .. sep .. string.sub(norm, #prefix + 1)
		end
	end
	return norm
end

--- Basename of a file path.
function M.basename(p: string?): string
	local norm = M.normalize_path(p)
	if norm == "" then
		return ""
	end
	local base = string.match(norm, "([^\\/]+)$")
	return base or norm
end

--- Cleans leading "/C:/..." prefixes that agy.exe acp embeds inside tool titles.
function M.clean_title_paths(text: string?, cwd: string?): string
	if not text or text == "" then
		return ""
	end
	local cleaned = string.gsub(text, "/([A-Za-z]:/[^%s\"'`]+)", function(path_part: string)
		return M.display_path(path_part, cwd)
	end)
	return cleaned
end

--- Trims leading and trailing ASCII whitespace in O(n) without pattern backtracking.
function M.trim(s: string?): string
	if not s or s == "" then
		return ""
	end
	local len = #s
	local i = 1
	while i <= len do
		local b = string.byte(s, i)
		if b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12 then
			i += 1
		else
			break
		end
	end
	if i > len then
		return ""
	end
	local j = len
	while j >= i do
		local b = string.byte(s, j)
		if b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12 then
			j -= 1
		else
			break
		end
	end
	if i == 1 and j == len then
		return s
	end
	return string.sub(s, i, j)
end

--- Slices `s` to at most `max_bytes` without splitting a multi-byte UTF-8 sequence.
function M.utf8_prefix_bytes(s: string, max_bytes: number): string
	if max_bytes <= 0 then
		return ""
	end
	if #s <= max_bytes then
		return s
	end
	local cut = max_bytes
	-- Walk back over any UTF-8 continuation bytes (10xxxxxx) at the boundary
	while cut > 0 do
		local b = string.byte(s, cut)
		if b and b >= 0x80 and b <= 0xBF then
			cut -= 1
		else
			break
		end
	end
	if cut == 0 then
		return ""
	end
	-- Check if byte at `cut` is a multi-byte lead whose sequence would be incomplete
	local lead = string.byte(s, cut)
	if lead then
		local seq_len = 1
		if lead >= 0xF0 then
			seq_len = 4
		elseif lead >= 0xE0 then
			seq_len = 3
		elseif lead >= 0xC0 then
			seq_len = 2
		end
		if cut + seq_len - 1 > max_bytes then
			cut -= 1
		end
	end
	return string.sub(s, 1, cut)
end

--- Truncates a string to max_len bytes cleanly on a UTF-8 boundary with an ellipsis.
function M.truncate(s: string?, max_len: number): string
	if not s then
		return ""
	end
	local single = string.gsub(s, "[\r\n]+", " ")
	if #single <= max_len then
		return single
	end
	if max_len <= 1 then
		return "…"
	end
	return M.utf8_prefix_bytes(single, max_len - 1) .. "…"
end

--- Formats a duration in milliseconds (e.g. "420ms", "3.4s", "1m 12s").
function M.format_duration(ms: number?): string
	if not ms or ms < 0 then
		return ""
	end
	if ms < 1000 then
		return string.format("%dms", math.floor(ms + 0.5))
	end
	local secs = ms / 1000
	if secs < 60 then
		return string.format("%.1fs", secs)
	end
	local mins = math.floor(secs / 60)
	local rem = math.floor(secs - mins * 60 + 0.5)
	return string.format("%dm %ds", mins, rem)
end

--- Formats token counts compactly (e.g. 99786 -> "99.8k", 1048576 -> "1.0M").
function M.format_tokens(n: number?): string
	if not n or n <= 0 then
		return "0"
	end
	if n >= 1000000 then
		return string.format("%.1fM", n / 1000000)
	end
	if n >= 1000 then
		return string.format("%.1fk", n / 1000)
	end
	return tostring(math.floor(n))
end

--- Computes the current local timezone offset from UTC in seconds (DST-aware).
function M.local_utc_offset(now_sec: number?): number
	local now = now_sec or os.time()
	local utc_dt = os.date("!*t", now) :: any
	utc_dt.isdst = false
	local utc_as_local = os.time(utc_dt)
	if not utc_as_local then
		return 0
	end
	return os.difftime(now, utc_as_local)
end

--- Parses an ISO-8601 timestamp (UTC `Z` or `±HH:MM`) into a local Unix epoch in seconds.
function M.parse_iso_epoch(iso: string?, utc_offset: number?): number?
	if not iso or iso == "" then
		return nil
	end
	local y, mo, d, hh, mm, ss = string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):?(%d*)")
	if not y then
		return nil
	end
	local sec_n = tonumber(ss) or 0
	local ts = os.time({
		year = tonumber(y) :: number,
		month = tonumber(mo) :: number,
		day = tonumber(d) :: number,
		hour = tonumber(hh) :: number,
		min = tonumber(mm) :: number,
		sec = sec_n,
		isdst = false,
	})
	if not ts then
		return nil
	end
	local local_off = utc_offset or M.local_utc_offset(ts)
	local last_ch = string.sub(iso, -1)
	if last_ch == "Z" or last_ch == "z" then
		return ts + local_off
	end
	local sign, oh, om = string.match(iso, "([%+%-])(%d%d):?(%d%d)$")
	if sign and oh and om then
		local src_off = ((tonumber(oh) or 0) * 3600 + (tonumber(om) or 0) * 60) * (if sign == "-" then -1 else 1)
		return ts - src_off + local_off
	end
	return ts
end

--- Formats an ISO-8601 timestamp like "2026-11-20T19:15:39Z" into local readable time.
function M.format_timestamp(iso: string?): string
	if not iso or iso == "" then
		return ""
	end
	local ts = M.parse_iso_epoch(iso)
	if ts then
		local formatted = os.date("%Y-%m-%d %H:%M", ts)
		if type(formatted) == "string" and formatted ~= "" then
			return formatted
		end
	end
	local y, m, d, hh, mm = string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d)")
	if not y then
		return iso
	end
	return string.format("%s-%s-%s %s:%s", y, m, d, hh, mm)
end

--- Infers a syntax-highlighting language tag from a filename.
function M.lang_for_path(p: string?): string?
	if not p or p == "" then
		return nil
	end
	local ext = string.lower(string.match(p, "%.([A-Za-z0-9_+-]+)$") or "")
	local map: { [string]: string } = {
		luau = "lua",
		lua = "lua",
		rs = "rust",
		ts = "typescript",
		tsx = "tsx",
		js = "javascript",
		jsx = "jsx",
		py = "python",
		go = "go",
		json = "json",
		toml = "toml",
		yaml = "yaml",
		yml = "yaml",
		md = "markdown",
		css = "css",
		html = "html",
		xml = "xml",
		sh = "bash",
		bash = "bash",
		zsh = "bash",
		ps1 = "powershell",
		nu = "nu",
		sql = "sql",
		c = "c",
		h = "c",
		cpp = "cpp",
		hpp = "cpp",
		cs = "csharp",
		java = "java",
		kt = "kotlin",
		rb = "ruby",
		php = "php",
		zig = "zig",
	}
	return map[ext]
end

--- Splits text into lines; a final newline ends the last line rather than starting an empty one.
function M.split_lines(text: string?): { string }
	local lines: { string } = {}
	local s = text or ""
	if s == "" then
		return lines
	end
	if string.sub(s, -1) ~= "\n" then
		s ..= "\n"
	end
	for line in string.gmatch(s, "(.-)\r?\n") do
		table.insert(lines, line)
	end
	return lines
end

--- Splits both texts into lines and counts the unchanged lines they share at the start and end.
local function diff_bounds(old_text: string?, new_text: string?): ({ string }, { string }, number, number)
	local old_lines = M.split_lines(old_text)
	local new_lines = M.split_lines(new_text)

	local prefix = 0
	local max_prefix = math.min(#old_lines, #new_lines)
	while prefix < max_prefix and old_lines[prefix + 1] == new_lines[prefix + 1] do
		prefix += 1
	end

	local suffix = 0
	while
		suffix < (#old_lines - prefix)
		and suffix < (#new_lines - prefix)
		and old_lines[#old_lines - suffix] == new_lines[#new_lines - suffix]
	do
		suffix += 1
	end

	return old_lines, new_lines, prefix, suffix
end

--- Returns `(added, removed)` line counts for an edit, matching the hunk build_unified_diff draws.
function M.diff_line_counts(old_text: string?, new_text: string?): (number, number)
	local old_lines, new_lines, prefix, suffix = diff_bounds(old_text, new_text)
	return #new_lines - prefix - suffix, #old_lines - prefix - suffix
end

local MAX_DIFF_LINES = 450
local MAX_DIFF_BYTES = 64 * 1024

--- Computes `(added, removed, unified_diff)` in a single pass with a safe size cap for large edits.
function M.compute_diff_summary(path: string?, old_text: string?, new_text: string?): (number, number, string)
	local old_lines, new_lines, prefix, suffix = diff_bounds(old_text, new_text)
	local added = #new_lines - prefix - suffix
	local removed = #old_lines - prefix - suffix

	local ctx = 3
	local ctx_start = math.max(1, prefix - ctx + 1)
	local old_end = math.min(#old_lines, #old_lines - suffix + ctx)
	local new_end = math.min(#new_lines, #new_lines - suffix + ctx)

	local old_count = math.max(0, old_end - ctx_start + 1)
	local new_count = math.max(0, new_end - ctx_start + 1)

	local label = M.normalize_path(path or "file")
	local out: { string } = {
		"--- a/" .. label,
		"+++ b/" .. label,
		string.format("@@ -%d,%d +%d,%d @@", ctx_start, old_count, ctx_start, new_count),
	}
	local emitted = 0
	local bytes = #out[1] + #out[2] + #out[3]
	local skipped = 0

	local function push_line(line: string)
		if emitted >= MAX_DIFF_LINES or bytes >= MAX_DIFF_BYTES then
			skipped += 1
			return
		end
		emitted += 1
		bytes += #line + 1
		table.insert(out, line)
	end

	for i = ctx_start, prefix do
		push_line(" " .. old_lines[i])
	end
	for i = prefix + 1, #old_lines - suffix do
		push_line("-" .. old_lines[i])
	end
	for i = prefix + 1, #new_lines - suffix do
		push_line("+" .. new_lines[i])
	end
	for i = #old_lines - suffix + 1, old_end do
		push_line(" " .. old_lines[i])
	end

	if skipped > 0 then
		table.insert(out, string.format(" … (%d more diff lines truncated)", skipped))
	end

	return added, removed, table.concat(out, "\n")
end

--- Builds a clean unified diff string from oldText and newText for tern.ui.diff.
function M.build_unified_diff(path: string?, old_text: string?, new_text: string?): string
	local _, _, udiff = M.compute_diff_summary(path, old_text, new_text)
	return udiff
end

--- Extracts the real user prompt when replaying a session created in T3 Code or another harness.
function M.clean_replayed_user_text(raw: string): (string, string?)
	if not raw or raw == "" then
		return "", nil
	end
	local has_t3 = string.find(raw, "<t3_code_instructions>", 1, true) ~= nil
		or string.find(raw, "<runtime_info>", 1, true) ~= nil
		or string.find(raw, "<pull_request_linking>", 1, true) ~= nil
	local inner = string.match(raw, "<user_request>%s*(.-)%s*</user_request>")
	if inner then
		return inner, if has_t3 then "T3 Code" else nil
	end
	-- Strip trailing harness wrapper tags if they arrived in a separate chunk
	local stripped = raw
	stripped = string.gsub(stripped, "<t3_code_instructions>.-</t3_code_instructions>", "")
	stripped = string.gsub(stripped, "<runtime_info>.-</runtime_info>", "")
	stripped = string.gsub(stripped, "<pull_request_linking>.-</pull_request_linking>", "")
	stripped = M.trim(stripped)
	local outer = string.match(stripped, "<USER_REQUEST>%s*(.-)%s*</USER_REQUEST>")
	if outer then
		return outer, if has_t3 then "T3 Code" else nil
	end
	return stripped, if has_t3 then "T3 Code" else nil
end

--- Subsequence/substring fuzzy match returning score (higher = better) or nil.
function M.fuzzy_score(haystack: string, needle: string): number?
	if needle == "" then
		return 1
	end
	local h = string.lower(haystack)
	local n = string.lower(needle)
	if h == n then
		return 1000
	end
	if string.sub(h, 1, #n) == n then
		return 500 - #h
	end
	local pos = string.find(h, n, 1, true)
	if pos then
		return 250 - pos
	end
	-- Subsequence match
	local hi = 1
	local score = 100
	for ni = 1, #n do
		local ch = string.sub(n, ni, ni)
		local found = string.find(h, ch, hi, true)
		if not found then
			return nil
		end
		if found == hi then
			score += 5
		else
			score -= (found - hi)
		end
		hi = found + 1
	end
	return score
end

--- Deep-ish shallow clone for simple JSON tables.
function M.clone_array<T>(arr: { T }?): { T }
	local out: { T } = {}
	if arr then
		for i, v in ipairs(arr) do
			out[i] = v
		end
	end
	return out
end

--- Safely pretty-prints a Lua value to compact JSON.
function M.safe_json(v: any, pretty: boolean?): string
	local ok, res = pcall(tern.json.encode, v, pretty)
	if ok and type(res) == "string" then
		return res
	end
	return tostring(v)
end

return M
