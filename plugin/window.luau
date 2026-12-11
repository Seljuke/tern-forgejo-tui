--!strict
-- Window half entry for tern-forgejo-tui: zero top-level requires (50 ms window startup budget),
-- palette/hotkey command, and configured-host-only Forgejo link router.

local BLOCK_KIND = "tern-forgejo-tui.forgejo"
local BYPASS_SUFFIX = "#tern-forgejo-browser"

local cached_hosts_json_path: string? = nil
local cached_hosts_json_raw: string? = nil
local cached_hosts_json_map: { [string]: string } = {}

local cached_tea_path: string? = nil
local cached_tea_raw: string? = nil
local cached_tea_map: { [string]: string } = {}

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function unquote(s: string): string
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

local function canon_host(raw: string?): string?
	local s = trim(raw)
	if s == "" or string.find(s, "[%s/%?#@\\]") ~= nil then
		return nil
	end
	local lower = string.lower(s)
	lower = string.gsub(lower, ":443$", "")
	lower = string.gsub(lower, ":80$", "")
	if string.match(lower, "^[a-z0-9][a-z0-9%.%-:]*$") == nil then
		return nil
	end
	return lower
end

local function clean_subfolder(raw: string?): string
	local s = unquote(raw or "")
	s = string.gsub(s, "^/+", "")
	s = string.gsub(s, "/+$", "")
	if s == "" or string.find(s, "[%s%?#@\\]") ~= nil or string.find(s, "..", 1, true) ~= nil then
		return ""
	end
	return s
end

local function read_file_safe(path: string): string?
	local ok_e, exists = pcall(tern.fs.exists, path)
	if not ok_e or not exists then
		return nil
	end
	local ok_r, raw = pcall(tern.fs.read, path, 262144)
	if not ok_r and type(raw) == "string" and string.find(string.lower(raw), "symlink", 1, true) ~= nil then
		ok_r, raw = pcall(tern.fs.read, path)
	end
	if ok_r and type(raw) == "string" then
		return raw
	end
	return nil
end

local function load_configured_hosts(): { [string]: string }
	local out: { [string]: string } = {}

	-- 1) Loopback mock host
	local mock_h = canon_host(tern.getenv("TERN_FORGEJO_MOCK_HOST"))
	if mock_h ~= nil then
		out[mock_h] = ""
	end

	-- 2) Plugin hosts.json (content-cached, read lazily on link click only)
	local function strip_sep(s: string): string
		return (string.gsub(s, "[/\\]+$", ""))
	end
	local home = strip_sep(trim(tern.getenv("HOME")))
	if home == "" then
		home = strip_sep(trim(tern.getenv("USERPROFILE")))
	end
	if home == "" then
		local hd = trim(tern.getenv("HOMEDRIVE"))
		local hp = trim(tern.getenv("HOMEPATH"))
		if hd ~= "" and hp ~= "" then
			home = strip_sep(hd .. hp)
		end
	end
	local xdg = strip_sep(trim(tern.getenv("XDG_CONFIG_HOME")))
	local appdata = strip_sep(trim(tern.getenv("APPDATA")))
	local json_candidates: { string } = {}
	local explicit = trim(tern.getenv("TERN_FORGEJO_CONFIG"))
	if explicit ~= "" then
		if (string.sub(explicit, 1, 2) == "~/" or string.sub(explicit, 1, 2) == "~\\") and home ~= "" then
			explicit = home .. string.sub(explicit, 2)
		end
		table.insert(json_candidates, explicit)
	end
	if xdg ~= "" then
		table.insert(json_candidates, xdg .. "/tern-forgejo-tui/hosts.json")
	end
	if tern.runtime.os == "windows" and appdata ~= "" then
		table.insert(json_candidates, appdata .. "/tern-forgejo-tui/hosts.json")
	end
	if home ~= "" then
		table.insert(json_candidates, home .. "/.config/tern-forgejo-tui/hosts.json")
		if tern.runtime.os == "macos" then
			table.insert(json_candidates, home .. "/Library/Application Support/tern-forgejo-tui/hosts.json")
		end
	end

	for _, path in json_candidates do
		local raw = read_file_safe(path)
		if raw ~= nil then
			if path ~= cached_hosts_json_path or raw ~= cached_hosts_json_raw then
				cached_hosts_json_path = path
				cached_hosts_json_raw = raw
				local parsed_map: { [string]: string } = {}
				local ok_dec, parsed = pcall(tern.json.decode, raw)
				if ok_dec and type(parsed) == "table" and type(parsed.hosts) == "table" then
					for h_key, entry in parsed.hosts do
						local h = canon_host(h_key)
						if h ~= nil and type(entry) == "table" then
							local sub = clean_subfolder(if type(entry.subfolder) == "string" then entry.subfolder else "")
							if sub == "" and type(entry.api_origin) == "string" then
								local p = string.match(entry.api_origin, "^https://[^/%?#]+(/.*)$")
								sub = clean_subfolder(p)
							end
							parsed_map[h] = sub
						end
					end
				end
				cached_hosts_json_map = parsed_map
			end
			for h, sub in cached_hosts_json_map do
				if out[h] == nil then
					out[h] = sub
				end
			end
			break
		end
	end

	-- 3) Single-host env shorthand
	local env_h = canon_host(tern.getenv("TERN_FORGEJO_HOST"))
	if env_h ~= nil and out[env_h] == nil then
		if trim(tern.getenv("TERN_FORGEJO_TOKEN")) ~= "" or trim(tern.getenv("FORGEJO_TOKEN")) ~= "" then
			out[env_h] = clean_subfolder(tern.getenv("TERN_FORGEJO_SUBFOLDER"))
		end
	end

	-- 4) Optional tea CLI config (content-cached, read lazily on link click only)
	local tea_candidates: { string } = {}
	if xdg ~= "" then
		table.insert(tea_candidates, xdg .. "/tea/config.yml")
	end
	if tern.runtime.os == "macos" and home ~= "" then
		table.insert(tea_candidates, home .. "/Library/Application Support/tea/config.yml")
	elseif tern.runtime.os == "windows" and appdata ~= "" then
		table.insert(tea_candidates, appdata .. "/tea/config.yml")
	end
	if home ~= "" then
		table.insert(tea_candidates, home .. "/.config/tea/config.yml")
		table.insert(tea_candidates, home .. "/.tea/tea.yml")
	end

	for _, path in tea_candidates do
		local raw = read_file_safe(path)
		if raw ~= nil then
			if path ~= cached_tea_path or raw ~= cached_tea_raw then
				cached_tea_path = path
				cached_tea_raw = raw
				local parsed_map: { [string]: string } = {}
				local in_logins = false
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
						local indent = #(string.match(line, "^( *)") or "")
						if not in_logins then
							if indent == 0 and string.match(stripped, "^logins%s*:") ~= nil then
								in_logins = true
							end
						else
							local is_item = string.sub(stripped, 1, 2) == "- " or stripped == "-"
							if indent == 0 and not is_item then
								break
							end
							local kv_str = if is_item then trim(string.sub(stripped, 2)) else stripped
							local k, v = string.match(kv_str, "^([A-Za-z0-9_%-]+)%s*:%s*(.*)$")
							if k == "url" and v ~= nil then
								local u = unquote(v)
								local auth_part, upath = string.match(u, "^https://([^/%?#]+)(.*)$")
								if auth_part ~= nil and string.find(auth_part, "@", 1, true) == nil then
									local h = canon_host(auth_part)
									if h ~= nil and parsed_map[h] == nil then
										parsed_map[h] = clean_subfolder(upath)
									end
								end
							end
						end
					end
				end
				cached_tea_map = parsed_map
			end
			for h, sub in cached_tea_map do
				if out[h] == nil then
					out[h] = sub
				end
			end
			break
		end
	end

	return out
end

tern.command({
	id = "open",
	title = "Forgejo: Open",
	icon = "merge",
	group = "Forgejo",
	keys = if tern.runtime.os == "macos" then { "alt+shift+cmd+f" } else { "ctrl+alt+shift+f" },
	run = function(cx)
		local focused = cx.session:focused()
		local active_tab = if focused ~= nil then cx.session:tab_of(focused) else nil
		if active_tab ~= nil then
			for _, p in cx.session:panes() do
				if p.tab == active_tab and p.block == BLOCK_KIND then
					cx.layout:focus(p.pane)
					return
				end
			end
		end
		local pane = cx:new_block(BLOCK_KIND, {}, "beside")
		if pane == nil then
			cx:toast("error", "Could not open Forgejo", "Block " .. BLOCK_KIND .. " is not ready on this host.")
		end
	end,
})

tern.route.link(function(link, cx)
	local raw_url = link.url
	if type(raw_url) ~= "string" then
		return nil
	end

	-- Explicit browser open from inside the plugin bypasses Forgejo link interception.
	if #raw_url > #BYPASS_SUFFIX and string.sub(raw_url, -#BYPASS_SUFFIX) == BYPASS_SUFFIX then
		return { url = string.sub(raw_url, 1, -#BYPASS_SUFFIX - 1) }
	end

	if link.mods ~= nil and link.mods.shift then
		return nil
	end

	local base = raw_url
	local hash = string.find(base, "#", 1, true)
	if hash ~= nil then
		base = string.sub(base, 1, hash - 1)
	end
	local q = string.find(base, "?", 1, true)
	if q ~= nil then
		base = string.sub(base, 1, q - 1)
	end

	local authority, path = string.match(base, "^https?://([^/%?#@]+)(/.*)$")
	if authority == nil or path == nil then
		return nil
	end

	local host = canon_host(authority)
	if host == nil then
		return nil
	end

	-- Route ONLY URLs belonging to configured Forgejo hosts; never hijack GitHub/GitLab/other hosts.
	local hosts = load_configured_hosts()
	local subfolder = hosts[host]
	if subfolder == nil then
		return nil
	end

	if subfolder ~= "" then
		local prefix = "/" .. subfolder
		if path == prefix then
			return nil
		elseif string.sub(path, 1, #prefix + 1) == prefix .. "/" then
			path = string.sub(path, #prefix + 1)
		end
	end

	local kind: string? = nil
	local owner: string? = nil
	local repo: string? = nil
	local id_str: string? = nil
	local sub_id_str = ""
	local tail: string? = nil

	local o, r, rid, jid, tl = string.match(path, "^/([^/]+)/([^/]+)/actions/runs/(%d+)/jobs/(%d+)(.*)$")
	if o ~= nil then
		kind, owner, repo, id_str, sub_id_str, tail = "job", o, r, rid, jid, tl
	else
		o, r, rid, tl = string.match(path, "^/([^/]+)/([^/]+)/actions/runs/(%d+)(.*)$")
		if o ~= nil then
			kind, owner, repo, id_str, tail = "run", o, r, rid, tl
		else
			o, r, rid, tl = string.match(path, "^/([^/]+)/([^/]+)/pulls/(%d+)(.*)$")
			if o ~= nil then
				kind, owner, repo, id_str, tail = "pr", o, r, rid, tl
			else
				o, r, rid, tl = string.match(path, "^/([^/]+)/([^/]+)/issues/(%d+)(.*)$")
				if o ~= nil then
					kind, owner, repo, id_str, tail = "issue", o, r, rid, tl
				end
			end
		end
	end

	if kind == nil or owner == nil or repo == nil or id_str == nil or tail == nil then
		return nil
	end
	if tail ~= "" and string.sub(tail, 1, 1) ~= "/" then
		return nil
	end
	if owner == "." or owner == ".." or repo == "." or repo == ".." then
		return nil
	end

	if link.pane ~= nil and cx.session:pane(link.pane) == nil then
		return nil
	end

	local has_block = false
	for _, bt in cx.session:block_types() do
		if bt.kind == BLOCK_KIND then
			has_block = true
			break
		end
	end
	if not has_block then
		return nil
	end

	local tab = ""
	if kind == "pr" then
		tab = "overview"
		if tail == "/files" or string.sub(tail, 1, 7) == "/files/" then
			tab = "changes"
		elseif tail == "/commits" or string.sub(tail, 1, 9) == "/commits/" then
			tab = "commits"
		elseif tail == "/checks" or string.sub(tail, 1, 8) == "/checks/" then
			tab = "actions"
		end
	end

	return {
		block = BLOCK_KIND,
		args = { host, owner .. "/" .. repo, id_str, tab, kind, sub_id_str },
	}
end)
