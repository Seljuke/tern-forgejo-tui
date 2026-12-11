--!strict
-- Trusted Forgejo host registry, RAM-only token resolution, git remote detection, and repo pin guard.

local url = require("./url")

local M = {}

export type TokenSource =
	{ kind: "mock", token: string, token_file: string? }
	| { kind: "env", name: string }
	| { kind: "cmd", argv: { string } }
	| { kind: "file", path: string }
	| { kind: "keychain", service: string, account: string }
	| { kind: "tea_file", path: string, login_name: string }

export type TrustedProfile = {
	host: string,
	api_origin: string,
	subfolder: string?,
	mode: "mock" | "config" | "env" | "tea",
	auth_scheme: "token" | "Bearer",
	token_source: TokenSource,
	ssh_host: string?,
	is_default: boolean?,
}

export type TokenInfo = {
	token: string,
	gen: number,
	source: "mock" | "config" | "env" | "tea",
}

local TTL_MS = 300000
local GIT_BINS = { "git", "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git" }
local SECRET_TOOL_BINS = { "secret-tool", "/usr/bin/secret-tool", "/usr/local/bin/secret-tool" }

local profiles_by_host: { [string]: TrustedProfile } = {}
local profile_order: { string } = {}
local ssh_host_map: { [string]: string } = {}
local config_default_host: string? = nil
local tea_default_host: string? = nil
local profiles_loaded = false

local token_cache: {
	[string]: { token: string, gen: number, source: "mock" | "config" | "env" | "tea", expires_at: number },
} = {}
local in_flight: { [string]: { cbs: { (TokenInfo?, string?) -> () } } } = {}
local token_gen_seq = 0

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function unquote_yaml(s: string): string
	local t = trim(s)
	if #t >= 2 then
		local first = string.sub(t, 1, 1)
		local last = string.sub(t, -1)
		if (first == '"' and last == '"') or (first == "'" and last == "'") then
			return string.sub(t, 2, -2)
		end
	end
	return t
end

local function strip_trailing_sep(s: string): string
	return (string.gsub(s, "[/\\]+$", ""))
end

local function user_home(): string
	local h = trim(tern.getenv("HOME"))
	if h ~= "" then
		return strip_trailing_sep(h)
	end
	local up = trim(tern.getenv("USERPROFILE"))
	if up ~= "" then
		return strip_trailing_sep(up)
	end
	local hd = trim(tern.getenv("HOMEDRIVE"))
	local hp = trim(tern.getenv("HOMEPATH"))
	if hd ~= "" and hp ~= "" then
		return strip_trailing_sep(hd .. hp)
	end
	return ""
end

local function expand_home(path: string): string
	local p = trim(path)
	if p == "~" then
		return user_home()
	end
	if string.sub(p, 1, 2) == "~/" or string.sub(p, 1, 2) == "~\\" then
		local home = user_home()
		if home ~= "" then
			return home .. string.sub(p, 2)
		end
	end
	return p
end

local function sanitize_subfolder(raw: string?): string?
	local s = unquote_yaml(raw or "")
	s = string.gsub(s, "^/+", "")
	s = string.gsub(s, "/+$", "")
	if s == "" then
		return nil
	end
	if string.find(s, "[%s%?#@\\]") ~= nil or string.find(s, "..", 1, true) ~= nil then
		return nil
	end
	return s
end

local function read_text_file(path: string, limit: number): string?
	local ok_r, raw = pcall(tern.fs.read, path, limit)
	if not ok_r and type(raw) == "string" and string.find(string.lower(raw), "symlink", 1, true) ~= nil then
		ok_r, raw = pcall(tern.fs.read, path)
	end
	if ok_r and type(raw) == "string" then
		return raw
	end
	return nil
end

local function first_non_empty_line(raw: string?): string
	if type(raw) ~= "string" or raw == "" then
		return ""
	end
	local i = 1
	local n = #raw
	while i <= n do
		local nl = string.find(raw, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(raw, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(raw, i)
			i = n + 1
		end
		local cleaned = trim(string.gsub(line, "\r$", ""))
		if cleaned ~= "" then
			return cleaned
		end
	end
	return ""
end

local function normalize_auth_scheme(raw: any): "token" | "Bearer"
	if type(raw) == "string" and string.lower(trim(raw)) == "bearer" then
		return "Bearer"
	end
	return "token"
end

local function hosts_json_paths(): { string }
	local out: { string } = {}
	local explicit = trim(tern.getenv("TERN_FORGEJO_CONFIG"))
	if explicit ~= "" then
		table.insert(out, expand_home(explicit))
	end
	local xdg = strip_trailing_sep(trim(tern.getenv("XDG_CONFIG_HOME")))
	local home = user_home()
	local appdata = strip_trailing_sep(trim(tern.getenv("APPDATA")))
	if xdg ~= "" then
		table.insert(out, xdg .. "/tern-forgejo-tui/hosts.json")
	end
	if tern.runtime.os == "windows" and appdata ~= "" then
		table.insert(out, appdata .. "/tern-forgejo-tui/hosts.json")
	end
	if home ~= "" then
		table.insert(out, home .. "/.config/tern-forgejo-tui/hosts.json")
		if tern.runtime.os == "macos" then
			table.insert(out, home .. "/Library/Application Support/tern-forgejo-tui/hosts.json")
		end
	end
	return out
end

local function tea_config_paths(): { string }
	local out: { string } = {}
	local xdg = strip_trailing_sep(trim(tern.getenv("XDG_CONFIG_HOME")))
	local home = user_home()
	local appdata = strip_trailing_sep(trim(tern.getenv("APPDATA")))
	if xdg ~= "" then
		table.insert(out, xdg .. "/tea/config.yml")
	end
	if tern.runtime.os == "macos" and home ~= "" then
		table.insert(out, home .. "/Library/Application Support/tea/config.yml")
	elseif tern.runtime.os == "windows" and appdata ~= "" then
		table.insert(out, appdata .. "/tea/config.yml")
	end
	if home ~= "" then
		table.insert(out, home .. "/.config/tea/config.yml")
		table.insert(out, home .. "/.tea/tea.yml")
	end
	return out
end

local function register_profile(profile: TrustedProfile)
	-- First registration per canonical host wins.
	if profiles_by_host[profile.host] ~= nil then
		return
	end
	table.insert(profile_order, profile.host)
	profiles_by_host[profile.host] = profile
	if profile.ssh_host ~= nil and profile.ssh_host ~= profile.host and ssh_host_map[profile.ssh_host] == nil then
		ssh_host_map[profile.ssh_host] = profile.host
	end
end

local function parse_https_origin(raw_origin: string?, fallback_host: string, subfolder: string?): (string?, string?)
	local origin = trim(raw_origin)
	if origin == "" then
		origin = "https://" .. fallback_host
	end
	if string.sub(origin, 1, 8) ~= "https://" then
		return nil, nil
	end
	origin = string.gsub(origin, "/+$", "")
	local rest = string.sub(origin, 9)
	local authority, path = string.match(rest, "^([^/%?#]+)(.*)$")
	if authority == nil or string.find(authority, "@", 1, true) ~= nil then
		return nil, nil
	end
	local canon = url.canonical_host((string.gsub(authority, ":443$", "")))
	if canon == nil then
		return nil, nil
	end
	local origin_sub = sanitize_subfolder(path)
	local sub = subfolder or origin_sub
	local normalized = "https://" .. canon
	if sub ~= nil then
		normalized = normalized .. "/" .. sub
	end
	return normalized, sub
end

local function load_hosts_json_config()
	for _, cfg_path in hosts_json_paths() do
		local ok_exists, exists = pcall(tern.fs.exists, cfg_path)
		if ok_exists and exists then
			local raw = read_text_file(cfg_path, 262144)
			if raw ~= nil then
				local ok_dec, parsed = pcall(tern.json.decode, raw)
				if ok_dec and type(parsed) == "table" then
					if type(parsed.default_host) == "string" then
						config_default_host = url.canonical_host(trim(parsed.default_host))
					end
					if type(parsed.hosts) == "table" then
						-- Sort host keys for deterministic registration order.
						local keys: { string } = {}
						for k, _ in parsed.hosts do
							if type(k) == "string" then
								table.insert(keys, k)
							end
						end
						table.sort(keys)
						for _, raw_host in keys do
							local entry = parsed.hosts[raw_host]
							local host = url.canonical_host(trim(raw_host))
							if host ~= nil and type(entry) == "table" and profiles_by_host[host] == nil then
								local sub = sanitize_subfolder(if type(entry.subfolder) == "string" then entry.subfolder else nil)
								local api_origin, eff_sub = parse_https_origin(
									if type(entry.api_origin) == "string" then entry.api_origin else nil,
									host,
									sub
								)
								-- Deliberately ignore/reject inline plaintext "token" fields in hosts.json.
								local source: TokenSource? = nil
								if type(entry.token_cmd) == "table" and #entry.token_cmd > 0 then
									local argv: { string } = {}
									local valid = true
									for i = 1, #entry.token_cmd do
										if type(entry.token_cmd[i]) ~= "string" or entry.token_cmd[i] == "" then
											valid = false
											break
										end
										table.insert(argv, entry.token_cmd[i])
									end
									if valid and #argv > 0 then
										source = { kind = "cmd", argv = argv }
									end
								end
								if
									source == nil
									and type(entry.keychain) == "table"
									and type(entry.keychain.service) == "string"
									and trim(entry.keychain.service) ~= ""
									and type(entry.keychain.account) == "string"
									and trim(entry.keychain.account) ~= ""
								then
									source = {
										kind = "keychain",
										service = trim(entry.keychain.service),
										account = trim(entry.keychain.account),
									}
								end
								if source == nil and type(entry.token_file) == "string" and trim(entry.token_file) ~= "" then
									source = { kind = "file", path = expand_home(entry.token_file) }
								end
								if source == nil and type(entry.token_env) == "string" and trim(entry.token_env) ~= "" then
									source = { kind = "env", name = trim(entry.token_env) }
								end

								if api_origin ~= nil and source ~= nil then
									local ssh_host = if type(entry.ssh_host) == "string"
										then url.canonical_host(trim(entry.ssh_host))
										else nil
									register_profile({
										host = host,
										api_origin = api_origin,
										subfolder = eff_sub,
										mode = "config",
										auth_scheme = normalize_auth_scheme(entry.auth_scheme),
										token_source = source,
										ssh_host = ssh_host,
										is_default = (config_default_host == host),
									})
								end
							end
						end
					end
				end
			end
			break
		end
	end
end

type TeaLoginMeta = {
	name: string,
	url: string?,
	ssh_host: string?,
	is_default: boolean,
	auth_method: string?,
}

-- Parses ONLY non-secret routing metadata from tea's config.yml; never stores tokens in profiles.
local function parse_tea_logins_meta(content: string): { TeaLoginMeta }
	local out: { TeaLoginMeta } = {}
	local in_logins = false
	local current: TeaLoginMeta? = nil

	local i = 1
	local n = #content
	while i <= n do
		local nl = string.find(content, "\n", i, true)
		local raw_line: string
		if nl ~= nil then
			raw_line = string.sub(content, i, nl - 1)
			i = nl + 1
		else
			raw_line = string.sub(content, i)
			i = n + 1
		end
		local line = string.gsub(raw_line, "\r$", "")
		local stripped = trim(line)

		if stripped ~= "" and string.sub(stripped, 1, 1) ~= "#" then
			local spaces = string.match(line, "^( *)") or ""
			local indent = #spaces

			if not in_logins then
				if indent == 0 and string.match(stripped, "^logins%s*:") ~= nil then
					in_logins = true
				end
			else
				local is_item = string.sub(stripped, 1, 2) == "- " or stripped == "-"
				if indent == 0 and not is_item then
					break
				end

				local kv_str = stripped
				if is_item then
					current = {
						name = "",
						url = nil,
						ssh_host = nil,
						is_default = false,
						auth_method = nil,
					}
					table.insert(out, current)
					kv_str = trim(string.sub(stripped, 2))
				end

				if current ~= nil and kv_str ~= "" then
					local k, v = string.match(kv_str, "^([A-Za-z0-9_%-]+)%s*:%s*(.*)$")
					if k ~= nil and v ~= nil then
						local val = unquote_yaml(v)
						if k == "name" then
							current.name = val
						elseif k == "url" then
							current.url = val
						elseif k == "ssh_host" then
							current.ssh_host = val
						elseif k == "default" then
							current.is_default = (string.lower(val) == "true")
						elseif k == "auth_method" then
							current.auth_method = string.lower(val)
						end
					end
				end
			end
		end
	end

	return out
end

-- Reads the token for a single matching tea login on demand inside resolve_token only.
local function read_tea_login_token(path: string, login_name: string): (string?, string?)
	local raw = read_text_file(path, 262144)
	if raw == nil then
		return nil, "Could not read tea config file: " .. path
	end

	local in_logins = false
	local cur_name = ""
	local cur_token = ""
	local cur_auth_method = ""
	local matched = false

	local function check_current(): (boolean, string?, string?)
		if cur_name == login_name then
			if cur_auth_method == "oauth" then
				return true,
					nil,
					"tea login '"
						.. login_name
						.. "' uses OAuth stored in OS credstore. Configure token_cmd, keychain, or token_env in ~/.config/tern-forgejo-tui/hosts.json."
			end
			if cur_token ~= "" then
				return true, cur_token, nil
			end
			return true, nil, "tea login '" .. login_name .. "' has no token in " .. path .. "."
		end
		return false, nil, nil
	end

	local i = 1
	local n = #raw
	while i <= n do
		local nl = string.find(raw, "\n", i, true)
		local raw_line: string
		if nl ~= nil then
			raw_line = string.sub(raw, i, nl - 1)
			i = nl + 1
		else
			raw_line = string.sub(raw, i)
			i = n + 1
		end
		local line = string.gsub(raw_line, "\r$", "")
		local stripped = trim(line)

		if stripped ~= "" and string.sub(stripped, 1, 1) ~= "#" then
			local spaces = string.match(line, "^( *)") or ""
			local indent = #spaces

			if not in_logins then
				if indent == 0 and string.match(stripped, "^logins%s*:") ~= nil then
					in_logins = true
				end
			else
				local is_item = string.sub(stripped, 1, 2) == "- " or stripped == "-"
				if indent == 0 and not is_item then
					break
				end

				local kv_str = stripped
				if is_item then
					if matched then
						local hit, tok, err = check_current()
						if hit then
							return tok, err
						end
					end
					matched = true
					cur_name = ""
					cur_token = ""
					cur_auth_method = ""
					kv_str = trim(string.sub(stripped, 2))
				end

				if matched and kv_str ~= "" then
					local k, v = string.match(kv_str, "^([A-Za-z0-9_%-]+)%s*:%s*(.*)$")
					if k ~= nil and v ~= nil then
						local val = unquote_yaml(v)
						if k == "name" then
							cur_name = val
						elseif k == "token" then
							cur_token = val
						elseif k == "auth_method" then
							cur_auth_method = string.lower(val)
						end
					end
				end
			end
		end
	end

	if matched then
		local hit, tok, err = check_current()
		if hit then
			return tok, err
		end
	end

	return nil, "tea login '" .. login_name .. "' not found in " .. path .. "."
end

local function load_tea_config()
	for _, cfg_path in tea_config_paths() do
		local ok_exists, exists = pcall(tern.fs.exists, cfg_path)
		if ok_exists and exists then
			local raw = read_text_file(cfg_path, 262144)
			if raw ~= nil then
				local entries = parse_tea_logins_meta(raw)
				for _, entry in entries do
					local raw_url = trim(entry.url)
					if string.sub(raw_url, 1, 8) == "https://" then
						local rest = string.sub(raw_url, 9)
						local authority, path = string.match(rest, "^([^/%?#]+)(.*)$")
						if authority ~= nil and string.find(authority, "@", 1, true) == nil then
							local host = url.canonical_host((string.gsub(authority, ":443$", "")))
							if host ~= nil then
								if entry.is_default and tea_default_host == nil then
									tea_default_host = host
								end
								if profiles_by_host[host] == nil then
									local sub = sanitize_subfolder(path)
									local origin = "https://" .. host .. (if sub ~= nil then ("/" .. sub) else "")
									local ssh_host = if entry.ssh_host ~= nil and entry.ssh_host ~= ""
										then url.canonical_host(entry.ssh_host)
										else nil
									local login_name = if entry.name ~= "" then entry.name else host
									register_profile({
										host = host,
										api_origin = origin,
										subfolder = sub,
										mode = "tea",
										auth_scheme = "token",
										token_source = {
											kind = "tea_file",
											path = cfg_path,
											login_name = login_name,
										},
										ssh_host = ssh_host,
										is_default = entry.is_default,
									})
								end
							end
						end
					end
				end
			end
			break
		end
	end
end

function M.refresh_profiles()
	profiles_by_host = {}
	profile_order = {}
	ssh_host_map = {}
	config_default_host = nil
	tea_default_host = nil

	-- 1) Test-only loopback mock profile: requires ALL three env vars AND strict loopback origin.
	local mock_host = url.canonical_host(trim(tern.getenv("TERN_FORGEJO_MOCK_HOST")))
	local mock_origin = trim(tern.getenv("TERN_FORGEJO_MOCK_ORIGIN"))
	local mock_token = trim(tern.getenv("TERN_FORGEJO_MOCK_TOKEN"))
	local mock_token_file = trim(tern.getenv("TERN_FORGEJO_MOCK_TOKEN_FILE"))
	if
		mock_host ~= nil
		and mock_token ~= ""
		and string.match(mock_origin, "^http://127%.0%.0%.1:%d+$") ~= nil
	then
		register_profile({
			host = mock_host,
			api_origin = mock_origin,
			subfolder = nil,
			mode = "mock",
			auth_scheme = "token",
			token_source = {
				kind = "mock",
				token = mock_token,
				token_file = if mock_token_file ~= "" then mock_token_file else nil,
			},
			is_default = true,
		})
	end

	-- 2) Plugin JSON config (~/.config/tern-forgejo-tui/hosts.json or TERN_FORGEJO_CONFIG).
	load_hosts_json_config()

	-- 3) Single-host environment variable shorthand.
	local env_host = url.canonical_host(trim(tern.getenv("TERN_FORGEJO_HOST")))
	if env_host ~= nil and profiles_by_host[env_host] == nil then
		local tok_var: string? = nil
		if trim(tern.getenv("TERN_FORGEJO_TOKEN")) ~= "" then
			tok_var = "TERN_FORGEJO_TOKEN"
		elseif trim(tern.getenv("FORGEJO_TOKEN")) ~= "" then
			tok_var = "FORGEJO_TOKEN"
		end
		if tok_var ~= nil then
			local sub = sanitize_subfolder(tern.getenv("TERN_FORGEJO_SUBFOLDER"))
			local origin = "https://" .. env_host .. (if sub ~= nil then ("/" .. sub) else "")
			register_profile({
				host = env_host,
				api_origin = origin,
				subfolder = sub,
				mode = "env",
				auth_scheme = normalize_auth_scheme(tern.getenv("TERN_FORGEJO_AUTH_SCHEME")),
				token_source = { kind = "env", name = tok_var },
				is_default = true,
			})
		end
	end

	-- 4) Optional read-only tea CLI config discovery.
	load_tea_config()

	profiles_loaded = true
end

local function ensure_profiles()
	if not profiles_loaded then
		M.refresh_profiles()
	end
end

function M.get_profile(raw_host: string?): (TrustedProfile?, string?)
	ensure_profiles()
	local canon = url.canonical_host(raw_host)
	if canon == nil then
		local display = if type(raw_host) == "string" and raw_host ~= "" then raw_host else "(empty)"
		return nil, "Invalid Forgejo hostname '" .. display .. "'."
	end
	local profile = profiles_by_host[canon]
	if profile == nil then
		local mapped = ssh_host_map[canon]
		if mapped ~= nil then
			profile = profiles_by_host[mapped]
		end
	end
	if profile == nil then
		local cfg_hint = if tern.runtime.os == "windows"
			then "%APPDATA%\\tern-forgejo-tui\\hosts.json"
			else "~/.config/tern-forgejo-tui/hosts.json"
		return nil,
			"Host '"
				.. canon
				.. "' is not configured for Forgejo. Add it to "
				.. cfg_hint
				.. " or set TERN_FORGEJO_HOST and TERN_FORGEJO_TOKEN."
	end
	return profile, nil
end

function M.list_trusted_hosts(): { string }
	ensure_profiles()
	local mocks: { string } = {}
	local self_hosted: { string } = {}
	local codeberg: { string } = {}
	for _, h in profile_order do
		local p = profiles_by_host[h]
		if p ~= nil then
			if p.mode == "mock" then
				table.insert(mocks, h)
			elseif h == "codeberg.org" then
				table.insert(codeberg, h)
			else
				table.insert(self_hosted, h)
			end
		end
	end
	local out: { string } = {}
	for _, h in mocks do
		table.insert(out, h)
	end
	for _, h in self_hosted do
		table.insert(out, h)
	end
	for _, h in codeberg do
		table.insert(out, h)
	end
	return out
end

function M.default_host(saved_kv_host: string?): string?
	ensure_profiles()
	local mock_host = url.canonical_host(trim(tern.getenv("TERN_FORGEJO_MOCK_HOST")))
	if mock_host ~= nil and profiles_by_host[mock_host] ~= nil and profiles_by_host[mock_host].mode == "mock" then
		return mock_host
	end

	local env_host = url.canonical_host(trim(tern.getenv("TERN_FORGEJO_HOST")))
	if env_host ~= nil and profiles_by_host[env_host] ~= nil then
		return env_host
	end

	if config_default_host ~= nil and profiles_by_host[config_default_host] ~= nil then
		return config_default_host
	end

	if tea_default_host ~= nil and profiles_by_host[tea_default_host] ~= nil then
		return tea_default_host
	end

	local kv_host = url.canonical_host(saved_kv_host)
	if kv_host ~= nil and profiles_by_host[kv_host] ~= nil then
		return kv_host
	end

	local ordered = M.list_trusted_hosts()
	if #ordered > 0 then
		return ordered[1]
	end
	return nil
end

function M.pin_repo(): string?
	local raw = trim(tern.getenv("TERN_FORGEJO_PIN_REPO"))
	if raw == "" then
		return nil
	end
	return url.clean_repo_path(raw)
end

function M.is_repo_allowed(repo_path: string?): boolean
	local pin = M.pin_repo()
	if pin == nil then
		return true
	end
	local clean = url.clean_repo_path(repo_path)
	if clean == nil then
		return false
	end
	return string.lower(clean) == string.lower(pin)
end

function M.invalidate_if_gen(host: string, used_gen: number)
	local canon = url.canonical_host(host)
	if canon == nil then
		return
	end
	local cached = token_cache[canon]
	if cached ~= nil and cached.gen == used_gen then
		token_cache[canon] = nil
	end
end

function M.cached_source(host: string?): string?
	local canon = url.canonical_host(host)
	if canon == nil then
		return nil
	end
	local cached = token_cache[canon]
	if cached ~= nil then
		return cached.source
	end
	local profile = profiles_by_host[canon]
	return if profile ~= nil then profile.mode else nil
end

local function store_and_deliver(
	host: string,
	source: "mock" | "config" | "env" | "tea",
	tok: string,
	cb_single: ((TokenInfo?, string?) -> ())?
)
	token_gen_seq += 1
	local gen = token_gen_seq
	token_cache[host] = {
		token = tok,
		gen = gen,
		source = source,
		expires_at = tern.now() + TTL_MS,
	}
	local info: TokenInfo = { token = tok, gen = gen, source = source }
	if cb_single ~= nil then
		cb_single(info, nil)
		return
	end
	local pending = in_flight[host]
	in_flight[host] = nil
	if pending ~= nil then
		for _, fn in pending.cbs do
			pcall(fn, info, nil)
		end
	end
end

local function fail_in_flight(host: string, err: string)
	local pending = in_flight[host]
	in_flight[host] = nil
	if pending ~= nil then
		for _, fn in pending.cbs do
			pcall(fn, nil, err)
		end
	end
end

local function spawn_token_argv(
	host: string,
	source_mode: "mock" | "config" | "env" | "tea",
	argv: { string },
	timeout_ms: number,
	err_prefix: string,
	on_spawn_fail: (() -> ())?
)
	local ok = pcall(function()
		tern.process.run(
			argv,
			{
				cwd = tern.plugin.data,
				timeout_ms = timeout_ms,
				env = { NO_COLOR = "1" },
			},
			function(r)
				if r.timed_out then
					fail_in_flight(host, err_prefix .. " timed out for " .. host .. ".")
					return
				end
				if r.status ~= 0 then
					fail_in_flight(host, err_prefix .. " failed for " .. host .. " (exit " .. tostring(r.status) .. ").")
					return
				end
				-- Never log stdout/stderr or token values.
				local tok = first_non_empty_line(r.stdout)
				if tok == "" then
					fail_in_flight(host, err_prefix .. " returned an empty token for " .. host .. ".")
					return
				end
				store_and_deliver(host, source_mode, tok, nil)
			end
		)
	end)
	if not ok then
		if on_spawn_fail ~= nil then
			on_spawn_fail()
		else
			fail_in_flight(host, err_prefix .. " could not execute command for " .. host .. ".")
		end
	end
end

local function spawn_linux_secret_tool(
	host: string,
	source_mode: "mock" | "config" | "env" | "tea",
	service: string,
	account: string,
	idx: number
)
	local bin = SECRET_TOOL_BINS[idx]
	if bin == nil then
		fail_in_flight(host, "secret-tool not found in PATH for keychain lookup on " .. host .. ".")
		return
	end
	spawn_token_argv(
		host,
		source_mode,
		{ bin, "lookup", "service", service, "account", account },
		5000,
		"Keychain lookup",
		function()
			spawn_linux_secret_tool(host, source_mode, service, account, idx + 1)
		end
	)
end

function M.resolve_token(host: string, force_refresh: boolean, cb: (TokenInfo?, string?) -> ())
	local profile, perr = M.get_profile(host)
	if profile == nil then
		cb(nil, perr)
		return
	end

	local h = profile.host
	local now_ms = tern.now()
	if not force_refresh then
		local cached = token_cache[h]
		if cached ~= nil and now_ms < cached.expires_at then
			cb({ token = cached.token, gen = cached.gen, source = cached.source }, nil)
			return
		end
	end

	local src = profile.token_source
	if src.kind == "mock" then
		local tok = src.token
		if src.token_file ~= nil then
			local raw = read_text_file(src.token_file, 4096)
			local line = first_non_empty_line(raw)
			if line ~= "" then
				tok = line
			end
		end
		if tok == "" then
			cb(nil, "Mock token is empty for " .. h .. ".")
			return
		end
		store_and_deliver(h, "mock", tok, cb)
		return
	elseif src.kind == "env" then
		local tok = trim(tern.getenv(src.name))
		if tok == "" then
			cb(nil, "Environment variable " .. src.name .. " is empty for " .. h .. ".")
			return
		end
		store_and_deliver(h, profile.mode, tok, cb)
		return
	elseif src.kind == "file" then
		local raw = read_text_file(src.path, 4096)
		local tok = first_non_empty_line(raw)
		if tok == "" then
			cb(nil, "Could not read non-empty token from " .. src.path .. " for " .. h .. ".")
			return
		end
		store_and_deliver(h, profile.mode, tok, cb)
		return
	elseif src.kind == "tea_file" then
		local tok, terr = read_tea_login_token(src.path, src.login_name)
		if tok == nil then
			cb(nil, terr or ("Could not read tea token for " .. h .. "."))
			return
		end
		store_and_deliver(h, "tea", tok, cb)
		return
	end

	-- Async subprocess sources (cmd / keychain): coalesce concurrent lookups per host.
	local pending = in_flight[h]
	if pending ~= nil then
		table.insert(pending.cbs, cb)
		return
	end
	in_flight[h] = { cbs = { cb } }

	if src.kind == "keychain" then
		if tern.runtime.os == "macos" then
			spawn_token_argv(
				h,
				profile.mode,
				{ "/usr/bin/security", "find-generic-password", "-s", src.service, "-a", src.account, "-w" },
				5000,
				"Keychain lookup",
				nil
			)
		elseif tern.runtime.os == "windows" then
			fail_in_flight(
				h,
				"Keychain lookup is not supported on Windows for "
					.. h
					.. ". Use token_cmd, token_file, or token_env in hosts.json."
			)
		else
			spawn_linux_secret_tool(h, profile.mode, src.service, src.account, 1)
		end
		return
	end

	-- src.kind == "cmd"
	spawn_token_argv(h, profile.mode, src.argv, 10000, "token_cmd", nil)
end

local function handle_git_remote_result(r: any, cb: (url.GitRemote?) -> ())
	if r.timed_out or r.status ~= 0 then
		cb(nil)
		return
	end
	local parsed = url.parse_git_remote(r.stdout)
	if parsed == nil then
		cb(nil)
		return
	end
	local profile = M.get_profile(parsed.host)
	if profile == nil then
		cb(nil)
		return
	end
	if not M.is_repo_allowed(parsed.repo_path) then
		cb(nil)
		return
	end
	cb({ host = profile.host, repo_path = parsed.repo_path })
end

local function spawn_git_remote(cwd: string, bin_idx: number, cb: (url.GitRemote?) -> ())
	local bin = GIT_BINS[bin_idx]
	if bin == nil then
		cb(nil)
		return
	end
	local ok = pcall(function()
		tern.process.run(
			{ bin, "-C", cwd, "remote", "get-url", "origin" },
			{
				cwd = tern.plugin.data,
				timeout_ms = 2000,
				env = { GIT_TERMINAL_PROMPT = "0" },
			},
			function(r)
				handle_git_remote_result(r, cb)
			end
		)
	end)
	if not ok then
		spawn_git_remote(cwd, bin_idx + 1, cb)
	end
end

local function spawn_wsl_git_remote(cwd: string, cb: (url.GitRemote?) -> ())
	local ok = pcall(function()
		tern.process.run(
			{ "wsl.exe", "--", "env", "GIT_TERMINAL_PROMPT=0", "git", "-C", cwd, "remote", "get-url", "origin" },
			{
				cwd = tern.plugin.data,
				timeout_ms = 3000,
			},
			function(r)
				handle_git_remote_result(r, cb)
			end
		)
	end)
	if not ok then
		cb(nil)
	end
end

function M.detect_cwd_repo(cwd: string?, cb: (url.GitRemote?) -> ())
	ensure_profiles()
	if type(cwd) ~= "string" or cwd == "" then
		cb(nil)
		return
	end
	if tern.runtime.os == "windows" and string.sub(cwd, 1, 1) == "/" then
		spawn_wsl_git_remote(cwd, cb)
		return
	end
	spawn_git_remote(cwd, 1, cb)
end

return M
