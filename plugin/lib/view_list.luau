--!strict
-- Native TSP view for shared list chrome and the Pull Requests List screen.

local state_mod = require("./state")
local url = require("./url")

local M = {}

function M.actions_dot(status: string?): (string, string)
	local s = string.lower(tostring(status or ""))
	if s == "success" then
		return "success", "Passed"
	elseif s == "failure" or s == "error" then
		return "error", "Failed"
	elseif s == "running" or s == "in_progress" then
		return "info", "Running"
	elseif s == "waiting" or s == "pending" or s == "queued" or s == "blocked" or s == "requested" then
		return "warning", "Waiting"
	elseif s == "cancelled" or s == "canceled" or s == "skipped" then
		return "muted", s
	end
	return "muted", "—"
end

function M.missing_notice(ui: any, key: string, text: string): any
	return ui.node("row", { key = key, role = "forgejo.section-notice" }, {
		ui.text({ ui.span(text, "muted") }),
	})
end

local function pr_status_cell(pr: any): { text: string, dot: string }
	if pr.merged == true then
		return { text = "Merged", dot = "accent" }
	elseif pr.state == "closed" then
		return { text = "Closed", dot = "error" }
	elseif pr.draft == true then
		return { text = "Draft", dot = "muted" }
	elseif pr.mergeable == false then
		return { text = "Conflicts", dot = "error" }
	end
	return { text = "Open", dot = "success" }
end

local function context_button_label(state: any): (string, string)
	if state.context.kind == "project" and type(state.context.path) == "string" then
		return state.context.path, "folder"
	elseif state.context.kind == "org" and type(state.context.path) == "string" then
		return state.context.path .. " (org)", "users"
	end
	return "All repositories", "globe"
end

function M.render_chrome(state: any, opts: { title: string, busy: boolean }): { any }
	local ui = tern.ui
	local ctx_label, ctx_icon = context_button_label(state)
	local who_parts: { string } = {}
	if type(state.host) == "string" and state.host ~= "" then
		table.insert(who_parts, state.host)
	end
	if type(state.user) == "table" and type(state.user.username) == "string" and state.user.username ~= "" then
		table.insert(who_parts, "@" .. state.user.username)
	end
	local who_text = table.concat(who_parts, " · ")

	local head = ui.node("row", { key = "head", justify = "between", align = "center", wrap = true }, {
		ui.node("row", { key = "left", gap = "sm", align = "center", wrap = true }, {
			ui.text({ ui.span(opts.title, "title") }),
			ui.button(ctx_label, {
				key = "context_btn",
				icon = ctx_icon,
				keys = { "g" },
				actions = { click = "open_switcher" },
			}),
			ui.text({ ui.span(who_text, "muted") }),
		}),
		ui.node("row", { key = "right", gap = "xs", align = "center" }, {
			ui.button("Refresh", {
				key = "refresh_btn",
				icon = "repeat",
				keys = { "r" },
				busy = opts.busy,
				actions = { click = "refresh" },
			}),
			ui.button("", {
				key = "settings_btn",
				icon = "sliders",
				variant = "quiet",
				title = "Settings (,)",
				keys = { "," },
				actions = { click = "open_settings" },
			}),
		}),
	})

	local section_tabs = ui.node("tabs", {
		key = "section_tabs",
		variant = "underline",
		active = state.view_section or "prs",
		items = {
			{ id = "prs", label = "Pull Requests" },
			{ id = "actions", label = "Actions" },
			{ id = "issues", label = "Issues" },
		},
	})

	return { head, section_tabs }
end

function M.render(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local now_unix = os.time()
	local chrome = M.render_chrome(state, { title = "Forgejo", busy = state.list_loading })

	local toolbar = ui.node("row", { key = "toolbar", gap = "sm", align = "center", wrap = true }, {
		ui.node("tabs", {
			key = "state_tabs",
			variant = "segmented",
			active = state.state_filter,
			items = {
				{ id = "open", label = "Open" },
				{ id = "merged", label = "Merged" },
				{ id = "closed", label = "Closed" },
				{ id = "all", label = "All" },
			},
		}),
		ui.node("tabs", {
			key = "scope_tabs",
			variant = "segmented",
			active = state.scope_filter,
			items = {
				{ id = "all", label = "Everyone" },
				{ id = "review_requested", label = "Reviewing" },
				{ id = "assigned_to_me", label = "Assigned" },
				{ id = "created_by_me", label = "Created" },
			},
		}),
		ui.node("input", {
			key = "list_search",
			text = state.search.text,
			cursor = state.search.cursor,
			anchor = state.search.anchor,
			icon = "search",
			clear = true,
			keys = { "/" },
			placeholder = "Search PRs (/)…",
			grow = 1,
		}),
	})

	local main_children: { any } = { chrome[1], chrome[2], toolbar }

	if state.list_loading and #state.prs == 0 and state.list_error == nil then
		table.insert(
			main_children,
			ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
				ui.node("spinner", { key = "spin", style = "dots", label = "Loading pull requests…" }),
			})
		)
	elseif state.list_error ~= nil then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "pr_error",
				tone = "error",
				icon = "warn",
				title = "Could not load pull requests",
				text = tostring(state.list_error),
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
				ui.button("Settings", {
					key = "err_settings_btn",
					variant = "quiet",
					icon = "sliders",
					actions = { click = "open_settings" },
				}),
			})
		)
	elseif #state.prs == 0 then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "pr_empty",
				icon = "inbox",
				title = "No pull requests",
				text = "No pull requests match the current filter.",
				grow = 1,
			}, {
				ui.button("Reset Filters", {
					key = "reset_btn",
					variant = "primary",
					actions = { click = "reset_filters" },
				}),
				ui.button("Switch Repo", {
					key = "empty_switch_btn",
					icon = "folder",
					actions = { click = "open_switcher" },
				}),
			})
		)
	else
		local show_repo = state.context.kind ~= "project"
		local cols: { any } = {
			{ id = "number", head = "PR", align = "end", mono = true, priority = 8, sortable = true },
			{ id = "title", head = "Title", grow = 1, truncate = "end", priority = 10 },
		}
		if show_repo then
			table.insert(cols, { id = "repo", head = "Repo", truncate = "middle", priority = 5 })
		end
		table.insert(cols, { id = "author", head = "Author", priority = 6 })
		table.insert(cols, { id = "branch", head = "Branch", mono = true, truncate = "middle", priority = 3 })
		table.insert(cols, { id = "status", head = "Status", priority = 7 })
		table.insert(cols, { id = "notes", head = "Notes", align = "end", mono = true, priority = 4, sortable = true })
		table.insert(
			cols,
			{ id = "updated", head = "Updated", align = "end", mono = true, priority = 9, sortable = true }
		)

		local rows = table.create(#state.prs)
		for i, pr in state.prs do
			local author_name = if type(pr.user) == "table"
				then ("@" .. tostring(pr.user.login or pr.user.username or pr.user.full_name or ""))
				else "—"
			local branch_str = "—"
			if type(pr.head_ref) == "string" and pr.head_ref ~= "" then
				branch_str = pr.head_ref
				if type(pr.base_ref) == "string" and pr.base_ref ~= "" then
					branch_str = branch_str .. " → " .. pr.base_ref
				end
			end
			local cells: { [string]: any } = {
				number = "#" .. tostring(pr.number or ""),
				title = tostring(pr.title or "(untitled)"),
				author = author_name,
				branch = branch_str,
				status = pr_status_cell(pr),
				notes = tostring(pr.comments or 0),
				updated = url.format_age(pr.updated_at, now_unix),
			}
			if show_repo then
				cells.repo = tostring(pr.repo_path or "—")
			end
			rows[i] = {
				id = state_mod.pr_key(pr),
				menu = { "Open PR", "Copy URL", "Open in Browser" },
				cells = cells,
			}
		end

		local table_sort = {
			col = if state.sort.col == "comments" then "notes" else state.sort.col,
			dir = state.sort.dir,
		}

		table.insert(
			main_children,
			ui.node("table", {
				key = "pr_table",
				selectable = true,
				selected = state.selected_pr_key,
				sort = table_sort,
				cols = cols,
				rows = rows,
			})
		)

		if state.total ~= nil then
			table.insert(
				main_children,
				ui.node("pager", {
					key = "pr_pager",
					variant = "range",
					page = state.page,
					total = state.total,
					size = 25,
					label = "pull requests",
					loading = state.list_loading,
				})
			)
		else
			local has_prev = (state.prev_page ~= nil) or (state.page > 1)
			local has_next = (state.next_page ~= nil)
			table.insert(
				main_children,
				ui.node("row", { key = "pr_pager", justify = "between", align = "center" }, {
					ui.text({ ui.span("Page " .. tostring(state.page) .. " · " .. tostring(#state.prs) .. " shown", "muted") }),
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

	local dock = ui.col({
		ui.text({
			ui.span("Tab", "key"),
			ui.span(" section · ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" move · ", "muted"),
			ui.span("Enter", "key"),
			ui.span(" open · ", "muted"),
			ui.span("/", "key"),
			ui.span(" search · ", "muted"),
			ui.span("1-4", "key"),
			ui.span(" state · ", "muted"),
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

return M
