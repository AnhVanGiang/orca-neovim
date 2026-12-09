local cli = require("orca.cli")
local cache = require("orca.cache")
local chat = require("orca.chat")

local M = {}

local function get_live_token_usage()
	local hub_mod = package.loaded["orca.hub"]
	if hub_mod and type(hub_mod.get_live_state) == "function" then
		local ls = hub_mod.get_live_state()
		if type(ls) == "table" and type(ls.usage) == "table" then
			return ls.usage
		end
	end
	return {}
end

local BAR_NS = vim.api.nvim_create_namespace("orca_usage_bar")
local POPUP_NS = vim.api.nvim_create_namespace("orca_usage_popup")

local PROVIDER_ORDER = {
	"claude",
	"codex",
	"antigravity",
	"gemini",
	"cursor",
	"copilot",
	"opencodeGo",
	"kimi",
	"minimax",
	"grok",
	"zcode",
	"muse",
	"deepseek",
}

local PROVIDER_META = {
	claude = { label = "Claude", short = "Claude", icon = "✨" },
	codex = { label = "Codex", short = "Codex", icon = "⚡" },
	antigravity = { label = "Antigravity", short = "Agy", icon = "🪐" },
	gemini = { label = "Gemini", short = "Gemini", icon = "✦" },
	cursor = { label = "Cursor", short = "Cursor", icon = "▸" },
	copilot = { label = "Copilot", short = "Copilot", icon = "✈" },
	opencodeGo = { label = "OpenCode", short = "OpenCode", icon = "⌘" },
	kimi = { label = "Kimi", short = "Kimi", icon = "🌙" },
	minimax = { label = "MiniMax", short = "MiniMax", icon = "◆" },
	grok = { label = "Grok", short = "Grok", icon = "✕" },
	zcode = { label = "ZCode", short = "ZCode", icon = "Z" },
	muse = { label = "Muse", short = "Muse", icon = "♪" },
	deepseek = { label = "DeepSeek", short = "DeepSeek", icon = "🐋" },
}

local latest_accounts_data = nil
local last_bg_fetch_ms = 0
local bg_fetch_in_flight = false
local bar_handles = {} -- tabpage -> { buf, win }

local function provider_meta(key)
	local m = PROVIDER_META[key]
	if m then
		return m
	end
	local title = tostring(key or "agent")
	title = title:sub(1, 1):upper() .. title:sub(2)
	return { label = title, short = title, icon = chat.agent_icon(key) }
end

function M.percent_hl(pct)
	if type(pct) ~= "number" then
		return "Comment"
	end
	if pct >= 85 then
		return "DiagnosticError"
	elseif pct >= 60 then
		return "DiagnosticWarn"
	end
	return "DiagnosticOk"
end

function M.format_tokens(n)
	n = tonumber(n) or 0
	if n >= 1000000 then
		return string.format("%.1fM", n / 1000000)
	elseif n >= 1000 then
		return string.format("%.1fk", n / 1000)
	end
	return tostring(math.floor(n))
end

function M.format_reset(win_obj)
	if type(win_obj) ~= "table" then
		return nil
	end
	if type(win_obj.resetDescription) == "string" and win_obj.resetDescription ~= "" then
		return win_obj.resetDescription
	end
	local ts = tonumber(win_obj.resetsAt)
	if ts and ts > 0 then
		-- ms -> s
		local sec = ts > 1e11 and math.floor(ts / 1000) or math.floor(ts)
		local diff = sec - os.time()
		if diff <= 0 then
			return "soon"
		elseif diff < 3600 then
			return string.format("in %dm", math.max(1, math.floor(diff / 60)))
		elseif diff < 86400 then
			local h = math.floor(diff / 3600)
			local m = math.floor((diff % 3600) / 60)
			return m > 0 and string.format("in %dh %dm", h, m) or string.format("in %dh", h)
		else
			return os.date("%a %I:%M %p", sec):gsub("^0", "")
		end
	end
	return nil
end

function M.window_label(win_obj, fallback)
	local mins = type(win_obj) == "table" and tonumber(win_obj.windowMinutes) or nil
	if mins then
		if mins <= 360 then
			return string.format("%dh", math.max(1, math.floor(mins / 60)))
		elseif mins == 10080 then
			return "7d"
		elseif mins >= 40320 then
			return "30d"
		elseif mins % 1440 == 0 then
			return string.format("%dd", math.floor(mins / 1440))
		end
	end
	return fallback or "win"
end

function M.render_meter(pct, width)
	width = width or 10
	local clamped = math.max(0, math.min(100, tonumber(pct) or 0))
	local filled = math.floor((clamped / 100) * width + 0.5)
	return string.rep("█", filled) .. string.rep("░", math.max(0, width - filled))
end

local function parse_window(w, fallback_label)
	if type(w) ~= "table" or type(w.usedPercent) ~= "number" then
		return nil
	end
	return {
		label = M.window_label(w, fallback_label),
		used = math.floor(w.usedPercent + 0.5),
		reset = M.format_reset(w),
		window_minutes = w.windowMinutes,
	}
end

local function extract_provider_windows(rl)
	if type(rl) ~= "table" then
		return {}
	end
	local wins = {}
	local s = parse_window(rl.session, "5h")
	if s then
		table.insert(wins, s)
	end
	local w = parse_window(rl.weekly, "7d")
	if w then
		table.insert(wins, w)
	end
	local m = parse_window(rl.monthly, "30d")
	if m then
		table.insert(wins, m)
	end
	if #wins == 0 and type(rl.buckets) == "table" and #rl.buckets > 0 then
		-- Summarize buckets by taking min/max or first named bucket
		local max_used = -1
		local top_bucket = nil
		for _, b in ipairs(rl.buckets) do
			if type(b) == "table" and type(b.usedPercent) == "number" then
				if b.usedPercent > max_used then
					max_used = b.usedPercent
					top_bucket = b
				end
			end
		end
		if top_bucket then
			table.insert(wins, {
				label = M.window_label(top_bucket, "lim"),
				used = math.floor(top_bucket.usedPercent + 0.5),
				reset = M.format_reset(top_bucket),
				bucket_name = top_bucket.name or top_bucket.windowName,
			})
		end
	end
	return wins
end

--- Parse `orca account list --json` result into normalized rate-limit & account summaries.
---@param raw table|nil
---@return table { providers = {...}, accounts = {...}, extra_accounts = {...} }
function M.parse_accounts_result(raw)
	local out = { providers = {}, accounts = {}, extra_accounts = {} }
	if type(raw) ~= "table" then
		return out
	end

	local rl_map = type(raw.rateLimits) == "table" and raw.rateLimits or {}
	local seen = {}

	local function add_provider(key, rl)
		if seen[key] or type(rl) ~= "table" then
			return
		end
		local windows = extract_provider_windows(rl)
		local status = tostring(rl.status or "")
		-- Include providers that are OK with quota data, or have an explicit auth error
		if status ~= "ok" and #windows == 0 then
			return
		end
		seen[key] = true
		local meta = provider_meta(key)
		table.insert(out.providers, {
			key = key,
			label = meta.label,
			short = meta.short,
			icon = meta.icon,
			status = status,
			plan = type(rl.planType) == "string" and rl.planType ~= "" and rl.planType or nil,
			windows = windows,
			fable = parse_window(rl.fableWeekly, "fable"),
			reset_credits = type(rl.rateLimitResetCredits) == "table" and rl.rateLimitResetCredits.availableCount or nil,
			error = type(rl.error) == "string" and rl.error ~= "" and rl.error or nil,
			updated_at = rl.updatedAt,
		})
	end

	for _, key in ipairs(PROVIDER_ORDER) do
		if type(rl_map[key]) == "table" then
			add_provider(key, rl_map[key])
		end
	end

	-- Extra per-account rate limits (e.g. multiple Antigravity accounts)
	if type(rl_map.antigravityAccounts) == "table" and #rl_map.antigravityAccounts > 1 then
		for idx, acc in ipairs(rl_map.antigravityAccounts) do
			if type(acc) == "table" and type(acc.rateLimits) == "table" then
				local wins = extract_provider_windows(acc.rateLimits)
				if #wins > 0 then
					local name = (type(acc.email) == "string" and acc.email ~= "") and acc.email
						or ("account #" .. idx)
					table.insert(out.extra_accounts, {
						provider = "antigravity",
						icon = "🪐",
						label = name,
						selected = acc.selected == true or acc.active == true,
						windows = wins,
					})
				end
			end
		end
	end

	-- Managed accounts summary
	local acct_keys = vim.tbl_keys(raw)
	table.sort(acct_keys)
	for _, prov in ipairs(acct_keys) do
		if prov ~= "rateLimits" then
			local info = raw[prov]
			if type(info) == "table" and (type(info.accounts) == "table" or type(info.systemDefaultEmail) == "string") then
				local accts = type(info.accounts) == "table" and info.accounts or {}
				local active_id = info.activeAccountId or info.selectedAccountId
				local active_lbl = nil
				for _, a in ipairs(accts) do
					if a.id == active_id then
						active_lbl = a.email or a.organizationName or a.id
						break
					end
				end
				if not active_lbl and type(info.systemDefaultEmail) == "string" and info.systemDefaultEmail ~= "" then
					active_lbl = info.systemDefaultEmail .. " (system)"
				end
				if #accts > 0 or active_lbl then
					local meta = provider_meta(prov)
					table.insert(out.accounts, {
						provider = prov,
						label = meta.label,
						icon = meta.icon,
						active = active_lbl or "configured",
						count = #accts,
					})
				end
			end
		end
	end

	return out
end

--- Build segments for the 1-line bottom usage statusbar: returns `line, highlights`.
---@param parsed table|nil
---@param token_rows table|nil
---@param max_width number|nil
---@return string, table[]
function M.format_bar_line(parsed, token_rows, max_width)
	local parts = {}
	local hls = {}
	local col = 0

	local function push(text, hl)
		if text == "" then
			return
		end
		table.insert(parts, text)
		if hl then
			table.insert(hls, { col, col + #text, hl })
		end
		col = col + #text
	end

	push(" 📊 ", "OrcaHeader")

	local providers = parsed and parsed.providers or {}
	local has_any = false

	for idx, p in ipairs(providers) do
		if #p.windows > 0 then
			if has_any then
				push("  │  ", "OrcaDivider")
			end
			has_any = true
			push(p.icon .. " " .. p.short .. " ", "Function")
			for w_idx, w in ipairs(p.windows) do
				if w_idx > 2 then
					break
				end
				if w_idx > 1 then
					push(" · ", "Comment")
				end
				push(w.label .. " ", "Comment")
				push(tostring(w.used) .. "%", M.percent_hl(w.used))
			end
		end
	end

	-- Fallback to live token counts if no rate limits are available yet
	if not has_any and type(token_rows) == "table" and #token_rows > 0 then
		for idx, u in ipairs(token_rows) do
			if idx > 4 then
				break
			end
			if has_any then
				push("  │  ", "OrcaDivider")
			end
			has_any = true
			local meta = provider_meta(u.agent)
			push(meta.icon .. " " .. meta.short .. " ", "Function")
			push(M.format_tokens(u.totalTokens) .. " tok", "DiagnosticInfo")
		end
	end

	if not has_any then
		push("Loading agent limits…", "Comment")
	end

	-- Right-aligned compact hint if there is room
	local hint = "[U: limits · R: refresh] "
	local left_str = table.concat(parts, "")
	local left_w = vim.fn.strdisplaywidth(left_str)
	local hint_w = vim.fn.strdisplaywidth(hint)
	local target_w = tonumber(max_width) or 0
	if target_w > left_w + hint_w + 2 then
		push(string.rep(" ", target_w - left_w - hint_w), nil)
		push(hint, "Comment")
	end

	return table.concat(parts, ""), hls
end

--- Fetch accounts & rate limits asynchronously (cached SWR via orca.cache).
function M.fetch(cb, opts)
	opts = opts or {}
	cache.fetch("accounts", {
		ttl = 60,
		force = opts.force == true,
		on_refresh = function(fresh)
			if type(fresh) == "table" then
				latest_accounts_data = fresh
				if opts.on_refresh then
					opts.on_refresh(fresh)
				end
			end
		end,
	}, function(done)
		cli.run({ "account", "list", "--json" }, function(res, err)
			if not err and type(res) == "table" then
				latest_accounts_data = res
			end
			done(err and nil or res, err)
		end, { silent = true })
	end, function(data, err)
		if type(data) == "table" then
			latest_accounts_data = data
		end
		if cb then
			cb(data, err)
		end
	end)
end

function M.get_cached_raw()
	return latest_accounts_data
end

function M._set_cached_raw(raw)
	latest_accounts_data = raw
end

--- Compact plain-text string suitable for statusline / lualine (non-blocking, cached).
function M.statusline()
	local now = vim.uv.now()
	if not latest_accounts_data and not bg_fetch_in_flight and (now - last_bg_fetch_ms) > 15000 then
		bg_fetch_in_flight = true
		last_bg_fetch_ms = now
		M.fetch(function()
			bg_fetch_in_flight = false
			pcall(vim.cmd, "redrawstatus")
		end)
		return ""
	end
	if not latest_accounts_data then
		return ""
	end
	local parsed = M.parse_accounts_result(latest_accounts_data)
	local chunks = {}
	for _, p in ipairs(parsed.providers) do
		if #p.windows > 0 then
			local wparts = {}
			for i, w in ipairs(p.windows) do
				if i > 2 then
					break
				end
				table.insert(wparts, string.format("%s %d%%", w.label, w.used))
			end
			table.insert(chunks, string.format("%s %s %s", p.icon, p.short, table.concat(wparts, "/")))
		end
	end
	return table.concat(chunks, " │ ")
end

--- Render a 1-line usage statusbar buffer in-place.
function M.render_bar_buf(buf, win, raw_accounts, token_rows)
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local w = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or vim.o.columns
	local parsed = M.parse_accounts_result(raw_accounts or latest_accounts_data)
	local tokens = token_rows or get_live_token_usage()
	local line, hls = M.format_bar_line(parsed, tokens, w)

	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, BAR_NS, 0, -1)
	for _, h in ipairs(hls) do
		local end_col = math.min(#line, h[2])
		if end_col > h[1] then
			pcall(vim.api.nvim_buf_set_extmark, buf, BAR_NS, 0, h[1], {
				end_row = 0,
				end_col = end_col,
				hl_group = h[3],
			})
		end
	end
end

--- Open a rich floating breakdown of all provider rate limits, accounts & session token usage.
function M.open_popup(opts)
	opts = opts or {}
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "orca_usage"

	local width = math.min(92, math.max(66, math.floor(vim.o.columns * 0.68)))
	local height = math.min(28, math.max(12, math.floor(vim.o.lines * 0.6)))
	local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
	local col = math.max(0, math.floor((vim.o.columns - width) / 2))

	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = row,
		col = col,
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " 📊 Agent Usage & Rate Limits ",
		title_pos = "center",
		footer = " r: refresh · q/<Esc>: close ",
		footer_pos = "center",
	})
	vim.wo[win].cursorline = true
	vim.wo[win].wrap = false

	local function render_popup(raw, err, loading)
		if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
			return
		end
		local lines = {}
		local hls = {}
		local function add(text, segs)
			table.insert(lines, text)
			local r = #lines - 1
			if segs then
				for _, s in ipairs(segs) do
					table.insert(hls, { r, s[1], s[2], s[3] })
				end
			end
		end

		local div = "  " .. string.rep("─", math.max(20, width - 4))
		add("  RATE LIMITS (used %)", { { 0, -1, "OrcaHeader" } })
		add(div, { { 0, -1, "OrcaDivider" } })

		if err then
			add("  Error reading accounts/limits: " .. tostring(err), { { 0, -1, "DiagnosticError" } })
		elseif loading and not raw then
			add("  Loading rate limits from Orca…", { { 0, -1, "Comment" } })
		else
			local parsed = M.parse_accounts_result(raw)
			if #parsed.providers == 0 then
				add("  No active provider rate limits reported by Orca.", { { 0, -1, "Comment" } })
			else
				for _, p in ipairs(parsed.providers) do
					local plan_tag = p.plan and (" [" .. p.plan .. "]") or ""
					local head = "  " .. p.icon .. " " .. p.label .. plan_tag
					add(head, { { 2, #head, "Title" } })
					for _, w in ipairs(p.windows) do
						local meter = M.render_meter(w.used, 14)
						local lbl = string.format("    %-5s ", w.label)
						local pct_str = string.format(" %3d%% used", w.used)
						local rst = w.reset and ("  (resets " .. w.reset .. ")") or ""
						local line = lbl .. meter .. pct_str .. rst
						local hl = M.percent_hl(w.used)
						add(line, {
							{ 4, #lbl, "Comment" },
							{ #lbl, #lbl + #meter, hl },
							{ #lbl + #meter, #lbl + #meter + #pct_str, hl },
							{ #lbl + #meter + #pct_str, #line, "Comment" },
						})
					end
					if p.fable then
						local meter = M.render_meter(p.fable.used, 14)
						local lbl = "    fable "
						local pct_str = string.format(" %3d%% used", p.fable.used)
						local rst = p.fable.reset and ("  (resets " .. p.fable.reset .. ")") or ""
						local line = lbl .. meter .. pct_str .. rst
						local hl = M.percent_hl(p.fable.used)
						add(line, {
							{ 4, #lbl, "Comment" },
							{ #lbl, #lbl + #meter + #pct_str, hl },
							{ #lbl + #meter + #pct_str, #line, "Comment" },
						})
					end
					if p.reset_credits and p.reset_credits > 0 then
						add(
							string.format("    reset credits available: %d", p.reset_credits),
							{ { 0, -1, "Comment" } }
						)
					end
				end
			end

			if #parsed.extra_accounts > 0 then
				add("")
				add("  MULTI-ACCOUNT LIMITS", { { 0, -1, "OrcaHeader" } })
				add(div, { { 0, -1, "OrcaDivider" } })
				for _, ea in ipairs(parsed.extra_accounts) do
					local w = ea.windows[1]
					local tag = ea.selected and "● " or "○ "
					local pct_str = w and string.format("%s %d%% used", w.label, w.used) or ""
					local line = string.format("  %s%s %-30s  %s", tag, ea.icon, ea.label, pct_str)
					add(line, {
						{ 2, 2 + #tag, ea.selected and "DiagnosticOk" or "Comment" },
						{ #line - #pct_str, #line, w and M.percent_hl(w.used) or "Comment" },
					})
				end
			end

			if #parsed.accounts > 0 then
				add("")
				add("  MANAGED ACCOUNTS", { { 0, -1, "OrcaHeader" } })
				add(div, { { 0, -1, "OrcaDivider" } })
				for _, a in ipairs(parsed.accounts) do
					local cnt = a.count > 1 and string.format(" (%d accounts)", a.count) or ""
					local line = string.format("  %s %-13s %s%s", a.icon, a.label, a.active, cnt)
					add(line, {
						{ 2, 18, "Special" },
						{ 18, #line, "Comment" },
					})
				end
			end

			local token_rows = get_live_token_usage()
			if #token_rows > 0 then
				add("")
				add("  RECENT SESSION TOKENS (from Orca plugin)", { { 0, -1, "OrcaHeader" } })
				add(div, { { 0, -1, "OrcaDivider" } })
				for _, u in ipairs(token_rows) do
					local meta = provider_meta(u.agent)
					local run_tag = (u.runningCount or 0) > 0 and string.format(" · %d running", u.runningCount) or ""
					local line = string.format(
						"  %s %-13s %-12s %d sessions · %d msgs%s",
						meta.icon,
						meta.label,
						M.format_tokens(u.totalTokens) .. " tok",
						u.sessionCount or 0,
						u.messageCount or 0,
						run_tag
					)
					add(line, {
						{ 2, 18, "Function" },
						{ 18, 31, "DiagnosticInfo" },
						{ 31, #line, "Comment" },
					})
				end
			end
		end

		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(buf, POPUP_NS, 0, -1)
		for _, h in ipairs(hls) do
			local lt = lines[h[1] + 1] or ""
			local ec = (h[3] == nil or h[3] < 0) and #lt or math.min(#lt, h[3])
			if ec > h[2] then
				pcall(vim.api.nvim_buf_set_extmark, buf, POPUP_NS, h[1], h[2], {
					end_row = h[1],
					end_col = ec,
					hl_group = h[4],
				})
			end
		end
		-- Fit popup height nicely
		local desired = math.max(8, math.min(math.floor(vim.o.lines * 0.78), #lines + 1))
		pcall(vim.api.nvim_win_set_height, win, desired)
	end

	local function close_popup()
		if vim.api.nvim_win_is_valid(win) then
			pcall(vim.api.nvim_win_close, win, true)
		end
	end

	local function refresh(force)
		render_popup(latest_accounts_data, nil, true)
		M.fetch(function(data, err)
			render_popup(data, err, false)
			if opts.on_update then
				opts.on_update(data)
			end
		end, { force = force == true })
	end

	vim.keymap.set("n", "q", close_popup, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "<Esc>", close_popup, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "r", function()
		refresh(true)
	end, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "R", function()
		refresh(true)
	end, { buffer = buf, silent = true, nowait = true })

	refresh(opts.force == true)
end

--- Create a dedicated 1-line full-width bottom usage statusbar window in the current tabpage.
---@param opts table|nil { on_refresh?: fun(), on_close?: fun() }
---@return table|nil handle { buf, win, render, close, is_alive }
function M.open_bar(opts)
	opts = opts or {}
	local tab = vim.api.nvim_get_current_tabpage()
	local existing = bar_handles[tab]
	if existing and existing.is_alive() then
		existing.render()
		return existing
	end

	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = "orca_usage_bar"
	pcall(vim.api.nvim_buf_set_name, buf, "orca://usage-bar#" .. tostring(tab))

	local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
		split = "below",
		win = -1,
		height = 1,
	})
	if not ok or not win then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
		return nil
	end

	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].cursorline = false
	vim.wo[win].wrap = false
	vim.wo[win].winfixheight = true
	vim.wo[win].fillchars = "eob: "
	vim.wo[win].winbar = ""
	vim.wo[win].winhighlight = "Normal:StatusLine,EndOfBuffer:StatusLine"
	pcall(function()
		vim.wo[win].winfixbuf = true
	end)
	pcall(function()
		vim.wo[win].statuscolumn = ""
	end)

	local handle
	handle = {
		buf = buf,
		win = win,
		tab = tab,
		is_alive = function()
			return vim.api.nvim_buf_is_valid(buf)
				and vim.api.nvim_win_is_valid(win)
				and vim.api.nvim_win_get_buf(win) == buf
		end,
		render = function(raw_accounts, token_rows)
			if handle.is_alive() then
				M.render_bar_buf(buf, win, raw_accounts, token_rows)
			end
		end,
		close = function()
			if bar_handles[tab] == handle then
				bar_handles[tab] = nil
			end
			if vim.api.nvim_win_is_valid(win) then
				pcall(vim.api.nvim_win_close, win, true)
			end
			if vim.api.nvim_buf_is_valid(buf) then
				pcall(vim.api.nvim_buf_delete, buf, { force = true })
			end
		end,
	}

	bar_handles[tab] = handle

	vim.keymap.set("n", "<CR>", function()
		M.open_popup({
			on_update = function(d)
				handle.render(d)
			end,
		})
	end, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "U", function()
		M.open_popup({
			on_update = function(d)
				handle.render(d)
			end,
		})
	end, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "r", function()
		M.fetch(function(d)
			handle.render(d)
			if opts.on_refresh then
				opts.on_refresh(d)
			end
		end, { force = true })
	end, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "R", function()
		M.fetch(function(d)
			handle.render(d)
			if opts.on_refresh then
				opts.on_refresh(d)
			end
		end, { force = true })
	end, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "q", function()
		if opts.on_close then
			opts.on_close()
		else
			handle.close()
		end
	end, { buffer = buf, silent = true, nowait = true })

	local bar_au = vim.api.nvim_create_augroup("orca_usage_bar_" .. buf, { clear = true })
	vim.api.nvim_create_autocmd("VimResized", {
		group = bar_au,
		callback = function()
			if handle.is_alive() then
				handle.render()
			else
				pcall(vim.api.nvim_del_augroup_by_id, bar_au)
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinEnter", {
		group = bar_au,
		callback = function()
			if not handle.is_alive() then
				pcall(vim.api.nvim_del_augroup_by_id, bar_au)
				return
			end
			if vim.api.nvim_get_current_win() == win and vim.api.nvim_tabpage_is_valid(tab) then
				local wins = vim.api.nvim_tabpage_list_wins(tab)
				if #wins == 1 and #vim.api.nvim_list_tabpages() > 1 then
					handle.close()
				end
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			if bar_handles[tab] == handle then
				bar_handles[tab] = nil
			end
			pcall(vim.api.nvim_del_augroup_by_id, bar_au)
		end,
	})

	handle.render()
	M.fetch(function(d)
		handle.render(d)
	end)
	return handle
end

--- Toggle the 1-line bottom usage statusbar in the current tabpage.
function M.toggle_bar()
	local tab = vim.api.nvim_get_current_tabpage()
	local existing = bar_handles[tab]
	if existing and existing.is_alive() then
		existing.close()
		return false
	end
	return M.open_bar() ~= nil
end

--- Refresh all currently open usage bars (e.g. when live token usage arrives).
function M.refresh_all_bars(raw_accounts)
	for tab, h in pairs(bar_handles) do
		if h and h.is_alive() then
			h.render(raw_accounts)
		else
			bar_handles[tab] = nil
		end
	end
end

return M
