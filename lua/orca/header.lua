local M = {}
local width = vim.fn.strdisplaywidth

local function fit(text, limit)
	if limit <= 0 then
		return ""
	end
	if width(text) <= limit then
		return text
	end
	local n = math.min(limit, vim.fn.strchars(text))
	while n > 0 and width(vim.fn.strcharpart(text, 0, n) .. "…") > limit do
		n = n - 1
	end
	return vim.fn.strcharpart(text, 0, n) .. "…"
end

-- Keep labels as plain text until after measuring, including literal percent signs.
local function paint(group, text)
	return "%#" .. group .. "#" .. text:gsub("%%", "%%%%")
end

function M.bar(win, label, status, hints, group, status_group)
	local budget = vim.api.nvim_win_get_width(win) - 2
	local mark = vim.api.nvim_get_current_win() == win and "▸ " or "  "
	local hint = ""
	for _, candidate in ipairs(hints) do
		if width(candidate .. status) + math.min(20, width(label)) <= budget then
			hint = candidate
			break
		end
	end
	return paint("OrcaBrand", mark)
		.. paint(group or "WinBar", fit(label, budget - width(status .. hint)))
		.. paint(status_group or "DiagnosticInfo", fit(status, budget))
		.. "%="
		.. paint("Comment", hint)
end

function M.hub(win, tabs, active, badge, context, brand)
	local budget = vim.api.nvim_win_get_width(win) - 2
	local mark = vim.api.nvim_get_current_win() == win and "▸ " or "  "
	local labels, compact = {}, {}
	local full = brand and "Orca  " or ""
	local size = width(full)
	local nav_width = 0
	for i, tab in ipairs(tabs) do
		local count = badge(tab.id, i == active)
		local alert = tab.id == "items" and count:find("!", 1, true)
		local group = i == active and "OrcaTabActive" or alert and "OrcaTabAlert" or "OrcaTabInactive"
		local label = " " .. tab.label .. (count ~= "" and " " .. count or "") .. " "
		size = size + width(label)
		labels[i] = paint(group, label)
		local token = i == active and "[" .. i .. "]" or " " .. i .. (alert and "!" or " ")
		nav_width = nav_width + width(token)
		compact[i] = paint(group, token)
	end
	local prefix = paint("OrcaBrand", mark)
	if size + math.min(20, width(context)) + 1 <= budget then
		return prefix
			.. paint("OrcaBrand", full)
			.. table.concat(labels)
			.. "%="
			.. paint("OrcaCtx", fit(context, budget - size - 1))
	end
	local tab = tabs[active]
	local status = tab.id == "chat" and badge("chat", true) or ""
	local title = " " .. tab.label .. (status ~= "" and " " .. status or "")
	local nav = budget >= width(title) + nav_width + 16 and table.concat(compact) or ""
	local room = budget - width(title) - (nav ~= "" and nav_width or 0)
	return prefix .. paint("OrcaCtx", fit(context, room)) .. paint("OrcaTabActive", fit(title, budget)) .. "%=" .. nav
end

return M
