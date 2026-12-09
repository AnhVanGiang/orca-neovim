local cli = require("orca.cli")
local chat = require("orca.chat")
local items_mod = require("orca.items")
local mrs_mod = require("orca.mrs")
local bot_mod = require("orca.bot")

local M = {}

local NS = vim.api.nvim_create_namespace("orca_hub")

local TABS = {
	{ id = "items", label = "1 Items" },
	{ id = "worktrees", label = "2 Worktrees" },
	{ id = "mrs", label = "3 MRs" },
	{ id = "chat", label = "4 Chat" },
	{ id = "agents", label = "5 Agents" },
	{ id = "bot", label = "6 Bot" },
}

local TAB_INDEX = {}
for i, t in ipairs(TABS) do
	TAB_INDEX[t.id] = i
end

local STATUS_BADGE = {
	["needs-you"] = { text = "! NEEDS YOU", hl = "DiagnosticError" },
	needs_you = { text = "! NEEDS YOU", hl = "DiagnosticError" },
	in_progress = { text = "● working  ", hl = "DiagnosticInfo" },
	["in-progress"] = { text = "● working  ", hl = "DiagnosticInfo" },
	waiting = { text = "◷ waiting  ", hl = "DiagnosticWarn" },
	planned = { text = "○ planned  ", hl = "Comment" },
}

local AGENT_HL = {
	working = "DiagnosticInfo",
	waiting = "DiagnosticWarn",
	blocked = "DiagnosticError",
	done = "DiagnosticOk",
}

-- Track active singleton hub instance so :Orca reuses the sticky tab instead of duplicating it.
local active_hub = nil

function M.get_tabpage()
	if active_hub and active_hub.is_alive() then
		return active_hub.tabpage
	end
	return nil
end

local function esc_statusline(s)
	return (tostring(s or ""):gsub("%%", "%%%%"))
end

local function order_worktrees(worktrees)
	local by_id, children = cli.build_tree_index(worktrees)
	local roots = {}
	for _, wt in ipairs(worktrees) do
		local pid = cli.parent_id_of(wt)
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
		local id = cli.wt_id(wt)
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

local function open_help_float(tab_id)
	local common = {
		"# Orca Hub Keymaps",
		"",
		"## Navigation",
		"- `1`..`5` / `<Tab>` / `<S-Tab>` — Switch views (Items, Worktrees, MRs, Chat, Agents)",
		"- `/` — Open full fuzzy `Snacks.picker` for current view",
		"- `A` — Toggle scope (current bot/tree <-> all)",
		"- `R` — Refresh current view",
		"- `q` — Close Orca hub",
		"- `g?` — Show this help",
		"",
	}
	local per_tab = {
		items = {
			"## Items View",
			"- `<CR>` — Inspect item detail, questions & linked reports",
			"- `g` — Focus this item's bot chat in Orca GUI",
			"- `n` — Toggle `needs-you` filter (press `n` / `N` / `<BS>` to show all open again)",
		},
		worktrees = {
			"## Worktrees View",
			"- `<CR>` — Open/reuse Neovim tab `:tcd`'d to this worktree (single `nvim`, configurable)",
			"- `o` — Open/focus a separate `nvim` terminal inside that Orca workspace",
			"- `g` — Focus worktree/bot Home chat in Orca GUI",
			"- `c` — Run `:tcd` in current tab without opening a new tab",
			"- `l` — Open floating `lazygit -p <path>`",
			"- `d` — Open `DiffviewOpen origin/main...HEAD`",
		},
		mrs = {
			"## MRs View",
			"- `<CR>` / `d` — Open `DiffviewOpen origin/<target>...HEAD`",
			"- `l` — Open floating `lazygit -p <path>`",
			"- `b` — Open MR/PR URL in browser",
			"- `m` — Message tree bot about this MR",
		},
		chat = {
			"## Chat View",
			"- `m` — Send a follow-up message to bot chat",
			"- `R` — Refresh latest messages",
		},
		agents = {
			"## Agents View",
			"- `<CR>` — Open agent's chat inside Tab 4 (`Chat`) with live streaming",
			"- `r` — Focus out to this agent/bot's Home chat in Orca GUI",
		},
		bot = {
			"## Bot View (Soul, Memory, Automations, Tools)",
			"- `<CR>` on file/fact — Open `SOUL.md` / `MEMORY.md` / `memory/*.md` in a new tab",
			"- `x` on memory fact — Forget fact via `orca bot memory forget`",
			"- `<CR>` on automation — Inspect prompt & recent runs",
			"- `p` on automation — Run automation now",
			"- `t` on automation — Toggle enabled / disabled",
			"- `x` on automation — Remove automation",
			"- `A` — Toggle this bot's automations <-> all automations",
		},
	}
	for _, l in ipairs(per_tab[tab_id] or {}) do
		table.insert(common, l)
	end
	cli.open_float({
		lines = common,
		title = "Orca Help",
		footer = "q / <Esc>: close",
		width = 72,
		ft = "markdown",
	})
end

--- Open or reuse the unified tabbed Orca hub (`:Orca [items|worktrees|mrs|chat|agents]`).
function M.open(opts)
	opts = opts or {}
	local layout = opts.layout or "tab" -- "tab" | "float"
	local initial_tab = TAB_INDEX[opts.tab] or 1
	local cwd = vim.uv.cwd() or ""

	-- Reuse existing live hub if already open (sticky tab behavior like kubectl.nvim)
	if active_hub and active_hub.is_alive() and active_hub.layout == layout then
		active_hub.focus(opts.tab and initial_tab or nil)
		return
	end
	if active_hub and active_hub.is_alive() then
		active_hub.close()
	end

	local state = {
		tab = initial_tab,
		layout = layout,
		bot_name = nil,
		session_id = nil,
		chat_session_id = nil,
		chat_label = nil,
		chat_sig = "",
		chat_in_flight = false,
		chat_grace_polls = 0,
		chat_timer = nil,
		current_wt = nil,
		family_root = nil,
		all_wts = {},
		family_wts = {},
		items_scope = "bot",
		items_only_needs = false,
		items_data = nil,
		items_loading = true,
		wt_scope = "tree",
		mrs_scope = "tree",
		mrs_data = nil,
		mrs_loading = false,
		chat_data = nil,
		chat_loading = false,
		agents_scope = "tree",
		agents_data = nil,
		agents_loading = false,
		bot_auto_scope = "bot",
		bot_data = nil,
		bot_loading = false,
		row_map = {},
	}

	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].buflisted = false
	vim.bo[buf].modifiable = false
	pcall(vim.api.nvim_buf_set_name, buf, "Orca")

	local win, tabpage
	if layout == "float" then
		local width = math.min(118, math.floor(vim.o.columns * 0.88))
		local height = math.min(34, math.floor(vim.o.lines * 0.82))
		win = vim.api.nvim_open_win(buf, true, {
			relative = "editor",
			width = width,
			height = height,
			row = math.floor((vim.o.lines - height) / 2),
			col = math.floor((vim.o.columns - width) / 2),
			style = "minimal",
			border = "rounded",
			title = " Orca ",
			title_pos = "center",
			footer = " 1-5 / Tab: switch · /: picker · R: refresh · g?: help · q: close ",
			footer_pos = "center",
		})
	else
		vim.cmd.tabnew()
		win = vim.api.nvim_get_current_win()
		tabpage = vim.api.nvim_get_current_tabpage()
		vim.api.nvim_win_set_buf(win, buf)
	end

	vim.wo[win].cursorline = true
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true

	local function is_alive()
		return vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)
	end

	local function is_visible()
		return is_alive() and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
	end

	local function stop_chat_poll()
		if state.chat_timer then
			pcall(state.chat_timer.stop, state.chat_timer)
			pcall(state.chat_timer.close, state.chat_timer)
			state.chat_timer = nil
		end
	end

	local function close()
		stop_chat_poll()
		if active_hub and active_hub.buf == buf then
			active_hub = nil
		end
		if vim.api.nvim_win_is_valid(win) then
			if layout == "tab" and #vim.api.nvim_list_tabpages() == 1 then
				vim.cmd.enew()
				if vim.api.nvim_buf_is_valid(buf) then
					pcall(vim.api.nvim_buf_delete, buf, { force = true })
				end
			else
				vim.api.nvim_win_close(win, true)
			end
		end
	end

	local function leave_for_action()
		if layout == "float" then
			close()
		end
	end

	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			stop_chat_poll()
			if active_hub and active_hub.buf == buf then
				active_hub = nil
			end
		end,
	})

	local function current_row_entry()
		if not is_alive() then
			return nil
		end
		local line = vim.api.nvim_win_get_cursor(win)[1]
		return state.row_map[line]
	end

	local function scoped_wts(scope)
		if scope == "tree" and #state.family_wts > 1 then
			return state.family_wts
		end
		return state.all_wts
	end

	local function tab_badge(id)
		if id == "items" and state.items_data then
			local needs = 0
			for _, it in ipairs(state.items_data) do
				if it.status == "needs-you" or it.status == "needs_you" then
					needs = needs + 1
				end
			end
			return needs > 0 and string.format("(%d!)", needs) or string.format("(%d)", #state.items_data)
		elseif id == "worktrees" and #state.all_wts > 0 then
			return string.format("(%d)", #scoped_wts(state.wt_scope))
		elseif id == "mrs" and state.mrs_data then
			return string.format("(%d)", #state.mrs_data)
		elseif id == "chat" and state.chat_data and state.chat_data.state then
			return state.chat_data.state == "working" and "[working ⟳]" or ("[" .. state.chat_data.state .. "]")
		elseif id == "agents" and state.agents_data then
			return string.format("(%d)", #state.agents_data)
		elseif id == "bot" and state.bot_data then
			return string.format("(%d auto)", #state.bot_data.automations)
		end
		return ""
	end

	local function short_hints(id)
		if id == "items" then
			local n_hint = state.items_only_needs and "n show all" or "n needs"
			return "<CR> detail · g GUI · " .. n_hint .. " · A all · / picker · g? help"
		elseif id == "worktrees" then
			return "<CR> tab · o orca-nvim · l lazygit · d diff · g GUI · g? help"
		elseif id == "mrs" then
			return "<CR> diff · l lazygit · b web · m bot · A all · g? help"
		elseif id == "chat" then
			return "m reply · R refresh · auto-streams · g? help"
		elseif id == "agents" then
			return "<CR> open chat · r Orca GUI · A all · / picker · g? help"
		elseif id == "bot" then
			return "<CR> open · p run · t toggle · x forget/rm · A all · g? help"
		end
		return "g? help"
	end

	local function update_sticky_winbar()
		if not is_alive() then
			return
		end
		local parts = { "%#Special# Orca %#Comment#│" }
		for i, t in ipairs(TABS) do
			local badge = tab_badge(t.id)
			local label = badge ~= "" and (t.label .. " " .. badge) or t.label
			local is_active = i == state.tab
			local hl = is_active and "%#Title#" or "%#Comment#"
			local chunk = is_active and ("[" .. esc_statusline(label) .. "]") or (" " .. esc_statusline(label) .. " ")
			table.insert(parts, " " .. hl .. chunk)
		end
		local ctx = state.bot_name
			or (state.family_root and (state.family_root.displayName or cli.repo_label(state.family_root)))
			or "All"
		local active_id = TABS[state.tab].id
		table.insert(
			parts,
			string.format(
				"%%=%%#Directory#%s %%#Comment#· %s ",
				esc_statusline(ctx),
				esc_statusline(short_hints(active_id))
			)
		)
		vim.wo[win].winbar = table.concat(parts, "")

		if layout == "float" then
			vim.api.nvim_win_set_config(win, {
				title = string.format(" Orca · %s ", ctx),
				title_pos = "center",
				footer = " " .. short_hints(active_id) .. " · q: close ",
				footer_pos = "center",
			})
		end
	end

	local function render()
		if not is_alive() then
			return
		end
		update_sticky_winbar()

		local lines = {}
		local hls = {}
		state.row_map = {}

		local function add_line(text, segments, entry)
			table.insert(lines, text)
			local row_idx = #lines
			if entry then
				state.row_map[row_idx] = entry
			end
			if segments then
				for _, seg in ipairs(segments) do
					table.insert(hls, { row = row_idx - 1, col = seg[1], end_col = seg[2], hl = seg[3] })
				end
			end
		end

		local win_w = math.max(40, vim.api.nvim_win_get_width(win) - 2)
		local active_id = TABS[state.tab].id
		local context_name = state.bot_name
			or (state.family_root and (state.family_root.displayName or cli.repo_label(state.family_root)))
			or "All Workspaces"

		if active_id == "items" then
			local scope_lbl = state.items_scope == "all" and "All Bots" or (state.bot_name or "All Bots")
			add_line(
				string.format(
					" %-12s %-6s %s  (%s%s)",
					"STATUS",
					"ID",
					"TITLE",
					scope_lbl,
					state.items_only_needs and " · needs-you" or ""
				),
				{ { 0, -1, "Comment" } }
			)
			add_line(" " .. string.rep("─", win_w - 1), { { 0, -1, "Comment" } })
			if state.items_loading then
				add_line(" Loading bot items...", { { 0, -1, "Comment" } })
			else
				local list = state.items_data or {}
				local shown = 0
				for _, it in ipairs(list) do
					local is_ny = it.status == "needs-you" or it.status == "needs_you"
					if not state.items_only_needs or is_ny then
						shown = shown + 1
						local badge = STATUS_BADGE[it.status]
							or { text = string.format("%-11s", it.status or ""), hl = "Comment" }
						local bname = it._botName or (it.owner and it.owner.name) or ""
						local prefix = " " .. badge.text .. string.format("  #%-4d ", it.number or 0)
						local bot_tag = state.items_scope == "all" and ("[" .. bname .. "] ") or ""
						local text = prefix .. bot_tag .. (it.title or "")
						local segs = {
							{ 1, 1 + #badge.text, badge.hl },
							{ 1 + #badge.text, #prefix, "Comment" },
						}
						if bot_tag ~= "" then
							table.insert(segs, { #prefix, #prefix + #bot_tag, "Special" })
						end
						add_line(text, segs, { kind = "item", item = it, bot_name = bname })
					end
				end
				if shown == 0 then
					add_line(
						state.items_only_needs and " No items currently need you. (press n or <BS> to show all open)"
							or " No open items found.",
						{ { 0, -1, "Comment" } }
					)
				end
			end
		elseif active_id == "worktrees" then
			local wts = scoped_wts(state.wt_scope)
			local scope_lbl = (state.wt_scope == "tree" and #state.family_wts > 1) and ("Tree: " .. context_name)
				or "All Workspaces"
			add_line(string.format(" WORKSPACES · %s (%d)", scope_lbl, #wts), { { 0, -1, "Comment" } })
			add_line(" " .. string.rep("─", win_w - 1), { { 0, -1, "Comment" } })
			if #wts == 0 then
				add_line(" Loading workspaces...", { { 0, -1, "Comment" } })
			else
				for _, entry in ipairs(order_worktrees(wts)) do
					local wt = entry.wt
					local repo = cli.repo_label(wt)
					local name = wt.displayName or vim.fs.basename(wt.path or "")
					local branch = cli.short_branch(wt.branch)
					local is_cur = state.current_wt ~= nil and cli.wt_id(wt) == cli.wt_id(state.current_wt)
					local marker = is_cur and "* " or "  "
					local indent = entry.depth > 0 and (string.rep("  ", entry.depth - 1) .. "↳ ") or ""
					local head = " " .. marker .. indent
					local br = (branch ~= "" and branch ~= name) and ("  (" .. branch .. ")") or ""
					local text = head .. repo .. " / " .. name .. br
					local segs = {
						{ 1, 3, is_cur and "DiagnosticOk" or "Comment" },
						{ #head, #head + #repo, cli.is_folder_workspace(wt) and "Special" or "Directory" },
					}
					if br ~= "" then
						table.insert(segs, { #text - #br, #text, "DiagnosticInfo" })
					end
					add_line(text, segs, { kind = "worktree", wt = wt, name = name })
				end
			end
		elseif active_id == "mrs" then
			local scope_lbl = (state.mrs_scope == "tree" and #state.family_wts > 1) and ("Tree: " .. context_name)
				or "All Worktrees"
			add_line(
				string.format(" %-7s %-24s %s  (%s)", "MR/PR", "REPO", "TITLE", scope_lbl),
				{ { 0, -1, "Comment" } }
			)
			add_line(" " .. string.rep("─", win_w - 1), { { 0, -1, "Comment" } })
			if state.mrs_loading or state.mrs_data == nil then
				add_line(" Fetching open MRs/PRs via glab/gh...", { { 0, -1, "Comment" } })
			elseif #state.mrs_data == 0 then
				add_line(" No open MRs/PRs found in this scope.", { { 0, -1, "Comment" } })
			else
				for _, mr in ipairs(state.mrs_data) do
					local repo = cli.repo_label(mr.wt)
					local ref = string.format(" %-7s ", mr.ref_label)
					local repo_col = string.format("%-24s ", repo:sub(1, 24))
					local draft = mr.draft and "[Draft] " or ""
					local text = ref .. repo_col .. draft .. mr.title
					local segs = {
						{ 1, #ref, "DiagnosticInfo" },
						{ #ref, #ref + #repo_col, "Directory" },
					}
					if draft ~= "" then
						local ds = #ref + #repo_col
						table.insert(segs, { ds, ds + #draft, "DiagnosticWarn" })
					end
					add_line(text, segs, { kind = "mr", mr = mr })
				end
			end
		elseif active_id == "chat" then
			local target_sid = state.chat_session_id or state.session_id
			local target_label = state.chat_label or state.bot_name or "Bot"
			local st = state.chat_data and state.chat_data.state or ""
			local st_str = st == "working" and "working ⟳ (live)" or (st ~= "" and st or "idle")
			add_line(
				string.format(" CHAT · %s [%s]  (m: reply · R: refresh)", target_label, st_str),
				{ { 0, -1, st == "working" and "DiagnosticInfo" or "Comment" } }
			)
			add_line(" " .. string.rep("─", win_w - 1), { { 0, -1, "Comment" } })
			if not target_sid then
				add_line(" No chat selected. Press 5 (Agents) + <CR>, or / to pick any chat.", { { 0, -1, "Comment" } })
			elseif state.chat_loading and not state.chat_data then
				add_line(" Loading chat for " .. target_label .. "...", { { 0, -1, "Comment" } })
			else
				local md = chat.format_chat_entries(state.chat_data)
				for _, l in ipairs(md) do
					local hl = nil
					if vim.startswith(l, "## ") then
						hl = "Title"
					elseif vim.startswith(l, "> ") or l == "---" then
						hl = "Comment"
					end
					add_line(" " .. l, hl and { { 0, -1, hl } } or nil)
				end
			end
		elseif active_id == "agents" then
			local scope_lbl = (state.agents_scope == "tree" and #state.family_wts > 1) and ("Tree: " .. context_name)
				or "All Agents"
			add_line(
				string.format(" %-9s %-10s %-30s %s (%s)", "STATE", "AGENT", "WORKSPACE", "TITLE", scope_lbl),
				{ { 0, -1, "Comment" } }
			)
			add_line(" " .. string.rep("─", win_w - 1), { { 0, -1, "Comment" } })
			if state.agents_loading or state.agents_data == nil then
				add_line(" Loading active Orca agents...", { { 0, -1, "Comment" } })
			elseif #state.agents_data == 0 then
				add_line(" No active agents found in this scope.", { { 0, -1, "Comment" } })
			else
				for _, ag in ipairs(state.agents_data) do
					local st = string.format(" %-9s ", ag.state or "")
					local kind = string.format("%-10s ", (ag.agent or "agent"):sub(1, 10))
					local ws_raw = (ag.repo or "Bots") .. "/" .. (ag.workspace or "")
					local ws = string.format("%-30s ", ws_raw:sub(1, 30))
					local title = (type(ag.title) == "string" and ag.title ~= "") and ag.title or (ag.kind or "")
					local text = st .. kind .. ws .. title
					add_line(text, {
						{ 1, #st, AGENT_HL[ag.state] or "Comment" },
						{ #st, #st + #kind, "Function" },
						{ #st + #kind, #st + #kind + #ws, "Directory" },
					}, { kind = "agent", ag = ag, title = title })
				end
			end
		elseif active_id == "bot" then
			local bname = state.bot_name or "No bot for this workspace"
			add_line(
				string.format(
					" BOT · %s  (automations: %s)",
					bname,
					state.bot_auto_scope == "all" and "all" or "this bot"
				),
				{ { 0, -1, "Comment" } }
			)
			add_line(" " .. string.rep("─", win_w - 1), { { 0, -1, "Comment" } })
			if state.bot_loading or state.bot_data == nil then
				add_line(" Loading Soul, Memory, Automations & Tools...", { { 0, -1, "Comment" } })
			else
				local bd = state.bot_data

				add_line(" FILES  (<CR> edit in new tab)", { { 0, -1, "Title" } })
				if #bd.files == 0 then
					add_line("   (no bot folder files in this workspace)", { { 0, -1, "Comment" } })
				else
					for _, f in ipairs(bd.files) do
						add_line("   " .. f.label, { { 3, 3 + #f.label, "Directory" } }, { kind = "bot_file", file = f })
					end
				end

				add_line("")
				add_line(
					string.format(" MEMORY FACTS (%d)  (<CR> edit · x forget)", #bd.facts),
					{ { 0, -1, "Title" } }
				)
				if #bd.facts == 0 then
					add_line("   (no facts in MEMORY.md)", { { 0, -1, "Comment" } })
				else
					for _, fact in ipairs(bd.facts) do
						local line = "   - " .. fact.text
						add_line(line, { { 3, 5, "Comment" } }, { kind = "bot_fact", fact = fact })
					end
				end

				add_line("")
				add_line(
					string.format(
						" AUTOMATIONS (%d)  (<CR> details/runs · p run · t toggle · x remove · A all)",
						#bd.automations
					),
					{ { 0, -1, "Title" } }
				)
				if #bd.automations == 0 then
					add_line("   (none)", { { 0, -1, "Comment" } })
				else
					for _, auto in ipairs(bd.automations) do
						local enabled = auto.enabled ~= false
						local badge = enabled and "● on  " or "○ off "
						local sched = bot_mod.format_schedule(auto)
						local prefix = "   " .. badge .. " "
						local sched_tag = "  [" .. sched .. "]"
						local text = prefix .. (auto.name or auto.id) .. sched_tag
						add_line(text, {
							{ 3, 3 + #badge, enabled and "DiagnosticOk" or "Comment" },
							{ #text - #sched_tag, #text, "DiagnosticInfo" },
						}, { kind = "automation", auto = auto })
					end
				end

				add_line("")
				add_line(" TOOLS & MCP SERVERS", { { 0, -1, "Title" } })
				local tools = bd.tools
				if not tools then
					add_line("   (no bot tools loaded)", { { 0, -1, "Comment" } })
				else
					local own = {}
					for _, t in ipairs(tools.own or {}) do
						table.insert(own, t.name or "tool")
					end
					local inh = {}
					for _, t in ipairs(tools.inherited or {}) do
						table.insert(inh, (t.name or "tool") .. (t.plugin and " (plugin)" or ""))
					end
					add_line(
						"   Own:       " .. (#own > 0 and table.concat(own, ", ") or "(none)"),
						{ { 3, 14, "Comment" } }
					)
					add_line(
						"   Inherited: " .. (#inh > 0 and table.concat(inh, ", ") or "(none)"),
						{ { 3, 14, "Comment" } }
					)
				end
			end
		end

		local prev_count = vim.api.nvim_buf_line_count(buf)
		local cur_line = vim.api.nvim_win_get_cursor(win)[1]
		local was_at_bottom = cur_line >= math.max(1, prev_count - 3) or prev_count <= 3

		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
		for _, h in ipairs(hls) do
			vim.api.nvim_buf_add_highlight(buf, NS, h.hl, h.row, h.col, h.end_col)
		end

		if active_id == "chat" then
			if was_at_bottom then
				vim.api.nvim_win_set_cursor(win, { math.max(1, #lines), 0 })
			end
		elseif cur_line < 3 or cur_line > #lines then
			vim.api.nvim_win_set_cursor(win, { math.min(3, #lines), 0 })
		end
	end

	-- Async loaders
	local function load_items()
		state.items_loading = true
		render()
		local use_bot = state.items_scope == "bot" and state.bot_name ~= nil
		if use_bot then
			items_mod.fetch_items_for_bots({ state.bot_name }, function(list)
				state.items_data = list
				state.items_loading = false
				render()
			end)
			return
		end
		cli.run({ "bot", "list", "--json" }, function(res)
			local names = {}
			for _, b in ipairs(res and res.bots or {}) do
				if type(b.name) == "string" and b.name ~= "" then
					table.insert(names, b.name)
				end
			end
			items_mod.fetch_items_for_bots(names, function(list)
				state.items_data = list
				state.items_loading = false
				render()
			end)
		end)
	end

	local function load_mrs()
		state.mrs_loading = true
		render()
		mrs_mod.fetch_mrs_parallel(scoped_wts(state.mrs_scope), function(list)
			state.mrs_data = list
			state.mrs_loading = false
			render()
		end)
	end

	local load_chat

	local function start_chat_poll()
		if state.chat_timer or not is_visible() then
			return
		end
		state.chat_timer = vim.uv.new_timer()
		state.chat_timer:start(1200, 1200, function()
			vim.schedule(function()
				if not is_visible() or TABS[state.tab].id ~= "chat" then
					stop_chat_poll()
					return
				end
				load_chat(true)
			end)
		end)
	end

	load_chat = function(is_poll)
		local target_sid = state.chat_session_id or state.session_id
		if not target_sid then
			stop_chat_poll()
			render()
			return
		end
		if state.chat_in_flight then
			return
		end
		state.chat_in_flight = true
		if not is_poll then
			state.chat_loading = true
			render()
		end
		cli.run({ "agent", "read", cli.session_address(target_sid), "--limit", "12", "--json" }, function(res)
			state.chat_in_flight = false
			state.chat_loading = false
			if not is_alive() then
				stop_chat_poll()
				return
			end
			local st = res and res.state or ""
			local lines = chat.format_chat_entries(res)
			local sig = target_sid .. ":" .. st .. ":" .. table.concat(lines, "\n")
			state.chat_data = res
			if not is_poll or sig ~= state.chat_sig then
				state.chat_sig = sig
				render()
			end
			if is_visible() and TABS[state.tab].id == "chat" and st == "working" then
				state.chat_grace_polls = 0
				start_chat_poll()
			elseif is_visible() and TABS[state.tab].id == "chat" and state.chat_grace_polls > 0 then
				state.chat_grace_polls = state.chat_grace_polls - 1
				start_chat_poll()
			else
				stop_chat_poll()
			end
		end)
	end

	local function load_agents()
		state.agents_loading = true
		render()
		cli.run({ "agent", "list", "--json" }, function(res)
			local all = res and res.agents or {}
			if state.agents_scope == "tree" and #state.family_wts > 1 then
				local allowed = {}
				for _, wt in ipairs(state.family_wts) do
					allowed[cli.wt_id(wt)] = true
				end
				local in_tree = {}
				for _, ag in ipairs(all) do
					if ag.worktreeId and allowed[ag.worktreeId] then
						table.insert(in_tree, ag)
					end
				end
				state.agents_data = #in_tree > 0 and in_tree or all
			else
				state.agents_data = all
			end
			state.agents_loading = false
			render()
		end)
	end

	local function load_bot()
		state.bot_loading = true
		render()
		local bot_path = (state.family_root and cli.is_folder_workspace(state.family_root) and state.family_root.path)
			or (state.current_wt and cli.is_folder_workspace(state.current_wt) and state.current_wt.path)
			or nil
		local ws_id = (state.family_root and cli.is_folder_workspace(state.family_root) and cli.wt_id(state.family_root))
			or (state.current_wt and cli.is_folder_workspace(state.current_wt) and cli.wt_id(state.current_wt))
			or nil
		bot_mod.load_overview({
			bot_name = state.bot_name,
			bot_path = bot_path,
			workspace_id = ws_id,
			auto_scope = state.bot_name and state.bot_auto_scope or "all",
		}, function(data)
			state.bot_data = data
			state.bot_loading = false
			render()
		end)
	end

	local function ensure_tab_loaded(tab_idx)
		local id = TABS[tab_idx].id
		if id == "items" and state.items_data == nil and not state.items_loading then
			load_items()
		elseif id == "mrs" and state.mrs_data == nil and not state.mrs_loading then
			load_mrs()
		elseif id == "chat" then
			load_chat(false)
		elseif id == "agents" and state.agents_data == nil and not state.agents_loading then
			load_agents()
		elseif id == "bot" and state.bot_data == nil and not state.bot_loading then
			load_bot()
		end
	end

	local function switch_tab(idx)
		local next_tab = ((idx - 1) % #TABS) + 1
		if TABS[next_tab].id ~= "chat" then
			stop_chat_poll()
		end
		state.tab = next_tab
		render()
		ensure_tab_loaded(state.tab)
	end

	local function refresh_current()
		local id = TABS[state.tab].id
		if id == "items" then
			load_items()
		elseif id == "mrs" then
			load_mrs()
		elseif id == "chat" then
			load_chat()
		elseif id == "agents" then
			load_agents()
		elseif id == "bot" then
			load_bot()
		elseif id == "worktrees" then
			cli.list_workspaces(function(raw)
				if raw then
					state.all_wts = vim.tbl_filter(function(w)
						return not w.isArchived
					end, raw)
					state.current_wt = cli.find_current_worktree(state.all_wts, cwd)
					local fam, root = cli.get_family_subtree(state.all_wts, state.current_wt)
					state.family_wts = fam or {}
					state.family_root = root
					render()
				end
			end)
		end
	end

	active_hub = {
		buf = buf,
		win = win,
		tabpage = tabpage,
		layout = layout,
		is_alive = is_alive,
		close = close,
		focus = function(tab_idx)
			if tabpage and vim.api.nvim_tabpage_is_valid(tabpage) then
				vim.api.nvim_set_current_tabpage(tabpage)
			end
			if vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
			end
			if tab_idx then
				switch_tab(tab_idx)
			end
		end,
	}

	-- Keymaps
	local map_opts = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set("n", "q", close, map_opts)
	if layout == "float" then
		vim.keymap.set("n", "<Esc>", close, map_opts)
	end
	vim.keymap.set("n", "g?", function()
		open_help_float(TABS[state.tab].id)
	end, map_opts)
	vim.keymap.set("n", "<Tab>", function()
		switch_tab(state.tab + 1)
	end, map_opts)
	vim.keymap.set("n", "<S-Tab>", function()
		switch_tab(state.tab - 1)
	end, map_opts)
	for i = 1, #TABS do
		vim.keymap.set("n", tostring(i), function()
			switch_tab(i)
		end, map_opts)
	end
	vim.keymap.set("n", "R", refresh_current, map_opts)

	vim.keymap.set("n", "/", function()
		local id = TABS[state.tab].id
		leave_for_action()
		local orca = require("orca")
		if id == "items" then
			orca.pick_items({ scope = state.items_scope, only_needs_you = state.items_only_needs })
		elseif id == "worktrees" then
			orca.pick_worktrees({ scope = state.wt_scope })
		elseif id == "mrs" then
			orca.pick_mrs({ scope = state.mrs_scope })
		elseif id == "chat" then
			orca.read_bot({ pick = true })
		elseif id == "agents" then
			orca.pick_agents({ scope = state.agents_scope })
		end
	end, map_opts)

	vim.keymap.set("n", "n", function()
		if TABS[state.tab].id == "items" then
			state.items_only_needs = not state.items_only_needs
			render()
		end
	end, map_opts)

	for _, reset_key in ipairs({ "N", "<BS>" }) do
		vim.keymap.set("n", reset_key, function()
			if TABS[state.tab].id == "items" and state.items_only_needs then
				state.items_only_needs = false
				render()
			end
		end, map_opts)
	end

	vim.keymap.set("n", "A", function()
		local id = TABS[state.tab].id
		if id == "items" then
			state.items_scope = state.items_scope == "bot" and "all" or "bot"
			load_items()
		elseif id == "worktrees" then
			state.wt_scope = state.wt_scope == "tree" and "all" or "tree"
			render()
		elseif id == "mrs" then
			state.mrs_scope = state.mrs_scope == "tree" and "all" or "tree"
			load_mrs()
		elseif id == "agents" then
			state.agents_scope = state.agents_scope == "tree" and "all" or "tree"
			load_agents()
		elseif id == "bot" then
			state.bot_auto_scope = state.bot_auto_scope == "bot" and "all" or "bot"
			load_bot()
		end
	end, map_opts)

	vim.keymap.set("n", "<CR>", function()
		local entry = current_row_entry()
		if not entry then
			return
		end
		if entry.kind == "item" then
			leave_for_action()
			items_mod.open_item_detail(entry.item.number, entry.bot_name)
		elseif entry.kind == "worktree" then
			leave_for_action()
			require("orca").open_worktree(entry.wt, entry.name)
		elseif entry.kind == "mr" then
			leave_for_action()
			mrs_mod.open_diffview(entry.mr.wt.path, entry.mr.target_branch)
		elseif entry.kind == "agent" and entry.ag.orcaSessionId then
			state.chat_session_id = entry.ag.orcaSessionId
			state.chat_label = entry.ag.workspace or entry.title or entry.ag.agent or "Agent"
			state.chat_data = nil
			state.chat_sig = ""
			switch_tab(TAB_INDEX.chat)
		elseif entry.kind == "bot_file" then
			leave_for_action()
			vim.cmd.tabnew(vim.fn.fnameescape(entry.file.path))
		elseif entry.kind == "bot_fact" then
			leave_for_action()
			vim.cmd.tabnew(vim.fn.fnameescape(entry.fact.path))
			pcall(vim.api.nvim_win_set_cursor, 0, { entry.fact.lnum, 0 })
		elseif entry.kind == "automation" then
			bot_mod.open_automation_detail(entry.auto, load_bot)
		end
	end, map_opts)

	vim.keymap.set("n", "l", function()
		local entry = current_row_entry()
		if entry and entry.kind == "worktree" then
			leave_for_action()
			mrs_mod.open_lazygit(entry.wt.path)
		elseif entry and entry.kind == "mr" then
			leave_for_action()
			mrs_mod.open_lazygit(entry.mr.wt.path)
		end
	end, map_opts)

	vim.keymap.set("n", "d", function()
		local entry = current_row_entry()
		if entry and entry.kind == "worktree" then
			leave_for_action()
			mrs_mod.open_diffview(entry.wt.path, "main")
		elseif entry and entry.kind == "mr" then
			leave_for_action()
			mrs_mod.open_diffview(entry.mr.wt.path, entry.mr.target_branch)
		end
	end, map_opts)

	vim.keymap.set("n", "g", function()
		local entry = current_row_entry()
		if entry and entry.kind == "worktree" then
			leave_for_action()
			require("orca").activate_worktree_gui(entry.wt, entry.name)
		elseif entry and entry.kind == "item" then
			leave_for_action()
			chat.focus_bot_chat_gui(entry.bot_name, entry.item.chat and entry.item.chat.id)
		end
	end, map_opts)

	vim.keymap.set("n", "o", function()
		local entry = current_row_entry()
		if entry and entry.kind == "worktree" then
			leave_for_action()
			require("orca").focus_worktree_nvim(entry.wt, entry.name)
		end
	end, map_opts)

	vim.keymap.set("n", "c", function()
		local entry = current_row_entry()
		if entry and entry.kind == "worktree" and entry.wt.path then
			leave_for_action()
			vim.cmd.tcd(vim.fn.fnameescape(entry.wt.path))
			cli.notify("tcd -> " .. entry.wt.path)
		end
	end, map_opts)

	vim.keymap.set("n", "b", function()
		local entry = current_row_entry()
		if entry and entry.kind == "mr" and entry.mr.web_url ~= "" then
			vim.ui.open(entry.mr.web_url)
		end
	end, map_opts)

	vim.keymap.set("n", "r", function()
		local entry = current_row_entry()
		if entry and entry.kind == "agent" then
			leave_for_action()
			chat.focus_agent_gui(entry.ag)
		end
	end, map_opts)

	vim.keymap.set("n", "p", function()
		local entry = current_row_entry()
		if entry and entry.kind == "automation" then
			bot_mod.run_automation(entry.auto, load_bot)
		end
	end, map_opts)

	vim.keymap.set("n", "t", function()
		local entry = current_row_entry()
		if entry and entry.kind == "automation" then
			bot_mod.toggle_automation(entry.auto, load_bot)
		end
	end, map_opts)

	vim.keymap.set("n", "x", function()
		local entry = current_row_entry()
		if entry and entry.kind == "bot_fact" then
			bot_mod.forget_fact(state.bot_name, entry.fact.text, load_bot)
		elseif entry and entry.kind == "automation" then
			bot_mod.remove_automation(entry.auto, load_bot)
		end
	end, map_opts)

	vim.keymap.set("n", "m", function()
		local id = TABS[state.tab].id
		if id == "mrs" then
			local entry = current_row_entry()
			if entry and entry.kind == "mr" then
				leave_for_action()
				mrs_mod.message_bot_about_mr(entry.mr)
			end
			return
		end
		local target_sid = state.chat_session_id or state.session_id
		local target_label = state.chat_label or state.bot_name or "Bot"
		if id == "chat" and target_sid then
			vim.ui.input({ prompt = "Reply to " .. target_label .. ": " }, function(input)
				if not input or vim.trim(input) == "" then
					return
				end
				chat.send_to_session(target_sid, target_label, vim.trim(input), function(ok, req_id)
					if ok then
						state.chat_grace_polls = 8
						start_chat_poll()
						load_chat(false)
						chat.wait_request(req_id, function()
							state.chat_grace_polls = 0
							if is_alive() and TABS[state.tab].id == "chat" then
								load_chat(false)
							end
						end)
					end
				end)
			end)
		end
	end, map_opts)

	local au_group = vim.api.nvim_create_augroup("orca_hub_poll_" .. buf, { clear = true })
	vim.api.nvim_create_autocmd({ "BufLeave", "TabLeave" }, {
		group = au_group,
		callback = function()
			if not is_visible() then
				stop_chat_poll()
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "BufEnter", "TabEnter" }, {
		group = au_group,
		callback = function()
			if not is_alive() then
				pcall(vim.api.nvim_del_augroup_by_id, au_group)
				return
			end
			if is_visible() and TABS[state.tab].id == "chat" then
				local st = state.chat_data and state.chat_data.state
				if st == "working" or state.chat_grace_polls > 0 then
					load_chat(true)
				end
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			stop_chat_poll()
			pcall(vim.api.nvim_del_augroup_by_id, au_group)
		end,
	})

	-- Bootstrap workspace tree + bot context, then load active tab (and items badge)
	render()
	cli.list_workspaces(function(raw, err)
		if err or not is_alive() then
			return
		end
		state.all_wts = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw)
		state.current_wt = cli.find_current_worktree(state.all_wts, cwd)
		local fam, root = cli.get_family_subtree(state.all_wts, state.current_wt)
		state.family_wts = fam or {}
		state.family_root = root

		cli.resolve_current_bot(cwd, function(info)
			if not is_alive() then
				return
			end
			if info then
				state.bot_name = info.bot_name
				state.session_id = info.session_id
			end
			if not state.bot_name then
				state.items_scope = "all"
			end
			render()
			load_items()
			if TABS[state.tab].id ~= "items" then
				ensure_tab_loaded(state.tab)
			end
		end)
	end)
end

return M
