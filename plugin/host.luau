--!strict
-- Host half entry for tern-forgejo-tui: block lifecycle, async request isolation, mutations, and timers.

local auth = require("./lib/auth")
local forgejo = require("./lib/forgejo")
local state_mod = require("./lib/state")
local url = require("./lib/url")
local view_actions = require("./lib/view_actions")
local view_detail = require("./lib/view_detail")
local view_issues = require("./lib/view_issues")
local view_list = require("./lib/view_list")
local view_overlays = require("./lib/view_overlays")

local BROWSER_BYPASS_SUFFIX = "#tern-forgejo-browser"
local SEARCH_DEBOUNCE_MS = 250
local HOSTS_CONFIG_HINT = if tern.runtime.os == "windows"
	then "%APPDATA%\\tern-forgejo-tui\\hosts.json"
	else "~/.config/tern-forgejo-tui/hosts.json"
local NO_HOST_MSG =
	"No configured Forgejo host found. Add a host to " .. HOSTS_CONFIG_HINT .. " or set TERN_FORGEJO_HOST and TERN_FORGEJO_TOKEN."

type RunningEntry = {
	state: any,
	cx: any,
	refresh_timer: any?,
	search_timer: any?,
}

local running: { [number]: RunningEntry } = {}

local function cancel_timer(t: any?)
	if t ~= nil then
		pcall(function()
			t:cancel()
		end)
	end
end

local function retire(pane_id: number)
	local entry = running[pane_id]
	if entry == nil then
		return
	end
	entry.state.stopped = true
	cancel_timer(entry.refresh_timer)
	cancel_timer(entry.search_timer)
	entry.refresh_timer = nil
	entry.search_timer = nil
	running[pane_id] = nil
end

local function is_pane_alive(pane_id: number): boolean
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then
		return true
	end
	for _, p in panes do
		if type(p) == "table" and p.pane == pane_id then
			return true
		end
	end
	return false
end

local function is_current(
	state: any,
	expected_host: string?,
	req_slot: string?,
	req_id: number?,
	section_name: string?,
	section_group: ("pr" | "action" | "issue")?
): boolean
	if state.stopped then
		return false
	end
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return false
	end
	if not is_pane_alive(state.pane) then
		retire(state.pane)
		return false
	end
	if expected_host ~= nil and state.host ~= expected_host then
		return false
	end
	if section_name ~= nil then
		if section_group == "action" then
			if state.action_detail == nil or state.action_section_req_ids[section_name] ~= req_id then
				return false
			end
		elseif section_group == "issue" then
			if state.issue_detail == nil or state.issue_section_req_ids[section_name] ~= req_id then
				return false
			end
		else
			if state.detail == nil or state.section_req_ids[section_name] ~= req_id then
				return false
			end
		end
	elseif req_slot ~= nil then
		if state[req_slot] ~= req_id then
			return false
		end
	end
	return true
end

local function load_kv_prefs(): { [string]: any }
	local ok, v = pcall(tern.kv.get, "prefs")
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

local function save_kv_prefs(state: any, save_default_host: boolean)
	local prefs = load_kv_prefs()
	if save_default_host and type(state.host) == "string" and state.host ~= "" then
		prefs.default_host = state.host
	end
	prefs.diff_mode = state.diff_mode
	prefs.diff_wrap = state.diff_wrap
	prefs.show_system_notes = state.show_system_notes_default
	prefs.refresh_secs = state.refresh_secs
	pcall(tern.kv.set, "prefs", prefs)
end

local function load_kv_recents(): { any }
	if auth.pin_repo() ~= nil then
		return {}
	end
	local ok, v = pcall(tern.kv.get, "recent_contexts")
	if ok and type(v) == "table" then
		local out = {}
		for i = 1, #v do
			if type(v[i]) == "table" and auth.get_profile(v[i].host) ~= nil then
				table.insert(out, v[i])
			end
		end
		return out
	end
	return {}
end

local function record_kv_recent(state: any, host: string?, kind: string, path: string?)
	if auth.pin_repo() ~= nil or type(host) ~= "string" or type(path) ~= "string" or path == "" then
		return
	end
	if kind ~= "project" and kind ~= "org" then
		return
	end
	-- Every refresh reports its repository again: only a move to another one is news.
	local key = host .. " " .. kind .. " " .. path
	if state.recorded_recent == key then
		return
	end
	state.recorded_recent = key
	local list = load_kv_recents()
	local out = { { host = host, kind = kind, path = path } }
	for _, item in list do
		if not (item.host == host and item.kind == kind and item.path == path) then
			table.insert(out, item)
			if #out >= 15 then
				break
			end
		end
	end
	state.kv_recents = out
	local first = list[1]
	if first == nil or first.host ~= host or first.kind ~= kind or first.path ~= path then
		pcall(tern.kv.set, "recent_contexts", tern.json.array(out))
	end
end

local function apply_focus(cx: any, target: string | false)
	if target == false then
		cx:frame({ { "focus", tern.json.null } })
	else
		cx:frame({ { "focus", target } })
	end
end

-- Forward declarations for mutual recursion across fetches and timers.
local fetch_active_list: (state: any, cx: any) -> ()
local fetch_list: (state: any, cx: any) -> ()
local fetch_detail: (state: any, cx: any) -> ()
local fetch_section: (state: any, cx: any, section: string, load: ("full" | "tick")?) -> ()
local fetch_waiting_sections: (state: any, cx: any, moved: boolean) -> ()
local fetch_repo_actions: (state: any, cx: any) -> ()
local fetch_action_section: (state: any, cx: any, section: string) -> ()
local fetch_action_detail: (state: any, cx: any) -> ()
local fetch_issues: (state: any, cx: any) -> ()
local fetch_issue_section: (state: any, cx: any, section: string) -> ()
local fetch_issue_detail: (state: any, cx: any) -> ()
local fetch_job_log: (state: any, cx: any, spec: { repo_path: string, job_id: number }) -> ()
local fetch_repo_meta: (state: any, cx: any, repo_path: string) -> ()
local fetch_workflows: (state: any, cx: any, repo_path: string) -> ()
local fetch_user: (state: any, cx: any) -> ()
local fetch_version: (state: any, cx: any) -> ()
local arm_refresh_timer: (state: any, cx: any) -> ()

arm_refresh_timer = function(state: any, cx: any)
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return
	end
	cancel_timer(entry.refresh_timer)
	entry.refresh_timer = nil
	if state.stopped or type(state.refresh_secs) ~= "number" or state.refresh_secs <= 0 then
		return
	end
	local ms = math.max(15000, math.floor(state.refresh_secs * 1000))
	entry.refresh_timer = tern.timer(ms, function()
		if not is_current(state, nil, nil, nil, nil, nil) then
			return
		end
		if state.overlay == nil and state.focused_field == nil and state.mutating == nil then
			if state.page_mode == "pr_detail" and state.detail ~= nil then
				if state.detail.pr.status ~= "loading" then
					fetch_section(state, cx, "pr", "tick")
				end
			elseif state.page_mode == "action_detail" and state.action_detail ~= nil then
				if state.action_detail.run.status ~= "loading" then
					fetch_action_detail(state, cx)
				end
			elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
				if state.issue_detail.issue.status ~= "loading" then
					fetch_issue_detail(state, cx)
				end
			elseif state.host ~= nil then
				if state.view_section == "actions" then
					if not state.repo_actions.loading and state.context.kind == "project" then
						fetch_repo_actions(state, cx)
					end
				elseif state.view_section == "issues" then
					if not state.issues.loading then
						fetch_issues(state, cx)
					end
				elseif not state.list_loading then
					fetch_list(state, cx)
				end
			end
		end
		arm_refresh_timer(state, cx)
	end)
end

fetch_version = function(state: any, cx: any)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.version_req_id = req_id
	forgejo.get_version(host, function(ver, _err)
		if not is_current(state, host, "version_req_id", req_id, nil, nil) then
			return
		end
		if ver ~= nil then
			state.server_version = ver
			cx:render()
		end
	end)
end

fetch_user = function(state: any, cx: any)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.user_req_id = req_id
	forgejo.get_current_user(host, function(user_data, _err)
		if not is_current(state, host, "user_req_id", req_id, nil, nil) then
			return
		end
		if type(user_data) == "table" and type(user_data.username) == "string" and user_data.username ~= "" then
			state.user = {
				id = user_data.id,
				username = user_data.username,
				name = tostring(user_data.name or user_data.username),
			}
			state.auth_source = auth.cached_source(host)
			if state.pending_user_pr_fetch then
				state.pending_user_pr_fetch = false
				fetch_list(state, cx)
			elseif state.pending_user_issue_fetch then
				state.pending_user_issue_fetch = false
				fetch_issues(state, cx)
			else
				cx:render()
			end
		else
			if state.pending_user_pr_fetch then
				state.pending_user_pr_fetch = false
				state.list_loading = false
				state.list_error = "Could not load current user for user-scoped filter."
			end
			if state.pending_user_issue_fetch then
				state.pending_user_issue_fetch = false
				state.issues.loading = false
				state.issues.error = "Could not load current user for user-scoped filter."
			end
			cx:render()
		end
	end)
end

fetch_repo_meta = function(state: any, cx: any, repo_path: string)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local key = string.lower(repo_path)
	if state.repo_meta[key] ~= nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.repo_meta_req_id = req_id
	forgejo.get_repo(host, repo_path, function(repo, _err)
		if not is_current(state, host, nil, nil, nil, nil) then
			return
		end
		if type(repo) == "table" then
			state.repo_meta[key] = repo
			local ov = state.overlay
			if ov ~= nil and type(ov.repo_path) == "string" and string.lower(ov.repo_path) == key then
				if ov.kind == "merge" then
					local opts, def_style = state_mod.allowed_merge_strategies(repo)
					ov.strategy_options = opts
					local cur_ok = false
					for _, o in opts do
						if o.value == ov.strategy_select.value then
							cur_ok = true
							break
						end
					end
					if not cur_ok then
						ov.strategy_select.value = def_style
					end
				elseif ov.kind == "dispatch_workflow" then
					if
						type(repo.default_branch) == "string"
						and repo.default_branch ~= ""
						and ov.ref_field.text == "main"
					then
						ov.ref_field = state_mod.new_field(repo.default_branch)
					end
				end
			end
			cx:render()
		end
	end)
end

fetch_workflows = function(state: any, cx: any, repo_path: string)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.workflow_req_id = req_id
	forgejo.list_workflow_files(host, repo_path, function(files, err)
		if not is_current(state, host, "workflow_req_id", req_id, nil, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "dispatch_workflow" or ov.repo_path ~= repo_path then
			return
		end
		ov.workflows_loading = false
		if err ~= nil or files == nil then
			ov.workflows_error = err
		else
			ov.workflows = files
			if #files > 0 then
				if ov.workflow_select.value == nil then
					ov.workflow_select.value = files[1]
					ov.workflow_select.active = files[1]
				end
				if ov.workflow_field.text == "" then
					ov.workflow_field = state_mod.new_field(files[1])
				end
			end
		end
		cx:render()
	end)
end

fetch_list = function(state: any, cx: any)
	local host = state.host
	if host == nil then
		state.list_loading = false
		state.list_error = NO_HOST_MSG
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		state.list_loading = false
		state.list_error = perr
		cx:render()
		return
	end

	-- Repo-scoped poster/created_by/assigned_by queries require knowing the authenticated login.
	if
		state.context.kind == "project"
		and (state.scope_filter == "created_by_me" or state.scope_filter == "assigned_to_me")
		and (state.user == nil or state.user.username == nil)
	then
		state.list_loading = true
		state.list_error = nil
		state.pending_user_pr_fetch = true
		fetch_user(state, cx)
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.list_req_id = req_id
	state.list_loading = true
	state.list_error = nil
	cx:render()

	forgejo.list_prs(
		profile.host,
		state.context,
		{
			state = state.state_filter,
			scope = state.scope_filter,
			username = if state.user ~= nil then state.user.username else nil,
			search = state.search_submitted,
			order_by = state.sort.col,
			sort = state.sort.dir,
			page = state.page,
			limit = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "list_req_id", req_id, nil, nil) then
				return
			end
			state.list_loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				state.list_error = err or "Failed to load pull requests."
				cx:render()
				return
			end
			state.list_error = nil
			state.prs = res.items or {}
			state.page = res.page or state.page
			state.next_page = res.next_page
			state.prev_page = res.prev_page
			state.total = res.total
			state.total_pages = res.total_pages

			local found = false
			if state.selected_pr_key ~= nil then
				for _, pr in state.prs do
					if state_mod.pr_key(pr) == state.selected_pr_key then
						found = true
						break
					end
				end
			end
			if not found then
				state.selected_pr_key = if #state.prs > 0 then state_mod.pr_key(state.prs[1]) else nil
			end

			if state.context.kind == "project" and type(state.context.path) == "string" then
				record_kv_recent(state, profile.host, "project", state.context.path)
			elseif state.context.kind == "org" and type(state.context.path) == "string" then
				record_kv_recent(state, profile.host, "org", state.context.path)
			end
			cx:render()
		end
	)
end

local FULL_RELOAD_TICKS = 5

-- The section each tab of a pull request reads, all about its head commit.
local TAB_SECTIONS = { changes = "diff_snapshot", commits = "commits", actions = "runs" }

fetch_section = function(state: any, cx: any, section: string, load: ("full" | "tick")?)
	local d = state.detail
	if d == nil then
		return
	end
	local profile, perr = auth.get_profile(d.host)
	if profile == nil then
		if d[section] ~= nil then
			d[section].status = "error"
			d[section].error = perr
		end
		cx:render()
		return
	end

	if d.pr.refreshing and (section == "diff_snapshot" or section == "commits" or section == "runs") then
		if d[section].data == nil then
			d[section].status = "loading"
		end
		d[section].waiting_for_pr = true
		cx:render()
		return
	end

	local repo_path = d.repo_path
	local num = d.number
	local req_id = state_mod.next_req_id(state)
	state.section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "pr" then
		begin_load(d.pr)
		forgejo.get_pr(profile.host, repo_path, num, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "pr", "pr") then
				return
			end
			d.pr.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			local previous = d.pr.data
			if err ~= nil or type(data) ~= "table" then
				if d.pr.data == nil then
					d.pr.status = "error"
					d.pr.error = err or "Failed to load pull request."
				else
					fetch_waiting_sections(state, cx, false)
				end
				cx:render()
				return
			end
			d.pr.status = "ok"
			d.pr.data = data
			d.pr.error = nil
			record_kv_recent(state, profile.host, "project", repo_path)
			fetch_repo_meta(state, cx, repo_path)
			if type(data.head_sha) == "string" and data.head_sha ~= "" then
				fetch_section(state, cx, "commit_status")
			end
			local moved = previous ~= nil
				and (previous.head_sha ~= data.head_sha or previous.base_sha ~= data.base_sha)
			-- New comments, reviews and events move updated_at, though only to the second. Edited comments and
			-- resolved threads move nothing, hence a full reload every few ticks.
			local stamp = table.concat({
				tostring(data.updated_at),
				tostring(data.head_sha),
				tostring(data.comments),
				tostring(data.review_comments),
			}, " ")
			if load == "tick" then
				d.ticks += 1
				if d.ticks % FULL_RELOAD_TICKS == 0 then
					d.loaded_stamp = nil
				end
				-- Runs progress without touching the pull request.
				if d.tab == "actions" or (d.reload_needed and TAB_SECTIONS[d.tab] ~= nil) then
					d[TAB_SECTIONS[d.tab]].waiting_for_pr = true
				end
				if d.reload_needed or stamp ~= d.loaded_stamp then
					d.reload_needed = false
					fetch_section(state, cx, "reviews")
					fetch_section(state, cx, "timeline")
				end
			end
			if load ~= nil then
				d.loaded_stamp = stamp
			end
			fetch_waiting_sections(state, cx, moved)
			cx:render()
		end)
	elseif section == "reviews" then
		begin_load(d.reviews)
		forgejo.get_pr_reviews(profile.host, repo_path, num, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "reviews", "pr") then
				return
			end
			d.reviews.refreshing = false
			if err ~= nil or data.failed then
				d.reload_needed = true
			end
			if err ~= nil then
				if d.reviews.data == nil then
					d.reviews.status = "error"
					d.reviews.error = err
				end
			else
				d.reviews.status = "ok"
				d.reviews.data = data
			end
			cx:render()
		end)
	elseif section == "timeline" then
		begin_load(d.timeline)
		forgejo.get_pr_timeline(profile.host, repo_path, num, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "timeline", "pr") then
				return
			end
			d.timeline.refreshing = false
			if err ~= nil or data.failed then
				d.reload_needed = true
			end
			if err ~= nil then
				if d.timeline.data == nil then
					d.timeline.status = "error"
					d.timeline.error = err
				end
			else
				d.timeline.status = "ok"
				d.timeline.data = data
			end
			cx:render()
		end)
	elseif section == "commit_status" then
		local head_sha = if d.pr.status == "ok" and d.pr.data ~= nil then d.pr.data.head_sha else nil
		if type(head_sha) ~= "string" or head_sha == "" then
			return
		end
		begin_load(d.commit_status)
		forgejo.get_commit_status(profile.host, repo_path, head_sha, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "commit_status", "pr") then
				return
			end
			d.commit_status.refreshing = false
			if err ~= nil then
				if d.commit_status.data == nil then
					d.commit_status.status = "error"
					d.commit_status.error = err
				end
			else
				d.commit_status.status = "ok"
				d.commit_status.data = data
			end
			cx:render()
		end)
	elseif section == "diff_snapshot" then
		local head_sha = if d.pr.data ~= nil then d.pr.data.head_sha else nil
		local base_sha = if d.pr.data ~= nil then d.pr.data.base_sha else nil
		local loaded = d.diff_snapshot.data
		if
			loaded ~= nil
			and loaded.can_inline_comment
			and not loaded.truncated
			and loaded.head_sha == head_sha
			and loaded.base_sha == base_sha
		then
			return
		end
		begin_load(d.diff_snapshot)
		forgejo.get_pr_diff_snapshot(profile.host, repo_path, num, head_sha, base_sha, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "diff_snapshot", "pr") then
				return
			end
			d.diff_snapshot.refreshing = false
			if err ~= nil or data == nil then
				d.reload_needed = true
				if d.diff_snapshot.data == nil then
					d.diff_snapshot.status = "error"
					d.diff_snapshot.error = err or "Failed to load diff."
				end
			else
				d.diff_snapshot.status = "ok"
				d.diff_snapshot.data = data
				if type(d.pending_jump_path) == "string" then
					for _, f in data.files or {} do
						if f.new_path == d.pending_jump_path or f.old_path == d.pending_jump_path then
							d.selected_file_key = state_mod.file_key(f)
							break
						end
					end
					d.pending_jump_path = nil
				end
			end
			cx:render()
		end)
	elseif section == "commits" then
		begin_load(d.commits)
		forgejo.get_pr_commits(profile.host, repo_path, num, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "commits", "pr") then
				return
			end
			d.commits.refreshing = false
			if err ~= nil or data.failed then
				d.reload_needed = true
			end
			if err ~= nil then
				if d.commits.data == nil then
					d.commits.status = "error"
					d.commits.error = err
				end
			else
				d.commits.status = "ok"
				d.commits.data = data
			end
			cx:render()
		end)
	elseif section == "runs" then
		local head_sha = if d.pr.data ~= nil then d.pr.data.head_sha else nil
		begin_load(d.runs)
		forgejo.list_actions_runs(profile.host, repo_path, { head_sha = head_sha, page = 1, limit = 25 }, function(res, err)
			if not is_current(state, profile.host, nil, req_id, "runs", "pr") then
				return
			end
			d.runs.refreshing = false
			if err ~= nil or res == nil then
				if d.runs.data == nil then
					d.runs.status = "error"
					d.runs.error = err or "Failed to load Actions runs."
				end
				cx:render()
				return
			end
			d.runs.status = "ok"
			d.runs.data = res
			local items = res.items or {}
			if res.legacy_tasks ~= true and #items > 0 then
				local chosen = nil
				if d.selected_run_id ~= nil then
					for _, r in items do
						if r.id == d.selected_run_id then
							chosen = r
							break
						end
					end
				end
				if chosen == nil then
					chosen = items[1]
				end
				d.selected_run_id = chosen.id
				d.run_select.value = tostring(chosen.id)
				fetch_section(state, cx, "jobs")
			else
				d.selected_run_id = nil
				d.jobs.status = "ok"
				d.jobs.data = { items = {} }
			end
			cx:render()
		end)
	elseif section == "jobs" then
		if d.selected_run_id == nil then
			d.jobs.status = "ok"
			d.jobs.data = { items = {} }
			cx:render()
			return
		end
		d.jobs.status = "loading"
		d.jobs.error = nil
		forgejo.get_action_run_jobs(profile.host, repo_path, d.selected_run_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "jobs", "pr") then
				return
			end
			if err ~= nil or data == nil then
				d.jobs.status = "error"
				d.jobs.error = err
			else
				local list = data.items
				d.jobs.status = "ok"
				d.jobs.data = data
				local found = false
				if d.selected_job_id ~= nil then
					for _, j in list do
						if j.id == d.selected_job_id then
							found = true
							break
						end
					end
				end
				if not found then
					d.selected_job_id = if #list > 0 then list[1].id else nil
				end
			end
			cx:render()
		end)
	end
end

-- Runs once the pull request is known. After a push (`moved`) the open tab reloads and the others are emptied,
-- to load again when opened.
fetch_waiting_sections = function(state: any, cx: any, moved: boolean)
	local d = state.detail
	for tab, section in TAB_SECTIONS do
		if d[section].waiting_for_pr or (moved and d.tab == tab) then
			d[section].waiting_for_pr = false
			fetch_section(state, cx, section)
		elseif moved then
			d[section] = state_mod.new_section()
			state.section_req_ids[section] = state_mod.next_req_id(state)
		end
	end
end

fetch_detail = function(state: any, cx: any)
	local d = state.detail
	if d == nil then
		return
	end
	local profile, perr = auth.get_profile(d.host)
	if profile == nil then
		d.pr.status = "error"
		d.pr.error = perr
		cx:render()
		return
	end
	state.detail_req_id = state_mod.next_req_id(state)
	d.reload_needed = false
	fetch_section(state, cx, "pr", "full")
	fetch_section(state, cx, "reviews")
	fetch_section(state, cx, "timeline")
	if TAB_SECTIONS[d.tab] ~= nil then
		fetch_section(state, cx, TAB_SECTIONS[d.tab])
	end
	cx:render()
end

fetch_repo_actions = function(state: any, cx: any)
	local ra = state.repo_actions
	if state.context.kind ~= "project" then
		ra.loading = false
		ra.error = nil
		cx:render()
		return
	end
	local host = state.host
	if host == nil then
		ra.loading = false
		ra.error = NO_HOST_MSG
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		ra.loading = false
		ra.error = perr
		cx:render()
		return
	end
	local repo_path = state.context.path
	if type(repo_path) ~= "string" or repo_path == "" then
		ra.loading = false
		ra.error = "Repository path is required."
		cx:render()
		return
	end

	fetch_repo_meta(state, cx, repo_path)

	local req_id = state_mod.next_req_id(state)
	state.action_list_req_id = req_id
	ra.loading = true
	ra.error = nil
	cx:render()

	forgejo.list_actions_runs(
		profile.host,
		repo_path,
		{
			status = ra.status_filter,
			event = ra.event_select.value,
			ref = ra.ref_submitted,
			page = ra.page,
			limit = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "action_list_req_id", req_id, nil, nil) then
				return
			end
			ra.loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				ra.error = err or "Failed to load Actions runs."
				cx:render()
				return
			end
			ra.error = nil
			ra.items = res.items or {}
			ra.page = res.page or ra.page
			ra.next_page = res.next_page
			ra.prev_page = res.prev_page
			ra.total = res.total
			ra.total_pages = res.total_pages
			ra.legacy_tasks = res.legacy_tasks == true

			local found = false
			if ra.selected_id ~= nil then
				for _, r in ra.items do
					if r.id == ra.selected_id then
						found = true
						break
					end
				end
			end
			if not found then
				ra.selected_id = if #ra.items > 0 then ra.items[1].id else nil
			end
			record_kv_recent(state, profile.host, "project", repo_path)
			cx:render()
		end
	)
end

fetch_action_section = function(state: any, cx: any, section: string)
	local ad = state.action_detail
	if ad == nil then
		return
	end
	local profile, perr = auth.get_profile(ad.host)
	if profile == nil then
		if ad[section] ~= nil then
			ad[section].status = "error"
			ad[section].error = perr
		end
		cx:render()
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.action_section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "run" then
		begin_load(ad.run)
		forgejo.get_action_run(profile.host, ad.repo_path, ad.run_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "run", "action") then
				return
			end
			ad.run.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if ad.run.data == nil then
					ad.run.status = "error"
					ad.run.error = err or "Failed to load Action run."
				end
				cx:render()
				return
			end
			ad.run.status = "ok"
			ad.run.data = data
			ad.run.error = nil
			record_kv_recent(state, profile.host, "project", ad.repo_path)
			cx:render()
		end)
	elseif section == "jobs" then
		begin_load(ad.jobs)
		forgejo.get_action_run_jobs(profile.host, ad.repo_path, ad.run_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "jobs", "action") then
				return
			end
			ad.jobs.refreshing = false
			if err ~= nil or data == nil then
				if ad.jobs.data == nil then
					ad.jobs.status = "error"
					ad.jobs.error = err or "Failed to load jobs."
				end
				cx:render()
				return
			end
			ad.jobs.status = "ok"
			local items = data.items
			ad.jobs.data = data

			local auto_open_job = nil
			if ad.pending_job_index ~= nil then
				local target = ad.pending_job_index
				ad.pending_job_index = nil
				for _, j in items do
					if j.id == target or j.index == target then
						ad.selected_job_id = j.id
						auto_open_job = j
						break
					end
				end
			end

			local found = false
			if ad.selected_job_id ~= nil then
				for _, j in items do
					if j.id == ad.selected_job_id then
						found = true
						break
					end
				end
			end
			if not found then
				ad.selected_job_id = if #items > 0 then items[1].id else nil
			end

			if auto_open_job ~= nil then
				local intent = state_mod.open_job_log_overlay(state, auto_open_job, ad.repo_path)
				if intent.fetch_job_log ~= nil then
					fetch_job_log(state, cx, intent.fetch_job_log)
				end
			end
			cx:render()
		end)
	end
end

fetch_action_detail = function(state: any, cx: any)
	local ad = state.action_detail
	if ad == nil then
		return
	end
	local profile, perr = auth.get_profile(ad.host)
	if profile == nil then
		ad.run.status = "error"
		ad.run.error = perr
		cx:render()
		return
	end
	state.action_detail_req_id = state_mod.next_req_id(state)
	fetch_action_section(state, cx, "run")
	fetch_action_section(state, cx, "jobs")
	cx:render()
end

fetch_issues = function(state: any, cx: any)
	local iss = state.issues
	local host = state.host
	if host == nil then
		iss.loading = false
		iss.error = NO_HOST_MSG
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		iss.loading = false
		iss.error = perr
		cx:render()
		return
	end

	if
		state.context.kind == "project"
		and (iss.scope_filter == "created_by_me" or iss.scope_filter == "assigned_to_me")
		and (state.user == nil or state.user.username == nil)
	then
		iss.loading = true
		iss.error = nil
		state.pending_user_issue_fetch = true
		fetch_user(state, cx)
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.issue_list_req_id = req_id
	iss.loading = true
	iss.error = nil
	cx:render()

	forgejo.list_issues(
		profile.host,
		state.context,
		{
			state = iss.state_filter,
			scope = iss.scope_filter,
			username = if state.user ~= nil then state.user.username else nil,
			search = iss.search_submitted,
			order_by = iss.sort.col,
			sort = iss.sort.dir,
			page = iss.page,
			limit = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "issue_list_req_id", req_id, nil, nil) then
				return
			end
			iss.loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				iss.error = err or "Failed to load issues."
				cx:render()
				return
			end
			iss.error = nil
			iss.items = res.items or {}
			iss.page = res.page or iss.page
			iss.next_page = res.next_page
			iss.prev_page = res.prev_page
			iss.total = res.total
			iss.total_pages = res.total_pages

			local found = false
			if iss.selected_key ~= nil then
				for _, it in iss.items do
					if state_mod.issue_key(it) == iss.selected_key then
						found = true
						break
					end
				end
			end
			if not found then
				iss.selected_key = if #iss.items > 0 then state_mod.issue_key(iss.items[1]) else nil
			end
			if state.context.kind == "project" and type(state.context.path) == "string" then
				record_kv_recent(state, profile.host, "project", state.context.path)
			elseif state.context.kind == "org" and type(state.context.path) == "string" then
				record_kv_recent(state, profile.host, "org", state.context.path)
			end
			cx:render()
		end
	)
end

fetch_issue_section = function(state: any, cx: any, section: string)
	local idet = state.issue_detail
	if idet == nil then
		return
	end
	local profile, perr = auth.get_profile(idet.host)
	if profile == nil then
		if idet[section] ~= nil then
			idet[section].status = "error"
			idet[section].error = perr
		end
		cx:render()
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.issue_section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "issue" then
		begin_load(idet.issue)
		forgejo.get_issue(profile.host, idet.repo_path, idet.number, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "issue", "issue") then
				return
			end
			idet.issue.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if idet.issue.data == nil then
					idet.issue.status = "error"
					idet.issue.error = err or "Failed to load issue."
				end
				cx:render()
				return
			end
			idet.issue.status = "ok"
			idet.issue.data = data
			idet.issue.error = nil
			record_kv_recent(state, profile.host, "project", idet.repo_path)
			cx:render()
		end)
	elseif section == "timeline" then
		begin_load(idet.timeline)
		forgejo.get_issue_timeline(profile.host, idet.repo_path, idet.number, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "timeline", "issue") then
				return
			end
			idet.timeline.refreshing = false
			if err ~= nil then
				if idet.timeline.data == nil then
					idet.timeline.status = "error"
					idet.timeline.error = err
				end
			else
				idet.timeline.status = "ok"
				idet.timeline.data = data
			end
			cx:render()
		end)
	end
end

fetch_issue_detail = function(state: any, cx: any)
	local idet = state.issue_detail
	if idet == nil then
		return
	end
	local profile, perr = auth.get_profile(idet.host)
	if profile == nil then
		idet.issue.status = "error"
		idet.issue.error = perr
		cx:render()
		return
	end
	state.issue_detail_req_id = state_mod.next_req_id(state)
	fetch_issue_section(state, cx, "issue")
	fetch_issue_section(state, cx, "timeline")
	cx:render()
end

fetch_active_list = function(state: any, cx: any)
	if state.view_section == "actions" then
		fetch_repo_actions(state, cx)
	elseif state.view_section == "issues" then
		fetch_issues(state, cx)
	else
		fetch_list(state, cx)
	end
end

fetch_job_log = function(state: any, cx: any, spec: { repo_path: string, job_id: number })
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.log_req_id = req_id
	forgejo.get_action_job_log(host, spec.repo_path, spec.job_id, function(res, err)
		if not is_current(state, host, "log_req_id", req_id, nil, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "job_log" or ov.job_id ~= spec.job_id then
			return
		end
		ov.loading = false
		if err ~= nil or res == nil then
			ov.error = err or "Failed to stream job log."
		else
			ov.error = nil
			ov.text = res.text or ""
			ov.truncated = res.truncated == true
			ov.total_bytes = res.total_bytes or 0
			ov.not_found = res.not_found == true
		end
		cx:render()
	end)
end

local function schedule_switcher_search(state: any, cx: any, query: string)
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return
	end
	cancel_timer(entry.search_timer)
	entry.search_timer = nil

	local host = state.host
	if host == nil or auth.get_profile(host) == nil or auth.pin_repo() ~= nil then
		return
	end

	entry.search_timer = tern.timer(SEARCH_DEBOUNCE_MS, function()
		if not is_current(state, host, nil, nil, nil, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "switcher" then
			return
		end
		local req_id = state_mod.next_req_id(state)
		state.switcher_req_id = req_id
		ov.searching = true
		ov.error = nil
		cx:render()

		local done_count = 0
		local function mark_done()
			done_count += 1
			if done_count >= 2 then
				if
					is_current(state, host, "switcher_req_id", req_id, nil, nil)
					and state.overlay ~= nil
					and state.overlay.kind == "switcher"
				then
					state.overlay.searching = false
					cx:render()
				end
			end
		end

		forgejo.search_repos(host, query, function(repos, err)
			if not is_current(state, host, "switcher_req_id", req_id, nil, nil) then
				return
			end
			if state.overlay ~= nil and state.overlay.kind == "switcher" then
				if err ~= nil then
					state.overlay.error = err
				elseif type(repos) == "table" then
					state.overlay.remote_repos = repos
				end
				cx:render()
			end
			mark_done()
		end)

		forgejo.search_orgs(host, query, function(orgs, _err)
			if not is_current(state, host, "switcher_req_id", req_id, nil, nil) then
				return
			end
			if state.overlay ~= nil and state.overlay.kind == "switcher" then
				if type(orgs) == "table" then
					state.overlay.remote_orgs = orgs
				end
				cx:render()
			end
			mark_done()
		end)
	end)
end

local function execute_mutation(state: any, cx: any, m: { [string]: any })
	if state.mutating ~= nil or state.host == nil then
		return
	end
	local host = state.host
	if auth.get_profile(host) == nil then
		cx:toast("error", "Host not configured", host)
		return
	end

	local expected_detail_req = state.detail_req_id
	local expected_action_detail_req = state.action_detail_req_id
	local expected_issue_detail_req = state.issue_detail_req_id
	local target_key = tostring(m.job_id or m.run_id or m.number or "")
	state.mutating = { kind = m.kind, target_key = target_key }
	cx:render()

	local function clear_mutating(): boolean
		if not is_current(state, host, nil, nil, nil, nil) then
			return false
		end
		state.mutating = nil
		return true
	end

	local function still_same_pr(): boolean
		return state.page_mode == "pr_detail"
			and state.detail ~= nil
			and state.detail_req_id == expected_detail_req
	end

	local function still_same_action(): boolean
		return state.page_mode == "action_detail"
			and state.action_detail ~= nil
			and state.action_detail_req_id == expected_action_detail_req
	end

	local function still_same_issue(): boolean
		return state.page_mode == "issue_detail"
			and state.issue_detail ~= nil
			and state.issue_detail_req_id == expected_issue_detail_req
	end

	if m.kind == "comment" then
		forgejo.create_issue_comment(host, m.repo_path, m.number, m.body, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to post comment", err)
				cx:render()
				return
			end
			if state.detail ~= nil then
				state.detail.drafts["comment"] = nil
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", "Comment posted")
			if still_same_pr() then
				fetch_section(state, cx, "timeline")
				fetch_section(state, cx, "pr")
			end
			cx:render()
		end)
	elseif m.kind == "issue_comment" then
		forgejo.create_issue_comment(host, m.repo_path, m.number, m.body, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to post comment", err)
				cx:render()
				return
			end
			if state.issue_detail ~= nil then
				state.issue_detail.drafts["comment"] = nil
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", "Comment posted")
			if still_same_issue() then
				fetch_issue_section(state, cx, "timeline")
				fetch_issue_section(state, cx, "issue")
			end
			cx:render()
		end)
	elseif m.kind == "reply_inline" or m.kind == "inline_comment" then
		local payload: { [string]: any } = {
			event = "COMMENT",
			body = "",
			commit_id = m.commit_id or "",
			comments = tern.json.array({
				{
					path = m.path,
					new_position = m.new_position or 0,
					old_position = m.old_position or 0,
					body = m.body,
				},
			}),
		}
		forgejo.create_pr_review(host, m.repo_path, m.number, payload, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to post inline comment", err)
				cx:render()
				return
			end
			if state.overlay ~= nil and state.overlay.draft_key ~= nil and state.detail ~= nil then
				state.detail.drafts[state.overlay.draft_key] = nil
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", if m.kind == "reply_inline" then "Reply posted" else "Inline comment posted")
			if still_same_pr() then
				fetch_section(state, cx, "reviews")
			end
			cx:render()
		end)
	elseif m.kind == "approve" then
		forgejo.create_pr_review(host, m.repo_path, m.number, {
			event = "APPROVED",
			body = "",
			commit_id = m.commit_id or "",
		}, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to approve PR", err)
				cx:render()
				return
			end
			cx:toast("success", "Approved #" .. tostring(m.number))
			if still_same_pr() then
				fetch_section(state, cx, "reviews")
				fetch_section(state, cx, "timeline")
			end
			cx:render()
		end)
	elseif m.kind == "dismiss_review" then
		forgejo.dismiss_pr_review(host, m.repo_path, m.number, m.review_id, m.message or "Approval dismissed", function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to dismiss approval", err)
				cx:render()
				return
			end
			cx:toast("info", "Approval dismissed")
			if still_same_pr() then
				fetch_section(state, cx, "reviews")
				fetch_section(state, cx, "timeline")
			end
			cx:render()
		end)
	elseif m.kind == "submit_review" then
		forgejo.create_pr_review(host, m.repo_path, m.number, {
			event = m.event,
			body = m.body or "",
			commit_id = m.commit_id or "",
		}, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to submit review", err)
				cx:render()
				return
			end
			if state.detail ~= nil then
				state.detail.drafts["review"] = nil
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", "Review submitted (" .. tostring(m.event) .. ")")
			if still_same_pr() then
				fetch_section(state, cx, "reviews")
				fetch_section(state, cx, "timeline")
			end
			cx:render()
		end)
	elseif m.kind == "toggle_draft" then
		forgejo.update_pr(host, m.repo_path, m.number, { title = m.title }, function(updated, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to update WIP status", err)
				cx:render()
				return
			end
			cx:toast("success", if m.was_draft then "Marked Ready" else "Marked WIP")
			if still_same_pr() then
				if type(updated) == "table" then
					state.detail.pr.data = updated
				end
				fetch_section(state, cx, "pr")
				fetch_section(state, cx, "timeline")
			end
			cx:render()
		end)
	elseif m.kind == "close_pr" or m.kind == "reopen_pr" then
		local next_state = if m.kind == "close_pr" then "closed" else "open"
		forgejo.update_pr(host, m.repo_path, m.number, { state = next_state }, function(updated, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to update PR state", err)
				cx:render()
				return
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", if next_state == "closed" then ("Closed #" .. tostring(m.number)) else ("Reopened #" .. tostring(m.number)))
			if still_same_pr() then
				if type(updated) == "table" then
					state.detail.pr.data = updated
				end
				fetch_section(state, cx, "pr")
				fetch_section(state, cx, "timeline")
			end
			cx:render()
		end)
	elseif m.kind == "merge" then
		local payload: { [string]: any } = {
			Do = m.strategy or "merge",
			head_commit_id = m.head_commit_id or "",
			delete_branch_after_merge = m.delete_branch_after_merge == true,
			merge_when_checks_succeed = m.merge_when_checks_succeed == true,
		}
		forgejo.merge_pr(host, m.repo_path, m.number, payload, function(_data, err, status)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				if (status == 409 or status == 405) and state.overlay ~= nil and state.overlay.kind == "merge" then
					state.overlay.conflict_error = err
				end
				cx:toast("error", "Merge failed", err)
				cx:render()
				return
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast(
				"success",
				if m.merge_when_checks_succeed
					then ("Auto-merge scheduled for #" .. tostring(m.number))
					else ("Merged #" .. tostring(m.number))
			)
			if still_same_pr() then
				fetch_section(state, cx, "pr")
				fetch_section(state, cx, "timeline")
			end
			cx:render()
		end)
	elseif m.kind == "rerun_run" then
		forgejo.rerun_action_run(host, m.repo_path, m.run_id, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to rerun workflow", err)
				cx:render()
				return
			end
			cx:toast("success", "Rerun triggered for #" .. tostring(m.run_id))
			if still_same_pr() then
				fetch_section(state, cx, "runs")
			elseif still_same_action() then
				fetch_action_detail(state, cx)
			elseif state.page_mode == "list" and state.view_section == "actions" then
				fetch_repo_actions(state, cx)
			end
			cx:render()
		end)
	elseif m.kind == "cancel_run" then
		forgejo.cancel_action_run(host, m.repo_path, m.run_id, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to cancel run", err)
				cx:render()
				return
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("info", "Cancelled run #" .. tostring(m.run_id))
			if still_same_action() then
				fetch_action_detail(state, cx)
			elseif state.page_mode == "list" and state.view_section == "actions" then
				fetch_repo_actions(state, cx)
			end
			cx:render()
		end)
	elseif m.kind == "rerun_job" then
		forgejo.rerun_action_job(host, m.repo_path, m.job_id, function(_data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to rerun job", err)
				cx:render()
				return
			end
			cx:toast("success", "Rerun triggered for job #" .. tostring(m.job_id))
			if still_same_pr() then
				fetch_section(state, cx, "jobs")
			elseif still_same_action() then
				fetch_action_section(state, cx, "jobs")
			end
			if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
				state.overlay.loading = true
				fetch_job_log(state, cx, { repo_path = m.repo_path, job_id = m.job_id })
			end
			cx:render()
		end)
	elseif m.kind == "dispatch_workflow" then
		forgejo.dispatch_workflow(host, m.repo_path, m.workflow, m.ref, m.inputs, function(data, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to dispatch workflow", err)
				cx:render()
				return
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", "Dispatched " .. tostring(m.workflow) .. " on " .. tostring(m.ref))
			if type(data) == "table" and tonumber(data.id) ~= nil then
				state.view_section = "actions"
				state.page_mode = "action_detail"
				state.action_detail = state_mod.new_action_detail(host, m.repo_path, tonumber(data.id) :: number)
				fetch_action_detail(state, cx)
			elseif state.page_mode == "list" and state.view_section == "actions" then
				fetch_repo_actions(state, cx)
			end
			cx:render()
		end)
	elseif m.kind == "create_issue" then
		forgejo.create_issue(host, m.repo_path, m.fields, function(created, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil or type(created) ~= "table" then
				cx:toast("error", "Failed to create issue", err or "Unknown error")
				cx:render()
				return
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast("success", "Created issue #" .. tostring(created.number))
			state.view_section = "issues"
			state.page_mode = "issue_detail"
			state.issue_detail = state_mod.new_issue_detail(host, m.repo_path, created.number)
			state.issue_detail.show_system_notes = state.show_system_notes_default
			fetch_issue_detail(state, cx)
			cx:render()
		end)
	elseif m.kind == "close_issue" or m.kind == "reopen_issue" then
		local next_state = if m.kind == "close_issue" then "closed" else "open"
		forgejo.update_issue(host, m.repo_path, m.number, { state = next_state }, function(updated, err)
			if not clear_mutating() then
				return
			end
			if err ~= nil then
				cx:toast("error", "Failed to update issue", err)
				cx:render()
				return
			end
			state.overlay = nil
			state.focused_field = nil
			apply_focus(cx, false)
			cx:toast(
				"success",
				if next_state == "closed"
					then ("Closed #" .. tostring(m.number))
					else ("Reopened #" .. tostring(m.number))
			)
			if still_same_issue() then
				if type(updated) == "table" then
					state.issue_detail.issue.data = updated
				end
				fetch_issue_section(state, cx, "issue")
				fetch_issue_section(state, cx, "timeline")
			end
			cx:render()
		end)
	else
		clear_mutating()
		cx:render()
	end
end

local function execute_intent(state: any, cx: any, intent: state_mod.Intent)
	if intent.focus_node ~= nil then
		apply_focus(cx, intent.focus_node)
	end
	if intent.copy ~= nil then
		cx:copy(intent.copy.text)
		cx:toast("success", intent.copy.label)
	end
	if intent.open_browser ~= nil then
		cx:open(intent.open_browser .. BROWSER_BYPASS_SUFFIX)
	end
	if intent.toast ~= nil then
		cx:toast(intent.toast.level, intent.toast.text, intent.toast.sub)
	end
	if intent.save_prefs_kv then
		save_kv_prefs(state, intent.switch_host ~= nil and intent.switch_host.save_default)
		arm_refresh_timer(state, cx)
	end
	if intent.switch_host ~= nil then
		local profile, perr = auth.get_profile(intent.switch_host.host)
		if profile == nil then
			cx:toast("error", "Untrusted host", perr)
		else
			state.host = profile.host
			state.user = nil
			state.server_version = nil
			state.repo_meta = {}
			state.auth_source = auth.cached_source(profile.host)
			state.context = { kind = "global", path = nil }
			state.scope_filter = "created_by_me"
			state.page_mode = "list"
			state.detail = nil
			state.action_detail = nil
			state.issue_detail = nil
			state.page = 1
			state.prs = {}
			state.selected_pr_key = nil
			state.repo_actions.page = 1
			state.repo_actions.items = {}
			state.repo_actions.selected_id = nil
			state.issues.page = 1
			state.issues.items = {}
			state.issues.selected_key = nil
			fetch_user(state, cx)
			fetch_version(state, cx)
			fetch_active_list(state, cx)
		end
	end
	if intent.fetch_repo_meta ~= nil then
		fetch_repo_meta(state, cx, intent.fetch_repo_meta)
	end
	if intent.fetch_workflows ~= nil then
		fetch_workflows(state, cx, intent.fetch_workflows)
	end
	if intent.fetch_active_list then
		fetch_active_list(state, cx)
	end
	if intent.fetch_list then
		fetch_list(state, cx)
	end
	if intent.fetch_detail then
		fetch_detail(state, cx)
	end
	if intent.fetch_section ~= nil then
		fetch_section(state, cx, intent.fetch_section)
	end
	if intent.fetch_action_list then
		fetch_repo_actions(state, cx)
	end
	if intent.fetch_action_detail then
		fetch_action_detail(state, cx)
	end
	if intent.fetch_issue_list then
		fetch_issues(state, cx)
	end
	if intent.fetch_issue_detail then
		fetch_issue_detail(state, cx)
	end
	if intent.fetch_job_log ~= nil then
		fetch_job_log(state, cx, intent.fetch_job_log)
	end
	if intent.switcher_search ~= nil then
		schedule_switcher_search(state, cx, intent.switcher_search)
	end
	if intent.mutate ~= nil then
		execute_mutation(state, cx, intent.mutate)
	end
end

local function parse_launch_args(args: { string }?): {
	host: string,
	repo_path: string?,
	id: number?,
	tab: string?,
	kind: string,
	sub_id: number?,
}?
	if type(args) ~= "table" or #args == 0 then
		return nil
	end
	if #args == 1 and type(args[1]) == "string" then
		local raw = args[1]
		-- Try matching with any configured host subfolder first, then bare URL.
		local parsed_url = url.parse_forgejo_url(raw, nil)
		if parsed_url == nil then
			for _, h in auth.list_trusted_hosts() do
				local prof = auth.get_profile(h)
				if prof ~= nil and prof.subfolder ~= nil then
					parsed_url = url.parse_forgejo_url(raw, prof.subfolder)
					if parsed_url ~= nil then
						break
					end
				end
			end
		end
		if parsed_url ~= nil then
			return {
				host = parsed_url.host,
				repo_path = parsed_url.repo_path,
				id = parsed_url.id,
				sub_id = parsed_url.sub_id,
				tab = parsed_url.tab,
				kind = parsed_url.kind,
			}
		end
		return { host = raw, kind = "pr" }
	end
	local h = if type(args[1]) == "string" then args[1] else nil
	local p = if type(args[2]) == "string" and args[2] ~= "" then url.clean_repo_path(args[2]) else nil
	local id = if type(args[3]) == "string" then tonumber(args[3]) else nil
	local tab = if type(args[4]) == "string" and args[4] ~= "" then args[4] else nil
	local kind = if type(args[5]) == "string" and args[5] ~= "" then args[5] else "pr"
	local sub_id = if type(args[6]) == "string" and args[6] ~= "" then tonumber(args[6]) else nil
	if h == nil then
		return nil
	end
	return { host = h, repo_path = p, id = id, tab = tab, kind = kind, sub_id = sub_id }
end

tern.block.define("forgejo", {
	font = "sans",
	features = { "edit", "undo" },

	init = function(cx, args, saved)
		retire(cx.pane)
		auth.refresh_profiles()

		local kv_prefs = load_kv_prefs()
		local default_h = auth.default_host(kv_prefs.default_host)
		local state = state_mod.new_state(cx.pane, cx.cwd, default_h, kv_prefs)
		state.trusted_hosts = auth.list_trusted_hosts()
		state.kv_recents = load_kv_recents()

		running[cx.pane] = {
			state = state,
			cx = cx,
			refresh_timer = nil,
			search_timer = nil,
		}

		local launch = parse_launch_args(args)
		local pin_repo = auth.pin_repo()

		-- Precedence: 1) saved -> 2) launch args -> 3) TERN_FORGEJO_PIN_REPO -> 4) cwd git origin -> 5) global
		if type(saved) == "table" and saved.host ~= nil then
			if type(saved.diff_mode) == "string" then
				state.diff_mode = saved.diff_mode
			end
			if type(saved.diff_wrap) == "boolean" then
				state.diff_wrap = saved.diff_wrap
			end
			if type(saved.show_system_notes) == "boolean" then
				state.show_system_notes_default = saved.show_system_notes
			end
			if type(saved.refresh_secs) == "number" then
				state.refresh_secs = saved.refresh_secs
			end
			if saved.view_section == "prs" or saved.view_section == "actions" or saved.view_section == "issues" then
				state.view_section = saved.view_section
			end
			if type(saved.state_filter) == "string" then
				state.state_filter = saved.state_filter
			end
			if type(saved.scope_filter) == "string" then
				state.scope_filter = saved.scope_filter
			end
			if type(saved.search_submitted) == "string" then
				state.search_submitted = saved.search_submitted
				state.search = state_mod.new_field(saved.search_submitted)
			end
			if type(saved.sort) == "table" and type(saved.sort.col) == "string" then
				state.sort = { col = saved.sort.col, dir = if saved.sort.dir == "asc" then "asc" else "desc" }
			end
			if type(saved.page) == "number" and saved.page >= 1 then
				state.page = math.floor(saved.page)
			end
			if type(saved.context) == "table" and type(saved.context.kind) == "string" then
				state.context = {
					kind = saved.context.kind,
					path = saved.context.path,
				}
			end

			local profile, perr = auth.get_profile(saved.host)
			if profile == nil then
				state.host = tostring(saved.host)
				state.list_error = perr
				return state
			end
			state.host = profile.host
			state.auth_source = auth.cached_source(profile.host)

			if pin_repo ~= nil then
				state.context = { kind = "project", path = pin_repo }
			end

			fetch_user(state, cx)
			fetch_version(state, cx)

			if type(saved.open_pr) == "table" and saved.open_pr.number ~= nil and saved.open_pr.repo_path ~= nil then
				local pr_host = saved.open_pr.host or profile.host
				local pr_prof, pr_perr = auth.get_profile(pr_host)
				state.view_section = "prs"
				state.page_mode = "pr_detail"
				state.detail = state_mod.new_detail(
					if pr_prof ~= nil then pr_prof.host else tostring(pr_host),
					tostring(saved.open_pr.repo_path),
					tonumber(saved.open_pr.number) or 0,
					saved.open_pr.tab
				)
				state.detail.show_system_notes = state.show_system_notes_default
				if pr_prof == nil then
					state.detail.pr.status = "error"
					state.detail.pr.error = pr_perr
				elseif not auth.is_repo_allowed(state.detail.repo_path) then
					state.detail.pr.status = "error"
					state.detail.pr.error = "Blocked by TERN_FORGEJO_PIN_REPO."
				else
					fetch_detail(state, cx)
				end
			elseif
				type(saved.open_action) == "table"
				and saved.open_action.run_id ~= nil
				and saved.open_action.repo_path ~= nil
			then
				local a_host = saved.open_action.host or profile.host
				local a_prof, a_perr = auth.get_profile(a_host)
				state.view_section = "actions"
				state.page_mode = "action_detail"
				state.action_detail = state_mod.new_action_detail(
					if a_prof ~= nil then a_prof.host else tostring(a_host),
					tostring(saved.open_action.repo_path),
					tonumber(saved.open_action.run_id) or 0
				)
				if a_prof == nil then
					state.action_detail.run.status = "error"
					state.action_detail.run.error = a_perr
				elseif not auth.is_repo_allowed(state.action_detail.repo_path) then
					state.action_detail.run.status = "error"
					state.action_detail.run.error = "Blocked by TERN_FORGEJO_PIN_REPO."
				else
					fetch_action_detail(state, cx)
				end
			elseif
				type(saved.open_issue) == "table"
				and saved.open_issue.number ~= nil
				and saved.open_issue.repo_path ~= nil
			then
				local i_host = saved.open_issue.host or profile.host
				local i_prof, i_perr = auth.get_profile(i_host)
				state.view_section = "issues"
				state.page_mode = "issue_detail"
				state.issue_detail = state_mod.new_issue_detail(
					if i_prof ~= nil then i_prof.host else tostring(i_host),
					tostring(saved.open_issue.repo_path),
					tonumber(saved.open_issue.number) or 0
				)
				state.issue_detail.show_system_notes = state.show_system_notes_default
				if i_prof == nil then
					state.issue_detail.issue.status = "error"
					state.issue_detail.issue.error = i_perr
				elseif not auth.is_repo_allowed(state.issue_detail.repo_path) then
					state.issue_detail.issue.status = "error"
					state.issue_detail.issue.error = "Blocked by TERN_FORGEJO_PIN_REPO."
				else
					fetch_issue_detail(state, cx)
				end
			else
				fetch_active_list(state, cx)
			end
			arm_refresh_timer(state, cx)
			return state
		end

		if launch ~= nil then
			local profile, perr = auth.get_profile(launch.host)
			if profile == nil then
				-- Untrusted host: ZERO network calls, immediate clear configuration guidance.
				state.host = launch.host
				if launch.repo_path ~= nil and launch.id ~= nil then
					if launch.kind == "issue" then
						state.view_section = "issues"
						state.page_mode = "issue_detail"
						state.issue_detail = state_mod.new_issue_detail(launch.host, launch.repo_path, launch.id)
						state.issue_detail.issue.status = "error"
						state.issue_detail.issue.error = perr
					elseif launch.kind == "run" or launch.kind == "job" then
						state.view_section = "actions"
						state.page_mode = "action_detail"
						state.action_detail = state_mod.new_action_detail(launch.host, launch.repo_path, launch.id)
						state.action_detail.run.status = "error"
						state.action_detail.run.error = perr
					else
						state.view_section = "prs"
						state.page_mode = "pr_detail"
						state.detail = state_mod.new_detail(launch.host, launch.repo_path, launch.id, "overview")
						state.detail.pr.status = "error"
						state.detail.pr.error = perr
					end
				else
					state.list_loading = false
					state.list_error = perr
				end
				return state
			end
			state.host = profile.host
			state.auth_source = auth.cached_source(profile.host)
			if launch.repo_path ~= nil then
				if not auth.is_repo_allowed(launch.repo_path) then
					state.list_error = "Blocked by TERN_FORGEJO_PIN_REPO."
					return state
				end
				state.context = { kind = "project", path = launch.repo_path }
				state.scope_filter = "all"
			end
			fetch_user(state, cx)
			fetch_version(state, cx)
			if launch.repo_path ~= nil and launch.id ~= nil then
				if launch.kind == "issue" then
					state.view_section = "issues"
					state.page_mode = "issue_detail"
					state.issue_detail = state_mod.new_issue_detail(profile.host, launch.repo_path, launch.id)
					state.issue_detail.show_system_notes = state.show_system_notes_default
					fetch_issue_detail(state, cx)
				elseif launch.kind == "run" or launch.kind == "job" then
					state.view_section = "actions"
					state.page_mode = "action_detail"
					state.action_detail = state_mod.new_action_detail(profile.host, launch.repo_path, launch.id)
					if launch.kind == "job" and launch.sub_id ~= nil then
						state.action_detail.pending_job_index = launch.sub_id
					end
					fetch_action_detail(state, cx)
				else
					state.view_section = "prs"
					state.page_mode = "pr_detail"
					state.detail = state_mod.new_detail(profile.host, launch.repo_path, launch.id, launch.tab or "overview")
					state.detail.show_system_notes = state.show_system_notes_default
					fetch_detail(state, cx)
				end
			else
				fetch_active_list(state, cx)
			end
			arm_refresh_timer(state, cx)
			return state
		end

		if pin_repo ~= nil then
			state.context = { kind = "project", path = pin_repo }
			state.scope_filter = "all"
			if state.host ~= nil then
				fetch_user(state, cx)
				fetch_version(state, cx)
				fetch_list(state, cx)
			else
				state.list_error = NO_HOST_MSG
			end
			arm_refresh_timer(state, cx)
			return state
		end

		-- Detect git origin remote from cwd BEFORE issuing first PR list request.
		state.list_loading = true
		local detect_req = state_mod.next_req_id(state)
		state.list_req_id = detect_req
		auth.detect_cwd_repo(cx.cwd, function(detected)
			if not is_current(state, nil, "list_req_id", detect_req, nil, nil) then
				return
			end
			if detected ~= nil then
				state.host = detected.host
				state.context = { kind = "project", path = detected.repo_path }
				state.scope_filter = "all"
			else
				state.context = { kind = "global", path = nil }
				state.scope_filter = "created_by_me"
			end
			if state.host ~= nil then
				state.auth_source = auth.cached_source(state.host)
				fetch_user(state, cx)
				fetch_version(state, cx)
				fetch_list(state, cx)
			else
				state.list_loading = false
				state.list_error = NO_HOST_MSG
				cx:render()
			end
			arm_refresh_timer(state, cx)
		end)

		return state
	end,

	view = function(state, cx)
		local v: { main: any, dock: any }
		if state.page_mode == "pr_detail" and state.detail ~= nil then
			v = view_detail.render(state, cx)
		elseif state.page_mode == "action_detail" and state.action_detail ~= nil then
			v = view_actions.render_detail(state, cx)
		elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
			v = view_issues.render_detail(state, cx)
		elseif state.view_section == "actions" then
			v = view_actions.render_list(state, cx)
		elseif state.view_section == "issues" then
			v = view_issues.render_list(state, cx)
		else
			v = view_list.render(state, cx)
		end
		local layer = view_overlays.render(state)
		return {
			main = v.main,
			dock = v.dock,
			layer = layer,
		}
	end,

	unmount = function(state)
		-- After a reload the pane may already belong to its next instance.
		local entry = running[state.pane]
		if entry ~= nil and entry.state == state then
			retire(state.pane)
		end
	end,

	title = function(state)
		if state.page_mode == "pr_detail" and state.detail ~= nil then
			local d = state.detail
			if d.pr.status == "error" then
				return "#" .. tostring(d.number) .. " · Error"
			elseif d.pr.status == "ok" and type(d.pr.data) == "table" then
				local full = "#" .. tostring(d.number) .. " · " .. tostring(d.pr.data.title or "")
				return url.truncate(full, 48)
			end
			return "#" .. tostring(d.number) .. " · Loading…"
		elseif state.page_mode == "action_detail" and state.action_detail ~= nil then
			local ad = state.action_detail
			if ad.run.status == "error" then
				return "Run #" .. tostring(ad.run_id) .. " · Error"
			elseif ad.run.status == "ok" and type(ad.run.data) == "table" then
				return "Run #" .. tostring(ad.run.data.run_number or ad.run_id) .. " · Actions"
			end
			return "Run #" .. tostring(ad.run_id) .. " · Loading…"
		elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
			local idet = state.issue_detail
			if idet.issue.status == "error" then
				return "#" .. tostring(idet.number) .. " · Error"
			elseif idet.issue.status == "ok" and type(idet.issue.data) == "table" then
				local full = "#" .. tostring(idet.number) .. " · " .. tostring(idet.issue.data.title or "")
				return url.truncate(full, 48)
			end
			return "#" .. tostring(idet.number) .. " · Loading…"
		end
		local path = if state.context ~= nil and type(state.context.path) == "string" and state.context.path ~= ""
			then state.context.path
			else nil
		if state.view_section == "actions" then
			return if path ~= nil then ("Actions · " .. path) else "Actions"
		elseif state.view_section == "issues" then
			return if path ~= nil then ("Issues · " .. path) else "Issues · Mine"
		end
		return if path ~= nil then ("PRs · " .. path) else "PRs · Mine"
	end,

	key = function(state, key, cx)
		local intent = state_mod.handle_key(state, key)
		execute_intent(state, cx, intent)
		if intent.handled == false then
			return false
		end
		return true
	end,

	event = function(state, ev, cx)
		local intent = state_mod.handle_event(state, ev)
		execute_intent(state, cx, intent)
	end,

	save = function(state)
		return state_mod.serialize_saved(state)
	end,
})

tern.on("pane_exited", function(ev: any)
	if type(ev) == "table" and type(ev.pane) == "number" then
		retire(ev.pane)
	end
end)

tern.on("unload", function()
	local ids = {}
	for pane_id in running do
		table.insert(ids, pane_id)
	end
	for _, pane_id in ids do
		retire(pane_id)
	end
end)
