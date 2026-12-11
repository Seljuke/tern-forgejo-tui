--!strict
-- Native TSP views for Forgejo Issues (list and detail).

local state_mod = require("./state")
local url = require("./url")
local view_detail = require("./view_detail")
local view_list = require("./view_list")

local M = {}

local function format_labels_text(labels: any): string
	if type(labels) ~= "table" or #labels == 0 then
		return "—"
	end
	local out: { string } = {}
	for i = 1, math.min(#labels, 4) do
		local item = labels[i]
		local name = if type(item) == "table" and type(item.name) == "string"
			then item.name
			elseif type(item) == "string" then item
			else nil
		if name ~= nil and name ~= "" then
			table.insert(out, name)
		end
	end
	if #out == 0 then
		return "—"
	end
	if #labels > 4 then
		table.insert(out, "+" .. tostring(#labels - 4))
	end
	return table.concat(out, ", ")
end

function M.render_list(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local iss = state.issues
	local now_unix = os.time()
	local chrome = view_list.render_chrome(state, { title = "Forgejo", busy = iss.loading })

	local toolbar = ui.node("row", { key = "issue_toolbar", gap = "sm", align = "center", wrap = true }, {
		ui.node("tabs", {
			key = "issue_state_tabs",
			variant = "segmented",
			active = iss.state_filter,
			items = {
				{ id = "open", label = "Open" },
				{ id = "closed", label = "Closed" },
				{ id = "all", label = "All" },
			},
		}),
		ui.node("tabs", {
			key = "issue_scope_tabs",
			variant = "segmented",
			active = iss.scope_filter,
			items = {
				{ id = "all", label = "Everyone" },
				{ id = "assigned_to_me", label = "Assigned" },
				{ id = "created_by_me", label = "Created" },
			},
		}),
		ui.node("input", {
			key = "issue_search",
			text = iss.search.text,
			cursor = iss.search.cursor,
			anchor = iss.search.anchor,
			icon = "search",
			clear = true,
			keys = { "/" },
			placeholder = "Search issues (/)…",
			grow = 1,
		}),
		ui.button("New Issue", {
			key = "new_issue_btn",
			variant = "primary",
			icon = "plus",
			keys = { "n" },
			disabled = if state.context.kind ~= "project" then "Select a repository to create an issue" else false,
			actions = { click = "open_create_issue" },
		}),
	})

	local main_children: { any } = { chrome[1], chrome[2], toolbar }

	if iss.loading and #iss.items == 0 and iss.error == nil then
		table.insert(
			main_children,
			ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
				ui.node("spinner", { key = "spin", style = "dots", label = "Loading issues…" }),
			})
		)
	elseif iss.error ~= nil then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "issue_error",
				tone = "error",
				icon = "warn",
				title = "Could not load issues",
				text = tostring(iss.error),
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
	elseif #iss.items == 0 then
		local empty_actions: { any } = {
			ui.button("Reset Filters", {
				key = "reset_btn",
				actions = { click = "reset_filters" },
			}),
		}
		if state.context.kind == "project" then
			table.insert(
				empty_actions,
				ui.button("New Issue", {
					key = "empty_new_btn",
					variant = "primary",
					icon = "plus",
					actions = { click = "open_create_issue" },
				})
			)
		end
		table.insert(
			main_children,
			ui.node("empty", {
				key = "issue_empty",
				icon = "inbox",
				title = "No issues",
				text = "No issues match the current filter.",
				grow = 1,
			}, empty_actions)
		)
	else
		local show_repo = state.context.kind ~= "project"
		local cols: { any } = {
			{ id = "number", head = "Issue", align = "end", mono = true, priority = 8, sortable = true },
			{ id = "title", head = "Title", grow = 1, truncate = "end", priority = 10 },
		}
		if show_repo then
			table.insert(cols, { id = "repo", head = "Repo", truncate = "middle", priority = 5 })
		end
		table.insert(cols, { id = "author", head = "Author", priority = 6 })
		table.insert(cols, { id = "labels", head = "Labels", truncate = "end", priority = 4 })
		table.insert(cols, { id = "status", head = "Status", priority = 7 })
		table.insert(cols, { id = "notes", head = "Notes", align = "end", mono = true, priority = 3, sortable = true })
		table.insert(
			cols,
			{ id = "updated", head = "Updated", align = "end", mono = true, priority = 9, sortable = true }
		)

		local rows = table.create(#iss.items)
		for i, it in iss.items do
			local author_name = if type(it.user) == "table"
				then ("@" .. tostring(it.user.login or it.user.username or it.user.full_name or ""))
				else "—"
			local status_cell = if it.state == "closed"
				then { text = "Closed", dot = "error" }
				else { text = "Open", dot = "success" }
			local cells: { [string]: any } = {
				number = "#" .. tostring(it.number or ""),
				title = tostring(it.title or "(untitled)"),
				author = author_name,
				labels = format_labels_text(it.labels),
				status = status_cell,
				notes = tostring(it.comments or 0),
				updated = url.format_age(it.updated_at or it.created_at, now_unix),
			}
			if show_repo then
				cells.repo = tostring(it.repo_path or "—")
			end
			rows[i] = {
				id = state_mod.issue_key(it),
				menu = { "Open Issue", "Copy URL", "Open in Browser" },
				cells = cells,
			}
		end

		local table_sort = {
			col = if iss.sort.col == "comments" then "notes" else iss.sort.col,
			dir = iss.sort.dir,
		}

		table.insert(
			main_children,
			ui.node("table", {
				key = "issue_table",
				selectable = true,
				selected = iss.selected_key,
				sort = table_sort,
				cols = cols,
				rows = rows,
			})
		)

		if iss.total ~= nil then
			table.insert(
				main_children,
				ui.node("pager", {
					key = "issue_pager",
					variant = "range",
					page = iss.page,
					total = iss.total,
					size = 25,
					label = "issues",
					loading = iss.loading,
				})
			)
		else
			local has_prev = (iss.prev_page ~= nil) or (iss.page > 1)
			local has_next = (iss.next_page ~= nil)
			table.insert(
				main_children,
				ui.node("row", { key = "issue_pager", justify = "between", align = "center" }, {
					ui.text({ ui.span("Page " .. tostring(iss.page) .. " · " .. tostring(#iss.items) .. " shown", "muted") }),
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
			ui.span("n", "key"),
			ui.span(" new · ", "muted"),
			ui.span("/", "key"),
			ui.span(" search · ", "muted"),
			ui.span("1-3", "key"),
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

function M.render_detail(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local idet = state.issue_detail
	local now_unix = os.time()

	if idet == nil then
		return { main = ui.col({}), dock = ui.col({}) }
	end

	local issue = if idet.issue.status == "ok" then idet.issue.data else nil
	local has_url = type(issue) == "table" and type(issue.html_url) == "string" and issue.html_url ~= ""

	local nav = ui.node("row", { key = "issue_nav", gap = "sm", align = "center", wrap = true }, {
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
				{ id = "host", label = idet.host, icon = "globe" },
				{ id = "project", label = idet.repo_path, icon = "folder" },
				{ id = "issue", label = "#" .. tostring(idet.number) },
			},
		}),
		ui.button("Refresh", {
			key = "refresh_btn",
			icon = "repeat",
			size = "sm",
			keys = { "r" },
			busy = idet.issue.status == "loading" or idet.issue.refreshing == true,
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
			ui.span("c", "key"),
			ui.span(" comment · ", "muted"),
			ui.span("⇧X", "key"),
			ui.span(" close/reopen · ", "muted"),
			ui.span("s", "key"),
			ui.span(" system events · ", "muted"),
			ui.span("y", "key"),
			ui.span(" copy · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh", "muted"),
		}),
	})

	if idet.issue.status == "loading" or idet.issue.status == "idle" then
		return {
			main = ui.col({
				nav,
				ui.text({ ui.span("#" .. tostring(idet.number) .. " · Loading…", "title") }),
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading issue #" .. tostring(idet.number) .. "…" }),
				}),
			}),
			dock = dock,
		}
	end

	if idet.issue.status == "error" or issue == nil then
		return {
			main = ui.col({
				nav,
				ui.node("empty", {
					key = "issue_err",
					tone = "error",
					icon = "warn",
					title = "Could not load #" .. tostring(idet.number),
					text = tostring(idet.issue.error or "Unknown error"),
					grow = 1,
				}, {
					ui.button("Retry", { key = "retry", variant = "primary", icon = "repeat", actions = { click = "refresh" } }),
					ui.button("Back", { key = "back", icon = "back", actions = { click = "back" } }),
				}),
			}),
			dock = dock,
		}
	end

	local is_closed = issue.state == "closed"
	local author_txt = if type(issue.user) == "table"
		then ("@" .. tostring(issue.user.login or issue.user.username or "user"))
		else "unknown"

	local meta_children: { any } = {
		ui.node("badge", {
			key = "st_badge",
			text = if is_closed then "Closed" else "Open",
			tone = if is_closed then "error" else "success",
		}),
		ui.text({
			ui.span(author_txt, "strong"),
			ui.span(" · updated " .. url.format_age(issue.updated_at or issue.created_at, now_unix), "muted"),
		}),
	}
	local labels = if type(issue.labels) == "table" then issue.labels else {}
	for i = 1, math.min(#labels, 6) do
		local lbl = labels[i]
		local lname = if type(lbl) == "table" and type(lbl.name) == "string"
			then lbl.name
			elseif type(lbl) == "string" then lbl
			else nil
		if lname ~= nil and lname ~= "" then
			table.insert(meta_children, ui.node("badge", { key = "lbl_" .. tostring(i), text = lname, tone = "neutral" }))
		end
	end

	local mut = state.mutating
	local action_bar = ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
		ui.button("Comment", {
			key = "comment_btn",
			variant = "primary",
			icon = "message",
			keys = { "c" },
			disabled = mut ~= nil,
			actions = { click = "open_comment" },
		}),
		ui.button(if is_closed then "Reopen" else "Close", {
			key = "close_btn",
			variant = if is_closed then "default" else "danger",
			icon = if is_closed then "repeat" else "x",
			keys = { "shift", "x" },
			busy = mut ~= nil and (mut.kind == "close_issue" or mut.kind == "reopen_issue"),
			disabled = mut ~= nil,
			actions = { click = "open_close_reopen" },
		}),
	})

	local milestone_txt = if type(issue.milestone) == "table" and type(issue.milestone.title) == "string"
		then issue.milestone.title
		else "None"

	local summary_kv = ui.kv({
		{ "State", if is_closed then "Closed" else "Open" },
		{ "Author", author_txt },
		{ "Assignees", view_detail.safe_user_list(issue.assignees) },
		{ "Labels", format_labels_text(issue.labels) },
		{ "Milestone", milestone_txt },
		{ "Created", url.format_age(issue.created_at, now_unix) },
		{ "Updated", url.format_age(issue.updated_at, now_unix) },
	})
	summary_kv.p = summary_kv.p or {}
	summary_kv.p.key = "kv"

	local desc_raw = tostring(issue.body or "")
	local desc_body: any
	if desc_raw == "" then
		desc_body = ui.text({ ui.span("No description provided.", "muted") })
		desc_body.p = desc_body.p or {}
		desc_body.p.key = "empty_desc"
	else
		desc_body = ui.md(url.strip_remote_images(desc_raw), { run = false })
		desc_body.p = desc_body.p or {}
		desc_body.p.key = "desc_md"
	end

	local children: { any } = {
		nav,
		ui.text({ ui.span("#" .. tostring(idet.number) .. " · " .. tostring(issue.title or ""), "title") }),
		ui.node("row", { key = "meta_row", gap = "sm", align = "center", wrap = true }, meta_children),
		action_bar,
		ui.node("card", { key = "summary_card", head = "Summary", icon = "info" }, { summary_kv }),
		ui.node("card", { key = "desc_card", head = "Description", icon = "doc", collapsible = true }, { desc_body }),
		ui.node("row", { key = "issue_disc_bar", gap = "sm", align = "center", wrap = true }, {
			ui.text({ ui.span("Timeline", "strong") }),
			ui.node("switch", {
				key = "sys_switch",
				variant = "compact",
				label = "System events",
				on = idet.show_system_notes,
			}),
			ui.button("+ Comment", {
				key = "new_comment_btn",
				size = "sm",
				icon = "message",
				keys = { "c" },
				actions = { click = "open_comment" },
			}),
		}),
	}

	if idet.timeline.status == "loading" then
		table.insert(children, ui.node("spinner", { key = "tl_spin", style = "dots", label = "Loading timeline…" }))
	elseif idet.timeline.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "tl_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load timeline",
				text = tostring(idet.timeline.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "quiet", size = "sm", actions = { click = "refresh" } }),
			})
		)
	else
		local items = if idet.timeline.status == "ok" and idet.timeline.data ~= nil then (idet.timeline.data.items or {}) else {}
		local shown = 0
		local used_keys: { [string]: boolean } = {}
		for idx, ev in items do
			if not ev.is_system or idet.show_system_notes then
				shown += 1
				local base_key = "tl_" .. view_detail.sanitize_key(ev.id or idx)
				local ckey = if used_keys[base_key] then (base_key .. "_" .. tostring(idx)) else base_key
				used_keys[ckey] = true
				if ev.is_system then
					table.insert(children, view_detail.render_system_event(ui, ev, ckey, idet.host, now_unix))
				else
					table.insert(children, view_detail.render_comment_card(ui, ev, ckey, now_unix))
				end
			end
		end

		if shown == 0 then
			table.insert(
				children,
				ui.node("empty", {
					key = "tl_empty",
					variant = "inline",
					frame = true,
					icon = "message",
					text = "No comments yet.",
				})
			)
		end

		if idet.timeline.data ~= nil and idet.timeline.data.has_more == true then
			table.insert(
				children,
				ui.node("row", { key = "tl_more", role = "forgejo.section-notice" }, {
					ui.text({
						ui.span(
							"Showing first " .. tostring(#items) .. " timeline items; more available in Forgejo.",
							"muted"
						),
					}),
				})
			)
		end
	end

	return {
		main = ui.col(children),
		dock = dock,
	}
end

return M
