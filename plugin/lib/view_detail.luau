--!strict
-- Native TSP view for the Pull Request Detail screen (Overview, Changes, Commits, Actions).

local diff = require("./diff")
local state_mod = require("./state")
local url = require("./url")
local view_list = require("./view_list")

local M = {}

local MAX_ALL_FILES_COUNT = 100
local MAX_ALL_FILES_BYTES = 524288 -- 512 KiB cumulative rendered diff bytes cap

function M.sanitize_key(raw: any): string
	local s = tostring(raw or "item")
	return (string.gsub(s, "[^A-Za-z0-9_%-]", "_"))
end
local sanitize_key = M.sanitize_key

function M.safe_user_list(users: any): string
	if type(users) ~= "table" or #users == 0 then
		return "None"
	end
	local names: { string } = {}
	for i = 1, #users do
		local u = users[i]
		if type(u) == "table" then
			local n = u.login or u.username or u.full_name
			if type(n) == "string" and n ~= "" then
				table.insert(names, "@" .. n)
			end
		end
	end
	if #names == 0 then
		return "None"
	end
	return table.concat(names, ", ")
end
local safe_user_list = M.safe_user_list

local function is_binary_diff(file: any): boolean
	if type(file) ~= "table" then
		return false
	end
	local d = file.diff
	if type(d) ~= "string" then
		return false
	end
	-- split_unified_diff starts a binary file's chunk at its marker line; elsewhere the words are content.
	return string.sub(d, 1, 13) == "Binary files " or string.sub(d, 1, 16) == "GIT binary patch"
end

-- Flat chronological comment card (Forgejo PR/Issue general comments are unthreaded).
function M.render_comment_card(
	ui: any,
	comment: any,
	card_key: string,
	now_unix: number
): any
	local author_name = if type(comment.user) == "table"
		then ("@" .. tostring(comment.user.login or comment.user.username or "user"))
		else "Comment"
	local age = url.format_age(comment.created_at, now_unix)
	local head_spans: { any } = { ui.span(author_name, "strong") }
	if comment.type == "review" then
		table.insert(head_spans, ui.span(" · Review", "accent"))
	end
	local md_node = ui.md(comment.body, { run = false })
	md_node.p = md_node.p or {}
	md_node.p.key = "body"
	return ui.node("card", {
		key = card_key,
		head = head_spans,
		meta = if age ~= "" then age else nil,
	}, { md_node })
end

-- Inline review comment thread grouped by (path, new_position, old_position).
function M.render_inline_thread_card(
	ui: any,
	thread: any,
	parent_id: string,
	card_key: string,
	now_unix: number,
	mutating: any,
	show_jump_badge: boolean,
	role_override: string?
): any
	local comments = if type(thread.comments) == "table" then thread.comments else {}
	local first = comments[1]
	local card_id = parent_id .. "." .. card_key

	local author_name = if type(first) == "table" and type(first.user) == "table"
		then ("@" .. tostring(first.user.login or first.user.username or "reviewer"))
		else "Review thread"
	local age = if type(first) == "table" then url.format_age(first.created_at, now_unix) else ""

	local new_pos = tonumber(thread.new_position) or 0
	local old_pos = tonumber(thread.old_position) or 0
	local line_num = if new_pos > 0 then new_pos else old_pos
	local line_tag = if new_pos > 0
		then ("New L" .. tostring(new_pos))
		elseif old_pos > 0 then ("Old L" .. tostring(old_pos))
		else "File"

	local head_spans: { any } = {
		ui.span(author_name, "strong"),
		ui.span(" · " .. line_tag, "mono muted"),
	}
	if thread.resolved == true then
		local by = if type(thread.resolver) == "table" and type(thread.resolver.login) == "string"
			then (" by @" .. thread.resolver.login)
			else ""
		table.insert(head_spans, ui.span(" · Resolved" .. by, "success"))
	end

	local end_buttons: { any } = {}
	if show_jump_badge and type(thread.path) == "string" and thread.path ~= "" then
		local label = if line_num > 0 then (thread.path .. ":" .. tostring(line_num)) else thread.path
		table.insert(
			end_buttons,
			ui.node("badge", {
				key = "jump",
				text = label,
				tone = "info",
				actions = { click = "jump_file=" .. thread.path },
			})
		)
	end

	if type(thread.id) == "string" and thread.id ~= "" then
		table.insert(
			end_buttons,
			ui.button("Reply", {
				key = "reply_btn",
				size = "sm",
				variant = "quiet",
				icon = "message",
				disabled = mutating ~= nil,
				actions = { click = "reply_thread=" .. thread.id },
			})
		)
	end

	local card_children: { any } = {}
	local end_id: string? = nil
	if #end_buttons > 0 then
		end_id = card_id .. ".end"
		table.insert(card_children, ui.node("row", { key = "end", gap = "xs", align = "center" }, end_buttons))
	end

	for idx, c in comments do
		if type(c) == "table" then
			if idx > 1 then
				local na = if type(c.user) == "table"
					then ("@" .. tostring(c.user.login or c.user.username or "user"))
					else "user"
				local nage = url.format_age(c.created_at, now_unix)
				table.insert(
					card_children,
					ui.node("rule", {
						key = "sep_" .. tostring(idx),
						label = { ui.span(na, "strong"), ui.span(" · " .. nage, "muted") },
					})
				)
			end
			local md_node = ui.md(c.body, { run = false })
			md_node.p = md_node.p or {}
			md_node.p.key = "c_" .. tostring(c.id or idx)
			table.insert(card_children, md_node)
		end
	end

	return ui.node("card", {
		key = card_key,
		head = head_spans,
		meta = if age ~= "" then age else nil,
		tone = if thread.resolved == true then "success" else "warning",
		role = role_override,
		["end"] = end_id,
	}, card_children)
end

function M.render_system_event(ui: any, ev: any, ckey: string, now_unix: number): any
	local na = if type(ev) == "table" and type(ev.user) == "table"
		then ("@" .. tostring(ev.user.login or ev.user.username or "system"))
		else "system"
	local age_txt = if type(ev) == "table" then url.format_age(ev.created_at, now_unix) else ""
	local age_suffix = if age_txt ~= "" then (" · " .. age_txt) else ""
	local formatted = ev.note

	if not ev.note_is_rich then
		return ui.node("row", { key = ckey, role = "forgejo.system-note", gap = "xs" }, {
			ui.text({
				ui.span(na .. " ", "muted"),
				ui.span(formatted, "muted"),
				ui.span(age_suffix, "muted"),
			}),
		})
	end

	local md_node = ui.md(na .. " " .. formatted .. age_suffix, { run = false })
	md_node.p = md_node.p or {}
	md_node.p.key = "md"
	return ui.node("col", { key = ckey, role = "forgejo.system-note", gap = "xs" }, { md_node })
end

local function format_commit_status_summary(cs: any): any
	if cs.status == "loading" then
		return "Loading…"
	elseif cs.status == "error" then
		return "Unavailable"
	elseif cs.status ~= "ok" or type(cs.data) ~= "table" then
		return "None"
	end
	local statuses = cs.data.statuses or {}
	local overall = string.lower(tostring(cs.data.state or ""))
	if #statuses == 0 and overall == "" then
		return "None"
	end
	local tone, lbl = view_list.actions_dot(overall)
	local count_txt = if #statuses > 0 then (" (" .. tostring(#statuses) .. " checks)") else ""
	return {
		tern.ui.span(lbl, tone),
		tern.ui.span(count_txt, "muted"),
	}
end

local function render_overview_tab(ui: any, state: any, d: any, pr: any, now_unix: number): any
	local children: { any } = {}

	local reviews_summary = "None"
	if d.reviews.status == "loading" then
		reviews_summary = "Loading…"
	elseif d.reviews.status == "error" then
		reviews_summary = "Unavailable"
	elseif d.reviews.status == "ok" then
		local ap = state_mod.approve_state(pr, d.reviews.data, state.user)
		local parts: { string } = {}
		if #ap.approvers > 0 then
			table.insert(parts, "Approved: " .. table.concat(ap.approvers, ", "))
		end
		if #ap.change_requesters > 0 then
			table.insert(parts, "Changes requested: " .. table.concat(ap.change_requesters, ", "))
		end
		if #parts > 0 then
			reviews_summary = table.concat(parts, " · ")
		end
	end

	local mergeable_text = if pr.merged == true
		then "Merged"
		elseif pr.mergeable == true then "Mergeable"
		elseif pr.mergeable == false then "Conflicts"
		else "Checking…"

	local kv_items = {
		{ "Reviews", reviews_summary },
		{ "Requested", safe_user_list(pr.requested_reviewers) },
		{ "Assignees", safe_user_list(pr.assignees) },
		{ "Mergeable", mergeable_text },
		{ "Checks", format_commit_status_summary(d.commit_status) },
		{
			"Branches",
			{
				ui.span(tostring(pr.head_ref or "—"), "mono"),
				ui.span(" → ", "muted"),
				ui.span(tostring(pr.base_ref or "—"), "mono"),
			},
		},
	}

	local summary_kv = ui.kv(kv_items)
	summary_kv.p = summary_kv.p or {}
	summary_kv.p.key = "kv"

	table.insert(
		children,
		ui.node("card", {
			key = "summary_card",
			head = "Summary",
			icon = "info",
			["end"] = "main.tab_overview.summary_card.view_actions_btn",
		}, {
			ui.button("View Actions", {
				key = "view_actions_btn",
				size = "sm",
				variant = "quiet",
				icon = "activity",
				actions = { click = "view_actions" },
			}),
			summary_kv,
		})
	)

	-- Description card (safe Markdown: body sanitized on arrival + run = false)
	local desc_raw = tostring(pr.body or "")
	local desc_body: any
	if desc_raw == "" then
		desc_body = ui.text({ ui.span("No description provided.", "muted") })
		desc_body.p = desc_body.p or {}
		desc_body.p.key = "empty_desc"
	else
		desc_body = ui.md(desc_raw, { run = false })
		desc_body.p = desc_body.p or {}
		desc_body.p.key = "desc_md"
	end
	table.insert(
		children,
		ui.node("card", {
			key = "desc_card",
			head = "Description",
			icon = "doc",
			collapsible = true,
		}, { desc_body })
	)

	-- Activity & Discussions bar
	local inline_threads = if d.reviews.status == "ok" and d.reviews.data ~= nil
		then (d.reviews.data.inline_threads or {})
		else {}
	table.insert(children, ui.node("row", { key = "disc_bar", gap = "sm", align = "center", wrap = true }, {
		ui.text({ ui.span("Activity & Discussions", "strong") }),
		if #inline_threads > 0
			then ui.node("badge", {
				key = "inline_badge",
				text = tostring(#inline_threads) .. " inline",
				tone = "info",
			})
			else ui.text({ ui.span("", "muted") }),
		ui.node("switch", {
			key = "sys_switch",
			variant = "compact",
			label = "System events",
			on = d.show_system_notes,
		}),
		ui.button("+ Comment", {
			key = "new_comment_btn",
			size = "sm",
			icon = "message",
			keys = { "c" },
			actions = { click = "open_comment" },
		}),
	}))

	if d.timeline.status == "loading" then
		table.insert(children, ui.node("spinner", { key = "tl_spin", style = "dots", label = "Loading activity…" }))
	elseif d.timeline.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "tl_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load timeline",
				text = tostring(d.timeline.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "quiet", size = "sm", actions = { click = "refresh" } }),
			})
		)
	else
		-- Merge timeline items and inline review threads chronologically.
		local entries: { { ts: number, order: number, kind: string, item: any } } = {}
		local seq = 0
		local tl_items = if d.timeline.status == "ok" and d.timeline.data ~= nil then (d.timeline.data.items or {}) else {}
		for _, ev in tl_items do
			if not ev.is_system or d.show_system_notes then
				seq += 1
				table.insert(entries, {
					ts = url.parse_iso_utc(ev.created_at) or 0,
					order = seq,
					kind = if ev.is_system then "system" else "comment",
					item = ev,
				})
			end
		end
		for _, th in inline_threads do
			seq += 1
			table.insert(entries, {
				ts = url.parse_iso_utc(th.created_at) or 0,
				order = seq,
				kind = "inline",
				item = th,
			})
		end
		table.sort(entries, function(a, b)
			if a.ts ~= b.ts then
				return a.ts < b.ts
			end
			return a.order < b.order
		end)

		local used_keys: { [string]: boolean } = {}
		for idx, e in entries do
			local base_key = if e.kind == "inline"
				then ("th_" .. sanitize_key(e.item.id or idx))
				else ("tl_" .. sanitize_key(e.item.id or idx))
			local ckey = if used_keys[base_key] then (base_key .. "_" .. tostring(idx)) else base_key
			used_keys[ckey] = true
			if e.kind == "system" then
				table.insert(children, M.render_system_event(ui, e.item, ckey, now_unix))
			elseif e.kind == "inline" then
				table.insert(
					children,
					M.render_inline_thread_card(
						ui,
						e.item,
						"main.tab_overview",
						ckey,
						now_unix,
						state.mutating,
						true,
						"forgejo.inline-thread"
					)
				)
			else
				table.insert(children, M.render_comment_card(ui, e.item, ckey, now_unix))
			end
		end

		if #entries == 0 then
			table.insert(
				children,
				ui.node("empty", {
					key = "tl_empty",
					variant = "inline",
					frame = true,
					icon = "message",
					text = "No comments or review discussions yet.",
				})
			)
		end

		if d.reviews.data ~= nil and d.reviews.data.incomplete == true then
			table.insert(
				children,
				view_list.missing_notice(ui, "rv_more", "Some reviews or inline comments are missing here; see Forgejo for all.")
			)
		end

		if d.timeline.data ~= nil and d.timeline.data.has_more == true then
			table.insert(
				children,
				view_list.missing_notice(
					ui,
					"tl_more",
					"Showing first " .. tostring(#tl_items) .. " timeline items; more available in Forgejo."
				)
			)
		end
	end

	return ui.node("col", { key = "tab_overview", gap = "sm" }, children)
end

local function matching_inline_threads(d: any, file: any): { any }
	local out = {}
	if d.reviews.status ~= "ok" or d.reviews.data == nil then
		return out
	end
	local new_p = file.new_path
	local old_p = file.old_path
	for _, th in d.reviews.data.inline_threads or {} do
		if th.path == new_p or th.path == old_p then
			table.insert(out, th)
		end
	end
	table.sort(out, function(a, b)
		local la = if (a.new_position or 0) > 0 then a.new_position else (a.old_position or 0)
		local lb = if (b.new_position or 0) > 0 then b.new_position else (b.old_position or 0)
		return la < lb
	end)
	return out
end

local function render_file_diff_body(ui: any, file: any, state: any, diff_key: string): any
	local dtext = file.diff
	if is_binary_diff(file) then
		return ui.node("empty", {
			key = diff_key,
			variant = "inline",
			frame = true,
			icon = "binary",
			title = "Binary file",
			text = "Diff preview is not available for binary files.",
		})
	end
	if type(dtext) ~= "string" or dtext == "" then
		return ui.node("empty", {
			key = diff_key,
			variant = "inline",
			frame = true,
			icon = "file",
			title = "No textual diff",
			text = if file.renamed_file then "File renamed without content changes." else "Empty file change.",
		})
	end
	if #dtext > diff.MAX_DIFF_BYTES then
		return ui.node("empty", {
			key = diff_key,
			variant = "inline",
			frame = true,
			icon = "warn",
			title = "Diff too large to render inline",
			text = string.format("File diff is %.1f KiB (limit 256 KiB).", #dtext / 1024),
		})
	end
	return ui.node("diff", {
		key = diff_key,
		text = dtext,
		path = file.new_path or file.old_path,
		mode = state.diff_mode,
		wrap = state.diff_wrap,
	})
end

local function file_status_icon(file: any): (string, string?)
	if file.new_file == true then
		return "file-plus", "success"
	elseif file.deleted_file == true then
		return "trash", "error"
	elseif file.renamed_file == true then
		return "forward", "info"
	end
	return "diff", nil
end

local function render_changes_tab(ui: any, state: any, d: any, cx: any, now_unix: number): any
	if d.diff_snapshot.status == "loading" or d.diff_snapshot.status == "idle" then
		return ui.node("col", { key = "tab_changes", align = "center", justify = "center", grow = 1 }, {
			ui.node("spinner", { key = "spin", style = "dots", label = "Loading diff snapshot…" }),
		})
	elseif d.diff_snapshot.status == "error" then
		return ui.node("col", { key = "tab_changes", gap = "sm" }, {
			ui.node("empty", {
				key = "diff_err",
				tone = "error",
				icon = "warn",
				title = "Could not load changes",
				text = tostring(d.diff_snapshot.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "primary", actions = { click = "refresh" } }),
			}),
		})
	end

	local ds = d.diff_snapshot.data or { files = {}, can_inline_comment = false }
	local files = ds.files or {}

	local total_add = 0
	local total_del = 0
	local file_stats = table.create(#files)
	for i, f in files do
		local a, del_c = diff.parse_stats(f.diff)
		if a == 0 and del_c == 0 and ((f.additions or 0) > 0 or (f.deletions or 0) > 0) then
			a = f.additions or 0
			del_c = f.deletions or 0
		end
		total_add += a
		total_del += del_c
		file_stats[i] = { add = a, del = del_c }
	end

	local sel_file, sel_idx = state_mod.get_selected_file(d)
	local can_comment = (ds.can_inline_comment == true) and (sel_file ~= nil) and not is_binary_diff(sel_file)

	local toolbar = ui.node("row", { key = "toolbar", gap = "sm", align = "center", wrap = true }, {
		ui.text({
			ui.span(tostring(#files) .. " files ", "strong"),
			ui.span("+" .. tostring(total_add), "success mono"),
			ui.span(" ", "muted"),
			ui.span("-" .. tostring(total_del), "error mono"),
		}),
		ui.node("tabs", {
			key = "diff_mode",
			variant = "segmented",
			active = state.diff_mode,
			items = {
				{ id = "auto", label = "Auto" },
				{ id = "unified", label = "Unified" },
				{ id = "split", label = "Split" },
			},
		}),
		ui.node("switch", {
			key = "diff_wrap",
			variant = "compact",
			label = "Wrap",
			on = state.diff_wrap,
		}),
		ui.node("switch", {
			key = "all_files",
			variant = "compact",
			label = "All files",
			on = d.changes_all_files,
		}),
		ui.button("Comment on line", {
			key = "inline_comment_btn",
			size = "sm",
			icon = "message",
			keys = { "c" },
			disabled = if not can_comment then (ds.fallback_notice or "No commentable hunks in selected file") else false,
			actions = { click = "open_inline_comment" },
		}),
	})

	local tab_children: { any } = { toolbar }

	if type(ds.fallback_notice) == "string" and ds.fallback_notice ~= "" then
		table.insert(
			tab_children,
			ui.node("row", { key = "fallback_notice", role = "forgejo.section-notice" }, {
				ui.text({ ui.span(ds.fallback_notice, "warning") }),
			})
		)
	end

	if #files == 0 then
		table.insert(
			tab_children,
			ui.node("empty", {
				key = "no_files",
				icon = "diff",
				title = "No file changes",
				text = "This pull request has no diff entries.",
			})
		)
		return ui.node("col", { key = "tab_changes", gap = "sm" }, tab_children)
	end

	if d.changes_all_files then
		local rendered_bytes = 0
		local rendered_files = 0
		for i, f in files do
			if rendered_files >= MAX_ALL_FILES_COUNT then
				break
			end
			local fbytes = if type(f.diff) == "string" then #f.diff else 0
			if rendered_files > 0 and rendered_bytes + fbytes > MAX_ALL_FILES_BYTES then
				break
			end
			rendered_files += 1
			rendered_bytes += fbytes

			local st = file_stats[i]
			local icon, tone = file_status_icon(f)
			local title = if f.renamed_file and f.old_path ~= f.new_path
				then (tostring(f.old_path) .. " → " .. tostring(f.new_path))
				else tostring(f.new_path or f.old_path or ("file #" .. tostring(i)))
			local card_key = "all_f" .. tostring(i)
			local card_id = "main.tab_changes." .. card_key
			local card_children = { render_file_diff_body(ui, f, state, "diff_view") }
			local threads = matching_inline_threads(d, f)
			for tidx, th in threads do
				table.insert(
					card_children,
					M.render_inline_thread_card(
						ui,
						th,
						card_id,
						"th_" .. sanitize_key(th.id or tidx),
						now_unix,
						state.mutating,
						false,
						"forgejo.inline-thread"
					)
				)
			end
			table.insert(
				tab_children,
				ui.node("card", {
					key = card_key,
					head = {
						ui.span(title, "mono"),
						ui.span("  +" .. tostring(st.add), "success mono"),
						ui.span(" -" .. tostring(st.del), "error mono"),
					},
					icon = icon,
					tone = tone,
					collapsible = true,
				}, card_children)
			)
		end

		if rendered_files < #files then
			table.insert(
				tab_children,
				ui.node("row", { key = "all_files_cap", role = "forgejo.section-notice" }, {
					ui.text({
						ui.span(
							"Showing "
								.. tostring(rendered_files)
								.. " of "
								.. tostring(#files)
								.. " files (512 KiB / 100-file render budget). Switch off All files to inspect any file.",
							"muted"
						),
					}),
				})
			)
		end
		return ui.node("col", { key = "tab_changes", gap = "sm" }, tab_children)
	end

	-- Responsive split (cx.cols >= 65) or narrow stacked layout.
	local use_split = (cx ~= nil and type(cx.cols) == "number" and cx.cols >= 65)
	local list_full_id = if use_split then state_mod.IDS.DIFF_FILES_SPLIT else state_mod.IDS.DIFF_FILES_STACK
	local pane_full_id = if use_split then "main.tab_changes.changes_split.diff_pane" else "main.tab_changes.diff_pane"

	local item_nodes = table.create(#files)
	for i, f in files do
		local st = file_stats[i]
		local icon, tone = file_status_icon(f)
		local p = tostring(f.new_path or f.old_path or "")
		local threads = matching_inline_threads(d, f)
		local val = "+" .. tostring(st.add) .. " -" .. tostring(st.del)
		if #threads > 0 then
			val = val .. " · " .. tostring(#threads) .. "c"
		end
		item_nodes[i] = ui.node("item", {
			key = "f" .. tostring(i),
			label = p,
			detail = if f.renamed_file and f.old_path ~= f.new_path then ("from " .. tostring(f.old_path)) else nil,
			value = val,
			icon = icon,
			tone = tone,
		})
	end

	local selected_item_id = if sel_idx ~= nil then (list_full_id .. ".f" .. tostring(sel_idx)) else nil
	local files_list = ui.node("list", {
		key = "diff_files",
		selected = selected_item_id,
		max = { lines = if use_split then 28 else 10 },
		empty = "No changed files",
	}, item_nodes)

	local right_children: { any } = {}
	if sel_file ~= nil and sel_idx ~= nil then
		local st = file_stats[sel_idx] or { add = 0, del = 0 }
		local icon, tone = file_status_icon(sel_file)
		local head_title = if sel_file.renamed_file and sel_file.old_path ~= sel_file.new_path
			then (tostring(sel_file.old_path) .. " → " .. tostring(sel_file.new_path))
			else tostring(sel_file.new_path or sel_file.old_path or "")
		local fcard_id = pane_full_id .. ".file_card"

		table.insert(
			right_children,
			ui.node("card", {
				key = "file_card",
				head = {
					ui.span(head_title, "mono"),
					ui.span("  +" .. tostring(st.add), "success mono"),
					ui.span(" -" .. tostring(st.del), "error mono"),
				},
				icon = icon,
				tone = tone,
				["end"] = fcard_id .. ".inline_btn",
			}, {
				ui.button("+ Comment", {
					key = "inline_btn",
					size = "sm",
					variant = "quiet",
					icon = "message",
					disabled = if not can_comment then "Inline comments unavailable for this file" else false,
					actions = { click = "open_inline_comment" },
				}),
				render_file_diff_body(ui, sel_file, state, "diff_view"),
			})
		)

		local threads = matching_inline_threads(d, sel_file)
		for tidx, th in threads do
			table.insert(
				right_children,
				M.render_inline_thread_card(
					ui,
					th,
					pane_full_id,
					"inline_" .. sanitize_key(th.id or tidx),
					now_unix,
					state.mutating,
					false,
					"forgejo.inline-thread"
				)
			)
		end
	end

	local diff_pane = ui.node("col", { key = "diff_pane", gap = "sm" }, right_children)

	if use_split then
		table.insert(
			tab_children,
			ui.node("split", {
				key = "changes_split",
				role = "forgejo.changes-split",
				sizes = d.changes_split_sizes,
				min = { "20ch", "40ch" },
				grow = 1,
			}, { files_list, diff_pane })
		)
	else
		table.insert(tab_children, files_list)
		table.insert(tab_children, diff_pane)
	end

	return ui.node("col", { key = "tab_changes", gap = "sm", grow = 1 }, tab_children)
end

local function render_commits_tab(ui: any, d: any, now_unix: number): any
	if d.commits.status == "loading" or d.commits.status == "idle" then
		return ui.node("col", { key = "tab_commits", align = "center", justify = "center", grow = 1 }, {
			ui.node("spinner", { key = "spin", style = "dots", label = "Loading commits…" }),
		})
	elseif d.commits.status == "error" then
		return ui.node("col", { key = "tab_commits", gap = "sm" }, {
			ui.node("empty", {
				key = "err",
				tone = "error",
				icon = "warn",
				title = "Could not load commits",
				text = tostring(d.commits.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "primary", actions = { click = "refresh" } }),
			}),
		})
	end

	local commits = (d.commits.data and d.commits.data.items) or {}
	if #commits == 0 then
		return ui.node("col", { key = "tab_commits" }, {
			ui.node("empty", { key = "empty", icon = "commit", title = "No commits", text = "No commits found for this PR." }),
		})
	end

	local selected_commit = commits[1]
	if d.selected_commit_sha ~= nil then
		for _, c in commits do
			if c.sha == d.selected_commit_sha then
				selected_commit = c
				break
			end
		end
	else
		d.selected_commit_sha = commits[1].sha
	end

	local rows = table.create(#commits)
	for i, c in commits do
		rows[i] = {
			id = tostring(c.sha or i),
			menu = { "Copy SHA" },
			cells = {
				sha = tostring(c.short_sha or string.sub(tostring(c.sha or ""), 1, 8)),
				title = tostring(c.title or ""),
				author = tostring(c.author_name or ""),
				date = url.format_age(c.created_at, now_unix),
			},
		}
	end

	local children: { any } = {
		ui.node("table", {
			key = "commits_table",
			selectable = true,
			selected = d.selected_commit_sha,
			cols = {
				{ id = "sha", head = "SHA", mono = true, priority = 8 },
				{ id = "title", head = "Message", grow = 1, truncate = "end", priority = 10 },
				{ id = "author", head = "Author", priority = 6 },
				{ id = "date", head = "Date", align = "end", mono = true, priority = 7 },
			},
			rows = rows,
		}),
	}

	if d.commits.data.has_more == true then
		table.insert(
			children,
			view_list.missing_notice(ui, "cm_more", "Showing " .. tostring(#commits) .. " commits; more available in Forgejo.")
		)
	end

	if selected_commit ~= nil then
		local msg = tostring(selected_commit.message or selected_commit.title or "")
		local msg_code = ui.code(msg, nil, nil)
		msg_code.p = msg_code.p or {}
		msg_code.p.key = "msg"
		table.insert(
			children,
			ui.node("card", {
				key = "commit_msg_card",
				head = {
					ui.span(tostring(selected_commit.short_sha or ""), "mono strong"),
					ui.span(" · " .. tostring(selected_commit.author_name or ""), "muted"),
				},
				icon = "commit",
			}, { msg_code })
		)
	end

	return ui.node("col", { key = "tab_commits", gap = "sm" }, children)
end

local function render_actions_tab(ui: any, state: any, d: any, now_unix: number): any
	local children: { any } = {}

	-- Commit status checks summary list (always available on every Forgejo version).
	if d.commit_status.status == "ok" and type(d.commit_status.data) == "table" then
		local statuses = d.commit_status.data.statuses or {}
		if #statuses > 0 then
			local status_rows = table.create(#statuses)
			for i, st in statuses do
				local tone, lbl = view_list.actions_dot(st.status)
				status_rows[i] = {
					tostring(st.context or ("check #" .. tostring(i))),
					{
						ui.span(lbl, tone),
						if type(st.description) == "string" and st.description ~= ""
							then ui.span(" · " .. st.description, "muted")
							else ui.span("", "muted"),
					},
				}
			end
			local status_kv = ui.kv(status_rows)
			status_kv.p = status_kv.p or {}
			status_kv.p.key = "kv"
			table.insert(
				children,
				ui.node("card", {
					key = "commit_checks_card",
					head = "Commit Status Checks",
					icon = "check",
					collapsible = true,
				}, { status_kv })
			)
		end
	end

	if d.runs.status == "loading" or d.runs.status == "idle" then
		table.insert(children, ui.node("spinner", { key = "spin", style = "dots", label = "Loading Actions runs…" }))
		return ui.node("col", { key = "tab_actions", gap = "sm" }, children)
	elseif d.runs.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "err",
				tone = "error",
				icon = "warn",
				title = "Could not load Actions runs",
				text = tostring(d.runs.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "primary", actions = { click = "refresh" } }),
			})
		)
		return ui.node("col", { key = "tab_actions", gap = "sm" }, children)
	end

	local runs_data = d.runs.data or { items = {}, legacy_tasks = false }
	local runs = runs_data.items or {}
	local is_legacy = runs_data.legacy_tasks == true

	if is_legacy then
		table.insert(
			children,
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

	if #runs == 0 then
		table.insert(
			children,
			ui.node("empty", {
				key = "empty",
				icon = "activity",
				title = "No Actions runs",
				text = "No Forgejo Actions workflow runs found for this PR head commit.",
			})
		)
		return ui.node("col", { key = "tab_actions", gap = "sm" }, children)
	end

	if is_legacy then
		local trows = table.create(#runs)
		for i, r in runs do
			local tone, lbl = view_list.actions_dot(r.status)
			trows[i] = {
				id = tostring(r.id),
				cells = {
					number = "#" .. tostring(r.run_number or r.id),
					name = tostring(r.title or r.workflow_id or ""),
					status = { text = lbl, dot = tone },
					event = tostring(r.event or "—"),
					updated = url.format_age(r.updated_at, now_unix),
				},
			}
		end
		table.insert(
			children,
			ui.node("table", {
				key = "legacy_tasks_table",
				cols = {
					{ id = "number", head = "Run", align = "end", mono = true, priority = 8 },
					{ id = "name", head = "Workflow", grow = 1, truncate = "end", priority = 10 },
					{ id = "status", head = "Status", priority = 9 },
					{ id = "event", head = "Event", priority = 6 },
					{ id = "updated", head = "Updated", align = "end", mono = true, priority = 7 },
				},
				rows = trows,
			})
		)
		return ui.node("col", { key = "tab_actions", gap = "sm" }, children)
	end

	local options = table.create(#runs)
	for i, r in runs do
		local age = url.format_age(r.updated_at or r.created_at, now_unix)
		local wf = tostring(r.workflow_id or r.title or "")
		options[i] = {
			value = tostring(r.id),
			label = "#" .. tostring(r.run_number or r.id) .. " · " .. tostring(r.status or ""),
			detail = if age ~= "" then (wf .. " · " .. age) else wf,
		}
	end

	local sel_rid = d.selected_run_id or runs[1].id
	local rerun_busy = state.mutating ~= nil and state.mutating.kind == "rerun_run"

	local run_bar = ui.node("row", { key = "run_bar", justify = "between", align = "center", wrap = true }, {
		ui.node("select", {
			key = "action_run_select",
			variant = "field",
			label = "Run",
			value = tostring(sel_rid),
			options = options,
			open = d.run_select.open,
			active = d.run_select.active or tostring(sel_rid),
		}),
		ui.button("Rerun", {
			key = "rerun_btn",
			icon = "repeat",
			busy = rerun_busy,
			disabled = state.mutating ~= nil and not rerun_busy,
			actions = { click = "rerun_run" },
		}),
	})
	table.insert(children, run_bar)

	if d.jobs.status == "loading" or d.jobs.status == "idle" then
		table.insert(children, ui.node("spinner", { key = "jobs_spin", style = "dots", label = "Loading jobs…" }))
	elseif d.jobs.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "jobs_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load jobs",
				text = tostring(d.jobs.error or ""),
			})
		)
	else
		local jobs = (d.jobs.data and d.jobs.data.items) or {}
		local rows = table.create(#jobs)
		for i, j in jobs do
			local tone, lbl = view_list.actions_dot(j.status)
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
					status = { text = lbl, dot = tone },
					action = { button = { text = "Log", act = "view_log", icon = "terminal" } },
				},
			}
		end

		table.insert(
			children,
			ui.node("table", {
				key = "jobs_table",
				selectable = true,
				selected = if d.selected_job_id ~= nil then tostring(d.selected_job_id) else nil,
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
		if d.jobs.data ~= nil and d.jobs.data.has_more == true then
			table.insert(
				children,
				view_list.missing_notice(ui, "jobs_more", "Showing first " .. tostring(#jobs) .. " jobs; more available in Forgejo.")
			)
		end
	end

	return ui.node("col", { key = "tab_actions", gap = "sm" }, children)
end

function M.render(state: any, cx: any): { main: any, dock: any }
	local ui = tern.ui
	local d = state.detail
	local now_unix = os.time()

	if d == nil then
		return { main = ui.col({}), dock = ui.col({}) }
	end

	local pr = if d.pr.status == "ok" then d.pr.data else nil
	local has_url = type(pr) == "table" and type(pr.html_url) == "string" and pr.html_url ~= ""

	local nav = ui.node("row", { key = "nav", gap = "sm", align = "center", wrap = true }, {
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
				{ id = "host", label = d.host, icon = "globe" },
				{ id = "project", label = d.repo_path, icon = "folder" },
				{ id = "pr", label = "#" .. tostring(d.number) },
			},
		}),
		ui.button("Refresh", {
			key = "refresh_btn",
			icon = "repeat",
			size = "sm",
			keys = { "r" },
			busy = d.pr.status == "loading" or d.pr.refreshing == true,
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
			ui.span("1-4/Tab", "key"),
			ui.span(" tabs · ", "muted"),
			ui.span("a", "key"),
			ui.span(" approve · ", "muted"),
			ui.span("⇧A", "key"),
			ui.span(" review · ", "muted"),
			ui.span("c", "key"),
			ui.span(" comment · ", "muted"),
			ui.span("m", "key"),
			ui.span(" merge · ", "muted"),
			ui.span("d", "key"),
			ui.span(" wip · ", "muted"),
			ui.span("⇧X", "key"),
			ui.span(" close/reopen · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh", "muted"),
		}),
	})

	if d.pr.status == "loading" or d.pr.status == "idle" then
		return {
			main = ui.col({
				nav,
				ui.text({ ui.span("#" .. tostring(d.number) .. " · Loading…", "title") }),
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading pull request #" .. tostring(d.number) .. "…" }),
				}),
			}),
			dock = dock,
		}
	end

	if d.pr.status == "error" or pr == nil then
		return {
			main = ui.col({
				nav,
				ui.node("empty", {
					key = "pr_err",
					tone = "error",
					icon = "warn",
					title = "Could not load #" .. tostring(d.number),
					text = tostring(d.pr.error or "Unknown error"),
					grow = 1,
				}, {
					ui.button("Retry", { key = "retry", variant = "primary", icon = "repeat", actions = { click = "refresh" } }),
					ui.button("Back", { key = "back", icon = "back", actions = { click = "back" } }),
				}),
			}),
			dock = dock,
		}
	end

	local state_badge_text, state_badge_tone
	if pr.merged == true then
		state_badge_text, state_badge_tone = "Merged", "accent"
	elseif pr.state == "closed" then
		state_badge_text, state_badge_tone = "Closed", "error"
	elseif pr.draft == true then
		state_badge_text, state_badge_tone = "Draft", "muted"
	else
		state_badge_text, state_badge_tone = "Open", "success"
	end

	local author_txt = if type(pr.user) == "table"
		then ("@" .. tostring(pr.user.login or pr.user.username or "user"))
		else "unknown"
	local meta_row_children: { any } = {
		ui.node("badge", { key = "st_badge", text = state_badge_text, tone = state_badge_tone }),
		ui.text({
			ui.span(author_txt, "strong"),
			ui.span(" · updated " .. url.format_age(pr.updated_at, now_unix), "muted"),
		}),
		ui.button(tostring(pr.head_ref or "branch"), {
			key = "branch_btn",
			size = "sm",
			variant = "quiet",
			icon = "branch",
			title = "Copy source branch name",
			disabled = (pr.head_ref == nil or pr.head_ref == ""),
			actions = { click = "copy_branch" },
		}),
	}
	local labels = if type(pr.labels) == "table" then pr.labels else {}
	for i = 1, math.min(#labels, 6) do
		local lbl = labels[i]
		local lname = if type(lbl) == "table" and type(lbl.name) == "string"
			then lbl.name
			elseif type(lbl) == "string" then lbl
			else nil
		if lname ~= nil and lname ~= "" then
			table.insert(meta_row_children, ui.node("badge", { key = "lbl_" .. tostring(i), text = lname, tone = "neutral" }))
		end
	end

	local merge_elig = state_mod.merge_eligibility(pr)
	local ap_state = state_mod.approve_state(pr, if d.reviews.status == "ok" then d.reviews.data else nil, state.user)
	local is_draft = pr.draft == true
	local mut = state.mutating

	local action_bar = ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
		ui.button("Merge", {
			key = "merge_btn",
			variant = "primary",
			icon = "merge",
			keys = { "m" },
			busy = mut ~= nil and mut.kind == "merge",
			disabled = if not merge_elig.can_merge then merge_elig.reason elseif mut ~= nil then true else false,
			actions = { click = "open_merge" },
		}),
		ui.button(if ap_state.approved_by_me then "Approved" else "Approve", {
			key = "approve_btn",
			icon = "check",
			on = ap_state.approved_by_me,
			keys = { "a" },
			busy = mut ~= nil and (mut.kind == "approve" or mut.kind == "dismiss_review"),
			disabled = if not ap_state.can_act then ap_state.disabled_reason elseif mut ~= nil then true else false,
			actions = { click = "approve_toggle" },
		}),
		ui.button("Review", {
			key = "review_btn",
			icon = "pen",
			keys = { "shift", "a" },
			busy = mut ~= nil and mut.kind == "submit_review",
			disabled = if pr.merged == true then "PR is merged" elseif mut ~= nil then true else false,
			actions = { click = "open_review" },
		}),
		ui.button("Comment", {
			key = "comment_btn",
			icon = "message",
			keys = { "c" },
			disabled = mut ~= nil,
			actions = { click = "open_comment" },
		}),
		ui.button(if is_draft then "Mark Ready" else "Mark WIP", {
			key = "draft_btn",
			icon = "pen",
			keys = { "d" },
			busy = mut ~= nil and mut.kind == "toggle_draft",
			disabled = if pr.merged == true or pr.state ~= "open"
				then "Only open PRs can toggle WIP"
				elseif mut ~= nil then true
				else false,
			actions = { click = "toggle_draft" },
		}),
		ui.button(if pr.state == "closed" then "Reopen" else "Close", {
			key = "close_btn",
			variant = if pr.state == "closed" then "default" else "danger",
			icon = if pr.state == "closed" then "repeat" else "x",
			keys = { "shift", "x" },
			busy = mut ~= nil and (mut.kind == "close_pr" or mut.kind == "reopen_pr"),
			disabled = if pr.merged == true then "Merged PR cannot be closed" elseif mut ~= nil then true else false,
			actions = { click = "open_close_reopen" },
		}),
	})

	local inline_count = if d.reviews.status == "ok" and d.reviews.data ~= nil
		then #(d.reviews.data.inline_threads or {})
		else 0
	local overview_lbl: any = if inline_count > 0
		then { ui.span("Overview "), ui.span(tostring(inline_count), "info") }
		else "Overview"

	local changes_count = if d.diff_snapshot.status == "ok" and d.diff_snapshot.data ~= nil
		then #(d.diff_snapshot.data.files or {})
		else nil
	local changes_lbl: any = if changes_count ~= nil
		then { ui.span("Changes "), ui.span(tostring(changes_count), "muted") }
		else "Changes"

	local commits_count = if d.commits.status == "ok" and d.commits.data ~= nil
		then #(d.commits.data.items or {})
		else nil
	local commits_lbl: any = if commits_count ~= nil
		then { ui.span("Commits "), ui.span(tostring(commits_count), "muted") }
		else "Commits"

	local runs_count = if d.runs.status == "ok" and d.runs.data ~= nil
		then #(d.runs.data.items or {})
		else nil
	local actions_lbl: any = if runs_count ~= nil
		then { ui.span("Actions "), ui.span(tostring(runs_count), "muted") }
		else "Actions"

	local detail_tabs = ui.node("tabs", {
		key = "detail_tabs",
		variant = "underline",
		active = d.tab,
		items = {
			{ id = "overview", label = overview_lbl },
			{ id = "changes", label = changes_lbl },
			{ id = "commits", label = commits_lbl },
			{ id = "actions", label = actions_lbl },
		},
	})

	local active_tab_node: any
	if d.tab == "changes" then
		active_tab_node = render_changes_tab(ui, state, d, cx, now_unix)
	elseif d.tab == "commits" then
		active_tab_node = render_commits_tab(ui, d, now_unix)
	elseif d.tab == "actions" then
		active_tab_node = render_actions_tab(ui, state, d, now_unix)
	else
		active_tab_node = render_overview_tab(ui, state, d, pr, now_unix)
	end

	return {
		main = ui.col({
			nav,
			ui.text({ ui.span("#" .. tostring(d.number) .. " · " .. tostring(pr.title or ""), "title") }),
			ui.node("row", { key = "meta_row", gap = "sm", align = "center", wrap = true }, meta_row_children),
			action_bar,
			detail_tabs,
			active_tab_node,
		}),
		dock = dock,
	}
end

return M
