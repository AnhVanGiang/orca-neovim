local cache = require("orca.cache")

local M = {}

local DEFAULT_ORCA_BIN = "/Applications/Orca.app/Contents/Resources/bin/orca"

function M.orca_bin()
	local from_path = vim.fn.exepath("orca")
	if from_path ~= "" then
		return from_path
	end
	if vim.uv.fs_stat(DEFAULT_ORCA_BIN) then
		return DEFAULT_ORCA_BIN
	end
	return nil
end

function M.notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO, { title = "Orca" })
end

function M.strip_nil(val)
	if val == vim.NIL then
		return nil
	end
	if type(val) == "table" then
		for k, v in pairs(val) do
			val[k] = M.strip_nil(v)
		end
	end
	return val
end

local function decode_orca_error(output)
	if type(output) ~= "string" or output == "" then
		return
	end
	local ok, decoded = pcall(vim.json.decode, output)
	if ok and type(decoded) == "table" and decoded.ok == false and type(decoded.error) == "table" then
		return M.strip_nil(decoded.error)
	end
end

function M.run(args, cb, opts)
	opts = opts or {}
	local bin = M.orca_bin()
	if not bin then
		local err = "orca CLI not found on PATH or in /Applications/Orca.app"
		if not opts.silent then
			M.notify(err, vim.log.levels.ERROR)
		end
		if cb then
			vim.schedule(function()
				cb(nil, err)
			end)
		end
		return nil
	end
	local cmd = vim.list_extend({ bin }, args)
	local timeout = opts.timeout or 15000
	return vim.system(cmd, { text = true, timeout = timeout }, function(res)
		vim.schedule(function()
			if not cb then
				return
			end
			if res.code ~= 0 then
				local err = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
				if res.signal == 15 or res.code == 124 then
					err = err ~= "" and err or "orca command timed out"
				else
					local detail = decode_orca_error(res.stdout) or decode_orca_error(res.stderr)
					if detail then
						cb(nil, detail.message or "orca command failed", detail)
						return
					end
				end
				cb(nil, err ~= "" and err or ("orca exited with code " .. res.code))
				return
			end
			local ok, decoded = pcall(vim.json.decode, res.stdout or "")
			if not ok or type(decoded) ~= "table" then
				cb(nil, "Failed to parse orca JSON output")
				return
			end
			decoded = M.strip_nil(decoded)
			if decoded.ok == false then
				local detail = type(decoded.error) == "table" and decoded.error or nil
				cb(nil, detail and detail.message or "orca command failed", detail)
				return
			end
			cb(decoded.result or decoded, nil)
		end)
	end)
end

--- Exact terminal title match — never matches agent tabs like "orca-neovim review".
function M.is_nvim_terminal(term, tab_title)
	if type(term) ~= "table" or type(term.title) ~= "string" then
		return false
	end
	local clean = vim.trim(term.title):lower()
	local target = vim.trim(type(tab_title) == "string" and tab_title ~= "" and tab_title or "nvim"):lower()
	return clean == target or clean == "nvim" or clean == "neovim"
end

function M.socket_path_for(workspace_id)
	local digest = vim.fn.sha256(tostring(workspace_id or "")):sub(1, 12)
	local base = (type(vim.env.XDG_RUNTIME_DIR) == "string" and vim.env.XDG_RUNTIME_DIR ~= "" and vim.uv.fs_stat(vim.env.XDG_RUNTIME_DIR))
			and vim.env.XDG_RUNTIME_DIR
		or vim.uv.os_tmpdir()
	return base:gsub("/+$", "") .. "/orca-nvim-" .. digest .. ".sock"
end

function M.build_nvim_launch_command(base_cmd, socket_path)
	local cmd = (type(base_cmd) == "string" and vim.trim(base_cmd) ~= "") and vim.trim(base_cmd) or "nvim"
	if cmd:find("--listen", 1, true) then
		return cmd
	end
	local escaped = socket_path:gsub("'", "'\\''")
	return cmd .. " --listen '" .. escaped .. "'"
end

function M.order_worktrees(worktrees)
	local by_id, children = M.build_tree_index(worktrees)
	local roots = {}
	for _, wt in ipairs(worktrees) do
		local pid = M.parent_id_of(wt)
		if not pid or not by_id[pid] then
			table.insert(roots, wt)
		end
	end
	local function by_activity(a, b)
		return (a.lastActivityAt or 0) > (b.lastActivityAt or 0)
	end
	table.sort(roots, by_activity)

	local ordered = {}
	local seen = {}
	local function visit(wt, depth)
		local id = M.wt_id(wt)
		if id == "" or seen[id] then
			return
		end
		seen[id] = true
		table.insert(ordered, { wt = wt, depth = depth })
		local kids = children[id]
		if kids then
			table.sort(kids, by_activity)
			for _, child in ipairs(kids) do
				visit(child, depth + 1)
			end
		end
	end
	for _, root in ipairs(roots) do
		visit(root, 0)
	end
	for _, wt in ipairs(worktrees) do
		visit(wt, 0)
	end
	return ordered
end

function M.short_branch(branch)
	if type(branch) ~= "string" or branch == "" then
		return ""
	end
	return (branch:gsub("^refs/heads/", ""))
end

function M.wt_id(wt)
	return wt.worktreeId or wt.id or ""
end

function M.is_folder_workspace(wt)
	return wt.workspaceKind == "folder-workspace" or vim.startswith(M.wt_id(wt), "folder:")
end

--- A bot's home workspace (its own folder), as opposed to the workspaces nested under it.
function M.is_bot_root(wt)
	if wt.botHome == true then
		return true
	end
	return M.is_folder_workspace(wt) and type(wt.bot) == "string" and wt.bot ~= ""
end

function M.wt_selector(wt)
	if type(wt.address) == "table" and type(wt.address.worktree) == "string" and wt.address.worktree ~= "" then
		return wt.address.worktree
	end
	local id = M.wt_id(wt)
	if vim.startswith(id, "folder:") or vim.startswith(id, "id:") or vim.startswith(id, "identity:") then
		return id
	end
	return "id:" .. id
end

function M.parent_id_of(wt)
	if type(wt.parentWorktreeId) == "string" and wt.parentWorktreeId ~= "" then
		return (wt.parentWorktreeId:gsub("^worktree:", ""))
	end
	if type(wt.workspaceLineage) == "table" and type(wt.workspaceLineage.parentWorkspaceKey) == "string" then
		local key = wt.workspaceLineage.parentWorkspaceKey
		if key ~= "" then
			return (key:gsub("^worktree:", ""))
		end
	end
	if type(wt.parent) == "table" and type(wt.parent.selector) == "string" and wt.parent.selector ~= "" then
		return (wt.parent.selector:gsub("^id:", ""):gsub("^worktree:", ""))
	end
	return nil
end

function M.repo_label(wt)
	if type(wt.repo) == "string" and wt.repo ~= "" then
		return wt.repo
	end
	if type(wt.projectId) == "string" and wt.projectId ~= "" and not vim.startswith(wt.projectId, "repo:") then
		return wt.projectId:match("([^/]+)$") or wt.projectId
	end
	if type(wt.path) == "string" and wt.path ~= "" then
		local dir = vim.fs.dirname(wt.path)
		local parent = vim.fs.basename(dir)
		if parent == ".worktrees" or parent == ".worktree" then
			return vim.fs.basename(vim.fs.dirname(dir))
		end
		if parent and parent ~= "" then
			return parent
		end
		return vim.fs.basename(wt.path)
	end
	return ""
end

function M.normalize_path(path)
	if type(path) ~= "string" or path == "" then
		return ""
	end
	local resolved = vim.uv.fs_realpath(path) or path
	return (resolved:gsub("/+$", ""))
end

function M.find_current_worktree(worktrees, cwd)
	local norm_cwd = M.normalize_path(cwd)
	if norm_cwd == "" then
		return nil
	end
	local best, best_len = nil, -1
	for _, wt in ipairs(worktrees) do
		local norm_wt = M.normalize_path(wt.path)
		if norm_wt ~= "" then
			local exact = norm_cwd == norm_wt
			local inside = vim.startswith(norm_cwd, norm_wt .. "/")
			if (exact or inside) and #norm_wt > best_len then
				best = wt
				best_len = #norm_wt
			end
		end
	end
	return best
end

function M.build_tree_index(worktrees)
	local by_id = {}
	local children = {}
	local function link(parent_id, child_wt)
		local cid = M.wt_id(child_wt)
		if not parent_id or parent_id == "" or cid == "" or cid == parent_id then
			return
		end
		children[parent_id] = children[parent_id] or {}
		for _, existing in ipairs(children[parent_id]) do
			if M.wt_id(existing) == cid then
				return
			end
		end
		table.insert(children[parent_id], child_wt)
	end

	for _, wt in ipairs(worktrees) do
		local id = M.wt_id(wt)
		if id ~= "" then
			by_id[id] = wt
		end
	end
	for _, wt in ipairs(worktrees) do
		local pid = M.parent_id_of(wt)
		if pid then
			link(pid, wt)
		end
		if type(wt.childWorktreeIds) == "table" then
			local id = M.wt_id(wt)
			for _, cid in ipairs(wt.childWorktreeIds) do
				if by_id[cid] then
					link(id, by_id[cid])
				end
			end
		end
	end
	return by_id, children
end

function M.get_family_subtree(worktrees, current_wt)
	if not current_wt then
		return nil, nil
	end
	local by_id, children = M.build_tree_index(worktrees)
	local root = current_wt
	local visited_up = { [M.wt_id(root)] = true }
	while true do
		local pid = M.parent_id_of(root)
		if not pid or not by_id[pid] or visited_up[pid] then
			break
		end
		root = by_id[pid]
		visited_up[pid] = true
	end

	local family = {}
	local seen = {}
	local function collect(wt)
		local id = M.wt_id(wt)
		if not wt or id == "" or seen[id] then
			return
		end
		seen[id] = true
		table.insert(family, wt)
		for _, child in ipairs(children[id] or {}) do
			collect(child)
		end
	end
	collect(root)
	return family, root
end

function M.list_workspaces(cb, opts)
	opts = opts or {}
	cache.fetch("workspaces", {
		bucket = "workspaces",
		force = opts.force,
		swr = opts.swr,
		on_refresh = opts.on_refresh,
	}, function(done)
		M.run({ "worktree", "ps", "--limit", "500", "--json" }, function(res, err)
			if err then
				done(nil, err)
				return
			end
			done(res and res.worktrees or {}, nil)
		end, { silent = opts.silent })
	end, cb)
end

function M.list_agents(cb, opts)
	opts = opts or {}
	cache.fetch("agents", {
		bucket = "agents",
		force = opts.force,
		swr = opts.swr,
		on_refresh = opts.on_refresh,
	}, function(done)
		M.run({ "agent", "list", "--json" }, function(res, err)
			if err then
				done(nil, err)
				return
			end
			done(res and res.agents or {}, nil)
		end, { silent = opts.silent })
	end, cb)
end

function M.list_bots(cb, opts)
	opts = opts or {}
	cache.fetch("bot_list", {
		bucket = "bot_list",
		force = opts.force,
		swr = opts.swr,
		on_refresh = opts.on_refresh,
	}, function(done)
		M.run({ "bot", "list", "--json" }, function(res, err)
			if err then
				done(nil, err)
				return
			end
			done(res and res.bots or {}, nil)
		end, { silent = opts.silent })
	end, cb)
end

local function extract_home_session_id(bot_wt)
	if type(bot_wt) ~= "table" or type(bot_wt.agents) ~= "table" then
		return nil
	end
	for _, ag in ipairs(bot_wt.agents) do
		if type(ag.orcaSessionId) == "string" and ag.orcaSessionId ~= "" then
			return ag.orcaSessionId
		end
	end
	return nil
end

--- Resolve the bot (name + home chat session id) owning the current cwd's workspace tree.
function M.resolve_current_bot(cwd, cb, opts)
	opts = opts or {}
	M.list_workspaces(function(wts, err)
		if err then
			cb(nil, err)
			return
		end
		local current = M.find_current_worktree(wts, cwd or vim.uv.cwd() or "")
		local _, root = M.get_family_subtree(wts, current)
		local bot_name = (root and root.bot) or (current and current.bot)
		if type(bot_name) ~= "string" or bot_name == "" then
			cb({ current = current, root = root, bot_name = nil, session_id = nil }, nil)
			return
		end

		local session_id = extract_home_session_id(root)
		if session_id then
			cb({ current = current, root = root, bot_name = bot_name, session_id = session_id }, nil)
			return
		end

		cache.fetch("bot_chat:" .. bot_name, {
			bucket = "bot_chat",
			force = opts.force,
		}, function(done)
			M.run({ "bot", "chats", "--bot", bot_name, "--json" }, function(chat_res, chat_err)
				if chat_err then
					done(nil, chat_err)
					return
				end
				local sid = nil
				local chats = chat_res and chat_res.chats or {}
				for _, c in ipairs(chats) do
					if c.home and c.id then
						sid = c.id
						break
					end
				end
				if not sid and chats[1] then
					sid = chats[1].id
				end
				done(sid, nil)
			end, { silent = opts.silent })
		end, function(sid)
			cb({ current = current, root = root, bot_name = bot_name, session_id = sid }, nil)
		end)
	end, { force = opts.force, silent = opts.silent })
end

function M.session_address(session_id)
	if vim.startswith(session_id, "orca_session_id:") then
		return session_id
	end
	return "orca_session_id:" .. session_id
end

--- Split any strings containing CR/LF into flat single-line entries safe for `nvim_buf_set_lines`.
function M.sanitize_lines(lines)
	local out = {}
	for _, raw in ipairs(lines or {}) do
		local s = tostring(raw or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
		if s:find("\n", 1, true) then
			for _, sub in ipairs(vim.split(s, "\n", { plain = true })) do
				table.insert(out, sub)
			end
		else
			table.insert(out, s)
		end
	end
	return out
end

--- Open a centered scratch markdown floating window.
function M.open_float(opts)
	local lines = M.sanitize_lines(opts.lines or {})
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = opts.ft or "markdown"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false

	local width = math.min(opts.width or 100, math.floor(vim.o.columns * 0.85))
	local height = math.min(opts.height or math.max(12, #lines + 2), math.floor(vim.o.lines * 0.8))
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2),
		col = math.floor((vim.o.columns - width) / 2),
		style = "minimal",
		border = "rounded",
		title = opts.title and (" " .. opts.title .. " ") or nil,
		title_pos = "center",
		footer = opts.footer and (" " .. opts.footer .. " ") or nil,
		footer_pos = "center",
	})
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	vim.wo[win].cursorline = false

	local function close()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end
	vim.keymap.set("n", "q", close, { buffer = buf, nowait = true, silent = true })
	vim.keymap.set("n", "<Esc>", close, { buffer = buf, nowait = true, silent = true })

	return buf, win, close
end

--- Configure a scratch prompt/reply buffer so completion engines (`blink.cmp`, `nvim-cmp`, LSP,
--- `obsidian.nvim`, etc.) do not pop up noisy autocomplete suggestions while typing messages.
function M.configure_input_buffer(buf, ft)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].buflisted = false
	vim.bo[buf].filetype = ft or "orca-input"
	vim.bo[buf].omnifunc = ""
	vim.bo[buf].completefunc = ""
	vim.b[buf].completion = false
	vim.b[buf].barbecue_entries = nil
	pcall(function()
		local ok, cmp = pcall(require, "cmp")
		if ok and cmp and cmp.setup and cmp.setup.buffer then
			cmp.setup.buffer({ enabled = false })
		end
	end)
end

local clamping_wins = {}

--- Prevent a window from scrolling past the bottom of its buffer into empty `~` void (e.g. via `zz`/`zt`/`<C-e>`).
--- Uses Neovim's exact `nvim_win_text_height` (accounting for wrap, linebreak, conceal & virt_lines)
--- and never pulls `topline` up past a tall wrapped line that would push the last line / animation off-screen.
function M.clamp_scroll_bottom(win, buf)
	if not win or not vim.api.nvim_win_is_valid(win) or not buf or not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	if clamping_wins[win] then
		return
	end
	clamping_wins[win] = true
	pcall(vim.api.nvim_win_call, win, function()
		local total = vim.api.nvim_buf_line_count(buf)
		if total <= 1 then
			return
		end
		local view = vim.fn.winsaveview()
		if (view.topline or 1) <= 1 then
			return
		end
		local win_h = vim.api.nvim_win_get_height(win)
		local used = vim.api.nvim_win_text_height(win, {
			start_row = view.topline - 1,
			end_row = total - 1,
		}).all
		if used >= win_h then
			return
		end

		local new_top = view.topline
		while new_top > 1 do
			local candidate = new_top - 1
			local cand_h = vim.api.nvim_win_text_height(win, {
				start_row = candidate - 1,
				end_row = candidate - 1,
			}).all
			if used + cand_h > win_h then
				break
			end
			used = used + cand_h
			new_top = candidate
			if used >= win_h then
				break
			end
		end
		if new_top ~= view.topline then
			view.topline = new_top
			view.topfill = 0
			vim.fn.winrestview(view)
		end
	end)
	clamping_wins[win] = nil
end

local function bind_mention_keys(buf, win, opts, m)
	local function open_mentions(from_insert, literal_on_cancel)
		if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
			return
		end
		local pos = vim.api.nvim_win_get_cursor(win)
		if from_insert then
			vim.cmd("stopinsert")
		end
		require("orca.mentions").open_picker(buf, win, {
			cwd = opts.cwd,
			get_cwd = opts.get_cwd,
			pos = { pos[1], pos[2] },
			fallback_literal = literal_on_cancel,
			resume_insert = from_insert,
		})
	end

	vim.keymap.set("i", "@", function()
		if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
			return
		end
		local pos = vim.api.nvim_win_get_cursor(win)
		local line = vim.api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1] or ""
		local mentions = require("orca.mentions")
		if not mentions.should_trigger_at(line, pos[2]) then
			mentions.insert_at_cursor(buf, win, "@", false, { pos = { pos[1], pos[2] }, trailing_space = false })
			return
		end
		open_mentions(true, "@")
	end, m)
	vim.keymap.set("i", "<C-f>", function()
		open_mentions(true, nil)
	end, m)
	vim.keymap.set("n", "@", function()
		open_mentions(false, nil)
	end, m)
end

local chat_pairs = {}

function M.chat_pair(buf)
	local pair = chat_pairs[buf]
	if pair and pair.is_alive() and vim.api.nvim_win_is_valid(pair.parent)
		and vim.api.nvim_win_get_buf(pair.parent) == pair.transcript then
		return pair
	end
end

--- Open a docked inline reply box directly below `parent_win` (no floating pane, zero autocomplete popups).
--- `<C-s>` (Insert & Normal) submits; `<CR>` / `<C-j>` / `<S-CR>` insert a newline; `@` picks files/skills/items; `<C-k>` focuses transcript.
function M.open_inline_input(parent_win, opts)
	opts = opts or {}
	if not parent_win or not vim.api.nvim_win_is_valid(parent_win) then
		return nil
	end

	local buf = vim.api.nvim_create_buf(false, true)
	M.configure_input_buffer(buf, "orca-input")
	if type(opts.name) == "string" and opts.name ~= "" then
		pcall(vim.api.nvim_buf_set_name, buf, opts.name)
	end

	local height = math.max(3, math.min(8, tonumber(opts.height) or 4))
	local win
	local box = { buf = buf, parent = parent_win, transcript = vim.api.nvim_win_get_buf(parent_win) }
	local cursor
	local function mount(focus)
		local ok, opened = pcall(vim.api.nvim_open_win, buf, focus, {
			split = "below",
			win = parent_win,
			height = height,
		})
		if not ok then return false end
		win = opened
		box.win = win
		vim.bo[buf].bufhidden = "wipe"
		vim.wo[win].wrap = true
		vim.wo[win].linebreak = true
		vim.wo[win].number = false
		vim.wo[win].relativenumber = false
		vim.wo[win].signcolumn = "no"
		vim.wo[win].foldcolumn = "0"
		vim.wo[win].cursorline = false
		vim.wo[win].winfixheight = true
		pcall(function()
			vim.wo[win].winfixbuf = true
		end)
		pcall(function()
			vim.wo[win].statuscolumn = "%{v:lnum==1?' ▸ ':'   '}"
		end)
		if cursor then pcall(vim.api.nvim_win_set_cursor, win, cursor) end
		return true
	end
	if not mount(opts.focus == true) then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
		return nil
	end

	local current_label = opts.label or "Agent"
	local current_notice = opts.notice

	local function is_alive()
		return vim.api.nvim_buf_is_valid(buf)
			and vim.api.nvim_win_is_valid(win)
			and vim.api.nvim_win_get_buf(win) == buf
	end

	local function set_label(lbl, notice)
		current_label = lbl or "Agent"
		if notice ~= nil then
			current_notice = notice ~= "" and notice or nil
		elseif lbl ~= nil and notice == nil then
			-- Allow callers passing only `set_label(lbl)` to preserve notice unless explicitly cleared via `false`
		end
		if notice == false then
			current_notice = nil
		end
		if not is_alive() then
			return
		end
		local label = current_notice and ("⚠ " .. current_notice .. " · ") or "Reply "
		local action = current_notice and " <C-s>:queue" or " <C-s>:send"
		local long = current_notice and " <C-k>+O:Orca ·" .. action or " @:mention ·" .. action .. " · <CR>:nl · <C-k>:chat"
		vim.wo[win].winbar = require("orca.header").bar(win, label .. current_label, "", {long, action}, current_notice and "DiagnosticWarn" or "WinBar")
	end

	local function close()
		if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
			if vim.api.nvim_get_current_win() == win then
				vim.cmd("stopinsert")
			end
			pcall(vim.api.nvim_win_close, win, true)
		end
		if vim.api.nvim_buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_delete, buf, { force = true })
		end
	end

	local function focus(enter_insert)
		if not is_alive() then
			return
		end
		vim.api.nvim_set_current_win(win)
		if enter_insert ~= false and #vim.api.nvim_list_uis() > 0 then
			vim.cmd("startinsert!")
		end
	end

	local function append_lines(extra, enter_insert)
		if not is_alive() or type(extra) ~= "table" or #extra == 0 then
			return
		end
		local safe = M.sanitize_lines(extra)
		local existing = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		local is_empty = #existing == 0 or (#existing == 1 and vim.trim(existing[1] or "") == "")
		local merged = {}
		if not is_empty then
			for _, l in ipairs(existing) do
				table.insert(merged, l)
			end
			if vim.trim(merged[#merged] or "") ~= "" then
				table.insert(merged, "")
			end
		end
		for _, l in ipairs(safe) do
			table.insert(merged, l)
		end
		table.insert(merged, "")
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, merged)
		vim.api.nvim_set_current_win(win)
		pcall(vim.api.nvim_win_set_cursor, win, { #merged, 0 })
		if enter_insert ~= false and #vim.api.nvim_list_uis() > 0 then
			vim.cmd("startinsert!")
		end
	end

	local function clear()
		if not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
		if is_alive() then
			pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
		end
	end

	local submitting = false
	local function submit()
		if submitting or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		local text = vim.trim(table.concat(lines, "\n"))
		if text == "" then
			return
		end
		if not opts.on_submit then
			return
		end
		local draft_tick = vim.api.nvim_buf_get_changedtick(buf)
		submitting = true
		vim.cmd("stopinsert")
		opts.on_submit(text, function(ok)
			submitting = false
			if ok and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_changedtick(buf) == draft_tick then
				clear()
			end
		end)
	end

	local function insert_newline()
		if not is_alive() then
			return
		end
		local pos = vim.api.nvim_win_get_cursor(win)
		local row, col = pos[1], pos[2]
		local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
		local before = line:sub(1, col)
		local after = line:sub(col + 1)
		vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { before, after })
		pcall(vim.api.nvim_win_set_cursor, win, { row + 1, 0 })
	end

	local function focus_parent()
		vim.cmd("stopinsert")
		if parent_win and vim.api.nvim_win_is_valid(parent_win) then
			vim.api.nvim_set_current_win(parent_win)
		end
	end

	local m = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set({ "n", "i" }, "<C-s>", submit, m)
	vim.keymap.set("i", "<CR>", insert_newline, m)
	vim.keymap.set("i", "<C-j>", insert_newline, m)
	vim.keymap.set("i", "<S-CR>", insert_newline, m)
	bind_mention_keys(buf, win, opts, m)
	vim.keymap.set({ "n", "i" }, "<C-k>", focus_parent, m)
	vim.keymap.set("n", "<C-h>", function()
		if opts.on_focus_left then
			opts.on_focus_left()
		else
			vim.cmd("wincmd h")
		end
	end, m)
	vim.keymap.set("n", "q", function()
		if opts.on_close then
			opts.on_close()
		else
			close()
		end
	end, m)

	set_label(current_label)
	local event = vim.api.nvim_create_autocmd({"WinEnter", "WinResized", "VimResized"}, {
		callback = function()
			if is_alive() then set_label(current_label) end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			vim.api.nvim_del_autocmd(event)
			chat_pairs[buf] = nil
			if chat_pairs[box.transcript] == box then chat_pairs[box.transcript] = nil end
		end,
	})
	if opts.focus and #vim.api.nvim_list_uis() > 0 then
		vim.cmd("startinsert!")
	end

	box.is_alive = is_alive
	box.set_label = set_label
	box.append_lines = append_lines
	box.focus = focus
	box.clear = clear
	box.close = close

	-- Detach only the window. Keep the buffer and pending send callback together.
	function box.hide()
		if not is_alive() then return end
		cursor = vim.api.nvim_win_get_cursor(win)
		height = vim.api.nvim_win_get_height(win)
		vim.bo[buf].bufhidden = "hide"
		if not pcall(vim.api.nvim_win_hide, win) then
			vim.bo[buf].bufhidden = "wipe"
		end
	end

	function box.show()
		if is_alive() then return true end
		if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(parent_win) then return false end
		if not mount(false) then return false end
		bind_mention_keys(buf, win, opts, m)
		set_label(current_label)
		return true
	end

	chat_pairs[buf] = box
	chat_pairs[box.transcript] = box
	return box
end

--- Open a centered multi-line composer float (<C-s> submits, q/<Esc> cancels).
function M.open_composer(opts)
	opts = opts or {}
	local buf = vim.api.nvim_create_buf(false, true)
	M.configure_input_buffer(buf, opts.ft or "orca-input")
	if type(opts.initial_lines) == "table" and #opts.initial_lines > 0 then
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, M.sanitize_lines(opts.initial_lines))
	end

	local width = math.min(opts.width or 76, math.floor(vim.o.columns * 0.8))
	local height = math.min(opts.height or 8, math.floor(vim.o.lines * 0.45))
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2),
		col = math.floor((vim.o.columns - width) / 2),
		style = "minimal",
		border = "rounded",
		title = opts.title and (" " .. opts.title .. " ") or " Message ",
		title_pos = "center",
		footer = opts.footer and (" " .. opts.footer .. " ") or " <C-s>: send · <Esc>/q: cancel ",
		footer_pos = "center",
		zindex = 60,
	})
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true

	local closed = false
	local function close()
		if closed then
			return
		end
		closed = true
		vim.cmd("stopinsert")
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end

	local function submit()
		if closed or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		local text = vim.trim(table.concat(lines, "\n"))
		close()
		if text ~= "" and opts.on_submit then
			opts.on_submit(text)
		elseif text == "" and opts.on_cancel then
			opts.on_cancel()
		end
	end

	local function cancel()
		close()
		if opts.on_cancel then
			opts.on_cancel()
		end
	end

	local m = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set({ "n", "i" }, "<C-s>", submit, m)
	bind_mention_keys(buf, win, opts, m)
	vim.keymap.set("n", "q", cancel, m)
	vim.keymap.set("n", "<Esc>", cancel, m)

	if opts.start_insert ~= false and #vim.api.nvim_list_uis() > 0 then
		vim.cmd("startinsert")
	end

	return buf, win, close
end

return M
