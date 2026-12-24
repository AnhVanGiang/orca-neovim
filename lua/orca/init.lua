local cli = require("orca.cli")
local cache = require("orca.cache")
local chat = require("orca.chat")
local items = require("orca.items")
local mrs = require("orca.mrs")
local bot = require("orca.bot")
local files = require("orca.files")
local comments = require("orca.comments")
local notify = require("orca.notify")
local tree = require("orca.tree")
local mru = require("orca.mru")
local sidebar = require("orca.sidebar")
local usage = require("orca.usage")
local hub = require("orca.hub")

local DEFAULT_CONFIG = {
	hub = {
		layout = "tab", -- "tab" | "float"
		sidebar = true, -- 2-pane Orca GUI layout with left bots/workspaces tree (toggle with S or <C-b>)
		sidebar_width = "auto", -- left tree columns; "auto" = 15% of the screen, 32-48
		usage_bar = true, -- dedicated 1-line bottom agent rate-limits & usage statusbar in :Orca
		collapse_workspaces = true, -- start with the WORKSPACES worktree section collapsed (toggle with W)
		poll_interval_ms = 10000, -- background CLI status sync while :Orca is in the current tab (push events cover live changes)
	},
	worktrees = {
		open = "tab", -- "tab" (single nvim tab per worktree) | "orca_nvim" (separate nvim in Orca)
		picker = "explorer", -- "explorer" (50:50 dir tree + chat) | "files" | "none"
		sidebar = true, -- dock the far-left Orca Bots & Workspaces sidebar in every worktree tab (toggle with S)
		sidebar_width = 28, -- columns for docked Orca sidebar in worktree tabs
		usage_bar = true, -- dock 1-line bottom agent rate-limits statusbar in every worktree tab (:OrcaUsageBar)
		chat_dock = true, -- dock workspace's live agent chat on the right when entering a worktree tab
		chat_width = nil, -- optional fixed width in cols (default: 50% of remaining space)
	},
	nvim = {
		command = "nvim", -- matches Orca plugin setting `command`
		tab_title = "nvim", -- matches Orca plugin setting `tabTitle`
	},
	cache = {
		enabled = true,
		ttl = {
			workspaces = 20,
			items = 20,
			mrs = 90,
			agents = 8,
			bot = 30,
		},
	},
	preload = {
		enabled = true, -- eager async background warm-up after startup (0ms startup impact)
		delay_ms = 400, -- wait briefly after VimEnter/setup before warming caches
		mrs = true, -- warm current tree's MRs/PRs in background
	},
	notifications = {
		enabled = true, -- in-editor vim.notify toasts on live agent status transitions
		on_needs_you = true, -- alert when an agent becomes blocked / waiting
		on_done = true, -- notify when a working agent finishes
		only_outside_hub = false, -- set true to suppress toasts while viewing the :Orca tab
		cooldown_ms = 3000, -- minimum interval per pane+state to avoid duplicate spam
		item_poll_ms = 60000, -- slow background bot-item poll when focused (0 to disable)
		news = true, -- point to :help orca-news once after an update
	},
	comments = {
		sign_text = "◆",
		max_snippet_lines = 3,
		virt_max_len = 64,
		highlight_line = true,
	},
	items = {
		reply_nudge = false, -- false (default: send clean replies) | optional string template with {number}/{status}
	},
	keymaps = {
		enabled = true,
		prefix = "<leader>o", -- string | false (collision-free with LazyVim; remap in one line or set false)
		force = false, -- never overwrite existing user/LazyVim mappings unless explicitly true
		hub = "O",
		tabs = "t",
		jump = "j",
		worktrees = "w",
		worktrees_all = "W",
		agents = "a",
		items = "i",
		message = "m",
		message_pick = "M",
		read = "r",
		chat_dock = "C",
		sidebar = "S",
		launch = "L",
		usage = "u",
		mrs = "p",
		files = "c",
		ref = "y",
		paste = "Y",
		open_file = "o",
		diff_file = "D",
		comment_add = "n",
		comment_list = "N",
		comment_send = "s",
		frequent_slots = 5, -- binds <prefix>1 .. <prefix>5 for Harpoon-style frequent/pinned workspace jumps (set 0 to disable)
	},
}

local M = {
	config = vim.deepcopy(DEFAULT_CONFIG),
	cache = cache,
	comments = comments,
	_setup_done = false,
}

local preload_scheduled = false
local item_poll_started = false
local item_poll_timer = nil
local item_poll_seeded = false

local registered_keymaps = {}

local order_worktrees = cli.order_worktrees

local function switch_or_create_nvim_terminal(wt, selector, display_name)
	local tab_title = (M.config.nvim and M.config.nvim.tab_title) or "nvim"
	local base_cmd = (M.config.nvim and M.config.nvim.command) or "nvim"
	cli.run({ "terminal", "list", "--worktree", selector, "--json" }, function(res, list_err)
		if list_err then
			cli.notify("Could not list terminals for " .. display_name .. ": " .. list_err, vim.log.levels.WARN)
			return
		end
		local terminals = res and res.terminals or {}
		for _, term in ipairs(terminals) do
			if cli.is_nvim_terminal(term, tab_title) and term.handle then
				cli.run({ "terminal", "switch", "--terminal", term.handle, "--json" }, function(_, sw_err)
					if sw_err then
						cli.notify("Failed to switch to nvim terminal: " .. sw_err, vim.log.levels.ERROR)
					end
				end)
				return
			end
		end
		local ws_id = type(wt) == "table" and cli.wt_id(wt) or selector
		local sock = cli.socket_path_for(ws_id)
		local launch_cmd = cli.build_nvim_launch_command(base_cmd, sock)
		cli.run({
			"terminal",
			"create",
			"--worktree",
			selector,
			"--title",
			tab_title,
			"--command",
			launch_cmd,
			"--focus",
			"--json",
		}, function(_, create_err)
			if create_err then
				cli.notify("Failed to launch nvim in " .. display_name .. ": " .. create_err, vim.log.levels.ERROR)
			end
		end)
	end)
end

local function focus_or_create_nvim(wt, display_name)
	local selector = cli.wt_selector(wt)
	if cli.is_folder_workspace(wt) then
		switch_or_create_nvim_terminal(wt, selector, display_name)
		return
	end
	cli.run({ "worktree", "activate", "--worktree", selector, "--json" }, function(_, act_err)
		if act_err then
			cli.notify("Failed to activate worktree: " .. act_err, vim.log.levels.ERROR)
			return
		end
		switch_or_create_nvim_terminal(wt, selector, display_name)
	end)
end

local function find_code_win_in_tab(tabpage)
	for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tabpage or 0)) do
		local b = vim.api.nvim_win_get_buf(w)
		local ft = vim.bo[b].filetype or ""
		local bname = vim.api.nvim_buf_get_name(b)
		if not vim.startswith(ft, "snacks_") and not vim.startswith(bname, "orca://") and vim.bo[b].buftype == "" then
			return w
		end
	end
	return nil
end

local function open_worktree_dir_tree(path, left_win, dock_handle, half_width)
	local dock_win = dock_handle and dock_handle.win or nil
	local tabpage = vim.api.nvim_get_current_tabpage()
	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.explorer then
		local picker = snacks.explorer({
			cwd = path,
			layout = {
				preset = "sidebar",
				preview = false,
				layout = { position = "left", width = half_width },
			},
			win = {
				list = {
					keys = {
						["<CR>"] = "orca_confirm",
					},
				},
				input = {
					keys = {
						["<CR>"] = { "orca_confirm", mode = { "n", "i" } },
					},
				},
			},
			actions = {
				orca_confirm = function(p, item, action)
					item = item or p:current()
					if not item or item.dir then
						local ok_act, exp_actions = pcall(require, "snacks.explorer.actions")
						if ok_act and exp_actions and exp_actions.actions and exp_actions.actions.confirm then
							return exp_actions.actions.confirm(p, item, action)
						end
						return
					end
					local code_win = find_code_win_in_tab(tabpage)
					if not code_win then
						local anchor = (dock_win and vim.api.nvim_win_is_valid(dock_win)) and dock_win
							or vim.api.nvim_get_current_win()
						local new_buf = vim.api.nvim_create_buf(true, false)
						local ok_w, new_win = pcall(vim.api.nvim_open_win, new_buf, true, { split = "left", win = anchor })
						if ok_w and new_win then
							code_win = new_win
							local side_w = math.min(34, math.max(24, math.floor(vim.o.columns * 0.18)))
							if p.layout and p.layout.root and p.layout.root.opts then
								p.layout.root.opts.width = side_w
								pcall(function()
									p.layout:update()
								end)
							end
							if dock_win and vim.api.nvim_win_is_valid(dock_win) then
								pcall(
									vim.api.nvim_win_set_width,
									dock_win,
									math.max(40, math.min(64, math.floor(vim.o.columns * 0.34)))
								)
							end
							local sb_win = sidebar.get_win(tabpage)
							if sb_win and vim.api.nvim_win_is_valid(sb_win) then
								local sb_w = tonumber(M.config.worktrees and M.config.worktrees.sidebar_width) or 28
								pcall(vim.api.nvim_win_set_width, sb_win, sb_w)
							end
						end
					end
					if code_win and vim.api.nvim_win_is_valid(code_win) then
						p.main = code_win
						vim.api.nvim_set_current_win(code_win)
						vim.cmd.edit(vim.fn.fnameescape(item.file))
					end
				end,
			},
			on_close = function()
				vim.schedule(function()
					if not vim.api.nvim_tabpage_is_valid(tabpage) then
						return
					end
					if not find_code_win_in_tab(tabpage) and dock_win and vim.api.nvim_win_is_valid(dock_win) then
						local new_buf = vim.api.nvim_create_buf(true, false)
						pcall(vim.api.nvim_open_win, new_buf, true, { split = "left", win = dock_win })
					end
				end)
			end,
		})
		-- Close the initial blank placeholder buffer so the tab opens as a clean 50:50 [Dir Tree | Chat] split
		if left_win and vim.api.nvim_win_is_valid(left_win) then
			local lb = vim.api.nvim_win_get_buf(left_win)
			local is_empty_placeholder = vim.api.nvim_buf_get_name(lb) == ""
				and not vim.bo[lb].modified
				and vim.bo[lb].buftype == ""
			if is_empty_placeholder and #vim.api.nvim_tabpage_list_wins(tabpage) > 2 then
				pcall(vim.api.nvim_win_close, left_win, true)
			end
		end
		if dock_win and vim.api.nvim_win_is_valid(dock_win) then
			pcall(vim.api.nvim_win_set_width, dock_win, half_width)
		end
		if picker and picker.layout then
			pcall(function()
				picker.layout:update()
			end)
		end
		return picker
	end

	local has_oil, oil = pcall(require, "oil")
	if has_oil and type(oil.open) == "function" then
		if left_win and vim.api.nvim_win_is_valid(left_win) then
			vim.api.nvim_set_current_win(left_win)
		end
		pcall(oil.open, path)
		if dock_win and vim.api.nvim_win_is_valid(dock_win) then
			pcall(vim.api.nvim_win_set_width, dock_win, half_width)
		end
		return
	end

	if left_win and vim.api.nvim_win_is_valid(left_win) then
		vim.api.nvim_set_current_win(left_win)
	end
	if vim.fn.exists(":Explore") == 2 then
		if vim.g.netrw_liststyle == nil then
			vim.g.netrw_liststyle = 3
		end
		pcall(vim.cmd, "Explore " .. vim.fn.fnameescape(path))
		if dock_win and vim.api.nvim_win_is_valid(dock_win) then
			pcall(vim.api.nvim_win_set_width, dock_win, half_width)
		end
	end
end

local function rebalance_worktree_panes(sb_handle, side_w, picker, dock_handle, half_width)
	if picker and picker.layout and picker.layout.root and picker.layout.root.opts then
		picker.layout.root.opts.width = half_width
		if sb_handle and sb_handle.is_alive() then
			pcall(vim.api.nvim_win_set_width, sb_handle.win, side_w)
		end
		if picker.layout.root.win and vim.api.nvim_win_is_valid(picker.layout.root.win) then
			pcall(vim.api.nvim_win_set_width, picker.layout.root.win, half_width)
		end
		if dock_handle and dock_handle.is_alive() then
			pcall(vim.api.nvim_win_set_width, dock_handle.win, half_width)
		end
		pcall(function()
			picker.layout:update()
		end)
		if sb_handle and sb_handle.is_alive() then
			pcall(vim.api.nvim_win_set_width, sb_handle.win, side_w)
		end
	else
		if sb_handle and sb_handle.is_alive() then
			pcall(vim.api.nvim_win_set_width, sb_handle.win, side_w)
		end
		if dock_handle and dock_handle.is_alive() then
			pcall(vim.api.nvim_win_set_width, dock_handle.win, half_width)
		end
		if sb_handle and sb_handle.is_alive() then
			pcall(vim.api.nvim_win_set_width, sb_handle.win, side_w)
		end
	end
end

local function is_diffview_tab(tp)
	local wins = vim.api.nvim_tabpage_list_wins(tp)
	if #wins == 0 then
		return false
	end
	local has_diffview = false
	for _, w in ipairs(wins) do
		local b = vim.api.nvim_win_get_buf(w)
		local name = vim.api.nvim_buf_get_name(b)
		local ft = vim.bo[b].filetype or ""
		if vim.startswith(name, "orca://") then
			return false
		end
		if vim.startswith(name, "diffview://") or vim.startswith(ft, "Diffview") then
			has_diffview = true
		end
	end
	return has_diffview
end

--- Open or reuse a Neovim tab :tcd'd to wt.path inside this single nvim instance,
--- docking the far-left Orca Sidebar + 50:50 Dir Tree & Live Workspace Chat (Orca ADE layout).
function M.open_worktree_tab(wt, display_name, opts)
	opts = opts or {}
	local path = wt and wt.path
	if type(path) ~= "string" or path == "" then
		cli.notify("No filesystem path for " .. tostring(display_name), vim.log.levels.WARN)
		return
	end
	if type(wt) == "table" and cli.wt_id(wt) ~= "" then
		mru.record_visit(wt)
	end
	local target = cli.normalize_path(path)
	local hub_tab = hub.get_tabpage and hub.get_tabpage() or nil
	local want_dock = opts.open_chat ~= false
		and (M.config.worktrees and M.config.worktrees.chat_dock ~= false)
		and type(wt) == "table"
		and cli.wt_id(wt) ~= ""
	local want_sidebar = opts.sidebar ~= false
		and (M.config.worktrees and M.config.worktrees.sidebar ~= false)
	local want_usage_bar = opts.usage_bar ~= false
		and (M.config.worktrees and M.config.worktrees.usage_bar ~= false)
	local cfg_side_w = tonumber(M.config.worktrees and M.config.worktrees.sidebar_width)
		or tonumber(M.config.hub and M.config.hub.sidebar_width)
		or 28
	local side_w = math.min(cfg_side_w, math.max(22, math.floor(vim.o.columns * 0.25)))
	local rem_cols = want_sidebar and math.max(40, vim.o.columns - side_w - 2) or vim.o.columns
	local half_width = tonumber(M.config.worktrees and M.config.worktrees.chat_width)
		or math.max(24, math.floor(rem_cols * 0.50))

	local picker_mode = opts.picker or (M.config.worktrees and M.config.worktrees.picker) or "explorer"

	for idx, tp in ipairs(vim.api.nvim_list_tabpages()) do
		if tp ~= hub_tab and not is_diffview_tab(tp) then
			local tab_cwd = cli.normalize_path(vim.fn.getcwd(-1, idx))
			if tab_cwd == target then
				vim.api.nvim_set_current_tabpage(tp)
				local existing_wins = vim.api.nvim_tabpage_list_wins(tp)
				local single_empty_win = nil
				if #existing_wins == 1 then
					local b = vim.api.nvim_win_get_buf(existing_wins[1])
					if vim.api.nvim_buf_get_name(b) == "" and not vim.bo[b].modified and vim.bo[b].buftype == "" then
						single_empty_win = existing_wins[1]
					end
				end
				if single_empty_win then
					-- Upgrade a brand-new blank tab (e.g. initial tab 1) into the full 3-pane layout
					local dock_handle = nil
					if want_dock then
						dock_handle = chat.open_dock({
							wt = wt,
							label = display_name,
							session_id = opts.session_id,
							width = half_width,
							focus = false,
						})
					end
					local picker = nil
					if picker_mode == "explorer" then
						picker = open_worktree_dir_tree(path, single_empty_win, dock_handle, half_width)
					end
					local sb_handle = nil
					if want_sidebar then
						sb_handle = sidebar.open({
							width = side_w,
							current_wt = wt,
							focus = false,
						})
					end
					if want_usage_bar then
						usage.open_bar()
					end
					rebalance_worktree_panes(sb_handle, side_w, picker, dock_handle, half_width)
				elseif opts.session_id and want_dock then
					-- Explicit session deep-link: retarget or open dock without disturbing existing widths/sidebar
					chat.open_dock({
						wt = wt,
						label = display_name,
						session_id = opts.session_id,
						focus = false,
					})
				end
				cli.notify("Switched to workspace: " .. (display_name or vim.fs.basename(path)))
				return
			end
		end
	end

	vim.cmd.tabnew()
	vim.cmd.tcd(vim.fn.fnameescape(path))
	local left_win = vim.api.nvim_get_current_win()
	local dock_handle = nil
	if want_dock then
		dock_handle = chat.open_dock({
			wt = wt,
			label = display_name,
			session_id = opts.session_id,
			width = half_width,
			focus = false,
		})
	end
	local picker = nil
	if picker_mode == "explorer" then
		picker = open_worktree_dir_tree(path, left_win, dock_handle, half_width)
	elseif picker_mode == "files" then
		local has_snacks, snacks = pcall(require, "snacks")
		if has_snacks and snacks.picker then
			snacks.picker.files({ cwd = path })
		end
	end
	local sb_handle = nil
	if want_sidebar then
		sb_handle = sidebar.open({
			width = side_w,
			current_wt = wt,
			focus = false,
		})
	end
	if want_usage_bar then
		usage.open_bar()
	end
	rebalance_worktree_panes(sb_handle, side_w, picker, dock_handle, half_width)
end

function M.open_worktree(wt, display_name, opts)
	local mode = M.config.worktrees and M.config.worktrees.open or "tab"
	if mode == "orca_nvim" then
		focus_or_create_nvim(wt, display_name)
	else
		M.open_worktree_tab(wt, display_name, opts)
	end
end

function M.toggle_chat_dock(opts)
	return chat.toggle_dock(opts)
end

--- Jump directly to Frequent/Pinned workspace slot 1..5 (`<leader>o1`..`<leader>o5`).
function M.jump_frequent(slot)
	local idx = tonumber(slot)
	if not idx or idx < 1 then
		return
	end
	cli.list_workspaces(function(raw)
		local top = mru.top_workspaces(raw or {}, math.max(5, idx))
		local wt = top[idx]
		if not wt then
			cli.notify(string.format("No workspace in ⭐ FREQUENT slot [%d] yet (press P in sidebar to pin)", idx), vim.log.levels.INFO)
			return
		end
		local label = wt.displayName or wt.bot or cli.short_branch(wt.branch) or cli.repo_label(wt)
		if cli.is_folder_workspace(wt) and type(wt.bot) == "string" and wt.bot ~= "" then
			mru.record_visit(wt)
			M.open_hub("chat", { bot_name = wt.bot })
		else
			M.open_worktree(wt, label)
		end
	end, { silent = true })
end

function M.launch_agent(opts)
	return chat.launch_agent(opts)
end

local function activate_worktree_gui(wt_or_id, display_name)
	local is_folder = false
	local selector
	if type(wt_or_id) == "table" then
		is_folder = cli.is_folder_workspace(wt_or_id)
		selector = cli.wt_selector(wt_or_id)
	else
		is_folder = vim.startswith(wt_or_id, "folder:")
		selector = is_folder and wt_or_id or ("id:" .. wt_or_id)
	end
	if is_folder then
		local bot_name = type(wt_or_id) == "table" and (wt_or_id.bot or wt_or_id.displayName) or display_name
		local home_sid = nil
		if type(wt_or_id) == "table" and type(wt_or_id.agents) == "table" then
			for _, ag in ipairs(wt_or_id.agents) do
				if type(ag.orcaSessionId) == "string" and ag.orcaSessionId ~= "" then
					home_sid = ag.orcaSessionId
					break
				end
			end
		end
		chat.focus_bot_chat_gui(bot_name, home_sid)
		return
	end
	cli.run({ "worktree", "activate", "--worktree", selector, "--json" }, function(_, err)
		if err then
			cli.notify("Failed to activate " .. display_name .. ": " .. err, vim.log.levels.ERROR)
		end
	end)
end

local function build_worktree_preview(wt)
	local lines = {
		"Workspace: " .. (wt.displayName or ""),
		"Kind:      " .. (wt.workspaceKind or "git"),
		"Repo:      " .. cli.repo_label(wt),
		"Branch:    " .. cli.short_branch(wt.branch),
		"Path:      " .. (wt.path or ""),
		"Status:    " .. (wt.workspaceStatus or wt.status or "none"),
	}
	if type(wt.bot) == "string" and wt.bot ~= "" then
		table.insert(lines, "Bot:       " .. wt.bot)
	end
	local pid = cli.parent_id_of(wt)
	if pid then
		table.insert(lines, "Parent:    " .. pid)
	end
	if type(wt.liveTerminalCount) == "number" and wt.liveTerminalCount > 0 then
		table.insert(lines, "Terminals: " .. wt.liveTerminalCount)
	end
	if type(wt.comment) == "string" and wt.comment ~= "" then
		table.insert(lines, "")
		table.insert(lines, "Comment:   " .. wt.comment)
	end
	if type(wt.linkedItems) == "table" and #wt.linkedItems > 0 then
		table.insert(lines, "")
		table.insert(lines, "Linked:")
		for _, item in ipairs(wt.linkedItems) do
			local label = item.title or item.identifier or item.url or vim.inspect(item)
			table.insert(lines, "  - " .. tostring(label))
		end
	end
	return table.concat(lines, "\n")
end

function M.pick_worktrees(opts)
	opts = opts or {}
	local include_archived = opts.include_archived == true
	local requested_scope = opts.scope or "tree"
	local force = opts.force == true
	local cwd = vim.uv.cwd() or ""

	local function render_picker(raw)
		local all_visible = {}
		for _, wt in ipairs(raw or {}) do
			if include_archived or not wt.isArchived then
				table.insert(all_visible, wt)
			end
		end
		if #all_visible == 0 then
			cli.notify("No Orca workspaces found", vim.log.levels.WARN)
			return
		end

		local current_wt = cli.find_current_worktree(all_visible, cwd)
		local family, family_root = cli.get_family_subtree(all_visible, current_wt)
		local has_family = family ~= nil and #family > 1
		local active_scope = (requested_scope == "tree" and has_family) and "tree" or "all"
		local scoped = active_scope == "tree" and family or all_visible

		local ordered = order_worktrees(scoped)
		local list = {}
		for _, entry in ipairs(ordered) do
			local wt = entry.wt
			local repo = cli.repo_label(wt)
			local branch = cli.short_branch(wt.branch)
			local is_current = current_wt ~= nil and cli.wt_id(wt) == cli.wt_id(current_wt)
			local indent = entry.depth > 0 and (string.rep("  ", entry.depth - 1) .. "↳ ") or ""
			local marker = is_current and "* " or "  "
			local name = wt.displayName or vim.fs.basename(wt.path or "")
			local search_text = table.concat({ repo, name, branch, wt.bot or "", wt.path or "", wt.comment or "" }, " ")
			table.insert(list, {
				text = search_text,
				wt = wt,
				repo = repo,
				branch = branch,
				name = name,
				marker = marker,
				indent = indent,
				is_current = is_current,
				preview = { text = build_worktree_preview(wt), ft = "yaml" },
			})
		end

		local title
		local cr_lbl = (M.config.worktrees and M.config.worktrees.open == "orca_nvim") and "orca-nvim" or "tab"
		if active_scope == "tree" and family_root then
			title = string.format(
				"Orca Tree: %s (%d) · <CR> %s · <C-o> orca-nvim · <C-d> diff · <C-l> lazygit · <C-r> refresh · <C-a> all",
				family_root.displayName or cli.repo_label(family_root),
				#list,
				cr_lbl
			)
		elseif has_family then
			title = string.format(
				"Orca Workspaces (all: %d) · <CR> %s · <C-o> orca-nvim · <C-d> diff · <C-l> lazygit · <C-r> refresh · <C-a> tree",
				#list,
				cr_lbl
			)
		else
			title = string.format(
				"Orca Workspaces (%d) · <CR> %s · <C-o> orca-nvim · <C-d> diff · <C-l> lazygit · <C-r> refresh",
				#list,
				cr_lbl
			)
		end

		local has_snacks, snacks = pcall(require, "snacks")
		if has_snacks and snacks.picker then
			snacks.picker.pick({
				title = title,
				items = list,
				preview = "preview",
				format = function(item)
					local ret = {}
					table.insert(ret, { item.marker, item.is_current and "DiagnosticOk" or "Comment" })
					if item.indent ~= "" then
						table.insert(ret, { item.indent, "Comment" })
					end
					table.insert(ret, { item.repo, cli.is_folder_workspace(item.wt) and "Special" or "Directory" })
					table.insert(ret, { " / ", "Comment" })
					local name_hl = item.is_current and "Title" or "Normal"
					if item.glyph_hl == "OrcaTreeNeedsYou" then
						name_hl = "OrcaTreeNeedsYouName"
					elseif item.glyph_hl == "OrcaTreeUnread" then
						name_hl = "OrcaTreeUnreadName"
					elseif item.glyph_hl == "OrcaTreeWorking" then
						name_hl = "OrcaTreeWorkingName"
					elseif item.glyph_hl == "OrcaTreeDone" and not item.is_current then
						name_hl = "OrcaTreeDoneName"
					elseif item.glyph_hl == "Comment" and not item.is_current then
						name_hl = "OrcaTreeIdleName"
					end
					table.insert(ret, { item.name, name_hl })
					if item.branch ~= "" and item.branch ~= item.name then
						table.insert(ret, { "  (" .. item.branch .. ")", "DiagnosticInfo" })
					end
					if item.wt.unread or item.wt.isUnread then
						table.insert(ret, { " ●", "DiagnosticWarn" })
					end
					return ret
				end,
				confirm = function(picker, item)
					picker:close()
					if item and item.wt then
						M.open_worktree(item.wt, item.name)
					end
				end,
				actions = {
					open_orca_nvim = function(picker, item)
						picker:close()
						if item and item.wt then
							focus_or_create_nvim(item.wt, item.name)
						end
					end,
					open_gui = function(picker, item)
						picker:close()
						if item and item.wt then
							activate_worktree_gui(item.wt, item.name)
						end
					end,
					tcd_local = function(picker, item)
						picker:close()
						if item and item.wt and item.wt.path then
							vim.cmd.tcd(vim.fn.fnameescape(item.wt.path))
							cli.notify("tcd -> " .. item.wt.path)
						end
					end,
					open_lazygit = function(picker, item)
						picker:close()
						if item and item.wt and item.wt.path then
							mrs.open_lazygit(item.wt.path)
						end
					end,
					open_diffview = function(picker, item)
						picker:close()
						if item and item.wt and item.wt.path then
							mrs.open_diffview(item.wt.path, "main")
						end
					end,
					toggle_scope = function(picker)
						if not has_family then
							return
						end
						picker:close()
						M.pick_worktrees({
							include_archived = include_archived,
							scope = active_scope == "tree" and "all" or "tree",
						})
					end,
					refresh_worktrees = function(picker)
						picker:close()
						M.pick_worktrees({
							include_archived = include_archived,
							scope = active_scope,
							force = true,
						})
					end,
				},
				win = {
					input = {
						keys = {
							["<C-o>"] = { "open_orca_nvim", mode = { "i", "n" } },
							["<C-g>"] = { "open_gui", mode = { "i", "n" } },
							["<C-c>"] = { "tcd_local", mode = { "i", "n" } },
							["<C-l>"] = { "open_lazygit", mode = { "i", "n" } },
							["<C-d>"] = { "open_diffview", mode = { "i", "n" } },
							["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
							["<C-r>"] = { "refresh_worktrees", mode = { "i", "n" } },
						},
					},
				},
			})
			return
		end

		vim.ui.select(list, {
			prompt = title,
			format_item = function(item)
				return string.format("%s%s%s / %s (%s)", item.marker, item.indent, item.repo, item.name, item.branch)
			end,
		}, function(choice)
			if choice and choice.wt then
				M.open_worktree(choice.wt, choice.name)
			end
		end)
	end

	if type(opts.preloaded) == "table" and not force then
		render_picker(opts.preloaded)
		return
	end

	cli.list_workspaces(function(raw, err)
		if err then
			cli.notify("Failed to list workspaces: " .. err, vim.log.levels.ERROR)
			return
		end
		render_picker(raw)
	end, { force = force })
end

local function tab_active_file_label(tp)
	for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tp)) do
		local b = vim.api.nvim_win_get_buf(w)
		local name = vim.api.nvim_buf_get_name(b)
		local ft = vim.bo[b].filetype or ""
		if
			name ~= ""
			and not vim.startswith(name, "orca://")
			and not vim.startswith(name, "diffview://")
			and not vim.startswith(ft, "snacks_")
			and vim.bo[b].buftype == ""
		then
			return vim.fs.basename(name)
		end
	end
	return ""
end

--- Build unified quick-switcher entries: Main Orca Hub -> open Neovim tabs -> remaining Orca workspaces.
function M.build_tab_switch_items(raw_wts)
	local items_list = {}
	local hub_tab = hub.get_tabpage and hub.get_tabpage() or nil
	local cur_tp = vim.api.nvim_get_current_tabpage()
	local live = hub.get_live_state and hub.get_live_state() or tree.new_live_state()
	local live_sum = tree.live_summary(live)
	local bot_needs = items.bot_needs_counts or {}
	local total_needs = (items.last_needs_you_count or 0) + (live_sum.needs or 0)

	local visible_wts = {}
	local wt_by_path = {}
	for _, wt in ipairs(raw_wts or {}) do
		if not wt.isArchived then
			table.insert(visible_wts, wt)
			if type(wt.path) == "string" and wt.path ~= "" then
				wt_by_path[cli.normalize_path(wt.path)] = wt
			end
		end
	end

	-- 1. Main Orca Hub (always pinned at #1)
	local hub_badges = {}
	if total_needs > 0 then
		table.insert(hub_badges, "!" .. total_needs)
	end
	if (live_sum.working or 0) > 0 then
		table.insert(hub_badges, "● " .. live_sum.working)
	end
	local hub_status_txt = table.concat(hub_badges, " ")
	local hub_is_cur = hub_tab ~= nil and hub_tab == cur_tp
	table.insert(items_list, {
		kind = "hub",
		tabpage = hub_tab,
		is_current = hub_is_cur,
		tag = hub_tab and "[open]" or "[hub]",
		glyph = "🐋",
		glyph_hl = "Special",
		repo = "Orca",
		name = "Main Orca Hub",
		branch = hub_status_txt,
		detail = hub_tab and "Items · MRs · Chat · Agents · Bot · Files" or "Open tabbed Orca hub",
		text = "orca hub main dashboard items mrs chat agents bot files " .. (hub_tab and "open" or ""),
		preview = {
			text = "◆ Main Orca Hub\n\nAll Bots, Workspaces, Items, MRs, Chat, Agents, and Files.\nStatus: "
				.. (hub_tab and "Open in tab" or "Closed (will open on <CR>)")
				.. (hub_status_txt ~= "" and ("\nAlerts: " .. hub_status_txt) or ""),
		},
	})

	-- 2. Currently open non-hub Neovim tabs
	local open_wt_ids = {}
	for idx, tp in ipairs(vim.api.nvim_list_tabpages()) do
		if tp ~= hub_tab then
			local tab_cwd = cli.normalize_path(vim.fn.getcwd(-1, idx))
			local is_diff = is_diffview_tab(tp)
			local wt = wt_by_path[tab_cwd]
			if wt and not is_diff then
				open_wt_ids[cli.wt_id(wt)] = true
			end
			local st = wt
					and tree.evaluate_worktree_status(wt, live.agents, wt.bot and bot_needs[wt.bot] or 0, live.workspace_statuses)
				or nil
			local style = st and tree.status_style(st) or { glyph = "○", hl = "DiagnosticOk" }
			local repo = wt and cli.repo_label(wt) or (is_diff and "Diffview" or "Tab")
			local name = wt and (wt.displayName or cli.short_branch(wt.branch) or vim.fs.basename(tab_cwd))
				or (tab_cwd ~= "" and vim.fs.basename(tab_cwd) or ("Tab " .. idx))
			local branch = wt and cli.short_branch(wt.branch) or ""
			local file_lbl = tab_active_file_label(tp)
			local tag = is_diff and string.format("[diff %d]", idx) or string.format("[tab %d]", idx)
			local preview_txt = wt and build_worktree_preview(wt)
				or string.format("Tab %d\nCWD: %s%s", idx, tab_cwd, file_lbl ~= "" and ("\nFile: " .. file_lbl) or "")
			table.insert(items_list, {
				kind = "open_tab",
				tabpage = tp,
				tab_idx = idx,
				wt = wt,
				is_current = tp == cur_tp,
				is_diff = is_diff,
				tag = tag,
				glyph = style.glyph,
				glyph_hl = style.hl,
				repo = repo,
				name = name,
				branch = branch,
				detail = file_lbl,
				text = table.concat({ "open", "tab", tag, repo, name, branch, file_lbl, tab_cwd }, " "),
				preview = { text = preview_txt },
			})
		end
	end

	-- 3. Remaining Orca workspaces (not currently open in a worktree tab), frequent/pinned first then urgency
	local slot_map = mru.slot_map(visible_wts, 5)
	local unopened = {}
	for _, wt in ipairs(visible_wts) do
		local id = cli.wt_id(wt)
		if not open_wt_ids[id] and type(wt.path) == "string" and wt.path ~= "" then
			local st = tree.evaluate_worktree_status(wt, live.agents, wt.bot and bot_needs[wt.bot] or 0, live.workspace_statuses)
			table.insert(unopened, { wt = wt, status = st, slot = slot_map[id] })
		end
	end
	table.sort(unopened, function(a, b)
		if (a.slot ~= nil) ~= (b.slot ~= nil) then
			return a.slot ~= nil
		end
		if a.slot and b.slot and a.slot ~= b.slot then
			return a.slot < b.slot
		end
		if (a.status.rank or 0) ~= (b.status.rank or 0) then
			return (a.status.rank or 0) > (b.status.rank or 0)
		end
		return (a.wt.lastActivityAt or 0) > (b.wt.lastActivityAt or 0)
	end)

	for _, entry in ipairs(unopened) do
		local wt = entry.wt
		local st = entry.status
		local style = tree.status_style(st)
		local repo = cli.repo_label(wt)
		local name = wt.displayName or cli.short_branch(wt.branch) or vim.fs.basename(wt.path)
		local branch = cli.short_branch(wt.branch)
		local is_active = (st.rank or 0) >= (tree.STATUS_RANK.active or 2)
		local tag = entry.slot and string.format("⭐[%d]", entry.slot) or (is_active and "[active]" or "[sleep]")
		table.insert(items_list, {
			kind = "worktree",
			wt = wt,
			slot = entry.slot,
			is_current = false,
			tag = tag,
			glyph = style.glyph,
			glyph_hl = style.hl,
			repo = repo,
			name = name,
			branch = branch,
			detail = "",
			text = table.concat({
				entry.slot and ("frequent " .. tostring(entry.slot)) or "",
				is_active and "active" or "sleeping",
				repo,
				name,
				branch,
				wt.bot or "",
				wt.path or "",
			}, " "),
			preview = { text = build_worktree_preview(wt) },
		})
	end

	return items_list
end

--- Unified quick-switcher for Main Orca Hub, currently open worktree tabs, and all Orca workspaces.
function M.pick_tabs(opts)
	opts = opts or {}
	local force = opts.force == true

	local function show_picker(raw_wts)
		tree.ensure_highlights()
		local list = M.build_tab_switch_items(raw_wts)
		local title = "Orca Quick Switch · <CR> jump · <C-p> pin · <C-x> close tab · <C-g> Orca GUI · <C-r> refresh"

		local function jump_to(item)
			if not item then
				return
			end
			if item.kind == "hub" then
				M.open_hub()
			elseif item.kind == "open_tab" and item.tabpage and vim.api.nvim_tabpage_is_valid(item.tabpage) then
				vim.api.nvim_set_current_tabpage(item.tabpage)
			elseif item.wt then
				M.open_worktree(item.wt, item.name)
			end
		end

		local has_snacks, snacks = pcall(require, "snacks")
		if has_snacks and snacks.picker then
			snacks.picker.pick({
				title = title,
				items = list,
				preview = "preview",
				format = function(item)
					local ret = {}
					table.insert(ret, { item.is_current and "* " or "  ", item.is_current and "DiagnosticOk" or "Comment" })
					table.insert(ret, { item.glyph .. " ", item.glyph_hl or "Normal" })
					local tag_hl = (item.kind == "hub" or item.slot ~= nil) and "Special"
						or (item.kind == "open_tab" and (item.is_diff and "DiagnosticWarn" or "DiagnosticInfo") or "Comment")
					table.insert(ret, { string.format("%-9s ", item.tag or ""), tag_hl })
					table.insert(ret, { item.repo, item.kind == "hub" and "Special" or "Directory" })
					table.insert(ret, { " / ", "Comment" })
					local name_hl = item.is_current and "Title" or "Normal"
					if item.glyph_hl == "OrcaTreeNeedsYou" then
						name_hl = "OrcaTreeNeedsYouName"
					elseif item.glyph_hl == "OrcaTreeUnread" then
						name_hl = "OrcaTreeUnreadName"
					elseif item.glyph_hl == "OrcaTreeWorking" then
						name_hl = "OrcaTreeWorkingName"
					elseif item.glyph_hl == "OrcaTreeDone" and not item.is_current then
						name_hl = "OrcaTreeDoneName"
					elseif item.glyph_hl == "Comment" and not item.is_current then
						name_hl = "OrcaTreeIdleName"
					end
					table.insert(ret, { item.name, name_hl })
					if item.branch and item.branch ~= "" and item.branch ~= item.name then
						table.insert(ret, { "  (" .. item.branch .. ")", "DiagnosticInfo" })
					end
					if item.detail and item.detail ~= "" then
						table.insert(ret, { "  " .. item.detail, "Comment" })
					end
					return ret
				end,
				confirm = function(picker, item)
					picker:close()
					jump_to(item)
				end,
				actions = {
					pin_workspace = function(picker, item)
						if not item or not item.wt then
							return
						end
						local pinned = mru.toggle_pin(item.wt)
						cli.notify((pinned and "Pinned " or "Unpinned ") .. (item.name or "workspace") .. " in ⭐ FREQUENT")
						picker:close()
						M.pick_tabs({ force = false })
					end,
					close_tab = function(picker, item)
						if not item or not item.tabpage or not vim.api.nvim_tabpage_is_valid(item.tabpage) then
							return
						end
						if #vim.api.nvim_list_tabpages() <= 1 then
							cli.notify("Cannot close the last remaining tab", vim.log.levels.WARN)
							return
						end
						picker:close()
						local tabnr = vim.api.nvim_tabpage_get_number(item.tabpage)
						pcall(vim.cmd, tostring(tabnr) .. "tabclose")
						M.pick_tabs({ force = false })
					end,
					open_gui = function(picker, item)
						picker:close()
						if item and item.wt then
							activate_worktree_gui(item.wt, item.name)
						end
					end,
					refresh_tabs = function(picker)
						picker:close()
						M.pick_tabs({ force = true })
					end,
				},
				win = {
					input = {
						keys = {
							["<C-p>"] = { "pin_workspace", mode = { "i", "n" } },
							["<C-x>"] = { "close_tab", mode = { "i", "n" } },
							["<C-g>"] = { "open_gui", mode = { "i", "n" } },
							["<C-r>"] = { "refresh_tabs", mode = { "i", "n" } },
						},
					},
				},
			})
			return
		end

		vim.ui.select(list, {
			prompt = "Orca Quick Switch:",
			format_item = function(item)
				local cur = item.is_current and "* " or "  "
				local br = (item.branch and item.branch ~= "" and item.branch ~= item.name) and (" (" .. item.branch .. ")") or ""
				return string.format("%s%s %-9s %s / %s%s", cur, item.glyph, item.tag or "", item.repo, item.name, br)
			end,
		}, jump_to)
	end

	cli.list_workspaces(function(raw)
		show_picker(raw or {})
	end, { force = force, silent = true })
end

local function show_agents_picker(agents, family_ids, family_root, requested_scope)
	local has_family = family_ids ~= nil
	local scoped = agents
	local active_scope = "all"
	if requested_scope == "tree" and has_family then
		local in_tree = {}
		for _, ag in ipairs(agents) do
			if ag.worktreeId and family_ids[ag.worktreeId] then
				table.insert(in_tree, ag)
			end
		end
		if #in_tree > 0 then
			scoped = in_tree
			active_scope = "tree"
		end
	end

	local state_hl = {
		working = "DiagnosticInfo",
		waiting = "DiagnosticWarn",
		blocked = "DiagnosticError",
		done = "DiagnosticOk",
	}
	local list = {}
	for _, ag in ipairs(scoped) do
		local title = (type(ag.title) == "string" and ag.title ~= "") and ag.title
			or ((ag.kind or "agent") .. ":" .. (ag.agent or "agent"))
		local preview_lines = {
			"Agent:     " .. (ag.agent or "") .. " (" .. (ag.kind or "") .. ")",
			"State:     " .. (ag.state or ""),
			"Workspace: " .. (ag.repo or "Bots") .. " / " .. (ag.workspace or ""),
			"Session:   " .. (ag.orcaSessionId or ""),
		}
		if type(ag.lastAssistantMessage) == "string" and ag.lastAssistantMessage ~= "" then
			table.insert(preview_lines, "")
			table.insert(preview_lines, ag.lastAssistantMessage)
		end
		table.insert(list, {
			text = table.concat({ ag.state or "", ag.agent or "", ag.repo or "", ag.workspace or "", title }, " "),
			ag = ag,
			title = title,
			state_hl = state_hl[ag.state] or "Comment",
			preview = { text = table.concat(preview_lines, "\n"), ft = "markdown" },
		})
	end

	local title
	if active_scope == "tree" and family_root then
		title = string.format(
			"Orca Agents: %s (%d) · <CR> open · <C-r> read · <C-f> refresh · <C-a> all",
			family_root.displayName or cli.repo_label(family_root),
			#list
		)
	elseif has_family then
		title = string.format("Orca Agents (all: %d) · <CR> open · <C-r> read · <C-f> refresh · <C-a> tree", #list)
	else
		title = string.format("Orca Agents (%d) · <CR> open · <C-r> read · <C-f> refresh", #list)
	end

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		snacks.picker.pick({
			title = title,
			items = list,
			preview = "preview",
			format = function(item)
				local ag = item.ag
				return {
					{ string.format("%-8s", ag.state or ""), item.state_hl },
					{ " " .. (ag.agent or "agent"), "Function" },
					{ "  " .. (ag.repo or "Bots") .. "/" .. (ag.workspace or ""), "Directory" },
					{ "  " .. item.title, "Normal" },
				}
			end,
			confirm = function(picker, item)
				picker:close()
				if item and item.ag and item.ag.worktreeId then
					activate_worktree_gui(item.ag.worktreeId, item.ag.workspace or item.title)
				end
			end,
			actions = {
				read_chat = function(picker, item)
					picker:close()
					if item and item.ag and item.ag.orcaSessionId then
						chat.open_reader(item.ag.orcaSessionId, item.ag.workspace or item.title)
					end
				end,
				toggle_scope = function(picker)
					if not has_family then
						return
					end
					picker:close()
					show_agents_picker(agents, family_ids, family_root, active_scope == "tree" and "all" or "tree")
				end,
				refresh_agents = function(picker)
					picker:close()
					M.pick_agents({ scope = active_scope, force = true })
				end,
			},
			win = {
				input = {
					keys = {
						["<C-r>"] = { "read_chat", mode = { "i", "n" } },
						["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
						["<C-f>"] = { "refresh_agents", mode = { "i", "n" } },
					},
				},
			},
		})
		return
	end

	vim.ui.select(list, {
		prompt = title,
		format_item = function(item)
			return string.format(
				"[%s] %s %s/%s — %s",
				item.ag.state,
				item.ag.agent,
				item.ag.repo or "Bots",
				item.ag.workspace,
				item.title
			)
		end,
	}, function(choice)
		if choice and choice.ag and choice.ag.worktreeId then
			activate_worktree_gui(choice.ag.worktreeId, choice.ag.workspace or choice.title)
		end
	end)
end

function M.pick_agents(opts)
	opts = opts or {}
	local requested_scope = opts.scope or "tree"
	local force = opts.force == true
	local cwd = vim.uv.cwd() or ""

	local function open_with(agents, all_wts)
		if #agents == 0 then
			cli.notify("No active Orca agents", vim.log.levels.INFO)
			return
		end
		local family_ids, family_root = nil, nil
		local wts = all_wts or {}
		local current_wt = cli.find_current_worktree(wts, cwd)
		local family, root = cli.get_family_subtree(wts, current_wt)
		if family and #family > 1 then
			family_ids = {}
			for _, wt in ipairs(family) do
				family_ids[cli.wt_id(wt)] = true
			end
			family_root = root
		end
		show_agents_picker(agents, family_ids, family_root, requested_scope)
	end

	if type(opts.preloaded) == "table" and not force then
		open_with(opts.preloaded, opts.preloaded_wts)
		return
	end

	cli.list_agents(function(agents, err)
		if err then
			cli.notify("Failed to list Orca agents: " .. err, vim.log.levels.ERROR)
			return
		end
		cli.list_workspaces(function(all_wts)
			open_with(agents or {}, all_wts)
		end, { force = force })
	end, { force = force })
end

--- Eagerly warm Orca resources (workspaces, bot/items, agents, and current tree's MRs) asynchronously
--- in the background without blocking startup or showing errors if Orca isn't running.
function M.preload(opts)
	opts = opts or {}
	if not opts.force and (not M.config.preload or M.config.preload.enabled == false) then
		return false
	end
	if not opts.force and #vim.api.nvim_list_uis() == 0 then
		return false
	end
	if not cli.orca_bin() then
		return false
	end

	local cwd = opts.cwd or vim.uv.cwd() or ""
	local preload_mrs = opts.mrs ~= nil and opts.mrs or (M.config.preload and M.config.preload.mrs ~= false)
	local done_cb = opts.on_done

	cli.list_workspaces(function(raw, err)
		if err or type(raw) ~= "table" then
			if done_cb then
				done_cb(false)
			end
			return
		end
		local visible = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw)
		local current = cli.find_current_worktree(visible, cwd)
		local family, root = cli.get_family_subtree(visible, current)
		local bot_name = (root and root.bot) or (current and current.bot)

		local pending = 1 -- agents
		local function finish_one()
			pending = pending - 1
			if pending == 0 and done_cb then
				done_cb(true)
			end
		end

		-- Warm agents + bot list cache (makes standalone global :Orca TUI instant even from ~)
		cli.list_agents(function()
			finish_one()
		end, { silent = true, force = opts.force })

		pending = pending + 2
		cli.list_bots(function()
			finish_one()
		end, { silent = true, force = opts.force })
		usage.fetch(function()
			finish_one()
		end, { force = opts.force })

		-- Warm bot items + bot overview (also populates statusline needs-you count)
		if type(bot_name) == "string" and bot_name ~= "" then
			pending = pending + 2
			items.fetch_items_for_bots({ bot_name }, function()
				finish_one()
			end, { silent = true, force = opts.force })

			local bot_path = (root and cli.is_folder_workspace(root) and root.path)
				or (current and cli.is_folder_workspace(current) and current.path)
				or nil
			local ws_id = (root and cli.is_folder_workspace(root) and cli.wt_id(root))
				or (current and cli.is_folder_workspace(current) and cli.wt_id(current))
				or nil
			bot.load_overview({
				bot_name = bot_name,
				bot_path = bot_path,
				workspace_id = ws_id,
				auto_scope = "bot",
				silent = true,
				force = opts.force,
			}, function()
				finish_one()
			end)
		end

		-- Warm current tree's MRs/PRs (slowest backend CLI calls)
		local mr_targets = (family and #family > 1) and family or (current and { current } or {})
		if preload_mrs and #mr_targets > 0 then
			pending = pending + 1
			mrs.fetch_mrs_parallel(mr_targets, function()
				finish_one()
			end, { force = opts.force })
		end
	end, { silent = true, force = opts.force })

	return true
end

function M.pick_items(opts)
	items.pick_items(opts)
end

function M.open_item(number)
	items.open_item_detail(number)
end

function M.message_bot(opts)
	chat.message(opts)
end

function M.read_bot(opts)
	chat.read(opts)
end

function M.pick_mrs(opts)
	mrs.pick_mrs(opts)
end

function M.pick_touched_files(opts)
	files.pick_touched_files(opts)
end

function M.drop_reference(opts)
	chat.drop_reference(opts)
end

function M.paste_to_terminal(opts)
	chat.send_terminal_message(opts)
end

function M.add_comment(opts)
	return comments.add(opts)
end

function M.list_comments()
	comments.list()
end

function M.send_comments(opts)
	comments.send(opts)
end

function M.clear_comments()
	comments.clear()
	cli.notify("Cleared review comment queue", vim.log.levels.INFO)
end

--- RPC entrypoint for orca-neovim plugin (`--remote-expr`): switch/open a worktree tab or file:line.
function M.open_path(path, line, col)
	if type(path) ~= "string" or path == "" then
		return "empty"
	end
	local st = vim.uv.fs_stat(path)
	if st and st.type == "directory" then
		M.open_worktree_tab({ path = path }, vim.fs.basename(path))
		return "ok"
	end
	if st and st.type == "file" then
		local dir = vim.fs.dirname(path)
		M.open_worktree_tab({ path = dir }, vim.fs.basename(dir))
		vim.cmd.edit(vim.fn.fnameescape(path))
		if type(line) == "number" and line > 0 then
			pcall(vim.api.nvim_win_set_cursor, 0, { line, math.max(0, (tonumber(col) or 1) - 1) })
		end
		return "ok"
	end
	return "not_found"
end

M.focus_worktree_nvim = focus_or_create_nvim
M.activate_worktree_gui = activate_worktree_gui

--- RPC entrypoint for Orca desktop worker real-time push events (`agent.status.changed`, `workspace.*`).
function M.on_event(evt)
	return hub.on_event(evt)
end

function M.open_hub(tab, opts)
	opts = opts or {}
	local hcfg = M.config.hub or {}
	local ncfg = M.config.notifications or {}
	if ncfg.enabled ~= false and ncfg.news ~= false then
		require("orca.news").announce()
	end
	hub.open({
		tab = tab,
		layout = opts.layout or hcfg.layout or "tab",
		sidebar = opts.sidebar ~= nil and opts.sidebar or (hcfg.sidebar == false and false or nil),
		sidebar_width = opts.sidebar_width or hcfg.sidebar_width,
		usage_bar = opts.usage_bar ~= nil and opts.usage_bar or (hcfg.usage_bar ~= false),
		collapse_workspaces = opts.collapse_workspaces,
		poll_interval_ms = opts.poll_interval_ms or hcfg.poll_interval_ms or 10000,
		focus = opts.focus,
		files_docs_only = opts.files_docs_only == true,
		workspace_id = opts.workspace_id,
		bot_name = opts.bot_name,
		node_id = opts.node_id,
		session_id = opts.session_id,
		chat_label = opts.chat_label,
	})
end

function M.toggle_sidebar(opts)
	local hub_tp = hub.get_tabpage and hub.get_tabpage() or nil
	if hub_tp and vim.api.nvim_get_current_tabpage() == hub_tp then
		return hub.toggle_sidebar()
	end
	local w = (opts and opts.width)
		or tonumber(M.config.worktrees and M.config.worktrees.sidebar_width)
		or tonumber(M.config.hub and M.config.hub.sidebar_width)
		or 28
	return sidebar.toggle(vim.tbl_extend("force", { width = w }, opts or {}))
end

--- Jump directly to the latest alerted agent or bot item (`:OrcaJump` / `<leader>oj`).
function M.jump_to_attention()
	local target = notify.get_last_attention()
	if target then
		if target.kind == "item" then
			M.open_hub("items", {
				bot_name = target.bot_name,
				focus = "detail",
			})
			return true
		end
		M.open_hub("chat", {
			workspace_id = target.workspaceId or target.workspaceListId,
			session_id = target.sessionId,
			chat_label = target.title,
			focus = "detail",
		})
		return true
	end
	M.open_hub("items", { focus = "tree" })
	return false
end

function M.open_current_file()
	local path = vim.api.nvim_buf_get_name(0)
	if path == "" then
		cli.notify("Current buffer has no file path", vim.log.levels.WARN)
		return
	end
	local cursor = vim.api.nvim_win_get_cursor(0)
	local line = tostring(cursor[1])
	local col = tostring(cursor[2] + 1)
	cli.run({ "file", "open", path, "--line", line, "--column", col, "--focus", "--json" }, function(_, err)
		if err then
			cli.notify("Failed to open file in Orca: " .. err, vim.log.levels.ERROR)
		end
	end)
end

function M.diff_current_file()
	local path = vim.api.nvim_buf_get_name(0)
	if path == "" then
		cli.notify("Current buffer has no file path", vim.log.levels.WARN)
		return
	end
	cli.run({ "file", "diff", path, "--focus", "--json" }, function(_, err)
		if err then
			cli.notify("Failed to open diff in Orca: " .. err, vim.log.levels.ERROR)
		end
	end)
end

function M.open_changed_files()
	cli.run({ "file", "open-changed", "--mode", "diff", "--focus", "--json" }, function(_, err)
		if err then
			cli.notify("Failed to open changed files in Orca: " .. err, vim.log.levels.ERROR)
		end
	end)
end

function M.open_usage(opts)
	usage.open_popup(opts)
end

function M.toggle_usage_bar()
	return usage.toggle_bar()
end

function M.usage_statusline()
	return usage.statusline()
end

--- Compact statusline component for lualine/statusline (returns "" when nothing is pending).
function M.statusline()
	local parts = {}
	local c_count = comments.count()
	if c_count > 0 then
		table.insert(parts, string.format("◆ %d", c_count))
	end
	local live = hub.get_live_summary and hub.get_live_summary() or { needs = 0, working = 0 }
	local ny = (items.last_needs_you_count or 0) + (live.needs or 0)
	if ny > 0 then
		table.insert(parts, string.format("! %d", ny))
	end
	if (live.working or 0) > 0 then
		table.insert(parts, string.format("● %d", live.working))
	end
	if #parts == 0 then
		return ""
	end
	return "Orca " .. table.concat(parts, " ")
end

local function find_existing_keymap(mode, lhs)
	local info = vim.fn.maparg(lhs, mode, false, true)
	if type(info) == "table" and next(info) ~= nil then
		return info
	end
	return nil
end

local function clear_registered_keymaps()
	for _, entry in ipairs(registered_keymaps) do
		local existing = find_existing_keymap(entry.mode, entry.lhs)
		if existing and type(existing.desc) == "string" and vim.startswith(existing.desc, "Orca:") then
			pcall(vim.keymap.del, entry.mode, entry.lhs)
		end
	end
	registered_keymaps = {}
end

local function register_keymaps(km)
	clear_registered_keymaps()
	if type(km) ~= "table" or km.enabled == false then
		return
	end
	local prefix = km.prefix
	if type(prefix) ~= "string" or prefix == "" then
		return
	end
	local force = km.force == true

	local function bind(mode, suffix, fn, desc)
		if type(suffix) ~= "string" or suffix == "" then
			return
		end
		local lhs = prefix .. suffix
		local modes = type(mode) == "table" and mode or { mode }
		for _, m in ipairs(modes) do
			if not force then
				local existing = find_existing_keymap(m, lhs)
				if existing and not (type(existing.desc) == "string" and vim.startswith(existing.desc, "Orca:")) then
					goto continue
				end
			end
			vim.keymap.set(m, lhs, fn, { silent = true, desc = desc })
			table.insert(registered_keymaps, { mode = m, lhs = lhs })
			::continue::
		end
	end

	bind("n", km.hub, function()
		M.open_hub()
	end, "Orca: Open tabbed hub (:Orca)")
	bind("n", km.tabs, function()
		M.pick_tabs()
	end, "Orca: Quick-switch Orca hub & worktree tabs (:OrcaTabs)")
	bind("n", km.jump, function()
		M.jump_to_attention()
	end, "Orca: Jump to latest needs-you agent or item (:OrcaJump)")
	bind("n", km.worktrees, function()
		M.pick_worktrees({ scope = "tree" })
	end, "Orca: Worktrees (this tree)")
	bind("n", km.worktrees_all, function()
		M.pick_worktrees({ scope = "all" })
	end, "Orca: Worktrees (all)")
	bind("n", km.agents, function()
		M.pick_agents({ scope = "tree" })
	end, "Orca: Agents (this tree)")
	bind("n", km.items, function()
		M.pick_items({ scope = "bot" })
	end, "Orca: Bot items (needs-you & open)")
	bind("n", km.message, function()
		M.message_bot({ visual = false })
	end, "Orca: Message tree bot (with file:line)")
	bind("v", km.message, function()
		M.message_bot({ visual = true })
	end, "Orca: Message tree bot (with selection)")
	bind("n", km.message_pick, function()
		M.message_bot({ pick = true })
	end, "Orca: Message any bot / chat")
	bind("n", km.read, function()
		M.read_bot()
	end, "Orca: Read bot chat in float")
	bind("n", km.chat_dock, function()
		M.toggle_chat_dock()
	end, "Orca: Toggle right-side workspace chat dock")
	bind("n", km.sidebar, function()
		M.toggle_sidebar()
	end, "Orca: Toggle left Orca Bots & Workspaces sidebar")
	bind("n", km.launch, function()
		M.launch_agent()
	end, "Orca: Launch a new agent chat (pick agent, model, effort)")
	bind("n", km.usage, function()
		M.open_usage()
	end, "Orca: Agent usage & rate limits (:OrcaUsage)")
	bind("n", km.mrs, function()
		M.pick_mrs({ scope = "tree" })
	end, "Orca: Open MRs/PRs (this tree)")
	bind("n", km.files, function()
		M.pick_touched_files({})
	end, "Orca: Touched/changed files (+N -M)")
	bind("n", km.ref, function()
		M.drop_reference({ visual = false })
	end, "Orca: Drop file:line ref into terminal agent")
	bind("v", km.ref, function()
		M.drop_reference({ visual = true })
	end, "Orca: Drop file:L1-L2 ref into terminal agent")
	bind("n", km.paste, function()
		M.paste_to_terminal({ visual = false, submit = false })
	end, "Orca: Paste into terminal agent (no Enter)")
	bind("v", km.paste, function()
		M.paste_to_terminal({ visual = true, submit = false })
	end, "Orca: Paste selection into terminal agent (no Enter)")
	bind("n", km.open_file, function()
		M.open_current_file()
	end, "Orca: Open file at cursor in GUI")
	bind("n", km.diff_file, function()
		M.diff_current_file()
	end, "Orca: Open file diff in GUI")
	bind("n", km.comment_add, function()
		M.add_comment({ visual = false })
	end, "Orca: Add review comment on line")
	bind("v", km.comment_add, function()
		M.add_comment({ visual = true })
	end, "Orca: Add review comment on selection")
	bind("n", km.comment_list, function()
		M.list_comments()
	end, "Orca: List / edit / delete queued review comments")
	bind("n", km.comment_send, function()
		M.send_comments()
	end, "Orca: Send batched review comments")
	local slots = tonumber(km.frequent_slots) or 0
	for slot = 1, math.min(9, slots) do
		bind("n", tostring(slot), function()
			M.jump_frequent(slot)
		end, string.format("Orca: Jump to ⭐ FREQUENT workspace [%d]", slot))
	end
end

function M.setup(opts)
	opts = opts or {}
	local normalized = vim.deepcopy(opts)
	if normalized.keymaps == false then
		normalized.keymaps = { enabled = false, prefix = false }
	end
	if normalized.prefix ~= nil then
		normalized.keymaps = type(normalized.keymaps) == "table" and normalized.keymaps or {}
		if normalized.prefix == false or normalized.prefix == "" then
			normalized.keymaps.enabled = false
			normalized.keymaps.prefix = false
		else
			normalized.keymaps.enabled = true
			normalized.keymaps.prefix = normalized.prefix
		end
		normalized.prefix = nil
	end

	M.config = vim.tbl_deep_extend("force", vim.deepcopy(DEFAULT_CONFIG), normalized)
	M._setup_done = true
	cache.configure(M.config.cache)
	comments.setup(M.config.comments)
	items.configure(M.config.items)
	notify.setup(M.config.notifications)
	register_keymaps(M.config.keymaps)
	require("orca.split").setup()
	local km = M.config.keymaps
	if type(km) == "table" and km.enabled ~= false and type(km.prefix) == "string" and km.prefix ~= "" and type(km.jump) == "string" and km.jump ~= "" then
		notify.set_jump_hint(km.prefix .. km.jump)
	else
		notify.set_jump_hint(":OrcaJump")
	end

	-- Slow FocusGained/FocusLost-gated background bot-item poll so bot `needs-you` items
	-- update statusline and emit toasts even while :Orca is closed.
	local item_poll_ms = M.config.notifications and tonumber(M.config.notifications.item_poll_ms) or 60000
	if not item_poll_started and item_poll_ms > 0 and #vim.api.nvim_list_uis() > 0 then
		item_poll_started = true
		local bg_focused = true
		local function poll_bot_items()
			if not bg_focused or vim.v.exiting ~= 0 then
				return
			end
			cli.list_bots(function(bots)
				if not bots or #bots == 0 then
					return
				end
				local names = {}
				for _, b in ipairs(bots) do
					if type(b.name) == "string" and b.name ~= "" then
						table.insert(names, b.name)
					end
				end
				if #names == 0 then
					return
				end
				items.fetch_items_for_bots(names, function(list)
					local hub_tp = hub.get_tabpage()
					local hub_visible = hub_tp ~= nil and vim.api.nvim_get_current_tabpage() == hub_tp
					local silent_seed = not item_poll_seeded
					item_poll_seeded = true
					notify.sync_items(list, { silent_seed = silent_seed, hub_visible = hub_visible })
					pcall(vim.cmd.redrawstatus)
				end, { force = true, silent = true })
			end, { force = false, silent = true })
		end
		local function start_item_timer()
			if item_poll_timer then
				return
			end
			item_poll_timer = vim.uv.new_timer()
			item_poll_timer:start(item_poll_ms, item_poll_ms, function()
				vim.schedule(poll_bot_items)
			end)
		end
		local function stop_item_timer()
			if item_poll_timer then
				pcall(item_poll_timer.stop, item_poll_timer)
				pcall(item_poll_timer.close, item_poll_timer)
				item_poll_timer = nil
			end
		end
		local item_au = vim.api.nvim_create_augroup("orca_bg_item_poll", { clear = true })
		vim.api.nvim_create_autocmd("FocusLost", {
			group = item_au,
			callback = function()
				bg_focused = false
				stop_item_timer()
			end,
		})
		vim.api.nvim_create_autocmd("FocusGained", {
			group = item_au,
			callback = function()
				bg_focused = true
				start_item_timer()
			end,
		})
		vim.api.nvim_create_autocmd("VimLeavePre", {
			group = item_au,
			callback = stop_item_timer,
		})
		start_item_timer()
	end

	-- Schedule non-blocking eager background preload once on interactive Neovim startup
	if not preload_scheduled and M.config.preload and M.config.preload.enabled ~= false and #vim.api.nvim_list_uis() > 0 then
		preload_scheduled = true
		local delay = tonumber(M.config.preload.delay_ms) or 400
		local function kick_preload()
			vim.defer_fn(function()
				M.preload()
			end, math.max(0, delay))
		end
		if vim.v.vim_did_enter == 1 then
			kick_preload()
		else
			vim.api.nvim_create_autocmd("VimEnter", {
				once = true,
				callback = kick_preload,
			})
		end
	end

	local hub_subcommands = {
		"tabs",
		"launch",
		"usage",
		"tree",
		"sidebar",
		"jump",
		"items",
		"worktrees",
		"mrs",
		"chat",
		"agents",
		"bot",
		"files",
		"docs",
		"comments",
		"message",
		"open",
		"diff",
	}
	vim.api.nvim_create_user_command("Orca", function(cmd_opts)
		local sub = vim.trim(cmd_opts.args or ""):lower()
		if sub == "" then
			M.open_hub()
		elseif sub == "tabs" then
			M.pick_tabs()
		elseif sub == "launch" then
			M.launch_agent()
		elseif sub == "usage" then
			M.open_usage()
		elseif sub == "tree" then
			M.open_hub(nil, { focus = "tree" })
		elseif sub == "sidebar" then
			M.toggle_sidebar()
		elseif sub == "jump" then
			M.jump_to_attention()
		elseif sub == "docs" then
			M.open_hub("files", { files_docs_only = true })
		elseif
			sub == "items"
			or sub == "worktrees"
			or sub == "mrs"
			or sub == "chat"
			or sub == "agents"
			or sub == "bot"
			or sub == "files"
		then
			M.open_hub(sub)
		elseif sub == "comments" then
			M.list_comments()
		elseif sub == "message" then
			M.message_bot({ pick = cmd_opts.bang })
		elseif sub == "open" then
			M.open_current_file()
		elseif sub == "diff" then
			M.diff_current_file()
		else
			cli.notify("Unknown :Orca tab '" .. sub .. "' (use: " .. table.concat(hub_subcommands, ", ") .. ")", vim.log.levels.WARN)
		end
	end, {
		nargs = "?",
		bang = true,
		complete = function(arg_lead)
			return vim.tbl_filter(function(s)
				return vim.startswith(s, arg_lead)
			end, hub_subcommands)
		end,
		desc = "Open unified Orca tabbed hub (:Orca [items|worktrees|mrs|chat|agents|bot|comments])",
	})

	vim.api.nvim_create_user_command("OrcaWorktrees", function(cmd_opts)
		M.pick_worktrees({ include_archived = cmd_opts.bang, scope = "tree" })
	end, { bang = true, desc = "Pick an Orca workspace in this tree (! includes archived)" })

	vim.api.nvim_create_user_command("OrcaTabs", function(cmd_opts)
		M.pick_tabs({ force = cmd_opts.bang })
	end, { bang = true, desc = "Quick-switch between Main Orca Hub, open worktree tabs, and workspaces" })

	vim.api.nvim_create_user_command("OrcaWorktreesAll", function(cmd_opts)
		M.pick_worktrees({ include_archived = cmd_opts.bang, scope = "all" })
	end, { bang = true, desc = "Pick any Orca workspace (! includes archived)" })

	vim.api.nvim_create_user_command("OrcaAgents", function()
		M.pick_agents({ scope = "tree" })
	end, { desc = "Pick an active Orca agent (scoped to current tree)" })

	vim.api.nvim_create_user_command("OrcaAgentsAll", function()
		M.pick_agents({ scope = "all" })
	end, { desc = "Pick any active Orca agent" })

	vim.api.nvim_create_user_command("OrcaItems", function(cmd_opts)
		M.pick_items({ scope = cmd_opts.bang and "all" or "bot" })
	end, { bang = true, desc = "Pick Orca bot items (! shows all bots)" })

	vim.api.nvim_create_user_command("OrcaItem", function(cmd_opts)
		local num = tonumber(cmd_opts.args)
		if not num then
			cli.notify("Usage: :OrcaItem <number>", vim.log.levels.WARN)
			return
		end
		M.open_item(num)
	end, { nargs = 1, desc = "Open one Orca bot item by number" })

	vim.api.nvim_create_user_command("OrcaMessage", function(cmd_opts)
		M.message_bot({ pick = cmd_opts.bang })
	end, { bang = true, desc = "Message current tree's bot (! picks any chat)" })

	vim.api.nvim_create_user_command("OrcaRead", function(cmd_opts)
		M.read_bot({ pick = cmd_opts.bang })
	end, { bang = true, desc = "Read current tree's bot chat (! picks any chat)" })

	vim.api.nvim_create_user_command("OrcaChat", function()
		M.toggle_chat_dock()
	end, { desc = "Toggle right-side docked live workspace agent chat in current tab" })

	local split = require("orca.split")
	vim.api.nvim_create_user_command("OrcaSplit", split.command, split.command_opts)
	vim.api.nvim_create_user_command("OrcaPane", split.pane_command, split.pane_command_opts)

	vim.api.nvim_create_user_command("OrcaSidebar", function()
		M.toggle_sidebar()
	end, { desc = "Toggle left docked Orca Bots & Workspaces sidebar in current tab" })

	vim.api.nvim_create_user_command("OrcaLaunch", function(cmd_opts)
		M.launch_agent({ surface = cmd_opts.bang and "terminal" or "chat" })
	end, { bang = true, desc = "Launch a new Orca agent chat in this worktree (pick agent, model, effort; ! = terminal)" })

	vim.api.nvim_create_user_command("OrcaUsage", function(cmd_opts)
		M.open_usage({ force = cmd_opts.bang == true })
	end, { bang = true, desc = "Show Orca agent rate limits, managed accounts & token usage (! forces refresh)" })

	vim.api.nvim_create_user_command("OrcaUsageBar", function()
		M.toggle_usage_bar()
	end, { desc = "Toggle 1-line bottom agent rate-limits statusbar in the current tab" })

	vim.api.nvim_create_user_command("OrcaMRs", function(cmd_opts)
		M.pick_mrs({ scope = cmd_opts.bang and "all" or "tree" })
	end, { bang = true, desc = "Pick open MRs/PRs in this tree (! checks all worktrees)" })

	vim.api.nvim_create_user_command("OrcaFiles", function(cmd_opts)
		M.pick_touched_files({ scope = cmd_opts.bang and "tree" or nil, choose = cmd_opts.args == "pick" })
	end, {
		bang = true,
		nargs = "?",
		complete = function()
			return { "pick" }
		end,
		desc = "Pick agent-touched/changed files (! whole tree, `pick` chooses the workspace or bot)",
	})

	vim.api.nvim_create_user_command("OrcaComment", function(cmd_opts)
		local add_opts = {}
		if cmd_opts.range > 0 then
			add_opts.start_line = cmd_opts.line1
			add_opts.end_line = cmd_opts.line2
		end
		if type(cmd_opts.args) == "string" and vim.trim(cmd_opts.args) ~= "" then
			add_opts.text = cmd_opts.args
		end
		M.add_comment(add_opts)
	end, { range = true, nargs = "*", desc = "Add a queued code-review comment on line or visual range" })

	vim.api.nvim_create_user_command("OrcaComments", function()
		M.list_comments()
	end, { desc = "List, jump to, edit, delete, or send queued review comments" })

	local send_targets = { "workspace", "bot", "paste", "submit", "clipboard", "menu" }
	vim.api.nvim_create_user_command("OrcaCommentsSend", function(cmd_opts)
		local target = vim.trim(cmd_opts.args or ""):lower()
		M.send_comments({ target = target ~= "" and target or nil })
	end, {
		nargs = "?",
		complete = function(arg_lead)
			return vim.tbl_filter(function(s)
				return vim.startswith(s, arg_lead)
			end, send_targets)
		end,
		desc = "Send queued code-review comments (default: agent in each file's workspace; bot | paste | submit | clipboard | menu)",
	})

	vim.api.nvim_create_user_command("OrcaCommentsClear", function()
		M.clear_comments()
	end, { desc = "Clear all queued code-review comments and extmarks" })

	vim.api.nvim_create_user_command("OrcaRef", function()
		M.drop_reference({ visual = false })
	end, { desc = "Drop file:line reference into live Orca agent terminal (no Enter)" })

	vim.api.nvim_create_user_command("OrcaPaste", function(cmd_opts)
		M.paste_to_terminal({ visual = false, submit = cmd_opts.bang })
	end, { bang = true, desc = "Paste context/prompt into Orca terminal agent (! submits with Enter)" })

	vim.api.nvim_create_user_command("OrcaOpenFile", function()
		M.open_current_file()
	end, { desc = "Open current file at cursor in Orca GUI" })

	vim.api.nvim_create_user_command("OrcaDiffFile", function()
		M.diff_current_file()
	end, { desc = "Open current file diff in Orca GUI" })

	vim.api.nvim_create_user_command("OrcaOpenChanged", function()
		M.open_changed_files()
	end, { desc = "Open all changed files in Orca diff view" })

	vim.api.nvim_create_user_command("OrcaPreload", function(cmd_opts)
		M.preload({ force = cmd_opts.bang == true })
		cli.notify("Warming Orca caches in background...", vim.log.levels.INFO)
	end, { bang = true, desc = "Warm Orca caches (workspaces, items, agents, MRs) in background (! forces bypass)" })

	vim.api.nvim_create_user_command("OrcaJump", function()
		M.jump_to_attention()
	end, { desc = "Jump directly to the latest needs-you agent or bot item in :Orca" })

	vim.api.nvim_create_user_command("OrcaCacheClear", function()
		cache.clear()
		cli.notify("Cleared Orca in-memory cache", vim.log.levels.INFO)
	end, { desc = "Clear Orca in-memory resource cache" })

	vim.api.nvim_create_user_command("OrcaNotifyTest", function(cmd_opts)
		local kind = vim.trim(cmd_opts.args or ""):lower()
		notify.test(kind ~= "" and kind or "needs_you")
	end, {
		nargs = "?",
		complete = function(arg_lead)
			return vim.tbl_filter(function(s)
				return vim.startswith(s, arg_lead)
			end, { "needs_you", "done" })
		end,
		desc = "Preview an Orca in-editor agent notification toast (needs_you | done)",
	})
end

return M
