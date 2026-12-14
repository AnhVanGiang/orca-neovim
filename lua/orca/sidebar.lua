local cli = require("orca.cli")
local tree_mod = require("orca.tree")
local mru_mod = require("orca.mru")
local seen_mod = require("orca.seen")
local items_mod = require("orca.items")

local M = {}

local SIDEBAR_NS = vim.api.nvim_create_namespace("orca_docked_sidebar")
local sidebar_by_tab = {} -- [tabpage] = handle

local function esc_wb(s)
	return (tostring(s or ""):gsub("%%", "%%%%"))
end

local function hub_live_state()
	local ok, hub = pcall(require, "orca.hub")
	if ok and hub and type(hub.get_live_state) == "function" then
		return hub.get_live_state()
	end
	return tree_mod.new_live_state()
end

--- Open (or reuse/focus) the far-left Orca Bots & Workspaces sidebar in the current tabpage.
function M.open(opts)
	opts = opts or {}
	local tabpage = vim.api.nvim_get_current_tabpage()
	local anchor_win = vim.api.nvim_get_current_win()
	local width = math.max(22, math.min(44, tonumber(opts.width) or 28))

	tree_mod.ensure_highlights()

	local existing = sidebar_by_tab[tabpage]
	if existing and existing.is_alive() then
		if opts.current_wt then
			existing.set_current_wt(opts.current_wt)
		end
		existing.refresh(false)
		if opts.focus and vim.api.nvim_win_is_valid(existing.win) then
			vim.api.nvim_set_current_win(existing.win)
		end
		return existing
	end

	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].buflisted = false
	vim.bo[buf].filetype = "orca-sidebar"
	vim.bo[buf].modifiable = false
	vim.b[buf].barbecue_entries = nil
	pcall(vim.api.nvim_buf_set_name, buf, "orca://sidebar/" .. tostring(tabpage))

	local ok_win, win = pcall(vim.api.nvim_open_win, buf, opts.focus == true, {
		split = "left",
		win = -1,
		width = width,
	})
	if not ok_win or not win then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
		return nil
	end

	vim.wo[win].wrap = false
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].cursorline = true
	vim.wo[win].winfixwidth = true
	pcall(function()
		vim.wo[win].winfixbuf = true
	end)

	local state = {
		all_wts = {},
		current_wt = opts.current_wt,
		ws_err = nil,
		loading = true,
		rows = {},
		row_map = {},
		global_status = { state = "idle", needs = 0, working = 0 },
		closed = false,
	}

	local function is_alive()
		return not state.closed
			and vim.api.nvim_buf_is_valid(buf)
			and vim.api.nvim_win_is_valid(win)
			and vim.api.nvim_win_get_buf(win) == buf
	end

	local function is_visible()
		return is_alive() and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
	end

	local function close()
		state.closed = true
		if sidebar_by_tab[tabpage] and sidebar_by_tab[tabpage].buf == buf then
			sidebar_by_tab[tabpage] = nil
		end
		if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
			pcall(vim.api.nvim_win_close, win, true)
		end
		if vim.api.nvim_buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_delete, buf, { force = true })
		end
		vim.schedule(function()
			pcall(vim.cmd, "silent! doautocmd WinResized")
		end)
	end

	local function update_winbar()
		if not is_alive() then
			return
		end
		local gs = state.global_status or { needs = 0, working = 0 }
		local parts = { "%#OrcaBrand# 🐋 Orca %#WinBar#" }
		if (gs.needs or 0) > 0 then
			table.insert(parts, " %#OrcaTreeNeedsYou#!" .. gs.needs .. "%#WinBar#")
		end
		if (gs.working or 0) > 0 then
			table.insert(parts, " %#OrcaTreeWorking#● " .. gs.working .. "%#WinBar#")
		end
		table.insert(parts, "%<%#WinBar#%=%#Comment# S:hide ")
		vim.wo[win].winbar = table.concat(parts)
	end

	local function render()
		if not is_alive() then
			return
		end
		local live = hub_live_state()
		local cur_wt = state.current_wt
		if not cur_wt and #state.all_wts > 0 then
			local cwd = vim.fn.getcwd(-1, vim.api.nvim_tabpage_get_number(tabpage))
			cur_wt = cli.find_current_worktree(state.all_wts, cwd)
			state.current_wt = cur_wt
		end
		local cur_id = cur_wt and cli.wt_id(cur_wt) or nil
		local selected_id = cur_id and ("wt:" .. cur_id) or nil

		local hovered_id = nil
		local cur_line = vim.api.nvim_win_get_cursor(win)[1]
		if state.row_map[cur_line] then
			hovered_id = state.row_map[cur_line].id
		end

		local freq_wts = mru_mod.top_workspaces(state.all_wts, 5)
		local local_pins = {}
		for _, fwt in ipairs(freq_wts) do
			local fid = cli.wt_id(fwt)
			if mru_mod.is_pinned(fid) then
				local_pins[fid] = true
			end
		end
		tree_mod.init_workspace_fold(tree_mod.shared_collapsed)
		local rows, global_status = tree_mod.build_rows(state.all_wts, {
			collapsed = tree_mod.shared_collapsed,
			bot_needs = items_mod.bot_needs_counts,
			live_agents = live.agents,
			live_ws_statuses = live.workspace_statuses,
			frequent_wts = freq_wts,
			local_pins = local_pins,
			current_wt_id = cur_id,
			active_gui_ws_id = live.active_gui_ws_id,
		})
		state.rows = rows
		state.global_status = global_status

		local win_w = math.max(20, vim.api.nvim_win_get_width(win))
		local lines, hls, row_map = tree_mod.render_lines(rows, {
			win_w = win_w,
			selected_id = selected_id,
			ws_err = state.ws_err,
			loading = state.loading and #state.all_wts == 0,
		})
		state.row_map = row_map

		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(buf, SIDEBAR_NS, 0, -1)
		for _, h in ipairs(hls) do
			local line_text = lines[h.row + 1] or ""
			local end_col = (h.end_col == nil or h.end_col < 0) and #line_text or math.min(#line_text, h.end_col)
			if end_col > h.col then
				pcall(vim.api.nvim_buf_set_extmark, buf, SIDEBAR_NS, h.row, h.col, {
					end_row = h.row,
					end_col = end_col,
					hl_group = h.hl,
				})
			end
		end

		local target_id = hovered_id or selected_id
		if target_id and #lines > 0 then
			for lnum, r in pairs(row_map) do
				if r.id == target_id then
					pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
					break
				end
			end
		end
		update_winbar()
	end

	local function refresh(force)
		if not is_alive() then
			return
		end
		cli.list_workspaces(function(raw, err)
			if not is_alive() then
				return
			end
			state.loading = false
			if err then
				state.ws_err = err
				render()
				return
			end
			state.ws_err = nil
			state.all_wts = vim.tbl_filter(function(w)
				return not w.isArchived
			end, raw or {})
			render()
		end, {
			force = force == true,
			silent = true,
			on_refresh = function(fresh)
				if not is_alive() then
					return
				end
				state.all_wts = vim.tbl_filter(function(w)
					return not w.isArchived
				end, fresh or {})
				render()
			end,
		})
	end

	local function current_row()
		if not is_alive() then
			return nil
		end
		return state.row_map[vim.api.nvim_win_get_cursor(win)[1]]
	end

	local function toggle_fold(row, want_collapsed)
		if not row then
			return false
		end
		if row.kind ~= "section" and not row.has_children then
			return false
		end
		local next_val = want_collapsed
		if next_val == nil then
			next_val = not (row.collapsed == true)
		end
		tree_mod.shared_collapsed[row.id] = next_val
		render()
		return true
	end

	local function jump_alert(dir)
		local cur = vim.api.nvim_win_get_cursor(win)[1]
		local targets = {}
		for lnum, r in pairs(state.row_map) do
			local st = r.status and r.status.state or "idle"
			if r.kind ~= "section" and r.kind ~= "all" and (st == "needs_you" or st == "working") then
				table.insert(targets, lnum)
			end
		end
		table.sort(targets)
		if #targets == 0 then
			cli.notify("No workspaces currently need you or are working", vim.log.levels.INFO)
			return
		end
		if dir > 0 then
			for _, l in ipairs(targets) do
				if l > cur then
					vim.api.nvim_win_set_cursor(win, { l, 0 })
					return
				end
			end
			vim.api.nvim_win_set_cursor(win, { targets[1], 0 })
		else
			for i = #targets, 1, -1 do
				if targets[i] < cur then
					vim.api.nvim_win_set_cursor(win, { targets[i], 0 })
					return
				end
			end
			vim.api.nvim_win_set_cursor(win, { targets[#targets], 0 })
		end
	end

	local m = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set("n", "q", close, m)
	vim.keymap.set("n", "S", close, m)
	vim.keymap.set("n", "<C-b>", close, m)
	vim.keymap.set("n", "<C-l>", function()
		vim.cmd("wincmd l")
	end, m)
	vim.keymap.set("n", "R", function()
		refresh(true)
	end, m)
	vim.keymap.set("n", "W", function()
		local cur = tree_mod.shared_collapsed["sec:workspaces"] == true
		tree_mod.shared_collapsed["sec:workspaces"] = not cur
		render()
	end, m)
	vim.keymap.set("n", "P", function()
		local row = current_row()
		if row and row.wt then
			local pinned = mru_mod.toggle_pin(row.wt)
			cli.notify((pinned and "Pinned " or "Unpinned ") .. (row.wt.displayName or row.label) .. " in ⭐ FREQUENT")
			render()
		end
	end, m)
	vim.keymap.set("n", "u", function()
		local row = current_row()
		if row and row.wt then
			local cur_unread = row.status and (row.status.state == "unread" or row.status.unread == true)
			local now_unseen = seen_mod.toggle(row.wt, cur_unread)
			cli.notify((now_unseen and "Marked unread: " or "Marked seen: ") .. (row.wt.displayName or row.label))
			render()
		end
	end, m)
	for slot = 1, 5 do
		vim.keymap.set("n", tostring(slot), function()
			require("orca").jump_frequent(slot)
		end, m)
	end
	vim.keymap.set("n", "za", function()
		toggle_fold(current_row(), nil)
	end, m)
	vim.keymap.set("n", "l", function()
		local row = current_row()
		if row and (row.kind == "section" or row.has_children) and row.collapsed then
			toggle_fold(row, false)
		else
			vim.cmd("wincmd l")
		end
	end, m)
	vim.keymap.set("n", "h", function()
		local row = current_row()
		if row and (row.kind == "section" or row.has_children) and not row.collapsed then
			toggle_fold(row, true)
		end
	end, m)
	vim.keymap.set("n", "]a", function()
		jump_alert(1)
	end, m)
	vim.keymap.set("n", "[a", function()
		jump_alert(-1)
	end, m)
	vim.keymap.set("n", "<CR>", function()
		local row = current_row()
		if not row then
			return
		end
		if row.kind == "section" or row.kind == "repo" then
			toggle_fold(row, nil)
		elseif row.kind == "worktree" and row.wt then
			require("orca").open_worktree_tab(row.wt, row.label)
		elseif row.kind == "bot" then
			require("orca.hub").open({ tab = "chat", bot_name = row.bot_name })
		elseif row.kind == "all" then
			require("orca.hub").open()
		end
	end, m)
	vim.keymap.set("n", "o", function()
		local row = current_row()
		if not row then
			require("orca.hub").open()
			return
		end
		if row.kind == "bot" then
			require("orca.hub").open({ bot = row.bot_name })
		elseif row.kind == "worktree" and row.wt then
			require("orca.hub").open({ worktree_id = cli.wt_id(row.wt) })
		else
			require("orca.hub").open()
		end
	end, m)
	vim.keymap.set("n", "O", function()
		local row = current_row()
		if not row then
			return
		end
		if row.kind == "worktree" and row.wt then
			require("orca").activate_worktree_gui(row.wt, row.label)
		elseif row.kind == "bot" then
			require("orca.chat").focus_bot_chat_gui(row.bot_name)
		end
	end, m)

	local au = vim.api.nvim_create_augroup("orca_sidebar_" .. buf, { clear = true })
	vim.api.nvim_create_autocmd("TabEnter", {
		group = au,
		callback = function()
			if not is_alive() then
				pcall(vim.api.nvim_del_augroup_by_id, au)
				return
			end
			if is_visible() then
				render()
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			state.closed = true
			if sidebar_by_tab[tabpage] and sidebar_by_tab[tabpage].buf == buf then
				sidebar_by_tab[tabpage] = nil
			end
			pcall(vim.api.nvim_del_augroup_by_id, au)
		end,
	})

	if not opts.focus and anchor_win and vim.api.nvim_win_is_valid(anchor_win) then
		vim.api.nvim_set_current_win(anchor_win)
	end

	local handle = {
		buf = buf,
		win = win,
		tabpage = tabpage,
		width = width,
		is_alive = is_alive,
		is_visible = is_visible,
		close = close,
		render = render,
		refresh = refresh,
		set_current_wt = function(wt)
			state.current_wt = wt
		end,
	}
	sidebar_by_tab[tabpage] = handle
	render()
	refresh(false)
	return handle
end

function M.is_open(tabpage)
	local tp = tabpage or vim.api.nvim_get_current_tabpage()
	local h = sidebar_by_tab[tp]
	return h ~= nil and h.is_alive()
end

function M.get_win(tabpage)
	local tp = tabpage or vim.api.nvim_get_current_tabpage()
	local h = sidebar_by_tab[tp]
	if h and h.is_alive() then
		return h.win
	end
	return nil
end

function M.close(tabpage)
	local tp = tabpage or vim.api.nvim_get_current_tabpage()
	local h = sidebar_by_tab[tp]
	if h and h.is_alive() then
		h.close()
		return true
	end
	return false
end

--- Toggle the docked far-left Orca Sidebar in the current tabpage.
function M.toggle(opts)
	opts = opts or {}
	local tp = vim.api.nvim_get_current_tabpage()
	local existing = sidebar_by_tab[tp]
	if existing and existing.is_alive() then
		existing.close()
		return false
	end
	M.open(opts)
	return true
end

--- Re-render all visible per-tab sidebars (e.g. after marking a workspace seen/unseen).
function M.refresh_all()
	for tp, h in pairs(sidebar_by_tab) do
		if h and h.is_alive() then
			if h.is_visible() then
				h.render()
			end
		else
			sidebar_by_tab[tp] = nil
		end
	end
end

--- Forward real-time Orca push events to any open per-tab sidebars.
function M.notify_event(evt)
	if type(evt) ~= "table" then
		return
	end
	local needs_refetch = evt.type == "workspace.created" or evt.type == "workspace.removed"
	for tp, h in pairs(sidebar_by_tab) do
		if h and h.is_alive() then
			if needs_refetch then
				h.refresh(true)
			elseif h.is_visible() then
				h.render()
			end
		else
			sidebar_by_tab[tp] = nil
		end
	end
end

return M
