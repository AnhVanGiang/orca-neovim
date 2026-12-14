local M = {}
local cli = require("orca.cli")
local chat = require("orca.chat")
local hub = require("orca.hub")
local pane_openers = {}

function M.adjacent(win)
	win = win or vim.api.nvim_get_current_win()
	if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_config(win).relative ~= "" then
		local previous = vim.fn.win_getid(vim.fn.winnr("#"))
		if previous > 0 and vim.api.nvim_win_get_config(previous).relative == "" then
			win = previous
		else
			win = vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(function(candidate)
				return vim.api.nvim_win_get_config(candidate).relative == ""
			end)
		end
	end
	return { anchor = win, direction = "right" }
end

-- Capture the source before opening a picker or starting an asynchronous fetch.
function M.destination(win, mode)
	local layout = M.adjacent(win)
	if mode == "tab" or mode == true then
		return { new_tab = true }
	end
	if layout.anchor then
		layout.buffer = vim.api.nvim_win_get_buf(layout.anchor)
	end
	if mode == "current" then
		layout.direction = nil
		layout.inline = true
	elseif mode == "preview" then
		layout.preview = true
	elseif mode == "right" or mode == "below" then
		layout.direction = mode
		layout.explicit = true
	end
	return { split = layout }
end

local destinations = { ["<C-v>"] = "right", ["<C-s>"] = "below", ["<C-t>"] = "tab", p = "preview" }

function M.bind_destinations(buf, open)
	for key, mode in pairs(destinations) do
		vim.keymap.set("n", key, function()
			open(mode)
		end, { buffer = buf, silent = true, nowait = true, desc = "Orca: open " .. mode })
	end
end

function M.picker(config, opts, open)
	local anchor = opts.split and opts.split.anchor or M.adjacent().anchor
	for key, mode in pairs(destinations) do
		local target = M.destination(anchor, mode)
		target.diff = opts.diff
		local name = "orca_" .. mode
		config.win.input.keys[key] = { name, mode = key == "p" and { "n" } or { "i", "n" } }
		config.actions[name] = function(picker, chosen)
			picker:close()
			if chosen then
				open(chosen, target)
			end
		end
	end
	return config
end

-- Native :edit and :buffer can replace a chat without going through open_window.
-- Retain the transcript only for the lifetime of its owner window.
function M.track_chat(win, buf, group)
	vim.bo[buf].bufhidden = "hide"
	local detached
	vim.api.nvim_create_autocmd("BufWinLeave", {
		group = group,
		buffer = buf,
		callback = function()
			if vim.b[buf].orca_suspended or not vim.api.nvim_win_is_valid(win) then
				return
			end
			detached = cli.chat_pair(buf)
			vim.b[buf].orca_suspended = true
			vim.schedule(function()
				if detached and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) ~= buf then
					detached.hide()
				end
			end)
		end,
	})
	vim.api.nvim_create_autocmd("BufWinEnter", {
		group = group,
		buffer = buf,
		callback = function()
			if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
				return
			end
			vim.b[buf].orca_suspended = nil
			if detached then
				detached.show()
				detached = nil
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		pattern = tostring(win),
		once = true,
		callback = function()
			vim.schedule(function()
				if vim.api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
					vim.api.nvim_buf_delete(buf, { force = true })
				end
			end)
		end,
	})
end

-- Temporarily hide wipe-on-leave Orca buffers. Keep their cursor, draft and
-- timers associated with the owner window, even for nested item -> report links.
local function show_inline(win, buf)
	local source = vim.api.nvim_win_get_buf(win)
	local reply = cli.chat_pair(source)
	local fixed = vim.wo[win].winfixbuf
	local hidden = vim.bo[source].bufhidden
	local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
	local managed = vim.startswith(vim.api.nvim_buf_get_name(source), "orca://")
	if managed then
		vim.b[source].orca_suspended = true
		vim.bo[source].bufhidden = "hide"
		vim.wo[win].winfixbuf = false
	end
	local function resume()
		if managed and vim.api.nvim_buf_is_valid(source) then
			vim.b[source].orca_suspended = nil
			vim.bo[source].bufhidden = hidden
			vim.wo[win].winfixbuf = fixed
			if reply then
				reply.show()
			end
			vim.api.nvim_win_call(win, function()
				vim.fn.winrestview(view)
			end)
		end
	end
	local ok, err = pcall(vim.api.nvim_win_set_buf, win, buf)
	if not ok then
		resume()
		cli.notify("Could not open in pane: " .. err, vim.log.levels.WARN)
		return
	end
	if reply then
		reply.hide()
	end
	if managed then
		local group = vim.api.nvim_create_augroup("OrcaReturn" .. win .. "_" .. source, { clear = true })
		local function clear()
			pcall(vim.api.nvim_del_augroup_by_id, group)
		end
		vim.api.nvim_create_autocmd("BufWinEnter", {
			group = group,
			buffer = source,
			callback = function()
				if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == source then
					clear()
					resume()
				end
			end,
		})
		vim.api.nvim_create_autocmd("BufWipeout", { group = group, buffer = source, callback = clear })
		vim.api.nvim_create_autocmd("WinClosed", {
			group = group,
			pattern = tostring(win),
			callback = function()
				clear()
				vim.schedule(function()
					if vim.api.nvim_buf_is_valid(source) and #vim.fn.win_findbuf(source) == 0 then
						vim.api.nvim_buf_delete(source, { force = true })
					end
				end)
			end,
		})
	end
	vim.api.nvim_set_current_win(win)
	return win
end

local function valid_anchor(layout)
	return type(layout.anchor) == "number"
		and vim.api.nvim_win_is_valid(layout.anchor)
		and vim.api.nvim_win_get_tabpage(layout.anchor) == vim.api.nvim_get_current_tabpage()
		and (not layout.buffer or vim.api.nvim_win_get_buf(layout.anchor) == layout.buffer)
end

function M.open_window(layout, buf)
	if not valid_anchor(layout) then
		cli.notify("The window selected for Orca content is no longer available", vim.log.levels.WARN)
		return
	end
	local anchor = layout.anchor
	if layout.inline then
		return show_inline(anchor, buf)
	end
	if layout.preview then
		local width, height = math.floor(vim.o.columns * 0.8), math.floor(vim.o.lines * 0.75)
		return vim.api.nvim_open_win(buf, true, {
			relative = "editor",
			style = "minimal",
			border = "rounded",
			width = width,
			height = height,
			row = math.floor((vim.o.lines - height) / 2),
			col = math.floor((vim.o.columns - width) / 2),
		})
	end
	if not layout.direction then
		local ok, err = pcall(vim.api.nvim_win_set_buf, anchor, buf)
		if not ok then
			cli.notify("Could not open Orca pane: " .. err, vim.log.levels.WARN)
			return
		end
		vim.api.nvim_set_current_win(anchor)
		return anchor
	end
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

function M.open_file(path, layout)
	if vim.fn.filereadable(path) ~= 1 then
		cli.notify("Could not read file: " .. path, vim.log.levels.WARN)
		return
	end
	local buf = vim.fn.bufadd(path)
	layout = layout or M.adjacent()
	if layout.preview and valid_anchor(layout) then
		local lines = vim.fn.readfile(path, "", 1000)
		local _, win = cli.open_float({
			title = vim.fs.basename(path),
			lines = lines,
			ft = vim.filetype.match({ filename = path }) or "text",
			footer = "q: close · first 1000 lines",
		})
		return win
	end
	if layout.direction and not layout.explicit and valid_anchor(layout) then
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
			if vim.api.nvim_win_get_buf(win) == buf and vim.api.nvim_win_get_config(win).relative == "" then
				vim.api.nvim_set_current_win(win)
				return win
			end
		end
	end
	local win = M.open_window(layout, buf)
	if win then
		vim.bo[buf].buflisted = true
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
		end, layout.direction and "Open chat in split" or "Open chat in current window")
	end, { silent = true })
end

local function pick_file(layout, cwd)
	require("orca.mentions").collect_files(cwd, function(files)
		if #files == 0 then
			cli.notify("No files found in " .. cwd, vim.log.levels.INFO)
			return
		end
		vim.ui.select(files, {
			prompt = layout.direction and "Open file in split" or "Open file in current window",
			format_item = function(file)
				return file.label
			end,
		}, function(file)
			if not file or not valid_anchor(layout) then
				return
			end
			M.open_file(file.path, layout)
		end)
	end)
end

local content_types = { "Chat", "MR / PR", "Item", "File" }
local pane_types = { chat = "Chat", mr = "MR / PR", item = "Item", file = "File" }

function M.pick(direction, content_type)
	local anchor = vim.api.nvim_get_current_win()
	if vim.api.nvim_win_get_config(anchor).relative ~= "" then
		cli.notify("Focus a regular window to open an Orca split", vim.log.levels.WARN)
		return
	end
	local source = vim.api.nvim_win_get_buf(anchor)
	local pair = cli.chat_pair(source)
	if pair and anchor == pair.win then
		anchor = pair.parent
	end
	if pair and anchor ~= pair.parent then
		pair = nil
	end
	local layout = {
		anchor = anchor,
		inline = pair ~= nil and not direction,
		direction = direction,
		buffer = not direction and vim.api.nvim_win_get_buf(anchor) or nil,
	}
	local dock = chat.get_dock_for_window(anchor, true)
	local wt = (dock and dock.get_worktree()) or hub.get_worktree(vim.api.nvim_get_current_tabpage())
	local cwd = (wt and wt.path) or vim.fn.getcwd()
	local function open_content(choice)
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
	end
	if content_type then
		open_content(content_type)
	else
		vim.ui.select(
			content_types,
			{ prompt = direction and "Open Orca split" or "Open in current window" },
			open_content
		)
	end
end

function M.command(opts)
	local arg = opts.args
	if arg ~= "" and arg ~= "right" and arg ~= "below" then
		cli.notify("Usage: :OrcaSplit [right|below]", vim.log.levels.WARN)
		return
	end
	M.pick(arg == "below" and "below" or "right")
end

M.command_opts = {
	nargs = "?",
	desc = "Open chat, MR, item, or file in an Orca split",
	complete = function()
		return { "right", "below" }
	end,
}

function M.pane_command(opts)
	local kind = pane_types[opts.args]
	if opts.args ~= "" and not kind then
		cli.notify("Usage: :OrcaPane [chat|mr|item|file]", vim.log.levels.WARN)
		return
	end
	M.pick(nil, kind)
end

M.pane_command_opts = {
	nargs = "?",
	desc = "Open Orca content in the current window",
	complete = function()
		return { "chat", "mr", "item", "file" }
	end,
}

function M.clear_split_keymaps()
	-- An older version registered these buffer-local maps during setup.
	if not pcall(vim.api.nvim_del_augroup_by_name, "OrcaSplitKeymaps") then
		return
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
			if map.desc == "Orca: Open split picker" then
				vim.keymap.del("n", map.lhs, { buffer = buf })
			end
		end
	end
end

function M.register_pane(buf, win, open)
	pane_openers[buf] = { win = win, open = open }
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			pane_openers[buf] = nil
		end,
	})
end

-- Neovim splits one leaf. Move the other half of the source chat into
-- its column before populating the new window with an independent view.
local function group_native_split(win, buf)
	local box = cli.chat_pair(buf)
	if
		not box
		or win == box.win
		or win == box.parent
		or vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_win_get_tabpage(box.parent)
	then
		return
	end
	local from_reply = buf == box.buf
	local source = from_reply and box.win or box.parent
	local row, col = unpack(vim.api.nvim_win_get_position(win))
	local sy, sx = unpack(vim.api.nvim_win_get_position(source))
	local height = vim.api.nvim_win_get_height(box.win)
	vim.wo[win].winfixbuf = false
	vim.wo[win].winfixwidth = false
	vim.wo[win].winfixheight = false
	if col ~= sx then
		local other = from_reply and box.parent or box.win
		vim.fn.win_splitmove(other, source, { rightbelow = not from_reply })
	else
		-- The new row belongs above or below the entire pair, never between them.
		local below = row > sy
		if below ~= from_reply then
			vim.fn.win_splitmove(win, below and box.win or box.parent, { rightbelow = below })
		end
		local available = vim.api.nvim_win_get_height(box.parent) + vim.api.nvim_win_get_height(win)
		vim.api.nvim_win_set_height(win, math.max(1, math.floor(available / 2)))
	end
	vim.api.nvim_win_set_height(box.win, height)
end

function M.setup()
	M.clear_split_keymaps()
	local group = vim.api.nvim_create_augroup("OrcaNativeSplits", { clear = true })
	vim.api.nvim_create_autocmd("WinNew", {
		group = group,
		callback = function()
			local win = vim.api.nvim_get_current_win()
			local buf = vim.api.nvim_win_get_buf(win)
			if
				vim.api.nvim_win_get_config(win).relative ~= ""
				or not vim.startswith(vim.api.nvim_buf_get_name(buf), "orca://")
			then
				return
			end
			vim.schedule(function()
				if not vim.api.nvim_win_is_valid(win) then
					return
				end
				vim.api.nvim_win_call(win, function()
					group_native_split(win, buf)
					if vim.api.nvim_win_get_buf(win) ~= buf then
						return
					end
					if chat.duplicate_window(win, buf) or hub.duplicate_window(win, buf) then
						return
					end
					local pane = pane_openers[buf]
					if
						pane
						and pane.win ~= win
						and vim.api.nvim_win_is_valid(pane.win)
						and vim.api.nvim_win_get_tabpage(pane.win) == vim.api.nvim_win_get_tabpage(win)
					then
						pane.open({ anchor = win, buffer = buf })
					end
				end)
			end)
		end,
	})
end

return M
