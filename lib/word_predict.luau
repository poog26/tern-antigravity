--!strict
-- OMP-style next-word N-gram predictor (port of OMP's WordCompletionProvider + N-gram engine).
-- Predicts ONLY the suffix of the single word currently being typed — never whole previous prompts.

local M = {}

export type PredictQuery = {
	before: string,
	prefix: string,
}

-- High-frequency English + software/assistant base vocabulary (ordered roughly by rank)
local BASE_WORDS: { string } = {
	-- Common prose & conversational words
	"the", "and", "that", "have", "for", "not", "with", "you", "this", "but", "his", "from", "they", "say", "her",
	"she", "will", "one", "all", "would", "there", "their", "what", "out", "about", "who", "get", "which", "when",
	"make", "can", "like", "time", "just", "him", "know", "take", "into", "year", "your", "good", "some", "could",
	"them", "see", "other", "than", "then", "now", "look", "only", "come", "its", "over", "think", "also", "back",
	"after", "use", "two", "how", "our", "work", "first", "well", "way", "even", "new", "want", "because", "any",
	"these", "give", "most", "need", "should", "where", "here", "why", "still", "find", "much", "before", "through",
	"right", "still", "try", "keep", "between", "same", "another", "never", "under", "last", "might", "while",
	"always", "something", "nothing", "everything", "anything", "someone", "everyone", "really", "actually",
	"already", "probably", "maybe", "please", "thanks", "thank", "sorry", "sure", "okay", "great", "better", "best",
	"different", "similar", "instead", "without", "within", "around", "during", "again", "since", "until", "though",
	"although", "however", "whether", "either", "neither", "both", "each", "every", "several", "many", "more", "less",
	"being", "having", "doing", "going", "making", "getting", "using", "working", "trying", "looking", "showing",
	"running", "waiting", "thinking", "writing", "reading", "typing", "clicking", "scrolling", "switching", "loading",
	"opening", "closing", "saving", "sending", "starting", "stopping", "checking", "fixing", "updating", "adding",
	"removing", "deleting", "creating", "building", "testing", "porting", "copying", "moving", "changing", "setting",
	-- Developer, UI, & AI assistant vocabulary
	"antigravity", "autocomplete", "application", "architecture", "argument", "arguments", "assistant", "attachment",
	"authentication", "automatically", "available", "background", "behavior", "between", "boolean", "border", "branch",
	"browser", "buffer", "build", "button", "buttons", "cache", "cached", "callback", "cancel", "change", "changes",
	"character", "characters", "check", "chrome", "class", "clean", "clear", "click", "client", "clipboard", "close",
	"code", "codebase", "collapse", "collapsed", "collapsible", "color", "column", "columns", "command", "commands",
	"comment", "comments", "commit", "compare", "compile", "complete", "completed", "completion", "component",
	"components", "composer", "condition", "config", "configuration", "configure", "confirm", "connect", "connected",
	"connection", "console", "container", "content", "contents", "context", "continue", "control", "convert", "copy",
	"correct", "create", "created", "current", "currently", "cursor", "custom", "customize", "daemon", "dark",
	"dashboard", "data", "database", "debug", "debugging", "default", "defaults", "define", "delete", "deleted",
	"dependency", "dependencies", "deploy", "description", "design", "detail", "details", "detect", "dialog", "diff",
	"directory", "disable", "disabled", "disconnect", "display", "document", "documentation", "download", "draft",
	"dropdown", "duplicate", "dynamic", "edit", "editing", "editor", "effect", "effort", "element", "elements",
	"empty", "enable", "enabled", "encoding", "endpoint", "engine", "entry", "entries", "environment", "error",
	"errors", "escape", "event", "events", "exact", "exactly", "example", "exception", "execute", "execution",
	"existing", "expand", "expanded", "expected", "explain", "export", "expression", "extension", "extensions",
	"external", "extra", "failed", "failure", "fallback", "feature", "features", "feedback", "fetch", "field",
	"fields", "file", "files", "filename", "filter", "filtered", "finish", "finished", "first", "fixed", "flag",
	"flags", "focus", "focused", "folder", "folders", "follow", "footer", "format", "formatted", "formatting",
	"forward", "frame", "framework", "function", "functions", "functionality", "generate", "generated", "ghost",
	"github", "global", "group", "grouped", "handle", "handler", "header", "headers", "height", "helper", "helpers",
	"hidden", "highlight", "highlighted", "history", "hook", "hooks", "hover", "html", "icon", "icons", "identifier",
	"ignore", "image", "images", "implement", "implementation", "implemented", "import", "important", "improve",
	"include", "including", "index", "indicator", "info", "information", "init", "initial", "initialize", "inline",
	"input", "inputs", "insert", "inspect", "inspector", "install", "installed", "instance", "instead", "integration",
	"interactive", "interface", "internal", "invalid", "invoke", "issue", "issues", "item", "items", "javascript",
	"json", "keyboard", "keycap", "keystroke", "keyword", "label", "labels", "language", "latest", "launch", "layer",
	"layout", "length", "level", "levels", "library", "light", "limit", "line", "lines", "link", "links", "list",
	"listen", "listener", "live", "load", "loaded", "local", "localhost", "location", "log", "logging", "logic",
	"login", "logs", "loop", "luau", "main", "manage", "manager", "manual", "margin", "markdown", "match", "matches",
	"matching", "memory", "menu", "merge", "message", "messages", "metadata", "meter", "method", "methods", "middle",
	"minimal", "missing", "modal", "mode", "model", "models", "modes", "modify", "module", "modules", "monitor",
	"mouse", "multiline", "multiple", "name", "named", "names", "native", "navigate", "navigation", "nested",
	"network", "newline", "next", "node", "nodes", "normal", "note", "notice", "notification", "number", "object",
	"offset", "open", "option", "options", "order", "original", "output", "outputs", "overflow", "overlay",
	"override", "package", "padding", "page", "pane", "panel", "panes", "paragraph", "parameter", "parameters",
	"parent", "parse", "parser", "part", "partial", "parts", "pass", "paste", "patch", "path", "paths", "pattern",
	"pause", "pending", "percent", "performance", "permission", "permissions", "persist", "persistent", "phase",
	"picker", "pill", "pills", "placeholder", "plain", "plan", "platform", "plugin", "plugins", "pointer", "polish",
	"polished", "popup", "port", "ported", "position", "positional", "possible", "predict", "prediction", "predictor",
	"preference", "preferences", "prefix", "preview", "previous", "pricing", "primary", "print", "private",
	"problem", "problems", "proceed", "process", "profile", "progress", "project", "prompt", "prompts", "property",
	"properties", "protocol", "provider", "providers", "public", "pull", "push", "pushed", "python", "query",
	"question", "queue", "queued", "quick", "quit", "quote", "range", "rate", "read", "readme", "ready", "reason",
	"reasoning", "rebuild", "recall", "receive", "recent", "reconnect", "record", "redo", "refactor", "reference",
	"refresh", "regex", "region", "register", "reject", "related", "relative", "release", "reload", "reloaded",
	"remaining", "remote", "remove", "removed", "rename", "render", "rendered", "renderer", "rendering", "replace",
	"replay", "replayed", "reply", "repo", "report", "repository", "request", "requests", "require", "required",
	"requirement", "reset", "resize", "resolve", "resolved", "resource", "response", "responsive", "restart",
	"restore", "result", "results", "resume", "retain", "retry", "return", "returns", "review", "rewind", "role",
	"roles", "root", "route", "routing", "row", "rows", "rule", "rules", "runtime", "rust", "sandbox", "save",
	"saved", "scale", "scan", "schedule", "schema", "scope", "score", "screen", "screenshot", "screenshots", "script",
	"scroll", "scrollable", "scrollbar", "search", "second", "section", "select", "selected", "selection", "send",
	"sending", "sent", "separate", "sequence", "server", "service", "session", "sessions", "setting", "settings",
	"setup", "shadow", "shape", "share", "shared", "shell", "shift", "shortcut", "shortcuts", "short", "should",
	"show", "shown", "sidebar", "signal", "simple", "single", "size", "skill", "skills", "skip", "slash", "sleep",
	"slice", "small", "smooth", "snapshot", "socket", "solid", "solution", "sort", "sorted", "source", "space",
	"spacing", "span", "spans", "special", "specific", "speed", "split", "splitscreen", "stack", "standard", "start",
	"started", "startup", "state", "static", "status", "step", "steps", "still", "stop", "stopped", "storage",
	"store", "stored", "stream", "streaming", "strict", "string", "strings", "strip", "structure", "style", "styles",
	"styling", "subagent", "submit", "subscription", "substring", "success", "suffix", "suggest", "suggestion",
	"summary", "support", "supported", "surface", "switch", "switched", "symbol", "sync", "syntax", "system",
	"table", "tabs", "target", "task", "tasks", "template", "terminal", "tern", "test", "tests", "text", "theme",
	"thinking", "thought", "thoughts", "thread", "threshold", "thumbnail", "time", "timeout", "timestamp", "title",
	"toast", "today", "toggle", "token", "tokens", "tool", "toolbar", "tools", "tooltip", "total", "trace", "track",
	"tracked", "traffic", "transcript", "transition", "transparent", "tree", "trigger", "trim", "truncate", "trust",
	"trusted", "turn", "turns", "tweak", "tweaks", "type", "typescript", "typing", "unable", "undo", "unfocused",
	"unicode", "unified", "unique", "unit", "unknown", "unlike", "unload", "untracked", "unused", "update", "updated",
	"upgrade", "upload", "uploaded", "usage", "user", "users", "using", "utility", "valid", "validate", "value",
	"values", "variable", "variant", "verify", "verified", "version", "vertical", "view", "viewport", "visible",
	"visual", "visually", "vocabulary", "wait", "waiting", "warning", "watch", "weight", "welcome", "where",
	"whitespace", "whole", "widget", "width", "window", "windows", "word", "words", "worked", "worker", "workflow",
	"working", "workspace", "wrapper", "write", "written", "wrong", "yesterday",
}

-- High-value English + dev bigrams (prev_word -> { next_word, ... })
local BASE_BIGRAMS: { [string]: { string } } = {
	["can"] = { "you", "we", "i", "be", "also", "still" },
	["could"] = { "you", "we", "be", "also" },
	["would"] = { "you", "be", "like", "have", "prefer" },
	["should"] = { "be", "we", "also", "work", "not", "have" },
	["will"] = { "be", "work", "not", "show", "also" },
	["please"] = { "check", "update", "fix", "add", "make", "port", "push", "help", "show", "remove" },
	["make"] = { "sure", "it", "the", "this", "them" },
	["want"] = { "to", "you", "it", "the", "this" },
	["need"] = { "to", "a", "the", "this", "more" },
	["going"] = { "to", "back", "through" },
	["trying"] = { "to", "out" },
	["able"] = { "to" },
	["used"] = { "to", "for", "in" },
	["how"] = { "do", "does", "to", "about", "many", "much" },
	["what"] = { "is", "are", "about", "happened", "does", "if" },
	["why"] = { "is", "does", "did", "not", "are" },
	["where"] = { "is", "are", "the", "does" },
	["when"] = { "you", "i", "it", "the", "clicking", "typing" },
	["does"] = { "not", "it", "this", "that", "omp" },
	["doesn't"] = { "work", "seem", "show", "match", "have" },
	["don't"] = { "want", "need", "think", "know", "like", "have" },
	["it's"] = { "not", "annoying", "still", "already", "working" },
	["let"] = { "me", "us", "it" },
	["look"] = { "at", "like", "into", "for" },
	["looks"] = { "like", "good", "great" },
	["port"] = { "over", "it", "the", "this" },
	["figure"] = { "out" },
	["scroll"] = { "through", "down", "up", "back" },
	["go"] = { "back", "ahead", "through", "to" },
	["come"] = { "back", "from" },
	["set"] = { "up", "the", "it", "to" },
	["turn"] = { "on", "off", "into" },
	["click"] = { "on", "to", "the" },
	["type"] = { "in", "the", "a" },
	["in"] = { "the", "this", "omp", "tern", "between", "place", "case" },
	["on"] = { "the", "this", "top", "hover", "click" },
	["for"] = { "the", "this", "user", "example", "now" },
	["with"] = { "the", "this", "a", "it" },
	["from"] = { "the", "there", "here", "omp", "this" },
	["into"] = { "the", "this", "a" },
	["between"] = { "the", "user", "messages", "turns" },
	["through"] = { "all", "the", "this" },
	["all"] = { "of", "the", "them", "tool" },
	["of"] = { "the", "them", "this", "all" },
	["to"] = { "the", "be", "see", "expand", "collapse", "scroll", "work", "port", "make", "get", "go", "fix", "add", "check" },
	["the"] = { "user", "model", "tool", "autocomplete", "composer", "prompt", "session", "previous", "next", "same", "whole", "custom", "current", "messages" },
	["tool"] = { "calls", "call", "cards", "card" },
	["prompt"] = { "box", "history", "text" },
	["next"] = { "word", "turn", "message", "step", "time" },
	["previous"] = { "user", "message", "messages", "prompt", "prompts", "turn", "word" },
	["user"] = { "facing", "message", "messages", "turns", "prompt", "input" },
	["model"] = { "messages", "picker", "selector", "switch" },
	["models"] = { "messages", "picker" },
	["work"] = { "the", "like", "with", "in", "correctly", "properly" },
	["just"] = { "port", "like", "want", "make", "copy", "use" },
	["being"] = { "able", "used", "shown", "collapsed" },
	["expand"] = { "them", "it", "all", "the" },
	["collapse"] = { "them", "it", "all", "the" },
	["collapsed"] = { "in", "by", "between" },
	["git"] = { "status", "push", "commit", "diff", "log" },
	["dark"] = { "mode", "theme" },
	["light"] = { "mode", "theme" },
	["slash"] = { "command", "commands" },
	["thinking"] = { "level", "blocks", "block" },
	["approval"] = { "mode", "modes", "card" },
	["context"] = { "window", "meter", "breakdown", "usage" },
	["session"] = { "history", "info", "list", "id" },
}

-- Learned user/session N-gram tables (shared across tabs, updated incrementally with bounded ring buffer)
local unigram_counts: { [string]: number } = {}
local unigram_buckets: { [string]: { [string]: number } } = {}
local bigram_counts: { [string]: { [string]: number } } = {}
local trigram_counts: { [string]: { [string]: number } } = {}
local base_unigram_rank: { [string]: number } = {}
local base_buckets: { [string]: { [string]: number } } = {}
local base_bigram_rank: { [string]: { [string]: number } } = {}
local ingested_texts: { [string]: boolean } = {}
local ingested_order: { string } = {}
local MAX_INGESTED_KEYS = 1200

local function add_unigram(w: string, delta: number)
	local next_v = (unigram_counts[w] or 0) + delta
	unigram_counts[w] = next_v
	if #w >= 2 then
		local p2 = string.sub(w, 1, 2)
		local b = unigram_buckets[p2]
		if not b then
			b = {}
			unigram_buckets[p2] = b
		end
		b[w] = next_v
	end
end

-- Initialize base rank tables once
do
	local total = #BASE_WORDS
	for idx, w in ipairs(BASE_WORDS) do
		if not base_unigram_rank[w] then
			local rk = (total - idx + 1)
			base_unigram_rank[w] = rk
			if #w >= 2 then
				local p2 = string.sub(w, 1, 2)
				local b = base_buckets[p2]
				if not b then
					b = {}
					base_buckets[p2] = b
				end
				b[w] = rk
			end
		end
	end
	for prev, nexts in pairs(BASE_BIGRAMS) do
		local bucket: { [string]: number } = {}
		local n = #nexts
		for idx, nw in ipairs(nexts) do
			bucket[nw] = (n - idx + 1) * 10
		end
		base_bigram_rank[prev] = bucket
	end
end

local function is_word_byte(b: number?): boolean
	if not b then
		return false
	end
	return (b >= 65 and b <= 90) -- A-Z
		or (b >= 97 and b <= 122) -- a-z
		or b == 39 -- apostrophe (')
end

--- Tokenizes prose text into lowercase words and updates unigram/bigram/trigram counts.
function M.ingest_text(text: string?, weight: number?): ()
	if type(text) ~= "string" or #text < 2 then
		return
	end
	local w_boost = weight or 1
	-- Cap individual ingest length to stay fast
	local src = if #text > 6000 then string.sub(text, 1, 6000) else text
	local prev2: string? = nil
	local prev1: string? = nil

	for token in string.gmatch(src, "[A-Za-z][A-Za-z']*") do
		if #token >= 2 and #token <= 32 then
			local low = string.lower(token)
			add_unigram(low, w_boost)
			if prev1 then
				local b = bigram_counts[prev1]
				if not b then
					b = {}
					bigram_counts[prev1] = b
				end
				b[low] = (b[low] or 0) + w_boost
			end
			if prev2 and prev1 then
				local key = prev2 .. "\0" .. prev1
				local t = trigram_counts[key]
				if not t then
					t = {}
					trigram_counts[key] = t
				end
				t[low] = (t[low] or 0) + w_boost
			end
			prev2 = prev1
			prev1 = low
		else
			prev2 = nil
			prev1 = nil
		end
	end
end

local function record_ingested(key: string): boolean
	if ingested_texts[key] then
		return false
	end
	ingested_texts[key] = true
	table.insert(ingested_order, key)
	while #ingested_order > MAX_INGESTED_KEYS do
		local oldest = table.remove(ingested_order, 1)
		if oldest then
			ingested_texts[oldest] = nil
		end
	end
	return true
end

--- Incrementally ingests prompt history & finalized session turns (each unique text ingested once).
function M.sync_state(s: any): ()
	local h_len = if type(s.history) == "table" then #s.history else 0
	local t_len = if type(s.turns) == "table" then #s.turns else 0
	local last_turn = if t_len > 0 then s.turns[t_len] else nil
	local last_sig = if type(last_turn) == "table"
		then (tostring(last_turn.id) .. ":" .. tostring(last_turn.ended_at ~= nil))
		else ""
	if s._wp_hist_len == h_len and s._wp_turn_len == t_len and s._wp_last_sig == last_sig then
		return
	end
	s._wp_hist_len = h_len
	s._wp_turn_len = t_len
	s._wp_last_sig = last_sig

	if type(s.history) == "table" then
		local start_i = math.max(1, h_len - 80)
		for i = start_i, h_len do
			local h = s.history[i]
			if type(h) == "string" and #h >= 2 and string.sub(h, 1, 1) ~= "/" then
				local k = "h:" .. tostring(#h) .. ":" .. string.sub(h, 1, 96)
				if record_ingested(k) then
					M.ingest_text(h, 4) -- User's own vocabulary weighted highest
				end
			end
		end
	end
	if type(s.turns) == "table" then
		local start_t = math.max(1, t_len - 20)
		for i = start_t, t_len do
			local turn = s.turns[i]
			-- Only ingest user turns and finalized assistant turns so streaming ticks don't re-ingest
			-- the same reply every 30ms.
			local is_finalized = type(turn) == "table" and (turn.role == "user" or turn.ended_at ~= nil)
			if is_finalized and type(turn.text) == "string" and #turn.text >= 4 then
				local k = "t:" .. tostring(turn.id)
				if record_ingested(k) then
					local wt = if turn.role == "user" then 3 else 1
					M.ingest_text(turn.text, wt)
				end
			end
		end
	end
end

--- Records user acceptance feedback (like OMP's wordCompletionFeedback) to boost accepted predictions.
function M.feedback(before: string, prefix: string, suffix: string, accepted: boolean): ()
	if not accepted or suffix == "" then
		return
	end
	local word = string.lower(prefix .. suffix)
	if #word < 2 then
		return
	end
	add_unigram(word, 5)
	-- Extract last 2 words from `before`
	local words: { string } = {}
	for tok in string.gmatch(before, "[A-Za-z][A-Za-z']*") do
		table.insert(words, string.lower(tok))
	end
	local prev1 = words[#words]
	local prev2 = words[#words - 1]
	if prev1 then
		local b = bigram_counts[prev1]
		if not b then
			b = {}
			bigram_counts[prev1] = b
		end
		b[word] = (b[word] or 0) + 6
	end
	if prev2 and prev1 then
		local key = prev2 .. "\0" .. prev1
		local t = trigram_counts[key]
		if not t then
			t = {}
			trigram_counts[key] = t
		end
		t[word] = (t[word] or 0) + 8
	end
end

--- Extracts OMP's `{ before, prefix }` query at cursor if in prose; nil otherwise.
function M.query(text: string, cursor: number): PredictQuery?
	if cursor <= 0 or cursor > #text then
		return nil
	end
	-- Do not complete in the middle of a word (char immediately after cursor is a letter/apostrophe)
	if cursor < #text and is_word_byte(string.byte(text, cursor + 1)) then
		return nil
	end

	-- Walk backwards over current word letters
	local word_start = cursor
	while word_start > 0 and is_word_byte(string.byte(text, word_start)) do
		word_start -= 1
	end
	local prefix_start = word_start + 1
	if prefix_start > cursor then
		return nil
	end
	local prefix = string.sub(text, prefix_start, cursor)
	-- Must start with an ASCII letter (not bare apostrophe)
	local first_b = string.byte(prefix, 1)
	if not first_b or not ((first_b >= 65 and first_b <= 90) or (first_b >= 97 and first_b <= 122)) then
		return nil
	end

	-- Prose boundary check (port of OMP's isProseWord):
	-- Reject if preceded by '/', '@', '.', '_', '\', ':', '-', '#', '$', or inside a URL/code token
	if word_start > 0 then
		local prev_ch = string.sub(text, word_start, word_start)
		if
			prev_ch ~= " "
			and prev_ch ~= "\t"
			and prev_ch ~= "\n"
			and prev_ch ~= "("
			and prev_ch ~= "["
			and prev_ch ~= "\""
			and prev_ch ~= "'"
			and prev_ch ~= ","
		then
			return nil
		end
	end

	-- Reject if current line is a slash command
	local line_start = prefix_start
	while line_start > 1 and string.sub(text, line_start - 1, line_start - 1) ~= "\n" do
		line_start -= 1
	end
	local line_prefix = string.sub(text, line_start, cursor)
	if string.match(line_prefix, "^%s*/") then
		return nil
	end

	local before_start = math.max(1, prefix_start - 200)
	local before = string.sub(text, before_start, word_start)
	return { before = before, prefix = prefix }
end

--- Preserves prefix casing on the predicted suffix.
local function match_suffix_case(prefix: string, full_lower: string): string
	local suffix = string.sub(full_lower, #prefix + 1)
	if #prefix >= 2 and prefix == string.upper(prefix) and prefix ~= string.lower(prefix) then
		return string.upper(suffix)
	end
	return suffix
end

--- Predicts the remaining suffix of the single word currently being typed (or nil).
function M.predict(s: any): (string?, PredictQuery?)
	if s.ac_mode ~= "none" or s.overlay ~= "none" or s.input_anchor ~= nil then
		return nil, nil
	end
	local txt = s.input_text
	local cur = s.input_cursor
	if type(txt) ~= "string" or #txt == 0 then
		return nil, nil
	end
	local q = M.query(txt, cur)
	if not q then
		return nil, nil
	end

	M.sync_state(s)

	local pref_low = string.lower(q.prefix)
	local pref_len = #pref_low

	-- Extract last 2 words before the current word for trigram / bigram context
	local prev_words: { string } = {}
	for tok in string.gmatch(q.before, "[A-Za-z][A-Za-z']*") do
		table.insert(prev_words, string.lower(tok))
	end
	local prev1 = prev_words[#prev_words]
	local prev2 = prev_words[#prev_words - 1]

	local best_word: string? = nil
	local best_score = 0

	local function consider(word: string, score: number)
		if #word > pref_len and string.sub(word, 1, pref_len) == pref_low then
			if score > best_score then
				best_score = score
				best_word = word
			end
		end
	end

	-- 1. Learned trigram context (highest priority, works even from 1-char prefix)
	if prev2 and prev1 then
		local t_bucket = trigram_counts[prev2 .. "\0" .. prev1]
		if t_bucket then
			for w, cnt in pairs(t_bucket) do
				consider(w, 50000 + cnt * 500)
			end
		end
	end

	-- 2. Learned bigram context
	if prev1 then
		local b_bucket = bigram_counts[prev1]
		if b_bucket then
			for w, cnt in pairs(b_bucket) do
				consider(w, 20000 + cnt * 250)
			end
		end
		-- 3. Built-in English/dev bigram context
		local base_b = base_bigram_rank[prev1]
		if base_b then
			for w, rk in pairs(base_b) do
				consider(w, 12000 + rk * 40)
			end
		end
	end

	-- 4. Unigram completion requires >= 2 chars (2-char prefix bucket scan = O(bucket))
	if pref_len >= 2 then
		local p2 = string.sub(pref_low, 1, 2)
		local ub = unigram_buckets[p2]
		if ub then
			for w, cnt in pairs(ub) do
				consider(w, 4000 + cnt * 80)
			end
		end
		local bb = base_buckets[p2]
		if bb then
			for w, rk in pairs(bb) do
				consider(w, 1000 + rk)
			end
		end
	end

	if not best_word then
		return nil, nil
	end

	-- Require a meaningful confidence threshold for 1-char prefixes (must come from bigram/trigram)
	if pref_len == 1 and best_score < 12000 then
		return nil, nil
	end

	local suffix = match_suffix_case(q.prefix, best_word)
	if suffix == "" then
		return nil, nil
	end
	return suffix, q
end

return M
