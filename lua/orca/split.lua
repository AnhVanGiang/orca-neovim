local M = {}
local cli = require("orca.cli")
local chat = require("orca.chat")
local hub = require("orca.hub")

local function valid_anchor(layout)
	return vim.api.nvim_win_is_valid(layout.anchor)
		and vim.api.nvim_win_get_tabpage(layout.anchor) == vim.api.nvim_get_current_tabpage()
end

function M.open_window(layout, buf)
	if not valid_anchor(layout) then
		cli.notify("The Orca split's source window is no longer in the current tab", vim.log.levels.WARN)
		return
	end
	local anchor = layout.anchor
	local dock = chat.get_dock_for_window(anchor)
	local transcript, reply
	if dock then
		transcript, reply = dock.win, dock.get_input_box()
	else
		transcript, reply = hub.get_chat_windows(anchor)
	end
	local reply_height
	if reply and reply.is_alive() then
		reply_height = vim.api.nvim_win_get_height(reply.win)
		anchor = layout.direction == "below" and reply.win or transcript
	end
	local ok, win = pcall(vim.api.nvim_open_win, buf, true, { split = layout.direction, win = anchor })
	if not ok then
		cli.notify("Could not open Orca split: " .. win, vim.log.levels.WARN)
		return
	end
	vim.wo[win].winfixbuf = false
	vim.wo[win].winfixheight = false
	vim.wo[win].winfixwidth = false
	if reply_height and reply.is_alive() and layout.direction == "right" then
		-- Keep the original composer beneath its transcript after splitting the column.
		local moved, result = pcall(vim.fn.win_splitmove, reply.win, transcript, { rightbelow = true })
		if moved and result == 0 then
			pcall(vim.api.nvim_win_set_height, reply.win, reply_height)
		end
		vim.api.nvim_set_current_win(win)
	end
	return win
end

local function pick_chat(layout, wt, cwd)
	cli.list_workspaces(function(worktrees)
		worktrees = worktrees or {}
		wt = wt or cli.find_current_worktree(worktrees, cwd)
		chat.pick_workspace_session(wt, function(picked)
			local picked_wt = wt
			if not wt or cli.wt_id(wt) ~= picked.ag.worktreeId then
				picked_wt = vim.iter(worktrees):find(function(entry)
					return cli.wt_id(entry) == picked.ag.worktreeId
				end)
			end
			chat.open_dock({
				wt = picked_wt,
				session_id = picked.session_id,
				label = picked.label,
				focus = true,
				split = layout,
			})
		end, "Open chat in split")
	end, { silent = true })
end

local function pick_file(layout, cwd)
	require("orca.mentions").collect_files(cwd, function(files)
		if #files == 0 then
			cli.notify("No files found in " .. cwd, vim.log.levels.INFO)
			return
		end
		vim.ui.select(files, { prompt = "Open file in split", format_item = function(file)
			return file.label
		end }, function(file)
			if not file or not valid_anchor(layout) then
				return
			end
			if vim.fn.filereadable(file.path) ~= 1 then
				cli.notify("File is no longer readable: " .. file.path, vim.log.levels.WARN)
				return
			end
			local buf = vim.fn.bufadd(file.path)
			if M.open_window(layout, buf) then
				vim.bo[buf].buflisted = true
			end
		end)
	end)
end

function M.pick(direction)
	local anchor = vim.api.nvim_get_current_win()
	if vim.api.nvim_win_get_config(anchor).relative ~= "" then
		cli.notify("Focus a regular window to open an Orca split", vim.log.levels.WARN)
		return
	end
	local layout = { anchor = anchor, direction = direction or "right" }
	local dock = chat.get_dock_for_window(anchor)
	local wt = (dock and dock.get_worktree()) or hub.get_worktree(vim.api.nvim_get_current_tabpage())
	local cwd = (wt and wt.path) or vim.fn.getcwd()
	vim.ui.select({ "Chat", "MR / PR", "Item", "File" }, { prompt = "Open Orca split" }, function(choice)
		if not choice or not valid_anchor(layout) then
			return
		end
		if choice == "Chat" then
			pick_chat(layout, wt, cwd)
		elseif choice == "MR / PR" then
			require("orca.mrs").pick_mrs({ split = layout, cwd = cwd })
		elseif choice == "Item" then
			require("orca.items").pick_items({ split = layout, cwd = cwd })
		elseif choice == "File" then
			pick_file(layout, cwd)
		end
	end)
end

function M.command(opts)
	local arg = opts.args
	if arg ~= "" and arg ~= "right" and arg ~= "below" then
		cli.notify("Usage: :OrcaSplit [right|below]", vim.log.levels.WARN)
		return
	end
	M.pick(arg == "below" and "below" or "right")
end

M.command_opts = { nargs = "?", desc = "Open chat, MR, item, or file in an Orca split", complete = function()
	return { "right", "below" }
end }

local split_keys = {
	{ "<C-w>v", "right" },
	{ "<C-w>s", "below" },
	{ "<leader>vs", "right" },
}
local map_desc = "Orca: Open split picker"

function M.setup(keymaps)
	local group = vim.api.nvim_create_augroup("OrcaSplitKeymaps", { clear = true })
	local enabled = keymaps and keymaps.enabled ~= false
	local function attach(buf)
		if not vim.startswith(vim.api.nvim_buf_get_name(buf), "orca://") then
			return
		end
		local existing = {}
		for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
			existing[vim.keycode(map.lhs)] = map
		end
		for _, binding in ipairs(split_keys) do
			local lhs, direction = binding[1], binding[2]
			local map = existing[vim.keycode(lhs)]
			if enabled and (not map or keymaps.force) then
				vim.keymap.set("n", lhs, function()
					M.pick(direction)
				end, { buffer = buf, desc = map_desc })
			elseif not enabled and map and map.desc == map_desc then
				vim.keymap.del("n", lhs, { buffer = buf })
			end
		end
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		attach(buf)
	end
	if enabled then
		vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
			group = group,
			pattern = "orca://*",
			callback = function(args)
				attach(args.buf)
			end,
		})
	end
end

return M
