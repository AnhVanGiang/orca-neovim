local cli = require("orca.cli")
local cache = require("orca.cache")
local chat = require("orca.chat")
local items_mod = require("orca.items")
local mrs_mod = require("orca.mrs")
local bot_mod = require("orca.bot")
local files_mod = require("orca.files")
local tree_mod = require("orca.tree")
local mru_mod = require("orca.mru")
local seen_mod = require("orca.seen")
local sidebar_mod = require("orca.sidebar")
local notify_mod = require("orca.notify")
local usage_mod = require("orca.usage")

local M = {}

local NS = vim.api.nvim_create_namespace("orca_hub")
local TREE_NS = vim.api.nvim_create_namespace("orca_hub_tree")
local CHAT_ANIM_NS = vim.api.nvim_create_namespace("orca_hub_chat_anim")
local CHAT_HL_NS = vim.api.nvim_create_namespace("orca_hub_chat_hl")

-- Module-level live status store updated by real-time push events from Orca worker
-- even before :Orca is opened (also powers require("orca").statusline()).
local live_state = tree_mod.new_live_state()

-- 6 crisp tabs: the left Orca sidebar tree replaces the redundant Worktrees tab.
local TABS = {
	{ id = "items", label = "1 📋 Items" },
	{ id = "mrs", label = "2 🔀 MRs" },
	{ id = "chat", label = "3 💬 Chat" },
	{ id = "agents", label = "4 🤖 Agents" },
	{ id = "bot", label = "5 🧠 Bot" },
	{ id = "files", label = "6 📄 Files" },
}

local TAB_INDEX = {}
for i, t in ipairs(TABS) do
	TAB_INDEX[t.id] = i
end

local STATUS_BADGE = {
	["needs-you"] = { text = " ! NEEDS YOU ", hl = "OrcaNeedsYou" },
	needs_you = { text = " ! NEEDS YOU ", hl = "OrcaNeedsYou" },
	replied = { text = " ◷ replied   ", hl = "OrcaWorking" },
	done = { text = " ✓ done      ", hl = "DiagnosticOk" },
	in_progress = { text = " ● working   ", hl = "OrcaWorking" },
	["in-progress"] = { text = " ● working   ", hl = "OrcaWorking" },
	waiting = { text = " ◷ waiting   ", hl = "OrcaWaiting" },
	planned = { text = " ○ planned   ", hl = "OrcaPlanned" },
}

local function format_tokens(n)
	local num = tonumber(n) or 0
	if num >= 1e9 then
		return string.format("%.1fB", num / 1e9)
	elseif num >= 1e6 then
		return string.format("%.1fM", num / 1e6)
	elseif num >= 1e3 then
		return string.format("%.1fK", num / 1e3)
	end
	return tostring(math.floor(num))
end

local AGENT_DISPLAY = {
	working = { text = "⟳ working", hl = "OrcaWorking", row_hl = nil },
	waiting = { text = "! REPLY  ", hl = "OrcaNeedsYou", row_hl = "OrcaTreeNeedsYouName" },
	blocked = { text = "! REPLY  ", hl = "OrcaNeedsYou", row_hl = "OrcaTreeNeedsYouName" },
	needs_you = { text = "! REPLY  ", hl = "OrcaNeedsYou", row_hl = "OrcaTreeNeedsYouName" },
	done = { text = "✓ done   ", hl = "DiagnosticOk", row_hl = "Comment" },
	idle = { text = "· idle   ", hl = "Comment", row_hl = "Comment" },
}

local function get_hl(name)
	local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
	return ok and type(hl) == "table" and hl or {}
end

local function blend_color(fg, bg, alpha)
	if type(fg) ~= "number" or type(bg) ~= "number" then
		return nil
	end
	local fr, fg_c, fb = math.floor(fg / 65536) % 256, math.floor(fg / 256) % 256, fg % 256
	local br, bg_c, bb = math.floor(bg / 65536) % 256, math.floor(bg / 256) % 256, bg % 256
	local r = math.floor(fr * alpha + br * (1 - alpha) + 0.5)
	local g = math.floor(fg_c * alpha + bg_c * (1 - alpha) + 0.5)
	local b = math.floor(fb * alpha + bb * (1 - alpha) + 0.5)
	return r * 65536 + g * 256 + b
end

local function setup_highlights()
	local normal = get_hl("Normal")
	local cursorline = get_hl("CursorLine")
	local visual = get_hl("Visual")
	local title = get_hl("Title")
	local special = get_hl("Special")
	local dir = get_hl("Directory")
	local comment = get_hl("Comment")
	local err = get_hl("DiagnosticError")
	local info = get_hl("DiagnosticInfo")
	local warn = get_hl("DiagnosticWarn")
	local ok_hl = get_hl("DiagnosticOk")
	local border = get_hl("FloatBorder")

	local base_bg = normal.bg or cursorline.bg
	local pill_bg = cursorline.bg or visual.bg
	local accent_fg = title.fg or dir.fg
	local brand_fg = special.fg or accent_fg

	vim.api.nvim_set_hl(0, "OrcaBrand", {
		fg = brand_fg,
		bg = blend_color(brand_fg, base_bg, 0.16) or pill_bg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTabActive", {
		fg = accent_fg,
		bg = blend_color(accent_fg, base_bg, 0.20) or pill_bg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTabInactive", {
		fg = comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaTabAlert", {
		fg = err.fg,
		bg = blend_color(err.fg, base_bg, 0.20) or pill_bg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaKey", {
		fg = accent_fg,
		bg = pill_bg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaHint", {
		fg = comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaHeader", {
		fg = comment.fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaDivider", {
		fg = blend_color(border.fg or comment.fg, base_bg, 0.45) or comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaNeedsYou", {
		fg = err.fg,
		bg = blend_color(err.fg, base_bg, 0.16) or pill_bg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaWorking", {
		fg = info.fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaWaiting", {
		fg = warn.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaPlanned", {
		fg = comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaCtx", {
		fg = dir.fg or accent_fg,
		bg = blend_color(dir.fg or accent_fg, base_bg, 0.12) or pill_bg,
		bold = true,
	})

	-- Sidebar tree status highlights
	vim.api.nvim_set_hl(0, "OrcaTreeNeedsYou", {
		fg = err.fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeNeedsYouName", {
		fg = err.fg,
		bg = blend_color(err.fg, base_bg, 0.12),
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeWorking", {
		fg = info.fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeWorkingName", {
		fg = info.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeUnread", {
		fg = warn.fg or brand_fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeUnreadName", {
		fg = warn.fg or brand_fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeDone", {
		fg = ok_hl.fg or comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeDoneName", {
		fg = ok_hl.fg or comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeIdleName", {
		fg = comment.fg,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeSelected", {
		fg = accent_fg,
		bg = blend_color(accent_fg, base_bg, 0.22) or pill_bg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeSection", {
		fg = comment.fg,
		bold = true,
	})
	vim.api.nvim_set_hl(0, "OrcaTreeGuide", {
		fg = blend_color(border.fg or comment.fg, base_bg, 0.45) or comment.fg,
	})
end

local hl_augroup = vim.api.nvim_create_augroup("orca_hub_hl", { clear = true })
vim.api.nvim_create_autocmd("ColorScheme", {
	group = hl_augroup,
	callback = setup_highlights,
})

local function pad_display(str, target_w)
	local s = tostring(str or "")
	local w = vim.fn.strdisplaywidth(s)
	if w >= target_w then
		return s
	end
	return s .. string.rep(" ", target_w - w)
end

local function trunc_display(str, max_w)
	local s = tostring(str or "")
	if vim.fn.strdisplaywidth(s) <= max_w then
		return pad_display(s, max_w)
	end
	local chars = vim.fn.strcharpart(s, 0, math.max(1, max_w - 1)) .. "…"
	return pad_display(chars, max_w)
end

--- Middle-truncate long branch/workspace names (`feat/AP-370/find-skills` -> `feat/…find-skills`)
--- so sibling branches sharing a prefix remain distinguishable at 32 columns.
local function fit_tree_name(str, max_w)
	local s = tostring(str or "")
	if max_w <= 0 then
		return ""
	end
	if vim.fn.strdisplaywidth(s) <= max_w then
		return s
	end
	if max_w <= 6 then
		return vim.fn.strcharpart(s, 0, math.max(1, max_w - 1)) .. "…"
	end
	local total_chars = vim.fn.strchars(s)
	local keep_tail = math.floor((max_w - 1) * 0.65)
	local keep_head = math.max(1, (max_w - 1) - keep_tail)
	local head = vim.fn.strcharpart(s, 0, keep_head)
	local tail = vim.fn.strcharpart(s, math.max(0, total_chars - keep_tail), keep_tail)
	return head .. "…" .. tail
end

-- Track active singleton hub instance and session-level sidebar/fold preferences.
local active_hub = nil
local hubs_by_buf = {}

local function hub_in_window(win)
	local hub = hubs_by_buf[vim.api.nvim_win_get_buf(win)]
	if hub and hub.is_alive() and hub.win == win then
		return hub
	end
	for _, candidate in pairs(hubs_by_buf) do
		local reply = candidate.get_chat_input()
		if candidate.is_alive() and reply and reply.win == win then
			return candidate
		end
	end
end
local saved_collapsed = {}
local saved_sidebar_open = nil

function M.get_tabpage()
	if active_hub and active_hub.is_alive() then
		return active_hub.tabpage
	end
	return nil
end

function M.toggle_sidebar()
	if active_hub and active_hub.is_alive() and active_hub.toggle_sidebar then
		active_hub.toggle_sidebar()
		return true
	end
	return false
end

function M.get_live_summary()
	return tree_mod.live_summary(live_state)
end

function M.get_live_state()
	return live_state
end

function M.get_cached_items()
	if active_hub and active_hub.is_alive() and active_hub.get_items_data then
		return active_hub.get_items_data()
	end
	return {}
end

function M.get_worktree(tabpage)
	local focused = hub_in_window(vim.api.nvim_get_current_win())
	if focused and focused.tabpage == tabpage then
		return focused.get_worktree()
	end
	if active_hub and M.get_tabpage() == tabpage then
		return active_hub.get_worktree()
	end
end

function M.get_chat_windows(win)
	local hub = hub_in_window(win)
	if hub then
		local reply = hub.get_chat_input()
		if reply and reply.is_alive() then
			return hub.win, reply
		end
	end
end

function M.duplicate_window(win, buf)
	local tabpage = vim.api.nvim_win_get_tabpage(win)
	local hub = hubs_by_buf[buf]
	if hub and hub.tabpage == tabpage and hub.is_alive() and hub.win ~= win then
		return hub.duplicate(win)
	end
	for _, candidate in pairs(hubs_by_buf) do
		local reply = candidate.get_chat_input()
		if candidate.tabpage == tabpage and candidate.is_alive() and reply and reply.buf == buf and reply.win ~= win then
			return candidate.duplicate(win)
		end
	end
	return false
end

function M.reset_live_state()
	live_state = tree_mod.new_live_state()
	saved_collapsed = {}
	saved_sidebar_open = nil
end

local function prev_agent_state_for(evt)
	if type(evt) ~= "table" or evt.type ~= "agent.status.changed" then
		return nil
	end
	local pane_key = (type(evt.paneKey) == "string" and evt.paneKey ~= "") and evt.paneKey
		or (type(evt.sessionId) == "string" and evt.sessionId ~= "") and evt.sessionId
		or "default"
	for _, ws_id in ipairs({ evt.workspaceId, evt.workspaceListId }) do
		if type(ws_id) == "string" and ws_id ~= "" then
			local panes = live_state.agents[ws_id]
			if type(panes) == "table" and panes[pane_key] then
				return panes[pane_key].state
			end
		end
	end
	return nil
end

--- Receive real-time push events from the Orca desktop plugin worker over msgpack-RPC.
--- State mutation is synchronous; UI rendering & notifications are scheduled safely outside RPC textlock.
function M.on_event(evt)
	local prev_state = prev_agent_state_for(evt)
	local res = tree_mod.apply_event(live_state, evt)

	local function apply_ui()
		if res.changed then
			pcall(vim.cmd.redrawstatus)
		end
		local hub_visible = active_hub ~= nil
			and active_hub.is_alive()
			and active_hub.tabpage ~= nil
			and vim.api.nvim_get_current_tabpage() == active_hub.tabpage
		pcall(notify_mod.on_agent_event, evt, prev_state, { hub_visible = hub_visible })
		pcall(chat.notify_event, evt)
		pcall(sidebar_mod.notify_event, evt)
		if res.usage_changed then
			pcall(usage_mod.refresh_all_bars)
		end
		for _, hub in pairs(hubs_by_buf) do
			if hub.is_alive() then
				pcall(hub.handle_event, evt, res)
			end
		end
	end

	if vim.in_fast_event() then
		vim.schedule(apply_ui)
	else
		apply_ui()
	end
	return "ok"
end

local function esc_statusline(s)
	return (tostring(s or ""):gsub("%%", "%%%%"))
end

local function open_help_float(tab_id)
	local common = {
		"# Orca Hub Keymaps",
		"",
		"## Layout & Navigation",
		"- `S` / `<C-b>` — Hide or show the left Orca sidebar tree",
		"- `<C-h>` / `<C-l>` — Focus left tree / right detail pane",
		"- `<CR>` here · `<C-v>` right · `<C-s>` below · `<C-t>` tab · `p` preview (references and documents)",
		"- `q` returns from Orca details · `<C-^>` returns from a file (alternate buffer)",
		"- `1`..`6` / `<Tab>` / `<S-Tab>` — Switch views (Items, MRs, Chat, Agents, Bot, Files)",
		"- `B` — Fuzzy-switch active bot / program tree (or All Workspaces)",
		"- `/` — Open full fuzzy `Snacks.picker` for current view",
		"- `A` — Toggle scope (current bot/tree <-> all)",
		"- `R` — Refresh workspaces, statuses & current view",
		"- `:OrcaJump` (`<leader>oj`) — Jump straight to the latest needs-you agent or item",
		"- `q` — Close Orca hub",
		"- `g?` — Show this help",
		"",
		"## Left Sidebar Tree",
		"- `j` / `k` — Move cursor (no auto-load; press `<CR>` to load)",
		"- `]n` / `[n` — Jump cursor to next / previous needs-you row",
		"- `<CR>` — Open worktree / bot Chat without changing folds, or toggle a section/repo heading",
		"- `e` — Open worktree in a full 3-pane code tab (`[Orca Sidebar | Dir Tree 50% | Live Chat 50%]`)",
		"- `P` — Pin / unpin hovered workspace in `⭐ FREQUENT` (`<leader>o1`..`5` instant jump)",
		"- `m` — Reply to selected bot / worktree's active agent (multi-line composer)",
		"- `l` / `h` / `za` — Expand / collapse node (or jump to parent / detail pane)",
		"- `W` — Collapse or expand the `WORKSPACES` section",
		"- `zR` / `zM` — Expand all / collapse all bots & repos",
		"- `O` — Focus bot or worktree in Orca GUI",
		"- `d` / `L` — Open `DiffviewOpen` / floating `lazygit` for worktree",
		"",
	}
	local per_tab = {
		items = {
			"## Items View",
			"- `<CR>` — Inspect item detail, questions & attachments (`a` answers, `<CR>`/`o` opens MR or doc here)",
			"- `o` — Quickly open attached MR, markdown doc, or worker report",
			"- `b` — Open attached MR / URL in browser",
			"- `O` — Focus this item's bot chat in Orca GUI",
			"- `n` — Toggle `needs-you` filter",
		},
		mrs = {
			"## MRs View",
			"- `<CR>` — Open the MR/PR summary in this pane",
			"- `d` — Open the unified diff in a split",
			"- `D` — Open `DiffviewOpen origin/<target>...HEAD`",
			"- `L` / `l` — Open floating `lazygit -p <path>`",
			"- `b` — Open MR/PR URL in browser",
			"- `m` — Message tree bot about this MR",
		},
		chat = {
			"## Chat View",
			"- `i` / `m` — Focus inline reply box (`<C-s>` sends, `<CR>` newline, `<C-k>` back to transcript)",
			"- `<CR>` / `gf` — Open file (`file://` URI or `path:line`) or MR link under cursor (`gF` opens in new tab)",
			"- `v` / `V` + `<CR>` (or `r`) — Quote selected response lines straight into the reply box",
			"- `N` — Launch a new agent chat (pick agent, model, effort)",
			"- `O` — Focus this chat session in Orca GUI",
			"- `R` — Refresh latest messages",
			"- `/` — Pick another agent/bot chat",
		},
		agents = {
			"## Agents View",
			"- `<CR>` — Open agent's chat inside Tab 3 (`Chat`) with live streaming",
			"- `O` — Focus this agent/bot in Orca GUI",
		},
		bot = {
			"## Bot View (Soul, Memory, Automations, Tools)",
			"- `<CR>` on file/fact — Open `SOUL.md` / `MEMORY.md` / `memory/*.md` in a split",
			"- `x` on memory fact — Forget fact via `orca bot memory forget`",
			"- `<CR>` on automation — Inspect prompt & recent runs",
			"- `p` on automation — Run automation now",
			"- `t` on automation — Toggle enabled / disabled",
			"- `x` on automation — Remove automation",
			"- `A` — Toggle this bot's automations <-> all automations",
		},
		files = {
			"## Files & Agent Docs View (Markdown, HTML, PDF, CSV, Git Changes, Artifacts)",
			"- `<CR>` — Smart open (`.md`/`.csv`/code in this pane; `.html`/`.pdf`/images/artifacts in browser/viewer)",
			"- `p` — Quick read-only floating preview (`e` edit, `b` browser, `O` Orca GUI)",
			"- `e` — Force open/edit raw file in Neovim tab",
			"- `b` — Open rendered in browser / system viewer",
			"- `O` — Open file inside Orca GUI",
			"- `f` — Toggle Docs only (agent reports; hides `SOUL.md`/`MEMORY.md`) <-> All files",
			"- `A` — Toggle scope (current bot/tree <-> all workspaces)",
		},
	}
	for _, l in ipairs(per_tab[tab_id] or {}) do
		table.insert(common, l)
	end
	cli.open_float({
		lines = common,
		title = "Orca Help",
		footer = "q / <Esc>: close",
		width = 76,
		ft = "markdown",
	})
end

--- Open or reuse the unified tabbed Orca hub (`:Orca [items|mrs|chat|agents|bot|files|docs|tree]`).
--- Supports deep-linking via `opts.workspace_id`, `opts.bot_name`, `opts.node_id`, `opts.session_id`, `opts.chat_label`.
function M.open(opts)
	opts = opts or {}
	local layout = opts.window and "pane" or opts.layout or "tab"
	local requested_tab = opts.tab == "worktrees" and nil or opts.tab
	local initial_tab = TAB_INDEX[requested_tab] or 1
	local sidebar_pref = opts.sidebar
	if sidebar_pref == nil and saved_sidebar_open ~= nil then
		sidebar_pref = saved_sidebar_open
	end
	local sidebar_enabled = layout == "tab" and sidebar_pref ~= false
	local sidebar_width = math.max(24, math.min(52, tonumber(opts.sidebar_width) or 32))
	local poll_interval_ms = math.max(2000, tonumber(opts.poll_interval_ms) or 8000)
	local has_deep_link = opts.workspace_id ~= nil or opts.bot_name ~= nil or opts.node_id ~= nil or opts.session_id ~= nil
	local initial_focus = opts.focus
		or (opts.tab == "worktrees" and "tree")
		or (has_deep_link and "detail")
		or (sidebar_enabled and not requested_tab and "tree" or "detail")
	local cwd = opts.cwd or vim.uv.cwd() or ""

	-- Reuse existing live hub if already open (sticky tab behavior)
	if not opts.window then
		local focused = hub_in_window(vim.api.nvim_get_current_win())
		if focused and focused.layout == "pane" then
			focused.focus(requested_tab and initial_tab or nil, cwd, opts.focus, opts)
			return
		end
		if active_hub and active_hub.is_alive() and active_hub.layout == layout then
			active_hub.focus(requested_tab and initial_tab or nil, cwd, opts.focus, opts)
			return
		end
		if active_hub and active_hub.is_alive() then
			active_hub.close()
		end
	end

	local state = {
		tab = initial_tab,
		layout = layout,
		cwd = cwd,
		sidebar_width = sidebar_width,
		bot_name = nil,
		session_id = nil,
		session_label = nil,
		chat_session_id = nil,
		chat_label = nil,
		chat_sig = "",
		chat_in_flight = false,
		chat_just_entered = true,
		chat_grace_polls = 0,
		chat_timer = nil,
		chat_anim_timer = nil,
		chat_anim_frame = 1,
		chat_working_since = nil,
		bg_timer = nil,
		bg_tick = 0,
		bg_in_flight = false,
		bg_err = nil,
		refresh_debounce = nil,
		tree_move_timer = nil,
		ctx_seq = 0,
		current_wt = nil,
		selected_wt = nil,
		selected_repo = nil,
		selected_repo_wts = nil,
		selected_node_id = nil,
		family_root = nil,
		all_wts = {},
		family_wts = {},
		accounts_data = nil,
		collapsed = saved_collapsed,
		bot_needs = {},
		tree_rows = {},
		tree_row_map = {},
		tree_global_status = nil,
		pending_link = has_deep_link and {
			workspace_id = opts.workspace_id,
			bot_name = opts.bot_name,
			node_id = opts.node_id,
			session_id = opts.session_id,
			chat_label = opts.chat_label,
			tab = requested_tab and initial_tab or nil,
		} or nil,
		items_scope = "bot",
		items_only_needs = false,
		items_data = nil,
		items_err = nil,
		items_loading = true,
		ws_err = nil,
		mrs_scope = "tree",
		mrs_data = nil,
		mrs_warn = nil,
		mrs_loading = false,
		chat_data = nil,
		chat_err = nil,
		chat_loading = false,
		agents_scope = "tree",
		agents_data = nil,
		agents_err = nil,
		agents_loading = false,
		bot_auto_scope = "bot",
		bot_data = nil,
		bot_loading = false,
		files_scope = "tree",
		files_docs_only = opts.files_docs_only == true,
		files_data = nil,
		files_loading = false,
		pinned_context = false,
		row_map = {},
	}
	if opts.snapshot then
		state = vim.tbl_extend("force", state, opts.snapshot)
	end

	tree_mod.init_workspace_fold(state.collapsed, opts.collapse_workspaces)

	setup_highlights()

	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].buflisted = false
	vim.bo[buf].filetype = "orca"
	vim.bo[buf].modifiable = false
	vim.b[buf].barbecue_entries = nil
	local hub_uri = layout == "pane" and ("orca://hub/" .. buf) or "orca://hub"
	pcall(vim.api.nvim_buf_set_name, buf, hub_uri)

	local tree_buf = nil
	local tree_win = nil
	local chat_input_box = nil
	local usage_bar = nil
	if layout == "tab" then
		tree_buf = vim.api.nvim_create_buf(false, true)
		vim.bo[tree_buf].buftype = "nofile"
		vim.bo[tree_buf].bufhidden = "hide"
		vim.bo[tree_buf].swapfile = false
		vim.bo[tree_buf].buflisted = false
		vim.bo[tree_buf].filetype = "orca-tree"
		vim.bo[tree_buf].modifiable = false
		vim.b[tree_buf].barbecue_entries = nil
		pcall(vim.api.nvim_buf_set_name, tree_buf, "orca://tree")
	end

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
			title = " ◆ Orca ",
			title_pos = "center",
			footer = " 1-6 / Tab: switch · /: picker · R: refresh · g?: help · q: close ",
			footer_pos = "center",
		})
	elseif layout == "pane" then
		win = opts.window
		tabpage = vim.api.nvim_win_get_tabpage(win)
		vim.api.nvim_win_set_buf(win, buf)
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
	vim.wo[win].breakindent = true
	vim.wo[win].scrolloff = 0
	vim.wo[win].fillchars = "eob: "
	vim.wo[win].conceallevel = 2
	vim.wo[win].concealcursor = "nc"

	local function stop_timer(t)
		if t then
			pcall(t.stop, t)
			pcall(t.close, t)
		end
	end

	local function is_alive()
		return vim.api.nvim_buf_is_valid(buf)
			and vim.api.nvim_win_is_valid(win)
			and vim.api.nvim_win_get_buf(win) == buf
	end

	local function is_tree_open()
		return tree_buf ~= nil
			and tree_win ~= nil
			and vim.api.nvim_buf_is_valid(tree_buf)
			and vim.api.nvim_win_is_valid(tree_win)
			and vim.api.nvim_win_get_buf(tree_win) == tree_buf
	end

	local function is_visible()
		return is_alive() and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
	end

	local function stop_chat_anim()
		stop_timer(state.chat_anim_timer)
		state.chat_anim_timer = nil
		chat.render_working_extmark(buf, CHAT_ANIM_NS, { working = false })
	end

	local function is_chat_effectively_working()
		local pending_q = chat.has_pending_question(state.chat_data)
		if pending_q then
			return false
		end
		if (state.chat_data and state.chat_data.state == "working") or (state.chat_grace_polls or 0) > 0 then
			return true
		end
		local target_sid = state.chat_session_id or state.session_id
		return target_sid ~= nil and chat.has_queued_messages(target_sid)
	end

	local function refresh_chat_anim()
		if not is_alive() or TABS[state.tab].id ~= "chat" then
			stop_chat_anim()
			return
		end
		if not is_chat_effectively_working() then
			stop_chat_anim()
			return
		end
		chat.render_working_extmark(buf, CHAT_ANIM_NS, {
			working = true,
			frame = state.chat_anim_frame,
			tool = chat.active_running_tool(state.chat_data),
			since_ms = state.chat_working_since,
			indent = "  ",
		})
	end

	local function start_chat_anim()
		if not is_visible() or TABS[state.tab].id ~= "chat" then
			return
		end
		if not state.chat_working_since then
			state.chat_working_since = vim.uv.now()
		end
		refresh_chat_anim()
		if state.chat_anim_timer then
			return
		end
		state.chat_anim_timer = vim.uv.new_timer()
		state.chat_anim_timer:start(120, 120, function()
			vim.schedule(function()
				if not is_visible() or TABS[state.tab].id ~= "chat" then
					stop_chat_anim()
					return
				end
				if not is_chat_effectively_working() then
					stop_chat_anim()
					return
				end
				state.chat_anim_frame = (state.chat_anim_frame % #chat.SPINNER_FRAMES) + 1
				refresh_chat_anim()
			end)
		end)
	end

	local function stop_chat_poll()
		stop_timer(state.chat_timer)
		state.chat_timer = nil
		stop_chat_anim()
	end

	local function stop_bg_poll()
		stop_timer(state.bg_timer)
		state.bg_timer = nil
	end

	local function stop_all_timers()
		stop_chat_poll()
		stop_bg_poll()
		stop_timer(state.refresh_debounce)
		state.refresh_debounce = nil
		stop_timer(state.tree_move_timer)
		state.tree_move_timer = nil
	end

	local function close()
		stop_all_timers()
		hubs_by_buf[buf] = nil
		if active_hub and active_hub.buf == buf then
			active_hub = nil
		end
		if chat_input_box then
			pcall(chat_input_box.close)
			chat_input_box = nil
		end
		if usage_bar then
			pcall(usage_bar.close)
			usage_bar = nil
		end
		if tree_win and vim.api.nvim_win_is_valid(tree_win) and vim.api.nvim_win_get_buf(tree_win) == tree_buf then
			pcall(vim.api.nvim_win_close, tree_win, true)
			tree_win = nil
		end
		if tree_buf and vim.api.nvim_buf_is_valid(tree_buf) then
			pcall(vim.api.nvim_buf_delete, tree_buf, { force = true })
		end
		if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
			if layout == "tab" and #vim.api.nvim_list_tabpages() == 1 then
				vim.cmd.enew()
				if vim.api.nvim_buf_is_valid(buf) then
					pcall(vim.api.nvim_buf_delete, buf, { force = true })
				end
			else
				pcall(vim.api.nvim_win_close, win, true)
			end
		end
	end

	local function leave_for_action()
		if layout == "float" then
			close()
		end
	end

	local function open_beside()
		local split = require("orca.split").adjacent(win)
		leave_for_action()
		return split
	end

	local function configure_tree_win(w)
		vim.wo[w].cursorline = true
		vim.wo[w].number = false
		vim.wo[w].relativenumber = false
		vim.wo[w].signcolumn = "no"
		vim.wo[w].foldcolumn = "0"
		vim.wo[w].wrap = false
		vim.wo[w].winfixwidth = true
		-- Prevent files opened while tree is focused from replacing orca://tree inside the sidebar
		pcall(function()
			vim.wo[w].winfixbuf = true
		end)
		pcall(function()
			vim.wo[w].statuscolumn = ""
		end)
	end

	local render_tree
	local render

	local function open_sidebar(focus_tree)
		if layout ~= "tab" or not is_alive() or not tree_buf or not vim.api.nvim_buf_is_valid(tree_buf) then
			return false
		end
		if is_tree_open() then
			if focus_tree then
				vim.api.nvim_set_current_win(tree_win)
			end
			return true
		end
		local ok, created = pcall(vim.api.nvim_open_win, tree_buf, focus_tree == true, {
			split = "left",
			win = win,
			width = state.sidebar_width,
		})
		if not ok or not created then
			return false
		end
		tree_win = created
		configure_tree_win(tree_win)
		if render_tree then
			render_tree()
		end
		if render then
			render()
		end
		return true
	end

	local function close_sidebar()
		if not is_tree_open() then
			return
		end
		if vim.api.nvim_get_current_win() == tree_win and vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_set_current_win(win)
		end
		pcall(vim.api.nvim_win_close, tree_win, true)
		tree_win = nil
		if render then
			render()
		end
	end

	local function toggle_sidebar()
		if layout ~= "tab" then
			return
		end
		if is_tree_open() then
			saved_sidebar_open = false
			close_sidebar()
		else
			saved_sidebar_open = true
			open_sidebar(true)
		end
	end

	if sidebar_enabled then
		open_sidebar(initial_focus == "tree")
	end

	local usage_bar_enabled = layout == "tab" and opts.usage_bar ~= false
	if usage_bar_enabled then
		usage_bar = usage_mod.open_bar({
			on_close = close,
			on_refresh = function(data)
				if is_alive() and type(data) == "table" then
					state.accounts_data = data
					if TABS[state.tab].id == "agents" then
						render()
					end
				end
			end,
		})
	end

	local function current_row_entry()
		if not is_alive() then
			return nil
		end
		local line = vim.api.nvim_win_get_cursor(win)[1]
		return state.row_map[line]
	end

	local function current_tree_row()
		if not is_tree_open() then
			return nil
		end
		local line = vim.api.nvim_win_get_cursor(tree_win)[1]
		return state.tree_row_map[line]
	end

	local function scoped_wts(scope)
		if state.selected_repo and type(state.selected_repo_wts) == "table" and scope == "tree" then
			return state.selected_repo_wts
		end
		if scope == "tree" and #state.family_wts > 1 then
			return state.family_wts
		end
		if scope == "tree" and state.selected_wt then
			return { state.selected_wt }
		end
		return state.all_wts
	end

	local function active_context_label()
		if state.selected_wt then
			return state.selected_wt.displayName or cli.short_branch(state.selected_wt.branch) or cli.repo_label(state.selected_wt)
		end
		if state.selected_repo then
			return state.selected_repo
		end
		if state.bot_name then
			return state.bot_name
		end
		if state.family_root then
			return state.family_root.displayName or cli.repo_label(state.family_root)
		end
		return "All"
	end

	local function tab_badge(id, is_active)
		if id == "items" and state.items_data then
			local needs = 0
			for _, it in ipairs(state.items_data) do
				local eff = items_mod.effective_status(it)
				if eff == "needs-you" or eff == "needs_you" then
					needs = needs + 1
				end
			end
			if needs > 0 then
				return string.format("(%d!)", needs)
			end
			return is_active and string.format("(%d)", #state.items_data) or ""
		end
		if not is_active then
			return ""
		end
		if id == "mrs" and state.mrs_data then
			return string.format("(%d)", #state.mrs_data)
		elseif id == "chat" and state.chat_data and state.chat_data.state then
			return "[" .. state.chat_data.state .. "]"
		elseif id == "agents" and state.agents_data then
			return string.format("(%d)", #state.agents_data)
		elseif id == "bot" and state.bot_data then
			return string.format("(%d)", #state.bot_data.automations)
		elseif id == "files" and state.files_data then
			local n = 0
			for _, f in ipairs(state.files_data) do
				if not state.files_docs_only or f.is_doc then
					n = n + 1
				end
			end
			return state.files_docs_only and string.format("(%d docs)", n) or string.format("(%d)", n)
		end
		return ""
	end

	local function tab_hints(id)
		if id == "items" then
			return {
				{ "<CR>", "detail" },
				{ "O", "GUI" },
				{ "n", state.items_only_needs and "show all" or "needs-you" },
				{ "S", "tree" },
				{ "A", state.items_scope == "all" and "this bot" or "all bots" },
				{ "/", "picker" },
				{ "R", "refresh" },
				{ "g?", "help" },
			}
		elseif id == "mrs" then
			return {
				{ "<CR>", "summary" }, { "d", "diff" },
				{ "L", "lazygit" },
				{ "b", "browser" },
				{ "m", "ask bot" },
				{ "S", "tree" },
				{ "A", state.mrs_scope == "tree" and "all" or "tree" },
				{ "R", "refresh" },
				{ "g?", "help" },
			}
		elseif id == "chat" then
			return {
				{ "<CR>/o", "open file" },
				{ "m", "reply" },
				{ "S", "tree" },
				{ "R", "refresh" },
				{ "/", "switch chat" },
				{ "g?", "help" },
			}
		elseif id == "agents" then
			return {
				{ "<CR>", "open chat" },
				{ "O", "Orca GUI" },
				{ "S", "tree" },
				{ "A", state.agents_scope == "tree" and "all" or "tree" },
				{ "/", "picker" },
				{ "R", "refresh" },
				{ "g?", "help" },
			}
		elseif id == "bot" then
			return {
				{ "<CR>", "open" },
				{ "S", "tree" },
				{ "p", "run" },
				{ "t", "toggle" },
				{ "x", "forget/rm" },
				{ "A", state.bot_auto_scope == "all" and "this bot" or "all" },
				{ "R", "refresh" },
				{ "g?", "help" },
			}
		elseif id == "files" then
			return {
				{ "<CR>", "open" },
				{ "p", "preview" },
				{ "e", "edit" },
				{ "b", "browser" },
				{ "O", "GUI" },
				{ "f", state.files_docs_only and "all files" or "docs only" },
				{ "S", "tree" },
				{ "/", "picker" },
			}
		end
		return { { "g?", "help" } }
	end

	local function short_hints(id)
		local parts = {}
		for _, pair in ipairs(tab_hints(id)) do
			table.insert(parts, pair[1] .. " " .. pair[2])
		end
		return table.concat(parts, " · ")
	end

	local function update_tree_winbar()
		if not is_tree_open() then
			return
		end
		local gs = state.tree_global_status
		local status_pill = ""
		if state.bg_err then
			status_pill = " %#DiagnosticWarn#stale%#WinBar#"
		elseif gs and (gs.needs or 0) > 0 then
			status_pill = string.format(" %%#OrcaTreeNeedsYou#!%d%%#WinBar#", gs.needs)
		elseif gs and (gs.working or 0) > 0 then
			status_pill = string.format(" %%#OrcaTreeWorking#● %d%%#WinBar#", gs.working)
		else
			local age = tree_mod.push_age_sec(live_state)
			if age ~= nil and age < 120 then
				status_pill = " %#OrcaTreeDone#●%#WinBar#"
			end
		end
		vim.wo[tree_win].winbar = "%#OrcaBrand# 🐋 Orca %#WinBar#" .. status_pill .. "%=%#Comment# S:hide "
	end

	local function update_sticky_winbar()
		if not is_alive() then
			return
		end
		local active_id = TABS[state.tab].id
		local ctx = active_id == "chat" and (state.chat_label or state.session_label) or active_context_label()
		vim.wo[win].winbar = require("orca.header").hub(win, TABS, state.tab, tab_badge, ctx, not is_tree_open())

		if layout == "float" then
			vim.api.nvim_win_set_config(win, {
				title = string.format(" ◆ Orca · %s ", ctx),
				title_pos = "center",
				footer = " " .. short_hints(active_id) .. " · q: close ",
				footer_pos = "center",
			})
		end
		if chat_input_box and chat_input_box.is_alive() then
			local target_label = state.chat_label or state.session_label or state.bot_name or ctx
			local pending_q = chat.has_pending_question(state.chat_data)
			chat_input_box.set_label(target_label, pending_q and "Prompt pending in Orca" or false)
		end
		update_tree_winbar()
	end

	render_tree = function()
		if not tree_buf or not vim.api.nvim_buf_is_valid(tree_buf) then
			return
		end
		local cur_id = state.current_wt and cli.wt_id(state.current_wt) or nil
		local freq_wts = mru_mod.top_workspaces(state.all_wts, 5)
		local local_pins = {}
		for _, fwt in ipairs(freq_wts) do
			local fid = cli.wt_id(fwt)
			if mru_mod.is_pinned(fid) then
				local_pins[fid] = true
			end
		end
		local rows, global_status = tree_mod.build_rows(state.all_wts, {
			collapsed = state.collapsed,
			bot_needs = state.bot_needs,
			live_agents = live_state.agents,
			live_ws_statuses = live_state.workspace_statuses,
			frequent_wts = freq_wts,
			local_pins = local_pins,
			current_wt_id = cur_id,
			active_gui_ws_id = live_state.active_gui_ws_id,
		})
		state.tree_rows = rows
		state.tree_global_status = global_status

		local hovered_id = nil
		if is_tree_open() then
			local cur_line = vim.api.nvim_win_get_cursor(tree_win)[1]
			local prev_row = state.tree_row_map[cur_line]
			if prev_row then
				hovered_id = prev_row.id
			end
		end

		local win_w = is_tree_open() and math.max(20, vim.api.nvim_win_get_width(tree_win)) or state.sidebar_width
		local lines = {}
		local hls = {}
		state.tree_row_map = {}

		local function push_line(text, segs, row)
			local safe = tostring(text or ""):gsub("[\r\n]+", " ")
			table.insert(lines, safe)
			local lnum = #lines
			if row then
				state.tree_row_map[lnum] = row
			end
			if segs then
				for _, seg in ipairs(segs) do
					table.insert(hls, { row = lnum - 1, col = seg[1], end_col = seg[2], hl = seg[3] })
				end
			end
		end

		if state.ws_err then
			push_line(" Error loading tree:", { { 0, -1, "DiagnosticError" } })
			push_line(" " .. fit_tree_name(state.ws_err, win_w - 2), { { 0, -1, "Comment" } })
		elseif #state.all_wts == 0 then
			push_line(" Loading Orca tree...", { { 0, -1, "Comment" } })
		else
			for _, row in ipairs(rows) do
				if row.kind == "section" then
					if #lines > 0 then
						push_line("")
					end
					local chev = row.collapsed and "▸ " or "▾ "
					local text = " " .. chev .. row.label
					local segs = { { 0, #text, "OrcaTreeSection" } }
					local st = row.status
					-- Show rolled-up alert/working badge on collapsed sections so alerts never vanish
					if row.collapsed and st then
						local sbadge, shl = "", nil
						if (st.needs or 0) > 0 then
							sbadge = string.format("[%d!]", st.needs)
							shl = "OrcaTreeNeedsYou"
						elseif (st.working or 0) > 0 then
							sbadge = string.format("● %d", st.working)
							shl = "OrcaTreeWorking"
						end
						if sbadge ~= "" then
							local gap = math.max(1, win_w - vim.fn.strdisplaywidth(text) - vim.fn.strdisplaywidth(sbadge) - 1)
							text = text .. string.rep(" ", gap)
							local bs = #text
							text = text .. sbadge
							table.insert(segs, { bs, #text, shl })
						end
					end
					push_line(text, segs, row)
				else
					local is_selected = state.selected_node_id ~= nil and row.id == state.selected_node_id
					local st = row.status or { state = "idle", needs = 0, working = 0, unread = false }
					local style = tree_mod.status_style(st)

					local lead = " "
					local segs = {}
					local prefix_str = ""
					local chev_str = ""

					if row.kind == "all" then
						prefix_str = "★ "
						table.insert(segs, { #lead, #lead + #prefix_str, "Special" })
					else
						if row.prefix ~= "" then
							prefix_str = row.prefix
							table.insert(segs, { #lead, #lead + #prefix_str, "OrcaTreeGuide" })
						end
						-- Render fold chevron on EVERY collapsible node (including nested worktrees!)
						if row.has_children then
							chev_str = row.collapsed and "▸ " or "▾ "
							local cs = #lead + #prefix_str
							table.insert(segs, { cs, cs + #chev_str, "Comment" })
						elseif row.prefix == " " then
							chev_str = "  "
						end
					end

					local glyph_str = ""
					local glyph_s = #lead + #prefix_str + #chev_str
					if row.kind ~= "all" then
						glyph_str = style.glyph .. " "
						table.insert(segs, { glyph_s, glyph_s + #glyph_str, style.hl })
					end

					-- Right-side status pill so waiting-for-reply, unread, and running agents stand out immediately
					local badge = ""
					local badge_hl = nil
					local is_agg = row.kind == "all" or row.kind == "bot" or row.kind == "repo"
					if (st.needs or 0) > 1 or ((st.needs or 0) > 0 and is_agg) then
						badge = string.format("[%d!]", st.needs)
						badge_hl = "OrcaTreeNeedsYou"
					elseif st.state == "needs_you" then
						badge = "!reply"
						badge_hl = "OrcaTreeNeedsYou"
					elseif (st.working or 0) > 1 then
						badge = string.format("⟳ %d", st.working)
						badge_hl = "OrcaTreeWorking"
					elseif st.state == "working" and not is_agg then
						badge = "run"
						badge_hl = "OrcaTreeWorking"
					elseif st.state == "unread" or (st.unread and st.state ~= "unread") then
						badge = "new"
						badge_hl = "OrcaTreeUnread"
					elseif row.is_gui_active then
						badge = "◈"
						badge_hl = "Special"
					end

					local left_base = lead .. prefix_str .. chev_str .. glyph_str
					local badge_w = badge ~= "" and (vim.fn.strdisplaywidth(badge) + 1) or 0
					local avail_w = math.max(6, win_w - vim.fn.strdisplaywidth(left_base) - badge_w - 1)
					local name_str = fit_tree_name(row.label, avail_w)
					local name_s = #left_base
					local name_e = name_s + #name_str

					local name_hl = nil
					if is_selected then
						name_hl = "OrcaTreeSelected"
					elseif st.state == "needs_you" then
						name_hl = "OrcaTreeNeedsYouName"
					elseif st.state == "unread" then
						name_hl = "OrcaTreeUnreadName"
					elseif st.state == "working" then
						name_hl = "OrcaTreeWorkingName"
					elseif row.is_current then
						name_hl = "DiagnosticOk"
					elseif st.state == "done" then
						name_hl = "OrcaTreeDoneName"
					elseif row.kind == "bot" then
						name_hl = "Special"
					elseif row.kind == "repo" then
						name_hl = "Directory"
					elseif st.state == "idle" then
						name_hl = "OrcaTreeIdleName"
					end
					if name_hl then
						table.insert(segs, { name_s, name_e, name_hl })
					end

					local line = left_base .. name_str
					if badge ~= "" then
						local gap = math.max(1, win_w - vim.fn.strdisplaywidth(line) - vim.fn.strdisplaywidth(badge) - 1)
						line = line .. string.rep(" ", gap)
						local bs = #line
						line = line .. badge
						table.insert(segs, { bs, #line, badge_hl })
					end

					push_line(line, segs, row)
				end
			end
		end

		vim.bo[tree_buf].modifiable = true
		vim.api.nvim_buf_set_lines(tree_buf, 0, -1, false, lines)
		vim.bo[tree_buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(tree_buf, TREE_NS, 0, -1)
		for _, h in ipairs(hls) do
			local line_text = lines[h.row + 1] or ""
			local end_col = (h.end_col == nil or h.end_col < 0) and #line_text or math.min(#line_text, h.end_col)
			if end_col > h.col then
				pcall(vim.api.nvim_buf_set_extmark, tree_buf, TREE_NS, h.row, h.col, {
					end_row = h.row,
					end_col = end_col,
					hl_group = h.hl,
				})
			end
		end

		if is_tree_open() and #lines > 0 then
			local target_id = hovered_id or state.selected_node_id
			local target_line = nil
			if target_id then
				for lnum, r in pairs(state.tree_row_map) do
					if r.id == target_id then
						target_line = lnum
						break
					end
				end
			end
			if target_line then
				pcall(vim.api.nvim_win_set_cursor, tree_win, { target_line, 0 })
			else
				local cur_line = vim.api.nvim_win_get_cursor(tree_win)[1]
				if cur_line > #lines then
					pcall(vim.api.nvim_win_set_cursor, tree_win, { #lines, 0 })
				end
			end
		end
		update_tree_winbar()
	end

	render = function()
		if not is_alive() then
			return
		end
		update_sticky_winbar()

		local lines = {}
		local hls = {}
		state.row_map = {}

		local function add_line(text, segments, entry)
			local safe = tostring(text or ""):gsub("[\r\n]+", " ")
			table.insert(lines, safe)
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

		local win_w = math.max(1, vim.api.nvim_win_get_width(win) - 4)
		local active_id = TABS[state.tab].id
		local context_name = active_context_label()

		-- Top keycap hint ribbon
		local ribbon = "  "
		local ribbon_segs = {}
		for _, pair in ipairs(tab_hints(active_id)) do
			if vim.fn.strdisplaywidth(ribbon .. " " .. pair[1] .. "  " .. pair[2]) > win_w then break end
			local key_chunk = " " .. pair[1] .. " "
			local ks = #ribbon
			ribbon = ribbon .. key_chunk
			table.insert(ribbon_segs, { ks, #ribbon, "OrcaKey" })
			local lbl_chunk = " " .. pair[2] .. "   "
			local ls = #ribbon
			ribbon = ribbon .. lbl_chunk
			table.insert(ribbon_segs, { ls, #ribbon, "OrcaHint" })
		end
		add_line(ribbon, ribbon_segs)
		add_line("")

		local first_data_row = 5

		if active_id == "items" then
			local scope_lbl = state.items_scope == "all" and "All Bots" or (state.bot_name or "All Bots")
			add_line(
				"  "
					.. pad_display("STATUS", 15)
					.. pad_display("ID", 8)
					.. "TITLE  ("
					.. scope_lbl
					.. (state.items_only_needs and " · needs-you" or "")
					.. ")",
				{ { 0, -1, "OrcaHeader" } }
			)
			add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
			if state.items_err then
				add_line("  Error loading items: " .. state.items_err, { { 0, -1, "DiagnosticError" } })
			elseif state.items_loading then
				add_line("  Loading bot items...", { { 0, -1, "Comment" } })
			else
				local list = state.items_data or {}
				local shown = 0
				for _, it in ipairs(list) do
					local eff_status = items_mod.effective_status(it)
					local is_ny = eff_status == "needs-you" or eff_status == "needs_you"
					if not state.items_only_needs or is_ny then
						shown = shown + 1
						local badge = STATUS_BADGE[eff_status]
							or { text = pad_display(" " .. (eff_status or "") .. " ", 13), hl = "Comment" }
						local badge_txt = pad_display(badge.text, 13)
						local bname = it._botName or (it.owner and it.owner.name) or ""
						local id_col = pad_display("  #" .. tostring(it.number or 0), 10)
						local prefix = "  " .. badge_txt .. id_col
						local bot_tag = state.items_scope == "all" and ("[" .. bname .. "] ") or ""
						local text = prefix .. bot_tag .. (it.title or "")
						local segs = {
							{ 2, 2 + #badge_txt, badge.hl },
							{ 2 + #badge_txt, #prefix, "Comment" },
						}
						if bot_tag ~= "" then
							table.insert(segs, { #prefix, #prefix + #bot_tag, "Special" })
						end
						local atts = items_mod.extract_attachments(it)
						local mr_refs, doc_count, report_count = {}, 0, 0
						for _, a in ipairs(atts) do
							if a.kind == "mr" then
								table.insert(mr_refs, a.ref or "MR")
							elseif a.kind == "file" then
								doc_count = doc_count + 1
							elseif a.kind == "report" then
								report_count = report_count + 1
							end
						end
						if #mr_refs > 0 then
							local pill = "  🔀 " .. (#mr_refs <= 2 and table.concat(mr_refs, ",") or tostring(#mr_refs))
							local ps = #text
							text = text .. pill
							table.insert(segs, { ps, #text, "DiagnosticInfo" })
						end
						if doc_count > 0 then
							local pill = "  📝 " .. tostring(doc_count)
							local ps = #text
							text = text .. pill
							table.insert(segs, { ps, #text, "Special" })
						end
						if report_count > 0 then
							local pill = "  📋 " .. tostring(report_count)
							local ps = #text
							text = text .. pill
							table.insert(segs, { ps, #text, "Comment" })
						end
						add_line(text, segs, { kind = "item", item = it, bot_name = bname, attachments = atts })
					end
				end
				if shown == 0 then
					add_line(
						state.items_only_needs and "  No items currently need you. (press n to show all open)"
							or "  No open items found.",
						{ { 0, -1, "Comment" } }
					)
				end
			end
		elseif active_id == "mrs" then
			local scope_lbl = (state.mrs_scope == "tree" and (state.selected_repo or #state.family_wts > 1 or state.selected_wt))
					and ("Scope: " .. context_name)
				or "All Worktrees"
			add_line(
				"  " .. pad_display("MR/PR", 9) .. pad_display("REPO", 24) .. "TITLE  (" .. scope_lbl .. ")",
				{ { 0, -1, "OrcaHeader" } }
			)
			add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
			if state.mrs_loading or state.mrs_data == nil then
				add_line("  Fetching open MRs/PRs via glab/gh...", { { 0, -1, "Comment" } })
			elseif #state.mrs_data == 0 then
				local msg = state.mrs_warn and ("  No open MRs/PRs found (" .. state.mrs_warn .. ")")
					or "  No open MRs/PRs found in this scope."
				add_line(msg, { { 0, -1, state.mrs_warn and "DiagnosticWarn" or "Comment" } })
			else
				for _, mr in ipairs(state.mrs_data) do
					local repo = cli.repo_label(mr.wt)
					local ref = "  " .. pad_display(mr.ref_label, 9)
					local repo_col = trunc_display(repo, 23) .. " "
					local draft = mr.draft and "[Draft] " or ""
					local text = ref .. repo_col .. draft .. mr.title
					local segs = {
						{ 2, #ref, "DiagnosticInfo" },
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
			local target_label = state.chat_label or state.session_label or state.bot_name or context_name
			local pending_q = chat.has_pending_question(state.chat_data)
			local st = state.chat_data and state.chat_data.state or ""
			local meta = chat.format_session_meta(state.chat_data, nil, target_sid)
			local meta_str = meta ~= "" and (" (" .. meta .. ")") or ""
			local st_str = pending_q and "? prompt pending in Orca (press O)"
				or (st == "working" and "working ⟳ (live)" or (st ~= "" and st or "idle"))
			local hdr_hl = pending_q and "DiagnosticWarn"
				or (st == "working" and "DiagnosticInfo" or "OrcaHeader")
			add_line(string.format("  💬 CHAT · %s%s [%s]", target_label, meta_str, st_str), { { 0, -1, hdr_hl } })
			add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
			if state.chat_err then
				add_line("  Error reading chat: " .. state.chat_err, { { 0, -1, "DiagnosticError" } })
			elseif not target_sid then
				add_line("  No chat selected. Pick a bot/worktree on the left, press 4 (Agents) + <CR>, or /.", { { 0, -1, "Comment" } })
			elseif state.chat_loading and not state.chat_data then
				add_line("  Loading chat for " .. target_label .. "...", { { 0, -1, "Comment" } })
			else
				local md = chat.format_chat_entries(state.chat_data, { session_id = target_sid })
				for _, l in ipairs(md) do
					add_line("  " .. l)
				end
			end
		elseif active_id == "agents" then
			local scope_lbl = (state.agents_scope == "tree" and (state.selected_repo or #state.family_wts > 1 or state.selected_wt))
					and ("Scope: " .. context_name)
				or "All Agents"
			add_line(
				"  "
					.. pad_display("STATE", 11)
					.. pad_display("AGENT", 11)
					.. pad_display("WORKSPACE", 28)
					.. "TITLE  ("
					.. scope_lbl
					.. ")",
				{ { 0, -1, "OrcaHeader" } }
			)
			add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
			if state.agents_err then
				add_line("  Error loading agents: " .. state.agents_err, { { 0, -1, "DiagnosticError" } })
			elseif state.agents_loading or state.agents_data == nil then
				add_line("  Loading active Orca agents...", { { 0, -1, "Comment" } })
			elseif #state.agents_data == 0 then
				add_line("  No active agents found in this scope.", { { 0, -1, "Comment" } })
			else
				for _, ag in ipairs(state.agents_data) do
					local raw_st = ag.state or ""
					local live_for_ws = ag.worktreeId and live_state.agents[ag.worktreeId] or nil
					if live_for_ws then
						local live_entry = (ag.paneKey and live_for_ws[ag.paneKey])
							or (ag.orcaSessionId and live_for_ws[ag.orcaSessionId])
						if live_entry and live_entry.state then
							raw_st = live_entry.state
						end
					end
					local disp = AGENT_DISPLAY[raw_st] or { text = raw_st, hl = "Comment" }
					local st = "  " .. pad_display(disp.text, 11)
					local kind = trunc_display(ag.agent or "agent", 10) .. " "
					local ws_raw = (ag.repo or "Bots") .. "/" .. (ag.workspace or "")
					local ws = trunc_display(ws_raw, 27) .. " "
					local title = (type(ag.title) == "string" and ag.title ~= "") and ag.title or (ag.kind or "")
					local text = st .. kind .. ws .. title
					local segs = {
						{ 2, #st, disp.hl },
						{ #st, #st + #kind, disp.row_hl == "OrcaTreeNeedsYouName" and "OrcaTreeNeedsYouName" or "Function" },
						{ #st + #kind, #st + #kind + #ws, disp.row_hl or "Directory" },
					}
					if disp.row_hl then
						table.insert(segs, { #st + #kind + #ws, #text, disp.row_hl })
					end
					add_line(text, segs, { kind = "agent", ag = ag, title = title })
				end
			end

			-- Agent rate limits, managed accounts & recent session token usage
			local parsed_usage = usage_mod.parse_accounts_result(state.accounts_data or usage_mod.get_cached_raw())
			local usage_rows = type(live_state.usage) == "table" and live_state.usage or {}

			if #parsed_usage.providers > 0 or #parsed_usage.accounts > 0 or #usage_rows > 0 then
				add_line("")
				add_line("  📊 AGENT RATE LIMITS & USAGE  (press U for full breakdown)", { { 0, -1, "OrcaHeader" } })
				add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
				for _, p in ipairs(parsed_usage.providers) do
					local plan_tag = p.plan and (" [" .. p.plan .. "]") or ""
					local ag_col = pad_display(p.icon .. " " .. p.label .. plan_tag, 20)
					if #p.windows == 0 then
						local line = "  " .. ag_col .. (p.error or p.status or "n/a")
						add_line(line, {
							{ 2, 2 + #ag_col, "Function" },
							{ 2 + #ag_col, #line, "Comment" },
						})
					else
						for w_idx, w in ipairs(p.windows) do
							local prefix = w_idx == 1 and ("  " .. ag_col) or ("  " .. string.rep(" ", 20))
							local meter = usage_mod.render_meter(w.used, 10)
							local w_lbl = string.format("%-4s ", w.label)
							local pct_str = string.format(" %3d%%", w.used)
							local rst = w.reset and ("  (resets " .. w.reset .. ")") or ""
							local line = prefix .. w_lbl .. meter .. pct_str .. rst
							local hl = usage_mod.percent_hl(w.used)
							local segs = {}
							if w_idx == 1 then
								table.insert(segs, { 2, #prefix, "Function" })
							end
							table.insert(segs, { #prefix, #prefix + #w_lbl, "Comment" })
							table.insert(segs, { #prefix + #w_lbl, #prefix + #w_lbl + #meter + #pct_str, hl })
							if rst ~= "" then
								table.insert(segs, { #line - #rst, #line, "Comment" })
							end
							add_line(line, segs)
						end
					end
				end
				for _, u in ipairs(usage_rows) do
					local icon = chat.agent_icon(u.agent)
					local ag_col = pad_display(icon .. " " .. u.agent, 20)
					local tok_col = pad_display(format_tokens(u.totalTokens) .. " tokens", 16)
					local sess_col = string.format("%d sessions · %d msgs", u.sessionCount, u.messageCount)
					local run_tag = u.runningCount > 0 and string.format(" · %d running", u.runningCount) or ""
					local line = "  " .. ag_col .. tok_col .. sess_col .. run_tag
					add_line(line, {
						{ 2, 2 + #ag_col, "Function" },
						{ 2 + #ag_col, 2 + #ag_col + #tok_col, "DiagnosticInfo" },
						{ 2 + #ag_col + #tok_col, #line, "Comment" },
					})
				end
				for _, a in ipairs(parsed_usage.accounts) do
					local prov_col = pad_display(a.icon .. " " .. a.label, 20)
					local count_tag = a.count > 1 and string.format(" (%d accounts)", a.count) or ""
					local line = "  " .. prov_col .. "account: " .. a.active .. count_tag
					add_line(line, {
						{ 2, 2 + #prov_col, "Special" },
						{ 2 + #prov_col, #line, "Comment" },
					})
				end
			end
		elseif active_id == "bot" then
			local bname = state.bot_name or "All Bots (select a bot on the left or press B)"
			add_line(
				string.format(
					"  BOT · %s  (automations: %s)",
					bname,
					state.bot_auto_scope == "all" and "all" or "this bot"
				),
				{ { 0, -1, "OrcaHeader" } }
			)
			add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
			if state.bot_loading or state.bot_data == nil then
				add_line("  Loading Soul, Memory, Automations & Tools...", { { 0, -1, "Comment" } })
			else
				local bd = state.bot_data

				add_line("  FILES  (<CR> edit in split)", { { 0, -1, "Title" } })
				if #bd.files == 0 then
					add_line("    (no bot folder files in this workspace)", { { 0, -1, "Comment" } })
				else
					for _, f in ipairs(bd.files) do
						add_line("    " .. f.label, { { 4, 4 + #f.label, "Directory" } }, { kind = "bot_file", file = f })
					end
				end

				add_line("")
				add_line(
					string.format("  MEMORY FACTS (%d)  (<CR> edit · x forget)", #bd.facts),
					{ { 0, -1, "Title" } }
				)
				if #bd.facts == 0 then
					add_line("    (no facts in MEMORY.md)", { { 0, -1, "Comment" } })
				else
					for _, fact in ipairs(bd.facts) do
						local line = "    - " .. fact.text
						add_line(line, { { 4, 6, "Comment" } }, { kind = "bot_fact", fact = fact })
					end
				end

				add_line("")
				add_line(
					string.format(
						"  AUTOMATIONS (%d)  (<CR> details/runs · p run · t toggle · x remove · A all)",
						#bd.automations
					),
					{ { 0, -1, "Title" } }
				)
				if #bd.automations == 0 then
					add_line("    (none)", { { 0, -1, "Comment" } })
				else
					for _, auto in ipairs(bd.automations) do
						local enabled = auto.enabled ~= false
						local badge = enabled and "● on  " or "○ off "
						local sched = bot_mod.format_schedule(auto)
						local prefix = "    " .. badge .. " "
						local sched_tag = "  [" .. sched .. "]"
						local text = prefix .. (auto.name or auto.id) .. sched_tag
						add_line(text, {
							{ 4, 4 + #badge, enabled and "DiagnosticOk" or "Comment" },
							{ #text - #sched_tag, #text, "DiagnosticInfo" },
						}, { kind = "automation", auto = auto })
					end
				end

				add_line("")
				add_line("  TOOLS & MCP SERVERS", { { 0, -1, "Title" } })
				local tools = bd.tools
				if not tools then
					add_line("    (no bot tools loaded)", { { 0, -1, "Comment" } })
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
						"    Own:       " .. (#own > 0 and table.concat(own, ", ") or "(none)"),
						{ { 4, 15, "Comment" } }
					)
					add_line(
						"    Inherited: " .. (#inh > 0 and table.concat(inh, ", ") or "(none)"),
						{ { 4, 15, "Comment" } }
					)
				end
			end
		elseif active_id == "files" then
			local scope_lbl = (state.files_scope == "tree" and (state.selected_repo or #state.family_wts > 1 or state.selected_wt or state.family_root))
					and ("Scope: " .. context_name)
				or "All Workspaces"
			local mode_lbl = state.files_docs_only and " · docs only" or ""
			add_line(
				"  "
					.. pad_display("TYPE", 7)
					.. pad_display("AGE", 6)
					.. pad_display("WORKSPACE", 22)
					.. "FILE  ("
					.. scope_lbl
					.. mode_lbl
					.. ")",
				{ { 0, -1, "OrcaHeader" } }
			)
			add_line("  " .. string.rep("─", win_w), { { 0, -1, "OrcaDivider" } })
			if state.files_loading or state.files_data == nil then
				add_line("  Scanning agent docs, workspace files & artifacts...", { { 0, -1, "Comment" } })
			else
				local shown = 0
				for _, f in ipairs(state.files_data) do
					local show = (not state.files_docs_only) or (f.is_doc and not f.is_bot_system)
					if show then
						shown = shown + 1
						local badge_txt = pad_display(f.badge or "FILE", 7)
						local age_txt = pad_display(files_mod.format_age(f.mtime), 6)
						local ws_txt = trunc_display(f.repo or "", 21) .. " "
						local prefix = "  " .. badge_txt .. age_txt .. ws_txt
						local extra = ""
						if f.is_new then
							extra = extra .. "  new"
						end
						if (f.add or 0) > 0 then
							extra = extra .. "  +" .. f.add
						end
						if (f.del or 0) > 0 then
							extra = extra .. " -" .. f.del
						end
						if f.open_mode == "external" then
							extra = extra .. "  ↗"
						end
						local text = prefix .. (f.path or "") .. extra
						local segs = {
							{ 2, 2 + #badge_txt, f.badge_hl or "Comment" },
							{ 2 + #badge_txt, 2 + #badge_txt + #age_txt, "Comment" },
							{ 2 + #badge_txt + #age_txt, #prefix, f.source == "artifact" and "Special" or "Directory" },
						}
						if extra ~= "" then
							table.insert(segs, { #text - #extra, #text, f.open_mode == "external" and "Special" or "DiagnosticOk" })
						end
						add_line(text, segs, { kind = "file", file = f })
					end
				end
				if shown == 0 then
					add_line(
						state.files_docs_only
								and "  No agent docs (.md/.html/.pdf/.csv/images) in this scope. Press f for all files or A for all workspaces."
							or "  No agent docs or changed files found in this scope.",
						{ { 0, -1, "Comment" } }
					)
				end
			end
		end

		local prev_count = vim.api.nvim_buf_line_count(buf)
		local cur_line = vim.api.nvim_win_get_cursor(win)[1]
		local was_at_bottom = state.chat_just_entered or cur_line >= math.max(1, prev_count - 3) or prev_count <= 3

		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
			for _, h in ipairs(hls) do
				local line_text = lines[h.row + 1] or ""
				local end_col = (h.end_col == nil or h.end_col < 0) and #line_text or math.min(#line_text, h.end_col)
				if end_col > h.col then
					pcall(vim.api.nvim_buf_set_extmark, buf, NS, h.row, h.col, {
						end_row = h.row,
						end_col = end_col,
						hl_group = h.hl,
					})
				end
			end
			if active_id == "chat" and state.chat_data and not state.chat_err then
				chat.apply_chat_highlights(buf, CHAT_HL_NS, lines, { start_row = 2, indent = 2 })
			else
				vim.api.nvim_buf_clear_namespace(buf, CHAT_HL_NS, 0, -1)
			end

		if active_id == "chat" then
			if was_at_bottom then
				vim.api.nvim_win_set_cursor(win, { math.max(1, #lines), 0 })
			end
			if state.chat_data then
				state.chat_just_entered = false
			end
			cli.clamp_scroll_bottom(win, buf)
			refresh_chat_anim()
		else
			stop_chat_anim()
			if cur_line < first_data_row or cur_line > #lines then
				vim.api.nvim_win_set_cursor(win, { math.min(first_data_row, #lines), 0 })
			end
		end
	end

	local function update_bot_needs_from_items(list, is_all_bots)
		if type(list) ~= "table" then
			return
		end
		local counts = is_all_bots and {} or vim.deepcopy(state.bot_needs)
		if not is_all_bots and state.bot_name then
			counts[state.bot_name] = 0
		end
		for _, it in ipairs(list) do
			local eff = items_mod.effective_status(it)
			if eff == "needs-you" or eff == "needs_you" then
				local bname = it._botName or (it.owner and it.owner.name) or state.bot_name
				if type(bname) == "string" and bname ~= "" then
					counts[bname] = (counts[bname] or 0) + 1
				end
			end
		end
		state.bot_needs = counts
		render_tree()
	end

	-- Async loaders (backed by shared SWR cache; force=true on explicit R refresh)
	local function load_items(force)
		local seq = state.ctx_seq
		state.items_loading = state.items_data == nil or force == true
		state.items_err = nil
		render()
		local use_bot = state.items_scope == "bot" and state.bot_name ~= nil
		local fetch_opts = {
			force = force == true,
			on_refresh = function(fresh)
				if is_alive() and state.ctx_seq == seq then
					state.items_data = fresh
					update_bot_needs_from_items(fresh, not use_bot)
					render()
				end
			end,
		}
		if use_bot then
			items_mod.fetch_items_for_bots({ state.bot_name }, function(list)
				if not is_alive() or state.ctx_seq ~= seq then
					return
				end
				state.items_data = list
				state.items_loading = false
				update_bot_needs_from_items(list, false)
				render()
			end, fetch_opts)
			return
		end
		cli.list_bots(function(bots, err)
			if not is_alive() or state.ctx_seq ~= seq then
				return
			end
			if err then
				state.items_err = err
				state.items_loading = false
				render()
				return
			end
			local names = {}
			for _, b in ipairs(bots or {}) do
				if type(b.name) == "string" and b.name ~= "" then
					table.insert(names, b.name)
				end
			end
			items_mod.fetch_items_for_bots(names, function(list)
				if not is_alive() or state.ctx_seq ~= seq then
					return
				end
				state.items_data = list
				state.items_loading = false
				update_bot_needs_from_items(list, true)
				render()
			end, fetch_opts)
		end, { force = force == true })
	end

	local function load_mrs(force)
		local seq = state.ctx_seq
		state.mrs_loading = state.mrs_data == nil or force == true
		state.mrs_warn = nil
		render()
		mrs_mod.fetch_mrs_parallel(scoped_wts(state.mrs_scope), function(list, warn)
			if not is_alive() or state.ctx_seq ~= seq then
				return
			end
			state.mrs_data = list
			state.mrs_warn = warn
			state.mrs_loading = false
			render()
		end, {
			force = force == true,
			on_refresh = function(fresh, fresh_warn)
				if is_alive() and state.ctx_seq == seq then
					state.mrs_data = fresh
					state.mrs_warn = fresh_warn
					render()
				end
			end,
		})
	end

	local load_chat

	local function start_chat_poll()
		if state.chat_timer or not is_visible() or TABS[state.tab].id ~= "chat" then
			return
		end
		state.chat_timer = vim.uv.new_timer()
		state.chat_timer:start(450, 450, function()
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
			state.chat_loading = false
			render()
			return
		end
		start_chat_poll()
		if state.chat_in_flight then
			return
		end
		local seq = state.ctx_seq
		state.chat_in_flight = true
		if not is_poll then
			state.chat_loading = true
			render()
		end
		cli.run({ "agent", "read", cli.session_address(target_sid), "--limit", tostring(chat.DEFAULT_HISTORY_LIMIT or 100), "--json" }, function(res, err)
			state.chat_in_flight = false
			if not is_alive() then
				state.chat_loading = false
				stop_chat_poll()
				return
			end
			-- Fix B2: if context switched while read was in flight, immediately load the NEW context's chat!
			if state.ctx_seq ~= seq then
				if TABS[state.tab].id == "chat" then
					load_chat(false)
				end
				return
			end
			state.chat_loading = false
			if err then
				if not is_poll then
					state.chat_err = err
					state.chat_sig = ""
					render()
				end
				return
			end
			state.chat_err = nil
			res = chat.merge_session_history(target_sid, res)
			if is_visible() and TABS[state.tab].id == "chat" then
				local seen_wt = state.selected_wt or state.family_root
				if seen_wt and seen_mod.mark_seen(seen_wt) then
					render_tree()
					sidebar_mod.refresh_all()
				end
			end
			local pending_q = chat.has_pending_question(res)
			local st = res and res.state or ""
			local lines = chat.format_chat_entries(res, { session_id = target_sid })
			local sig = target_sid .. ":" .. st .. ":" .. tostring(pending_q or "") .. ":" .. table.concat(lines, "\n")
			state.chat_data = res
			if st == "working" then
				state.chat_grace_polls = 0
			elseif is_poll and state.chat_grace_polls > 0 then
				state.chat_grace_polls = state.chat_grace_polls - 1
			end
			local still_working = is_chat_effectively_working()
			if still_working then
				if not state.chat_working_since then
					state.chat_working_since = vim.uv.now()
				end
			else
				state.chat_working_since = nil
			end
			if not is_poll or sig ~= state.chat_sig then
				state.chat_sig = sig
				render()
			end
			if is_visible() and TABS[state.tab].id == "chat" and still_working then
				start_chat_anim()
			else
				stop_chat_anim()
			end
		end)
	end

	local function apply_agents(all)
		state.all_agents_data = all
		local scope_list = scoped_wts(state.agents_scope)
		if state.agents_scope == "tree" and scope_list ~= state.all_wts and #scope_list > 0 then
			local allowed = {}
			for _, wt in ipairs(scope_list) do
				allowed[cli.wt_id(wt)] = true
			end
			local in_scope = {}
			for _, ag in ipairs(all) do
				if ag.worktreeId and allowed[ag.worktreeId] then
					table.insert(in_scope, ag)
				end
			end
			state.agents_data = in_scope
		else
			state.agents_data = all
		end
	end

	local function load_accounts(force)
		usage_mod.fetch(function(data)
			if is_alive() and type(data) == "table" then
				state.accounts_data = data
				if usage_bar and usage_bar.is_alive() then
					usage_bar.render(data, live_state.usage)
				end
				if TABS[state.tab].id == "agents" then
					render()
				end
			end
		end, {
			force = force == true,
			on_refresh = function(fresh)
				if is_alive() and type(fresh) == "table" then
					state.accounts_data = fresh
					if usage_bar and usage_bar.is_alive() then
						usage_bar.render(fresh, live_state.usage)
					end
					if TABS[state.tab].id == "agents" then
						render()
					end
				end
			end,
		})
	end

	local function load_agents(force)
		local seq = state.ctx_seq
		state.agents_loading = state.agents_data == nil or force == true
		state.agents_err = nil
		render()
		load_accounts(force)
		cli.list_agents(function(all, err)
			if not is_alive() or state.ctx_seq ~= seq then
				return
			end
			if err then
				state.agents_err = err
				state.agents_loading = false
				render()
				return
			end
			apply_agents(all or {})
			state.agents_loading = false
			render()
		end, {
			force = force == true,
			on_refresh = function(fresh)
				if is_alive() and state.ctx_seq == seq then
					apply_agents(fresh or {})
					render()
				end
			end,
		})
	end

	local function load_bot(force)
		local seq = state.ctx_seq
		state.bot_loading = state.bot_data == nil or force == true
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
			force = force == true,
			on_refresh = function(fresh)
				if is_alive() and state.ctx_seq == seq then
					state.bot_data = fresh
					render()
				end
			end,
		}, function(data)
			if not is_alive() or state.ctx_seq ~= seq then
				return
			end
			state.bot_data = data
			state.bot_loading = false
			render()
		end)
	end

	local function load_files(force)
		local seq = state.ctx_seq
		state.files_loading = state.files_data == nil or force == true
		render()
		local wts = scoped_wts(state.files_scope)
		if state.files_scope == "tree" and #wts == 0 and state.family_root then
			wts = { state.family_root }
		end
		files_mod.fetch_files(wts, function(list)
			if not is_alive() or state.ctx_seq ~= seq then
				return
			end
			state.files_data = list
			state.files_loading = false
			render()
		end, {
			force = force == true,
			include_artifacts = true,
			on_refresh = function(fresh)
				if is_alive() and state.ctx_seq == seq then
					state.files_data = fresh
					render()
				end
			end,
		})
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
		elseif id == "files" and state.files_data == nil and not state.files_loading then
			load_files()
		end
	end

	local function send_chat_reply_text(input, finish)
		local target_sid = state.chat_session_id or state.session_id
		local target_label = state.chat_label or state.session_label or state.bot_name or active_context_label()
		if not target_sid then
			cli.notify("No active agent chat selected — pick a bot/workspace on the left or press /", vim.log.levels.WARN)
			if finish then
				finish(false)
			end
			return
		end
		if chat.has_pending_question(state.chat_data) then
			cli.notify(
				"Agent is waiting on an interactive prompt in Orca — your message will queue behind it. Press <C-k> then O to answer in Orca.",
				vim.log.levels.WARN
			)
		end
		chat.send_to_session(target_sid, target_label, input, function(ok, req_id, kind)
			if finish then
				finish(ok)
			end
			if not is_alive() or (state.chat_session_id or state.session_id) ~= target_sid then
				return
			end
			if kind == "terminal" then
				if ok and TABS[state.tab].id == "chat" then
					load_chat(true)
				end
				return
			end
			if ok then
				state.chat_data = state.chat_data or { entries = {} }
				if not chat.has_pending_question(state.chat_data) then
					state.chat_data.state = "working"
					state.chat_working_since = vim.uv.now()
				end
				state.chat_sig = ""
				state.chat_just_entered = true
				if is_alive() and TABS[state.tab].id == "chat" then
					render()
					if not chat.has_pending_question(state.chat_data) then
						start_chat_anim()
					end
				end
				state.chat_grace_polls = 8
				start_chat_poll()
				if is_alive() and TABS[state.tab].id == "chat" then
					load_chat(false)
				end
				chat.wait_request(req_id, function()
					chat.clear_queued_message(target_sid, req_id)
					state.chat_grace_polls = 0
					if is_alive() and TABS[state.tab].id == "chat" then
						load_chat(false)
					end
				end)
			end
		end)
	end

	local switch_tab

	local function close_chat_input()
		if chat_input_box then
			pcall(chat_input_box.close)
			chat_input_box = nil
		end
	end

	local function sync_chat_input(focus_insert)
		if layout == "float" or not is_alive() then
			close_chat_input()
			return
		end
		if TABS[state.tab].id ~= "chat" then
			if chat_input_box then chat_input_box.hide() end
			return
		end
		local target_label = state.chat_label or state.session_label or state.bot_name or active_context_label()
		local pending_q = chat.has_pending_question(state.chat_data)
		if chat_input_box and vim.api.nvim_buf_is_valid(chat_input_box.buf) then
			if not chat_input_box.show() then return end
			chat_input_box.set_label(target_label, pending_q and "Prompt pending in Orca" or false)
			if focus_insert then
				chat_input_box.focus(true)
			end
			return
		end
		chat_input_box = cli.open_inline_input(win, {
			name = layout == "pane" and ("orca://hub-input/" .. buf) or "orca://hub-input",
			height = 4,
			label = target_label,
			notice = pending_q and "Prompt pending in Orca" or nil,
			focus = focus_insert == true,
			get_cwd = function()
				return (state.selected_wt and state.selected_wt.path)
					or (state.family_root and state.family_root.path)
					or (state.current_wt and state.current_wt.path)
					or state.cwd
			end,
			on_submit = send_chat_reply_text,
			on_close = close,
			on_focus_left = function()
				if is_tree_open() then
					vim.api.nvim_set_current_win(tree_win)
				end
			end,
		})
		if chat_input_box and chat_input_box.buf and vim.api.nvim_buf_is_valid(chat_input_box.buf) then
			local imap = { buffer = chat_input_box.buf, nowait = true, silent = true }
			local function jump_tab(idx)
				if vim.api.nvim_win_is_valid(win) then
					vim.api.nvim_set_current_win(win)
				end
				if switch_tab then
					switch_tab(idx)
				end
			end
			for i = 1, #TABS do
				vim.keymap.set("n", tostring(i), function()
					jump_tab(i)
				end, imap)
			end
			vim.keymap.set("n", "<Tab>", function()
				jump_tab(state.tab + 1)
			end, imap)
			vim.keymap.set("n", "<S-Tab>", function()
				jump_tab(state.tab - 1)
			end, imap)
			vim.keymap.set("n", "<C-b>", toggle_sidebar, imap)
		end
	end

	switch_tab = function(idx)
		local next_tab = ((idx - 1) % #TABS) + 1
		if TABS[next_tab].id ~= "chat" then
			stop_chat_poll()
		else
			state.chat_just_entered = true
			local seen_wt = state.selected_wt or state.family_root
			if seen_wt and seen_mod.mark_seen(seen_wt) then
				render_tree()
				sidebar_mod.refresh_all()
			end
		end
		state.tab = next_tab
		render()
		sync_chat_input(false)
		ensure_tab_loaded(state.tab)
	end

	local function refresh_bot_needs_bg(force)
		cli.list_bots(function(bots)
			if not is_alive() or not bots then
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
			items_mod.fetch_items_for_bots(names, function(list)
				if is_alive() then
					update_bot_needs_from_items(list, true)
					notify_mod.sync_items(list, { hub_visible = is_visible() })
				end
			end, { force = force == true, silent = true })
		end, { force = force == true, silent = true })
	end

	local function refresh_workspaces_bg(force, on_done)
		if state.bg_in_flight then
			return
		end
		state.bg_in_flight = true
		cli.list_workspaces(function(raw, err)
			state.bg_in_flight = false
			if not is_alive() then
				return
			end
			if err or not raw then
				state.bg_err = err or "refresh failed"
				update_tree_winbar()
				if on_done then
					on_done(false)
				end
				return
			end
			state.bg_err = nil
			state.ws_err = nil
			state.all_wts = vim.tbl_filter(function(w)
				return not w.isArchived
			end, raw)
			-- Fix B4: let fresh poll reconcile & expire stale live push overrides
			tree_mod.reconcile_live_agents(live_state, state.all_wts)
			-- Fix B8: use updated state.cwd instead of stale open-time cwd
			state.current_wt = cli.find_current_worktree(state.all_wts, state.cwd)
			if state.selected_wt then
				local sel_id = cli.wt_id(state.selected_wt)
				for _, w in ipairs(state.all_wts) do
					if cli.wt_id(w) == sel_id then
						state.selected_wt = w
						break
					end
				end
			end
			-- Fix B10: rebind selected_repo_wts when a repo group is selected
			if state.selected_repo then
				local refreshed_repo = {}
				for _, w in ipairs(state.all_wts) do
					if cli.repo_label(w) == state.selected_repo then
						table.insert(refreshed_repo, w)
					end
				end
				state.selected_repo_wts = refreshed_repo
			else
				local anchor = state.selected_wt or state.family_root or state.current_wt
				if anchor and state.selected_node_id ~= "all" then
					local fam, root = cli.get_family_subtree(state.all_wts, anchor)
					state.family_wts = fam or {}
					state.family_root = root
				end
			end
			render_tree()
			update_sticky_winbar()
			if on_done then
				on_done(true)
			end
		end, { force = force == true, silent = true })
	end

	local function schedule_workspaces_refresh()
		stop_timer(state.refresh_debounce)
		state.refresh_debounce = vim.uv.new_timer()
		state.refresh_debounce:start(300, 0, function()
			stop_timer(state.refresh_debounce)
			state.refresh_debounce = nil
			vim.schedule(function()
				if is_alive() then
					cache.invalidate("workspaces")
					refresh_workspaces_bg(true)
				end
			end)
		end)
	end

	local function start_bg_poll()
		if state.bg_timer or not is_visible() then
			return
		end
		state.bg_timer = vim.uv.new_timer()
		state.bg_timer:start(poll_interval_ms, poll_interval_ms, function()
			vim.schedule(function()
				if not is_visible() then
					stop_bg_poll()
					return
				end
				state.bg_tick = state.bg_tick + 1
				refresh_workspaces_bg(true)
				if state.bg_tick % 2 == 0 then
					refresh_bot_needs_bg(true)
				end
				if state.bg_tick % 20 == 0 then
					load_accounts(true)
				end
			end)
		end)
	end

	local function refresh_current()
		refresh_workspaces_bg(true)
		refresh_bot_needs_bg(true)
		load_accounts(true)
		local id = TABS[state.tab].id
		if id == "items" then
			load_items(true)
		elseif id == "mrs" then
			load_mrs(true)
		elseif id == "chat" then
			load_chat(false)
		elseif id == "agents" then
			load_agents(true)
		elseif id == "bot" then
			load_bot(true)
		elseif id == "files" then
			load_files(true)
		end
	end

	local function reset_tab_caches()
		state.items_data = nil
		state.items_loading = false
		state.mrs_data = nil
		state.mrs_loading = false
		state.chat_data = nil
		state.chat_loading = false
		state.chat_sig = ""
		state.chat_session_id = nil
		state.chat_label = nil
		state.chat_just_entered = true
		state.agents_data = nil
		state.agents_loading = false
		state.bot_data = nil
		state.bot_loading = false
		state.files_data = nil
		state.files_loading = false
	end

	local function compose_reply(target_sid, target_label, switch_to_chat)
		if not target_sid then
			cli.notify("No active agent chat for " .. tostring(target_label or "selection"), vim.log.levels.WARN)
			return
		end
		if layout ~= "float" and is_alive() then
			if switch_to_chat or TABS[state.tab].id ~= "chat" then
				state.chat_session_id = target_sid
				state.chat_label = target_label
				state.chat_data = nil
				state.chat_sig = ""
				state.chat_just_entered = true
				switch_tab(TAB_INDEX.chat)
			end
			sync_chat_input(true)
			return
		end
		cli.open_composer({
			title = "Reply to " .. (target_label or "Agent"),
			footer = "<C-s>: send · <Esc>/q: cancel",
			on_submit = function(input)
				state.chat_session_id = target_sid
				state.chat_label = target_label
				send_chat_reply_text(input)
			end,
		})
	end

	--- Scope the right detail pane to a repo group node selected from the left tree.
	local function set_hub_context_repo(repo_name, repo_wts, node_id)
		state.ctx_seq = state.ctx_seq + 1
		state.pinned_context = true
		stop_chat_poll()
		reset_tab_caches()

		state.selected_node_id = node_id or ("repo:" .. repo_name)
		state.selected_repo = repo_name
		state.selected_repo_wts = repo_wts or {}
		state.selected_wt = nil
		state.bot_name = nil
		state.session_id = nil
		state.session_label = nil
		state.family_root = nil
		state.family_wts = {}

		for _, w in ipairs(state.selected_repo_wts) do
			local best = tree_mod.pick_best_agent(w, live_state.agents)
			if best then
				state.session_id = best.session_id
				state.session_label = best.label
				break
			end
		end

		state.items_scope = "all"
		state.mrs_scope = "tree"
		state.agents_scope = "tree"
		state.files_scope = "tree"
		state.bot_auto_scope = "all"

		render_tree()
		render()
		load_items()
		if TABS[state.tab].id ~= "items" then
			ensure_tab_loaded(state.tab)
		end
	end

	--- Scope the entire :Orca TUI hub to a specific bot/worktree tree, or nil for All Workspaces.
	local function set_hub_context(target_wt, target_bot_name, pinned, extra)
		extra = extra or {}
		state.ctx_seq = state.ctx_seq + 1
		local seq = state.ctx_seq
		state.pinned_context = pinned == true
		state.selected_repo = nil
		state.selected_repo_wts = nil
		state.selected_wt = extra.focused_wt or nil
		stop_chat_poll()
		reset_tab_caches()

		if not target_wt and not target_bot_name then
			state.selected_node_id = extra.node_id or "all"
			state.bot_name = nil
			state.session_id = nil
			state.session_label = nil
			state.family_root = nil
			state.family_wts = {}
			state.items_scope = "all"
			state.mrs_scope = "all"
			state.agents_scope = "all"
			state.files_scope = "all"
			state.bot_auto_scope = "all"
			render_tree()
			render()
			load_items()
			if TABS[state.tab].id ~= "items" then
				ensure_tab_loaded(state.tab)
			end
			return
		end

		local fam, root = nil, nil
		if target_wt then
			fam, root = cli.get_family_subtree(state.all_wts, target_wt)
		end
		state.family_wts = fam or {}
		state.family_root = root or target_wt
		local resolved_bot = target_bot_name or (root and root.bot) or (target_wt and target_wt.bot)
		state.bot_name = (type(resolved_bot) == "string" and resolved_bot ~= "") and resolved_bot or nil
		state.selected_node_id = extra.node_id
			or (extra.focused_wt and ("wt:" .. cli.wt_id(extra.focused_wt)))
			or (state.bot_name and ("bot:" .. state.bot_name))
			or (target_wt and ("wt:" .. cli.wt_id(target_wt)))
			or "all"

		-- Fix B1: pick needs-you > working > most recent agent and label honestly!
		local best = tree_mod.pick_best_agent(extra.focused_wt, live_state.agents)
			or tree_mod.pick_best_agent(target_wt, live_state.agents)
			or tree_mod.pick_best_agent(root, live_state.agents)
		state.session_id = extra.session_id or (best and best.session_id) or nil
		state.session_label = extra.chat_label or (best and best.label) or state.bot_name or active_context_label()
		if extra.session_id then
			state.chat_session_id = extra.session_id
			state.chat_label = state.session_label
		end

		state.items_scope = state.bot_name and "bot" or "all"
		local has_scope = extra.focused_wt ~= nil or #state.family_wts > 1
		state.mrs_scope = has_scope and "tree" or "all"
		state.agents_scope = has_scope and "tree" or "all"
		state.files_scope = (has_scope or state.family_root ~= nil) and "tree" or "all"
		state.bot_auto_scope = state.bot_name and "bot" or "all"

		local function finish_switch()
			if not is_alive() or state.ctx_seq ~= seq then
				return
			end
			render_tree()
			render()
			load_items()
			if TABS[state.tab].id ~= "items" then
				ensure_tab_loaded(state.tab)
			end
		end

		if state.bot_name and not state.session_id then
			cli.run({ "bot", "chats", "--bot", state.bot_name, "--json" }, function(chat_res)
				if state.ctx_seq ~= seq then
					return
				end
				local chats = chat_res and chat_res.chats or {}
				for _, c in ipairs(chats) do
					if c.home and c.id then
						state.session_id = c.id
						state.session_label = state.bot_name .. " (Home)"
						break
					end
				end
				if not state.session_id and chats[1] then
					state.session_id = chats[1].id
					state.session_label = chats[1].title or state.bot_name
				end
				finish_switch()
			end, { silent = true })
		else
			finish_switch()
		end
	end

	--- Deep-link the hub to a specific workspace, bot, or session (used by :OrcaJump and hub.open).
	local function apply_deep_link(link)
		if type(link) ~= "table" then
			return false
		end
		local target_wt = nil
		if type(link.workspace_id) == "string" and link.workspace_id ~= "" then
			for _, w in ipairs(state.all_wts) do
				if cli.wt_id(w) == link.workspace_id or w.worktreeInstanceId == link.workspace_id then
					target_wt = w
					break
				end
			end
		end
		if not target_wt and type(link.bot_name) == "string" and link.bot_name ~= "" then
			for _, w in ipairs(state.all_wts) do
				if (w.botHome or cli.is_folder_workspace(w)) and w.bot == link.bot_name then
					target_wt = w
					break
				end
			end
		end

		-- Expand parent bot/repo in the tree so the deep-linked node is visible
		if target_wt then
			local pid = cli.parent_id_of(target_wt)
			if pid then
				for _, w in ipairs(state.all_wts) do
					if cli.wt_id(w) == pid and type(w.bot) == "string" and w.bot ~= "" then
						state.collapsed["bot:" .. w.bot] = false
					end
				end
				state.collapsed["wt:" .. pid] = false
			end
			local rname = cli.repo_label(target_wt)
			if rname ~= "" then
				state.collapsed["repo:" .. rname] = false
			end
		end

		if target_wt or link.bot_name then
			local is_leaf_wt = target_wt ~= nil and not target_wt.botHome and not cli.is_folder_workspace(target_wt)
			set_hub_context(target_wt, link.bot_name, true, {
				focused_wt = is_leaf_wt and target_wt or nil,
				node_id = link.node_id,
				session_id = link.session_id,
				chat_label = link.chat_label,
			})
		elseif link.session_id then
			state.chat_session_id = link.session_id
			state.chat_label = link.chat_label or "Agent"
			state.chat_data = nil
			state.chat_sig = ""
		end

		if link.tab then
			switch_tab(link.tab)
		elseif link.session_id then
			switch_tab(TAB_INDEX.chat)
		end
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_set_current_win(win)
		end
		return true
	end

	local function select_tree_node(row)
		if not row or row.kind == "section" then
			return
		end
		if row.id == state.selected_node_id then
			return
		end
		if row.kind == "all" then
			set_hub_context(nil, nil, true, { node_id = "all" })
		elseif row.kind == "bot" then
			set_hub_context(row.wt, row.bot_name, true, { node_id = row.id })
		elseif row.kind == "repo" then
			set_hub_context_repo(row.repo_name, row.repo_wts, row.id)
		elseif row.kind == "worktree" then
			set_hub_context(row.wt, row.bot_name, true, { node_id = row.id, focused_wt = row.wt })
		end
	end

	local function pick_bot_context()
		cli.list_bots(function(bots)
			local choices = {
				{
					text = "All Bots / Workspaces global",
					label = "All Bots & Workspaces",
					detail = string.format("%d workspaces", #state.all_wts),
					is_all = true,
					is_active = state.selected_node_id == "all"
						or (state.bot_name == nil and state.family_root == nil and state.selected_repo == nil),
				},
			}
			local bot_wts = {}
			for _, wt in ipairs(state.all_wts) do
				if type(wt.bot) == "string" and wt.bot ~= "" and cli.is_folder_workspace(wt) then
					bot_wts[wt.bot] = wt
				end
			end
			local seen = {}
			for _, b in ipairs(bots or {}) do
				if type(b.name) == "string" and b.name ~= "" and not seen[b.name] then
					seen[b.name] = true
					local bwt = bot_wts[b.name]
					local fam = bwt and cli.get_family_subtree(state.all_wts, bwt) or {}
					table.insert(choices, {
						text = b.name .. " " .. (b.specialty or ""),
						label = b.name,
						detail = #fam > 0 and string.format("%d workspaces in tree", #fam) or (b.specialty or "bot"),
						bot_name = b.name,
						wt = bwt,
						is_active = state.bot_name == b.name,
					})
				end
			end
			for bname, bwt in pairs(bot_wts) do
				if not seen[bname] then
					local fam = cli.get_family_subtree(state.all_wts, bwt) or {}
					table.insert(choices, {
						text = bname,
						label = bname,
						detail = string.format("%d workspaces in tree", #fam),
						bot_name = bname,
						wt = bwt,
						is_active = state.bot_name == bname,
					})
				end
			end

			local function apply_choice(choice)
				if not choice then
					return
				end
				if choice.is_all then
					set_hub_context(nil, nil, true, { node_id = "all" })
				else
					set_hub_context(choice.wt, choice.bot_name, true, { node_id = "bot:" .. choice.bot_name })
				end
			end

			local has_snacks, snacks = pcall(require, "snacks")
			if has_snacks and snacks.picker then
				snacks.picker.pick({
					title = "Orca TUI: Switch Bot / Program Tree",
					items = choices,
					format = function(item)
						return {
							{ item.is_active and "● " or "  ", item.is_active and "DiagnosticOk" or "Comment" },
							{ item.label, item.is_all and "Title" or "Special" },
							{ "  " .. (item.detail or ""), "Comment" },
						}
					end,
					confirm = function(picker, item)
						picker:close()
						apply_choice(item)
					end,
				})
				return
			end

			vim.ui.select(choices, {
				prompt = "Switch Orca TUI Bot / Tree:",
				format_item = function(item)
					return (item.is_active and "* " or "  ") .. item.label .. " — " .. (item.detail or "")
				end,
			}, apply_choice)
		end)
	end

	local handle = {
		buf = buf,
		win = win,
		tree_buf = tree_buf,
		get_tree_win = function()
			return tree_win
		end,
		tabpage = tabpage,
		layout = layout,
		is_alive = is_alive,
		get_items_data = function()
			return state.items_data
		end,
		get_worktree = function()
			return state.selected_wt or state.family_root or state.current_wt
		end,
		get_chat_input = function()
			return chat_input_box
		end,
		duplicate = function(target_win)
			local snapshot = {}
			for _, key in ipairs({
				"current_wt", "all_wts", "selected_wt", "selected_node_id", "selected_repo", "selected_repo_wts",
				"family_root", "family_wts", "pinned_context", "bot_name", "session_id", "session_label",
				"chat_session_id", "chat_label", "chat_data", "items_scope", "items_only_needs", "items_data",
				"mrs_scope", "mrs_data", "agents_scope", "agents_data", "bot_auto_scope", "bot_data",
				"files_scope", "files_docs_only", "files_data",
			}) do
				snapshot[key] = state[key]
			end
			M.open({
				window = target_win,
				cwd = state.cwd,
				tab = TABS[state.tab].id,
				snapshot = vim.deepcopy(snapshot),
			})
			return true
		end,
		close = close,
		toggle_sidebar = toggle_sidebar,
		handle_event = function(evt, res)
			if not is_alive() then
				return
			end
			if res.needs_full_refresh then
				schedule_workspaces_refresh()
				return
			end
			if res.changed then
				render_tree()
				local active_id = TABS[state.tab].id
				if active_id == "agents" then
					render()
				else
					update_sticky_winbar()
				end
				local target_sid = state.chat_session_id or state.session_id
				if active_id == "chat" and res.chat_session_id and target_sid and res.chat_session_id == target_sid then
					load_chat(true)
				end
			end
		end,
		focus = function(tab_idx, caller_cwd, focus_pane, focus_opts)
			focus_opts = focus_opts or {}
			if tabpage and vim.api.nvim_tabpage_is_valid(tabpage) then
				vim.api.nvim_set_current_tabpage(tabpage)
			end
			if type(caller_cwd) == "string" and caller_cwd ~= "" then
				state.cwd = caller_cwd
			end
			if focus_opts.files_docs_only ~= nil then
				state.files_docs_only = focus_opts.files_docs_only == true
			end

			local link_req = (focus_opts.workspace_id or focus_opts.bot_name or focus_opts.node_id or focus_opts.session_id)
					and {
						workspace_id = focus_opts.workspace_id,
						bot_name = focus_opts.bot_name,
						node_id = focus_opts.node_id,
						session_id = focus_opts.session_id,
						chat_label = focus_opts.chat_label,
						tab = tab_idx,
					}
				or nil
			if link_req then
				if #state.all_wts > 0 then
					apply_deep_link(link_req)
				else
					state.pending_link = link_req
				end
				return
			end

			if focus_pane == "tree" and layout == "tab" then
				open_sidebar(true)
			elseif focus_pane == "detail" and vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
			elseif not tab_idx and is_tree_open() then
				vim.api.nvim_set_current_win(tree_win)
			elseif vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
			end

			if #state.all_wts > 0 and state.cwd ~= "" then
				local next_wt = cli.find_current_worktree(state.all_wts, state.cwd)
				local cur_id = state.current_wt and cli.wt_id(state.current_wt) or ""
				local next_id = next_wt and cli.wt_id(next_wt) or ""
				if next_wt and next_id ~= cur_id then
					state.current_wt = next_wt
					if not state.pinned_context then
						local _, next_root = cli.get_family_subtree(state.all_wts, next_wt)
						local cur_root_id = state.family_root and cli.wt_id(state.family_root) or ""
						local next_root_id = next_root and cli.wt_id(next_root) or ""
						if next_root_id ~= cur_root_id then
							set_hub_context(next_wt, nil, false)
						end
					end
					render_tree()
				end
			end
			if tab_idx then
				switch_tab(tab_idx)
			end
		end,
	}
	hubs_by_buf[buf] = handle
	if layout ~= "pane" then
		active_hub = handle
	end

	-- Detail pane keymaps
	local map_opts = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set("n", "q", close, map_opts)
	if layout == "float" then
		vim.keymap.set("n", "<Esc>", close, map_opts)
	end
	vim.keymap.set("n", "g?", function()
		open_help_float(TABS[state.tab].id)
	end, map_opts)
	vim.keymap.set("n", "S", toggle_sidebar, map_opts)
	vim.keymap.set("n", "<C-b>", toggle_sidebar, map_opts)
	vim.keymap.set("n", "<C-h>", function()
		if is_tree_open() then
			vim.api.nvim_set_current_win(tree_win)
		elseif layout == "tab" then
			open_sidebar(true)
		end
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
	vim.keymap.set("n", "B", pick_bot_context, map_opts)

	vim.keymap.set("n", "/", function()
		local id = TABS[state.tab].id
		if id == "bot" then
			pick_bot_context()
			return
		end
		local source = require("orca.split").destination(win, "current").split
		leave_for_action()
		local orca = require("orca")
		if id == "items" then
			orca.pick_items({
				split = source,
				scope = state.items_scope,
				only_needs_you = state.items_only_needs,
				bot_name = state.bot_name,
				preloaded = state.items_data,
			})
		elseif id == "mrs" then
			local scope_name = state.mrs_scope == "tree" and active_context_label() or "All"
			orca.pick_mrs({
				split = source,
				scope = state.mrs_scope,
				preloaded = state.mrs_data,
				has_family = #state.family_wts > 1 or state.selected_repo ~= nil,
				scope_name = scope_name,
				warn = state.mrs_warn,
			})
		elseif id == "chat" then
			orca.read_bot({ pick = true })
		elseif id == "agents" then
			orca.pick_agents({
				scope = state.agents_scope,
				preloaded = state.all_agents_data or state.agents_data,
				preloaded_wts = #state.all_wts > 0 and state.all_wts or nil,
			})
		elseif id == "files" then
			files_mod.pick_touched_files({
				split = source,
				scope = state.files_scope,
				docs_only = state.files_docs_only,
				preloaded = state.files_data,
				scope_label = state.files_scope == "tree" and active_context_label() or "All Workspaces",
			})
		end
	end, map_opts)

	vim.keymap.set("n", "n", function()
		if TABS[state.tab].id == "items" then
			state.items_only_needs = not state.items_only_needs
			render()
		end
	end, map_opts)

	vim.keymap.set("n", "A", function()
		local id = TABS[state.tab].id
		if id == "items" then
			state.items_scope = state.items_scope == "bot" and "all" or "bot"
			load_items()
		elseif id == "mrs" then
			state.mrs_scope = state.mrs_scope == "tree" and "all" or "tree"
			load_mrs()
		elseif id == "agents" then
			state.agents_scope = state.agents_scope == "tree" and "all" or "tree"
			load_agents()
		elseif id == "bot" then
			state.bot_auto_scope = state.bot_auto_scope == "bot" and "all" or "bot"
			load_bot()
		elseif id == "files" then
			state.files_scope = state.files_scope == "tree" and "all" or "tree"
			load_files()
		end
	end, map_opts)

	vim.keymap.set("n", "f", function()
		if TABS[state.tab].id == "files" then
			state.files_docs_only = not state.files_docs_only
			render()
		end
	end, map_opts)

	vim.keymap.set("n", "e", function()
		local entry = current_row_entry()
		if entry and entry.kind == "file" then
			files_mod.open_file(entry.file, { mode = "nvim", split = open_beside() })
		elseif entry and entry.kind == "agent" and entry.ag.worktreeId then
			local target_wt = nil
			for _, w in ipairs(state.all_wts) do
				if cli.wt_id(w) == entry.ag.worktreeId then
					target_wt = w
					break
				end
			end
			if target_wt then
				leave_for_action()
				require("orca").open_worktree(target_wt, entry.ag.workspace or target_wt.displayName, {
					session_id = entry.ag.orcaSessionId,
				})
			end
		end
	end, map_opts)

	local function hub_chat_search_roots()
		local roots = {}
		local function add_wt(wt)
			if type(wt) == "table" and type(wt.path) == "string" and wt.path ~= "" then
				table.insert(roots, wt.path)
			end
		end
		add_wt(state.selected_wt)
		add_wt(state.family_root)
		for _, w in ipairs(state.family_wts or {}) do
			add_wt(w)
		end
		for _, w in ipairs(state.selected_repo_wts or {}) do
			add_wt(w)
		end
		add_wt(state.current_wt)
		if type(state.cwd) == "string" and state.cwd ~= "" then
			table.insert(roots, state.cwd)
		end
		return roots
	end

	local split = require("orca.split")
	local function destination(mode)
		local opts = split.destination(win, mode)
		if mode ~= "preview" then leave_for_action() end
		return opts
	end

	local function open_chat_link_under_cursor(new_tab)
		if TABS[state.tab].id ~= "chat" or not is_alive() then
			return false
		end
		local pos = vim.api.nvim_win_get_cursor(win)
		local line = vim.api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1] or ""
		local target = chat.resolve_link_in_line(line, pos[2] + 1, hub_chat_search_roots())
		if target then
			chat.open_link(target, destination(new_tab))
			return true
		end
		cli.notify("No file/link on this line — press o to pick any file, report, or MR in this chat", vim.log.levels.INFO)
		return false
	end

	vim.keymap.set("n", "gf", function()
		open_chat_link_under_cursor(false)
	end, map_opts)

	local function open_row_content(entry, new_tab)
		local opts = destination(new_tab)
		if entry.kind == "mr" then
			mrs_mod.open_preview(entry.mr, opts)
		elseif entry.kind == "file" then
			opts.mode = new_tab == "preview" and "preview" or "smart"
			files_mod.open_file(entry.file, opts)
		elseif entry.kind == "bot_file" then
			chat.open_link({ kind = "file", path = entry.file.path }, opts)
		elseif entry.kind == "bot_fact" then
			chat.open_link({ kind = "file", path = entry.fact.path, line = entry.fact.lnum }, opts)
		end
	end

	vim.keymap.set("n", "gF", function()
		if TABS[state.tab].id == "chat" then
			open_chat_link_under_cursor(true)
			return
		end
		local entry = current_row_entry()
		if not entry then
			return
		end
		if entry.kind == "item" then
			leave_for_action()
			items_mod.pick_attachments(entry.item, nil, { new_tab = true })
		elseif vim.tbl_contains({ "mr", "file", "bot_file", "bot_fact" }, entry.kind) then
			open_row_content(entry, true)
		end
	end, map_opts)

	local function open_selected(mode)
		if TABS[state.tab].id == "chat" then
			open_chat_link_under_cursor(mode)
			return
		end
		local entry = current_row_entry()
		if not entry then
			return
		end
		if entry.kind == "item" then
			local dest = destination(mode)
			items_mod.open_item_detail(entry.item.number, entry.bot_name, {
				split = dest.split,
				new_tab = dest.new_tab,
				on_sent = function()
					if is_alive() then
						load_items(true)
						refresh_bot_needs_bg(true)
					end
				end,
				on_open_chat = function(sid, label)
					if is_alive() then
						state.chat_session_id = sid
						state.chat_label = label
						state.chat_data = nil
						state.chat_sig = ""
						state.chat_just_entered = true
						switch_tab(TAB_INDEX.chat)
					end
				end,
			})
		elseif entry.kind == "agent" and entry.ag.orcaSessionId then
			if mode == "preview" then
				chat.open_reader(entry.ag.orcaSessionId, entry.title or "Agent")
				return
			elseif mode ~= "current" then
				local dest = destination(mode)
				if dest.new_tab then
					vim.cmd.tabnew()
				end
				local target = vim.iter(state.all_wts):find(function(w)
					return cli.wt_id(w) == entry.ag.worktreeId
				end)
				chat.open_dock({
					session_id = entry.ag.orcaSessionId,
					wt = target,
					label = entry.title,
					focus = true,
					split = dest.split or { anchor = vim.api.nvim_get_current_win() },
				})
				return
			end
			state.chat_session_id = entry.ag.orcaSessionId
			state.chat_label = entry.ag.workspace or entry.title or entry.ag.agent or "Agent"
			state.chat_data = nil
			state.chat_sig = ""
			state.chat_just_entered = true
			switch_tab(TAB_INDEX.chat)
		elseif mode == "preview" and entry.kind == "automation" then
			bot_mod.run_automation(entry.auto, load_bot)
		elseif entry.kind == "automation" then
			bot_mod.open_automation_detail(entry.auto, load_bot)
		elseif vim.tbl_contains({ "mr", "file", "bot_file", "bot_fact" }, entry.kind) then
			open_row_content(entry, mode)
		end
	end
	split.bind_destinations(buf, open_selected)
	vim.keymap.set("n", "<CR>", function() open_selected("current") end, map_opts)

	for _, lg_key in ipairs({ "L", "l" }) do
		vim.keymap.set("n", lg_key, function()
			local entry = current_row_entry()
			if entry and entry.kind == "mr" then
				leave_for_action()
				mrs_mod.open_lazygit(entry.mr.wt.path)
			end
		end, map_opts)
	end

	local function open_row_diff(new_tab)
		local entry = current_row_entry()
		if not entry or (entry.kind ~= "mr" and entry.kind ~= "item") then
			return
		end
		local opts = { only_kind = "mr", split = open_beside(), diff = true, new_tab = new_tab }
		if entry.kind == "mr" then
			mrs_mod.open_preview(entry.mr, opts)
		else
			items_mod.pick_attachments(entry.item, nil, opts)
		end
	end
	vim.keymap.set("n", "d", function()
		open_row_diff(false)
	end, map_opts)
	vim.keymap.set("n", "gD", function()
		open_row_diff(true)
	end, map_opts)

	vim.keymap.set("n", "O", function()
		local entry = current_row_entry()
		if entry and entry.kind == "item" then
			leave_for_action()
			chat.focus_bot_chat_gui(entry.bot_name, entry.item.chat and entry.item.chat.id)
		elseif entry and entry.kind == "agent" then
			leave_for_action()
			chat.focus_agent_gui(entry.ag)
		elseif entry and entry.kind == "file" then
			leave_for_action()
			files_mod.open_file(entry.file, { mode = "orca_gui" })
		elseif TABS[state.tab].id == "chat" then
			local target_sid = state.chat_session_id or state.session_id
			local matched_ag = nil
			if target_sid and type(state.all_agents_data) == "table" then
				for _, ag in ipairs(state.all_agents_data) do
					if ag.orcaSessionId == target_sid then
						matched_ag = ag
						break
					end
				end
			end
			leave_for_action()
			if matched_ag then
				chat.focus_agent_gui(matched_ag)
			elseif state.bot_name and state.bot_name ~= "" then
				chat.focus_bot_chat_gui(state.bot_name, target_sid)
			elseif state.selected_wt then
				require("orca").activate_worktree_gui(state.selected_wt, state.selected_wt.displayName or state.selected_wt.bot)
			end
		end
	end, map_opts)

	vim.keymap.set("n", "U", function()
		usage_mod.open_popup({
			on_update = function(data)
				if is_alive() and type(data) == "table" then
					state.accounts_data = data
					if usage_bar and usage_bar.is_alive() then
						usage_bar.render(data, live_state.usage)
					end
					if TABS[state.tab].id == "agents" then
						render()
					end
				end
			end,
		})
	end, map_opts)

	vim.keymap.set("n", "N", function()
		local active_id = TABS[state.tab].id
		if active_id ~= "chat" and active_id ~= "agents" then
			return
		end
		chat.launch_agent({
			wt = state.selected_wt or state.current_wt,
			on_launched = function(sid, lbl)
				if not is_alive() then
					return
				end
				if sid then
					state.chat_session_id = sid
					state.chat_label = lbl
					state.chat_data = nil
					state.chat_sig = ""
					switch_tab(TAB_INDEX.chat)
				else
					load_agents(true)
				end
			end,
		})
	end, map_opts)

	for _, k in ipairs({ "zz", "zt" }) do
		vim.keymap.set("n", k, function()
			pcall(vim.cmd, "normal! " .. k)
			if TABS[state.tab].id == "chat" then
				cli.clamp_scroll_bottom(win, buf)
			end
		end, map_opts)
	end
	local function quote_chat_selection()
		if TABS[state.tab].id ~= "chat" then
			return
		end
		local quoted = chat.extract_visual_quote(buf, { strip_indent = 2 })
		if #quoted == 0 then
			return
		end
		sync_chat_input(false)
		if chat_input_box and chat_input_box.is_alive() and chat_input_box.append_lines then
			chat_input_box.append_lines(quoted, true)
		end
	end
	vim.keymap.set("x", "<CR>", quote_chat_selection, map_opts)
	vim.keymap.set("x", "r", quote_chat_selection, map_opts)

	vim.keymap.set("n", "gs", function()
		local entry = current_row_entry()
		if entry and entry.kind == "item" then
			items_mod.set_item_status(entry.item, {
				on_sent = function()
					if is_alive() then
						load_items(true)
						refresh_bot_needs_bg(true)
					end
				end,
			})
		end
	end, map_opts)

	vim.keymap.set("n", "o", function()
		if TABS[state.tab].id == "chat" and is_alive() then
			local all_l = vim.api.nvim_buf_get_lines(buf, 2, -1, false)
			chat.pick_chat_links(all_l, hub_chat_search_roots(), destination("current"))
			return
		end
		local entry = current_row_entry()
		if entry and entry.kind == "item" then
			items_mod.pick_attachments(entry.item, nil, destination("current"))
		end
	end, map_opts)

	vim.keymap.set("n", "D", function()
		local entry = current_row_entry()
		if entry and entry.kind == "item" then
			items_mod.pick_attachments(entry.item, nil, { only_kind = "mr", native_diff = true })
		elseif entry and entry.kind == "mr" and entry.mr and entry.mr.wt then
			mrs_mod.open_diffview(entry.mr.wt.path, entry.mr.target_branch)
		end
	end, map_opts)

	vim.keymap.set("n", "b", function()
		local entry = current_row_entry()
		if entry and entry.kind == "mr" and entry.mr.web_url ~= "" then
			vim.ui.open(entry.mr.web_url)
		elseif entry and entry.kind == "item" then
			items_mod.pick_attachments(entry.item, nil, { only_kind = "mr", browser = true })
		elseif entry and entry.kind == "file" then
			files_mod.open_file(entry.file, { mode = "external" })
		end
	end, map_opts)

	-- Backwards-compatible alias for Agents GUI jump
	vim.keymap.set("n", "r", function()
		local entry = current_row_entry()
		if entry and entry.kind == "agent" then
			leave_for_action()
			chat.focus_agent_gui(entry.ag)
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
		if id == "agents" then
			local entry = current_row_entry()
			if entry and entry.kind == "agent" and entry.ag.orcaSessionId then
				compose_reply(entry.ag.orcaSessionId, entry.ag.workspace or entry.title or entry.ag.agent, true)
			end
			return
		end
		local target_sid = state.chat_session_id or state.session_id
		local target_label = state.chat_label or state.session_label or state.bot_name or active_context_label()
		if id == "chat" and target_sid then
			compose_reply(target_sid, target_label, false)
		elseif id == "chat" then
			sync_chat_input(true)
		end
	end, map_opts)

	for _, reply_k in ipairs({ "i", "a", "<C-j>" }) do
		vim.keymap.set("n", reply_k, function()
			if TABS[state.tab].id == "chat" then
				sync_chat_input(true)
			end
		end, map_opts)
	end

	-- Sidebar tree keymaps & debounced CursorMoved auto-preview
	if tree_buf then
		local tmap = { buffer = tree_buf, nowait = true, silent = true }

		local function toggle_fold(row, force_state)
			if not row or not row.has_children then
				return false
			end
			if force_state ~= nil then
				state.collapsed[row.id] = force_state
			else
				state.collapsed[row.id] = not row.collapsed
			end
			render_tree()
			return true
		end

		local function jump_to_parent(row)
			if not row or not row.parent_id or not is_tree_open() then
				return
			end
			for lnum, r in pairs(state.tree_row_map) do
				if r.id == row.parent_id then
					pcall(vim.api.nvim_win_set_cursor, tree_win, { lnum, 0 })
					return
				end
			end
		end

		local function jump_needs_you(direction)
			if not is_tree_open() then
				return
			end
			local total = vim.api.nvim_buf_line_count(tree_buf)
			if total == 0 then
				return
			end
			local start_line = vim.api.nvim_win_get_cursor(tree_win)[1]
			for step = 1, total do
				local idx = ((start_line - 1 + direction * step) % total) + 1
				local row = state.tree_row_map[idx]
				if row and row.kind ~= "all" and row.kind ~= "section" and row.status and row.status.state == "needs_you" then
					pcall(vim.api.nvim_win_set_cursor, tree_win, { idx, 0 })
					return
				end
			end
			cli.notify("No needs-you items or agents in visible tree", vim.log.levels.INFO)
		end

		vim.keymap.set("n", "q", close, tmap)
		vim.keymap.set("n", "S", toggle_sidebar, tmap)
		vim.keymap.set("n", "<C-b>", toggle_sidebar, tmap)
		vim.keymap.set("n", "W", function()
			state.collapsed["sec:workspaces"] = not (state.collapsed["sec:workspaces"] == true)
			render_tree()
		end, tmap)
		vim.keymap.set("n", "<C-l>", function()
			if vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
			end
		end, tmap)
		vim.keymap.set("n", "R", refresh_current, tmap)
		vim.keymap.set("n", "B", pick_bot_context, tmap)
		vim.keymap.set("n", "/", pick_bot_context, tmap)
		vim.keymap.set("n", "g?", function()
			open_help_float(TABS[state.tab].id)
		end, tmap)
		vim.keymap.set("n", "]n", function()
			jump_needs_you(1)
		end, tmap)
		vim.keymap.set("n", "[n", function()
			jump_needs_you(-1)
		end, tmap)

		for i = 1, #TABS do
			vim.keymap.set("n", tostring(i), function()
				switch_tab(i)
			end, tmap)
		end
		vim.keymap.set("n", "<Tab>", function()
			switch_tab(state.tab + 1)
		end, tmap)
		vim.keymap.set("n", "<S-Tab>", function()
			switch_tab(state.tab - 1)
		end, tmap)

		vim.keymap.set("n", "<CR>", function()
			local row = current_tree_row()
			if not row then
				return
			end
			if row.kind == "section" or row.kind == "repo" then
				toggle_fold(row)
			elseif row.kind == "bot" or (row.kind == "worktree" and row.wt) then
				if row.wt then
					mru_mod.record_visit(row.wt)
				end
				select_tree_node(row)
				if row.kind == "worktree" then
					local best = tree_mod.pick_best_agent(row.wt, live_state.agents)
					if best and best.session_id then
						state.chat_session_id = best.session_id
						state.chat_label = best.label or row.label
					end
				end
				switch_tab(TAB_INDEX.chat)
				if chat_input_box and chat_input_box.is_alive() then
					chat_input_box.focus(false)
				elseif vim.api.nvim_win_is_valid(win) then
					vim.api.nvim_set_current_win(win)
				end
			elseif row.kind == "all" then
				select_tree_node(row)
				if vim.api.nvim_win_is_valid(win) then
					vim.api.nvim_set_current_win(win)
				end
			end
		end, tmap)

		for _, k in ipairs({ "l", "<Right>" }) do
			vim.keymap.set("n", k, function()
				local row = current_tree_row()
				if row and row.has_children and row.collapsed then
					toggle_fold(row, false)
				elseif vim.api.nvim_win_is_valid(win) then
					vim.api.nvim_set_current_win(win)
				end
			end, tmap)
		end

		for _, k in ipairs({ "h", "<Left>" }) do
			vim.keymap.set("n", k, function()
				local row = current_tree_row()
				if row and row.has_children and not row.collapsed then
					toggle_fold(row, true)
				else
					jump_to_parent(row)
				end
			end, tmap)
		end

		for _, k in ipairs({ "za", "<Space>" }) do
			vim.keymap.set("n", k, function()
				toggle_fold(current_tree_row())
			end, tmap)
		end
		vim.keymap.set("n", "zo", function()
			toggle_fold(current_tree_row(), false)
		end, tmap)
		vim.keymap.set("n", "zc", function()
			toggle_fold(current_tree_row(), true)
		end, tmap)
		vim.keymap.set("n", "zR", function()
			for _, r in ipairs(state.tree_rows) do
				if r.has_children then
					state.collapsed[r.id] = false
				end
			end
			render_tree()
		end, tmap)
		vim.keymap.set("n", "zM", function()
			for _, r in ipairs(state.tree_rows) do
				if r.has_children and r.kind ~= "section" then
					state.collapsed[r.id] = true
				end
			end
			render_tree()
		end, tmap)

		vim.keymap.set("n", "e", function()
			local row = current_tree_row()
			if row and row.wt then
				require("orca").open_worktree(row.wt, row.label)
			end
		end, tmap)
		vim.keymap.set("n", "P", function()
			local row = current_tree_row()
			if row and row.wt then
				local pinned = mru_mod.toggle_pin(row.wt)
				cli.notify((pinned and "Pinned " or "Unpinned ") .. (row.wt.displayName or row.label) .. " in ⭐ FREQUENT")
				render_tree()
			end
		end, tmap)
		vim.keymap.set("n", "u", function()
			local row = current_tree_row()
			if row and row.wt then
				local cur_unread = row.status and (row.status.state == "unread" or row.status.unread == true)
				local now_unseen = seen_mod.toggle(row.wt, cur_unread)
				cli.notify((now_unseen and "Marked unread: " or "Marked seen: ") .. (row.wt.displayName or row.label))
				render_tree()
				sidebar_mod.refresh_all()
			end
		end, tmap)
		vim.keymap.set("n", "m", function()
			local row = current_tree_row()
			if not row or not row.wt then
				return
			end
			select_tree_node(row)
			local best = tree_mod.pick_best_agent(row.wt, live_state.agents)
			if best then
				compose_reply(best.session_id, best.label, true)
			elseif state.session_id then
				compose_reply(state.session_id, state.session_label or row.label, true)
			else
				cli.notify("No active agent session for " .. row.label, vim.log.levels.WARN)
			end
		end, tmap)
		vim.keymap.set("n", "O", function()
			local row = current_tree_row()
			if row and row.wt then
				require("orca").activate_worktree_gui(row.wt, row.label)
			elseif row and row.bot_name then
				chat.focus_bot_chat_gui(row.bot_name)
			end
		end, tmap)
		vim.keymap.set("n", "d", function()
			local row = current_tree_row()
			if row and row.wt and row.wt.path then
				mrs_mod.open_diffview(row.wt.path, "main")
			end
		end, tmap)
		vim.keymap.set("n", "U", function()
			usage_mod.open_popup({
				on_update = function(data)
					if is_alive() and type(data) == "table" then
						state.accounts_data = data
						if usage_bar and usage_bar.is_alive() then
							usage_bar.render(data, live_state.usage)
						end
					end
				end,
			})
		end, tmap)
		vim.keymap.set("n", "L", function()
			local row = current_tree_row()
			if row and row.wt and row.wt.path then
				mrs_mod.open_lazygit(row.wt.path)
			end
		end, tmap)

		-- No CursorMoved auto-load: moving j/k in the sidebar never triggers CLI fetches or
		-- disrupts the active view; content loads explicitly on <CR>.
	end

	local au_group = vim.api.nvim_create_augroup("orca_hub_poll_" .. buf, { clear = true })
	if layout ~= "float" then
		require("orca.split").track_chat(win, buf, au_group)
	end
	vim.api.nvim_create_autocmd({ "BufLeave", "TabLeave" }, {
		group = au_group,
		callback = function()
			if not is_visible() then
				stop_chat_poll()
				stop_bg_poll()
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinScrolled", {
		group = au_group,
		callback = function()
			if is_visible() and TABS[state.tab].id == "chat" then
				cli.clamp_scroll_bottom(win, buf)
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
		group = au_group,
		callback = function()
			if is_visible() then
				vim.schedule(function()
					if is_visible() then
						render_tree()
						render()
					end
				end)
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "WinEnter", "TabEnter" }, {
		group = au_group,
		callback = function()
			if not is_alive() then
				stop_all_timers()
				if vim.api.nvim_buf_is_valid(buf) and vim.b[buf].orca_suspended then return end
				pcall(vim.api.nvim_del_augroup_by_id, au_group)
				return
			end
			if is_visible() then
				start_bg_poll()
				vim.schedule(function()
					if is_visible() then
						update_sticky_winbar()
					end
				end)
				if state.chat_session_id or state.session_id then
					start_chat_poll()
				end
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = function()
			stop_all_timers()
			hubs_by_buf[buf] = nil
			close_chat_input()
			if usage_bar then
				pcall(usage_bar.close)
				usage_bar = nil
			end
			if tree_win and vim.api.nvim_win_is_valid(tree_win) and vim.api.nvim_win_get_buf(tree_win) == tree_buf then
				pcall(vim.api.nvim_win_close, tree_win, true)
				tree_win = nil
			end
			if tree_buf and vim.api.nvim_buf_is_valid(tree_buf) then
				pcall(vim.api.nvim_buf_delete, tree_buf, { force = true })
			end
			if active_hub and active_hub.buf == buf then
				active_hub = nil
			end
			pcall(vim.api.nvim_del_augroup_by_id, au_group)
		end,
	})

	-- Bootstrap workspace tree + bot context, then load active tab & start live background sync
	render_tree()
	render()
	sync_chat_input(false)
	load_accounts(false)
	if opts.snapshot then
		load_items()
		if TABS[state.tab].id ~= "items" then
			ensure_tab_loaded(state.tab)
		end
		start_bg_poll()
		return
	end
	cli.list_workspaces(function(raw, err)
		if not is_alive() then
			return
		end
		if err then
			state.ws_err = err
			state.items_err = err
			state.items_loading = false
			render_tree()
			render()
			return
		end
		state.ws_err = nil
		state.all_wts = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw)
		tree_mod.reconcile_live_agents(live_state, state.all_wts)
		state.current_wt = cli.find_current_worktree(state.all_wts, state.cwd)

		if state.pending_link then
			local link = state.pending_link
			state.pending_link = nil
			apply_deep_link(link)
			refresh_bot_needs_bg(false)
			start_bg_poll()
			return
		end

		local fam, root = cli.get_family_subtree(state.all_wts, state.current_wt)
		state.family_wts = fam or {}
		state.family_root = root

		cli.resolve_current_bot(state.cwd, function(info)
			if not is_alive() then
				return
			end
			if info then
				state.bot_name = info.bot_name
				state.session_id = info.session_id
				state.session_label = info.bot_name and (info.bot_name .. " (Home)") or nil
			end
			local best = tree_mod.pick_best_agent(state.current_wt, live_state.agents)
				or tree_mod.pick_best_agent(state.family_root, live_state.agents)
			if best then
				state.session_id = best.session_id
				state.session_label = best.label
			end
			if not state.bot_name then
				state.items_scope = "all"
			end
			if state.bot_name then
				state.selected_node_id = "bot:" .. state.bot_name
			elseif state.current_wt then
				state.selected_node_id = "wt:" .. cli.wt_id(state.current_wt)
			else
				state.selected_node_id = "all"
			end
			render_tree()
			render()
			load_items()
			if state.items_scope == "bot" then
				refresh_bot_needs_bg(false)
			end
			if TABS[state.tab].id ~= "items" then
				ensure_tab_loaded(state.tab)
			end
			start_bg_poll()
		end)
	end)
end

return M
