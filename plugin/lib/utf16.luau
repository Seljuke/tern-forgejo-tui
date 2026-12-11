--!strict
-- UTF-16 code-unit offset utilities matching Tern's `input` and `editor` offsets.

local M = {}

local function safe_codes(s: string): (boolean, { { byte: number, cp: number, w: number } })
	local items = {}
	local ok = pcall(function()
		for pos, cp in utf8.codes(s) do
			table.insert(items, {
				byte = pos,
				cp = cp,
				w = if cp > 0xFFFF then 2 else 1,
			})
		end
	end)
	if ok then
		return true, items
	end
	-- Fallback byte-by-byte if an external string contains malformed UTF-8.
	items = {}
	for i = 1, #s do
		table.insert(items, { byte = i, cp = string.byte(s, i), w = 1 })
	end
	return false, items
end

function M.len(s: string): number
	if s == "" then
		return 0
	end
	local _, items = safe_codes(s)
	local total = 0
	for _, it in items do
		total += it.w
	end
	return total
end

function M.byte_index(s: string, u16: number): number
	if u16 <= 0 or s == "" then
		return 1
	end
	local _, items = safe_codes(s)
	local acc = 0
	for _, it in items do
		if acc == u16 or acc + it.w > u16 then
			return it.byte
		end
		acc += it.w
	end
	return #s + 1
end

local function clamp_boundary(s: string, u16: number): number
	if u16 <= 0 or s == "" then
		return 0
	end
	local _, items = safe_codes(s)
	local acc = 0
	for _, it in items do
		if acc == u16 or acc + it.w > u16 then
			return acc
		end
		acc += it.w
	end
	return acc
end

function M.splice(s: string, from16: number, to16: number, insert: string): (string, number)
	local f = from16
	local t = to16
	if f > t then
		f, t = t, f
	end
	local start_byte = M.byte_index(s, f)
	local end_byte = M.byte_index(s, t)
	local out = string.sub(s, 1, start_byte - 1) .. insert .. string.sub(s, end_byte)
	local new_cursor = clamp_boundary(s, f) + M.len(insert)
	return out, new_cursor
end

function M.prev_pos(s: string, u16: number): number
	if u16 <= 0 or s == "" then
		return 0
	end
	local _, items = safe_codes(s)
	local prev = 0
	local acc = 0
	for _, it in items do
		if acc >= u16 then
			return prev
		end
		prev = acc
		acc += it.w
	end
	return prev
end

function M.next_pos(s: string, u16: number): number
	if s == "" then
		return 0
	end
	local target = if u16 < 0 then 0 else u16
	local _, items = safe_codes(s)
	local acc = 0
	for _, it in items do
		acc += it.w
		if acc > target then
			return acc
		end
	end
	return acc
end

function M.line_start(s: string, u16: number): number
	if u16 <= 0 or s == "" then
		return 0
	end
	local target = clamp_boundary(s, u16)
	local _, items = safe_codes(s)
	local acc = 0
	local start = 0
	for _, it in items do
		if acc >= target then
			break
		end
		if it.cp == 10 then
			start = acc + it.w
		end
		acc += it.w
	end
	return start
end

function M.line_end(s: string, u16: number): number
	if s == "" then
		return 0
	end
	local target = clamp_boundary(s, u16)
	local _, items = safe_codes(s)
	local acc = 0
	for _, it in items do
		if acc >= target and it.cp == 10 then
			return acc
		end
		acc += it.w
	end
	return acc
end

return M
