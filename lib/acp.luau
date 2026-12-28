--!strict
-- Complete ACP v1 JSON-RPC 2.0 stdio client for `agy acp`.

local util = require("./util")

local M = {}

export type TrafficEntry = {
	seq: number,
	at: number,
	dir: "out" | "in" | "err" | "sys",
	method: string,
	id: any?,
	summary: string,
	raw: string,
}

export type Handlers = {
	on_notification: (method: string, params: any) -> (),
	on_request: (id: any, method: string, params: any) -> (),
	on_exit: (status: number, stderr: string) -> (),
	on_stderr: ((line: string) -> ())?,
	on_traffic: ((entry: TrafficEntry) -> ())?,
}

export type ClientOptions = {
	executable: string,
	cwd: string,
	extra_dirs: { string }?,
	skip_permissions: boolean?,
	sandbox_mode: boolean?,
	disable_telemetry: boolean?,
	include_default_customizations: boolean?,
	process_per_session: boolean?,
	max_log_entries: number?,
}

export type Client = {
	child: Child?,
	alive: boolean,
	next_id: number,
	pending: { [string]: (result: any?, err: any?) -> () },
	traffic: { TrafficEntry },
	traffic_seq: number,
	max_log: number,
	handlers: Handlers,
	start: (self: Client, opts: ClientOptions) -> (boolean, string?),
	stop: (self: Client) -> (),
	request: (self: Client, method: string, params: any, cb: ((result: any?, err: any?) -> ())?) -> number,
	notify: (self: Client, method: string, params: any) -> (),
	respond: (self: Client, id: any, result: any?, err: { code: number, message: string }?) -> (),
	initialize: (self: Client, cb: (result: any?, err: any?) -> ()) -> (),
	authenticate: (self: Client, method_id: string, cb: (result: any?, err: any?) -> ()) -> (),
	session_new: (self: Client, cwd: string, mcp_servers: { any }?, cb: (result: any?, err: any?) -> ()) -> (),
	session_load: (self: Client, session_id: string, cwd: string, mcp_servers: { any }?, cb: (result: any?, err: any?) -> ()) -> (),
	session_resume: (self: Client, session_id: string, cwd: string, cb: (result: any?, err: any?) -> ()) -> (),
	session_fork: (self: Client, session_id: string, cwd: string, cb: (result: any?, err: any?) -> ()) -> (),
	session_list: (self: Client, cwd: string?, cursor: string?, cb: (result: any?, err: any?) -> ()) -> (),
	session_close: (self: Client, session_id: string, cb: ((result: any?, err: any?) -> ())?) -> (),
	session_prompt: (self: Client, session_id: string, prompt_blocks: { any }, cb: (result: any?, err: any?) -> ()) -> (),
	session_cancel: (self: Client, session_id: string) -> (),
	set_config_option: (self: Client, session_id: string, config_id: string, value: string, cb: ((result: any?, err: any?) -> ())?) -> (),
	set_mode: (self: Client, session_id: string, mode_id: string, cb: ((result: any?, err: any?) -> ())?) -> (),
}

local ClientMT = {}
ClientMT.__index = ClientMT

local function push_traffic(self: Client, dir: "out" | "in" | "err" | "sys", method: string, id: any?, summary: string, raw: string)
	self.traffic_seq += 1
	local entry: TrafficEntry = {
		seq = self.traffic_seq,
		at = tern.now(),
		dir = dir,
		method = method,
		id = id,
		summary = summary,
		raw = if #raw > 16000 then (util.utf8_prefix_bytes(raw, 16000) .. "… [truncated]") else raw,
	}
	table.insert(self.traffic, entry)
	local max_keep = math.max(10, self.max_log)
	if #self.traffic > max_keep + 64 then
		local keep_start = #self.traffic - max_keep + 1
		local trimmed: { TrafficEntry } = table.create(max_keep)
		for i = keep_start, #self.traffic do
			table.insert(trimmed, self.traffic[i])
		end
		self.traffic = trimmed
	end
	if self.handlers.on_traffic then
		self.handlers.on_traffic(entry)
	end
end

local function summarize_msg(msg: any): (string, string)
	if type(msg) ~= "table" then
		return "raw", tostring(msg)
	end
	if type(msg.method) == "string" then
		local m = msg.method
		if m == "session/update" and type(msg.params) == "table" and type(msg.params.update) == "table" then
			local u = msg.params.update
			local kind = tostring(u.sessionUpdate or "update")
			if kind == "agent_message_chunk" or kind == "agent_thought_chunk" or kind == "user_message_chunk" then
				local txt = if type(u.content) == "table" and type(u.content.text) == "string" then u.content.text else ""
				return m .. ":" .. kind, util.truncate(txt, 72)
			elseif kind == "tool_call" or kind == "tool_call_update" then
				return m .. ":" .. kind,
					string.format("%s [%s] %s", tostring(u.name or u.kind or "tool"), tostring(u.status or ""), util.truncate(tostring(u.title or ""), 48))
			elseif kind == "usage_update" then
				return m .. ":" .. kind, string.format("%s / %s", util.format_tokens(u.used), util.format_tokens(u.size))
			elseif kind == "session_info_update" then
				return m .. ":" .. kind, tostring(u.title or "")
			elseif kind == "available_commands_update" then
				local n = if type(u.availableCommands) == "table" then #u.availableCommands else 0
				return m .. ":" .. kind, string.format("%d commands", n)
			end
			return m .. ":" .. kind, kind
		end
		return m, m
	elseif msg.error ~= nil then
		local emsg = if type(msg.error) == "table" then tostring(msg.error.message or "error") else tostring(msg.error)
		return "error", emsg
	elseif msg.result ~= nil then
		return "result", "ok"
	end
	return "json", ""
end

function M.new(handlers: Handlers, max_log: number?): Client
	local self: any = {
		child = nil,
		alive = false,
		next_id = 0,
		pending = {},
		traffic = {},
		traffic_seq = 0,
		max_log = max_log or 250,
		handlers = handlers,
	}
	return setmetatable(self, ClientMT) :: Client
end

function ClientMT:start(opts: ClientOptions): (boolean, string?)
	self:stop()
	self.max_log = opts.max_log_entries or self.max_log

	local argv: { string } = { opts.executable, "acp" }
	if opts.skip_permissions then
		table.insert(argv, "--dangerously-skip-permissions")
	end
	if opts.sandbox_mode then
		table.insert(argv, "--sandbox")
	end
	if opts.disable_telemetry then
		table.insert(argv, "--disable-telemetry")
	end
	if opts.include_default_customizations == false then
		table.insert(argv, "--include-default-customizations=false")
	end
	if opts.process_per_session then
		table.insert(argv, "--process-per-session")
	end
	if opts.extra_dirs then
		for _, dir in ipairs(opts.extra_dirs) do
			if dir ~= "" then
				table.insert(argv, "--add-dir")
				table.insert(argv, util.normalize_path(dir))
			end
		end
	end

	push_traffic(self, "sys", "spawn", nil, table.concat(argv, " "), util.safe_json({ argv = argv, cwd = opts.cwd }))

	local ok, child_or_err = pcall(tern.process.spawn, argv, {
		cwd = if opts.cwd ~= "" then util.normalize_path(opts.cwd) else nil,
		split = "lines",
		stdout = function(line: string)
			if not self.alive then
				return
			end
			local clean = util.trim(line)
			if clean == "" then
				return
			end
			local dec_ok, msg = pcall(tern.json.decode, clean)
			if not dec_ok or type(msg) ~= "table" then
				push_traffic(self, "in", "non-json", nil, util.truncate(clean, 80), clean)
				return
			end
			local method_label, summary = summarize_msg(msg)
			push_traffic(self, "in", method_label, msg.id, summary, clean)

			-- Server -> Client request (has both method and id)
			if type(msg.method) == "string" and not util.is_null(msg.id) then
				self.handlers.on_request(msg.id, msg.method, msg.params)
				return
			end

			-- Notification (has method, no id)
			if type(msg.method) == "string" then
				self.handlers.on_notification(msg.method, msg.params)
				return
			end

			-- Response to one of our outgoing requests
			if not util.is_null(msg.id) then
				local key = tostring(msg.id)
				local cb = self.pending[key]
				self.pending[key] = nil
				if cb then
					if not util.is_null(msg.error) then
						cb(nil, msg.error)
					else
						cb(msg.result, nil)
					end
				end
			end
		end,
		stderr = function(line: string)
			if not self.alive then
				return
			end
			local clean = util.trim(line)
			if clean == "" then
				return
			end
			push_traffic(self, "err", "stderr", nil, util.truncate(clean, 100), clean)
			if self.handlers.on_stderr then
				self.handlers.on_stderr(clean)
			end
		end,
		exit = function(res: SpawnExit)
			self.alive = false
			self.child = nil
			push_traffic(self, "sys", "exit", nil, string.format("exited (%d)", res.status), res.stderr or "")
			-- Fail all in-flight pending requests cleanly (pcall-guarded so on_exit always runs)
			local pending = self.pending
			self.pending = {}
			for _, cb in pairs(pending) do
				pcall(cb, nil, { code = -32000, message = string.format("Antigravity process exited (%d)", res.status) })
			end
			self.handlers.on_exit(res.status, res.stderr or "")
		end,
	})

	if not ok then
		local err_str = tostring(child_or_err)
		push_traffic(self, "err", "spawn_error", nil, err_str, err_str)
		return false, err_str
	end

	self.child = child_or_err :: Child
	self.alive = true
	return true, nil
end

function ClientMT:stop(): ()
	local child = self.child
	self.child = nil
	self.alive = false
	self.pending = {}
	if child then
		pcall(function()
			child:close_stdin()
		end)
		pcall(function()
			child:kill("terminate")
		end)
	end
end

local function write_json(self: Client, payload: any, method_label: string, id: any?, summary: string): (boolean, string?)
	if not self.alive or not self.child then
		return false, "Antigravity process is not running"
	end
	local enc_ok, encoded = pcall(tern.json.encode, payload)
	if not enc_ok or type(encoded) ~= "string" then
		local err_msg = "Failed to encode ACP JSON: " .. tostring(encoded)
		push_traffic(self, "err", "encode_error", id, err_msg, err_msg)
		return false, err_msg
	end
	push_traffic(self, "out", method_label, id, summary, encoded)
	local ok, err = pcall(function()
		(self.child :: Child):write(encoded .. "\n")
	end)
	if not ok then
		local err_msg = "Failed to write to ACP stdin: " .. tostring(err)
		push_traffic(self, "err", "write_error", id, err_msg, err_msg)
		return false, err_msg
	end
	return true, nil
end

function ClientMT:request(method: string, params: any, cb: ((result: any?, err: any?) -> ())?): number
	self.next_id += 1
	local id = self.next_id
	if cb then
		self.pending[tostring(id)] = cb
	end
	local payload: { [string]: any } = {
		jsonrpc = "2.0",
		id = id,
		method = method,
	}
	if params ~= nil then
		payload.params = params
	end
	local sent, write_err = write_json(self, payload, method, id, method)
	if not sent and cb then
		self.pending[tostring(id)] = nil
		cb(nil, { code = -32001, message = write_err or "Antigravity process is not running" })
	end
	return id
end

function ClientMT:notify(method: string, params: any): ()
	local payload: { [string]: any } = {
		jsonrpc = "2.0",
		method = method,
	}
	if params ~= nil then
		payload.params = params
	end
	write_json(self, payload, method, nil, method)
end

function ClientMT:respond(id: any, result: any?, err: { code: number, message: string }?): ()
	local payload: { [string]: any } = {
		jsonrpc = "2.0",
		id = id,
	}
	if err ~= nil then
		payload.error = err
	else
		payload.result = if result ~= nil then result else {}
	end
	write_json(self, payload, "response", id, if err then ("error: " .. err.message) else "ok")
end

function ClientMT:initialize(cb: (result: any?, err: any?) -> ()): ()
	self:request("initialize", {
		protocolVersion = 1,
		clientCapabilities = {
			fs = { readTextFile = false, writeTextFile = false },
			terminal = false,
		},
		clientInfo = {
			name = "tern-antigravity",
			version = "1.0.0",
		},
	}, cb)
end

function ClientMT:authenticate(method_id: string, cb: (result: any?, err: any?) -> ()): ()
	self:request("authenticate", {
		methodId = method_id,
	}, cb)
end

function ClientMT:session_new(cwd: string, mcp_servers: { any }?, cb: (result: any?, err: any?) -> ()): ()
	self:request("session/new", {
		cwd = util.normalize_path(cwd),
		mcpServers = tern.json.array(mcp_servers or {}),
	}, cb)
end

function ClientMT:session_load(
	session_id: string,
	cwd: string,
	mcp_servers: { any }?,
	cb: (result: any?, err: any?) -> ()
): ()
	self:request("session/load", {
		sessionId = session_id,
		cwd = util.normalize_path(cwd),
		mcpServers = tern.json.array(mcp_servers or {}),
	}, cb)
end

function ClientMT:session_resume(session_id: string, cwd: string, cb: (result: any?, err: any?) -> ()): ()
	self:request("session/resume", {
		sessionId = session_id,
		cwd = util.normalize_path(cwd),
	}, cb)
end

function ClientMT:session_fork(session_id: string, cwd: string, cb: (result: any?, err: any?) -> ()): ()
	self:request("session/fork", {
		sessionId = session_id,
		cwd = util.normalize_path(cwd),
	}, cb)
end

function ClientMT:session_list(cwd: string?, cursor: string?, cb: (result: any?, err: any?) -> ()): ()
	local params: { [string]: any } = {}
	if cwd and cwd ~= "" then
		params.cwd = util.normalize_path(cwd)
	end
	if cursor and cursor ~= "" then
		params.cursor = cursor
	end
	self:request("session/list", params, cb)
end

function ClientMT:session_close(session_id: string, cb: ((result: any?, err: any?) -> ())?): ()
	self:request("session/close", {
		sessionId = session_id,
	}, cb)
end

function ClientMT:session_prompt(session_id: string, prompt_blocks: { any }, cb: (result: any?, err: any?) -> ()): ()
	self:request("session/prompt", {
		sessionId = session_id,
		prompt = tern.json.array(prompt_blocks),
	}, cb)
end

function ClientMT:session_cancel(session_id: string): ()
	self:notify("session/cancel", {
		sessionId = session_id,
	})
end

function ClientMT:set_config_option(
	session_id: string,
	config_id: string,
	value: string,
	cb: ((result: any?, err: any?) -> ())?
): ()
	self:request("session/set_config_option", {
		sessionId = session_id,
		configId = config_id,
		value = value,
	}, cb)
end

function ClientMT:set_mode(session_id: string, mode_id: string, cb: ((result: any?, err: any?) -> ())?): ()
	self:request("session/set_mode", {
		sessionId = session_id,
		modeId = mode_id,
	}, cb)
end

return M
