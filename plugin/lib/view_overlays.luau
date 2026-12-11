--!strict
-- Native TSP modal overlays and drawers (comment, reply, review, inline_comment, merge,
-- switcher, job_log, confirm, dispatch_workflow, create_issue, settings).

local diff = require("./diff")
local state_mod = require("./state")

local M = {}

local function render_comment_overlay(ui: any, state: any, ov: any): any
	local is_reply = ov.kind == "reply"
	local key = ov.kind
	local foot_id = "layer." .. key .. ".foot"
	local busy = state.mutating ~= nil
		and (
			state.mutating.kind == "comment"
			or state.mutating.kind == "reply_inline"
			or state.mutating.kind == "issue_comment"
		)

	return ui.node("overlay", {
		key = key,
		anchor = "center",
		size = "md",
		modal = true,
		icon = "message",
		head = if is_reply then "Reply to inline thread" else ("New comment on #" .. tostring(ov.number)),
		meta = if is_reply then tostring(ov.line_label or "") else tostring(ov.repo_path or ""),
		foot = foot_id,
		actions = { outside = "close_overlay" },
	}, {
		ui.node("editor", {
			key = "body",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			maxLines = 10,
			variant = "field",
			placeholder = if is_reply
				then "Write a reply… (Ctrl+Enter / Cmd+Enter to post)"
				else "Write a Markdown comment… (Ctrl+Enter / Cmd+Enter to post)",
		}),
		ui.text({ ui.span("Esc keeps draft · Cancel discards · Ctrl+Enter / Cmd+Enter submits", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				actions = { click = "discard_overlay" },
			}),
			ui.button(if is_reply then "Post Reply" else "Post Comment", {
				key = "submit_btn",
				variant = "primary",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_review_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil and state.mutating.kind == "submit_review"
	return ui.node("overlay", {
		key = "review",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "pen",
		head = "Submit Review on #" .. tostring(ov.number),
		meta = tostring(ov.repo_path or ""),
		foot = "layer.review.foot",
		actions = { outside = "close_overlay" },
	}, {
		ui.node("select", {
			key = "event_select",
			variant = "field",
			label = "Verdict",
			value = ov.event_select.value or "COMMENT",
			options = {
				{ value = "APPROVED", label = "Approve" },
				{ value = "REQUEST_CHANGES", label = "Request Changes" },
				{ value = "COMMENT", label = "Comment" },
			},
			open = ov.event_select.open,
			active = ov.event_select.active or ov.event_select.value or "COMMENT",
		}),
		ui.node("editor", {
			key = "body",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			maxLines = 10,
			variant = "field",
			placeholder = "Review summary… (Ctrl+E verdict · Ctrl+Enter / Cmd+Enter submits)",
		}),
		ui.text({ ui.span("Esc keeps draft · Cancel discards · Ctrl+E switches verdict", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				actions = { click = "discard_overlay" },
			}),
			ui.button("Submit Review", {
				key = "submit_btn",
				variant = "primary",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_inline_comment_overlay(ui: any, state: any, ov: any): any
	local filtered = state_mod.filtered_inline_options(ov)
	local snippet = diff.context_snippet(ov.lines, ov.line_select.value or "", 2)
	local busy = state.mutating ~= nil and state.mutating.kind == "inline_comment"
	local short_sha = string.sub(tostring(ov.head_sha or ""), 1, 8)

	local body_children: { any } = {
		ui.node("select", {
			key = "line_select",
			variant = "field",
			search = true,
			label = "Line",
			value = ov.line_select.value,
			options = filtered,
			open = ov.line_select.open,
			active = ov.line_select.active,
			query = ov.line_select.query,
			cursor = ov.line_select.cursor,
			total = #ov.lines,
			placeholder = "Search diff lines…",
		}),
	}

	if snippet ~= "" then
		local snip_node = ui.code(snippet, nil, nil)
		snip_node.p = snip_node.p or {}
		snip_node.p.key = "snippet"
		table.insert(body_children, snip_node)
	end

	if ov.lines_truncated == true then
		table.insert(body_children, ui.text({ ui.span("Line list capped at 4000 lines.", "warning") }))
	end

	table.insert(
		body_children,
		ui.node("editor", {
			key = "body",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			maxLines = 8,
			variant = "field",
			placeholder = "Write an inline review comment… (Ctrl+Enter / Cmd+Enter to post)",
		})
	)

	table.insert(
		body_children,
		ui.text({
			ui.span("Pinned to head SHA " .. (if short_sha ~= "" then short_sha else "?") .. " · Ctrl+L picks line", "muted"),
		})
	)

	table.insert(
		body_children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				actions = { click = "discard_overlay" },
			}),
			ui.button("Post Inline Comment", {
				key = "submit_btn",
				variant = "primary",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "inline_comment",
		side = "right",
		size = "lg",
		modal = true,
		icon = "diff",
		head = "Inline comment",
		meta = tostring(ov.new_path or ov.old_path or ""),
		foot = "layer.inline_comment.foot",
		actions = { outside = "close_overlay" },
	}, body_children)
end

local function render_merge_overlay(ui: any, state: any, ov: any): any
	local d = state.detail
	local pr = if d ~= nil and d.pr.status == "ok" then d.pr.data else nil
	local base_branch = if pr ~= nil and type(pr.base_ref) == "string" and pr.base_ref ~= "" then pr.base_ref else "main"
	local short_sha = string.sub(tostring(ov.reviewed_sha or ""), 1, 10)
	local busy = state.mutating ~= nil and state.mutating.kind == "merge"

	local children: { any } = {
		ui.text({
			ui.span("Merge #" .. tostring(ov.number) .. " into ", ""),
			ui.span(base_branch, "mono strong"),
			ui.span(" at SHA ", "muted"),
			ui.span(if short_sha ~= "" then short_sha else "(none)", "mono"),
		}),
	}

	if type(ov.conflict_error) == "string" and ov.conflict_error ~= "" then
		table.insert(
			children,
			ui.node("empty", {
				key = "conflict",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Merge rejected",
				text = ov.conflict_error .. " Close this dialog and refresh before merging.",
			})
		)
	end

	table.insert(
		children,
		ui.node("select", {
			key = "strategy_select",
			variant = "field",
			label = "Merge strategy (s)",
			value = ov.strategy_select.value or "merge",
			options = ov.strategy_options or { { value = "merge", label = "Create merge commit" } },
			open = ov.strategy_select.open,
			active = ov.strategy_select.active or ov.strategy_select.value or "merge",
		})
	)

	table.insert(
		children,
		ui.node("switch", {
			key = "delete_sw",
			label = "Delete source branch",
			hint = "Remove head branch after merge (d)",
			on = ov.delete_source_branch == true,
		})
	)

	table.insert(
		children,
		ui.node("switch", {
			key = "automerge_sw",
			label = "Auto-merge when checks succeed",
			hint = "Queue merge automatically once required checks pass (a)",
			on = ov.merge_when_checks_succeed == true,
		})
	)

	local submit_lbl = if ov.merge_when_checks_succeed == true then "Schedule Auto-merge" else "Merge Now"
	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button(submit_lbl, {
				key = "submit_btn",
				variant = "primary",
				icon = "merge",
				keys = { "enter" },
				busy = busy,
				disabled = (ov.conflict_error ~= nil) or (state.mutating ~= nil and not busy),
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "merge",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "merge",
		head = "Merge #" .. tostring(ov.number),
		foot = "layer.merge.foot",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_switcher_overlay(ui: any, state: any, ov: any): any
	local items = state_mod.get_switcher_items(state)
	local sel_idx = math.clamp(ov.selected_idx or 1, 1, math.max(1, #items))
	local item_nodes = table.create(#items)
	for i, it in items do
		item_nodes[i] = ui.node("item", {
			key = "sw" .. tostring(i),
			label = it.label,
			detail = it.detail,
			icon = it.icon,
		})
	end

	local selected_id = if #items > 0 then ("layer.switcher.items.sw" .. tostring(sel_idx)) else nil
	local children: { any } = {
		ui.button("", {
			key = "close_btn",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close",
			actions = { click = "close_overlay" },
		}),
		ui.node("input", {
			key = "input",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			icon = "search",
			clear = true,
			placeholder = "Search repositories, orgs, or all repos…",
		}),
		ui.node("list", {
			key = "items",
			selected = selected_id,
			filter = ov.field.text,
			max = { lines = 12 },
			empty = if ov.searching then "Searching…" else "No matching repositories or organizations.",
		}, item_nodes),
	}

	if type(ov.error) == "string" and ov.error ~= "" then
		table.insert(children, ui.text({ ui.span(ov.error, "warning") }))
	end

	return ui.node("overlay", {
		key = "switcher",
		anchor = "top",
		size = "md",
		modal = true,
		icon = "folder",
		head = "Switch Repository or Organization",
		meta = state.host or "",
		["end"] = "layer.switcher.close_btn",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_job_log_overlay(ui: any, state: any, ov: any): any
	local meta_parts: { string } = {}
	if type(ov.job_runner) == "string" and ov.job_runner ~= "" then
		table.insert(meta_parts, ov.job_runner)
	end
	if type(ov.job_status) == "string" and ov.job_status ~= "" then
		table.insert(meta_parts, ov.job_status)
	end

	local end_row = ui.node("row", { key = "end", gap = "xs", align = "center" }, {
		ui.button("Refresh", {
			key = "refresh_btn",
			size = "sm",
			variant = "quiet",
			icon = "repeat",
			keys = { "r" },
			busy = ov.loading == true,
			actions = { click = "refresh_job_log" },
		}),
		ui.button("Rerun", {
			key = "rerun_btn",
			size = "sm",
			variant = "quiet",
			icon = "play",
			disabled = state.mutating ~= nil,
			actions = { click = "rerun_log_job" },
		}),
		ui.button("Copy", {
			key = "copy_btn",
			size = "sm",
			variant = "quiet",
			icon = "copy",
			keys = { "y" },
			disabled = (ov.text == nil or ov.text == ""),
			actions = { click = "copy_log" },
		}),
		ui.button("", {
			key = "close_btn",
			size = "sm",
			variant = "quiet",
			icon = "x",
			title = "Close (Esc)",
			actions = { click = "close_overlay" },
		}),
	})

	local children: { any } = { end_row }

	if ov.truncated == true then
		table.insert(
			children,
			ui.node("row", { key = "trunc_banner", role = "forgejo.section-notice" }, {
				ui.text({
					ui.span(
						string.format(
							"Showing last 512 KiB of %.2f MiB streamed job log.",
							(ov.total_bytes or 0) / (1024 * 1024)
						),
						"warning"
					),
				}),
			})
		)
	end

	if ov.loading == true then
		table.insert(children, ui.node("spinner", { key = "spin", style = "dots", label = "Streaming job log…" }))
	elseif ov.error ~= nil then
		table.insert(
			children,
			ui.node("empty", {
				key = "err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load job log",
				text = tostring(ov.error),
			})
		)
	elseif ov.not_found == true then
		table.insert(
			children,
			ui.node("empty", {
				key = "not_found",
				variant = "inline",
				frame = true,
				icon = "terminal",
				title = "No job log yet",
				text = "Forgejo returned 404 for this job's log.",
			})
		)
	else
		table.insert(
			children,
			ui.node("ansi", {
				key = "trace",
				text = tostring(ov.text or ""),
				follow = true,
				max = { h = "24lines" },
			})
		)
	end

	return ui.node("overlay", {
		key = "job_log",
		side = "bottom",
		size = 0.65,
		modal = true,
		icon = "terminal",
		head = tostring(ov.job_name or "Job Log"),
		meta = table.concat(meta_parts, " · "),
		["end"] = "layer.job_log.end",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_confirm_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil
	return ui.node("overlay", {
		key = "confirm",
		anchor = "center",
		size = "sm",
		modal = true,
		icon = if ov.danger then "warn" else "info",
		head = tostring(ov.title or "Confirm action"),
		foot = "layer.confirm.foot",
		actions = { outside = "close_overlay" },
	}, {
		ui.text({ ui.span(tostring(ov.message or ""), "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button(tostring(ov.confirm_label or "Confirm"), {
				key = "submit_btn",
				variant = if ov.danger then "danger" else "primary",
				keys = { "enter" },
				busy = busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_dispatch_workflow_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil and state.mutating.kind == "dispatch_workflow"
	local wf_opts = {}
	for _, wf in ov.workflows or {} do
		table.insert(wf_opts, { value = wf, label = wf })
	end

	local children: { any } = {}
	if #wf_opts > 0 then
		table.insert(
			children,
			ui.node("select", {
				key = "workflow_select",
				variant = "field",
				label = "Discovered workflow",
				value = ov.workflow_select.value,
				options = wf_opts,
				open = ov.workflow_select.open,
				active = ov.workflow_select.active or ov.workflow_select.value,
			})
		)
	elseif ov.workflows_loading == true then
		table.insert(children, ui.text({ ui.span("Scanning .forgejo/workflows…", "muted") }))
	end

	table.insert(children, ui.text({ ui.span("Workflow filename", "strong") }))
	table.insert(
		children,
		ui.node("input", {
			key = "workflow_input",
			text = ov.workflow_field.text,
			cursor = ov.workflow_field.cursor,
			anchor = ov.workflow_field.anchor,
			icon = "file",
			placeholder = "ci.yml",
		})
	)
	table.insert(children, ui.text({ ui.span("Branch or tag ref", "strong") }))
	table.insert(
		children,
		ui.node("input", {
			key = "ref_input",
			text = ov.ref_field.text,
			cursor = ov.ref_field.cursor,
			anchor = ov.ref_field.anchor,
			icon = "branch",
			placeholder = "main",
		})
	)
	table.insert(children, ui.text({ ui.span("Workflow inputs (optional)", "strong") }))
	table.insert(
		children,
		ui.node("editor", {
			key = "inputs_body",
			text = ov.inputs_field.text,
			cursor = ov.inputs_field.cursor,
			anchor = ov.inputs_field.anchor,
			maxLines = 8,
			variant = "field",
			placeholder = "Optional inputs, one per line:\nKEY=VALUE",
		})
	)
	table.insert(children, ui.text({ ui.span("Tab switches field · Ctrl+Enter / Cmd+Enter dispatches workflow", "muted") }))
	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Dispatch Workflow", {
				key = "submit_btn",
				variant = "primary",
				icon = "play",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "dispatch_workflow",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "play",
		head = "Run Workflow",
		meta = tostring(ov.repo_path or ""),
		foot = "layer.dispatch_workflow.foot",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_create_issue_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil and state.mutating.kind == "create_issue"
	return ui.node("overlay", {
		key = "create_issue",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "plus",
		head = "New Issue",
		meta = tostring(ov.repo_path or ""),
		foot = "layer.create_issue.foot",
		actions = { outside = "close_overlay" },
	}, {
		ui.text({ ui.span("Title", "strong") }),
		ui.node("input", {
			key = "title_input",
			text = ov.title_field.text,
			cursor = ov.title_field.cursor,
			anchor = ov.title_field.anchor,
			placeholder = "Issue title…",
		}),
		ui.text({ ui.span("Labels (comma-separated, optional)", "strong") }),
		ui.node("input", {
			key = "labels_input",
			text = ov.labels_field.text,
			cursor = ov.labels_field.cursor,
			anchor = ov.labels_field.anchor,
			placeholder = "bug, ci",
		}),
		ui.text({ ui.span("Description (Markdown, optional)", "strong") }),
		ui.node("editor", {
			key = "body",
			text = ov.body_field.text,
			cursor = ov.body_field.cursor,
			anchor = ov.body_field.anchor,
			maxLines = 10,
			variant = "field",
			placeholder = "Describe the issue… (Ctrl+Enter / Cmd+Enter to create)",
		}),
		ui.text({ ui.span("Tab switches field · Ctrl+Enter / Cmd+Enter creates issue", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Create Issue", {
				key = "submit_btn",
				variant = "primary",
				icon = "plus",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_settings_overlay(ui: any, state: any, ov: any): any
	local host_opts = {}
	for _, h in state.trusted_hosts do
		table.insert(host_opts, { value = h, label = h })
	end

	local children: { any } = {}
	if #host_opts > 0 then
		table.insert(
			children,
			ui.node("select", {
				key = "host_select",
				variant = "field",
				label = "Forgejo host",
				value = ov.host_select.value,
				options = host_opts,
				open = ov.host_select.open,
				active = ov.host_select.active,
			})
		)
	else
		local cfg_hint = if tern.runtime.os == "windows"
			then "%APPDATA%\\tern-forgejo-tui\\hosts.json"
			else "~/.config/tern-forgejo-tui/hosts.json"
		table.insert(
			children,
			ui.node("empty", {
				key = "no_hosts",
				variant = "inline",
				frame = true,
				tone = "warning",
				title = "No configured Forgejo hosts",
				text = "Add a host to " .. cfg_hint .. " or set TERN_FORGEJO_HOST and TERN_FORGEJO_TOKEN.",
			})
		)
	end

	table.insert(
		children,
		ui.node("select", {
			key = "diff_mode_select",
			variant = "field",
			label = "Diff layout",
			value = ov.diff_mode_select.value,
			options = {
				{ value = "auto", label = "Auto (follow Tern)" },
				{ value = "unified", label = "Unified" },
				{ value = "split", label = "Split" },
			},
			open = ov.diff_mode_select.open,
			active = ov.diff_mode_select.active,
		})
	)

	table.insert(
		children,
		ui.node("switch", {
			key = "diff_wrap_sw",
			label = "Wrap diff lines",
			hint = "Soft-wrap long diff lines instead of horizontal scroll",
			on = ov.diff_wrap == true,
		})
	)

	table.insert(
		children,
		ui.node("switch", {
			key = "sys_notes_sw",
			label = "Show system events by default",
			hint = "Include Forgejo timeline events in PR and Issue discussions",
			on = ov.show_system_notes == true,
		})
	)

	table.insert(
		children,
		ui.node("select", {
			key = "refresh_select",
			variant = "field",
			label = "Auto-refresh",
			value = ov.refresh_select.value,
			options = {
				{ value = "0", label = "Off" },
				{ value = "60", label = "Every 60s" },
				{ value = "120", label = "Every 2m" },
				{ value = "300", label = "Every 5m" },
			},
			open = ov.refresh_select.open,
			active = ov.refresh_select.active,
		})
	)

	local ver_txt = if state.server_version ~= nil then state.server_version.raw else "unknown"
	table.insert(
		children,
		ui.text({
			ui.span("Auth: " .. tostring(state.auth_source or "unconfigured") .. " · Server: " .. ver_txt, "muted"),
		})
	)

	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Save Settings", {
				key = "submit_btn",
				variant = "primary",
				keys = { "enter" },
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "settings",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "sliders",
		head = "Forgejo Settings",
		foot = "layer.settings.foot",
		actions = { outside = "close_overlay" },
	}, children)
end

function M.render(state: any): any?
	local ov = state.overlay
	if ov == nil then
		return nil
	end
	local ui = tern.ui
	local node: any = nil
	if ov.kind == "comment" or ov.kind == "reply" then
		node = render_comment_overlay(ui, state, ov)
	elseif ov.kind == "review" then
		node = render_review_overlay(ui, state, ov)
	elseif ov.kind == "inline_comment" then
		node = render_inline_comment_overlay(ui, state, ov)
	elseif ov.kind == "merge" then
		node = render_merge_overlay(ui, state, ov)
	elseif ov.kind == "switcher" then
		node = render_switcher_overlay(ui, state, ov)
	elseif ov.kind == "job_log" then
		node = render_job_log_overlay(ui, state, ov)
	elseif ov.kind == "confirm" then
		node = render_confirm_overlay(ui, state, ov)
	elseif ov.kind == "dispatch_workflow" then
		node = render_dispatch_workflow_overlay(ui, state, ov)
	elseif ov.kind == "create_issue" then
		node = render_create_issue_overlay(ui, state, ov)
	elseif ov.kind == "settings" then
		node = render_settings_overlay(ui, state, ov)
	end
	if node == nil then
		return nil
	end
	return ui.col({ node })
end

return M
