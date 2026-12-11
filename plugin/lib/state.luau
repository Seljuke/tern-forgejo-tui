--!strict
-- Pure state model, canonical node IDs, Forgejo domain helpers, UTF-16 input/editor editing, and event/key dispatch.

local diff = require("./diff")
local url = require("./url")
local utf16 = require("./utf16")

local M = {}

local MAX_UNDO = 50

M.IDS = {
	-- Shared list chrome
	SECTION_TABS = "main.section_tabs",

	-- PR list view
	LIST_SEARCH = "main.toolbar.list_search",
	STATE_TABS = "main.toolbar.state_tabs",
	SCOPE_TABS = "main.toolbar.scope_tabs",
	PR_TABLE = "main.pr_table",
	PR_PAGER = "main.pr_pager",

	-- Repo Actions list & detail
	ACTION_STATUS_TABS = "main.action_toolbar.action_status_tabs",
	ACTION_EVENT_SELECT = "main.action_toolbar.action_event_select",
	ACTION_REF_INPUT = "main.action_toolbar.action_ref_input",
	ACTION_TABLE = "main.action_table",
	ACTION_PAGER = "main.action_pager",
	ACTION_DETAIL_CRUMB = "main.action_nav.crumb",
	ACTION_DETAIL_JOBS_TABLE = "main.action_jobs_table",

	-- Issues list & detail
	ISSUE_STATE_TABS = "main.issue_toolbar.issue_state_tabs",
	ISSUE_SCOPE_TABS = "main.issue_toolbar.issue_scope_tabs",
	ISSUE_SEARCH = "main.issue_toolbar.issue_search",
	ISSUE_TABLE = "main.issue_table",
	ISSUE_PAGER = "main.issue_pager",
	ISSUE_CRUMB = "main.issue_nav.crumb",
	ISSUE_SYS_SWITCH = "main.issue_disc_bar.sys_switch",

	-- PR detail view
	DETAIL_CRUMB = "main.nav.crumb",
	DETAIL_TABS = "main.detail_tabs",
	SYS_SWITCH = "main.tab_overview.disc_bar.sys_switch",
	DIFF_MODE_TABS = "main.tab_changes.toolbar.diff_mode",
	DIFF_WRAP_SW = "main.tab_changes.toolbar.diff_wrap",
	ALL_FILES_SW = "main.tab_changes.toolbar.all_files",
	CHANGES_SPLIT = "main.tab_changes.changes_split",
	DIFF_FILES_SPLIT = "main.tab_changes.changes_split.diff_files",
	DIFF_FILES_STACK = "main.tab_changes.diff_files",
	COMMITS_TABLE = "main.tab_commits.commits_table",
	ACTION_RUN_SELECT = "main.tab_actions.run_bar.action_run_select",
	PR_JOBS_TABLE = "main.tab_actions.jobs_table",

	-- Overlays
	COMMENT_BODY = "layer.comment.body",
	REPLY_BODY = "layer.reply.body",
	REVIEW_EVENT_SELECT = "layer.review.event_select",
	REVIEW_BODY = "layer.review.body",
	INLINE_LINE_SELECT = "layer.inline_comment.line_select",
	INLINE_BODY = "layer.inline_comment.body",
	MERGE_STRATEGY_SELECT = "layer.merge.strategy_select",
	MERGE_DELETE_SW = "layer.merge.delete_sw",
	MERGE_AUTOMERGE_SW = "layer.merge.automerge_sw",
	DISPATCH_WORKFLOW_SELECT = "layer.dispatch_workflow.workflow_select",
	DISPATCH_WORKFLOW_INPUT = "layer.dispatch_workflow.workflow_input",
	DISPATCH_REF_INPUT = "layer.dispatch_workflow.ref_input",
	DISPATCH_INPUTS_BODY = "layer.dispatch_workflow.inputs_body",
	CREATE_ISSUE_TITLE = "layer.create_issue.title_input",
	CREATE_ISSUE_LABELS = "layer.create_issue.labels_input",
	CREATE_ISSUE_BODY = "layer.create_issue.body",
	SWITCHER_INPUT = "layer.switcher.input",
	SWITCHER_ITEMS = "layer.switcher.items",
	SETTINGS_HOST_SELECT = "layer.settings.host_select",
	SETTINGS_DIFF_MODE_SELECT = "layer.settings.diff_mode_select",
	SETTINGS_DIFF_WRAP_SW = "layer.settings.diff_wrap_sw",
	SETTINGS_SYS_NOTES_SW = "layer.settings.sys_notes_sw",
	SETTINGS_REFRESH_SELECT = "layer.settings.refresh_select",
}

export type TextField = {
	text: string,
	cursor: number,
	anchor: number?,
	undo: { { text: string, cursor: number } },
}

export type SelectState = {
	value: string?,
	open: boolean,
	active: string?,
	search: boolean,
	query: string,
	cursor: number,
}

export type Section<T> = {
	status: "idle" | "loading" | "ok" | "error",
	data: T?,
	error: string?,
	has_more: boolean?,
	refreshing: boolean?,
}

export type ContextSpec = {
	kind: "global" | "org" | "project",
	path: string?,
}

export type Intent = {
	handled: boolean?,
	focus_node: (string | false)?,
	fetch_active_list: boolean?,
	fetch_list: boolean?,
	fetch_detail: boolean?,
	fetch_section: string?,
	fetch_action_list: boolean?,
	fetch_action_detail: boolean?,
	fetch_issue_list: boolean?,
	fetch_issue_detail: boolean?,
	fetch_workflows: string?,
	fetch_repo_meta: string?,
	fetch_job_log: {
		repo_path: string,
		job_id: number,
		job_name: string,
		job_status: string,
	}?,
	switcher_search: string?,
	switch_host: { host: string, save_default: boolean }?,
	save_prefs_kv: boolean?,
	mutate: { [string]: any }?,
	copy: { text: string, label: string }?,
	open_browser: string?,
	toast: { level: "success" | "info" | "error", text: string, sub: string? }?,
}

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

function M.new_field(initial_text: string?): TextField
	local t = initial_text or ""
	return {
		text = t,
		cursor = utf16.len(t),
		anchor = nil,
		undo = {},
	}
end

function M.new_select(value: string?, searchable: boolean?): SelectState
	return {
		value = value,
		open = false,
		active = value,
		search = searchable == true,
		query = "",
		cursor = 0,
	}
end

function M.new_section(): Section<any>
	return {
		status = "idle",
		data = nil,
		error = nil,
		has_more = false,
		refreshing = false,
	}
end

function M.pr_key(pr: any): string
	return tostring(pr.repo_path or "") .. "#" .. tostring(pr.number or 0)
end

function M.issue_key(issue: any): string
	return tostring(issue.repo_path or "") .. "#" .. tostring(issue.number or 0)
end

function M.file_key(file: any): string
	return tostring(file.old_path or "") .. "->" .. tostring(file.new_path or "")
end

function M.next_req_id(state: any): number
	state.req_seq += 1
	return state.req_seq
end

function M.is_run_cancelable(status: string?): boolean
	local s = string.lower(tostring(status or ""))
	return s == "running"
		or s == "waiting"
		or s == "pending"
		or s == "queued"
		or s == "in_progress"
		or s == "blocked"
end

function M.is_run_rerunnable(status: string?): boolean
	local s = string.lower(tostring(status or ""))
	return s == "success"
		or s == "failure"
		or s == "cancelled"
		or s == "canceled"
		or s == "skipped"
end

function M.toggle_draft_title(pr: any): (boolean, string)
	local title = tostring(pr.title or "")
	local stripped = title
	local matched = false
	local patterns = {
		"^[Ww][Ii][Pp]:%s*",
		"^%[[Ww][Ii][Pp]%]%s*",
		"^%([Ww][Ii][Pp]%)%s*",
		"^[Dd][Rr][Aa][Ff][Tt]:%s*",
		"^%[[Dd][Rr][Aa][Ff][Tt]%]%s*",
		"^%([Dd][Rr][Aa][Ff][Tt]%)%s*",
	}
	for _, pat in patterns do
		local next_title, count = string.gsub(title, pat, "", 1)
		if count > 0 then
			stripped = next_title
			matched = true
			break
		end
	end
	local is_draft = (pr.draft == true) or matched
	if is_draft then
		return true, stripped
	else
		return false, "WIP: " .. title
	end
end

function M.merge_eligibility(pr: any): { can_merge: boolean, reason: string? }
	if type(pr) ~= "table" then
		return { can_merge = false, reason = "PR details not loaded." }
	end
	if pr.merged == true then
		return { can_merge = false, reason = "PR is already merged." }
	end
	if pr.state ~= "open" then
		return { can_merge = false, reason = "PR is " .. tostring(pr.state) .. "." }
	end
	if pr.draft == true then
		return { can_merge = false, reason = "PR is marked as WIP/Draft." }
	end
	if pr.mergeable == false then
		return { can_merge = false, reason = "Resolve merge conflicts first." }
	end
	return { can_merge = true, reason = nil }
end

function M.allowed_merge_strategies(repo: any): ({ { value: string, label: string } }, string)
	local all_defs = {
		{ value = "merge", label = "Create merge commit", flag = "allow_merge_commits" },
		{ value = "squash", label = "Squash and merge", flag = "allow_squash_merge" },
		{ value = "rebase", label = "Rebase and fast-forward", flag = "allow_rebase" },
		{ value = "rebase-merge", label = "Rebase and merge commit", flag = "allow_rebase_explicit" },
		{ value = "fast-forward-only", label = "Fast-forward only", flag = "allow_fast_forward_only_merge" },
	}
	if type(repo) ~= "table" then
		local defaults = {
			{ value = "merge", label = "Create merge commit" },
			{ value = "squash", label = "Squash and merge" },
			{ value = "rebase", label = "Rebase and fast-forward" },
			{ value = "rebase-merge", label = "Rebase and merge commit" },
		}
		return defaults, "merge"
	end

	local opts: { { value: string, label: string } } = {}
	local allowed_set: { [string]: boolean } = {}
	for _, def in all_defs do
		local v = repo[def.flag]
		if v == true or (v == nil and def.value ~= "fast-forward-only") then
			table.insert(opts, { value = def.value, label = def.label })
			allowed_set[def.value] = true
		end
	end
	if #opts == 0 then
		opts = { { value = "merge", label = "Create merge commit" } }
		allowed_set["merge"] = true
	end

	local def_style = if type(repo.default_merge_style) == "string" then repo.default_merge_style else ""
	local chosen = if allowed_set[def_style] then def_style else opts[1].value
	return opts, chosen
end

function M.approve_state(pr: any, reviews_data: any, user: any): {
	approved_by_me: boolean,
	my_approval_review_id: number?,
	approvers: { string },
	change_requesters: { string },
	can_act: boolean,
	disabled_reason: string?,
}
	local empty = {
		approved_by_me = false,
		my_approval_review_id = nil,
		approvers = {},
		change_requesters = {},
		can_act = false,
		disabled_reason = "PR not loaded",
	}
	if type(pr) ~= "table" then
		return empty
	end

	local reviews = if type(reviews_data) == "table" and type(reviews_data.reviews) == "table"
		then reviews_data.reviews
		elseif type(reviews_data) == "table" then reviews_data
		else {}

	-- Track latest non-dismissed APPROVED / REQUEST_CHANGES review per reviewer in submission order.
	local latest_by_user: { [string]: { state: string, id: number? } } = {}
	local order: { string } = {}
	for _, r in reviews do
		if type(r) == "table" and r.dismissed ~= true then
			local st = string.upper(tostring(r.state or ""))
			if st == "APPROVED" or st == "REQUEST_CHANGES" then
				local login = if type(r.user) == "table" and type(r.user.login) == "string"
					then r.user.login
					else nil
				if login ~= nil and login ~= "" then
					if latest_by_user[login] == nil then
						table.insert(order, login)
					end
					latest_by_user[login] = { state = st, id = tonumber(r.id) }
				end
			end
		end
	end

	local approvers: { string } = {}
	local change_requesters: { string } = {}
	for _, login in order do
		local entry = latest_by_user[login]
		if entry ~= nil then
			if entry.state == "APPROVED" then
				table.insert(approvers, "@" .. login)
			elseif entry.state == "REQUEST_CHANGES" then
				table.insert(change_requesters, "@" .. login)
			end
		end
	end

	local me = if type(user) == "table" and type(user.username) == "string" then user.username else nil
	local my_entry = if me ~= nil then latest_by_user[me] else nil
	local approved_by_me = (my_entry ~= nil and my_entry.state == "APPROVED")
	local my_approval_id = if approved_by_me and my_entry ~= nil then my_entry.id else nil

	if pr.merged == true then
		return {
			approved_by_me = approved_by_me,
			my_approval_review_id = my_approval_id,
			approvers = approvers,
			change_requesters = change_requesters,
			can_act = false,
			disabled_reason = "PR is merged",
		}
	end
	if pr.state ~= "open" then
		return {
			approved_by_me = approved_by_me,
			my_approval_review_id = my_approval_id,
			approvers = approvers,
			change_requesters = change_requesters,
			can_act = false,
			disabled_reason = "PR is " .. tostring(pr.state),
		}
	end

	local pr_author = if type(pr.user) == "table" and type(pr.user.login) == "string" then pr.user.login else nil
	if me ~= nil and pr_author ~= nil and string.lower(me) == string.lower(pr_author) then
		return {
			approved_by_me = false,
			my_approval_review_id = nil,
			approvers = approvers,
			change_requesters = change_requesters,
			can_act = false,
			disabled_reason = "Cannot approve your own PR",
		}
	end

	return {
		approved_by_me = approved_by_me,
		my_approval_review_id = my_approval_id,
		approvers = approvers,
		change_requesters = change_requesters,
		can_act = true,
		disabled_reason = nil,
	}
end

function M.format_timeline_system_event(ev: any): string
	if type(ev) ~= "table" then
		return ""
	end
	local t = tostring(ev.type or "")
	local body = trim(ev.body)
	if t == "label" then
		local lbl_name = if type(ev.label) == "table" and type(ev.label.name) == "string" then ev.label.name else nil
		if lbl_name ~= nil then
			if body ~= "" then
				return body .. " label `" .. lbl_name .. "`"
			end
			return "updated label `" .. lbl_name .. "`"
		end
		return if body ~= "" then body else "updated labels"
	elseif t == "close" then
		return "closed this"
	elseif t == "reopen" then
		return "reopened this"
	elseif t == "merge_pull" then
		return "merged this pull request"
	elseif t == "change_title" then
		if type(ev.old_title) == "string" and type(ev.new_title) == "string" then
			return 'changed title from "' .. ev.old_title .. '" to "' .. ev.new_title .. '"'
		end
		return "changed the title"
	elseif t == "assignees" then
		local who = if type(ev.assignee) == "table" and type(ev.assignee.login) == "string"
			then ("@" .. ev.assignee.login)
			else "assignee"
		if ev.removed_assignee == true then
			return "unassigned " .. who
		end
		return "assigned " .. who
	elseif t == "review_request" then
		if type(ev.assignee) == "table" and type(ev.assignee.login) == "string" then
			return "requested review from @" .. ev.assignee.login
		end
		return if body ~= "" then body else "updated review request"
	elseif t == "dismiss_review" then
		return if body ~= "" then ("dismissed review: " .. body) else "dismissed a review"
	elseif t == "delete_branch" then
		return if body ~= "" then ("deleted branch `" .. body .. "`") else "deleted source branch"
	elseif t == "milestone" then
		local mtitle = if type(ev.milestone) == "table" and type(ev.milestone.title) == "string"
			then ev.milestone.title
			else nil
		if mtitle ~= nil then
			return "updated milestone `" .. mtitle .. "`"
		end
		return "updated milestone"
	elseif t == "pull_push" then
		if type(ev.ref_commit_sha) == "string" and ev.ref_commit_sha ~= "" then
			return "pushed commit `" .. string.sub(ev.ref_commit_sha, 1, 8) .. "`"
		end
		return "pushed new commits"
	elseif t == "change_target_branch" then
		if type(ev.old_ref) == "string" and type(ev.new_ref) == "string" then
			return "changed base branch from `" .. ev.old_ref .. "` to `" .. ev.new_ref .. "`"
		end
		return "changed base branch"
	elseif t == "pull_scheduled_merge" then
		return "enabled auto-merge when checks succeed"
	elseif t == "pull_cancel_scheduled_merge" then
		return "cancelled scheduled auto-merge"
	elseif t == "review" then
		return if body ~= "" then body else "submitted a review"
	end
	if body ~= "" then
		return body
	end
	return t
end

function M.parse_kv_lines(raw: string?): ({ [string]: string }?, string?)
	if type(raw) ~= "string" or raw == "" then
		return {}, nil
	end
	local map: { [string]: string } = {}
	local line_no = 0
	local i = 1
	local n = #raw
	while i <= n + 1 do
		local nl = string.find(raw, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(raw, i, nl - 1)
			i = nl + 1
		else
			if i > n then
				break
			end
			line = string.sub(raw, i)
			i = n + 2
		end
		line_no += 1
		line = string.gsub(line, "\r$", "")
		local trimmed = trim(line)
		if trimmed ~= "" and string.sub(trimmed, 1, 1) ~= "#" then
			local k, v = string.match(line, "^([A-Za-z_][A-Za-z0-9_%-]*)=(.*)$")
			if k == nil or v == nil then
				return nil, "Invalid input on line " .. tostring(line_no) .. " (expected KEY=VALUE)"
			end
			map[k] = v
		end
	end
	return map, nil
end

function M.new_detail(host: string, repo_path: string, number: number, tab: string?): any
	local valid_tab = if tab == "changes" or tab == "commits" or tab == "actions" then tab else "overview"
	return {
		host = host,
		repo_path = repo_path,
		number = number,
		tab = valid_tab,
		pr = M.new_section(),
		reviews = M.new_section(),
		timeline = M.new_section(),
		commit_status = M.new_section(),
		diff_snapshot = M.new_section(),
		commits = M.new_section(),
		runs = M.new_section(),
		jobs = M.new_section(),
		selected_file_key = nil,
		selected_commit_sha = nil,
		selected_run_id = nil,
		selected_job_id = nil,
		run_select = M.new_select(nil, false),
		changes_all_files = false,
		changes_split_sizes = { 0.28, 0.72 },
		show_system_notes = false,
		drafts = {},
	}
end

function M.new_action_detail(host: string, repo_path: string, run_id: number): any
	return {
		host = host,
		repo_path = repo_path,
		run_id = run_id,
		run = M.new_section(),
		jobs = M.new_section(),
		selected_job_id = nil,
		pending_job_index = nil,
	}
end

function M.new_issue_detail(host: string, repo_path: string, number: number): any
	return {
		host = host,
		repo_path = repo_path,
		number = number,
		issue = M.new_section(),
		timeline = M.new_section(),
		show_system_notes = false,
		drafts = {},
	}
end

function M.new_state(pane: number, cwd: string?, host: string?, prefs: { [string]: any }?): any
	local p = prefs or {}
	local diff_mode = p.diff_mode
	if diff_mode ~= "auto" and diff_mode ~= "unified" and diff_mode ~= "split" then
		diff_mode = "auto"
	end
	local refresh_secs = tonumber(p.refresh_secs)
	if refresh_secs == nil then
		refresh_secs = 120
	end
	return {
		pane = pane,
		cwd = cwd,
		host = host,
		auth_source = nil,
		trusted_hosts = {},
		server_version = nil,
		user = nil,
		context = { kind = "global", path = nil },
		view_section = "prs",
		page_mode = "list",
		stopped = false,

		req_seq = 0,
		list_req_id = 0,
		detail_req_id = 0,
		section_req_ids = {
			pr = 0,
			reviews = 0,
			timeline = 0,
			commit_status = 0,
			diff_snapshot = 0,
			commits = 0,
			runs = 0,
			jobs = 0,
		},
		action_list_req_id = 0,
		action_detail_req_id = 0,
		action_section_req_ids = {
			run = 0,
			jobs = 0,
		},
		issue_list_req_id = 0,
		issue_detail_req_id = 0,
		issue_section_req_ids = {
			issue = 0,
			timeline = 0,
		},
		log_req_id = 0,
		switcher_req_id = 0,
		user_req_id = 0,
		version_req_id = 0,
		workflow_req_id = 0,
		repo_meta_req_id = 0,

		repo_meta = {},

		-- PR list state
		state_filter = "open",
		scope_filter = "all",
		search = M.new_field(""),
		search_submitted = "",
		sort = { col = "updated", dir = "desc" },
		page = 1,
		next_page = nil,
		prev_page = nil,
		total = nil,
		total_pages = nil,
		prs = {},
		selected_pr_key = nil,
		list_loading = false,
		list_error = nil,

		-- Repo Actions list state
		repo_actions = {
			status_filter = "all",
			event_select = M.new_select("all", false),
			ref_field = M.new_field(""),
			ref_submitted = "",
			page = 1,
			next_page = nil,
			prev_page = nil,
			total = nil,
			total_pages = nil,
			items = {},
			selected_id = nil,
			loading = false,
			error = nil,
			legacy_tasks = false,
		},
		action_detail = nil,

		-- Issues list state
		issues = {
			state_filter = "open",
			scope_filter = "all",
			search = M.new_field(""),
			search_submitted = "",
			sort = { col = "updated", dir = "desc" },
			page = 1,
			next_page = nil,
			prev_page = nil,
			total = nil,
			total_pages = nil,
			items = {},
			selected_key = nil,
			loading = false,
			error = nil,
		},
		issue_detail = nil,

		detail = nil,
		mutating = nil,

		diff_mode = diff_mode,
		diff_wrap = if type(p.diff_wrap) == "boolean" then p.diff_wrap else true,
		show_system_notes_default = p.show_system_notes == true,
		refresh_secs = refresh_secs,

		focused_field = nil,
		overlay = nil,

		kv_recents = {},
	}
end

function M.serialize_saved(state: any): { [string]: any }
	local open_pr: { [string]: any }? = nil
	if state.page_mode == "pr_detail" and state.detail ~= nil then
		open_pr = {
			host = state.detail.host,
			repo_path = state.detail.repo_path,
			number = state.detail.number,
			tab = state.detail.tab,
		}
	end
	local open_action: { [string]: any }? = nil
	if state.page_mode == "action_detail" and state.action_detail ~= nil then
		open_action = {
			host = state.action_detail.host,
			repo_path = state.action_detail.repo_path,
			run_id = state.action_detail.run_id,
		}
	end
	local open_issue: { [string]: any }? = nil
	if state.page_mode == "issue_detail" and state.issue_detail ~= nil then
		open_issue = {
			host = state.issue_detail.host,
			repo_path = state.issue_detail.repo_path,
			number = state.issue_detail.number,
		}
	end
	return {
		host = state.host,
		context = {
			kind = state.context.kind,
			path = state.context.path,
		},
		view_section = state.view_section,
		state_filter = state.state_filter,
		scope_filter = state.scope_filter,
		search_submitted = state.search_submitted,
		sort = { col = state.sort.col, dir = state.sort.dir },
		page = state.page,
		diff_mode = state.diff_mode,
		diff_wrap = state.diff_wrap,
		show_system_notes = state.show_system_notes_default,
		refresh_secs = state.refresh_secs,
		open_pr = open_pr,
		open_action = open_action,
		open_issue = open_issue,
	}
end

function M.get_selected_file(detail: any): (any?, number?)
	if detail == nil or detail.diff_snapshot.status ~= "ok" or detail.diff_snapshot.data == nil then
		return nil, nil
	end
	local files = detail.diff_snapshot.data.files or {}
	if #files == 0 then
		return nil, nil
	end
	if detail.selected_file_key ~= nil then
		for i, f in files do
			if M.file_key(f) == detail.selected_file_key then
				return f, i
			end
		end
	end
	detail.selected_file_key = M.file_key(files[1])
	return files[1], 1
end

function M.get_switcher_items(state: any): { { id: string, kind: string, label: string, detail: string?, path: string?, host: string?, icon: string } }
	local ov = state.overlay
	if ov == nil or ov.kind ~= "switcher" then
		return {}
	end
	local q = string.lower(trim(ov.field.text))
	local out = {}
	local seen: { [string]: boolean } = {}

	local function add(item: any)
		if seen[item.id] then
			return
		end
		if q ~= "" then
			local hay = string.lower((item.label or "") .. " " .. (item.detail or "") .. " " .. (item.path or ""))
			if string.find(hay, q, 1, true) == nil then
				return
			end
		end
		seen[item.id] = true
		table.insert(out, item)
	end

	add({
		id = "global",
		kind = "global",
		label = "All repositories",
		detail = state.host or "Global",
		icon = "globe",
	})

	for _, r in state.kv_recents do
		if r.host == state.host then
			add({
				id = r.kind .. ":" .. tostring(r.path or ""),
				kind = r.kind,
				label = tostring(r.path or ""),
				detail = if r.kind == "org" then "Recent org" else "Recent repo",
				path = r.path,
				host = r.host,
				icon = if r.kind == "org" then "users" else "folder",
			})
		end
	end

	for _, r in ov.remote_repos do
		local path = r.full_name
		if type(path) == "string" and path ~= "" then
			add({
				id = "project:" .. path,
				kind = "project",
				label = path,
				detail = if type(r.description) == "string" and trim(r.description) ~= ""
					then trim(r.description)
					else "Repository",
				path = path,
				host = state.host,
				icon = "folder",
			})
		end
	end

	for _, g in ov.remote_orgs do
		local uname = tostring(g.username or g.name or "")
		if uname ~= "" then
			add({
				id = "org:" .. uname,
				kind = "org",
				label = uname,
				detail = if type(g.full_name) == "string" and trim(g.full_name) ~= ""
					then trim(g.full_name)
					else "Organization",
				path = uname,
				host = state.host,
				icon = "users",
			})
		end
	end

	return out
end

function M.filtered_inline_options(ov: any): { { value: string, label: string } }
	local q = string.lower(trim(ov.line_select.query or ""))
	local out = {}
	for _, ln in ov.lines do
		if q == "" or string.find(string.lower(ln.label), q, 1, true) ~= nil then
			table.insert(out, { value = ln.id, label = ln.label })
		end
	end
	return out
end

local function push_undo(field: TextField)
	table.insert(field.undo, { text = field.text, cursor = field.cursor })
	if #field.undo > MAX_UNDO then
		table.remove(field.undo, 1)
	end
end

local function pop_undo(field: TextField): boolean
	if #field.undo == 0 then
		return false
	end
	local snap = table.remove(field.undo)
	if snap ~= nil then
		field.text = snap.text
		field.cursor = snap.cursor
		field.anchor = nil
		return true
	end
	return false
end

local function get_draft_store(state: any, ov: any): { [string]: any }?
	if ov ~= nil and ov.target_kind == "issue" then
		return if state.issue_detail ~= nil then state.issue_detail.drafts else nil
	end
	return if state.detail ~= nil then state.detail.drafts else nil
end

local function sync_overlay_draft(state: any)
	local ov = state.overlay
	local drafts = get_draft_store(state, ov)
	if ov == nil or drafts == nil or ov.draft_key == nil or ov.field == nil then
		return
	end
	drafts[ov.draft_key] = {
		text = ov.field.text,
		cursor = ov.field.cursor,
	}
end

local function clear_overlay_draft(state: any)
	local ov = state.overlay
	local drafts = get_draft_store(state, ov)
	if ov == nil or drafts == nil or ov.draft_key == nil then
		return
	end
	drafts[ov.draft_key] = nil
end

local function get_open_select(state: any): {
	id: string,
	sel: SelectState,
	options: { { value: string, label: string, disabled: boolean? } },
	on_commit: (value: string) -> Intent,
}?
	local ov = state.overlay
	if ov ~= nil then
		if ov.kind == "inline_comment" and ov.line_select.open then
			return {
				id = M.IDS.INLINE_LINE_SELECT,
				sel = ov.line_select,
				options = M.filtered_inline_options(ov),
				on_commit = function(v: string): Intent
					ov.line_select.value = v
					ov.line_select.open = false
					ov.line_select.query = ""
					ov.line_select.cursor = 0
					return { handled = true }
				end,
			}
		elseif ov.kind == "review" and ov.event_select.open then
			return {
				id = M.IDS.REVIEW_EVENT_SELECT,
				sel = ov.event_select,
				options = {
					{ value = "APPROVED", label = "Approve" },
					{ value = "REQUEST_CHANGES", label = "Request Changes" },
					{ value = "COMMENT", label = "Comment" },
				},
				on_commit = function(v: string): Intent
					ov.event_select.value = v
					ov.event_select.open = false
					return { handled = true }
				end,
			}
		elseif ov.kind == "merge" and ov.strategy_select.open then
			return {
				id = M.IDS.MERGE_STRATEGY_SELECT,
				sel = ov.strategy_select,
				options = ov.strategy_options or {},
				on_commit = function(v: string): Intent
					ov.strategy_select.value = v
					ov.strategy_select.open = false
					return { handled = true }
				end,
			}
		elseif ov.kind == "dispatch_workflow" and ov.workflow_select.open then
			local opts = {}
			for _, wf in ov.workflows or {} do
				table.insert(opts, { value = wf, label = wf })
			end
			return {
				id = M.IDS.DISPATCH_WORKFLOW_SELECT,
				sel = ov.workflow_select,
				options = opts,
				on_commit = function(v: string): Intent
					ov.workflow_select.value = v
					ov.workflow_select.open = false
					ov.workflow_field = M.new_field(v)
					return { handled = true }
				end,
			}
		elseif ov.kind == "settings" then
			if ov.host_select.open then
				local opts = {}
				for _, h in state.trusted_hosts do
					table.insert(opts, { value = h, label = h })
				end
				return {
					id = M.IDS.SETTINGS_HOST_SELECT,
					sel = ov.host_select,
					options = opts,
					on_commit = function(v: string): Intent
						ov.host_select.value = v
						ov.host_select.open = false
						return { handled = true }
					end,
				}
			elseif ov.diff_mode_select.open then
				return {
					id = M.IDS.SETTINGS_DIFF_MODE_SELECT,
					sel = ov.diff_mode_select,
					options = {
						{ value = "auto", label = "Auto (follow Tern)" },
						{ value = "unified", label = "Unified" },
						{ value = "split", label = "Split" },
					},
					on_commit = function(v: string): Intent
						ov.diff_mode_select.value = v
						ov.diff_mode_select.open = false
						return { handled = true }
					end,
				}
			elseif ov.refresh_select.open then
				return {
					id = M.IDS.SETTINGS_REFRESH_SELECT,
					sel = ov.refresh_select,
					options = {
						{ value = "0", label = "Off" },
						{ value = "60", label = "Every 60s" },
						{ value = "120", label = "Every 2m" },
						{ value = "300", label = "Every 5m" },
					},
					on_commit = function(v: string): Intent
						ov.refresh_select.value = v
						ov.refresh_select.open = false
						return { handled = true }
					end,
				}
			end
		end
		return nil
	end

	if state.page_mode == "list" and state.view_section == "actions" and state.repo_actions.event_select.open then
		local ra = state.repo_actions
		return {
			id = M.IDS.ACTION_EVENT_SELECT,
			sel = ra.event_select,
			options = {
				{ value = "all", label = "All events" },
				{ value = "push", label = "Push" },
				{ value = "pull_request", label = "Pull request" },
				{ value = "workflow_dispatch", label = "Manual dispatch" },
				{ value = "schedule", label = "Schedule" },
			},
			on_commit = function(v: string): Intent
				ra.event_select.value = v
				ra.event_select.open = false
				ra.page = 1
				return { handled = true, fetch_action_list = true }
			end,
		}
	end

	if state.page_mode == "pr_detail" and state.detail ~= nil and state.detail.tab == "actions" then
		local d = state.detail
		if d.run_select.open then
			local opts = {}
			local runs = if d.runs.status == "ok" and d.runs.data ~= nil then d.runs.data.items else {}
			for _, r in runs do
				table.insert(opts, {
					value = tostring(r.id),
					label = "#" .. tostring(r.run_number or r.id) .. " · " .. tostring(r.status or ""),
				})
			end
			return {
				id = M.IDS.ACTION_RUN_SELECT,
				sel = d.run_select,
				options = opts,
				on_commit = function(v: string): Intent
					d.run_select.value = v
					d.run_select.open = false
					local rid = tonumber(v)
					if rid ~= nil then
						d.selected_run_id = rid
						d.selected_job_id = nil
						return { handled = true, fetch_section = "jobs" }
					end
					return { handled = true }
				end,
			}
		end
	end

	return nil
end

local function close_all_selects(state: any)
	if state.overlay ~= nil then
		if state.overlay.line_select ~= nil then
			state.overlay.line_select.open = false
		end
		if state.overlay.event_select ~= nil then
			state.overlay.event_select.open = false
		end
		if state.overlay.strategy_select ~= nil then
			state.overlay.strategy_select.open = false
		end
		if state.overlay.workflow_select ~= nil then
			state.overlay.workflow_select.open = false
		end
		if state.overlay.host_select ~= nil then
			state.overlay.host_select.open = false
		end
		if state.overlay.diff_mode_select ~= nil then
			state.overlay.diff_mode_select.open = false
		end
		if state.overlay.refresh_select ~= nil then
			state.overlay.refresh_select.open = false
		end
	end
	if state.detail ~= nil and state.detail.run_select ~= nil then
		state.detail.run_select.open = false
	end
	if state.repo_actions ~= nil and state.repo_actions.event_select ~= nil then
		state.repo_actions.event_select.open = false
	end
end

function M.open_comment_overlay(state: any): Intent
	if state.page_mode == "issue_detail" then
		local idet = state.issue_detail
		if idet == nil or idet.issue.status ~= "ok" or idet.issue.data == nil then
			return { handled = false }
		end
		local draft = idet.drafts["comment"]
		local field = M.new_field(if draft ~= nil then draft.text else "")
		if draft ~= nil then
			field.cursor = math.min(draft.cursor, utf16.len(field.text))
		end
		state.overlay = {
			kind = "comment",
			target_kind = "issue",
			draft_key = "comment",
			field = field,
			repo_path = idet.repo_path,
			number = idet.number,
		}
		state.focused_field = M.IDS.COMMENT_BODY
		return { handled = true, focus_node = M.IDS.COMMENT_BODY }
	end
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil then
		return { handled = false }
	end
	local draft = d.drafts["comment"]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	state.overlay = {
		kind = "comment",
		target_kind = "pr",
		draft_key = "comment",
		field = field,
		repo_path = d.repo_path,
		number = d.number,
	}
	state.focused_field = M.IDS.COMMENT_BODY
	return { handled = true, focus_node = M.IDS.COMMENT_BODY }
end

function M.open_reply_overlay(state: any, thread: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil or type(thread) ~= "table" then
		return { handled = false }
	end
	local tid = tostring(thread.id or "")
	local draft_key = "reply:" .. tid
	local draft = d.drafts[draft_key]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	local new_pos = tonumber(thread.new_position) or 0
	local old_pos = if new_pos > 0 then 0 else (tonumber(thread.old_position) or 0)
	local line_label = tostring(thread.path or "")
		.. ":"
		.. tostring(if new_pos > 0 then new_pos else old_pos)
	state.overlay = {
		kind = "reply",
		target_kind = "pr",
		draft_key = draft_key,
		thread_id = tid,
		line_label = line_label,
		path = tostring(thread.path or ""),
		new_position = new_pos,
		old_position = old_pos,
		commit_id = d.pr.data.head_sha or "",
		field = field,
		repo_path = d.repo_path,
		number = d.number,
	}
	state.focused_field = M.IDS.REPLY_BODY
	return { handled = true, focus_node = M.IDS.REPLY_BODY }
end

function M.open_review_overlay(state: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil then
		return { handled = false }
	end
	local pr = d.pr.data
	local draft = d.drafts["review"]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	local ap = M.approve_state(pr, if d.reviews.status == "ok" then d.reviews.data else nil, state.user)
	local default_event = if ap.can_act then "APPROVED" else "COMMENT"
	state.overlay = {
		kind = "review",
		target_kind = "pr",
		draft_key = "review",
		repo_path = d.repo_path,
		number = d.number,
		commit_id = pr.head_sha or "",
		event_select = M.new_select(default_event, false),
		field = field,
	}
	state.focused_field = M.IDS.REVIEW_BODY
	return { handled = true, focus_node = M.IDS.REVIEW_BODY }
end

function M.open_inline_comment_overlay(state: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil then
		return { handled = false }
	end
	if d.diff_snapshot.status ~= "ok" or d.diff_snapshot.data == nil then
		return {
			handled = true,
			toast = { level = "info", text = "Diff is not loaded yet." },
		}
	end
	local ds = d.diff_snapshot.data
	if ds.can_inline_comment ~= true or type(ds.head_sha) ~= "string" or ds.head_sha == "" then
		return {
			handled = true,
			toast = {
				level = "error",
				text = "Inline comments unavailable",
				sub = ds.fallback_notice or "Missing PR head SHA or raw diff.",
			},
		}
	end
	local file = M.get_selected_file(d)
	if file == nil then
		return { handled = true, toast = { level = "info", text = "No file selected." } }
	end
	local lines, parsed_trunc = diff.parse_lines(file.diff)
	if #lines == 0 then
		return {
			handled = true,
			toast = {
				level = "info",
				text = "No commentable diff lines in this file",
				sub = if parsed_trunc then "Diff exceeds 256 KiB parser bound." else "File may be binary or empty.",
			},
		}
	end
	local default_id = lines[1].id
	for _, ln in lines do
		if ln.kind == "add" or ln.kind == "del" then
			default_id = ln.id
			break
		end
	end
	local fk = M.file_key(file)
	local draft_key = "inline:" .. fk
	local draft = d.drafts[draft_key]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	state.overlay = {
		kind = "inline_comment",
		target_kind = "pr",
		draft_key = draft_key,
		host = d.host,
		repo_path = d.repo_path,
		number = d.number,
		head_sha = ds.head_sha,
		old_path = file.old_path or file.new_path,
		new_path = file.new_path or file.old_path,
		lines = lines,
		lines_truncated = parsed_trunc,
		line_select = M.new_select(default_id, true),
		field = field,
	}
	state.focused_field = M.IDS.INLINE_BODY
	return { handled = true, focus_node = M.IDS.INLINE_BODY }
end

function M.open_merge_overlay(state: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil then
		return { handled = false }
	end
	local pr = d.pr.data
	local elig = M.merge_eligibility(pr)
	if not elig.can_merge then
		return {
			handled = true,
			toast = { level = "error", text = "Cannot merge PR", sub = elig.reason },
		}
	end
	local repo = state.repo_meta[string.lower(d.repo_path)]
	local strat_opts, default_style = M.allowed_merge_strategies(repo)
	local del_branch = type(repo) == "table" and repo.default_delete_branch_after_merge == true
	state.overlay = {
		kind = "merge",
		repo_path = d.repo_path,
		number = d.number,
		reviewed_sha = pr.head_sha or "",
		strategy_options = strat_opts,
		strategy_select = M.new_select(default_style, false),
		delete_source_branch = del_branch,
		merge_when_checks_succeed = false,
		conflict_error = nil,
	}
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_repo_meta = if repo == nil then d.repo_path else nil,
	}
end

function M.open_confirm_close_reopen(state: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil then
		return { handled = false }
	end
	local pr = d.pr.data
	if pr.merged == true then
		return {
			handled = true,
			toast = { level = "info", text = "Merged PRs cannot be closed or reopened." },
		}
	end
	local is_closed = pr.state == "closed"
	state.overlay = {
		kind = "confirm",
		action = if is_closed then "reopen_pr" else "close_pr",
		title = if is_closed then ("Reopen #" .. tostring(d.number) .. "?") else ("Close #" .. tostring(d.number) .. "?"),
		message = tostring(pr.title or ""),
		confirm_label = if is_closed then "Reopen PR" else "Close PR",
		danger = not is_closed,
		repo_path = d.repo_path,
		number = d.number,
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_confirm_close_reopen_issue(state: any): Intent
	local idet = state.issue_detail
	if idet == nil or idet.issue.status ~= "ok" or idet.issue.data == nil then
		return { handled = false }
	end
	local iss = idet.issue.data
	local is_closed = iss.state == "closed"
	state.overlay = {
		kind = "confirm",
		action = if is_closed then "reopen_issue" else "close_issue",
		title = if is_closed
			then ("Reopen #" .. tostring(idet.number) .. "?")
			else ("Close #" .. tostring(idet.number) .. "?"),
		message = tostring(iss.title or ""),
		confirm_label = if is_closed then "Reopen Issue" else "Close Issue",
		danger = not is_closed,
		repo_path = idet.repo_path,
		number = idet.number,
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_confirm_cancel_run(state: any, run_override: any?): Intent
	local run: any = run_override
	local repo_path: string? = nil
	local run_id: number? = nil
	if run ~= nil then
		run_id = run.id
		repo_path = state.context.path
	elseif
		state.action_detail ~= nil
		and state.action_detail.run.status == "ok"
		and state.action_detail.run.data ~= nil
	then
		run = state.action_detail.run.data
		run_id = state.action_detail.run_id
		repo_path = state.action_detail.repo_path
	end
	if run == nil or run_id == nil or repo_path == nil or repo_path == "" then
		return { handled = false }
	end
	if not M.is_run_cancelable(run.status) then
		return {
			handled = true,
			toast = { level = "info", text = "Run #" .. tostring(run.run_number or run_id) .. " is not running." },
		}
	end
	state.overlay = {
		kind = "confirm",
		action = "cancel_run",
		title = "Cancel run #" .. tostring(run.run_number or run_id) .. "?",
		message = tostring(run.workflow_id or run.title or "") .. " · " .. tostring(run.ref or ""),
		confirm_label = "Cancel Run",
		danger = true,
		repo_path = repo_path,
		run_id = run_id,
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_dispatch_workflow_overlay(state: any): Intent
	if state.context.kind ~= "project" or type(state.context.path) ~= "string" or state.context.path == "" then
		return {
			handled = true,
			toast = { level = "info", text = "Select a repository to dispatch a workflow." },
		}
	end
	local repo_path = state.context.path
	local repo = state.repo_meta[string.lower(repo_path)]
	local default_ref = if state.repo_actions.ref_submitted ~= ""
		then state.repo_actions.ref_submitted
		elseif type(repo) == "table" and type(repo.default_branch) == "string" and repo.default_branch ~= "" then repo.default_branch
		else "main"
	state.overlay = {
		kind = "dispatch_workflow",
		repo_path = repo_path,
		workflows = {},
		workflows_loading = true,
		workflows_error = nil,
		workflow_select = M.new_select(nil, false),
		workflow_field = M.new_field(""),
		ref_field = M.new_field(default_ref),
		inputs_field = M.new_field(""),
	}
	state.focused_field = M.IDS.DISPATCH_WORKFLOW_INPUT
	return {
		handled = true,
		focus_node = M.IDS.DISPATCH_WORKFLOW_INPUT,
		fetch_workflows = repo_path,
		fetch_repo_meta = if repo == nil then repo_path else nil,
	}
end

function M.open_create_issue_overlay(state: any): Intent
	if state.context.kind ~= "project" or type(state.context.path) ~= "string" or state.context.path == "" then
		return {
			handled = true,
			toast = { level = "info", text = "Select a repository to create an issue." },
		}
	end
	state.overlay = {
		kind = "create_issue",
		repo_path = state.context.path,
		title_field = M.new_field(""),
		labels_field = M.new_field(""),
		body_field = M.new_field(""),
	}
	state.focused_field = M.IDS.CREATE_ISSUE_TITLE
	return { handled = true, focus_node = M.IDS.CREATE_ISSUE_TITLE }
end

function M.open_switcher_overlay(state: any): Intent
	state.overlay = {
		kind = "switcher",
		field = M.new_field(""),
		selected_idx = 1,
		remote_repos = {},
		remote_orgs = {},
		searching = false,
		error = nil,
	}
	state.focused_field = M.IDS.SWITCHER_INPUT
	return {
		handled = true,
		focus_node = M.IDS.SWITCHER_INPUT,
		switcher_search = "",
	}
end

function M.open_settings_overlay(state: any): Intent
	state.overlay = {
		kind = "settings",
		host_select = M.new_select(state.host, false),
		diff_mode_select = M.new_select(state.diff_mode, false),
		diff_wrap = state.diff_wrap,
		show_system_notes = state.show_system_notes_default,
		refresh_select = M.new_select(tostring(state.refresh_secs), false),
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_job_log_overlay(state: any, job: any, repo_path_override: string?): Intent
	if type(job) ~= "table" then
		return { handled = false }
	end
	local repo_path = repo_path_override
		or (state.action_detail ~= nil and state.action_detail.repo_path)
		or (state.detail ~= nil and state.detail.repo_path)
		or (if state.context.kind == "project" then state.context.path else nil)
	if type(repo_path) ~= "string" or repo_path == "" then
		return { handled = false }
	end
	local jid = tonumber(job.id)
	if jid == nil then
		return { handled = false }
	end
	state.overlay = {
		kind = "job_log",
		repo_path = repo_path,
		job_id = jid,
		job_name = tostring(job.name or ("Job #" .. tostring(jid))),
		job_runner = tostring(job.runner or ""),
		job_status = tostring(job.status or ""),
		loading = true,
		error = nil,
		text = "",
		truncated = false,
		total_bytes = 0,
		not_found = false,
	}
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_job_log = {
			repo_path = repo_path,
			job_id = jid,
			job_name = state.overlay.job_name,
			job_status = state.overlay.job_status,
		},
	}
end

local function submit_overlay(state: any): Intent
	local ov = state.overlay
	if ov == nil then
		return { handled = false }
	end
	if state.mutating ~= nil then
		return { handled = true }
	end

	if ov.kind == "comment" then
		local body = trim(ov.field.text)
		if body == "" then
			return { handled = true, toast = { level = "info", text = "Comment cannot be empty." } }
		end
		return {
			handled = true,
			mutate = {
				kind = if ov.target_kind == "issue" then "issue_comment" else "comment",
				repo_path = ov.repo_path,
				number = ov.number,
				body = body,
			},
		}
	elseif ov.kind == "reply" then
		local body = trim(ov.field.text)
		if body == "" then
			return { handled = true, toast = { level = "info", text = "Reply cannot be empty." } }
		end
		return {
			handled = true,
			mutate = {
				kind = "reply_inline",
				repo_path = ov.repo_path,
				number = ov.number,
				commit_id = ov.commit_id,
				path = ov.path,
				new_position = ov.new_position,
				old_position = ov.old_position,
				body = body,
			},
		}
	elseif ov.kind == "review" then
		local event_name = tostring(ov.event_select.value or "COMMENT")
		local body = trim(ov.field.text)
		if (event_name == "REQUEST_CHANGES" or event_name == "COMMENT") and body == "" then
			return {
				handled = true,
				toast = { level = "info", text = "A review comment is required for " .. event_name .. "." },
			}
		end
		return {
			handled = true,
			mutate = {
				kind = "submit_review",
				repo_path = ov.repo_path,
				number = ov.number,
				event = event_name,
				body = body,
				commit_id = ov.commit_id,
			},
		}
	elseif ov.kind == "inline_comment" then
		local body = trim(ov.field.text)
		if body == "" then
			return { handled = true, toast = { level = "info", text = "Comment cannot be empty." } }
		end
		local selected_line: diff.DiffLine? = nil
		for _, ln in ov.lines do
			if ln.id == ov.line_select.value then
				selected_line = ln
				break
			end
		end
		if selected_line == nil then
			return { handled = true, toast = { level = "error", text = "Select a diff line first." } }
		end
		local new_pos = 0
		local old_pos = 0
		if selected_line.kind == "del" then
			old_pos = selected_line.old_line or 0
		else
			new_pos = selected_line.new_line or 0
		end
		return {
			handled = true,
			mutate = {
				kind = "inline_comment",
				repo_path = ov.repo_path,
				number = ov.number,
				commit_id = ov.head_sha,
				path = ov.new_path or ov.old_path,
				new_position = new_pos,
				old_position = old_pos,
				body = body,
			},
		}
	elseif ov.kind == "merge" then
		if ov.conflict_error ~= nil then
			return {
				handled = true,
				toast = { level = "error", text = "PR cannot merge (refresh and re-review first)." },
			}
		end
		return {
			handled = true,
			mutate = {
				kind = "merge",
				repo_path = ov.repo_path,
				number = ov.number,
				strategy = tostring(ov.strategy_select.value or "merge"),
				head_commit_id = ov.reviewed_sha,
				delete_branch_after_merge = ov.delete_source_branch == true,
				merge_when_checks_succeed = ov.merge_when_checks_succeed == true,
			},
		}
	elseif ov.kind == "confirm" then
		return {
			handled = true,
			mutate = {
				kind = ov.action,
				repo_path = ov.repo_path,
				number = ov.number,
				run_id = ov.run_id,
			},
		}
	elseif ov.kind == "dispatch_workflow" then
		local wf = trim(ov.workflow_field.text)
		if wf == "" then
			wf = trim(ov.workflow_select.value)
		end
		if wf == "" then
			return { handled = true, toast = { level = "info", text = "Workflow filename is required (e.g. ci.yml)." } }
		end
		local ref_name = trim(ov.ref_field.text)
		if ref_name == "" then
			return { handled = true, toast = { level = "info", text = "Branch or tag ref is required." } }
		end
		local inputs, ierr = M.parse_kv_lines(ov.inputs_field.text)
		if ierr ~= nil then
			return { handled = true, toast = { level = "error", text = ierr } }
		end
		return {
			handled = true,
			mutate = {
				kind = "dispatch_workflow",
				repo_path = ov.repo_path,
				workflow = wf,
				ref = ref_name,
				inputs = inputs or {},
			},
		}
	elseif ov.kind == "create_issue" then
		local title = trim(ov.title_field.text)
		if title == "" then
			return { handled = true, toast = { level = "info", text = "Issue title is required." } }
		end
		return {
			handled = true,
			mutate = {
				kind = "create_issue",
				repo_path = ov.repo_path,
				fields = {
					title = title,
					label_names = trim(ov.labels_field.text),
					body = trim(ov.body_field.text),
				},
			},
		}
	elseif ov.kind == "settings" then
		local prev_host = state.host
		local next_host = ov.host_select.value or state.host
		state.diff_mode = ov.diff_mode_select.value or state.diff_mode
		state.diff_wrap = ov.diff_wrap == true
		state.show_system_notes_default = ov.show_system_notes == true
		if state.detail ~= nil then
			state.detail.show_system_notes = state.show_system_notes_default
		end
		if state.issue_detail ~= nil then
			state.issue_detail.show_system_notes = state.show_system_notes_default
		end
		local rsecs = tonumber(ov.refresh_select.value)
		if rsecs ~= nil then
			state.refresh_secs = rsecs
		end
		state.overlay = nil
		state.focused_field = nil
		if next_host ~= nil and next_host ~= prev_host then
			return {
				handled = true,
				focus_node = false,
				save_prefs_kv = true,
				switch_host = { host = next_host, save_default = true },
			}
		end
		return {
			handled = true,
			focus_node = false,
			save_prefs_kv = true,
			toast = { level = "success", text = "Settings saved" },
		}
	end
	return { handled = false }
end

local function activate_switcher_item(state: any, item_id: string?): Intent
	local items = M.get_switcher_items(state)
	local chosen = nil
	if item_id ~= nil then
		for _, it in items do
			if it.id == item_id then
				chosen = it
				break
			end
		end
	else
		local idx = math.clamp(state.overlay.selected_idx or 1, 1, math.max(1, #items))
		chosen = items[idx]
	end
	if chosen == nil then
		return { handled = true }
	end
	state.overlay = nil
	state.focused_field = nil
	state.page_mode = "list"
	state.detail = nil
	state.action_detail = nil
	state.issue_detail = nil
	state.page = 1
	state.selected_pr_key = nil
	state.repo_actions.page = 1
	state.repo_actions.selected_id = nil
	state.repo_actions.items = {}
	state.repo_actions.error = nil
	state.repo_actions.legacy_tasks = false
	state.issues.page = 1
	state.issues.selected_key = nil
	state.issues.items = {}
	state.issues.error = nil
	if chosen.kind == "global" then
		state.context = { kind = "global", path = nil }
		if state.scope_filter == "all" then
			state.scope_filter = "created_by_me"
		end
	elseif chosen.kind == "org" then
		state.context = { kind = "org", path = chosen.path }
		state.scope_filter = "all"
	else
		state.context = { kind = "project", path = chosen.path }
		state.scope_filter = "all"
	end
	return {
		handled = true,
		focus_node = false,
		fetch_active_list = true,
	}
end

local function open_pr_from_list(state: any, pr: any): Intent
	if type(pr) ~= "table" or state.host == nil then
		return { handled = false }
	end
	local repo_path = pr.repo_path
	if type(repo_path) ~= "string" or repo_path == "" then
		repo_path = url.extract_repo_path(pr) or state.context.path or ""
	end
	if repo_path == "" then
		return { handled = false }
	end
	state.page_mode = "pr_detail"
	state.detail = M.new_detail(state.host, repo_path, pr.number, "overview")
	state.detail.show_system_notes = state.show_system_notes_default
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_detail = true,
	}
end

local function open_action_from_list(state: any, run: any): Intent
	if type(run) ~= "table" or state.host == nil or run.id == nil then
		return { handled = false }
	end
	local repo_path = state.context.path
	if type(repo_path) ~= "string" or repo_path == "" then
		return { handled = false }
	end
	if run.legacy_task == true then
		return {
			handled = true,
			toast = {
				level = "info",
				text = "Forgejo <16 legacy task",
				sub = "Per-run job logs require Forgejo >= 16.0. Press Shift+B to open in browser.",
			},
		}
	end
	state.page_mode = "action_detail"
	state.action_detail = M.new_action_detail(state.host, repo_path, run.id)
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_action_detail = true,
	}
end

local function open_issue_from_list(state: any, iss: any): Intent
	if type(iss) ~= "table" or state.host == nil or iss.number == nil then
		return { handled = false }
	end
	local repo_path = iss.repo_path
	if type(repo_path) ~= "string" or repo_path == "" then
		repo_path = url.extract_repo_path(iss) or state.context.path or ""
	end
	if repo_path == "" then
		return { handled = false }
	end
	state.page_mode = "issue_detail"
	state.issue_detail = M.new_issue_detail(state.host, repo_path, iss.number)
	state.issue_detail.show_system_notes = state.show_system_notes_default
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_issue_detail = true,
	}
end

local function get_focused_field_binding(state: any): {
	id: string,
	field: TextField,
	multiline: boolean,
	on_submit: () -> Intent,
	on_ctrl_enter: (() -> Intent)?,
	on_escape: () -> Intent,
	on_change: (() -> Intent)?,
}?
	local fid = state.focused_field
	if fid == nil then
		return nil
	end
	local ov = state.overlay
	if ov ~= nil then
		if ov.kind == "comment" and fid == M.IDS.COMMENT_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "reply" and fid == M.IDS.REPLY_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "review" and fid == M.IDS.REVIEW_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "inline_comment" and fid == M.IDS.INLINE_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "switcher" and fid == M.IDS.SWITCHER_INPUT then
			return {
				id = fid,
				field = ov.field,
				multiline = false,
				on_submit = function() return activate_switcher_item(state, nil) end,
				on_escape = function()
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					ov.selected_idx = 1
					return { handled = true, switcher_search = ov.field.text }
				end,
			}
		elseif ov.kind == "dispatch_workflow" then
			local function close_dw(): Intent
				state.overlay = nil
				state.focused_field = nil
				return { handled = true, focus_node = false }
			end
			if fid == M.IDS.DISPATCH_WORKFLOW_INPUT then
				return {
					id = fid,
					field = ov.workflow_field,
					multiline = false,
					on_submit = function()
						state.focused_field = M.IDS.DISPATCH_REF_INPUT
						return { handled = true, focus_node = M.IDS.DISPATCH_REF_INPUT }
					end,
					on_ctrl_enter = function() return submit_overlay(state) end,
					on_escape = close_dw,
				}
			elseif fid == M.IDS.DISPATCH_REF_INPUT then
				return {
					id = fid,
					field = ov.ref_field,
					multiline = false,
					on_submit = function()
						state.focused_field = M.IDS.DISPATCH_INPUTS_BODY
						return { handled = true, focus_node = M.IDS.DISPATCH_INPUTS_BODY }
					end,
					on_ctrl_enter = function() return submit_overlay(state) end,
					on_escape = close_dw,
				}
			elseif fid == M.IDS.DISPATCH_INPUTS_BODY then
				return {
					id = fid,
					field = ov.inputs_field,
					multiline = true,
					on_submit = function() return submit_overlay(state) end,
					on_ctrl_enter = function() return submit_overlay(state) end,
					on_escape = close_dw,
				}
			end
		elseif ov.kind == "create_issue" then
			local function close_ci(): Intent
				state.overlay = nil
				state.focused_field = nil
				return { handled = true, focus_node = false }
			end
			if fid == M.IDS.CREATE_ISSUE_TITLE then
				return {
					id = fid,
					field = ov.title_field,
					multiline = false,
					on_submit = function()
						state.focused_field = M.IDS.CREATE_ISSUE_LABELS
						return { handled = true, focus_node = M.IDS.CREATE_ISSUE_LABELS }
					end,
					on_ctrl_enter = function() return submit_overlay(state) end,
					on_escape = close_ci,
				}
			elseif fid == M.IDS.CREATE_ISSUE_LABELS then
				return {
					id = fid,
					field = ov.labels_field,
					multiline = false,
					on_submit = function()
						state.focused_field = M.IDS.CREATE_ISSUE_BODY
						return { handled = true, focus_node = M.IDS.CREATE_ISSUE_BODY }
					end,
					on_ctrl_enter = function() return submit_overlay(state) end,
					on_escape = close_ci,
				}
			elseif fid == M.IDS.CREATE_ISSUE_BODY then
				return {
					id = fid,
					field = ov.body_field,
					multiline = true,
					on_submit = function() return submit_overlay(state) end,
					on_ctrl_enter = function() return submit_overlay(state) end,
					on_escape = close_ci,
				}
			end
		end
		return nil
	end

	if state.page_mode == "list" then
		if state.view_section == "prs" and fid == M.IDS.LIST_SEARCH then
			return {
				id = fid,
				field = state.search,
				multiline = false,
				on_submit = function()
					state.search_submitted = trim(state.search.text)
					state.page = 1
					state.focused_field = nil
					return { handled = true, focus_node = false, fetch_list = true }
				end,
				on_escape = function()
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
			}
		elseif state.view_section == "actions" and fid == M.IDS.ACTION_REF_INPUT then
			local ra = state.repo_actions
			return {
				id = fid,
				field = ra.ref_field,
				multiline = false,
				on_submit = function()
					ra.ref_submitted = trim(ra.ref_field.text)
					ra.page = 1
					state.focused_field = nil
					return { handled = true, focus_node = false, fetch_action_list = true }
				end,
				on_escape = function()
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
			}
		elseif state.view_section == "issues" and fid == M.IDS.ISSUE_SEARCH then
			local iss = state.issues
			return {
				id = fid,
				field = iss.search,
				multiline = false,
				on_submit = function()
					iss.search_submitted = trim(iss.search.text)
					iss.page = 1
					state.focused_field = nil
					return { handled = true, focus_node = false, fetch_issue_list = true }
				end,
				on_escape = function()
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
			}
		end
	end

	return nil
end

local function handle_select_key(sel_ctx: any, k: any): Intent
	local sel: SelectState = sel_ctx.sel
	local options = sel_ctx.options

	local function move(delta: number)
		local enabled = {}
		for _, opt in options do
			if opt.disabled ~= true then
				table.insert(enabled, opt.value)
			end
		end
		if #enabled == 0 then
			return
		end
		local idx = 1
		for i, v in enabled do
			if v == sel.active then
				idx = i
				break
			end
		end
		local next_idx = math.clamp(idx + delta, 1, #enabled)
		sel.active = enabled[next_idx]
	end

	if k.name == "escape" then
		sel.open = false
		if sel.search then
			sel.query = ""
			sel.cursor = 0
		end
		return { handled = true }
	elseif k.name == "up" or (k.ctrl and k.name == "p") then
		move(-1)
		return { handled = true }
	elseif k.name == "down" or (k.ctrl and k.name == "n") then
		move(1)
		return { handled = true }
	elseif k.name == "enter" then
		if sel.active ~= nil then
			for _, opt in options do
				if opt.value == sel.active and opt.disabled ~= true then
					return sel_ctx.on_commit(opt.value)
				end
			end
		end
		if #options > 0 and options[1].disabled ~= true then
			return sel_ctx.on_commit(options[1].value)
		end
		sel.open = false
		return { handled = true }
	end

	if sel.search then
		local changed = false
		if k.name == "backspace" then
			if sel.cursor > 0 then
				local prev = utf16.prev_pos(sel.query, sel.cursor)
				local nt, nc = utf16.splice(sel.query, prev, sel.cursor, "")
				sel.query = nt
				sel.cursor = nc
				changed = true
			end
		elseif k.name == "delete" then
			local nxt = utf16.next_pos(sel.query, sel.cursor)
			if nxt > sel.cursor then
				local nt, nc = utf16.splice(sel.query, sel.cursor, nxt, "")
				sel.query = nt
				sel.cursor = nc
				changed = true
			end
		elseif k.name == "left" then
			sel.cursor = utf16.prev_pos(sel.query, sel.cursor)
			return { handled = true }
		elseif k.name == "right" then
			sel.cursor = utf16.next_pos(sel.query, sel.cursor)
			return { handled = true }
		elseif k.name == "home" then
			sel.cursor = 0
			return { handled = true }
		elseif k.name == "end" then
			sel.cursor = utf16.len(sel.query)
			return { handled = true }
		elseif k.name == "paste" and type(k.text) == "string" and k.text ~= "" then
			local clean = string.gsub(string.gsub(k.text, "\r\n", " "), "[\r\n]", " ")
			local nt, nc = utf16.splice(sel.query, sel.cursor, sel.cursor, clean)
			sel.query = nt
			sel.cursor = nc
			changed = true
		elseif type(k.text) == "string" and k.text ~= "" and not k.ctrl and not k.meta then
			local b = string.byte(k.text, 1)
			if b ~= nil and b >= 32 then
				local nt, nc = utf16.splice(sel.query, sel.cursor, sel.cursor, k.text)
				sel.query = nt
				sel.cursor = nc
				changed = true
			end
		else
			-- Swallow keys while searchable select is open so nothing leaks to PR/Issue/Actions shortcuts.
			return { handled = true }
		end

		if changed then
			return { handled = true }
		end
	end

	return { handled = true }
end

local function handle_field_key(state: any, binding: any, k: any): Intent
	local f: TextField = binding.field

	if k.name == "escape" then
		return binding.on_escape()
	end

	-- Switcher keeps up/down list navigation active while typing in its search box.
	if state.overlay ~= nil and state.overlay.kind == "switcher" then
		if k.name == "up" or (k.ctrl and k.name == "p") then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				state.overlay.selected_idx = math.clamp((state.overlay.selected_idx or 1) - 1, 1, #items)
			end
			return { handled = true }
		elseif k.name == "down" or (k.ctrl and k.name == "n") then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				state.overlay.selected_idx = math.clamp((state.overlay.selected_idx or 1) + 1, 1, #items)
			end
			return { handled = true }
		end
	end

	-- Ctrl+L inside inline_comment opens line picker.
	if state.overlay ~= nil and state.overlay.kind == "inline_comment" and k.ctrl and k.name == "l" then
		state.overlay.line_select.open = true
		state.overlay.line_select.active = state.overlay.line_select.value
		return { handled = true }
	end

	-- Ctrl+E inside review modal opens review verdict picker.
	if state.overlay ~= nil and state.overlay.kind == "review" and k.ctrl and k.name == "e" then
		state.overlay.event_select.open = true
		state.overlay.event_select.active = state.overlay.event_select.value
		return { handled = true }
	end

	-- Multi-field modal Tab / Shift+Tab focus cycling.
	if k.name == "tab" and state.overlay ~= nil then
		local order: { string }? = nil
		if state.overlay.kind == "create_issue" then
			order = { M.IDS.CREATE_ISSUE_TITLE, M.IDS.CREATE_ISSUE_LABELS, M.IDS.CREATE_ISSUE_BODY }
		elseif state.overlay.kind == "dispatch_workflow" then
			order = { M.IDS.DISPATCH_WORKFLOW_INPUT, M.IDS.DISPATCH_REF_INPUT, M.IDS.DISPATCH_INPUTS_BODY }
		end
		if order ~= nil then
			local idx = 1
			for i, fid in order do
				if fid == binding.id then
					idx = i
					break
				end
			end
			local next_idx = if k.shift then (((idx - 2) % #order) + 1) else ((idx % #order) + 1)
			local next_id = order[next_idx]
			state.focused_field = next_id
			return { handled = true, focus_node = next_id }
		end
	end

	if (k.ctrl or k.meta) and k.name == "z" then
		if pop_undo(f) then
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	end

	if k.name == "enter" then
		if (k.ctrl or k.meta) and binding.on_ctrl_enter ~= nil then
			return binding.on_ctrl_enter()
		end
		if binding.multiline then
			if k.ctrl or k.meta then
				return binding.on_submit()
			end
			push_undo(f)
			local nt, nc = utf16.splice(f.text, f.cursor, f.cursor, "\n")
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		else
			return binding.on_submit()
		end
	elseif k.name == "backspace" then
		if f.cursor > 0 then
			push_undo(f)
			local prev = utf16.prev_pos(f.text, f.cursor)
			local nt, nc = utf16.splice(f.text, prev, f.cursor, "")
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	elseif k.name == "delete" then
		local nxt = utf16.next_pos(f.text, f.cursor)
		if nxt > f.cursor then
			push_undo(f)
			local nt, nc = utf16.splice(f.text, f.cursor, nxt, "")
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	elseif k.name == "left" then
		f.cursor = utf16.prev_pos(f.text, f.cursor)
		f.anchor = nil
		return { handled = true }
	elseif k.name == "right" then
		f.cursor = utf16.next_pos(f.text, f.cursor)
		f.anchor = nil
		return { handled = true }
	elseif k.name == "home" or (k.ctrl and k.name == "a") then
		f.cursor = if binding.multiline then utf16.line_start(f.text, f.cursor) else 0
		f.anchor = nil
		return { handled = true }
	elseif k.name == "end" or (k.ctrl and k.name == "e") then
		f.cursor = if binding.multiline then utf16.line_end(f.text, f.cursor) else utf16.len(f.text)
		f.anchor = nil
		return { handled = true }
	elseif k.name == "paste" and type(k.text) == "string" and k.text ~= "" then
		local ins = string.gsub(k.text, "\r\n", "\n")
		if not binding.multiline then
			ins = string.gsub(ins, "[\r\n]", " ")
		else
			ins = string.gsub(ins, "\r", "\n")
		end
		push_undo(f)
		local nt, nc = utf16.splice(f.text, f.cursor, f.cursor, ins)
		f.text = nt
		f.cursor = nc
		f.anchor = nil
		if binding.on_change ~= nil then
			return binding.on_change()
		end
		return { handled = true }
	elseif type(k.text) == "string" and k.text ~= "" and not k.ctrl and not k.meta then
		local b = string.byte(k.text, 1)
		if b ~= nil and b >= 32 then
			push_undo(f)
			local nt, nc = utf16.splice(f.text, f.cursor, f.cursor, k.text)
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
	end

	-- Swallow unhandled keys while editing so shortcuts never fire.
	return { handled = false }
end

local function handle_overlay_key(state: any, k: any): Intent
	local ov = state.overlay
	if ov == nil then
		return { handled = false }
	end

	if k.name == "escape" then
		sync_overlay_draft(state)
		state.overlay = nil
		state.focused_field = nil
		return { handled = true, focus_node = false }
	end

	if ov.kind == "merge" then
		if k.name == "enter" then
			return submit_overlay(state)
		elseif k.name == "s" then
			ov.strategy_select.open = true
			ov.strategy_select.active = ov.strategy_select.value
			return { handled = true }
		elseif k.name == "d" then
			ov.delete_source_branch = not ov.delete_source_branch
			return { handled = true }
		elseif k.name == "a" then
			ov.merge_when_checks_succeed = not ov.merge_when_checks_succeed
			return { handled = true }
		end
	elseif ov.kind == "confirm" then
		if k.name == "enter" then
			return submit_overlay(state)
		end
	elseif ov.kind == "settings" then
		if k.name == "enter" then
			return submit_overlay(state)
		end
	elseif ov.kind == "job_log" then
		if k.name == "r" then
			ov.loading = true
			ov.error = nil
			return {
				handled = true,
				fetch_job_log = {
					repo_path = ov.repo_path,
					job_id = ov.job_id,
					job_name = ov.job_name,
					job_status = ov.job_status,
				},
			}
		elseif k.name == "y" and ov.text ~= "" then
			return { handled = true, copy = { text = ov.text, label = "Job log copied" } }
		end
	elseif ov.kind == "switcher" then
		if k.name == "up" or k.name == "k" then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				ov.selected_idx = math.clamp((ov.selected_idx or 1) - 1, 1, #items)
			end
			return { handled = true }
		elseif k.name == "down" or k.name == "j" then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				ov.selected_idx = math.clamp((ov.selected_idx or 1) + 1, 1, #items)
			end
			return { handled = true }
		elseif k.name == "enter" then
			return activate_switcher_item(state, nil)
		end
	elseif
		ov.kind == "comment"
		or ov.kind == "reply"
		or ov.kind == "review"
		or ov.kind == "inline_comment"
		or ov.kind == "dispatch_workflow"
		or ov.kind == "create_issue"
	then
		if (k.ctrl or k.meta) and k.name == "enter" then
			return submit_overlay(state)
		elseif ov.kind == "inline_comment" and k.ctrl and k.name == "l" then
			ov.line_select.open = true
			ov.line_select.active = ov.line_select.value
			return { handled = true }
		elseif ov.kind == "review" and k.ctrl and k.name == "e" then
			ov.event_select.open = true
			ov.event_select.active = ov.event_select.value
			return { handled = true }
		end
	end

	return { handled = false }
end

local function move_pr_selection(state: any, delta: number): boolean
	local prs = state.prs
	if #prs == 0 then
		return false
	end
	local idx = 0
	if state.selected_pr_key ~= nil then
		for i, pr in prs do
			if M.pr_key(pr) == state.selected_pr_key then
				idx = i
				break
			end
		end
	end
	local next_idx = if idx == 0 then (if delta >= 0 then 1 else #prs) else math.clamp(idx + delta, 1, #prs)
	local next_key = M.pr_key(prs[next_idx])
	if next_key == state.selected_pr_key then
		return false
	end
	state.selected_pr_key = next_key
	return true
end

local function move_action_selection(state: any, delta: number): boolean
	local items = state.repo_actions.items
	if #items == 0 then
		return false
	end
	local idx = 0
	if state.repo_actions.selected_id ~= nil then
		for i, r in items do
			if r.id == state.repo_actions.selected_id then
				idx = i
				break
			end
		end
	end
	local next_idx = if idx == 0 then (if delta >= 0 then 1 else #items) else math.clamp(idx + delta, 1, #items)
	local next_id = items[next_idx].id
	if next_id == state.repo_actions.selected_id then
		return false
	end
	state.repo_actions.selected_id = next_id
	return true
end

local function move_issue_selection(state: any, delta: number): boolean
	local items = state.issues.items
	if #items == 0 then
		return false
	end
	local idx = 0
	if state.issues.selected_key ~= nil then
		for i, iss in items do
			if M.issue_key(iss) == state.issues.selected_key then
				idx = i
				break
			end
		end
	end
	local next_idx = if idx == 0 then (if delta >= 0 then 1 else #items) else math.clamp(idx + delta, 1, #items)
	local next_key = M.issue_key(items[next_idx])
	if next_key == state.issues.selected_key then
		return false
	end
	state.issues.selected_key = next_key
	return true
end

local function trigger_approve_or_dismiss(state: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil or state.mutating ~= nil then
		return { handled = false }
	end
	local pr = d.pr.data
	local reviews_data = if d.reviews.status == "ok" then d.reviews.data else nil
	local ap = M.approve_state(pr, reviews_data, state.user)
	if not ap.can_act then
		return {
			handled = true,
			toast = { level = "info", text = ap.disabled_reason or "Approval not available." },
		}
	end
	if ap.approved_by_me and ap.my_approval_review_id ~= nil then
		return {
			handled = true,
			mutate = {
				kind = "dismiss_review",
				repo_path = d.repo_path,
				number = d.number,
				review_id = ap.my_approval_review_id,
				message = "Approval dismissed",
			},
		}
	end
	return {
		handled = true,
		mutate = {
			kind = "approve",
			repo_path = d.repo_path,
			number = d.number,
			commit_id = pr.head_sha or "",
		},
	}
end

local function trigger_draft_toggle(state: any): Intent
	local d = state.detail
	if d == nil or d.pr.status ~= "ok" or d.pr.data == nil or state.mutating ~= nil then
		return { handled = false }
	end
	local pr = d.pr.data
	if pr.merged == true or pr.state ~= "open" then
		return { handled = true, toast = { level = "info", text = "Only open PRs can toggle WIP." } }
	end
	local was_draft, new_title = M.toggle_draft_title(pr)
	return {
		handled = true,
		mutate = {
			kind = "toggle_draft",
			repo_path = d.repo_path,
			number = d.number,
			was_draft = was_draft,
			title = new_title,
		},
	}
end

local function switch_detail_tab(state: any, tab: string): Intent
	local d = state.detail
	if d == nil then
		return { handled = false }
	end
	if d.tab == tab then
		return { handled = false }
	end
	d.tab = tab
	local fetch_section: string? = nil
	if tab == "changes" and d.diff_snapshot.status == "idle" then
		fetch_section = "diff_snapshot"
	elseif tab == "commits" and d.commits.status == "idle" then
		fetch_section = "commits"
	elseif tab == "actions" and d.runs.status == "idle" then
		fetch_section = "runs"
	end
	return { handled = true, fetch_section = fetch_section }
end

function M.handle_key(state: any, k: any): Intent
	-- 1) Open select menu takes strict precedence over everything.
	local open_sel = get_open_select(state)
	if open_sel ~= nil then
		local res = handle_select_key(open_sel, k)
		if open_sel.sel.search and open_sel.sel.open and state.overlay ~= nil and state.overlay.kind == "inline_comment" then
			local opts = M.filtered_inline_options(state.overlay)
			local found = false
			for _, o in opts do
				if o.value == open_sel.sel.active then
					found = true
					break
				end
			end
			if not found then
				open_sel.sel.active = if #opts > 0 then opts[1].value else nil
			end
		end
		return res
	end

	-- 2) Active text field (focused_field).
	local field_binding = get_focused_field_binding(state)
	if field_binding ~= nil then
		return handle_field_key(state, field_binding, k)
	end

	-- 3) Active modal / overlay controls.
	if state.overlay ~= nil then
		return handle_overlay_key(state, k)
	end

	-- 4) Active view shortcuts.
	if state.page_mode == "list" then
		if k.ctrl or k.meta or k.alt then
			return { handled = false }
		end
		if k.name == "tab" then
			local order = { "prs", "actions", "issues" }
			local idx = 1
			for i, s in order do
				if s == state.view_section then
					idx = i
					break
				end
			end
			local next_idx = if k.shift then (((idx - 2) % #order) + 1) else ((idx % #order) + 1)
			state.view_section = order[next_idx]
			close_all_selects(state)
			return { handled = true, fetch_active_list = true }
		elseif k.name == "g" then
			return M.open_switcher_overlay(state)
		elseif k.name == "r" then
			return { handled = true, fetch_active_list = true }
		elseif k.name == "," then
			return M.open_settings_overlay(state)
		end

		if state.view_section == "actions" then
			local ra = state.repo_actions
			if k.name == "j" or k.name == "down" then
				return { handled = move_action_selection(state, 1) }
			elseif k.name == "k" or k.name == "up" then
				return { handled = move_action_selection(state, -1) }
			elseif k.name == "enter" or k.name == "o" then
				for _, r in ra.items do
					if r.id == ra.selected_id then
						return open_action_from_list(state, r)
					end
				end
				if #ra.items > 0 then
					ra.selected_id = ra.items[1].id
					return open_action_from_list(state, ra.items[1])
				end
				return { handled = false }
			elseif k.name == "/" and state.context.kind == "project" then
				state.focused_field = M.IDS.ACTION_REF_INPUT
				return { handled = true, focus_node = M.IDS.ACTION_REF_INPUT }
			elseif k.name == "escape" then
				if ra.ref_submitted ~= "" or ra.ref_field.text ~= "" then
					ra.ref_field = M.new_field("")
					ra.ref_submitted = ""
					ra.page = 1
					return { handled = true, fetch_action_list = true }
				end
				return { handled = false }
			elseif k.name == "n" then
				return M.open_dispatch_workflow_overlay(state)
			elseif k.name == "1" then
				ra.status_filter = "all"
				ra.page = 1
				return { handled = true, fetch_action_list = true }
			elseif k.name == "2" then
				ra.status_filter = "running"
				ra.page = 1
				return { handled = true, fetch_action_list = true }
			elseif k.name == "3" then
				ra.status_filter = "success"
				ra.page = 1
				return { handled = true, fetch_action_list = true }
			elseif k.name == "4" then
				ra.status_filter = "failure"
				ra.page = 1
				return { handled = true, fetch_action_list = true }
			elseif k.name == "5" then
				ra.status_filter = "waiting"
				ra.page = 1
				return { handled = true, fetch_action_list = true }
			elseif k.name == "[" then
				if ra.page > 1 then
					ra.page -= 1
					return { handled = true, fetch_action_list = true }
				end
				return { handled = false }
			elseif k.name == "]" then
				local can_next = (ra.next_page ~= nil) or (ra.total_pages ~= nil and ra.page < ra.total_pages)
				if can_next then
					ra.page = ra.next_page or (ra.page + 1)
					return { handled = true, fetch_action_list = true }
				end
				return { handled = false }
			end
			return { handled = false }
		elseif state.view_section == "issues" then
			local iss = state.issues
			if k.name == "j" or k.name == "down" then
				return { handled = move_issue_selection(state, 1) }
			elseif k.name == "k" or k.name == "up" then
				return { handled = move_issue_selection(state, -1) }
			elseif k.name == "enter" or k.name == "o" then
				for _, it in iss.items do
					if M.issue_key(it) == iss.selected_key then
						return open_issue_from_list(state, it)
					end
				end
				if #iss.items > 0 then
					iss.selected_key = M.issue_key(iss.items[1])
					return open_issue_from_list(state, iss.items[1])
				end
				return { handled = false }
			elseif k.name == "/" then
				state.focused_field = M.IDS.ISSUE_SEARCH
				return { handled = true, focus_node = M.IDS.ISSUE_SEARCH }
			elseif k.name == "escape" then
				if iss.search_submitted ~= "" or iss.search.text ~= "" then
					iss.search = M.new_field("")
					iss.search_submitted = ""
					iss.page = 1
					return { handled = true, fetch_issue_list = true }
				end
				return { handled = false }
			elseif k.name == "n" then
				return M.open_create_issue_overlay(state)
			elseif k.name == "1" then
				iss.state_filter = "open"
				iss.page = 1
				return { handled = true, fetch_issue_list = true }
			elseif k.name == "2" then
				iss.state_filter = "closed"
				iss.page = 1
				return { handled = true, fetch_issue_list = true }
			elseif k.name == "3" then
				iss.state_filter = "all"
				iss.page = 1
				return { handled = true, fetch_issue_list = true }
			elseif k.name == "[" then
				if iss.page > 1 then
					iss.page -= 1
					return { handled = true, fetch_issue_list = true }
				end
				return { handled = false }
			elseif k.name == "]" then
				local can_next = (iss.next_page ~= nil) or (iss.total_pages ~= nil and iss.page < iss.total_pages)
				if can_next then
					iss.page = iss.next_page or (iss.page + 1)
					return { handled = true, fetch_issue_list = true }
				end
				return { handled = false }
			end
			return { handled = false }
		end

		-- PR list shortcuts.
		if k.name == "j" or k.name == "down" then
			return { handled = move_pr_selection(state, 1) }
		elseif k.name == "k" or k.name == "up" then
			return { handled = move_pr_selection(state, -1) }
		elseif k.name == "enter" or k.name == "o" then
			for _, pr in state.prs do
				if M.pr_key(pr) == state.selected_pr_key then
					return open_pr_from_list(state, pr)
				end
			end
			if #state.prs > 0 then
				state.selected_pr_key = M.pr_key(state.prs[1])
				return open_pr_from_list(state, state.prs[1])
			end
			return { handled = false }
		elseif k.name == "/" then
			state.focused_field = M.IDS.LIST_SEARCH
			return { handled = true, focus_node = M.IDS.LIST_SEARCH }
		elseif k.name == "escape" then
			if state.search_submitted ~= "" or state.search.text ~= "" then
				state.search = M.new_field("")
				state.search_submitted = ""
				state.page = 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif k.name == "1" then
			state.state_filter = "open"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "2" then
			state.state_filter = "merged"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "3" then
			state.state_filter = "closed"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "4" then
			state.state_filter = "all"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "[" then
			if state.page > 1 then
				state.page -= 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif k.name == "]" then
			local can_next = (state.next_page ~= nil)
				or (state.total_pages ~= nil and state.page < state.total_pages)
			if can_next then
				state.page = state.next_page or (state.page + 1)
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		end
		return { handled = false }
	end

	if state.page_mode == "action_detail" then
		local ad = state.action_detail
		if ad == nil or k.ctrl or k.meta or k.alt then
			return { handled = false }
		end
		if k.name == "escape" or k.name == "backspace" then
			state.page_mode = "list"
			state.view_section = "actions"
			state.action_detail = nil
			state.focused_field = nil
			return {
				handled = true,
				focus_node = false,
				fetch_action_list = (state.context.kind == "project"),
			}
		elseif (k.name == "r" and k.shift) or k.name == "R" then
			return {
				handled = true,
				mutate = {
					kind = "rerun_run",
					repo_path = ad.repo_path,
					run_id = ad.run_id,
				},
			}
		elseif (k.name == "x" and k.shift) or k.name == "X" then
			return M.open_confirm_cancel_run(state)
		elseif k.name == "r" and not k.shift then
			return { handled = true, fetch_action_detail = true }
		elseif k.name == "y" and not k.shift then
			if ad.run.status == "ok" and ad.run.data ~= nil and type(ad.run.data.html_url) == "string" and ad.run.data.html_url ~= "" then
				return { handled = true, copy = { text = ad.run.data.html_url, label = "Run URL copied" } }
			end
			return { handled = false }
		elseif (k.name == "b" and k.shift) or k.name == "B" then
			if ad.run.status == "ok" and ad.run.data ~= nil and type(ad.run.data.html_url) == "string" and ad.run.data.html_url ~= "" then
				return { handled = true, open_browser = ad.run.data.html_url }
			end
			return { handled = false }
		elseif k.name == "," then
			return M.open_settings_overlay(state)
		end

		if ad.jobs.status == "ok" and type(ad.jobs.data) == "table" then
			local jobs = ad.jobs.data.items or {}
			if #jobs > 0 then
				local idx = 1
				for i, j in jobs do
					if j.id == ad.selected_job_id then
						idx = i
						break
					end
				end
				if k.name == "j" or k.name == "down" then
					ad.selected_job_id = jobs[math.clamp(idx + 1, 1, #jobs)].id
					return { handled = true }
				elseif k.name == "k" or k.name == "up" then
					ad.selected_job_id = jobs[math.clamp(idx - 1, 1, #jobs)].id
					return { handled = true }
				elseif k.name == "enter" or k.name == "l" then
					local chosen = jobs[idx]
					if chosen ~= nil then
						return M.open_job_log_overlay(state, chosen, ad.repo_path)
					end
				end
			end
		end
		return { handled = false }
	elseif state.page_mode == "issue_detail" then
		local idet = state.issue_detail
		if idet == nil or k.ctrl or k.meta or k.alt then
			return { handled = false }
		end
		if k.name == "escape" or k.name == "backspace" then
			state.page_mode = "list"
			state.view_section = "issues"
			state.issue_detail = nil
			state.focused_field = nil
			return {
				handled = true,
				focus_node = false,
				fetch_issue_list = true,
			}
		elseif k.name == "c" and not k.shift then
			return M.open_comment_overlay(state)
		elseif (k.name == "x" and k.shift) or k.name == "X" then
			return M.open_confirm_close_reopen_issue(state)
		elseif k.name == "s" and not k.shift then
			idet.show_system_notes = not idet.show_system_notes
			return { handled = true }
		elseif k.name == "r" and not k.shift then
			return { handled = true, fetch_issue_detail = true }
		elseif k.name == "y" and not k.shift then
			if idet.issue.status == "ok" and idet.issue.data ~= nil and type(idet.issue.data.html_url) == "string" and idet.issue.data.html_url ~= "" then
				return { handled = true, copy = { text = idet.issue.data.html_url, label = "Issue URL copied" } }
			end
			return { handled = false }
		elseif (k.name == "b" and k.shift) or k.name == "B" then
			if idet.issue.status == "ok" and idet.issue.data ~= nil and type(idet.issue.data.html_url) == "string" and idet.issue.data.html_url ~= "" then
				return { handled = true, open_browser = idet.issue.data.html_url }
			end
			return { handled = false }
		elseif k.name == "," then
			return M.open_settings_overlay(state)
		end
		return { handled = false }
	end

	-- PR Detail view shortcuts.
	local d = state.detail
	if d == nil or k.ctrl or k.meta or k.alt then
		return { handled = false }
	end

	if k.name == "escape" or k.name == "backspace" then
		state.page_mode = "list"
		state.detail = nil
		state.focused_field = nil
		return { handled = true, focus_node = false, fetch_list = (#state.prs == 0) }
	elseif k.name == "tab" then
		local order = { "overview", "changes", "commits", "actions" }
		local idx = 1
		for i, t in order do
			if t == d.tab then
				idx = i
				break
			end
		end
		local next_idx = if k.shift then (((idx - 2) % #order) + 1) else ((idx % #order) + 1)
		return switch_detail_tab(state, order[next_idx])
	elseif k.name == "1" then
		return switch_detail_tab(state, "overview")
	elseif k.name == "2" then
		return switch_detail_tab(state, "changes")
	elseif k.name == "3" then
		return switch_detail_tab(state, "commits")
	elseif k.name == "4" then
		return switch_detail_tab(state, "actions")
	elseif k.name == "r" and not k.shift then
		return { handled = true, fetch_detail = true }
	elseif (k.name == "a" and k.shift) or k.name == "A" then
		return M.open_review_overlay(state)
	elseif k.name == "a" and not k.shift then
		return trigger_approve_or_dismiss(state)
	elseif k.name == "m" and not k.shift then
		return M.open_merge_overlay(state)
	elseif k.name == "c" and not k.shift then
		if d.tab == "changes" then
			return M.open_inline_comment_overlay(state)
		end
		return M.open_comment_overlay(state)
	elseif k.name == "d" and not k.shift then
		return trigger_draft_toggle(state)
	elseif (k.name == "x" and k.shift) or k.name == "X" then
		return M.open_confirm_close_reopen(state)
	elseif k.name == "y" and not k.shift then
		if d.pr.status == "ok" and d.pr.data ~= nil and type(d.pr.data.html_url) == "string" and d.pr.data.html_url ~= "" then
			return { handled = true, copy = { text = d.pr.data.html_url, label = "PR URL copied" } }
		end
		return { handled = false }
	elseif (k.name == "b" and k.shift) or k.name == "B" then
		if d.pr.status == "ok" and d.pr.data ~= nil and type(d.pr.data.html_url) == "string" and d.pr.data.html_url ~= "" then
			return { handled = true, open_browser = d.pr.data.html_url }
		end
		return { handled = false }
	elseif k.name == "," then
		return M.open_settings_overlay(state)
	end

	-- Tab-specific shortcuts.
	if d.tab == "overview" then
		if k.name == "s" and not k.shift then
			d.show_system_notes = not d.show_system_notes
			return { handled = true }
		end
	elseif d.tab == "changes" then
		if k.name == "v" and not k.shift then
			if state.diff_mode == "auto" then
				state.diff_mode = "unified"
			elseif state.diff_mode == "unified" then
				state.diff_mode = "split"
			else
				state.diff_mode = "auto"
			end
			return { handled = true }
		elseif k.name == "w" and not k.shift then
			state.diff_wrap = not state.diff_wrap
			return { handled = true }
		elseif k.name == "f" and not k.shift then
			d.changes_all_files = not d.changes_all_files
			return { handled = true }
		elseif k.name == "j" or k.name == "down" or k.name == "k" or k.name == "up" then
			if d.diff_snapshot.status == "ok" and d.diff_snapshot.data ~= nil then
				local files = d.diff_snapshot.data.files or {}
				if #files > 0 then
					local _, cur_idx = M.get_selected_file(d)
					local delta = if (k.name == "j" or k.name == "down") then 1 else -1
					local next_idx = math.clamp((cur_idx or 1) + delta, 1, #files)
					d.selected_file_key = M.file_key(files[next_idx])
					return { handled = true }
				end
			end
		end
	elseif d.tab == "commits" then
		if d.commits.status == "ok" and d.commits.data ~= nil then
			local commits = d.commits.data.items or {}
			if #commits > 0 and (k.name == "j" or k.name == "down" or k.name == "k" or k.name == "up") then
				local idx = 1
				for i, c in commits do
					if c.sha == d.selected_commit_sha then
						idx = i
						break
					end
				end
				local delta = if (k.name == "j" or k.name == "down") then 1 else -1
				d.selected_commit_sha = commits[math.clamp(idx + delta, 1, #commits)].sha
				return { handled = true }
			end
		end
	elseif d.tab == "actions" then
		if d.jobs.status == "ok" and d.jobs.data ~= nil then
			local jobs = d.jobs.data.items or {}
			if #jobs > 0 then
				local idx = 1
				for i, j in jobs do
					if j.id == d.selected_job_id then
						idx = i
						break
					end
				end
				if k.name == "j" or k.name == "down" then
					d.selected_job_id = jobs[math.clamp(idx + 1, 1, #jobs)].id
					return { handled = true }
				elseif k.name == "k" or k.name == "up" then
					d.selected_job_id = jobs[math.clamp(idx - 1, 1, #jobs)].id
					return { handled = true }
				elseif k.name == "enter" or k.name == "l" then
					local chosen = jobs[idx]
					if chosen ~= nil then
						return M.open_job_log_overlay(state, chosen, d.repo_path)
					end
				end
			end
		end
	end
	return { handled = false }
end

local function find_job_by_id(container: any, id_str: string?): any?
	if container == nil or container.jobs.status ~= "ok" or container.jobs.data == nil or id_str == nil then
		return nil
	end
	local jid = tonumber(id_str)
	if jid == nil then
		return nil
	end
	for _, j in container.jobs.data.items or {} do
		if j.id == jid then
			return j
		end
	end
	return nil
end

local function find_inline_thread_by_id(detail: any, thread_id: string?): any?
	if detail == nil or detail.reviews.status ~= "ok" or detail.reviews.data == nil or thread_id == nil then
		return nil
	end
	for _, th in detail.reviews.data.inline_threads or {} do
		if th.id == thread_id then
			return th
		end
	end
	return nil
end

function M.handle_event(state: any, ev: any): Intent
	local etype = ev.ev
	local id = ev.id

	-- Native text editing events.
	if etype == "focus" and type(id) == "string" then
		if state.overlay ~= nil and string.sub(id, 1, 6) ~= "layer." then
			return { handled = false }
		end
		close_all_selects(state)
		state.focused_field = id
		return { handled = true, focus_node = id }
	elseif etype == "edit" then
		local binding = get_focused_field_binding(state)
		if binding == nil or binding.id ~= id then
			return { handled = false }
		end
		local f = binding.field
		if ev.len ~= utf16.len(f.text) then
			return { handled = false }
		end
		local ins = tostring(ev.text or "")
		if not binding.multiline then
			ins = string.gsub(string.gsub(ins, "\r\n", " "), "[\r\n]", " ")
		else
			ins = string.gsub(ins, "\r\n", "\n")
		end
		local is_caret_only = (ev.from == ev.to and ins == "")
		if not is_caret_only then
			push_undo(f)
			local nt = utf16.splice(f.text, ev.from, ev.to, ins)
			f.text = nt
		end
		f.cursor = math.clamp(tonumber(ev.cursor) or 0, 0, utf16.len(f.text))
		f.anchor = nil
		if not is_caret_only and binding.on_change ~= nil then
			return binding.on_change()
		end
		return { handled = true }
	elseif etype == "undo" then
		local binding = get_focused_field_binding(state)
		if binding == nil or binding.id ~= id then
			return { handled = false }
		end
		if pop_undo(binding.field) then
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	end

	-- Overlay events (modal isolation).
	if state.overlay ~= nil then
		local ov = state.overlay
		if etype == "action" then
			local act = ev.act
			if act == "close_overlay" then
				sync_overlay_draft(state)
				state.overlay = nil
				state.focused_field = nil
				return { handled = true, focus_node = false }
			elseif act == "discard_overlay" then
				clear_overlay_draft(state)
				state.overlay = nil
				state.focused_field = nil
				return { handled = true, focus_node = false }
			elseif act == "submit_overlay" then
				return submit_overlay(state)
			elseif act == "clear" and id == M.IDS.SWITCHER_INPUT and ov.kind == "switcher" then
				ov.field = M.new_field("")
				ov.selected_idx = 1
				return { handled = true, switcher_search = "" }
			elseif act == "refresh_job_log" and ov.kind == "job_log" then
				ov.loading = true
				ov.error = nil
				return {
					handled = true,
					fetch_job_log = {
						repo_path = ov.repo_path,
						job_id = ov.job_id,
						job_name = ov.job_name,
						job_status = ov.job_status,
					},
				}
			elseif act == "rerun_log_job" and ov.kind == "job_log" then
				return {
					handled = true,
					mutate = { kind = "rerun_job", repo_path = ov.repo_path, job_id = ov.job_id },
				}
			elseif act == "copy_log" and ov.kind == "job_log" then
				return { handled = true, copy = { text = ov.text or "", label = "Job log copied" } }
			end
		elseif etype == "toggle" then
			if ov.kind == "inline_comment" and id == M.IDS.INLINE_LINE_SELECT then
				ov.line_select.open = ev.open == true
				ov.line_select.active = ov.line_select.value
				if ov.line_select.open then
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end
				return { handled = true }
			elseif ov.kind == "review" and id == M.IDS.REVIEW_EVENT_SELECT then
				ov.event_select.open = ev.open == true
				ov.event_select.active = ov.event_select.value
				if ov.event_select.open then
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end
				return { handled = true }
			elseif ov.kind == "merge" and id == M.IDS.MERGE_STRATEGY_SELECT then
				ov.strategy_select.open = ev.open == true
				ov.strategy_select.active = ov.strategy_select.value
				return { handled = true }
			elseif ov.kind == "dispatch_workflow" and id == M.IDS.DISPATCH_WORKFLOW_SELECT then
				ov.workflow_select.open = ev.open == true
				ov.workflow_select.active = ov.workflow_select.value
				if ov.workflow_select.open then
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end
				return { handled = true }
			elseif ov.kind == "settings" then
				if id == M.IDS.SETTINGS_HOST_SELECT then
					ov.host_select.open = ev.open == true
					ov.host_select.active = ov.host_select.value
					return { handled = true }
				elseif id == M.IDS.SETTINGS_DIFF_MODE_SELECT then
					ov.diff_mode_select.open = ev.open == true
					ov.diff_mode_select.active = ov.diff_mode_select.value
					return { handled = true }
				elseif id == M.IDS.SETTINGS_REFRESH_SELECT then
					ov.refresh_select.open = ev.open == true
					ov.refresh_select.active = ov.refresh_select.value
					return { handled = true }
				end
			end
		elseif etype == "change" then
			if ov.kind == "inline_comment" and id == M.IDS.INLINE_LINE_SELECT then
				ov.line_select.value = tostring(ev.value)
				ov.line_select.open = false
				ov.line_select.query = ""
				ov.line_select.cursor = 0
				return { handled = true }
			elseif ov.kind == "review" and id == M.IDS.REVIEW_EVENT_SELECT then
				ov.event_select.value = tostring(ev.value)
				ov.event_select.open = false
				return { handled = true }
			elseif ov.kind == "merge" then
				if id == M.IDS.MERGE_STRATEGY_SELECT then
					ov.strategy_select.value = tostring(ev.value)
					ov.strategy_select.open = false
					return { handled = true }
				elseif id == M.IDS.MERGE_DELETE_SW then
					ov.delete_source_branch = ev.value == true
					return { handled = true }
				elseif id == M.IDS.MERGE_AUTOMERGE_SW then
					ov.merge_when_checks_succeed = ev.value == true
					return { handled = true }
				end
			elseif ov.kind == "dispatch_workflow" and id == M.IDS.DISPATCH_WORKFLOW_SELECT then
				local v = tostring(ev.value)
				ov.workflow_select.value = v
				ov.workflow_select.open = false
				ov.workflow_field = M.new_field(v)
				return { handled = true }
			elseif ov.kind == "settings" then
				if id == M.IDS.SETTINGS_HOST_SELECT then
					ov.host_select.value = tostring(ev.value)
					ov.host_select.open = false
					return { handled = true }
				elseif id == M.IDS.SETTINGS_DIFF_MODE_SELECT then
					ov.diff_mode_select.value = tostring(ev.value)
					ov.diff_mode_select.open = false
					return { handled = true }
				elseif id == M.IDS.SETTINGS_REFRESH_SELECT then
					ov.refresh_select.value = tostring(ev.value)
					ov.refresh_select.open = false
					return { handled = true }
				elseif id == M.IDS.SETTINGS_DIFF_WRAP_SW then
					ov.diff_wrap = ev.value == true
					return { handled = true }
				elseif id == M.IDS.SETTINGS_SYS_NOTES_SW then
					ov.show_system_notes = ev.value == true
					return { handled = true }
				end
			end
		elseif (etype == "select" or etype == "activate") and ov.kind == "switcher" and id == M.IDS.SWITCHER_ITEMS then
			local idx_str = type(ev.item) == "string" and string.match(ev.item, "%.sw(%d+)$") or nil
			local idx = tonumber(idx_str)
			if idx ~= nil then
				ov.selected_idx = idx
				local items = M.get_switcher_items(state)
				if items[idx] ~= nil then
					return activate_switcher_item(state, items[idx].id)
				end
			end
			return { handled = true }
		end
		return { handled = false }
	end

	-- Global non-overlay actions.
	if etype == "action" then
		local act = ev.act
		if act == "open_switcher" then
			return M.open_switcher_overlay(state)
		elseif act == "open_settings" then
			return M.open_settings_overlay(state)
		elseif act == "refresh" then
			if state.page_mode == "pr_detail" then
				return { handled = true, fetch_detail = true }
			elseif state.page_mode == "action_detail" then
				return { handled = true, fetch_action_detail = true }
			elseif state.page_mode == "issue_detail" then
				return { handled = true, fetch_issue_detail = true }
			end
			return { handled = true, fetch_active_list = true }
		elseif act == "clear" and id == M.IDS.LIST_SEARCH then
			state.search = M.new_field("")
			state.search_submitted = ""
			state.page = 1
			state.focused_field = nil
			return { handled = true, focus_node = false, fetch_list = true }
		elseif act == "clear" and id == M.IDS.ACTION_REF_INPUT then
			state.repo_actions.ref_field = M.new_field("")
			state.repo_actions.ref_submitted = ""
			state.repo_actions.page = 1
			state.focused_field = nil
			return { handled = true, focus_node = false, fetch_action_list = true }
		elseif act == "clear" and id == M.IDS.ISSUE_SEARCH then
			state.issues.search = M.new_field("")
			state.issues.search_submitted = ""
			state.issues.page = 1
			state.focused_field = nil
			return { handled = true, focus_node = false, fetch_issue_list = true }
		elseif act == "reset_filters" then
			if state.view_section == "actions" then
				state.repo_actions.status_filter = "all"
				state.repo_actions.event_select.value = "all"
				state.repo_actions.event_select.open = false
				state.repo_actions.ref_field = M.new_field("")
				state.repo_actions.ref_submitted = ""
				state.repo_actions.page = 1
				return { handled = true, fetch_action_list = true }
			elseif state.view_section == "issues" then
				state.issues.state_filter = "open"
				state.issues.scope_filter = "all"
				state.issues.search = M.new_field("")
				state.issues.search_submitted = ""
				state.issues.page = 1
				return { handled = true, fetch_issue_list = true }
			end
			state.state_filter = "open"
			state.scope_filter = if state.context.kind == "global" then "created_by_me" else "all"
			state.search = M.new_field("")
			state.search_submitted = ""
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif act == "prev_page" then
			if state.view_section == "actions" then
				if state.repo_actions.page > 1 then
					state.repo_actions.page -= 1
					return { handled = true, fetch_action_list = true }
				end
				return { handled = false }
			elseif state.view_section == "issues" then
				if state.issues.page > 1 then
					state.issues.page -= 1
					return { handled = true, fetch_issue_list = true }
				end
				return { handled = false }
			end
			if state.page > 1 then
				state.page -= 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif act == "next_page" then
			if state.view_section == "actions" then
				local ra = state.repo_actions
				if ra.next_page ~= nil or (ra.total_pages ~= nil and ra.page < ra.total_pages) then
					ra.page = ra.next_page or (ra.page + 1)
					return { handled = true, fetch_action_list = true }
				end
				return { handled = false }
			elseif state.view_section == "issues" then
				local iss = state.issues
				if iss.next_page ~= nil or (iss.total_pages ~= nil and iss.page < iss.total_pages) then
					iss.page = iss.next_page or (iss.page + 1)
					return { handled = true, fetch_issue_list = true }
				end
				return { handled = false }
			end
			if state.next_page ~= nil or (state.total_pages ~= nil and state.page < state.total_pages) then
				state.page = state.next_page or (state.page + 1)
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif act == "sort" and id == M.IDS.PR_TABLE and type(ev.value) == "table" then
			local col = ev.value.col
			local dir = if ev.value.dir == "asc" then "asc" else "desc"
			if col == "updated" or col == "notes" or col == "number" then
				local mapped = if col == "notes" then "comments" else col
				state.sort = { col = mapped, dir = dir }
				state.page = 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif act == "sort" and id == M.IDS.ISSUE_TABLE and type(ev.value) == "table" then
			local col = ev.value.col
			local dir = if ev.value.dir == "asc" then "asc" else "desc"
			if col == "updated" or col == "notes" or col == "number" then
				local mapped = if col == "notes" then "comments" else col
				state.issues.sort = { col = mapped, dir = dir }
				state.issues.page = 1
				return { handled = true, fetch_issue_list = true }
			end
			return { handled = false }
		elseif act == "open_dispatch" then
			return M.open_dispatch_workflow_overlay(state)
		elseif act == "open_create_issue" then
			return M.open_create_issue_overlay(state)
		elseif act == "open_cancel_run" then
			return M.open_confirm_cancel_run(state)
		elseif act == "back" then
			if state.page_mode == "action_detail" then
				state.page_mode = "list"
				state.view_section = "actions"
				state.action_detail = nil
				state.focused_field = nil
				return {
					handled = true,
					focus_node = false,
					fetch_action_list = (state.context.kind == "project"),
				}
			elseif state.page_mode == "issue_detail" then
				state.page_mode = "list"
				state.view_section = "issues"
				state.issue_detail = nil
				state.focused_field = nil
				return {
					handled = true,
					focus_node = false,
					fetch_issue_list = true,
				}
			end
			state.page_mode = "list"
			state.detail = nil
			state.focused_field = nil
			return { handled = true, focus_node = false, fetch_list = (#state.prs == 0) }
		elseif act == "copy_url" then
			local target_url: string? = nil
			local label = "URL copied"
			if id == M.IDS.PR_TABLE and type(ev.item) == "string" then
				for _, pr in state.prs do
					if M.pr_key(pr) == ev.item then
						target_url = pr.html_url
						label = "PR URL copied"
						break
					end
				end
			elseif id == M.IDS.ACTION_TABLE and type(ev.item) == "string" then
				local rid = tonumber(ev.item)
				for _, r in state.repo_actions.items do
					if r.id == rid then
						target_url = r.html_url
						label = "Run URL copied"
						break
					end
				end
			elseif id == M.IDS.ISSUE_TABLE and type(ev.item) == "string" then
				for _, it in state.issues.items do
					if M.issue_key(it) == ev.item then
						target_url = it.html_url
						label = "Issue URL copied"
						break
					end
				end
			elseif state.page_mode == "action_detail" and state.action_detail ~= nil and state.action_detail.run.status == "ok" and state.action_detail.run.data ~= nil then
				target_url = state.action_detail.run.data.html_url
				label = "Run URL copied"
			elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil and state.issue_detail.issue.status == "ok" and state.issue_detail.issue.data ~= nil then
				target_url = state.issue_detail.issue.data.html_url
				label = "Issue URL copied"
			elseif state.detail ~= nil and state.detail.pr.status == "ok" and state.detail.pr.data ~= nil then
				target_url = state.detail.pr.data.html_url
				label = "PR URL copied"
			end
			if type(target_url) == "string" and target_url ~= "" then
				return { handled = true, copy = { text = target_url, label = label } }
			end
			return { handled = false }
		elseif act == "open_browser" then
			local target_url: string? = nil
			if id == M.IDS.PR_TABLE and type(ev.item) == "string" then
				for _, pr in state.prs do
					if M.pr_key(pr) == ev.item then
						target_url = pr.html_url
						break
					end
				end
			elseif id == M.IDS.ACTION_TABLE and type(ev.item) == "string" then
				local rid = tonumber(ev.item)
				for _, r in state.repo_actions.items do
					if r.id == rid then
						target_url = r.html_url
						break
					end
				end
			elseif id == M.IDS.ISSUE_TABLE and type(ev.item) == "string" then
				for _, it in state.issues.items do
					if M.issue_key(it) == ev.item then
						target_url = it.html_url
						break
					end
				end
			elseif state.page_mode == "action_detail" and state.action_detail ~= nil and state.action_detail.run.status == "ok" and state.action_detail.run.data ~= nil then
				target_url = state.action_detail.run.data.html_url
			elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil and state.issue_detail.issue.status == "ok" and state.issue_detail.issue.data ~= nil then
				target_url = state.issue_detail.issue.data.html_url
			elseif state.detail ~= nil and state.detail.pr.status == "ok" and state.detail.pr.data ~= nil then
				target_url = state.detail.pr.data.html_url
			end
			if type(target_url) == "string" and target_url ~= "" then
				return { handled = true, open_browser = target_url }
			end
			return { handled = false }
		elseif act == "copy_branch" and state.detail ~= nil and state.detail.pr.status == "ok" and state.detail.pr.data ~= nil then
			local br = tostring(state.detail.pr.data.head_ref or "")
			if br ~= "" then
				return { handled = true, copy = { text = br, label = "Branch copied" } }
			end
			return { handled = false }
		elseif act == "approve_toggle" then
			return trigger_approve_or_dismiss(state)
		elseif act == "open_review" then
			return M.open_review_overlay(state)
		elseif act == "open_merge" then
			return M.open_merge_overlay(state)
		elseif act == "open_comment" then
			return M.open_comment_overlay(state)
		elseif act == "open_inline_comment" then
			return M.open_inline_comment_overlay(state)
		elseif act == "toggle_draft" then
			return trigger_draft_toggle(state)
		elseif act == "open_close_reopen" then
			if state.page_mode == "issue_detail" then
				return M.open_confirm_close_reopen_issue(state)
			end
			return M.open_confirm_close_reopen(state)
		elseif act == "view_actions" then
			return switch_detail_tab(state, "actions")
		elseif act == "reply_thread" and type(ev.value) == "string" and state.detail ~= nil then
			local th = find_inline_thread_by_id(state.detail, ev.value)
			if th ~= nil then
				return M.open_reply_overlay(state, th)
			end
		elseif act == "jump_file" and type(ev.value) == "string" and state.detail ~= nil then
			local d = state.detail
			d.tab = "changes"
			if d.diff_snapshot.status == "ok" and d.diff_snapshot.data ~= nil then
				for _, f in d.diff_snapshot.data.files or {} do
					if f.new_path == ev.value or f.old_path == ev.value then
						d.selected_file_key = M.file_key(f)
						break
					end
				end
				return { handled = true }
			end
			d.pending_jump_path = ev.value
			return { handled = true, fetch_section = "diff_snapshot" }
		elseif (act == "copy_sha" or act == "Copy SHA") and id == M.IDS.COMMITS_TABLE and type(ev.item) == "string" then
			return { handled = true, copy = { text = ev.item, label = "Commit SHA copied" } }
		elseif act == "rerun_run" then
			if state.page_mode == "action_detail" and state.action_detail ~= nil then
				local ad = state.action_detail
				return {
					handled = true,
					mutate = {
						kind = "rerun_run",
						repo_path = ad.repo_path,
						run_id = ad.run_id,
					},
				}
			elseif state.detail ~= nil and state.detail.selected_run_id ~= nil then
				return {
					handled = true,
					mutate = {
						kind = "rerun_run",
						repo_path = state.detail.repo_path,
						run_id = state.detail.selected_run_id,
					},
				}
			end
		elseif (id == M.IDS.PR_JOBS_TABLE or id == M.IDS.ACTION_DETAIL_JOBS_TABLE) and type(ev.item) == "string" then
			local is_ad = (id == M.IDS.ACTION_DETAIL_JOBS_TABLE)
			local container = if is_ad then state.action_detail else state.detail
			local job = find_job_by_id(container, ev.item)
			if job == nil then
				return { handled = false }
			end
			local repo_path = container.repo_path
			if act == "view_log" or act == "View log" then
				return M.open_job_log_overlay(state, job, repo_path)
			elseif act == "rerun_job" or act == "Rerun job" then
				return {
					handled = true,
					mutate = { kind = "rerun_job", repo_path = repo_path, job_id = job.id },
				}
			end
		elseif id == M.IDS.ACTION_TABLE and type(ev.item) == "string" then
			local rid = tonumber(ev.item)
			local run = nil
			for _, r in state.repo_actions.items do
				if r.id == rid then
					run = r
					break
				end
			end
			if run == nil then
				return { handled = false }
			end
			if act == "Open Run" then
				state.repo_actions.selected_id = run.id
				return open_action_from_list(state, run)
			elseif act == "Rerun" then
				if run.legacy_task == true then
					return { handled = true, toast = { level = "info", text = "Rerun requires Forgejo >= 16.0." } }
				end
				return {
					handled = true,
					mutate = {
						kind = "rerun_run",
						repo_path = state.context.path,
						run_id = run.id,
					},
				}
			elseif act == "Cancel" then
				if run.legacy_task == true then
					return { handled = true, toast = { level = "info", text = "Cancel requires Forgejo >= 16.0." } }
				end
				return M.open_confirm_cancel_run(state, run)
			elseif act == "Copy URL" and type(run.html_url) == "string" and run.html_url ~= "" then
				return { handled = true, copy = { text = run.html_url, label = "Run URL copied" } }
			elseif act == "Open in Browser" and type(run.html_url) == "string" and run.html_url ~= "" then
				return { handled = true, open_browser = run.html_url }
			end
		elseif id == M.IDS.ISSUE_TABLE and type(ev.item) == "string" then
			local issue = nil
			for _, it in state.issues.items do
				if M.issue_key(it) == ev.item then
					issue = it
					break
				end
			end
			if issue == nil then
				return { handled = false }
			end
			if act == "Open Issue" then
				state.issues.selected_key = ev.item
				return open_issue_from_list(state, issue)
			elseif act == "Copy URL" and type(issue.html_url) == "string" and issue.html_url ~= "" then
				return { handled = true, copy = { text = issue.html_url, label = "Issue URL copied" } }
			elseif act == "Open in Browser" and type(issue.html_url) == "string" and issue.html_url ~= "" then
				return { handled = true, open_browser = issue.html_url }
			end
		elseif id == M.IDS.PR_TABLE and type(ev.item) == "string" then
			for _, pr in state.prs do
				if M.pr_key(pr) == ev.item then
					if act == "Open PR" then
						state.selected_pr_key = ev.item
						return open_pr_from_list(state, pr)
					elseif act == "Copy URL" and type(pr.html_url) == "string" and pr.html_url ~= "" then
						return { handled = true, copy = { text = pr.html_url, label = "PR URL copied" } }
					elseif act == "Open in Browser" and type(pr.html_url) == "string" and pr.html_url ~= "" then
						return { handled = true, open_browser = pr.html_url }
					end
					break
				end
			end
		end
	elseif etype == "select" then
		if id == M.IDS.SECTION_TABS and type(ev.item) == "string" then
			if ev.item == "prs" or ev.item == "actions" or ev.item == "issues" then
				if state.view_section == ev.item then
					return { handled = false }
				end
				state.view_section = ev.item
				state.focused_field = nil
				close_all_selects(state)
				return { handled = true, focus_node = false, fetch_active_list = true }
			end
		elseif id == M.IDS.STATE_TABS and type(ev.item) == "string" then
			state.state_filter = ev.item
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif id == M.IDS.SCOPE_TABS and type(ev.item) == "string" then
			state.scope_filter = ev.item
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif id == M.IDS.PR_TABLE and type(ev.item) == "string" then
			state.selected_pr_key = ev.item
			return { handled = true }
		elseif id == M.IDS.ACTION_STATUS_TABS and type(ev.item) == "string" then
			state.repo_actions.status_filter = ev.item
			state.repo_actions.page = 1
			return { handled = true, fetch_action_list = true }
		elseif id == M.IDS.ACTION_TABLE and type(ev.item) == "string" then
			state.repo_actions.selected_id = tonumber(ev.item)
			return { handled = true }
		elseif id == M.IDS.ACTION_DETAIL_CRUMB and type(ev.item) == "string" then
			if ev.item == "host" or ev.item == "project" then
				if ev.item == "project" and state.action_detail ~= nil then
					state.context = { kind = "project", path = state.action_detail.repo_path }
					state.page_mode = "list"
					state.view_section = "actions"
					state.action_detail = nil
					state.repo_actions.page = 1
					return { handled = true, fetch_action_list = true }
				end
				state.page_mode = "list"
				state.view_section = "actions"
				state.action_detail = nil
				return { handled = true }
			end
		elseif id == M.IDS.ACTION_DETAIL_JOBS_TABLE and type(ev.item) == "string" and state.action_detail ~= nil then
			state.action_detail.selected_job_id = tonumber(ev.item)
			return { handled = true }
		elseif id == M.IDS.ISSUE_STATE_TABS and type(ev.item) == "string" then
			state.issues.state_filter = ev.item
			state.issues.page = 1
			return { handled = true, fetch_issue_list = true }
		elseif id == M.IDS.ISSUE_SCOPE_TABS and type(ev.item) == "string" then
			state.issues.scope_filter = ev.item
			state.issues.page = 1
			return { handled = true, fetch_issue_list = true }
		elseif id == M.IDS.ISSUE_TABLE and type(ev.item) == "string" then
			state.issues.selected_key = ev.item
			return { handled = true }
		elseif id == M.IDS.ISSUE_CRUMB and type(ev.item) == "string" then
			if ev.item == "host" or ev.item == "project" then
				if ev.item == "project" and state.issue_detail ~= nil then
					state.context = { kind = "project", path = state.issue_detail.repo_path }
					state.page_mode = "list"
					state.view_section = "issues"
					state.issue_detail = nil
					state.issues.page = 1
					return { handled = true, fetch_issue_list = true }
				end
				state.page_mode = "list"
				state.view_section = "issues"
				state.issue_detail = nil
				return { handled = true }
			end
		elseif id == M.IDS.DETAIL_CRUMB and type(ev.item) == "string" then
			if ev.item == "host" or ev.item == "project" then
				if ev.item == "project" and state.detail ~= nil then
					state.context = { kind = "project", path = state.detail.repo_path }
					state.page_mode = "list"
					state.view_section = "prs"
					state.detail = nil
					state.page = 1
					return { handled = true, fetch_list = true }
				end
				state.page_mode = "list"
				state.view_section = "prs"
				state.detail = nil
				return { handled = true }
			end
		elseif id == M.IDS.DETAIL_TABS and type(ev.item) == "string" then
			return switch_detail_tab(state, ev.item)
		elseif id == M.IDS.DIFF_MODE_TABS and type(ev.item) == "string" then
			state.diff_mode = ev.item
			return { handled = true }
		elseif (id == M.IDS.DIFF_FILES_SPLIT or id == M.IDS.DIFF_FILES_STACK) and type(ev.item) == "string" then
			local d = state.detail
			if d ~= nil and d.diff_snapshot.status == "ok" and d.diff_snapshot.data ~= nil then
				local idx_s = string.match(ev.item, "%.f(%d+)$")
				local idx = tonumber(idx_s)
				local files = d.diff_snapshot.data.files or {}
				if idx ~= nil and files[idx] ~= nil then
					d.selected_file_key = M.file_key(files[idx])
					return { handled = true }
				end
			end
		elseif id == M.IDS.COMMITS_TABLE and type(ev.item) == "string" and state.detail ~= nil then
			state.detail.selected_commit_sha = ev.item
			return { handled = true }
		elseif id == M.IDS.PR_JOBS_TABLE and type(ev.item) == "string" and state.detail ~= nil then
			state.detail.selected_job_id = tonumber(ev.item)
			return { handled = true }
		end
	elseif etype == "activate" then
		if id == M.IDS.PR_TABLE and type(ev.item) == "string" then
			for _, pr in state.prs do
				if M.pr_key(pr) == ev.item then
					state.selected_pr_key = ev.item
					return open_pr_from_list(state, pr)
				end
			end
		elseif id == M.IDS.ACTION_TABLE and type(ev.item) == "string" then
			local rid = tonumber(ev.item)
			for _, r in state.repo_actions.items do
				if r.id == rid then
					state.repo_actions.selected_id = r.id
					return open_action_from_list(state, r)
				end
			end
		elseif id == M.IDS.ISSUE_TABLE and type(ev.item) == "string" then
			for _, it in state.issues.items do
				if M.issue_key(it) == ev.item then
					state.issues.selected_key = ev.item
					return open_issue_from_list(state, it)
				end
			end
		elseif id == M.IDS.PR_JOBS_TABLE and type(ev.item) == "string" and state.detail ~= nil then
			local job = find_job_by_id(state.detail, ev.item)
			if job ~= nil then
				state.detail.selected_job_id = job.id
				return M.open_job_log_overlay(state, job, state.detail.repo_path)
			end
		elseif id == M.IDS.ACTION_DETAIL_JOBS_TABLE and type(ev.item) == "string" and state.action_detail ~= nil then
			local job = find_job_by_id(state.action_detail, ev.item)
			if job ~= nil then
				state.action_detail.selected_job_id = job.id
				return M.open_job_log_overlay(state, job, state.action_detail.repo_path)
			end
		end
	elseif etype == "change" then
		if id == M.IDS.PR_PAGER and type(ev.value) == "number" then
			state.page = math.max(1, math.floor(ev.value))
			return { handled = true, fetch_list = true }
		elseif id == M.IDS.ACTION_PAGER and type(ev.value) == "number" then
			state.repo_actions.page = math.max(1, math.floor(ev.value))
			return { handled = true, fetch_action_list = true }
		elseif id == M.IDS.ACTION_EVENT_SELECT then
			state.repo_actions.event_select.value = tostring(ev.value)
			state.repo_actions.event_select.open = false
			state.repo_actions.page = 1
			return { handled = true, fetch_action_list = true }
		elseif id == M.IDS.ISSUE_PAGER and type(ev.value) == "number" then
			state.issues.page = math.max(1, math.floor(ev.value))
			return { handled = true, fetch_issue_list = true }
		elseif id == M.IDS.ISSUE_SYS_SWITCH and state.issue_detail ~= nil then
			state.issue_detail.show_system_notes = ev.value == true
			return { handled = true }
		elseif id == M.IDS.SYS_SWITCH and state.detail ~= nil then
			state.detail.show_system_notes = ev.value == true
			return { handled = true }
		elseif id == M.IDS.DIFF_WRAP_SW then
			state.diff_wrap = ev.value == true
			return { handled = true }
		elseif id == M.IDS.ALL_FILES_SW and state.detail ~= nil then
			state.detail.changes_all_files = ev.value == true
			return { handled = true }
		elseif id == M.IDS.CHANGES_SPLIT and state.detail ~= nil and type(ev.value) == "table" and #ev.value == 2 then
			state.detail.changes_split_sizes = { ev.value[1], ev.value[2] }
			return { handled = true }
		elseif id == M.IDS.ACTION_RUN_SELECT and state.detail ~= nil then
			local d = state.detail
			d.run_select.value = tostring(ev.value)
			d.run_select.open = false
			local rid = tonumber(ev.value)
			if rid ~= nil then
				d.selected_run_id = rid
				d.selected_job_id = nil
				return { handled = true, fetch_section = "jobs" }
			end
			return { handled = true }
		end
	elseif etype == "toggle" then
		if id == M.IDS.ACTION_EVENT_SELECT then
			state.repo_actions.event_select.open = ev.open == true
			state.repo_actions.event_select.active = state.repo_actions.event_select.value
			return { handled = true }
		elseif id == M.IDS.ACTION_RUN_SELECT and state.detail ~= nil then
			state.detail.run_select.open = ev.open == true
			state.detail.run_select.active = state.detail.run_select.value
			return { handled = true }
		end
	end

	return { handled = false }
end

return M
