--!strict
-- Pure URL encoding, git/Forgejo parsing, Link pagination, Markdown image neutralization, and UTC time formatting.

local M = {}

export type GitRemote = {
	host: string,
	repo_path: string,
}

export type ForgejoUrlKind = "pr" | "issue" | "run" | "job"

export type ForgejoUrl = {
	kind: ForgejoUrlKind,
	scheme: string,
	host: string,
	repo_path: string,
	id: number,
	sub_id: number?,
	tab: string?,
	fragment: string?,
}

export type LinkPages = {
	next_page: number?,
	prev_page: number?,
	last_page: number?,
}

function M.encode_component(s: string): string
	return (string.gsub(s, "([^A-Za-z0-9%-_%.~])", function(ch: string): string
		return string.format("%%%02X", string.byte(ch))
	end))
end

function M.build_query(params: { [string]: any }?): string
	if params == nil then
		return ""
	end
	local keys: { string } = {}
	for k, v in params do
		if v ~= nil then
			table.insert(keys, k)
		end
	end
	if #keys == 0 then
		return ""
	end
	table.sort(keys)
	local parts = table.create(#keys)
	for _, k in keys do
		local v = params[k]
		-- A list repeats its key: { status = { "a", "b" } } -> status=a&status=b
		for _, item in if type(v) == "table" then v else { v } do
			local sv = if type(item) == "boolean" then (if item then "true" else "false") else tostring(item)
			table.insert(parts, M.encode_component(k) .. "=" .. M.encode_component(sv))
		end
	end
	return table.concat(parts, "&")
end

function M.canonical_host(raw: string?): string?
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	if string.find(raw, "[%s/%?#@\\]") ~= nil then
		return nil
	end
	local lower = string.lower(raw)
	local name, port = string.match(lower, "^([a-z0-9][a-z0-9%.%-]*):(%d+)$")
	if name == nil then
		if string.match(lower, "^[a-z0-9][a-z0-9%.%-]*$") == nil then
			return nil
		end
		name = lower
	else
		local pnum = tonumber(port)
		if pnum == nil or pnum < 1 or pnum > 65535 then
			return nil
		end
	end
	if name == nil or string.find(name, "%.%.", 1, true) ~= nil then
		return nil
	end
	local last = string.sub(name, -1)
	if last == "." or last == "-" then
		return nil
	end
	return if port ~= nil then (name .. ":" .. port) else name
end

-- Enforces Forgejo's exact two-segment owner/repo path.
function M.clean_repo_path(raw: string?): string?
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local p = string.gsub(raw, "^/+", "")
	p = string.gsub(p, "/+$", "")
	p = string.gsub(p, "%.git$", "")
	p = string.gsub(p, "/+$", "")
	if p == "" then
		return nil
	end
	if string.find(p, "[%s%?#@\\]") ~= nil or string.find(p, "//", 1, true) ~= nil then
		return nil
	end
	local owner, repo, extra = string.match(p, "^([^/]+)/([^/]+)(.*)$")
	if owner == nil or repo == nil or extra ~= "" then
		return nil
	end
	if owner == "." or owner == ".." or repo == "." or repo == ".." then
		return nil
	end
	return owner .. "/" .. repo
end

function M.split_repo_path(repo_path: string?): (string?, string?)
	local cleaned = M.clean_repo_path(repo_path)
	if cleaned == nil then
		return nil, nil
	end
	local owner, repo = string.match(cleaned, "^([^/]+)/([^/]+)$")
	return owner, repo
end

function M.parse_git_remote(raw: string?): GitRemote?
	if type(raw) ~= "string" then
		return nil
	end
	local s = string.match(raw, "^%s*(.-)%s*$")
	if s == nil or s == "" then
		return nil
	end

	local raw_host: string? = nil
	local raw_path: string? = nil

	if string.sub(s, 1, 6) == "ssh://" then
		local rest = string.sub(s, 7)
		local authority, path = string.match(rest, "^([^/%?#]+)/(.+)$")
		if authority == nil or path == nil then
			return nil
		end
		local at = string.find(authority, "@", 1, true)
		local hostport = if at ~= nil then string.sub(authority, at + 1) else authority
		if string.find(hostport, "@", 1, true) ~= nil then
			return nil
		end
		raw_host = string.gsub(hostport, ":%d+$", "")
		raw_path = path
	elseif string.sub(s, 1, 8) == "https://" then
		local rest = string.sub(s, 9)
		local authority, path = string.match(rest, "^([^/%?#]+)/(.+)$")
		if authority == nil or path == nil then
			return nil
		end
		-- Reject embedded credentials/userinfo in HTTPS remotes.
		if string.find(authority, "@", 1, true) ~= nil then
			return nil
		end
		raw_host = string.gsub(authority, ":443$", "")
		raw_path = path
	elseif string.find(s, "://", 1, true) ~= nil then
		-- Reject http://, git://, file://, and any other non-HTTPS/non-SSH schemes.
		return nil
	else
		-- SCP-style SSH remote: git@host:owner/repo.git
		local user, host, path = string.match(s, "^([A-Za-z0-9._%-]+)@([^:/%?#%s]+):(.+)$")
		if user == nil or host == nil or path == nil then
			return nil
		end
		raw_host = host
		raw_path = path
	end

	local host = M.canonical_host(raw_host)
	local repo_path = M.clean_repo_path(raw_path)
	if host == nil or repo_path == nil then
		return nil
	end
	return { host = host, repo_path = repo_path }
end

local function normalize_subfolder(subfolder: string?): string?
	if type(subfolder) ~= "string" then
		return nil
	end
	local s = string.gsub(subfolder, "^/+", "")
	s = string.gsub(s, "/+$", "")
	if s == "" then
		return nil
	end
	return s
end

function M.parse_forgejo_url(raw: string?, subfolder: string?): ForgejoUrl?
	if type(raw) ~= "string" then
		return nil
	end
	local s = string.match(raw, "^%s*(.-)%s*$")
	if s == nil or s == "" then
		return nil
	end
	local base = s
	local fragment: string? = nil
	local hash = string.find(s, "#", 1, true)
	if hash ~= nil then
		base = string.sub(s, 1, hash - 1)
		fragment = string.sub(s, hash + 1)
	end
	local q = string.find(base, "?", 1, true)
	if q ~= nil then
		base = string.sub(base, 1, q - 1)
	end

	local scheme, authority, path = string.match(base, "^(https?)://([^/%?#@]+)(/.*)$")
	if scheme == nil or authority == nil or path == nil then
		return nil
	end

	local sub = normalize_subfolder(subfolder)
	if sub ~= nil then
		local prefix = "/" .. sub
		if path == prefix then
			return nil
		elseif string.sub(path, 1, #prefix + 1) == prefix .. "/" then
			path = string.sub(path, #prefix + 1)
		end
	end

	local host = M.canonical_host((string.gsub(string.gsub(authority, ":443$", ""), ":80$", "")))
	if host == nil then
		return nil
	end

	local kind: ForgejoUrlKind? = nil
	local owner: string? = nil
	local repo: string? = nil
	local id_str: string? = nil
	local sub_id_str: string? = nil
	local tail: string? = nil

	-- Check job route before run route so /actions/runs/<id>/jobs/<idx> matches as job.
	local o, r, rid, jid, tl = string.match(path, "^/([^/]+)/([^/]+)/actions/runs/(%d+)/jobs/(%d+)(.*)$")
	if o ~= nil then
		kind = "job"
		owner, repo, id_str, sub_id_str, tail = o, r, rid, jid, tl
	else
		o, r, rid, tl = string.match(path, "^/([^/]+)/([^/]+)/actions/runs/(%d+)(.*)$")
		if o ~= nil then
			kind = "run"
			owner, repo, id_str, tail = o, r, rid, tl
		else
			o, r, rid, tl = string.match(path, "^/([^/]+)/([^/]+)/pulls/(%d+)(.*)$")
			if o ~= nil then
				kind = "pr"
				owner, repo, id_str, tail = o, r, rid, tl
			else
				o, r, rid, tl = string.match(path, "^/([^/]+)/([^/]+)/issues/(%d+)(.*)$")
				if o ~= nil then
					kind = "issue"
					owner, repo, id_str, tail = o, r, rid, tl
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

	local repo_path = M.clean_repo_path(owner .. "/" .. repo)
	local id = tonumber(id_str)
	if repo_path == nil or id == nil or id < 1 then
		return nil
	end
	local sub_id: number? = nil
	if sub_id_str ~= nil then
		sub_id = tonumber(sub_id_str)
		if sub_id == nil or sub_id < 0 then
			return nil
		end
	end

	local tab: string? = nil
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
		kind = kind,
		scheme = string.lower(scheme),
		host = host,
		repo_path = repo_path,
		id = id,
		sub_id = sub_id,
		tab = tab,
		fragment = fragment,
	}
end

function M.extract_repo_path(item: any): string?
	if type(item) ~= "table" then
		return nil
	end
	if type(item.repository) == "table" and type(item.repository.full_name) == "string" then
		local p = M.clean_repo_path(item.repository.full_name)
		if p ~= nil then
			return p
		end
	end
	if
		type(item.base) == "table"
		and type(item.base.repo) == "table"
		and type(item.base.repo.full_name) == "string"
	then
		local p = M.clean_repo_path(item.base.repo.full_name)
		if p ~= nil then
			return p
		end
	end
	if type(item.html_url) == "string" then
		local parsed = M.parse_forgejo_url(item.html_url)
		if parsed ~= nil then
			return parsed.repo_path
		end
	end
	return nil
end

function M.parse_link_header(header_val: string?): LinkPages
	local out: LinkPages = {
		next_page = nil,
		prev_page = nil,
		last_page = nil,
	}
	if type(header_val) ~= "string" or header_val == "" then
		return out
	end
	for target, params in string.gmatch(header_val, "<([^>]+)>%s*;([^,]+)") do
		local rel = string.match(params, 'rel%s*=%s*"([^"]+)"')
			or string.match(params, "rel%s*=%s*'([^']+)'")
			or string.match(params, "rel%s*=%s*([^;%s]+)")
		if rel ~= nil then
			local page_str = string.match(target, "[%?&]page=(%d+)")
			local pnum = if page_str ~= nil then tonumber(page_str) else nil
			if pnum ~= nil and pnum >= 1 then
				if rel == "next" then
					out.next_page = pnum
				elseif rel == "prev" then
					out.prev_page = pnum
				elseif rel == "last" then
					out.last_page = pnum
				end
			end
		end
	end
	return out
end

local function trim(s: string): string
	return (string.match(s, "^%s*(.-)%s*$") or "")
end

local function extract_html_attr(attrs: string, name_pat: string): string?
	return string.match(attrs, name_pat .. '%s*=%s*"([^"]*)"')
		or string.match(attrs, name_pat .. "%s*=%s*'([^']*)'")
		or string.match(attrs, name_pat .. "%s*=%s*([^%s\"'>]+)")
end

local function extract_md_dest(dest: string): string
	local d = trim(dest)
	if string.sub(d, 1, 1) == "<" then
		local inner = string.match(d, "^<([^>]+)>")
		if inner ~= nil then
			return inner
		end
	end
	return string.match(d, "^([^%s]+)") or d
end

local function rewrite_line_images(line: string): string
	local out = line

	local h_lvl, h_inner = string.match(out, "^%s*<[Hh]([1-6])[^>]*>(.*)</[Hh]%1>%s*$")
	if h_lvl ~= nil and h_inner ~= nil then
		local lvl = tonumber(h_lvl) or 3
		out = string.rep("#", math.clamp(lvl, 1, 6)) .. " " .. trim(h_inner)
	end

	-- 1) Rewrite Markdown linked images: [![alt](img)](href) -> [alt](href).
	out = string.gsub(
		out,
		"%[%s*!%[([^%]]*)%]%(%s*[^%)]-%s*%)%s*%]%(%s*([^%)]-)%s*%)",
		function(alt: string, href_raw: string): string
			local clean_alt = trim(alt)
			local href = extract_md_dest(href_raw)
			local label = if clean_alt ~= "" then clean_alt else "image"
			if href ~= "" then
				return "[" .. label .. "](" .. href .. ")"
			end
			return "[" .. label .. "]"
		end
	)

	-- 2) Rewrite HTML linked images: <a href="..."><img ...></a> -> [alt](href).
	out = string.gsub(
		out,
		"<[Aa]%s+([^>]-)>%s*<[Ii][Mm][Gg]%s+([^>]-)/?>%s*</[Aa]>",
		function(a_attrs: string, img_attrs: string): string
			local href = extract_html_attr(a_attrs, "[Hh][Rr][Ee][Ff]")
			local src = extract_html_attr(img_attrs, "[Ss][Rr][Cc]")
			local alt = extract_html_attr(img_attrs, "[Aa][Ll][Tt]") or ""
			local clean_alt = trim(alt)
			local label = if clean_alt ~= "" then clean_alt else "image"
			local target = if href ~= nil and href ~= "" then href else src
			if target ~= nil and target ~= "" then
				return "[" .. label .. "](" .. target .. ")"
			end
			return "[" .. label .. "]"
		end
	)
	out = string.gsub(out, "(%]%([^%)]+%))([%w])", "%1 %2")

	-- 3) Rewrite simple HTML links: <a href="...">text</a> -> [text](href).
	out = string.gsub(
		out,
		"<[Aa]%s+([^>]-)>([^<]+)</[Aa]>",
		function(a_attrs: string, text: string): string
			local href = extract_html_attr(a_attrs, "[Hh][Rr][Ee][Ff]")
			local clean_text = trim(text)
			if href ~= nil and href ~= "" and clean_text ~= "" then
				return "[" .. clean_text .. "](" .. href .. ")"
			end
			return text
		end
	)

	-- 4) Rewrite bare inline Markdown images: ![alt](url) or ![alt](<url> "title").
	out = string.gsub(out, "!%[([^%]]*)%]%(%s*(.-)%s*%)", function(alt: string, dest: string): string
		local clean_alt = trim(alt)
		local url_part = extract_md_dest(dest)
		local label = if clean_alt ~= "" then ("image: " .. clean_alt) else "image"
		if url_part ~= "" then
			return "[" .. label .. "](" .. url_part .. ")"
		end
		return "[" .. label .. "]"
	end)

	-- 5) Rewrite reference-style Markdown images: ![alt][ref] -> [image: alt][ref].
	out = string.gsub(out, "!%[([^%]]*)%]%[([^%]]*)%]", function(alt: string, ref: string): string
		local clean_alt = trim(alt)
		local label = if clean_alt ~= "" then ("image: " .. clean_alt) else "image"
		return "[" .. label .. "][" .. ref .. "]"
	end)

	-- 6) Rewrite bare HTML <img ...> tags case-insensitively.
	out = string.gsub(out, "<[Ii][Mm][Gg]%s+([^>]-)/?>", function(attrs: string): string
		local src = extract_html_attr(attrs, "[Ss][Rr][Cc]")
		local alt = extract_html_attr(attrs, "[Aa][Ll][Tt]") or ""
		local clean_alt = trim(alt)
		local label = if clean_alt ~= "" then ("image: " .. clean_alt) else "image"
		if src ~= nil and src ~= "" then
			return "[" .. label .. "](" .. src .. ")"
		end
		return "[" .. label .. "]"
	end)

	return out
end

function M.strip_remote_images(md: string?): string
	if type(md) ~= "string" or md == "" then
		return ""
	end
	local out = {}
	local in_fence: string? = nil
	local i = 1
	local n = #md
	while i <= n do
		local nl = string.find(md, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(md, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(md, i)
			i = n + 1
		end
		local fence = string.match(line, "^%s*(```+)") or string.match(line, "^%s*(~~~+)")
		if fence ~= nil then
			local ch = string.sub(fence, 1, 1)
			if in_fence == nil then
				in_fence = ch
			elseif in_fence == ch then
				in_fence = nil
			end
			table.insert(out, line)
		elseif in_fence ~= nil then
			table.insert(out, line)
		else
			table.insert(out, rewrite_line_images(line))
		end
	end
	if string.sub(md, -1) == "\n" then
		table.insert(out, "")
	end
	return table.concat(out, "\n")
end

local function decode_html_entities(s: string): string
	local out = string.gsub(s, "&lt;", "<")
	out = string.gsub(out, "&gt;", ">")
	out = string.gsub(out, "&quot;", '"')
	out = string.gsub(out, "&#39;", "'")
	out = string.gsub(out, "&apos;", "'")
	out = string.gsub(out, "&amp;", "&")
	return out
end

function M.format_system_note(raw: string?, host: string?): (string, boolean)
	if type(raw) ~= "string" or raw == "" then
		return "", false
	end
	local has_html = string.find(raw, "<[A-Za-z/]") ~= nil
	local has_md = string.find(raw, "%[[^%]]+%]%(") ~= nil
		or string.find(raw, "`", 1, true) ~= nil
		or string.find(raw, "\n", 1, true) ~= nil

	local s = string.gsub(raw, "\r\n", "\n")
	s = string.gsub(s, "\r", "\n")
	if has_html then
		s = string.gsub(s, "<[Bb][Rr]%s*/?>", "\n")
		s = string.gsub(s, "</?[UuOo][Ll][^>]*>", "\n")
		s = string.gsub(s, "<[Ll][Ii][^>]*>(.-)</[Ll][Ii]>", function(inner: string): string
			return "\n- " .. trim(inner)
		end)
		s = string.gsub(s, "<[Cc][Oo][Dd][Ee][^>]*>(.-)</[Cc][Oo][Dd][Ee]>", "`%1`")
		s = string.gsub(s, "<[Ss][Tt][Rr][Oo][Nn][Gg][^>]*>(.-)</[Ss][Tt][Rr][Oo][Nn][Gg]>", "**%1**")
		s = string.gsub(s, "<[Bb]>(.-)</[Bb]>", "**%1**")
		s = string.gsub(s, "<[Ee][Mm][^>]*>(.-)</[Ee][Mm]>", "*%1*")
		s = string.gsub(s, "<[Ii]>(.-)</[Ii]>", "*%1*")
		s = string.gsub(s, "<[Pp][^>]*>(.-)</[Pp]>", "\n%1\n")
		s = decode_html_entities(s)
	end

	s = M.strip_remote_images(s)

	if type(host) == "string" and host ~= "" then
		local canon = M.canonical_host(host)
		if canon ~= nil then
			s = string.gsub(s, "%[([^%]]+)%]%((/[^/%s%)][^%s%)]*)%)", function(label: string, rel_path: string): string
				return "[" .. label .. "](https://" .. canon .. rel_path .. ")"
			end)
		end
	end

	s = string.gsub(s, "\n\n\n+", "\n\n")
	s = trim(s)
	local is_rich = has_html or has_md or string.find(s, "\n", 1, true) ~= nil
	return s, is_rich
end

function M.parse_iso_utc(iso_str: string?): number?
	if type(iso_str) ~= "string" or iso_str == "" then
		return nil
	end
	local ys, ms, ds, hs, mins, ss, rest =
		string.match(iso_str, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
	if ys == nil then
		return nil
	end
	local tz = string.gsub(rest or "", "^%.%d+", "")
	local year = tonumber(ys)
	local month = tonumber(ms)
	local day = tonumber(ds)
	local hour = tonumber(hs)
	local minute = tonumber(mins)
	local second = tonumber(ss)
	if
		year == nil
		or month == nil
		or day == nil
		or hour == nil
		or minute == nil
		or second == nil
		or month < 1
		or month > 12
		or day < 1
		or day > 31
		or hour > 23
		or minute > 59
		or second > 60
	then
		return nil
	end

	local tz_offset = 0
	if tz == "Z" or tz == "z" or tz == "" then
		tz_offset = 0
	else
		local sign, tzh, tzm = string.match(tz, "^([%+%-])(%d%d):?(%d%d)$")
		if sign == nil then
			return nil
		end
		local zh = tonumber(tzh)
		local zm = tonumber(tzm)
		if zh == nil or zm == nil or zh > 23 or zm > 59 then
			return nil
		end
		tz_offset = (zh * 3600 + zm * 60) * (if sign == "+" then 1 else -1)
	end

	-- Civil date to days since 1970-01-01 UTC (Howard Hinnant algorithm).
	local y = year - (if month <= 2 then 1 else 0)
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (month + (if month > 2 then -3 else 9)) + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	local days = era * 146097 + doe - 719468
	return days * 86400 + hour * 3600 + minute * 60 + second - tz_offset
end

function M.format_age(iso_str: string?, now_unix: number?): string
	local ts = M.parse_iso_utc(iso_str)
	if ts == nil then
		return ""
	end
	local now = now_unix or os.time()
	local diff = now - ts
	if diff < 0 then
		return "just now"
	elseif diff < 60 then
		return tostring(math.floor(diff)) .. "s"
	elseif diff < 3600 then
		return tostring(math.floor(diff / 60)) .. "m"
	elseif diff < 86400 then
		return tostring(math.floor(diff / 3600)) .. "h"
	elseif diff < 86400 * 30 then
		return tostring(math.floor(diff / 86400)) .. "d"
	elseif diff < 86400 * 365 then
		return tostring(math.floor(diff / (86400 * 30))) .. "mo"
	else
		return tostring(math.floor(diff / (86400 * 365))) .. "y"
	end
end

function M.format_duration(secs: number?): string
	if type(secs) ~= "number" or secs < 0 then
		return "—"
	end
	local s = math.floor(secs + 0.5)
	if s < 60 then
		return string.format("%ds", s)
	elseif s < 3600 then
		return string.format("%dm %02ds", math.floor(s / 60), s % 60)
	else
		return string.format("%dh %02dm", math.floor(s / 3600), math.floor((s % 3600) / 60))
	end
end

return M
