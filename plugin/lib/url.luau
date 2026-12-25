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

-- Not "^%s*(.-)%s*$": that rescans every run of inner spaces, so its time grows with their square.
function M.trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	local first = string.find(s, "%S")
	return if first ~= nil then (string.match(s, ".*%S", first) or "") else ""
end
local trim = M.trim

-- A string over `max` bytes keeps less than `max` plus "…", never cut inside a UTF-8 character.
function M.truncate(s: string, max: number): string
	if #s <= max then
		return s
	end
	local cut = max - 1
	while cut > 0 and bit32.band(string.byte(s, cut + 1), 0xC0) == 0x80 do
		cut -= 1
	end
	return string.sub(s, 1, cut) .. "…"
end

local function extract_html_attr(attrs: string, name_pat: string): string?
	return string.match(attrs, name_pat .. '%s*=%s*"([^"]*)"')
		or string.match(attrs, name_pat .. "%s*=%s*'([^']*)'")
		or string.match(attrs, name_pat .. "%s*=%s*([^%s\"'>]+)")
end

local function md_link(label: string, dest: string): string
	if string.find(dest, "^[^<].*[%s()]") ~= nil then
		dest = "<" .. dest .. ">"
	end
	return "[" .. label .. "](" .. dest .. ")"
end

local function image_label(alt: string): string
	return if alt ~= "" then ("image: " .. alt) else "image"
end

-- The helpers below read one construct at `p` and return its replacement and the position after it, or nil.
-- Each looks no further than the next bracket of its kind, which keeps the whole scan linear.

-- ![alt](url "title") -> [image: alt](url), ![alt][ref] -> [image: alt][ref], [![alt](img)](href) -> [alt](href).
local function rewrite_md_image(s: string, p: number): (string?, number)
	local close = string.find(s, "[%[%]]", p + 2)
	if close == nil or string.sub(s, close, close) ~= "]" then
		return nil, p
	end
	local alt = trim(string.sub(s, p + 2, close - 1))
	if string.find(s, "^%[[^%]]", close + 1) ~= nil then
		return "[" .. image_label(alt) .. "]", close + 1
	elseif string.sub(s, close + 1, close + 1) ~= "(" then
		return nil, p
	end
	local paren = string.find(s, "[()]", close + 2)
	if paren == nil or string.sub(s, paren, paren) ~= ")" then
		return nil, p
	end
	if string.sub(s, p - 1, p - 1) == "[" and string.sub(s, paren + 1, paren + 2) == "](" then
		return if alt ~= "" then alt else "image", paren + 1
	end
	local dest = trim(string.sub(s, close + 2, paren - 1))
	dest = string.match(dest, "^<[^<>]*>") or string.match(dest, "^%S+") or ""
	return if dest ~= "" then md_link(image_label(alt), dest) else ("[" .. image_label(alt) .. "]"), paren + 1
end

local function read_html_img(s: string, p: number): (string?, string, number)
	if string.find(s, "^<[Ii][Mm][Gg]%s", p) == nil then
		return nil, "", p
	end
	local close = string.find(s, "[<>]", p + 1)
	if close == nil or string.sub(s, close, close) ~= ">" then
		return nil, "", p
	end
	local attrs = string.sub(s, p + 4, close - 1)
	return extract_html_attr(attrs, "[Ss][Rr][Cc]"), trim(extract_html_attr(attrs, "[Aa][Ll][Tt]") or ""), close + 1
end

-- <img src alt> -> [image: alt](src), <a href><img></a> -> [alt](href), <a href>text</a> -> [text](href).
local function rewrite_html(s: string, p: number): (string?, number)
	local src, alt, after = read_html_img(s, p)
	if src ~= nil then
		return if src ~= "" then md_link(image_label(alt), src) else nil, after
	elseif string.find(s, "^<[Aa]%s", p) == nil then
		return nil, p
	end
	local close = string.find(s, "[<>]", p + 1)
	if close == nil or string.sub(s, close, close) ~= ">" then
		return nil, p
	end
	local href = extract_html_attr(string.sub(s, p + 2, close - 1), "[Hh][Rr][Ee][Ff]") or ""
	local label: string
	local child = string.find(s, "%S", close + 1)
	if child ~= nil then
		src, alt, after = read_html_img(s, child)
	end
	if src ~= nil then
		label = if alt ~= "" then alt else "image"
		href = if href ~= "" then href else src
		after = string.find(s, "%S", after) or after
	else
		after = string.find(s, "<", close + 1, true) or #s + 1
		label = trim(string.sub(s, close + 1, after - 1))
	end
	if label == "" or href == "" or string.find(s, "^</[Aa]>", after) == nil then
		return nil, p
	end
	return md_link(label, href), after + 4
end

local function rewrite_images(s: string): string
	local out: { string } = {}
	local copied = 1
	local scan = 1
	while true do
		local p = string.find(s, "[!<]", scan)
		if p == nil then
			break
		end
		local text: string? = nil
		local after = p
		if string.sub(s, p, p) == "<" then
			text, after = rewrite_html(s, p)
			if text ~= nil and string.find(s, "^%w", after) ~= nil then
				text ..= " "
			end
		elseif string.sub(s, p + 1, p + 1) == "[" then
			text, after = rewrite_md_image(s, p)
		end
		if text ~= nil then
			table.insert(out, string.sub(s, copied, p - 1))
			table.insert(out, text)
			copied = after
			scan = after
		else
			scan = p + 1
		end
	end
	if copied == 1 then
		return s
	end
	table.insert(out, string.sub(s, copied))
	return table.concat(out)
end

-- A zero-width space inside "![" or "<img" leaves the text looking as written, but no longer an image.
local function break_images(s: string): string
	local out = string.gsub(s, "!%[", "!\u{200B}[")
	out = string.gsub(out, "<([Ii][Mm][Gg])%f[^%w]", "<\u{200B}%1")
	return out
end

-- Whether `line` contains `fence`, a run of one character. A plain search compares a long fence again at
-- every position.
local function holds_fence(line: string, fence: string): boolean
	for run in string.gmatch(line, string.sub(fence, 1, 1) .. "+") do
		if #run >= #fence then
			return true
		end
	end
	return false
end

-- Rewrites images as links and breaks every image opener left, so that no text makes Tern load a picture.
-- Only code that every Markdown reader must see as code stays byte for byte. Where the reading could differ
-- (code after raw HTML, math or an indented fence, a span after a link or an odd backtick, ...) `sure` is
-- false and openers inside that code are broken too. Runs in linear time: bodies come from anyone.
function M.strip_remote_images(md: string?): string
	if type(md) ~= "string" or md == "" then
		return ""
	end
	local text = string.gsub(md, "\r\n?", "\n")
	-- Space to Lua's %s, but not to every Markdown reader.
	text = string.gsub(text, "[\v\f]", " ")
	if string.find(text, "![", 1, true) == nil and string.find(text, "<[AaHhIi]") == nil then
		return text
	end
	local out: { string } = {}
	local fence: string? = nil -- the run of ` or ~ that opened the current fence
	local sure = true -- for the rest of the text
	local para_sure = true -- for the rest of the paragraph

	local function prose(s: string)
		if string.find(s, "[\\|$%[<]") ~= nil or string.find(s, "://", 1, true) ~= nil or string.find(s, "www.", 1, true) ~= nil then
			para_sure = false
			if string.find(s, "$$", 1, true) ~= nil or string.find(s, "\\[%[%(b]") ~= nil then
				sure = false
			end
			for tag in string.gmatch(s, "<([%a!/?]%a*:?)") do
				if string.sub(tag, -1) ~= ":" then
					sure = false
					break
				end
			end
		end
		table.insert(out, break_images(rewrite_images(s)))
	end

	local function inline(line: string)
		if string.find(line, "|", 1, true) ~= nil then
			para_sure = false
		end
		if string.find(line, "```", 1, true) ~= nil or string.find(line, "~~~", 1, true) ~= nil or string.find(line, "^%s*:::") ~= nil then
			sure = false
		end
		local pos = 1
		while true do
			local a, b = string.find(line, "`+", pos)
			if a == nil or b == nil then
				prose(string.sub(line, pos))
				return
			end
			if a > pos then
				prose(string.sub(line, pos, a - 1))
			end
			local c, d = string.find(line, "`+", b + 1)
			while c ~= nil and d ~= nil and d - c ~= b - a do
				c, d = string.find(line, "`+", d + 1)
			end
			if d == nil then
				para_sure = false
				table.insert(out, break_images(string.sub(line, a)))
				return
			end
			local span = string.sub(line, a, d)
			table.insert(out, if sure and para_sure then span else break_images(span))
			pos = d + 1
		end
	end

	local n = #text
	local i = 1
	while i <= n do
		local nl = string.find(text, "\n", i, true) or n + 1
		local line = string.sub(text, i, nl - 1)
		i = nl + 1
		if fence ~= nil then
			table.insert(out, if sure then line else break_images(line))
			local indent, run = string.match(line, "^([%s>]*)([`~]+)%s*$")
			if
				run ~= nil
				and #run >= #fence
				and string.sub(run, 1, 1) == string.sub(fence, 1, 1)
				and string.find(run, "^" .. string.sub(fence, 1, 1) .. "+$") ~= nil
				and (not sure or string.find(indent, "^ ? ? ?$") ~= nil)
			then
				fence = nil
				para_sure = true
			elseif sure and holds_fence(line, fence) then
				-- Not a close for us, but Tern may see one: a Unicode space after the fence is enough.
				sure = false
			end
		else
			local indent, run = string.match(line, "^([%s>]*)(```+)[^`]*$")
			if run == nil then
				indent, run = string.match(line, "^([%s>]*)(~~~+)")
			end
			if run ~= nil then
				fence = run
				sure = sure and indent == ""
				table.insert(out, break_images(line))
			elseif string.find(line, "^ ? ? ?\t") ~= nil or string.find(line, "^    ") ~= nil then
				-- Indented code, or deeper list text: either way it should look as written.
				if string.find(line, "[`~\\$<:]") ~= nil then
					sure = false
				end
				para_sure = false
				table.insert(out, break_images(line))
			else
				if string.find(line, "%S") == nil then
					para_sure = true
				end
				local level, heading = string.match(line, "^%s*<[Hh]([1-6])[^<>]*>(.*)</[Hh]%1>%s*$")
				if level ~= nil and heading ~= nil then
					line = string.rep("#", tonumber(level) or 3) .. " " .. trim(heading)
				end
				inline(line)
			end
		end
		if nl <= n then
			table.insert(out, "\n")
		end
	end
	return table.concat(out)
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
	local has_md = string.find(raw, "%[[^%[%]]+%]%(") ~= nil
		or string.find(raw, "`", 1, true) ~= nil
		or string.find(raw, "\n", 1, true) ~= nil

	local s = string.gsub(raw, "\r\n", "\n")
	s = string.gsub(s, "\r", "\n")
	if has_html then
		-- Each tag on its own: matching a pair with (.-) is quadratic when closing tags are missing.
		s = string.gsub(s, "<[Bb][Rr]%s*/?>", "\n")
		s = string.gsub(s, "</?[UuOo][Ll]%f[%s>][^<>]*>", "\n")
		s = string.gsub(s, "<[Ll][Ii]%f[%s>][^<>]*>%s*", "\n- ")
		s = string.gsub(s, "</[Ll][Ii]>", "")
		s = string.gsub(s, "</?[Cc][Oo][Dd][Ee]%f[%s>][^<>]*>", "`")
		s = string.gsub(s, "</?[Ss][Tt][Rr][Oo][Nn][Gg]%f[%s>][^<>]*>", "**")
		s = string.gsub(s, "</?[Bb]>", "**")
		s = string.gsub(s, "</?[Ee][Mm]%f[%s>][^<>]*>", "*")
		s = string.gsub(s, "</?[Ii]>", "*")
		s = string.gsub(s, "</?[Pp]%f[%s>][^<>]*>", "\n")
		s = decode_html_entities(s)
	end

	s = trim(string.gsub(s, "\n\n\n+", "\n\n"))
	-- Notes are drawn after the author's name, so a fence on their first line opens no code block.
	s = string.sub(M.strip_remote_images("@ " .. s), 3)

	if type(host) == "string" and host ~= "" then
		local canon = M.canonical_host(host)
		if canon ~= nil then
			s = string.gsub(s, "%[([^%[%]]+)%]%((/[^/%s%)][^%s%(%)]*)%)", function(label: string, rel_path: string): string
				return "[" .. label .. "](https://" .. canon .. rel_path .. ")"
			end)
		end
	end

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
