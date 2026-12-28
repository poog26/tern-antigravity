--!strict
-- Reads/writes Antigravity's native config files under ~/.gemini/
-- (antigravity-cli/settings.json, config/hooks.json, config/mcp_config.json, config/config.json).

local util = require("./util")

local M = {}

export type AgyCliSettings = {
	path: string,
	exists: boolean,
	allowNonWorkspaceAccess: boolean,
	toolPermission: string,
	trustedWorkspaces: { string },
	raw: { [string]: any },
}

export type HookSummary = {
	plugin: string,
	event: string,
	command: string,
	timeout: number?,
}

export type McpSummary = {
	name: string,
	endpoint: string,
	tools: { string },
	timeout: number?,
}

export type AgyEnvironment = {
	gemini_dir: string,
	cli_settings: AgyCliSettings,
	hooks_path: string,
	hooks: { HookSummary },
	mcp_path: string,
	mcp_servers: { McpSummary },
	config_path: string,
	plugins: { { name: string, enabled: boolean } },
	agents_md_path: string,
	agents_md_exists: boolean,
}

local function gemini_root(): string
	local home = tern.getenv("USERPROFILE") or tern.getenv("HOME") or ""
	if home == "" then
		return ""
	end
	return util.join_path(home, ".gemini")
end

local function read_json_file(path: string): (any?, boolean)
	if path == "" then
		return nil, false
	end
	local ok_ex, exists = pcall(tern.fs.exists, path)
	if not ok_ex or not exists then
		return nil, false
	end
	local ok_rd, content = pcall(tern.fs.read, path, 256 * 1024)
	if not ok_rd or type(content) ~= "string" then
		return nil, true
	end
	local ok_dec, parsed = pcall(tern.json.decode, content)
	if not ok_dec then
		return nil, true
	end
	return parsed, true
end

function M.load_cli_settings(): AgyCliSettings
	local root = gemini_root()
	local path = if root ~= "" then util.join_path(util.join_path(root, "antigravity-cli"), "settings.json") else ""
	local parsed, exists = read_json_file(path)
	local raw: { [string]: any } = if type(parsed) == "table" then parsed else {}

	local trusted: { string } = {}
	if type(raw.trustedWorkspaces) == "table" then
		for _, w in ipairs(raw.trustedWorkspaces) do
			if type(w) == "string" and w ~= "" then
				table.insert(trusted, w)
			end
		end
	end

	return {
		path = path,
		exists = exists,
		allowNonWorkspaceAccess = raw.allowNonWorkspaceAccess == true,
		toolPermission = if type(raw.toolPermission) == "string" then raw.toolPermission else "ask-every-time",
		trustedWorkspaces = trusted,
		raw = raw,
	}
end

function M.save_cli_settings(cli: AgyCliSettings): (boolean, string?)
	if cli.path == "" then
		return false, "Could not locate ~/.gemini directory"
	end
	-- Re-read disk right before saving so concurrent edits by `agy` aren't clobbered,
	-- and refuse to overwrite if an existing settings.json failed to parse.
	local latest_parsed, latest_exists = read_json_file(cli.path)
	if latest_exists and type(latest_parsed) ~= "table" then
		return false, "Refusing to overwrite unreadable/malformed settings.json"
	end
	local base_raw: { [string]: any } = if type(latest_parsed) == "table" then latest_parsed else cli.raw
	local out: { [string]: any } = {}
	for k, v in pairs(base_raw) do
		out[k] = v
	end
	out.allowNonWorkspaceAccess = cli.allowNonWorkspaceAccess
	out.toolPermission = cli.toolPermission
	out.trustedWorkspaces = tern.json.array(cli.trustedWorkspaces)

	local ok_enc, encoded = pcall(tern.json.encode, out, true)
	if not ok_enc or type(encoded) ~= "string" then
		return false, "Failed to encode settings JSON"
	end
	local parent = string.match(cli.path, "^(.*)[\\/][^\\/]+$")
	if parent and parent ~= "" then
		pcall(tern.fs.mkdir, parent)
	end
	local ok_wr, err = pcall(tern.fs.write, cli.path, encoded .. "\n")
	if not ok_wr then
		return false, tostring(err)
	end
	cli.raw = out
	cli.exists = true
	return true, nil
end

function M.load_environment(): AgyEnvironment
	local root = gemini_root()
	local cli_settings = M.load_cli_settings()

	local cfg_dir = if root ~= "" then util.join_path(root, "config") else ""
	local hooks_path = if cfg_dir ~= "" then util.join_path(cfg_dir, "hooks.json") else ""
	local hooks: { HookSummary } = {}
	local hooks_json, _ = read_json_file(hooks_path)
	if type(hooks_json) == "table" then
		for plugin_name, events in pairs(hooks_json) do
			if type(events) == "table" then
				for ev_name, list in pairs(events) do
					if type(list) == "table" then
						for _, h in ipairs(list) do
							if type(h) == "table" then
								table.insert(hooks, {
									plugin = tostring(plugin_name),
									event = tostring(ev_name),
									command = tostring(h.command or h.type or ""),
									timeout = if type(h.timeout) == "number" then h.timeout else nil,
								})
							end
						end
					end
				end
			end
		end
	end
	table.sort(hooks, function(a, b)
		if a.plugin ~= b.plugin then
			return a.plugin < b.plugin
		end
		return a.event < b.event
	end)

	local mcp_path = if cfg_dir ~= "" then util.join_path(cfg_dir, "mcp_config.json") else ""
	local mcp_servers: { McpSummary } = {}
	local mcp_json, _ = read_json_file(mcp_path)
	if type(mcp_json) == "table" and type(mcp_json.mcpServers) == "table" then
		for name, cfg in pairs(mcp_json.mcpServers) do
			if type(cfg) == "table" then
				local tools: { string } = {}
				if type(cfg.enabledTools) == "table" then
					for _, t in ipairs(cfg.enabledTools) do
						if type(t) == "string" then
							table.insert(tools, t)
						end
					end
				end
				local ep = tostring(cfg.serverUrl or cfg.url or cfg.command or "")
				table.insert(mcp_servers, {
					name = tostring(name),
					endpoint = ep,
					tools = tools,
					timeout = if type(cfg.timeoutSeconds) == "number" then cfg.timeoutSeconds else nil,
				})
			end
		end
	end
	table.sort(mcp_servers, function(a, b)
		return a.name < b.name
	end)

	local config_path = if cfg_dir ~= "" then util.join_path(cfg_dir, "config.json") else ""
	local plugins: { { name: string, enabled: boolean } } = {}
	local cfg_json, _ = read_json_file(config_path)
	if type(cfg_json) == "table" and type(cfg_json.plugins) == "table" then
		for pname, pcfg in pairs(cfg_json.plugins) do
			local enabled = if type(pcfg) == "table" then (pcfg.enabled ~= false) else (pcfg == true)
			table.insert(plugins, { name = tostring(pname), enabled = enabled })
		end
	end
	table.sort(plugins, function(a, b)
		return a.name < b.name
	end)

	local agents_md_path = if root ~= "" then util.join_path(root, "AGENTS.md") else ""
	local ok_md, md_exists = pcall(tern.fs.exists, agents_md_path)

	return {
		gemini_dir = root,
		cli_settings = cli_settings,
		hooks_path = hooks_path,
		hooks = hooks,
		mcp_path = mcp_path,
		mcp_servers = mcp_servers,
		config_path = config_path,
		plugins = plugins,
		agents_md_path = agents_md_path,
		agents_md_exists = ok_md and md_exists == true,
	}
end

return M
