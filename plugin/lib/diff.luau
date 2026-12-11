--!strict
-- Two-counter unified diff hunk parser and multi-file unified diff splitter with bounded cost.

local M = {}

M.MAX_DIFF_BYTES = 262144
M.MAX_PARSED_LINES = 4000

export type DiffLine = {
	kind: "add" | "del" | "ctx",
	old_line: number?,
	new_line: number?,
	text: string,
	id: string,
	label: string,
}

local function trunc72(text: string): string
	local clean = string.gsub(text, "\r$", "")
	clean = string.gsub(clean, "\t", "  ")
	if #clean <= 72 then
		return clean
	end
	return string.sub(clean, 1, 71) .. "…"
end

function M.parse_stats(diff_text: string?): (number, number)
	if type(diff_text) ~= "string" or diff_text == "" then
		return 0, 0
	end
	local adds = 0
	local dels = 0
	local in_hunk = false
	local i = 1
	local n = #diff_text
	while i <= n do
		local nl = string.find(diff_text, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(diff_text, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(diff_text, i)
			i = n + 1
		end
		if string.sub(line, 1, 3) == "@@ " and string.match(line, "^@@ %-%d+,?%d* %+%d+,?%d* @@") ~= nil then
			in_hunk = true
		elseif string.sub(line, 1, 11) == "diff --git " then
			in_hunk = false
		elseif in_hunk then
			local first = string.sub(line, 1, 1)
			if first == "+" then
				adds += 1
			elseif first == "-" then
				dels += 1
			end
		end
	end
	return adds, dels
end

function M.parse_lines(diff_text: string?): ({ DiffLine }, boolean)
	if type(diff_text) ~= "string" or diff_text == "" then
		return {}, false
	end
	if #diff_text > M.MAX_DIFF_BYTES then
		return {}, true
	end

	local out: { DiffLine } = {}
	local in_hunk = false
	local old_ln = 0
	local new_ln = 0
	local truncated = false
	local i = 1
	local n = #diff_text

	while i <= n do
		local nl = string.find(diff_text, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(diff_text, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(diff_text, i)
			i = n + 1
		end
		line = string.gsub(line, "\r$", "")

		local a, _b, c = string.match(line, "^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
		if a ~= nil and c ~= nil then
			in_hunk = true
			old_ln = tonumber(a) or 0
			new_ln = tonumber(c) or 0
		elseif string.sub(line, 1, 11) == "diff --git " then
			in_hunk = false
		elseif in_hunk then
			if #out >= M.MAX_PARSED_LINES then
				truncated = true
				break
			end
			local first = string.sub(line, 1, 1)
			if first == "\\" then
				-- "\ No newline at end of file": skip without advancing line counters.
			elseif first == "+" then
				local body = string.sub(line, 2)
				local ln = new_ln
				table.insert(out, {
					kind = "add",
					old_line = nil,
					new_line = ln,
					text = body,
					id = "new:" .. tostring(ln),
					label = "New L" .. tostring(ln) .. " + " .. trunc72(body),
				})
				new_ln += 1
			elseif first == "-" then
				local body = string.sub(line, 2)
				local ln = old_ln
				table.insert(out, {
					kind = "del",
					old_line = ln,
					new_line = nil,
					text = body,
					id = "old:" .. tostring(ln),
					label = "Old L" .. tostring(ln) .. " - " .. trunc72(body),
				})
				old_ln += 1
			elseif first == " " or line == "" then
				local body = if line == "" then "" else string.sub(line, 2)
				local oln = old_ln
				local nln = new_ln
				table.insert(out, {
					kind = "ctx",
					old_line = oln,
					new_line = nln,
					text = body,
					id = "ctx:" .. tostring(oln) .. ":" .. tostring(nln),
					label = "Ctx L" .. tostring(oln) .. "/L" .. tostring(nln) .. "   " .. trunc72(body),
				})
				old_ln += 1
				new_ln += 1
			end
		end
	end

	return out, truncated
end

function M.context_snippet(lines: { DiffLine }, target_id: string, radius: number?): (string, number?)
	local r = radius or 2
	local idx: number? = nil
	for i, ln in lines do
		if ln.id == target_id then
			idx = i
			break
		end
	end
	if idx == nil then
		return "", nil
	end
	local lo = math.max(1, idx - r)
	local hi = math.min(#lines, idx + r)
	local rows = table.create(hi - lo + 1)
	local start_num: number? = nil
	for i = lo, hi do
		local ln = lines[i]
		local pointer = if i == idx then ">" else " "
		local sigil = if ln.kind == "add" then "+" elseif ln.kind == "del" then "-" else " "
		local num = ln.new_line or ln.old_line or 0
		if start_num == nil and num > 0 then
			start_num = num
		end
		rows[i - lo + 1] = string.format("%s %4d %s %s", pointer, num, sigil, ln.text)
	end
	return table.concat(rows, "\n"), start_num
end

local function unquote_git_path(raw: string): string
	local s = string.gsub(raw, "\t.*$", "")
	if #s >= 2 and string.sub(s, 1, 1) == '"' and string.sub(s, -1) == '"' then
		local inner = string.sub(s, 2, -2)
		local out: { string } = {}
		local i = 1
		local n = #inner
		while i <= n do
			local ch = string.sub(inner, i, i)
			if ch == "\\" and i < n then
				local nxt = string.sub(inner, i + 1, i + 1)
				if nxt == '"' or nxt == "\\" then
					table.insert(out, nxt)
					i += 2
				elseif nxt == "t" then
					table.insert(out, "\t")
					i += 2
				elseif nxt == "n" then
					table.insert(out, "\n")
					i += 2
				elseif nxt == "r" then
					table.insert(out, "\r")
					i += 2
				else
					local oct = string.match(inner, "^([0-7][0-7][0-7])", i + 1)
					if oct ~= nil then
						local byte_val = tonumber(oct, 8)
						if byte_val ~= nil and byte_val >= 0 and byte_val <= 255 then
							table.insert(out, string.char(byte_val))
						end
						i += 4
					else
						table.insert(out, nxt)
						i += 2
					end
				end
			else
				table.insert(out, ch)
				i += 1
			end
		end
		s = table.concat(out)
	end
	return s
end

local function strip_ab_prefix(path: string, prefix: string): string?
	if path == "/dev/null" or path == "" then
		return nil
	end
	if string.sub(path, 1, #prefix) == prefix then
		return string.sub(path, #prefix + 1)
	end
	return path
end

local function parse_git_diff_header_paths(header_line: string): (string?, string?)
	local rest = string.sub(header_line, 12) -- after "diff --git "
	if rest == "" then
		return nil, nil
	end

	-- Parse two tokens, each either C-quoted or unquoted.
	local function read_token(pos: number): (string?, number)
		while pos <= #rest and string.sub(rest, pos, pos) == " " do
			pos += 1
		end
		if pos > #rest then
			return nil, pos
		end
		if string.sub(rest, pos, pos) == '"' then
			local j = pos + 1
			while j <= #rest do
				local ch = string.sub(rest, j, j)
				if ch == "\\" then
					j += 2
				elseif ch == '"' then
					return unquote_git_path(string.sub(rest, pos, j)), j + 1
				else
					j += 1
				end
			end
			return unquote_git_path(string.sub(rest, pos)), #rest + 1
		end
		return nil, pos
	end

	if string.sub(rest, 1, 1) == '"' then
		local t1, p2 = read_token(1)
		local t2 = nil
		if p2 <= #rest then
			while p2 <= #rest and string.sub(rest, p2, p2) == " " do
				p2 += 1
			end
			if string.sub(rest, p2, p2) == '"' then
				t2 = read_token(p2)
			else
				t2 = string.sub(rest, p2)
			end
		end
		return if t1 ~= nil then strip_ab_prefix(t1, "a/") else nil,
			if t2 ~= nil then strip_ab_prefix(t2, "b/") else nil
	end

	-- Unquoted paths: handle spaces cleanly when a_path == b_path (common case).
	if string.sub(rest, 1, 2) == "a/" then
		local sep = " b/"
		local len = #rest
		if (len - 1) % 2 == 0 then
			local half = (len - 1) / 2
			if string.sub(rest, half + 1, half + 3) == sep then
				local left = string.sub(rest, 3, half)
				local right = string.sub(rest, half + 4)
				if left == right then
					return left, right
				end
			end
		end
		local a_part, b_part = string.match(rest, "^a/(.-) b/(.+)$")
		if a_part ~= nil and b_part ~= nil then
			if string.sub(b_part, 1, 1) == '"' then
				b_part = strip_ab_prefix(unquote_git_path(b_part), "b/") or b_part
			end
			return a_part, b_part
		end
	end

	return nil, nil
end

-- Splits raw `GET /pulls/{index}.diff` output at `diff --git` boundaries without quadratic concatenation.
-- Indexes each file's diff chunk (from its first `@@`, `Binary files`, or `GIT binary patch` line onward)
-- by both `b_path` (new_path) and `a_path` (old_path).
function M.split_unified_diff(raw_diff: string?): { [string]: string }
	local out: { [string]: string } = {}
	if type(raw_diff) ~= "string" or raw_diff == "" then
		return out
	end

	local starts: { number } = {}
	local n = #raw_diff
	if string.sub(raw_diff, 1, 11) == "diff --git " then
		table.insert(starts, 1)
	end
	local search_pos = 1
	while true do
		local found = string.find(raw_diff, "\ndiff --git ", search_pos, true)
		if found == nil then
			break
		end
		table.insert(starts, found + 1)
		search_pos = found + 12
	end

	for idx, chunk_start in starts do
		local chunk_end = if idx < #starts then (starts[idx + 1] - 1) else n
		local a_path: string? = nil
		local b_path: string? = nil
		local body_start: number? = nil

		local pos = chunk_start
		local first_line = true
		while pos <= chunk_end do
			local nl = string.find(raw_diff, "\n", pos, true)
			local line_end = if nl ~= nil and nl <= chunk_end then (nl - 1) else chunk_end
			local line = string.gsub(string.sub(raw_diff, pos, line_end), "\r$", "")

			if first_line then
				first_line = false
				a_path, b_path = parse_git_diff_header_paths(line)
			elseif string.sub(line, 1, 3) == "@@ " then
				body_start = pos
				break
			elseif string.sub(line, 1, 13) == "Binary files " then
				local ba, bb = string.match(line, "^Binary files (.+) and (.+) differ$")
				if ba ~= nil and bb ~= nil then
					local pa = strip_ab_prefix(unquote_git_path(ba), "a/")
					local pb = strip_ab_prefix(unquote_git_path(bb), "b/")
					if pa ~= nil then
						a_path = pa
					end
					if pb ~= nil then
						b_path = pb
					end
				end
				body_start = pos
				break
			elseif line == "GIT binary patch" then
				body_start = pos
				break
			elseif string.sub(line, 1, 12) == "rename from " then
				a_path = unquote_git_path(string.sub(line, 13))
			elseif string.sub(line, 1, 10) == "rename to " then
				b_path = unquote_git_path(string.sub(line, 11))
			elseif string.sub(line, 1, 4) == "--- " then
				local pa = strip_ab_prefix(unquote_git_path(string.sub(line, 5)), "a/")
				if pa ~= nil then
					a_path = pa
				end
			elseif string.sub(line, 1, 4) == "+++ " then
				local pb = strip_ab_prefix(unquote_git_path(string.sub(line, 5)), "b/")
				if pb ~= nil then
					b_path = pb
				end
			end

			if nl == nil or nl > chunk_end then
				break
			end
			pos = nl + 1
		end

		local chunk = if body_start ~= nil then string.sub(raw_diff, body_start, chunk_end) else ""
		if b_path ~= nil and b_path ~= "" then
			out[b_path] = chunk
		end
		if a_path ~= nil and a_path ~= "" and out[a_path] == nil then
			out[a_path] = chunk
		end
	end

	return out
end

return M
