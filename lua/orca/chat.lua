local cli = require("orca.cli")

local M = {}

local function capture_context(is_visual)
	local path = vim.api.nvim_buf_get_name(0)
	local cwd = vim.uv.cwd() or ""
	local rel = path
	if path ~= "" and cwd ~= "" and vim.startswith(path, cwd .. "/") then
		rel = path:sub(#cwd + 2)
	end

	local lines = {}
	if is_visual then
		local l1 = vim.fn.line("v")
		local l2 = vim.fn.line(".")
		if l1 > l2 then
			l1, l2 = l2, l1
		end
		local selected = vim.api.nvim_buf_get_lines(0, l1 - 1, l2, false)
		local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
		vim.api.nvim_feedkeys(esc, "nx", false)
		if rel ~= "" then
			table.insert(lines, string.format("File: `%s:L%d-L%d`", rel, l1, l2))
		end
		if #selected > 0 then
			local ft = vim.bo.filetype or ""
			table.insert(lines, "```" .. ft)
			for _, l in ipairs(selected) do
				table.insert(lines, l)
			end
			table.insert(lines, "```")
		end
	elseif rel ~= "" then
		local line = vim.api.nvim_win_get_cursor(0)[1]
		table.insert(lines, string.format("File: `%s:%d`", rel, line))
	end
	return table.concat(lines, "\n")
end

--- Focus a bot's Home chat (or specific chat id) in Orca GUI instead of an adjacent terminal.
function M.focus_bot_chat_gui(bot_name, chat_id)
	local function open_id(id)
		if not id or id == "" then
			cli.notify("No open chat found for bot " .. tostring(bot_name), vim.log.levels.WARN)
			return
		end
		local args = { "bot", "chats", "open", id, "--focus", "--json" }
		if type(bot_name) == "string" and bot_name ~= "" then
			args = { "bot", "chats", "open", id, "--bot", bot_name, "--focus", "--json" }
		end
		cli.run(args, function(_, err)
			if err then
				cli.notify("Failed to focus bot chat " .. tostring(bot_name) .. ": " .. err, vim.log.levels.ERROR)
			end
		end)
	end

	if type(chat_id) == "string" and chat_id ~= "" then
		open_id(chat_id)
		return
	end
	if type(bot_name) ~= "string" or bot_name == "" then
		cli.notify("Missing bot name for chat focus", vim.log.levels.WARN)
		return
	end
	cli.run({ "bot", "chats", "--bot", bot_name, "--json" }, function(res, err)
		if err then
			cli.notify("Failed to lookup chats for " .. bot_name .. ": " .. err, vim.log.levels.ERROR)
			return
		end
		local chats = res and res.chats or {}
		local target = nil
		for _, c in ipairs(chats) do
			if c.home and c.id then
				target = c.id
				break
			end
		end
		if not target and chats[1] then
			target = chats[1].id
		end
		open_id(target)
	end)
end

--- Focus an agent in Orca GUI: bot chats via `bot chats open --focus`, terminal agents via `terminal switch`,
--- or git worktree chats via `worktree activate`.
function M.focus_agent_gui(ag)
	if type(ag) ~= "table" then
		return
	end
	local wid = ag.worktreeId or ""
	local is_bot_folder = vim.startswith(wid, "folder:")
	if is_bot_folder and ag.kind == "chat" then
		M.focus_bot_chat_gui(ag.workspace or ag.title, ag.orcaSessionId)
		return
	end
	if ag.kind == "terminal" and wid ~= "" then
		local selector = is_bot_folder and wid or ("id:" .. wid)
		cli.run({ "terminal", "list", "--worktree", selector, "--json" }, function(res)
			local terms = res and res.terminals or {}
			local target = nil
			for _, t in ipairs(terms) do
				if ag.agent and t.agentIdentity == ag.agent then
					target = t
					break
				end
			end
			target = target or terms[1]
			if target and target.handle then
				cli.run({ "terminal", "switch", "--terminal", target.handle, "--json" }, function(_, err)
					if err then
						cli.notify("Failed to switch to agent terminal: " .. err, vim.log.levels.ERROR)
					end
				end)
			elseif not is_bot_folder then
				cli.run({ "worktree", "activate", "--worktree", selector, "--json" }, function() end)
			end
		end)
		return
	end
	if wid ~= "" and not is_bot_folder then
		cli.run({ "worktree", "activate", "--worktree", "id:" .. wid, "--json" }, function(_, err)
			if err then
				cli.notify("Failed to activate workspace: " .. err, vim.log.levels.ERROR)
			end
		end)
	elseif is_bot_folder then
		M.focus_bot_chat_gui(ag.workspace or ag.title, ag.orcaSessionId)
	end
end

function M.send_to_session(session_id, label, text, cb)
	local addr = cli.session_address(session_id)
	cli.run({ "agent", "send", "--id", addr, "--text=" .. tostring(text or ""), "--json" }, function(res, err)
		if err then
			cli.notify("Failed to send to " .. label .. ": " .. err, vim.log.levels.ERROR)
			if cb then
				cb(false, nil)
			end
			return
		end
		cli.notify("Sent to " .. label, vim.log.levels.INFO)
		local req_id = type(res) == "table" and (res.requestId or res.request_id) or nil
		if cb then
			cb(true, req_id)
		end
	end)
end

--- Wait in the background for an `agent send` requestId to complete, then invoke cb().
--- Returns the vim.SystemObj handle so callers can cancel it when closing a view.
function M.wait_request(request_id, cb)
	if type(request_id) ~= "string" or request_id == "" then
		return nil
	end
	return cli.run({ "agent", "wait", request_id, "--timeout", "180", "--json" }, function()
		if cb then
			cb()
		end
	end, { timeout = 190000 })
end

local function prompt_and_send(session_id, label, context_block, wt_info)
	vim.ui.input({ prompt = "Message " .. label .. ": " }, function(input)
		if not input or vim.trim(input) == "" then
			return
		end
		local parts = {}
		if wt_info and wt_info ~= "" then
			table.insert(parts, wt_info)
		end
		if context_block and context_block ~= "" then
			table.insert(parts, context_block)
		end
		table.insert(parts, "")
		table.insert(parts, vim.trim(input))
		M.send_to_session(session_id, label, table.concat(parts, "\n"))
	end)
end

local function pick_chat_target(on_pick)
	cli.run({ "agent", "list", "--json" }, function(res, err)
		if err then
			cli.notify("Failed to list Orca chats: " .. err, vim.log.levels.ERROR)
			return
		end
		local chats = {}
		for _, ag in ipairs(res and res.agents or {}) do
			if ag.kind == "chat" and ag.orcaSessionId then
				table.insert(chats, ag)
			end
		end
		if #chats == 0 then
			cli.notify("No Orca chat sessions found", vim.log.levels.WARN)
			return
		end

		local items = {}
		for _, ag in ipairs(chats) do
			local label = (ag.workspace or ag.title or ag.agent or "chat")
			local title = (type(ag.title) == "string" and ag.title ~= "") and ag.title or label
			table.insert(items, {
				text = table.concat({ ag.state or "", ag.repo or "Bots", label, title }, " "),
				session_id = ag.orcaSessionId,
				label = label,
				ag = ag,
				title = title,
			})
		end

		local has_snacks, snacks = pcall(require, "snacks")
		if has_snacks and snacks.picker then
			snacks.picker.pick({
				title = "Send to Orca Bot / Chat",
				items = items,
				format = function(item)
					return {
						{ string.format("%-8s", item.ag.state or ""), "DiagnosticInfo" },
						{ " " .. (item.ag.repo or "Bots") .. "/" .. item.label, "Directory" },
						{ "  " .. item.title, "Normal" },
					}
				end,
				confirm = function(picker, item)
					picker:close()
					if item then
						on_pick(item.session_id, item.label)
					end
				end,
			})
			return
		end

		vim.ui.select(items, {
			prompt = "Send to Orca Bot / Chat",
			format_item = function(item)
				return string.format(
					"[%s] %s/%s — %s",
					item.ag.state or "",
					item.ag.repo or "Bots",
					item.label,
					item.title
				)
			end,
		}, function(choice)
			if choice then
				on_pick(choice.session_id, choice.label)
			end
		end)
	end)
end

--- Send current file / visual selection + prompt to this tree's bot (or pick a chat).
function M.message(opts)
	opts = opts or {}
	local is_visual = opts.visual == true
	local force_pick = opts.pick == true
	local context_block = capture_context(is_visual)
	local cwd = vim.uv.cwd() or ""

	cli.resolve_current_bot(cwd, function(info)
		local wt_info = ""
		if info and info.current then
			local branch = cli.short_branch(info.current.branch)
			local name = info.current.displayName or cli.repo_label(info.current)
			wt_info = branch ~= "" and string.format("Worktree: `%s` (branch `%s`)", name, branch)
				or string.format("Workspace: `%s`", name)
		end

		if not force_pick and info and info.session_id and info.bot_name then
			prompt_and_send(info.session_id, info.bot_name, context_block, wt_info)
			return
		end
		pick_chat_target(function(sid, label)
			prompt_and_send(sid, label, context_block, wt_info)
		end)
	end)
end

local function format_chat_entries(res)
	local lines = {}
	local entries = res and res.entries or {}
	local tools = {}

	local function flush_tools()
		if #tools == 0 then
			return
		end
		table.insert(lines, "> _Tools: " .. table.concat(tools, ", ") .. "_")
		table.insert(lines, "")
		tools = {}
	end

	for _, e in ipairs(entries) do
		if e.kind == "tool" then
			table.insert(
				tools,
				(e.name or "tool") .. (e.state and e.state ~= "completed" and (" (" .. e.state .. ")") or "")
			)
		elseif e.kind == "message" and type(e.text) == "string" and vim.trim(e.text) ~= "" then
			flush_tools()
			local header = e.role == "user" and "## You" or "## Bot / Agent"
			table.insert(lines, header)
			table.insert(lines, "")
			for _, l in ipairs(vim.split(e.text, "\n", { plain = true })) do
				table.insert(lines, l)
			end
			table.insert(lines, "")
			table.insert(lines, "---")
			table.insert(lines, "")
		end
	end
	flush_tools()

	if #lines == 0 then
		lines = { "_No messages yet._" }
	end
	return lines
end

--- Open a live-polling floating markdown reader for a bot/chat session.
function M.open_reader(session_id, label)
	local addr = cli.session_address(session_id)
	local buf, win = nil, nil
	local timer = nil
	local active_wait = nil
	local closed = false
	local in_flight = false
	local last_sig = ""
	local grace_polls = 0

	local function stop_poll()
		if timer then
			pcall(timer.stop, timer)
			pcall(timer.close, timer)
			timer = nil
		end
	end

	local function cancel_wait()
		if active_wait then
			pcall(active_wait.kill, active_wait, 15)
			active_wait = nil
		end
	end

	local function mark_closed()
		closed = true
		stop_poll()
		cancel_wait()
	end

	local fetch_and_render

	local function is_visible()
		return not closed
			and buf ~= nil
			and win ~= nil
			and vim.api.nvim_buf_is_valid(buf)
			and vim.api.nvim_win_is_valid(win)
			and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
	end

	local function start_poll()
		if closed or timer or not is_visible() then
			return
		end
		timer = vim.uv.new_timer()
		timer:start(1200, 1200, function()
			vim.schedule(function()
				if closed or not is_visible() then
					stop_poll()
					return
				end
				fetch_and_render(true)
			end)
		end)
	end

	fetch_and_render = function(is_poll)
		if closed or in_flight then
			return
		end
		in_flight = true
		cli.run({ "agent", "read", addr, "--limit", "12", "--json" }, function(res, err)
			in_flight = false
			if closed then
				return
			end
			if err then
				if not is_poll then
					cli.notify("Failed to read " .. label .. ": " .. err, vim.log.levels.ERROR)
				end
				return
			end
			local state = res and res.state or "unknown"
			local lines = format_chat_entries(res)
			local live_tag = state == "working" and "working ⟳" or state
			local title = string.format("%s [%s]", label, live_tag)
			local sig = state .. "\n" .. table.concat(lines, "\n")

			if buf ~= nil then
				if not vim.api.nvim_buf_is_valid(buf) then
					mark_closed()
					return
				end
				if sig ~= last_sig then
					last_sig = sig
					local prev_count = vim.api.nvim_buf_line_count(buf)
					local cur_row = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_cursor(win)[1]
						or prev_count
					local at_bottom = cur_row >= math.max(1, prev_count - 3)
					vim.bo[buf].modifiable = true
					vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
					vim.bo[buf].modifiable = false
					if win and vim.api.nvim_win_is_valid(win) then
						vim.api.nvim_win_set_config(win, { title = " " .. title .. " ", title_pos = "center" })
						if at_bottom then
							vim.api.nvim_win_set_cursor(win, { math.max(1, #lines), 0 })
						end
					end
				end
			else
				last_sig = sig
				buf, win = cli.open_float({
					lines = lines,
					title = title,
					footer = "m: reply · R: refresh · q: close (auto-streams while working)",
					ft = "markdown",
				})
				vim.api.nvim_win_set_cursor(win, { math.max(1, #lines), 0 })

				vim.api.nvim_create_autocmd("BufWipeout", {
					buffer = buf,
					once = true,
					callback = mark_closed,
				})

				vim.keymap.set("n", "R", function()
					fetch_and_render(false)
				end, { buffer = buf, nowait = true, silent = true })

				vim.keymap.set("n", "m", function()
					vim.ui.input({ prompt = "Reply to " .. label .. ": " }, function(input)
						if closed or not input or vim.trim(input) == "" then
							return
						end
						M.send_to_session(session_id, label, vim.trim(input), function(ok, req_id)
							if closed or not ok then
								return
							end
							grace_polls = 8
							start_poll()
							fetch_and_render(false)
							cancel_wait()
							active_wait = M.wait_request(req_id, function()
								active_wait = nil
								if closed then
									return
								end
								grace_polls = 0
								fetch_and_render(false)
							end)
						end)
					end)
				end, { buffer = buf, nowait = true, silent = true })
			end

			if is_visible() and state == "working" then
				grace_polls = 0
				start_poll()
			elseif is_visible() and grace_polls > 0 then
				grace_polls = grace_polls - 1
				start_poll()
			else
				stop_poll()
			end
		end)
	end

	fetch_and_render(false)
end

--- Read the current tree's bot Home chat (or pick a chat if not in a bot tree).
function M.read(opts)
	opts = opts or {}
	if opts.pick then
		pick_chat_target(function(sid, label)
			M.open_reader(sid, label)
		end)
		return
	end
	cli.resolve_current_bot(vim.uv.cwd() or "", function(info)
		if info and info.session_id and info.bot_name then
			M.open_reader(info.session_id, info.bot_name)
			return
		end
		pick_chat_target(function(sid, label)
			M.open_reader(sid, label)
		end)
	end)
end

local function rel_to(abs_path, base_dir)
	if type(abs_path) ~= "string" or abs_path == "" then
		return ""
	end
	if type(base_dir) == "string" and base_dir ~= "" then
		local norm_file = cli.normalize_path(abs_path)
		local norm_base = cli.normalize_path(base_dir)
		if norm_base ~= "" and vim.startswith(norm_file, norm_base .. "/") then
			return norm_file:sub(#norm_base + 2)
		end
	end
	return abs_path
end

local function capture_location(is_visual)
	local abs_path = vim.api.nvim_buf_get_name(0)
	local l1, l2
	if is_visual then
		l1 = vim.fn.line("v")
		l2 = vim.fn.line(".")
		if l1 > l2 then
			l1, l2 = l2, l1
		end
		local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
		vim.api.nvim_feedkeys(esc, "nx", false)
	else
		l1 = vim.api.nvim_win_get_cursor(0)[1]
		l2 = l1
	end
	return { abs_path = abs_path, start_line = l1, end_line = l2 }
end

local function format_location_ref(loc, base_dir)
	local path = rel_to(loc.abs_path, base_dir)
	if path == "" then
		return ""
	end
	if loc.start_line == loc.end_line then
		return string.format("%s:%d ", path, loc.start_line)
	end
	return string.format("%s:%d-%d ", path, loc.start_line, loc.end_line)
end

--- Strip unsafe ASCII control bytes (preserving newline and tab).
function M.sanitize_terminal_text(text)
	if type(text) ~= "string" then
		return ""
	end
	local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
	return (normalized:gsub("[%z\1-\8\11-\31\127]", ""))
end

--- Wrap text in standard bracketed paste escape sequences so multi-line text does not execute per-line.
function M.wrap_bracketed_paste(text)
	return "\27[200~" .. text .. "\27[201~"
end

local function list_agent_terminals(cwd, cb)
	cli.list_workspaces(function(raw)
		local visible = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw or {})
		local current = cli.find_current_worktree(visible, cwd)
		local family = cli.get_family_subtree(visible, current)
		local targets = {}
		if current then
			table.insert(targets, current)
		end
		if family then
			for _, wt in ipairs(family) do
				if not current or cli.wt_id(wt) ~= cli.wt_id(current) then
					table.insert(targets, wt)
				end
			end
		end
		if #targets == 0 then
			cb({})
			return
		end

		local found = {}
		local remaining = #targets
		for _, wt in ipairs(targets) do
			local sel = cli.wt_selector(wt)
			cli.run({ "terminal", "list", "--worktree", sel, "--json" }, function(res)
				for _, t in ipairs(res and res.terminals or {}) do
					if t.handle and t.writable ~= false and not cli.is_nvim_terminal(t) then
						t._wt = wt
						t._same_wt = current ~= nil and cli.wt_id(wt) == cli.wt_id(current)
						table.insert(found, t)
					end
				end
				remaining = remaining - 1
				if remaining == 0 then
					table.sort(found, function(a, b)
						if a._same_wt ~= b._same_wt then
							return a._same_wt
						end
						local aa = a.agentIdentity ~= nil
						local ba = b.agentIdentity ~= nil
						if aa ~= ba then
							return aa
						end
						return (a.lastOutputAt or 0) > (b.lastOutputAt or 0)
					end)
					cb(found)
				end
			end)
		end
	end)
end

--- Send text to a live Orca terminal (submit=false bracketed-pastes multi-line text safely; submit=true submits).
function M.send_to_terminal(handle, label, text, submit, cb)
	local clean = M.sanitize_terminal_text(text)
	local payload = (not submit and clean:find("\n", 1, true)) and M.wrap_bracketed_paste(clean) or clean
	local args = { "terminal", "send", "--terminal", handle, "--text=" .. payload, "--json" }
	if submit then
		table.insert(args, "--enter")
	end
	cli.run(args, function(_, err)
		if err then
			cli.notify("Failed to send to terminal " .. label .. ": " .. err, vim.log.levels.ERROR)
			if cb then
				cb(false)
			end
			return
		end
		cli.notify((submit and "Submitted to " or "Pasted into ") .. label, vim.log.levels.INFO)
		if cb then
			cb(true)
		end
	end)
end

local function pick_terminal_target(terms, prompt_title, on_pick)
	if #terms == 0 then
		cli.notify("No writable non-nvim Orca terminals found in this tree", vim.log.levels.WARN)
		return
	end
	-- Auto-pick ONLY when a single recognized agent terminal exists; never auto-pick a plain shell.
	if #terms == 1 and type(terms[1].agentIdentity) == "string" and terms[1].agentIdentity ~= "" then
		local t = terms[1]
		on_pick(t, t.title or t.agentIdentity or "terminal")
		return
	end

	local items = {}
	for _, t in ipairs(terms) do
		local ws = t._wt and (t._wt.displayName or cli.repo_label(t._wt)) or ""
		local label = (t.title or t.agentIdentity or "terminal")
		table.insert(items, {
			text = table.concat({ t.agentIdentity or "shell", ws, label }, " "),
			term = t,
			label = label,
			ws = ws,
		})
	end

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		snacks.picker.pick({
			title = prompt_title,
			items = items,
			format = function(item)
				return {
					{ string.format("%-8s ", item.term.agentIdentity or "term"), "Function" },
					{ item.ws, "Directory" },
					{ "  " .. item.label, "Normal" },
				}
			end,
			confirm = function(picker, item)
				picker:close()
				if item then
					on_pick(item.term, item.label)
				end
			end,
		})
		return
	end

	vim.ui.select(items, {
		prompt = prompt_title,
		format_item = function(item)
			return string.format("[%s] %s — %s", item.term.agentIdentity or "term", item.ws, item.label)
		end,
	}, function(choice)
		if choice then
			on_pick(choice.term, choice.label)
		end
	end)
end

--- Drop bare `path:line ` or `path:start-end ` reference into a live Orca terminal (no Enter) + clipboard.
function M.drop_reference(opts)
	opts = opts or {}
	local loc = capture_location(opts.visual == true)
	if loc.abs_path == "" then
		cli.notify("Current buffer has no file path", vim.log.levels.WARN)
		return
	end
	local cwd = vim.uv.cwd() or ""
	local fallback_ref = format_location_ref(loc, cwd)
	pcall(vim.fn.setreg, "+", vim.trim(fallback_ref))

	list_agent_terminals(cwd, function(terms)
		if #terms == 0 then
			cli.notify("Copied " .. vim.trim(fallback_ref) .. " (no live agent terminal in this tree)", vim.log.levels.INFO)
			return
		end
		pick_terminal_target(terms, "Drop file:line ref into Orca terminal (no Enter)", function(term, label)
			local ref = format_location_ref(loc, term.worktreePath or cwd)
			pcall(vim.fn.setreg, "+", vim.trim(ref))
			M.send_to_terminal(term.handle, label, ref, false)
		end)
	end)
end

--- Paste context + optional prompt into a live Orca terminal (submit=false pastes; submit=true hits Enter).
function M.send_terminal_message(opts)
	opts = opts or {}
	local submit = opts.submit == true
	local context_block = capture_context(opts.visual == true)
	local cwd = vim.uv.cwd() or ""

	list_agent_terminals(cwd, function(terms)
		pick_terminal_target(
			terms,
			submit and "Submit to Orca terminal agent" or "Paste into Orca terminal agent (no Enter)",
			function(term, label)
				vim.ui.input({
					prompt = (submit and "Submit to " or "Paste to ") .. label .. " (empty = context only): ",
				}, function(input)
					if input == nil then
						return
					end
					local parts = {}
					if context_block ~= "" then
						table.insert(parts, context_block)
					end
					if vim.trim(input) ~= "" then
						table.insert(parts, vim.trim(input))
					end
					local payload = table.concat(parts, "\n")
					if payload == "" then
						return
					end
					M.send_to_terminal(term.handle, label, payload, submit)
				end)
			end
		)
	end)
end

M.format_chat_entries = format_chat_entries
M.list_agent_terminals = list_agent_terminals
M.pick_terminal_target = pick_terminal_target
M.pick_chat_target = pick_chat_target

return M
