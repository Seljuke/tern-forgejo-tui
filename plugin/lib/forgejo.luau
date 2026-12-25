--!strict
-- Forgejo REST API v1 client over tern.fetch with trusted-host enforcement,
-- bounded 401 rotation replay, Forgejo >=16 / <=15 Actions fallback, and 512 KiB streaming job log tail.

local auth = require("./auth")
local diff = require("./diff")
local state_mod = require("./state")
local url = require("./url")

local M = {}

local MAX_PAGINATION_PAGES = 5
local PAGE_SIZE = 50
local MAX_JOB_LOG_BYTES = 524288 -- 512 KiB rolling tail for streaming job logs
local MAX_INLINE_REVIEW_FETCHES = 100
local PARALLEL_REVIEW_FETCHES = 4

export type ServerVersion = {
	major: number,
	minor: number,
	raw: string,
	supports_actions_runs: boolean,
	supports_actions_job_detail: boolean,
}

export type RequestOpts = {
	query: { [string]: any }?,
	body: any?,
	raw_text: boolean?,
	timeout_ms: number?,
	allow_401_retry: boolean?,
	stream_tail_bytes: number?,
}

export type Meta = {
	status: number,
	headers: { [string]: string },
}

local version_cache: { [string]: ServerVersion } = {}
local gitea_status_names: { [string]: boolean } = {} -- hosts that only took Gitea's Actions status filters
local repo_cache: { [string]: any } = {}

local trim = url.trim

local function non_empty(a: any, b: string): string
	if type(a) == "string" and trim(a) ~= "" then
		return a
	end
	return b
end

-- tern.json.decode arrays carry protected metatables where table.clone raises.
local function copy_array(src: any): { any }
	local out = {}
	if type(src) ~= "table" then
		return out
	end
	for i = 1, #src do
		out[i] = src[i]
	end
	return out
end

local function get_header(headers: { [string]: string }?, name: string): string?
	if type(headers) ~= "table" then
		return nil
	end
	local direct = headers[name]
	if type(direct) == "string" then
		return direct
	end
	local lower = string.lower(name)
	local low = headers[lower]
	if type(low) == "string" then
		return low
	end
	for k, v in headers do
		if type(k) == "string" and string.lower(k) == lower and type(v) == "string" then
			return v
		end
	end
	return nil
end

local function repo_api_prefix(repo_path: string): (string?, string?)
	local owner, repo = url.split_repo_path(repo_path)
	if owner == nil or repo == nil then
		return nil, "Invalid Forgejo repository path '" .. tostring(repo_path) .. "' (expected owner/repo)."
	end
	return "/repos/" .. url.encode_component(owner) .. "/" .. url.encode_component(repo), nil
end

local function extract_error_message(body: string?, status: number): string
	if type(body) == "string" and body ~= "" then
		local ok, parsed = pcall(tern.json.decode, body)
		if ok and type(parsed) == "table" then
			local parts: { string } = {}
			if type(parsed.message) == "string" and trim(parsed.message) ~= "" then
				table.insert(parts, trim(parsed.message))
			end
			if type(parsed.errors) == "table" then
				for i = 1, #parsed.errors do
					local e = parsed.errors[i]
					if type(e) == "string" and trim(e) ~= "" then
						table.insert(parts, trim(e))
					elseif type(e) == "table" and type(e.message) == "string" and trim(e.message) ~= "" then
						table.insert(parts, trim(e.message))
					end
				end
			end
			if #parts > 0 then
				return table.concat(parts, "; ")
			end
			if type(parsed.error) == "string" and trim(parsed.error) ~= "" then
				return trim(parsed.error)
			end
		end
	end
	return "HTTP " .. tostring(status)
end

-- Strips leading UTF-8 continuation bytes and partial first line when rolling tail truncated the head.
local function clean_truncated_tail(raw: string, truncated: boolean): string
	if not truncated or raw == "" then
		return raw
	end
	local start = 1
	local n = #raw
	while start <= n do
		local b = string.byte(raw, start)
		if b >= 0x80 and b <= 0xBF then
			start += 1
		else
			break
		end
	end
	local nl = string.find(raw, "\n", start, true)
	if nl ~= nil and nl < n then
		start = nl + 1
	end
	return string.sub(raw, start)
end

local function check_pin_for_api_path(api_path: string): string?
	local pin = auth.pin_repo()
	if pin == nil then
		return nil
	end
	if api_path == "/version" or api_path == "/user" then
		return nil
	end
	local owner, repo, rest = string.match(api_path, "^/repos/([^/]+)/([^/]+)(.*)$")
	if owner == nil or repo == nil or (rest ~= "" and string.sub(rest, 1, 1) ~= "/") then
		return "Blocked by TERN_FORGEJO_PIN_REPO (" .. pin .. ")."
	end
	local pin_owner, pin_repo = url.split_repo_path(pin)
	if pin_owner == nil or pin_repo == nil then
		return "Blocked by TERN_FORGEJO_PIN_REPO (" .. pin .. ")."
	end
	local expected_o = string.lower(url.encode_component(pin_owner))
	local expected_r = string.lower(url.encode_component(pin_repo))
	if string.lower(owner) == expected_o and string.lower(repo) == expected_r then
		return nil
	end
	return "Blocked by TERN_FORGEJO_PIN_REPO (" .. pin .. ")."
end

function M.request(
	host: string,
	method: string,
	api_path: string,
	opts: RequestOpts?,
	cb: (any?, Meta?, string?, number?) -> ()
)
	local o: RequestOpts = opts or {}
	local called = false
	local function done(data: any?, meta: Meta?, err: string?, status: number?)
		if called then
			return
		end
		called = true
		cb(data, meta, err, status)
	end

	local profile, perr = auth.get_profile(host)
	if profile == nil then
		done(nil, nil, perr, 0)
		return
	end

	local pin_err = check_pin_for_api_path(api_path)
	if pin_err ~= nil then
		done(nil, nil, pin_err, 0)
		return
	end

	local upper_method = string.upper(method)
	local query_str = url.build_query(o.query)
	local full_url = profile.api_origin .. "/api/v1" .. api_path .. (if query_str ~= "" then ("?" .. query_str) else "")

	local encoded_body: string? = nil
	if o.body ~= nil then
		local ok_enc, enc = pcall(tern.json.encode, o.body)
		if not ok_enc then
			done(nil, nil, "Failed to encode request payload.", 0)
			return
		end
		encoded_body = enc
	end

	local function execute(tok_info: auth.TokenInfo, is_retry: boolean)
		local headers: { [string]: string } = {
			Authorization = profile.auth_scheme .. " " .. tok_info.token,
			Accept = if o.raw_text then "text/plain" else "application/json",
		}
		if encoded_body ~= nil then
			headers["Content-Type"] = "application/json"
		end

		local tail_limit = o.stream_tail_bytes
		local tail_chunks: { string } = {}
		local tail_head_idx = 1
		local tail_bytes = 0
		local total_bytes = 0
		local truncated = false

		local fetch_opts: { [string]: any } = {
			method = upper_method,
			headers = headers,
			body = encoded_body,
			timeout_ms = o.timeout_ms or 30000,
		}

		if tail_limit ~= nil and tail_limit > 0 then
			fetch_opts.stream = function(chunk: string, _head: any)
				local clen = #chunk
				if clen == 0 then
					return nil
				end
				total_bytes += clen
				if clen >= tail_limit then
					tail_chunks = { string.sub(chunk, clen - tail_limit + 1) }
					tail_head_idx = 1
					tail_bytes = tail_limit
					truncated = true
					return nil
				end
				table.insert(tail_chunks, chunk)
				tail_bytes += clen
				while tail_bytes > tail_limit and tail_head_idx <= #tail_chunks do
					local oldest = tail_chunks[tail_head_idx]
					local overflow = tail_bytes - tail_limit
					if #oldest <= overflow then
						tail_chunks[tail_head_idx] = ""
						tail_head_idx += 1
						tail_bytes -= #oldest
						truncated = true
					else
						tail_chunks[tail_head_idx] = string.sub(oldest, overflow + 1)
						tail_bytes -= overflow
						truncated = true
						break
					end
				end
				return nil
			end
		end

		local ok_fetch, ferr = pcall(tern.fetch, full_url, fetch_opts, function(r)
			if r.error ~= nil or r.status == 0 then
				local msg = if r.timed_out then "Request timed out." else tostring(r.error or "Network error")
				done(nil, nil, msg, 0)
				return
			end

			local meta: Meta = {
				status = r.status,
				headers = r.headers or {},
			}

			if r.status == 401 and not is_retry then
				auth.invalidate_if_gen(profile.host, tok_info.gen)
				auth.resolve_token(profile.host, true, function(new_tok, _terr)
					local can_replay = (upper_method == "GET" or o.allow_401_retry == true)
					if can_replay and new_tok ~= nil and new_tok.token ~= tok_info.token then
						execute(new_tok, true)
					else
						local msg = extract_error_message(r.body, r.status)
						done(nil, meta, "Authentication failed (401): " .. msg, 401)
					end
				end)
				return
			end

			if r.status < 200 or r.status >= 300 then
				local body_for_err = r.body
				if (body_for_err == nil or body_for_err == "") and tail_limit ~= nil then
					body_for_err = table.concat(tail_chunks, "", tail_head_idx, #tail_chunks)
				end
				local msg = extract_error_message(body_for_err, r.status)
				done(nil, meta, msg, r.status)
				return
			end

			if tail_limit ~= nil and tail_limit > 0 then
				local joined = table.concat(tail_chunks, "", tail_head_idx, #tail_chunks)
				local clean = clean_truncated_tail(joined, truncated)
				done({
					text = clean,
					truncated = truncated,
					total_bytes = total_bytes,
					not_found = false,
				}, meta, nil, r.status)
				return
			end

			if o.raw_text or r.status == 204 or r.body == "" then
				done(r.body, meta, nil, r.status)
				return
			end

			local ok_dec, parsed = pcall(tern.json.decode, r.body)
			if not ok_dec then
				done(nil, meta, "Invalid JSON from Forgejo API.", r.status)
				return
			end
			done(parsed, meta, nil, r.status)
		end)

		if not ok_fetch then
			done(nil, nil, "Fetch error: " .. tostring(ferr), 0)
		end
	end

	auth.resolve_token(profile.host, false, function(tok_info, terr)
		if tok_info == nil then
			done(nil, nil, terr or "Authentication unavailable.", 0)
			return
		end
		execute(tok_info, false)
	end)
end

local function parse_pagination(headers: { [string]: string }?, page: number, limit: number): (number?, number?, number?, number?)
	local link = url.parse_link_header(get_header(headers, "link"))
	local total = tonumber(get_header(headers, "x-total-count") or "")
	local pagecount = tonumber(get_header(headers, "x-pagecount") or "")
	local has_more = string.lower(get_header(headers, "x-hasmore") or "") == "true"

	local next_page = link.next_page
	if next_page == nil then
		if has_more then
			next_page = page + 1
		elseif total ~= nil and page * limit < total then
			next_page = page + 1
		elseif pagecount ~= nil and page < pagecount then
			next_page = page + 1
		end
	end
	local prev_page = link.prev_page or (if page > 1 then page - 1 else nil)
	local total_pages = pagecount or link.last_page
	if total_pages == nil and total ~= nil then
		total_pages = math.max(1, math.ceil(total / limit))
	end
	return next_page, prev_page, total, total_pages
end

-- Reads a list page after page. Calls back with all items read and whether some are missing; when a page
-- after the first fails, with both the items before it and the error.
local function fetch_pages(
	host: string,
	api_path: string,
	opts: { query: { [string]: any }?, items_key: string?, total_may_be_of_page: boolean? }?,
	cb: ({ any }?, boolean, string?) -> ()
)
	local o = opts or {}
	local query: { [string]: any } = if o.query ~= nil then table.clone(o.query) else {}
	query.limit = PAGE_SIZE
	local acc: { any } = {}
	local after_empty = false
	local function fetch_page(page: number)
		query.page = page
		M.request(host, "GET", api_path, { query = query }, function(data, meta, err)
			if err ~= nil then
				cb(if page > 1 then acc else nil, page > 1, err)
				return
			end
			local list = if o.items_key ~= nil and type(data) == "table" and type(data[o.items_key]) == "table"
				then data[o.items_key]
				else data
			local batch = copy_array(list)
			table.move(batch, 1, #batch, #acc + 1, acc)

			local headers = if meta ~= nil then meta.headers else nil
			local total = tonumber(get_header(headers, "x-total-count") or "")
			local more = url.parse_link_header(get_header(headers, "link")).next_page ~= nil
			local empty = #batch == 0
			if not more and total ~= nil then
				-- Gitea cuts timeline pages before it drops inline comments from them, then sends the length of
				-- the rest as the total: only two empty pages in a row tell the end there.
				more = (not empty and #acc < total)
					or (o.total_may_be_of_page == true and total == #batch and not (empty and after_empty))
			end
			after_empty = empty
			-- An empty last page gets one more, so that the notice of missing items is right.
			if more and (page < MAX_PAGINATION_PAGES or (empty and page == MAX_PAGINATION_PAGES)) then
				fetch_page(page + 1)
			else
				cb(acc, more, nil)
			end
		end)
	end
	fetch_page(1)
end

-- Version & runtime capability detection

function M.get_cached_version(host: string?): ServerVersion?
	local canon = url.canonical_host(host)
	if canon == nil then
		return nil
	end
	return version_cache[canon]
end

function M.get_version(host: string, cb: (ServerVersion?, string?) -> ())
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		cb(nil, perr)
		return
	end
	local cached = version_cache[profile.host]
	if cached ~= nil then
		cb(cached, nil)
		return
	end
	M.request(profile.host, "GET", "/version", nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, err or "Could not fetch Forgejo version.")
			return
		end
		local raw = tostring(data.version or "")
		local maj_s, min_s = string.match(raw, "^v?(%d+)%.(%d+)")
		local major = tonumber(maj_s or "") or 0
		local minor = tonumber(min_s or "") or 0
		local ver: ServerVersion = {
			major = major,
			minor = minor,
			raw = raw,
			supports_actions_runs = (major >= 16),
			supports_actions_job_detail = (major >= 17),
		}
		version_cache[profile.host] = ver
		cb(ver, nil)
	end)
end

-- Current user, repo metadata, search

function M.get_current_user(host: string, cb: (any?, string?) -> ())
	M.request(host, "GET", "/user", nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, err or "Could not load current user.")
			return
		end
		local login = tostring(data.login or data.username or "")
		cb({
			id = tonumber(data.id),
			username = login,
			name = non_empty(data.full_name, login),
		}, nil)
	end)
end

function M.get_cached_repo(host: string?, repo_path: string?): any?
	local canon = url.canonical_host(host)
	local clean = url.clean_repo_path(repo_path)
	if canon == nil or clean == nil then
		return nil
	end
	return repo_cache[canon .. ":" .. string.lower(clean)]
end

function M.get_repo(host: string, repo_path: string, cb: (any?, string?) -> ())
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		cb(nil, perr)
		return
	end
	local clean = url.clean_repo_path(repo_path)
	if clean == nil then
		cb(nil, "Invalid repository path.")
		return
	end
	local cache_key = profile.host .. ":" .. string.lower(clean)
	if repo_cache[cache_key] ~= nil then
		cb(repo_cache[cache_key], nil)
		return
	end
	local prefix, rerr = repo_api_prefix(clean)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(profile.host, "GET", prefix, nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, err or "Failed to load repository metadata.")
			return
		end
		repo_cache[cache_key] = data
		cb(data, nil)
	end)
end

function M.search_repos(host: string, q: string, cb: ({ any }?, string?) -> ())
	M.request(host, "GET", "/repos/search", {
		query = {
			q = q,
			limit = 15,
			sort = "updated",
			order = "desc",
		},
	}, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		if type(data) == "table" and type(data.data) == "table" then
			cb(copy_array(data.data), nil)
		elseif type(data) == "table" then
			cb(copy_array(data), nil)
		else
			cb({}, nil)
		end
	end)
end

function M.search_orgs(host: string, q: string, cb: ({ any }?, string?) -> ())
	M.request(host, "GET", "/user/orgs", {
		query = { limit = 30 },
	}, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local list = copy_array(data)
		local needle = string.lower(trim(q))
		if needle == "" then
			cb(list, nil)
			return
		end
		local out: { any } = {}
		for _, org in list do
			if type(org) == "table" then
				local uname = string.lower(tostring(org.username or org.name or ""))
				local fname = string.lower(tostring(org.full_name or ""))
				if string.find(uname, needle, 1, true) ~= nil or string.find(fname, needle, 1, true) ~= nil then
					table.insert(out, org)
				end
			end
		end
		cb(out, nil)
	end)
end

-- Pull Requests

local function map_pr_sort(order_by: string?, dir: string?, is_pulls_endpoint: boolean): string?
	local is_asc = (dir == "asc")
	if order_by == "comments" then
		return if is_asc then "leastcomment" else "mostcomment"
	elseif order_by == "number" then
		if is_asc then
			return "oldest"
		end
		return if is_pulls_endpoint then nil else "latest"
	else
		return if is_asc then "leastupdate" else "recentupdate"
	end
end

-- Bodies are made safe once, on arrival: the views draw them on every key and refresh. Lists show none.
local function safe_body(raw: any): string
	return url.strip_remote_images(tostring(raw.body or ""))
end

local function with_body(item: any, raw: any): any
	item.body = safe_body(raw)
	return item
end

local function normalize_pr(raw: any, fallback_repo: string?): any
	local pr_meta = if type(raw.pull_request) == "table" then raw.pull_request else nil
	local head = if type(raw.head) == "table" then raw.head else nil
	local base = if type(raw.base) == "table" then raw.base else nil
	local merged = (raw.merged == true) or (pr_meta ~= nil and pr_meta.merged == true)
	local draft = (raw.draft == true) or (pr_meta ~= nil and pr_meta.draft == true)
	local repo_path = url.extract_repo_path(raw) or fallback_repo or ""
	local mergeable: boolean? = nil
	if type(raw.mergeable) == "boolean" then
		mergeable = raw.mergeable
	end
	return {
		id = tonumber(raw.id),
		number = tonumber(raw.number) or 0,
		repo_path = repo_path,
		title = tostring(raw.title or ""),
		state = tostring(raw.state or "open"),
		merged = merged,
		draft = draft,
		mergeable = mergeable,
		user = raw.user,
		head_ref = if head ~= nil and type(head.ref) == "string" then head.ref else nil,
		base_ref = if base ~= nil and type(base.ref) == "string" then base.ref else nil,
		head_sha = if head ~= nil and type(head.sha) == "string" then head.sha else nil,
		base_sha = if base ~= nil and type(base.sha) == "string" then base.sha else nil,
		comments = tonumber(raw.comments) or 0,
		review_comments = tonumber(raw.review_comments) or 0,
		created_at = raw.created_at,
		updated_at = raw.updated_at,
		merged_at = raw.merged_at or (if pr_meta ~= nil then pr_meta.merged_at else nil),
		html_url = tostring(raw.html_url or ""),
		labels = copy_array(raw.labels),
		assignees = copy_array(raw.assignees),
		requested_reviewers = copy_array(raw.requested_reviewers),
		allow_maintainer_edit = raw.allow_maintainer_edit,
	}
end

function M.list_prs(
	host: string,
	context: { kind: string, path: string? },
	params: {
		state: string,
		scope: string,
		username: string?,
		search: string?,
		order_by: string?,
		sort: string?,
		page: number?,
		limit: number?,
	},
	cb: (any?, string?) -> ()
)
	local page = params.page or 1
	local limit = params.limit or 25
	local state_filter = params.state or "open"
	local api_state = if state_filter == "merged" then "closed" else state_filter
	local scope = params.scope or "all"
	local search_q = trim(params.search)
	local fallback_repo = if context.kind == "project" then context.path else nil

	local api_path: string
	local query: { [string]: any } = {
		state = api_state,
		page = page,
		limit = limit,
	}
	local client_filter_repo: string? = nil

	if context.kind == "project" and context.path ~= nil then
		local prefix, rerr = repo_api_prefix(context.path)
		if prefix == nil then
			cb(nil, rerr)
			return
		end
		if search_q == "" and (scope == "all" or scope == "created_by_me") then
			api_path = prefix .. "/pulls"
			query.sort = map_pr_sort(params.order_by, params.sort, true)
			if scope == "created_by_me" and type(params.username) == "string" and params.username ~= "" then
				query.poster = params.username
			end
		elseif scope ~= "review_requested" then
			api_path = prefix .. "/issues"
			query.type = "pulls"
			query.sort = map_pr_sort(params.order_by, params.sort, false)
			if search_q ~= "" then
				query.q = search_q
			end
			if scope == "created_by_me" and type(params.username) == "string" and params.username ~= "" then
				query.created_by = params.username
			elseif scope == "assigned_to_me" and type(params.username) == "string" and params.username ~= "" then
				query.assigned_by = params.username
			end
		else
			local owner, _repo = url.split_repo_path(context.path)
			api_path = "/repos/issues/search"
			query.type = "pulls"
			query.sort = map_pr_sort(params.order_by, params.sort, false)
			query.owner = owner
			query.review_requested = true
			if search_q ~= "" then
				query.q = search_q
			end
			client_filter_repo = string.lower(context.path)
		end
	else
		api_path = "/repos/issues/search"
		query.type = "pulls"
		query.sort = map_pr_sort(params.order_by, params.sort, false)
		if context.kind == "org" and type(context.path) == "string" and context.path ~= "" then
			query.owner = context.path
		end
		if search_q ~= "" then
			query.q = search_q
		end
		if scope == "created_by_me" then
			query.created = true
		elseif scope == "assigned_to_me" then
			query.assigned = true
		elseif scope == "review_requested" then
			query.review_requested = true
		end
	end

	M.request(host, "GET", api_path, { query = query }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local raw_items = copy_array(data)
		local items: { any } = {}
		local client_filtered = (state_filter == "merged") or (client_filter_repo ~= nil)
		for _, raw in raw_items do
			if type(raw) == "table" then
				local pr = normalize_pr(raw, fallback_repo)
				local keep = true
				if state_filter == "merged" and not pr.merged then
					keep = false
				end
				if keep and client_filter_repo ~= nil and string.lower(pr.repo_path) ~= client_filter_repo then
					keep = false
				end
				if keep then
					table.insert(items, pr)
				end
			end
		end
		local next_page, prev_page, total, total_pages =
			parse_pagination(if meta ~= nil then meta.headers else nil, page, limit)
		if client_filtered then
			total = nil
			total_pages = nil
		end
		cb({
			items = items,
			page = page,
			next_page = next_page,
			prev_page = prev_page,
			total = total,
			total_pages = total_pages,
		}, nil)
	end)
end

function M.get_pr(host: string, repo_path: string, number: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "GET", prefix .. "/pulls/" .. tostring(number), nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, err or "Failed to load pull request.")
			return
		end
		cb(with_body(normalize_pr(data, repo_path), data), nil)
	end)
end

function M.get_pr_reviews(host: string, repo_path: string, number: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	fetch_pages(host, prefix .. "/pulls/" .. tostring(number) .. "/reviews", nil, function(reviews, incomplete, err)
		if reviews == nil then
			cb(nil, err)
			return
		end
		local failed = err ~= nil
		local reviews_with_comments: { any } = {}
		for _, r in reviews do
			if type(r) == "table" and tonumber(r.id) ~= nil and (tonumber(r.comments_count) or 0) > 0 then
				if #reviews_with_comments >= MAX_INLINE_REVIEW_FETCHES then
					incomplete = true
					break
				end
				table.insert(reviews_with_comments, r)
			end
		end

		if #reviews_with_comments == 0 then
			cb({ reviews = reviews, inline_threads = {}, incomplete = incomplete, failed = failed }, nil)
			return
		end

		local remaining = #reviews_with_comments
		local all_comments: { any } = {}
		local function finish_one(comments_data: any)
			local arr = copy_array(comments_data)
			for _, c in arr do
				if type(c) == "table" then
					c.body = safe_body(c)
					table.insert(all_comments, c)
				end
			end
			remaining -= 1
			if remaining > 0 then
				return
			end

			-- Sort comments chronologically, then group into threads by (path, new_position, old_position).
			table.sort(all_comments, function(a, b)
				local ta = url.parse_iso_utc(a.created_at) or 0
				local tb = url.parse_iso_utc(b.created_at) or 0
				if ta ~= tb then
					return ta < tb
				end
				return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
			end)

			local thread_map: { [string]: any } = {}
			local thread_list: { any } = {}
			for _, c in all_comments do
				local path = tostring(c.path or "")
				local new_pos = tonumber(c.new_position) or tonumber(c.position) or 0
				local old_pos = tonumber(c.old_position) or tonumber(c.original_position) or 0
				-- When Forgejo returns position > 0, original_position may mirror position; keep key stable.
				local key = path .. ":" .. tostring(new_pos) .. ":" .. tostring(old_pos)
				local th = thread_map[key]
				if th == nil then
					th = {
						id = key,
						path = path,
						new_position = new_pos,
						old_position = old_pos,
						resolved = (c.resolver ~= nil),
						resolver = c.resolver,
						diff_hunk = c.diff_hunk,
						created_at = c.created_at,
						comments = {},
					}
					thread_map[key] = th
					table.insert(thread_list, th)
				end
				if c.resolver ~= nil then
					th.resolved = true
					th.resolver = c.resolver
				end
				table.insert(th.comments, c)
			end

			table.sort(thread_list, function(a, b)
				local ta = url.parse_iso_utc(a.created_at) or 0
				local tb = url.parse_iso_utc(b.created_at) or 0
				return ta < tb
			end)

			cb({ reviews = reviews, inline_threads = thread_list, incomplete = incomplete, failed = failed }, nil)
		end

		-- A few at a time: Tern runs at most 16 fetches at once, for all plugins together.
		local next_review = 0
		local function fetch_next()
			next_review += 1
			local r = reviews_with_comments[next_review]
			if r == nil then
				return
			end
			M.request(
				host,
				"GET",
				prefix .. "/pulls/" .. tostring(number) .. "/reviews/" .. tostring(r.id) .. "/comments",
				nil,
				function(cdata, _cmeta, cerr)
					if cerr ~= nil then
						incomplete = true
						failed = true
					end
					finish_one(cdata)
					fetch_next()
				end
			)
		end
		for _ = 1, PARALLEL_REVIEW_FETCHES do
			fetch_next()
		end
	end)
end

local function fetch_timeline(
	host: string,
	repo_path: string,
	number: number,
	cb: (any?, string?) -> ()
)
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	fetch_pages(host, prefix .. "/issues/" .. tostring(number) .. "/timeline", {
		total_may_be_of_page = true,
	}, function(raw_items, has_more, err)
		if raw_items == nil then
			cb(nil, err)
			return
		end
		local acc: { any } = {}
		for _, raw in raw_items do
			if type(raw) == "table" then
				local ev_type = tostring(raw.type or "comment")
				local body = tostring(raw.body or "")
				local is_system = (ev_type ~= "comment" and not (ev_type == "review" and trim(body) ~= ""))
				local note, note_is_rich
				if is_system then
					note, note_is_rich = url.format_system_note(state_mod.format_timeline_system_event(raw), host)
				end
				table.insert(acc, {
					id = tonumber(raw.id) or 0,
					type = ev_type,
					is_system = is_system,
					user = raw.user,
					body = if is_system then "" else safe_body(raw),
					note = note,
					note_is_rich = note_is_rich,
					created_at = raw.created_at,
					updated_at = raw.updated_at,
					review_id = tonumber(raw.review_id),
				})
			end
		end
		cb({ items = acc, has_more = has_more, failed = err ~= nil }, nil)
	end)
end

function M.get_pr_timeline(host: string, repo_path: string, number: number, cb: (any?, string?) -> ())
	fetch_timeline(host, repo_path, number, cb)
end

function M.get_issue_timeline(host: string, repo_path: string, number: number, cb: (any?, string?) -> ())
	fetch_timeline(host, repo_path, number, cb)
end

function M.get_pr_diff_snapshot(
	host: string,
	repo_path: string,
	number: number,
	head_sha: string?,
	base_sha: string?,
	cb: (any?, string?) -> ()
)
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end

	local files_done = false
	local diff_done = false
	local files_err: string? = nil
	local raw_files: { any } = {}
	local files_has_more = false
	local raw_diff: string? = nil
	local diff_ok = false

	local function try_finish()
		if not files_done or not diff_done then
			return
		end
		if files_err ~= nil then
			cb(nil, files_err)
			return
		end
		local chunks = if diff_ok and type(raw_diff) == "string" then diff.split_unified_diff(raw_diff) else {}
		local normalized: { any } = {}
		for _, f in raw_files do
			if type(f) == "table" then
				local new_path = tostring(f.filename or "")
				local old_path = tostring(f.previous_filename or new_path)
				local status = string.lower(tostring(f.status or ""))
				local patch = chunks[new_path] or chunks[old_path] or ""
				table.insert(normalized, {
					old_path = old_path,
					new_path = new_path,
					new_file = (status == "added"),
					deleted_file = (status == "deleted"),
					renamed_file = (status == "renamed"),
					additions = tonumber(f.additions) or 0,
					deletions = tonumber(f.deletions) or 0,
					diff = patch,
				})
			end
		end
		local has_sha = type(head_sha) == "string" and head_sha ~= ""
		local notice: string? = nil
		if not diff_ok then
			notice = "Could not fetch raw .diff patch; inline comments disabled."
		elseif not has_sha then
			notice = "PR head SHA unavailable; inline comments disabled."
		end
		cb({
			head_sha = head_sha,
			base_sha = base_sha,
			files = normalized,
			truncated = files_has_more,
			can_inline_comment = (diff_ok and has_sha),
			fallback_notice = notice,
		}, nil)
	end

	-- 1) Fetch paginated /files list.
	local function fetch_files_page(page: number)
		M.request(host, "GET", prefix .. "/pulls/" .. tostring(number) .. "/files", {
			query = { limit = 100, page = page },
		}, function(data, meta, err)
			if err ~= nil then
				if page == 1 then
					files_err = err
				else
					files_has_more = true
				end
				files_done = true
				try_finish()
				return
			end
			local batch = copy_array(data)
			for _, item in batch do
				table.insert(raw_files, item)
			end
			local headers = if meta ~= nil then meta.headers else nil
			local link = url.parse_link_header(get_header(headers, "link"))
			local has_more = (link.next_page ~= nil)
				or (string.lower(get_header(headers, "x-hasmore") or "") == "true")
			if has_more and page < MAX_PAGINATION_PAGES then
				fetch_files_page(link.next_page or (page + 1))
			else
				files_has_more = has_more
				files_done = true
				try_finish()
			end
		end)
	end
	fetch_files_page(1)

	-- 2) Fetch raw unified .diff in parallel.
	M.request(host, "GET", prefix .. "/pulls/" .. tostring(number) .. ".diff", {
		raw_text = true,
		timeout_ms = 45000,
	}, function(data, _meta, err)
		if err == nil and type(data) == "string" then
			raw_diff = data
			diff_ok = true
		end
		diff_done = true
		try_finish()
	end)
end

function M.get_pr_commits(host: string, repo_path: string, number: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	fetch_pages(host, prefix .. "/pulls/" .. tostring(number) .. "/commits", {
		query = { files = false, verification = false },
	}, function(raw_commits, has_more, err)
		if raw_commits == nil then
			cb(nil, err)
			return
		end
		local out: { any } = {}
		for _, c in raw_commits do
			if type(c) == "table" then
				local commit_obj = if type(c.commit) == "table" then c.commit else {}
				local author_obj = if type(commit_obj.author) == "table" then commit_obj.author else {}
				local msg = tostring(commit_obj.message or "")
				local title = string.match(msg, "^([^\r\n]+)") or msg
				local sha = tostring(c.sha or "")
				table.insert(out, {
					sha = sha,
					short_sha = string.sub(sha, 1, 8),
					title = title,
					message = msg,
					author_name = non_empty(author_obj.name, if type(c.author) == "table" then tostring(c.author.login or "") else ""),
					created_at = tostring(author_obj.date or c.created or ""),
					html_url = tostring(c.html_url or ""),
				})
			end
		end
		cb({ items = out, has_more = has_more, failed = err ~= nil }, nil)
	end)
end

function M.get_commit_status(host: string, repo_path: string, sha: string, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "GET", prefix .. "/commits/" .. url.encode_component(sha) .. "/status", nil, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		if type(data) ~= "table" then
			cb({ state = "", statuses = {} }, nil)
			return
		end
		cb({
			state = tostring(data.state or ""),
			statuses = copy_array(data.statuses),
		}, nil)
	end)
end

-- PR mutations (all writes set allow_401_retry = false)

function M.create_issue_comment(host: string, repo_path: string, number: number, body_text: string, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "POST", prefix .. "/issues/" .. tostring(number) .. "/comments", {
		body = { body = body_text },
		allow_401_retry = false,
	}, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.create_pr_review(host: string, repo_path: string, number: number, payload: { [string]: any }, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "POST", prefix .. "/pulls/" .. tostring(number) .. "/reviews", {
		body = payload,
		allow_401_retry = false,
	}, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.dismiss_pr_review(host: string, repo_path: string, number: number, review_id: number, message: string, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(
		host,
		"POST",
		prefix .. "/pulls/" .. tostring(number) .. "/reviews/" .. tostring(review_id) .. "/dismissals",
		{
			body = { message = message },
			allow_401_retry = false,
		},
		function(data, _meta, err)
			cb(data, err)
		end
	)
end

function M.update_pr(host: string, repo_path: string, number: number, fields: { [string]: any }, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "PATCH", prefix .. "/pulls/" .. tostring(number), {
		body = fields,
		allow_401_retry = false,
	}, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		cb(if type(data) == "table" then with_body(normalize_pr(data, repo_path), data) else data, nil)
	end)
end

function M.merge_pr(
	host: string,
	repo_path: string,
	number: number,
	payload: { [string]: any },
	cb: (any?, string?, number?) -> ()
)
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr, 0)
		return
	end
	M.request(host, "POST", prefix .. "/pulls/" .. tostring(number) .. "/merge", {
		body = payload,
		allow_401_retry = false,
	}, function(data, _meta, err, status)
		cb(data, err, status)
	end)
end

-- Forgejo Actions (v16+ /actions/runs + automatic <=v15 /actions/tasks fallback)

-- Gitea reports a finished run or job as "completed" and puts the result in `conclusion`.
local function action_status(raw: any): string
	local status = string.lower(tostring(raw.status or ""))
	if status == "completed" and type(raw.conclusion) == "string" then
		return string.lower(raw.conclusion)
	end
	return status
end

local function normalize_action_run(raw: any, is_legacy: boolean): any
	local dur_secs: number? = nil
	if type(raw.duration) == "number" and raw.duration >= 0 then
		dur_secs = math.floor(raw.duration / 1e9)
	else
		local t0 = url.parse_iso_utc(raw.started_at or raw.started or raw.run_started_at)
		local t1 = url.parse_iso_utc(raw.completed_at or raw.stopped)
		if t0 ~= nil and t1 ~= nil and t1 >= t0 then
			dur_secs = t1 - t0
		end
	end
	-- Gitea has no workflow_id on runs; its path is "<workflow file>@<full ref>".
	local path_file = if type(raw.path) == "string" then string.match(raw.path, "^(.-)@refs/") else nil
	local workflow_id = tostring(raw.workflow_id or path_file or raw.name or "")
	local title = tostring(raw.title or raw.display_title or raw.name or workflow_id)
	local raw_ref = tostring(raw.prettyref or raw.head_branch or raw.ref or "")
	local short_ref = string.gsub(raw_ref, "^refs/heads/", "")
	local sha = tostring(raw.commit_sha or raw.head_sha or "")
	local run_number = tonumber(raw.run_number) or tonumber(raw.index_in_repo) or tonumber(raw.id) or 0
	return {
		id = tonumber(raw.id) or 0,
		run_number = run_number,
		title = title,
		workflow_id = workflow_id,
		status = action_status(raw),
		event = tostring(raw.event or ""),
		ref = short_ref,
		full_ref = raw_ref,
		commit_sha = sha,
		short_sha = string.sub(sha, 1, 8),
		actor = raw.actor or raw.trigger_user,
		duration_secs = dur_secs,
		created_at = raw.created_at or raw.created,
		started_at = raw.started_at or raw.started,
		updated_at = raw.updated_at or raw.stopped or raw.started_at or raw.created_at or raw.created,
		html_url = tostring(raw.html_url or raw.url or ""),
		legacy_task = is_legacy,
	}
end

local function normalize_ref_query(ref: string?): string?
	local r = trim(ref)
	if r == "" then
		return nil
	end
	if string.sub(r, 1, 5) == "refs/" then
		return r
	end
	return "refs/heads/" .. r
end

function M.list_actions_tasks(
	host: string,
	repo_path: string,
	params: { status: string?, event: string?, ref: string?, head_sha: string?, page: number?, limit: number? }?,
	cb: (any?, string?) -> ()
)
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	local p = params or {}
	local page = p.page or 1
	local limit = p.limit or 25
	local query: { [string]: any } = {
		page = page,
		limit = limit,
	}
	if type(p.status) == "string" and p.status ~= "" and p.status ~= "all" then
		query.status = p.status
	end
	M.request(host, "GET", prefix .. "/actions/tasks", { query = query }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local raw_runs = if type(data) == "table" and type(data.workflow_runs) == "table"
			then copy_array(data.workflow_runs)
			else copy_array(data)
		local total_count = if type(data) == "table" then tonumber(data.total_count) else nil
		local items: { any } = {}
		local want_sha = if type(p.head_sha) == "string" and p.head_sha ~= "" then string.lower(p.head_sha) else nil
		local want_ref = if type(p.ref) == "string" and trim(p.ref) ~= ""
			then string.lower(string.gsub(trim(p.ref), "^refs/heads/", ""))
			else nil
		local want_event = if type(p.event) == "string" and p.event ~= "" and p.event ~= "all"
			then string.lower(p.event)
			else nil
		local client_filtered = (want_sha ~= nil) or (want_ref ~= nil) or (want_event ~= nil)

		for _, r in raw_runs do
			if type(r) == "table" then
				local run = normalize_action_run(r, true)
				local keep = true
				if want_sha ~= nil and string.lower(run.commit_sha) ~= want_sha then
					keep = false
				end
				if keep and want_ref ~= nil and string.lower(run.ref) ~= want_ref then
					keep = false
				end
				if keep and want_event ~= nil and string.lower(run.event) ~= want_event then
					keep = false
				end
				if keep then
					table.insert(items, run)
				end
			end
		end

		local next_page, prev_page, hdr_total, total_pages =
			parse_pagination(if meta ~= nil then meta.headers else nil, page, limit)
		local total = if client_filtered then nil else (total_count or hdr_total)
		if not client_filtered and total ~= nil then
			total_pages = math.max(1, math.ceil(total / limit))
			if next_page == nil and page * limit < total then
				next_page = page + 1
			end
		elseif client_filtered then
			total_pages = nil
		end
		cb({
			items = items,
			page = page,
			next_page = next_page,
			prev_page = prev_page,
			total = total,
			total_pages = total_pages,
			legacy_tasks = true,
		}, nil)
	end)
end

-- Forgejo and Gitea name unfinished statuses differently, and each answers 400 to the other's names.
-- Gitea does know "waiting", but leaves queued runs out of it: "blocked" is what makes it refuse the list.
local STATUS_QUERIES: { [string]: { forgejo: { string }, gitea: { string } } } = {
	running = { forgejo = { "running" }, gitea = { "in_progress" } },
	waiting = { forgejo = { "waiting", "blocked" }, gitea = { "queued", "pending" } },
}

function M.list_actions_runs(
	host: string,
	repo_path: string,
	params: { status: string?, event: string?, ref: string?, head_sha: string?, page: number?, limit: number? }?,
	cb: (any?, string?) -> ()
)
	local cached_ver = M.get_cached_version(host)
	if cached_ver ~= nil and cached_ver.supports_actions_runs == false then
		M.list_actions_tasks(host, repo_path, params, cb)
		return
	end

	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	local p = params or {}
	local page = p.page or 1
	local limit = p.limit or 25
	local query: { [string]: any } = {
		page = page,
		limit = limit,
	}
	local status_query = if type(p.status) == "string" then STATUS_QUERIES[p.status] else nil
	local canon = url.canonical_host(host) or host
	if status_query ~= nil then
		query.status = if gitea_status_names[canon] then status_query.gitea else status_query.forgejo
	elseif type(p.status) == "string" and p.status ~= "" and p.status ~= "all" then
		query.status = p.status
	end
	if type(p.event) == "string" and p.event ~= "" and p.event ~= "all" then
		query.event = p.event
	end
	local norm_ref = normalize_ref_query(p.ref)
	if norm_ref ~= nil then
		-- Forgejo filters by full `ref`, Gitea by `branch`; each ignores the other parameter.
		query.ref = norm_ref
		query.branch = string.gsub(norm_ref, "^refs/heads/", "")
	end
	if type(p.head_sha) == "string" and p.head_sha ~= "" then
		query.head_sha = p.head_sha
	end

	local function on_runs(data: any?, meta: Meta?, err: string?, status: number?)
		if status == 400 and status_query ~= nil and query.status ~= status_query.gitea then
			query.status = status_query.gitea
			M.request(host, "GET", prefix .. "/actions/runs", { query = query }, function(d2, m2, e2, s2)
				if e2 == nil then
					gitea_status_names[canon] = true
				end
				on_runs(d2, m2, e2, s2)
			end)
			return
		end
		if status == 404 or status == 501 then
			-- Either this server has no /actions/runs or only this repository is missing: ask its version again.
			version_cache[canon] = nil
			M.get_version(host, function(ver, _verr)
				if ver ~= nil and not ver.supports_actions_runs then
					M.list_actions_tasks(host, repo_path, params, cb)
				else
					cb(nil, err)
				end
			end)
			return
		end
		if err ~= nil then
			cb(nil, err)
			return
		end
		local raw_runs = if type(data) == "table" and type(data.workflow_runs) == "table"
			then copy_array(data.workflow_runs)
			else copy_array(data)
		local total_count = if type(data) == "table" then tonumber(data.total_count) else nil
		local items: { any } = {}
		for _, r in raw_runs do
			if type(r) == "table" then
				table.insert(items, normalize_action_run(r, false))
			end
		end
		local next_page, prev_page, hdr_total, total_pages =
			parse_pagination(if meta ~= nil then meta.headers else nil, page, limit)
		local total = total_count or hdr_total
		if total ~= nil then
			total_pages = math.max(1, math.ceil(total / limit))
			if next_page == nil and page * limit < total then
				next_page = page + 1
			end
		end
		cb({
			items = items,
			page = page,
			next_page = next_page,
			prev_page = prev_page,
			total = total,
			total_pages = total_pages,
			legacy_tasks = false,
		}, nil)
	end
	M.request(host, "GET", prefix .. "/actions/runs", { query = query }, on_runs)
end

function M.get_action_run(host: string, repo_path: string, run_id: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "GET", prefix .. "/actions/runs/" .. tostring(run_id), nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, err or "Failed to load Action run.")
			return
		end
		cb(normalize_action_run(data, false), nil)
	end)
end

function M.get_action_run_jobs(host: string, repo_path: string, run_id: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	fetch_pages(host, prefix .. "/actions/runs/" .. tostring(run_id) .. "/jobs", {
		items_key = "jobs",
	}, function(raw_jobs, has_more, err)
		if raw_jobs == nil then
			cb(nil, err)
			return
		end
		local out: { any } = {}
		for idx, j in raw_jobs do
			if type(j) == "table" then
				local needs = copy_array(j.needs)
				local runs_on = copy_array(j.runs_on)
				table.insert(out, {
					id = tonumber(j.id) or 0,
					index = idx - 1,
					name = tostring(j.name or ("job #" .. tostring(j.id or idx))),
					status = action_status(j),
					runner = if #runs_on > 0 then table.concat(runs_on, ", ") else tostring(j.runner_name or ""),
					needs = needs,
					task_id = tonumber(j.task_id),
					html_url = tostring(j.html_url or ""),
				})
			end
		end
		cb({ items = out, has_more = has_more }, nil)
	end)
end

function M.get_action_job_log(host: string, repo_path: string, job_id: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "GET", prefix .. "/actions/jobs/" .. tostring(job_id) .. "/logs", {
		raw_text = true,
		stream_tail_bytes = MAX_JOB_LOG_BYTES,
		timeout_ms = 60000,
	}, function(data, _meta, err, status)
		if status == 404 then
			cb({
				text = "",
				truncated = false,
				total_bytes = 0,
				not_found = true,
			}, nil)
			return
		end
		cb(data, err)
	end)
end

function M.rerun_action_run(host: string, repo_path: string, run_id: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "POST", prefix .. "/actions/runs/" .. tostring(run_id) .. "/rerun", {
		allow_401_retry = false,
	}, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.cancel_action_run(host: string, repo_path: string, run_id: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "POST", prefix .. "/actions/runs/" .. tostring(run_id) .. "/cancel", {
		allow_401_retry = false,
	}, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.rerun_action_job(host: string, repo_path: string, job_id: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "POST", prefix .. "/actions/jobs/" .. tostring(job_id) .. "/rerun", {
		allow_401_retry = false,
	}, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.list_workflow_files(host: string, repo_path: string, cb: ({ string }?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	local function parse_dir(data: any): { string }
		local files: { string } = {}
		for _, entry in copy_array(data) do
			if type(entry) == "table" and type(entry.name) == "string" then
				local low = string.lower(entry.name)
				if string.sub(low, -4) == ".yml" or string.sub(low, -5) == ".yaml" then
					table.insert(files, entry.name)
				end
			end
		end
		table.sort(files)
		return files
	end

	M.request(host, "GET", prefix .. "/contents/.forgejo/workflows", nil, function(data, _meta, err, status)
		if err == nil then
			cb(parse_dir(data), nil)
			return
		end
		if status == 404 then
			M.request(host, "GET", prefix .. "/contents/.github/workflows", nil, function(gdata, _gmeta, gerr, gstatus)
				if gerr == nil then
					cb(parse_dir(gdata), nil)
				elseif gstatus == 404 then
					cb({}, nil)
				else
					cb(nil, gerr)
				end
			end)
			return
		end
		cb(nil, err)
	end)
end

function M.dispatch_workflow(
	host: string,
	repo_path: string,
	workflow_filename: string,
	ref_name: string,
	inputs: { [string]: string }?,
	cb: (any?, string?) -> ()
)
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	local body: { [string]: any } = {
		ref = ref_name,
		return_run_info = true,
	}
	if type(inputs) == "table" then
		local has_any = false
		for _k, _v in inputs do
			has_any = true
			break
		end
		if has_any then
			body.inputs = inputs
		end
	end
	M.request(
		host,
		"POST",
		prefix .. "/actions/workflows/" .. url.encode_component(workflow_filename) .. "/dispatches",
		{
			body = body,
			allow_401_retry = false,
		},
		function(data, _meta, err)
			cb(data, err)
		end
	)
end

-- Issues

local function normalize_issue(raw: any, fallback_repo: string?): any
	return {
		id = tonumber(raw.id),
		number = tonumber(raw.number) or 0,
		repo_path = url.extract_repo_path(raw) or fallback_repo or "",
		title = tostring(raw.title or ""),
		state = tostring(raw.state or "open"),
		user = raw.user,
		comments = tonumber(raw.comments) or 0,
		created_at = raw.created_at,
		updated_at = raw.updated_at,
		html_url = tostring(raw.html_url or ""),
		labels = copy_array(raw.labels),
		assignees = copy_array(raw.assignees),
		milestone = raw.milestone,
	}
end

function M.list_issues(
	host: string,
	context: { kind: string, path: string? },
	params: {
		state: string,
		scope: string,
		username: string?,
		search: string?,
		order_by: string?,
		sort: string?,
		page: number?,
		limit: number?,
	},
	cb: (any?, string?) -> ()
)
	local page = params.page or 1
	local limit = params.limit or 25
	local scope = params.scope or "all"
	local search_q = trim(params.search)
	local fallback_repo = if context.kind == "project" then context.path else nil

	local api_path: string
	local query: { [string]: any } = {
		type = "issues",
		state = params.state or "open",
		sort = map_pr_sort(params.order_by, params.sort, false),
		page = page,
		limit = limit,
	}
	if search_q ~= "" then
		query.q = search_q
	end

	if context.kind == "project" and context.path ~= nil then
		local prefix, rerr = repo_api_prefix(context.path)
		if prefix == nil then
			cb(nil, rerr)
			return
		end
		api_path = prefix .. "/issues"
		if scope == "created_by_me" and type(params.username) == "string" and params.username ~= "" then
			query.created_by = params.username
		elseif scope == "assigned_to_me" and type(params.username) == "string" and params.username ~= "" then
			query.assigned_by = params.username
		end
	else
		api_path = "/repos/issues/search"
		if context.kind == "org" and type(context.path) == "string" and context.path ~= "" then
			query.owner = context.path
		end
		if scope == "created_by_me" then
			query.created = true
		elseif scope == "assigned_to_me" then
			query.assigned = true
		end
	end

	M.request(host, "GET", api_path, { query = query }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local items: { any } = {}
		for _, raw in copy_array(data) do
			if type(raw) == "table" then
				table.insert(items, normalize_issue(raw, fallback_repo))
			end
		end
		local next_page, prev_page, total, total_pages =
			parse_pagination(if meta ~= nil then meta.headers else nil, page, limit)
		cb({
			items = items,
			page = page,
			next_page = next_page,
			prev_page = prev_page,
			total = total,
			total_pages = total_pages,
		}, nil)
	end)
end

function M.get_issue(host: string, repo_path: string, number: number, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "GET", prefix .. "/issues/" .. tostring(number), nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, err or "Failed to load issue.")
			return
		end
		cb(with_body(normalize_issue(data, repo_path), data), nil)
	end)
end

function M.get_repo_labels(host: string, repo_path: string, cb: ({ any }?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "GET", prefix .. "/labels", { query = { limit = 100 } }, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		cb(copy_array(data), nil)
	end)
end

function M.create_issue(
	host: string,
	repo_path: string,
	fields: { title: string, body: string?, label_names: string? },
	cb: (any?, string?) -> ()
)
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end

	local raw_labels = trim(fields.label_names)
	local requested_names: { string } = {}
	if raw_labels ~= "" then
		for part in string.gmatch(raw_labels, "[^,]+") do
			local name = trim(part)
			if name ~= "" then
				table.insert(requested_names, name)
			end
		end
	end

	local function do_post(label_ids: { number }?)
		local body: { [string]: any } = {
			title = fields.title,
			body = fields.body or "",
		}
		if label_ids ~= nil and #label_ids > 0 then
			body.labels = tern.json.array(label_ids)
		end
		M.request(host, "POST", prefix .. "/issues", {
			body = body,
			allow_401_retry = false,
		}, function(data, _meta, err)
			if err ~= nil then
				cb(nil, err)
				return
			end
			cb(if type(data) == "table" then with_body(normalize_issue(data, repo_path), data) else data, nil)
		end)
	end

	if #requested_names == 0 then
		do_post(nil)
		return
	end

	M.get_repo_labels(host, repo_path, function(labels, lerr)
		if lerr ~= nil or labels == nil then
			cb(nil, lerr or "Failed to load repository labels.")
			return
		end
		local by_lower: { [string]: number } = {}
		for _, lbl in labels do
			if type(lbl) == "table" and type(lbl.name) == "string" and tonumber(lbl.id) ~= nil then
				by_lower[string.lower(trim(lbl.name))] = tonumber(lbl.id) :: number
			end
		end
		local resolved_ids: { number } = {}
		local seen_id: { [number]: boolean } = {}
		local missing: { string } = {}
		for _, name in requested_names do
			local id = by_lower[string.lower(name)]
			if id == nil then
				table.insert(missing, name)
			elseif not seen_id[id] then
				seen_id[id] = true
				table.insert(resolved_ids, id)
			end
		end
		if #missing > 0 then
			cb(nil, "Unknown label(s): " .. table.concat(missing, ", "))
			return
		end
		do_post(resolved_ids)
	end)
end

function M.update_issue(host: string, repo_path: string, number: number, fields: { [string]: any }, cb: (any?, string?) -> ())
	local prefix, rerr = repo_api_prefix(repo_path)
	if prefix == nil then
		cb(nil, rerr)
		return
	end
	M.request(host, "PATCH", prefix .. "/issues/" .. tostring(number), {
		body = fields,
		allow_401_retry = false,
	}, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		cb(if type(data) == "table" then with_body(normalize_issue(data, repo_path), data) else data, nil)
	end)
end

return M
