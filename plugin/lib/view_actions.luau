--!strict
-- Native TSP views for Forgejo Actions (repository runs list and run detail).

local state_mod = require("./state")
local url = require("./url")
local view_list = require("./view_list")

local M = {}

local EVENT_OPTIONS = {
	{ value = "all", label = "All events" },
	{ value = "push", label = "Push" },
	{ value = "pull_request", label = "Pull request" },
	{ value = "workflow_dispatch", label = "Manual dispatch" },
	{ value = "schedule", label = "Schedule" },
}

function M.render_list(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local ra = state.repo_actions
	local now_unix = os.time()
	local chrome = view_list.render_chrome(state, { title = "Forgejo", busy = ra.loading })
	local main_children: { any } = { chrome[1], chrome[2] }

	if state.context.kind ~= "project" then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "action_need_project",
				icon = "activity",
				title = "Select a repository for Actions",
				text = "Forgejo Actions workflow runs are scoped to a single repository.",
				grow = 1,
			}, {
				ui.button("Switch Repo", {
					key = "switch_btn",
					variant = "primary",
					icon = "folder",
					keys = { "g" },
					actions = { click = "open_switcher" },
				}),
			})
		)
	else
		local toolbar = ui.node("row", { key = "action_toolbar", gap = "sm", align = "center", wrap = true }, {
			ui.node("tabs", {
				key = "action_status_tabs",
				variant = "segmented",
				active = ra.status_filter,
				items = {
					{ id = "all", label = "All" },
					{ id = "running", label = "Running" },
					{ id = "success", label = "Passed" },
					{ id = "failure", label = "Failed" },
					{ id = "waiting", label = "Waiting" },
				},
			}),
			ui.node("select", {
				key = "action_event_select",
				variant = "field",
				size = "sm",
				label = "Event",
				value = ra.event_select.value or "all",
				options = EVENT_OPTIONS,
				open = ra.event_select.open,
				active = ra.event_select.active or ra.event_select.value or "all",
			}),
			ui.node("input", {
				key = "action_ref_input",
				text = ra.ref_field.text,
				cursor = ra.ref_field.cursor,
				anchor = ra.ref_field.anchor,
				icon = "branch",
				clear = true,
				keys = { "/" },
				placeholder = "Filter ref (/)…",
				grow = 1,
			}),
			ui.button("Run Workflow", {
				key = "dispatch_btn",
				variant = "primary",
				icon = "play",
				keys = { "n" },
				actions = { click = "open_dispatch" },
			}),
		})
		table.insert(main_children, toolbar)

		if ra.legacy_tasks == true then
			table.insert(
				main_children,
				ui.node("row", { key = "legacy_notice", role = "forgejo.section-notice" }, {
					ui.text({
						ui.span(
							"Forgejo < 16.0 compatibility mode: showing /actions/tasks fallback (job logs and rerun require Forgejo >= 16.0).",
							"warning"
						),
					}),
				})
			)
		end

		if ra.loading and #ra.items == 0 and ra.error == nil then
			table.insert(
				main_children,
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading Actions runs…" }),
				})
			)
		elseif ra.error ~= nil then
			table.insert(
				main_children,
				ui.node("empty", {
					key = "action_error",
					tone = "error",
					icon = "warn",
					title = "Could not load Actions runs",
					text = tostring(ra.error),
					grow = 1,
				}, {
					ui.button("Retry", {
						key = "retry_btn",
						variant = "primary",
						icon = "repeat",
						actions = { click = "refresh" },
					}),
					ui.button("Switch Repo", {
						key = "switch_btn",
						icon = "folder",
						actions = { click = "open_switcher" },
					}),
				})
			)
		elseif #ra.items == 0 then
			table.insert(
				main_children,
				ui.node("empty", {
					key = "action_empty",
					icon = "activity",
					title = "No Actions runs",
					text = "No Forgejo Actions runs match the current filter.",
					grow = 1,
				}, {
					ui.button("Reset Filters", {
						key = "reset_btn",
						actions = { click = "reset_filters" },
					}),
					ui.button("Run Workflow", {
						key = "empty_dispatch_btn",
						variant = "primary",
						icon = "play",
						actions = { click = "open_dispatch" },
					}),
				})
			)
		else
			local rows = table.create(#ra.items)
			for i, r in ra.items do
				local tone, lbl = view_list.actions_dot(r.status)
				local wf_txt = tostring(r.workflow_id or "")
				if type(r.title) == "string" and r.title ~= "" and r.title ~= wf_txt then
					wf_txt = if wf_txt ~= "" then (wf_txt .. " · " .. r.title) else r.title
				end
				rows[i] = {
					id = tostring(r.id),
					menu = { "Open Run", "Rerun", "Cancel", "Copy URL", "Open in Browser" },
					cells = {
						number = "#" .. tostring(r.run_number or r.id),
						status = { text = lbl, dot = tone },
						workflow = wf_txt,
						ref = tostring(r.ref or "—"),
						sha = tostring(r.short_sha or "—"),
						event = tostring(r.event or "—"),
						updated = url.format_age(r.updated_at or r.created_at, now_unix),
					},
				}
			end

			table.insert(
				main_children,
				ui.node("table", {
					key = "action_table",
					selectable = true,
					selected = if ra.selected_id ~= nil then tostring(ra.selected_id) else nil,
					cols = {
						{ id = "number", head = "Run", align = "end", mono = true, priority = 9 },
						{ id = "status", head = "Status", priority = 10 },
						{ id = "workflow", head = "Workflow", grow = 1, truncate = "end", priority = 8 },
						{ id = "ref", head = "Ref", mono = true, truncate = "middle", priority = 7 },
						{ id = "sha", head = "SHA", mono = true, priority = 4 },
						{ id = "event", head = "Event", priority = 5 },
						{ id = "updated", head = "Updated", align = "end", mono = true, priority = 6 },
					},
					rows = rows,
				})
			)

			if ra.total ~= nil then
				table.insert(
					main_children,
					ui.node("pager", {
						key = "action_pager",
						variant = "range",
						page = ra.page,
						total = ra.total,
						size = 25,
						label = "runs",
						loading = ra.loading,
					})
				)
			else
				local has_prev = (ra.prev_page ~= nil) or (ra.page > 1)
				local has_next = (ra.next_page ~= nil)
				table.insert(
					main_children,
					ui.node("row", { key = "action_pager", justify = "between", align = "center" }, {
						ui.text({ ui.span("Page " .. tostring(ra.page) .. " · " .. tostring(#ra.items) .. " shown", "muted") }),
						ui.node("row", { key = "nav", gap = "xs" }, {
							ui.button("Prev", {
								key = "prev_btn",
								size = "sm",
								disabled = not has_prev,
								keys = { "[" },
								actions = { click = "prev_page" },
							}),
							ui.button("Next", {
								key = "next_btn",
								size = "sm",
								disabled = not has_next,
								keys = { "]" },
								actions = { click = "next_page" },
							}),
						}),
					})
				)
			end
		end
	end

	local dock = ui.col({
		ui.text({
			ui.span("Tab", "key"),
			ui.span(" section · ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" move · ", "muted"),
			ui.span("Enter", "key"),
			ui.span(" open · ", "muted"),
			ui.span("n", "key"),
			ui.span(" dispatch · ", "muted"),
			ui.span("/", "key"),
			ui.span(" ref · ", "muted"),
			ui.span("1-5", "key"),
			ui.span(" status · ", "muted"),
			ui.span("g", "key"),
			ui.span(" switch repo · ", "muted"),
			ui.span("[/]", "key"),
			ui.span(" page · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh", "muted"),
		}),
	})

	return {
		main = ui.col(main_children),
		dock = dock,
	}
end

function M.render_detail(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local ad = state.action_detail
	local now_unix = os.time()

	if ad == nil then
		return { main = ui.col({}), dock = ui.col({}) }
	end

	local run = if ad.run.status == "ok" then ad.run.data else nil
	local has_url = type(run) == "table" and type(run.html_url) == "string" and run.html_url ~= ""
	local display_num = if type(run) == "table" and run.run_number ~= nil then run.run_number else ad.run_id

	local nav = ui.node("row", { key = "action_nav", gap = "sm", align = "center", wrap = true }, {
		ui.button("Back", {
			key = "back_btn",
			icon = "back",
			variant = "quiet",
			keys = { "esc" },
			actions = { click = "back" },
		}),
		ui.node("breadcrumb", {
			key = "crumb",
			grow = 1,
			items = {
				{ id = "host", label = ad.host, icon = "globe" },
				{ id = "project", label = ad.repo_path, icon = "folder" },
				{ id = "run", label = "Run #" .. tostring(display_num) },
			},
		}),
		ui.button("Refresh", {
			key = "refresh_btn",
			icon = "repeat",
			size = "sm",
			keys = { "r" },
			busy = ad.run.status == "loading" or ad.run.refreshing == true,
			actions = { click = "refresh" },
		}),
		ui.button("Copy URL", {
			key = "copy_url_btn",
			icon = "copy",
			size = "sm",
			variant = "quiet",
			keys = { "y" },
			disabled = not has_url,
			actions = { click = "copy_url" },
		}),
		ui.button("Open link", {
			key = "browser_btn",
			icon = "open",
			size = "sm",
			variant = "quiet",
			keys = { "shift", "b" },
			disabled = not has_url,
			actions = { click = "open_browser" },
		}),
	})

	local dock = ui.col({
		ui.text({
			ui.span("Esc", "key"),
			ui.span(" back · ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" move job · ", "muted"),
			ui.span("Enter/l", "key"),
			ui.span(" log · ", "muted"),
			ui.span("⇧R", "key"),
			ui.span(" rerun · ", "muted"),
			ui.span("⇧X", "key"),
			ui.span(" cancel · ", "muted"),
			ui.span("y", "key"),
			ui.span(" copy · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh", "muted"),
		}),
	})

	if ad.run.status == "loading" or ad.run.status == "idle" then
		return {
			main = ui.col({
				nav,
				ui.text({ ui.span("Run #" .. tostring(ad.run_id) .. " · Loading…", "title") }),
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading Action run #" .. tostring(ad.run_id) .. "…" }),
				}),
			}),
			dock = dock,
		}
	end

	if ad.run.status == "error" or run == nil then
		return {
			main = ui.col({
				nav,
				ui.node("empty", {
					key = "run_err",
					tone = "error",
					icon = "warn",
					title = "Could not load run #" .. tostring(ad.run_id),
					text = tostring(ad.run.error or "Unknown error"),
					grow = 1,
				}, {
					ui.button("Retry", { key = "retry", variant = "primary", icon = "repeat", actions = { click = "refresh" } }),
					ui.button("Back", { key = "back", icon = "back", actions = { click = "back" } }),
				}),
			}),
			dock = dock,
		}
	end

	local tone, lbl = view_list.actions_dot(run.status)
	local can_cancel = state_mod.is_run_cancelable(run.status)
	local mut = state.mutating

	local action_bar = ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
		ui.button("Rerun", {
			key = "rerun_btn",
			variant = "primary",
			icon = "repeat",
			keys = { "shift", "r" },
			busy = mut ~= nil and mut.kind == "rerun_run",
			disabled = mut ~= nil,
			actions = { click = "rerun_run" },
		}),
		ui.button("Cancel", {
			key = "cancel_btn",
			variant = "danger",
			icon = "stop",
			keys = { "shift", "x" },
			busy = mut ~= nil and mut.kind == "cancel_run",
			disabled = if not can_cancel then "Run is not active" elseif mut ~= nil then true else false,
			actions = { click = "open_cancel_run" },
		}),
	})

	local actor_txt = if type(run.actor) == "table" and type(run.actor.login) == "string"
		then ("@" .. run.actor.login)
		else "—"

	local summary_kv = ui.kv({
		{ "Status", { ui.span(lbl, tone) } },
		{ "Workflow", tostring(run.workflow_id or run.title or "—") },
		{ "Ref", { ui.span(tostring(run.ref or "—"), "mono") } },
		{ "SHA", { ui.span(tostring(run.short_sha or "—"), "mono") } },
		{ "Event", tostring(run.event or "—") },
		{ "Triggered by", actor_txt },
		{ "Duration", url.format_duration(run.duration_secs) },
		{ "Updated", url.format_age(run.updated_at or run.created_at, now_unix) },
	})
	summary_kv.p = summary_kv.p or {}
	summary_kv.p.key = "kv"

	local children: { any } = {
		nav,
		ui.text({ ui.span("Run #" .. tostring(display_num) .. " · " .. tostring(run.title or run.workflow_id or ""), "title") }),
		ui.node("row", { key = "meta_row", gap = "sm", align = "center", wrap = true }, {
			ui.node("badge", { key = "st_badge", text = lbl, tone = tone }),
			ui.text({
				ui.span(tostring(run.ref or "—"), "mono"),
				ui.span(" · " .. tostring(run.short_sha or "—"), "mono muted"),
				ui.span(" · " .. url.format_age(run.updated_at or run.created_at, now_unix), "muted"),
			}),
		}),
		action_bar,
		ui.node("card", { key = "summary_card", head = "Run Summary", icon = "info" }, { summary_kv }),
	}

	if ad.jobs.status == "loading" or ad.jobs.status == "idle" then
		table.insert(children, ui.node("spinner", { key = "jobs_spin", style = "dots", label = "Loading jobs…" }))
	elseif ad.jobs.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "jobs_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load jobs",
				text = tostring(ad.jobs.error or ""),
			})
		)
	else
		local jobs = (ad.jobs.data and ad.jobs.data.items) or {}
		local rows = table.create(#jobs)
		for i, j in jobs do
			local jtone, jlbl = view_list.actions_dot(j.status)
			local runner_txt = if type(j.runner) == "string" and j.runner ~= "" then j.runner else "—"
			if type(j.needs) == "table" and #j.needs > 0 then
				runner_txt = runner_txt .. " (needs: " .. table.concat(j.needs, ", ") .. ")"
			end
			rows[i] = {
				id = tostring(j.id),
				menu = { "View log", "Rerun job" },
				cells = {
					name = tostring(j.name or ""),
					runner = runner_txt,
					status = { text = jlbl, dot = jtone },
					action = { button = { text = "Log", act = "view_log", icon = "terminal" } },
				},
			}
		end

		table.insert(
			children,
			ui.node("table", {
				key = "action_jobs_table",
				selectable = true,
				selected = if ad.selected_job_id ~= nil then tostring(ad.selected_job_id) else nil,
				empty = "No jobs in this Actions run.",
				cols = {
					{ id = "name", head = "Job", grow = 1, truncate = "end", priority = 10 },
					{ id = "runner", head = "Runner / Needs", truncate = "end", priority = 6 },
					{ id = "status", head = "Status", priority = 8 },
					{ id = "action", head = "", align = "end", priority = 9 },
				},
				rows = rows,
			})
		)
		if ad.jobs.data ~= nil and ad.jobs.data.has_more == true then
			table.insert(
				children,
				view_list.missing_notice(ui, "jobs_more", "Showing first " .. tostring(#jobs) .. " jobs; more available in Forgejo.")
			)
		end
	end

	return {
		main = ui.col(children),
		dock = dock,
	}
end

return M
