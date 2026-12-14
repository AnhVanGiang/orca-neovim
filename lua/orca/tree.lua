local cli = require("orca.cli")
local seen_mod = require("orca.seen")

local M = {}

M.STATUS_RANK = {
	idle = 0,
	done = 1,
	active = 2,
	unread = 3,
	working = 4,
	needs_you = 5,
}

M.STATUS_STYLE = {
	needs_you = { glyph = "!", hl = "OrcaTreeNeedsYou", name_hl = "OrcaTreeNeedsYouName", tag = "!reply" },
	working = { glyph = "⟳", hl = "OrcaTreeWorking", name_hl = "OrcaTreeWorkingName", tag = "run" },
	unread = { glyph = "●", hl = "OrcaTreeUnread", name_hl = "OrcaTreeUnreadName", tag = "new" },
	active = { glyph = "○", hl = "OrcaTreeDone", name_hl = nil, tag = nil },
	done = { glyph = "✓", hl = "OrcaTreeDone", name_hl = "OrcaTreeDoneName", tag = nil },
	idle = { glyph = "·", hl = "Comment", name_hl = "OrcaTreeIdleName", tag = nil },
}

local function to_epoch_ms(ts)
	if type(ts) ~= "number" or ts <= 0 then
		return 0
	end
	-- Only convert real Unix-second timestamps (~1e9..1e11) to ms; leave ms or small monotonic numbers untouched.
	if ts >= 1e9 and ts < 1e11 then
		return ts * 1000
	end
	return ts
end

function M.normalize_agent_state(state)
	if type(state) ~= "string" then
		return nil
	end
	local s = state:lower()
	if s == "blocked" or s == "waiting" or s == "needs-you" or s == "needs_you" then
		return "needs_you"
	end
	if s == "working" or s == "running" or s == "in_progress" or s == "in-progress" then
		return "working"
	end
	if s == "done" or s == "completed" then
		return "done"
	end
	if s == "idle" then
		return "idle"
	end
	return nil
end

local normalize_agent_state = M.normalize_agent_state

local function make_status(needs, working, unread, active, recently_done, active_tool)
	local state = "idle"
	if needs > 0 then
		state = "needs_you"
	elseif working > 0 then
		state = "working"
	elseif unread then
		state = "unread"
	elseif active then
		state = "active"
	elseif recently_done then
		state = "done"
	end
	return {
		state = state,
		rank = M.STATUS_RANK[state] or 0,
		needs = needs,
		working = working,
		unread = unread == true,
		active = active == true,
		active_tool = active_tool,
	}
end

local function live_agents_for_wt(wt, live_agents)
	if type(live_agents) ~= "table" then
		return nil
	end
	local keys = {
		cli.wt_id(wt),
		wt.worktreeId,
		wt.id,
		wt.worktreeInstanceId,
	}
	for _, k in ipairs(keys) do
		if type(k) == "string" and k ~= "" and type(live_agents[k]) == "table" then
			return live_agents[k]
		end
	end
	return nil
end

--- Pick the most actionable agent session for a workspace (needs_you > working > most recent updatedAt > first).
--- Returns { session_id, label, state, pane_key } or nil.
function M.pick_best_agent(wt, live_agents)
	if type(wt) ~= "table" then
		return nil
	end
	local live = live_agents_for_wt(wt, live_agents)
	local candidates = {}
	local seen_sid = {}

	local ws_name = wt.displayName or cli.short_branch(wt.branch) or cli.repo_label(wt) or ""

	if type(wt.agents) == "table" then
		for idx, ag in ipairs(wt.agents) do
			local sid = type(ag.orcaSessionId) == "string" and ag.orcaSessionId ~= "" and ag.orcaSessionId or nil
			if sid then
				seen_sid[sid] = true
				local pane_key = ag.paneKey or sid or ("idx:" .. tostring(idx))
				local live_entry = live and (live[pane_key] or live[sid]) or nil
				local raw_state = (live_entry and live_entry.state) or ag.state
				local norm = normalize_agent_state(raw_state) or "idle"
				local rank = norm == "needs_you" and 4 or (norm == "working" and 3 or (norm == "done" and 1 or 0))
				local updated = math.max(to_epoch_ms(ag.updatedAt), live_entry and to_epoch_ms(live_entry.updatedAt) or 0)
				local ag_title = (live_entry and type(live_entry.title) == "string" and live_entry.title ~= "" and live_entry.title)
					or (type(ag.taskTitle) == "string" and ag.taskTitle ~= "" and ag.taskTitle)
					or (type(ag.conversationName) == "string" and ag.conversationName ~= "" and ag.conversationName)
					or (type(ag.displayName) == "string" and ag.displayName ~= "" and ag.displayName)
					or (type(ag.agentType) == "string" and ag.agentType ~= "" and ag.agentType)
					or nil
				local label = ws_name
				if ag_title and ag_title ~= "" and ag_title ~= ws_name then
					label = ws_name ~= "" and (ws_name .. " · " .. ag_title) or ag_title
				elseif label == "" then
					label = "Agent"
				end
				table.insert(candidates, {
					session_id = sid,
					label = label,
					state = norm,
					pane_key = pane_key,
					rank = rank,
					updated = updated,
					order = idx,
				})
			end
		end
	end

	-- Also include any live-pushed agent carrying a sessionId not yet in wt.agents
	if live then
		for pane_key, info in pairs(live) do
			if type(info) == "table" and type(info.sessionId) == "string" and info.sessionId ~= "" and not seen_sid[info.sessionId] then
				local norm = normalize_agent_state(info.state) or "idle"
				local rank = norm == "needs_you" and 4 or (norm == "working" and 3 or 1)
				local title = (type(info.title) == "string" and info.title ~= "") and info.title or nil
				local label = (ws_name ~= "" and title and title ~= ws_name) and (ws_name .. " · " .. title)
					or (ws_name ~= "" and ws_name or title or "Agent")
				table.insert(candidates, {
					session_id = info.sessionId,
					label = label,
					state = norm,
					pane_key = pane_key,
					rank = rank,
					updated = to_epoch_ms(info.updatedAt),
					order = 999,
				})
			end
		end
	end

	if #candidates == 0 then
		return nil
	end
	table.sort(candidates, function(a, b)
		if a.rank ~= b.rank then
			return a.rank > b.rank
		end
		if a.updated ~= b.updated then
			return a.updated > b.updated
		end
		return a.order < b.order
	end)
	return candidates[1]
end

--- Compute the direct status of a single workspace/worktree, overlaying live push state
--- (only when live entry is at least as recent as the polled agent timestamp).
local function live_ws_status_for_wt(wt, live_ws_statuses)
	if type(live_ws_statuses) ~= "table" then
		return nil
	end
	local keys = {
		cli.wt_id(wt),
		wt.worktreeId,
		wt.id,
		wt.worktreeInstanceId,
	}
	for _, k in ipairs(keys) do
		if type(k) == "string" and k ~= "" and type(live_ws_statuses[k]) == "table" then
			return live_ws_statuses[k]
		end
	end
	return nil
end

function M.evaluate_worktree_status(wt, live_agents, bot_needs_count, live_ws_statuses)
	local agent_map = {} -- [pane_key] = { state, updated_ms, from_live }
	local active_tool = nil

	if type(wt.agents) == "table" then
		for idx, ag in ipairs(wt.agents) do
			local key = ag.paneKey or ag.orcaSessionId or ("idx:" .. tostring(idx))
			local st = normalize_agent_state(ag.state)
			local poll_ms = to_epoch_ms(ag.updatedAt)
			agent_map[key] = { state = st, updated_ms = poll_ms, from_live = false }
			if st == "working" and not active_tool and type(ag.toolName) == "string" and ag.toolName ~= "" then
				active_tool = ag.toolName
			end
		end
	end

	local live = live_agents_for_wt(wt, live_agents)
	local has_live_override = false
	if live then
		for pane_key, info in pairs(live) do
			local raw_st = type(info) == "table" and info.state or info
			local st = normalize_agent_state(raw_st)
			if st then
				local live_ms = type(info) == "table" and to_epoch_ms(info.updatedAt) or 0
				local existing = agent_map[pane_key]
				-- Respect newer polled state so a missed push never pins stale needs-you forever
				if not existing or live_ms == 0 or existing.updated_ms == 0 or live_ms >= existing.updated_ms then
					agent_map[pane_key] = { state = st, updated_ms = live_ms, from_live = true }
					has_live_override = true
				end
			end
		end
	end

	local needs_agents = 0
	local working = 0
	local recently_done = false
	for _, entry in pairs(agent_map) do
		if entry.state == "needs_you" then
			needs_agents = needs_agents + 1
		elseif entry.state == "working" then
			working = working + 1
		elseif entry.state == "done" and entry.from_live then
			-- Only show ✓ for agents that finished during this session (avoids 100+ stale ✓ rows)
			recently_done = true
		end
	end

	local ws_snap = live_ws_status_for_wt(wt, live_ws_statuses)
	if ws_snap then
		if not has_live_override then
			if ws_snap.state == "permission" and needs_agents == 0 then
				needs_agents = 1
			elseif ws_snap.state == "working" and working == 0 and needs_agents == 0 then
				working = 1
			end
		end
	elseif working == 0 and needs_agents == 0 and not has_live_override then
		if wt.sidebarStatus == "working" or wt.status == "working" then
			working = 1
		end
	end

	local needs = needs_agents + (tonumber(bot_needs_count) or 0)
	local activity_ms = math.max(
		ws_snap and to_epoch_ms(ws_snap.lastActivityAt) or 0,
		to_epoch_ms(wt.lastActivityAt),
		to_epoch_ms(wt.updatedAt)
	)
	for _, entry in pairs(agent_map) do
		activity_ms = math.max(activity_ms, entry.updated_ms or 0)
	end
	local orca_unread = ws_snap and (ws_snap.unread == true) or (wt.unread == true)
	local unread = seen_mod.is_unseen(wt, {
		orca_unread = orca_unread,
		activity_ms = activity_ms,
	})
	local is_awake
	if ws_snap then
		is_awake = ws_snap.state == "active"
			or ws_snap.state == "working"
			or ws_snap.state == "permission"
			or ws_snap.state == "done"
			or (tonumber(ws_snap.terminalCount) or 0) > 0
	else
		is_awake = wt.sidebarStatus == "active"
			or wt.status == "active"
			or wt.sidebarStatus == "working"
			or wt.status == "working"
			or (tonumber(wt.liveTerminalCount) or 0) > 0
			or wt.hasAttachedPty == true
			or wt.isActive == true
	end
	return make_status(needs, working, unread, is_awake, recently_done, active_tool)
end

--- Roll up status from a node's own status and its child statuses (highest priority wins).
function M.rollup_status(own, child_statuses)
	local needs = own and own.needs or 0
	local working = own and own.working or 0
	local unread = own and own.unread == true or false
	local active = own and own.active == true or false
	local recently_done = own and own.state == "done" or false
	local active_tool = own and own.active_tool or nil

	for _, cs in ipairs(child_statuses or {}) do
		needs = needs + (cs.needs or 0)
		working = working + (cs.working or 0)
		if cs.unread then
			unread = true
		end
		if cs.active then
			active = true
		end
		if cs.state == "done" then
			recently_done = true
		end
		if not active_tool and cs.active_tool then
			active_tool = cs.active_tool
		end
	end

	return make_status(needs, working, unread, active, recently_done, active_tool)
end

function M.status_style(status)
	local state = type(status) == "table" and status.state or status
	return M.STATUS_STYLE[state] or M.STATUS_STYLE.idle
end

local function is_bot_root(wt)
	if wt.botHome == true then
		return true
	end
	if cli.is_folder_workspace(wt) and type(wt.bot) == "string" and wt.bot ~= "" then
		return true
	end
	return false
end

local function wt_display_name(wt)
	if type(wt.displayName) == "string" and wt.displayName ~= "" then
		return wt.displayName
	end
	if type(wt.bot) == "string" and wt.bot ~= "" and is_bot_root(wt) then
		return wt.bot
	end
	local br = cli.short_branch(wt.branch)
	if br ~= "" then
		return br
	end
	if type(wt.path) == "string" and wt.path ~= "" then
		return vim.fs.basename(wt.path)
	end
	return cli.wt_id(wt)
end

local GENERIC_BRANCH_NAMES = {
	main = true,
	master = true,
	develop = true,
	dev = true,
	trunk = true,
}

local function pinned_display_name(wt)
	local name = wt_display_name(wt)
	if not is_bot_root(wt) and GENERIC_BRANCH_NAMES[name:lower()] then
		local repo = cli.repo_label(wt)
		if repo ~= "" and repo ~= name then
			return repo .. "/" .. name
		end
	end
	return name
end

local function sort_by_priority(a, b, status_of)
	local sa = status_of(a)
	local sb = status_of(b)
	if (sa.needs or 0) ~= (sb.needs or 0) then
		return (sa.needs or 0) > (sb.needs or 0)
	end
	if (sa.working or 0) ~= (sb.working or 0) then
		return (sa.working or 0) > (sb.working or 0)
	end
	if (sa.unread == true) ~= (sb.unread == true) then
		return sa.unread == true
	end
	if (sa.active == true) ~= (sb.active == true) then
		return sa.active == true
	end
	local act_a = a.lastActivityAt or 0
	local act_b = b.lastActivityAt or 0
	if act_a ~= act_b then
		return act_a > act_b
	end
	return wt_display_name(a):lower() < wt_display_name(b):lower()
end

--- Build the ordered sidebar tree rows modeled after Orca GUI's left sidebar.
--- Sections: All root -> Pinned (if any) -> Bots (with nested child worktrees) -> Workspaces (grouped by repo).
function M.build_rows(all_wts, opts)
	opts = opts or {}
	local wts = all_wts or {}
	local collapsed = opts.collapsed or {}
	local bot_needs = opts.bot_needs or {}
	local live_agents = opts.live_agents or {}
	local live_ws_statuses = opts.live_ws_statuses or {}
	local current_wt_id = opts.current_wt_id
	local active_gui_ws_id = opts.active_gui_ws_id

	local by_id, children = cli.build_tree_index(wts)

	-- Memoized direct and rolled-up status per worktree id
	local direct_status = {}
	local rolled_status = {}

	local function get_direct(wt)
		local id = cli.wt_id(wt)
		if not direct_status[id] then
			local bneeds = (is_bot_root(wt) and type(wt.bot) == "string") and (bot_needs[wt.bot] or 0) or 0
			direct_status[id] = M.evaluate_worktree_status(wt, live_agents, bneeds, live_ws_statuses)
		end
		return direct_status[id]
	end

	local function get_rolled(wt, visiting)
		local id = cli.wt_id(wt)
		if rolled_status[id] then
			return rolled_status[id]
		end
		visiting = visiting or {}
		if visiting[id] then
			return get_direct(wt)
		end
		visiting[id] = true
		local child_stats = {}
		for _, child in ipairs(children[id] or {}) do
			table.insert(child_stats, get_rolled(child, visiting))
		end
		visiting[id] = nil
		local res = M.rollup_status(get_direct(wt), child_stats)
		rolled_status[id] = res
		return res
	end

	for _, wt in ipairs(wts) do
		get_rolled(wt)
	end

	-- Classify bot roots and mark every descendant so bot children aren't duplicated under Workspaces
	local bot_roots = {}
	local under_bot = {}
	local function mark_subtree(wt_id)
		if under_bot[wt_id] then
			return
		end
		under_bot[wt_id] = true
		for _, child in ipairs(children[wt_id] or {}) do
			mark_subtree(cli.wt_id(child))
		end
	end

	for _, wt in ipairs(wts) do
		if is_bot_root(wt) then
			local pid = cli.parent_id_of(wt)
			local parent = pid and by_id[pid] or nil
			if not parent or not is_bot_root(parent) then
				table.insert(bot_roots, wt)
				mark_subtree(cli.wt_id(wt))
			end
		end
	end

	-- Collect pinned workspaces & standalone workspace roots grouped by repo
	local pinned = {}
	local repo_groups = {}
	local repo_order = {}

	for _, wt in ipairs(wts) do
		if wt.isPinned == true then
			table.insert(pinned, wt)
		end
		local id = cli.wt_id(wt)
		if not under_bot[id] then
			local pid = cli.parent_id_of(wt)
			if not pid or not by_id[pid] then
				local rname = cli.repo_label(wt)
				if rname == "" then
					rname = cli.is_folder_workspace(wt) and "Folders" or "Workspaces"
				end
				if not repo_groups[rname] then
					repo_groups[rname] = {}
					table.insert(repo_order, rname)
				end
				table.insert(repo_groups[rname], wt)
			end
		end
	end

	local function subtree_contains(wt_id, target_id, seen)
		if not target_id or target_id == "" then
			return false
		end
		if wt_id == target_id then
			return true
		end
		seen = seen or {}
		if seen[wt_id] then
			return false
		end
		seen[wt_id] = true
		for _, child in ipairs(children[wt_id] or {}) do
			if subtree_contains(cli.wt_id(child), target_id, seen) then
				return true
			end
		end
		return false
	end

	local function is_collapsed(node_id, default_collapsed)
		if collapsed[node_id] ~= nil then
			return collapsed[node_id] == true
		end
		return default_collapsed == true
	end

	-- Aggregate section + global statuses
	local bot_stats = {}
	for _, bwt in ipairs(bot_roots) do
		table.insert(bot_stats, get_rolled(bwt))
	end
	local bots_section_status = M.rollup_status(nil, bot_stats)

	local pinned_stats = {}
	for _, pwt in ipairs(pinned) do
		table.insert(pinned_stats, get_rolled(pwt))
	end
	local pinned_section_status = M.rollup_status(nil, pinned_stats)

	local ws_stats = {}
	for _, rname in ipairs(repo_order) do
		for _, rwt in ipairs(repo_groups[rname]) do
			table.insert(ws_stats, get_rolled(rwt))
		end
	end
	local ws_section_status = M.rollup_status(nil, ws_stats)

	local counted_bots = {}
	for _, bwt in ipairs(bot_roots) do
		if type(bwt.bot) == "string" then
			counted_bots[bwt.bot] = true
		end
	end
	local extra_needs = 0
	for bname, cnt in pairs(bot_needs) do
		if not counted_bots[bname] and (tonumber(cnt) or 0) > 0 then
			extra_needs = extra_needs + tonumber(cnt)
		end
	end
	local global_status = M.rollup_status(
		make_status(extra_needs, 0, false, false, false, nil),
		{ bots_section_status, ws_section_status }
	)

	local rows = {}

	-- 1. Global root node
	table.insert(rows, {
		id = "all",
		kind = "all",
		label = "All Workspaces",
		depth = 0,
		prefix = "",
		has_children = false,
		collapsed = false,
		status = global_status,
		is_current = false,
		is_gui_active = false,
	})

	local function subtree_has_active_child(wt_id, seen)
		seen = seen or {}
		if seen[wt_id] then
			return false
		end
		seen[wt_id] = true
		for _, child in ipairs(children[wt_id] or {}) do
			local cid = cli.wt_id(child)
			local cst = get_rolled(child)
			if
				(current_wt_id ~= nil and cid == current_wt_id)
				or (cst.needs or 0) > 0
				or (cst.working or 0) > 0
				or cst.unread == true
				or cst.active == true
			then
				return true
			end
			if subtree_has_active_child(cid, seen) then
				return true
			end
		end
		return false
	end

	local function push_children(parent_wt_id, parent_row_id, depth, guide_prefix, seen)
		local kids = vim.list_extend({}, children[parent_wt_id] or {})
		if #kids == 0 then
			return
		end
		table.sort(kids, function(a, b)
			return sort_by_priority(a, b, get_rolled)
		end)
		for i, child in ipairs(kids) do
			local cid = cli.wt_id(child)
			if cid ~= "" and not seen[cid] then
				seen[cid] = true
				local is_last = i == #kids
				local connector = is_last and "└─ " or "├─ "
				local next_guide = guide_prefix .. (is_last and "  " or "│ ")
				local grandkids = children[cid] or {}
				local row_id = "wt:" .. cid
				local st = get_rolled(child)
				local default_col = #grandkids > 0 and not subtree_has_active_child(cid)
				local col = #grandkids > 0 and is_collapsed(row_id, default_col) or false
				table.insert(rows, {
					id = row_id,
					kind = "worktree",
					label = wt_display_name(child),
					depth = depth,
					prefix = guide_prefix .. connector,
					has_children = #grandkids > 0,
					collapsed = col,
					status = st,
					wt = child,
					bot_name = child.bot,
					is_current = current_wt_id ~= nil and cid == current_wt_id,
					is_gui_active = active_gui_ws_id ~= nil and cid == active_gui_ws_id,
					parent_id = parent_row_id,
				})
				if #grandkids > 0 and not col then
					push_children(cid, row_id, depth + 1, next_guide, seen)
				end
			end
		end
	end

	-- 1.5. FREQUENT / HARPOON section (top 1..5 visited or locally pinned workspaces)
	local frequent_wts = type(opts.frequent_wts) == "table" and opts.frequent_wts or {}
	local local_pins = type(opts.local_pins) == "table" and opts.local_pins or {}
	if #frequent_wts > 0 then
		local freq_statuses = {}
		for _, fwt in ipairs(frequent_wts) do
			table.insert(freq_statuses, get_rolled(fwt))
		end
		local freq_sec_status = M.rollup_status(nil, freq_statuses)
		local sec_id = "sec:frequent"
		local sec_col = is_collapsed(sec_id, false)
		table.insert(rows, {
			id = sec_id,
			kind = "section",
			label = string.format("⭐ FREQUENT (%d)", #frequent_wts),
			depth = 0,
			prefix = "",
			has_children = true,
			collapsed = sec_col,
			status = freq_sec_status,
		})
		if not sec_col then
			for idx, fwt in ipairs(frequent_wts) do
				local fid = cli.wt_id(fwt)
				local is_bot = is_bot_root(fwt)
				local pin_mark = local_pins[fid] and " ★" or ""
				table.insert(rows, {
					id = "fav:" .. fid,
					kind = is_bot and "bot" or "worktree",
					label = string.format("[%d] %s%s", idx, pinned_display_name(fwt), pin_mark),
					depth = 1,
					prefix = "  ",
					has_children = false,
					collapsed = false,
					status = get_rolled(fwt),
					wt = fwt,
					bot_name = fwt.bot,
					slot = idx,
					is_current = current_wt_id ~= nil and fid == current_wt_id,
					is_gui_active = active_gui_ws_id ~= nil and fid == active_gui_ws_id,
					parent_id = sec_id,
				})
			end
		end
	end

	-- 2. PINNED section
	if #pinned > 0 then
		table.sort(pinned, function(a, b)
			return sort_by_priority(a, b, get_rolled)
		end)
		local sec_id = "sec:pinned"
		local sec_col = is_collapsed(sec_id, false)
		table.insert(rows, {
			id = sec_id,
			kind = "section",
			label = string.format("📌 PINNED (%d)", #pinned),
			depth = 0,
			prefix = "",
			has_children = true,
			collapsed = sec_col,
			status = pinned_section_status,
		})
		if not sec_col then
			for _, pwt in ipairs(pinned) do
				local pid = cli.wt_id(pwt)
				local is_bot = is_bot_root(pwt)
				table.insert(rows, {
					id = "pin:" .. pid,
					kind = is_bot and "bot" or "worktree",
					label = pinned_display_name(pwt),
					depth = 1,
					prefix = "  ",
					has_children = false,
					collapsed = false,
					status = get_rolled(pwt),
					wt = pwt,
					bot_name = pwt.bot,
					is_current = current_wt_id ~= nil and pid == current_wt_id,
					is_gui_active = active_gui_ws_id ~= nil and pid == active_gui_ws_id,
					parent_id = sec_id,
				})
			end
		end
	end

	-- 3. BOTS section
	if #bot_roots > 0 then
		table.sort(bot_roots, function(a, b)
			return sort_by_priority(a, b, get_rolled)
		end)
		local sec_id = "sec:bots"
		local sec_col = is_collapsed(sec_id, false)
		table.insert(rows, {
			id = sec_id,
			kind = "section",
			label = string.format("🤖 BOTS (%d)", #bot_roots),
			depth = 0,
			prefix = "",
			has_children = true,
			collapsed = sec_col,
			status = bots_section_status,
		})
		if not sec_col then
			for _, bwt in ipairs(bot_roots) do
				local bid = cli.wt_id(bwt)
				local bname = (type(bwt.bot) == "string" and bwt.bot ~= "") and bwt.bot or wt_display_name(bwt)
				local row_id = "bot:" .. bname
				local kids = children[bid] or {}
				local st = get_rolled(bwt)
				local has_current = subtree_contains(bid, current_wt_id)
				local default_col = not (has_current or st.state == "needs_you" or st.state == "working")
				local col = #kids > 0 and is_collapsed(row_id, default_col) or false
				table.insert(rows, {
					id = row_id,
					kind = "bot",
					label = wt_display_name(bwt),
					depth = 1,
					prefix = " ",
					has_children = #kids > 0,
					collapsed = col,
					status = st,
					wt = bwt,
					bot_name = bname,
					is_current = current_wt_id ~= nil and bid == current_wt_id,
					is_gui_active = active_gui_ws_id ~= nil and bid == active_gui_ws_id,
					parent_id = sec_id,
				})
				if #kids > 0 and not col then
					local seen = { [bid] = true }
					push_children(bid, row_id, 2, "  ", seen)
				end
			end
		end
	end

	-- 4. WORKSPACES section (active/awake repos expanded right at the top, sleeping repos tucked in a collapsible SLEEPING section)
	if #repo_order > 0 then
		local repo_status = {}
		local repo_has_current = {}
		local repo_all_wts = {}
		local repo_last_activity = {}

		local function collect_subtree_wts(wt, out, seen)
			local id = cli.wt_id(wt)
			if id == "" or seen[id] then
				return
			end
			seen[id] = true
			table.insert(out, wt)
			for _, child in ipairs(children[id] or {}) do
				collect_subtree_wts(child, out, seen)
			end
		end

		local function is_awake_wt(wt)
			local st = get_rolled(wt)
			if st.state == "needs_you" or st.state == "working" or st.state == "unread" or st.state == "active" then
				return true
			end
			if wt.isPinned == true then
				return true
			end
			return subtree_contains(cli.wt_id(wt), current_wt_id)
		end

		local active_repos = {}
		local sleeping_repos = {}
		local active_ws_count = 0
		local sleeping_ws_count = 0
		local active_stats = {}
		local sleeping_stats = {}

		for _, rname in ipairs(repo_order) do
			local stats = {}
			local flat = {}
			local seen = {}
			local has_cur = false
			local max_act = 0
			local awake_roots = {}
			local sleep_roots = {}
			for _, rwt in ipairs(repo_groups[rname]) do
				table.insert(stats, get_rolled(rwt))
				collect_subtree_wts(rwt, flat, seen)
				if subtree_contains(cli.wt_id(rwt), current_wt_id) then
					has_cur = true
				end
				max_act = math.max(max_act, rwt.lastActivityAt or 0)
				if is_awake_wt(rwt) then
					table.insert(awake_roots, rwt)
				else
					table.insert(sleep_roots, rwt)
				end
			end
			repo_status[rname] = M.rollup_status(nil, stats)
			repo_has_current[rname] = has_cur
			repo_all_wts[rname] = flat
			repo_last_activity[rname] = max_act
			if #awake_roots > 0 then
				table.insert(active_repos, { name = rname, roots = awake_roots })
				active_ws_count = active_ws_count + #awake_roots
				for _, aw in ipairs(awake_roots) do
					table.insert(active_stats, get_rolled(aw))
				end
			end
			if #sleep_roots > 0 then
				table.insert(sleeping_repos, { name = rname, roots = sleep_roots })
				sleeping_ws_count = sleeping_ws_count + #sleep_roots
				for _, sw in ipairs(sleep_roots) do
					table.insert(sleeping_stats, get_rolled(sw))
				end
			end
		end

		local function sort_repo_entries(list)
			table.sort(list, function(a, b)
				local sa = repo_status[a.name]
				local sb = repo_status[b.name]
				if (sa.needs or 0) ~= (sb.needs or 0) then
					return (sa.needs or 0) > (sb.needs or 0)
				end
				if (sa.working or 0) ~= (sb.working or 0) then
					return (sa.working or 0) > (sb.working or 0)
				end
				if (sa.unread == true) ~= (sb.unread == true) then
					return sa.unread == true
				end
				if (sa.active == true) ~= (sb.active == true) then
					return sa.active == true
				end
				if repo_has_current[a.name] ~= repo_has_current[b.name] then
					return repo_has_current[a.name]
				end
				if (repo_last_activity[a.name] or 0) ~= (repo_last_activity[b.name] or 0) then
					return (repo_last_activity[a.name] or 0) > (repo_last_activity[b.name] or 0)
				end
				return a.name:lower() < b.name:lower()
			end)
		end

		sort_repo_entries(active_repos)
		sort_repo_entries(sleeping_repos)

		local function emit_repo_list(entries, sec_id, default_repo_collapsed, row_id_prefix)
			for _, entry in ipairs(entries) do
				local rname = entry.name
				local rwts = entry.roots
				local row_id = row_id_prefix .. rname
				local rst = repo_status[rname]
				local col = is_collapsed(row_id, default_repo_collapsed)
				table.insert(rows, {
					id = row_id,
					kind = "repo",
					label = rname,
					depth = 1,
					prefix = " ",
					has_children = #rwts > 0,
					collapsed = col,
					status = rst,
					repo_name = rname,
					repo_wts = repo_all_wts[rname],
					is_current = repo_has_current[rname],
					is_gui_active = false,
					parent_id = sec_id,
				})
				if not col then
					local sorted_roots = vim.list_extend({}, rwts)
					table.sort(sorted_roots, function(a, b)
						return sort_by_priority(a, b, get_rolled)
					end)
					local seen = {}
					for i, rwt in ipairs(sorted_roots) do
						local rid = cli.wt_id(rwt)
						if rid ~= "" and not seen[rid] then
							seen[rid] = true
							local is_last = i == #sorted_roots
							local connector = is_last and "└─ " or "├─ "
							local next_guide = "  " .. (is_last and "  " or "│ ")
							local kids = children[rid] or {}
							local wt_row_id = "wt:" .. rid
							local default_wt_col = #kids > 0 and not subtree_has_active_child(rid)
							local wt_col = #kids > 0 and is_collapsed(wt_row_id, default_wt_col) or false
							table.insert(rows, {
								id = wt_row_id,
								kind = "worktree",
								label = wt_display_name(rwt),
								depth = 2,
								prefix = "  " .. connector,
								has_children = #kids > 0,
								collapsed = wt_col,
								status = get_rolled(rwt),
								wt = rwt,
								bot_name = rwt.bot,
								is_current = current_wt_id ~= nil and rid == current_wt_id,
								is_gui_active = active_gui_ws_id ~= nil and rid == active_gui_ws_id,
								parent_id = row_id,
							})
							if #kids > 0 and not wt_col then
								push_children(rid, wt_row_id, 3, next_guide, seen)
							end
						end
					end
				end
			end
		end

		if #active_repos > 0 then
			local sec_id = "sec:workspaces"
			local sec_col = is_collapsed(sec_id, false)
			table.insert(rows, {
				id = sec_id,
				kind = "section",
				label = string.format("🌿 WORKSPACES (%d)", active_ws_count),
				depth = 0,
				prefix = "",
				has_children = true,
				collapsed = sec_col,
				status = M.rollup_status(nil, active_stats),
			})
			if not sec_col then
				emit_repo_list(active_repos, sec_id, false, "repo:")
			end
		end

		if #sleeping_repos > 0 then
			local sec_id = "sec:sleeping"
			local sec_col = is_collapsed(sec_id, #active_repos > 0)
			table.insert(rows, {
				id = sec_id,
				kind = "section",
				label = string.format("💤 SLEEPING (%d)", sleeping_ws_count),
				depth = 0,
				prefix = "",
				has_children = true,
				collapsed = sec_col,
				status = M.rollup_status(nil, sleeping_stats),
			})
			if not sec_col then
				emit_repo_list(sleeping_repos, sec_id, #sleeping_repos > 4, "sleep-repo:")
			end
		end
	end

	return rows, global_status
end

--- Create a fresh live-event state container (shared across hub + statusline).
function M.new_live_state()
	return {
		agents = {}, -- [workspace_id] = { [paneKey] = { state, title, sessionId, updatedAt, monotonicAt } }
		workspace_statuses = {}, -- [workspace_id] = { state, unread, terminalCount, lastActivityAt }
		usage = {}, -- { { agent, totalTokens, messageCount, sessionCount, runningCount }, ... }
		active_gui_ws_id = nil,
		push_connected = false,
		last_event_at = nil,
	}
end

--- Reconcile live push entries against a fresh polled workspace list so missed "done" pushes
--- never pin stale needs-you or working badges forever.
function M.reconcile_live_agents(live, all_wts)
	if type(live) ~= "table" or type(live.agents) ~= "table" or type(all_wts) ~= "table" then
		return
	end
	local wt_by_id = {}
	for _, wt in ipairs(all_wts) do
		local id = cli.wt_id(wt)
		if id ~= "" then
			wt_by_id[id] = wt
		end
		if type(wt.worktreeInstanceId) == "string" and wt.worktreeInstanceId ~= "" then
			wt_by_id[wt.worktreeInstanceId] = wt
		end
	end

	local now_mono = vim.uv.now()
	for ws_id, panes in pairs(live.agents) do
		local wt = wt_by_id[ws_id]
		if wt then
			local poll_panes = {}
			for _, ag in ipairs(wt.agents or {}) do
				local k = ag.paneKey or ag.orcaSessionId
				if k then
					poll_panes[k] = ag
				end
				if ag.orcaSessionId then
					poll_panes[ag.orcaSessionId] = ag
				end
			end
			for pane_key, info in pairs(panes) do
				local poll_ag = poll_panes[pane_key] or (info.sessionId and poll_panes[info.sessionId]) or nil
				if poll_ag then
					local poll_ms = to_epoch_ms(poll_ag.updatedAt)
					local live_ms = to_epoch_ms(info.updatedAt)
					-- If poll is strictly newer (or same state), drop the live override
					if (poll_ms > 0 and live_ms > 0 and poll_ms > live_ms)
						or (normalize_agent_state(poll_ag.state) == normalize_agent_state(info.state) and poll_ms >= live_ms)
					then
						panes[pane_key] = nil
					end
				elseif info.monotonicAt and (now_mono - info.monotonicAt) > 15000 then
					-- Pane disappeared from polled workspace after grace window
					panes[pane_key] = nil
				end
			end
			if next(panes) == nil then
				live.agents[ws_id] = nil
			end
		end
	end
end

function M.push_age_sec(live)
	if type(live) ~= "table" or not live.last_event_at then
		return nil
	end
	return math.max(0, math.floor((vim.uv.now() - live.last_event_at) / 1000))
end

--- Apply an incoming real-time event pushed from Orca desktop worker (via msgpack-RPC).
--- Returns { changed = bool, needs_full_refresh = bool, chat_session_id = string|nil }.
function M.apply_event(live, evt)
	if type(live) ~= "table" or type(evt) ~= "table" or type(evt.type) ~= "string" then
		return { changed = false, needs_full_refresh = false }
	end
	live.push_connected = true
	live.last_event_at = vim.uv.now()

	if evt.type == "agent.status.changed" then
		local ws_ids = {}
		if type(evt.workspaceId) == "string" and evt.workspaceId ~= "" then
			table.insert(ws_ids, evt.workspaceId)
		end
		if type(evt.workspaceListId) == "string" and evt.workspaceListId ~= "" and evt.workspaceListId ~= evt.workspaceId then
			table.insert(ws_ids, evt.workspaceListId)
		end
		local pane_key = (type(evt.paneKey) == "string" and evt.paneKey ~= "") and evt.paneKey
			or (type(evt.sessionId) == "string" and evt.sessionId ~= "") and evt.sessionId
			or "default"
		local state = type(evt.state) == "string" and evt.state or nil
		if not state or #ws_ids == 0 then
			return { changed = false, needs_full_refresh = false }
		end
		local entry = {
			state = state,
			title = evt.title,
			sessionId = evt.sessionId,
			updatedAt = to_epoch_ms(evt.receivedAt or (os.time() * 1000)),
			monotonicAt = vim.uv.now(),
		}
		local next_norm = normalize_agent_state(state)
		for _, ws_id in ipairs(ws_ids) do
			live.agents[ws_id] = live.agents[ws_id] or {}
			local prev_entry = live.agents[ws_id][pane_key]
			local prev_norm = prev_entry and normalize_agent_state(prev_entry.state) or nil
			live.agents[ws_id][pane_key] = entry
			if prev_norm == "working" and next_norm == "done" then
				seen_mod.mark_unseen(ws_id, entry.updatedAt)
			end
		end
		return {
			changed = true,
			needs_full_refresh = false,
			chat_session_id = type(evt.sessionId) == "string" and evt.sessionId or nil,
		}
	elseif evt.type == "workspace.changed" then
		local next_id = type(evt.workspaceId) == "string" and evt.workspaceId ~= "" and evt.workspaceId or nil
		local changed = live.active_gui_ws_id ~= next_id
		live.active_gui_ws_id = next_id
		return { changed = changed, needs_full_refresh = false }
	elseif evt.type == "agent.usage.snapshot" and type(evt.usage) == "table" then
		local out = {}
		for _, entry in ipairs(evt.usage) do
			if type(entry) == "table" and type(entry.agent) == "string" and entry.agent ~= "" then
				table.insert(out, {
					agent = entry.agent,
					totalTokens = tonumber(entry.totalTokens) or 0,
					messageCount = tonumber(entry.messageCount) or 0,
					sessionCount = tonumber(entry.sessionCount) or 0,
					runningCount = tonumber(entry.runningCount) or 0,
				})
			end
		end
		live.usage = out
		return { changed = true, needs_full_refresh = false }
	elseif evt.type == "workspace.status.snapshot" and type(evt.statuses) == "table" then
		local next_map = {}
		for _, entry in ipairs(evt.statuses) do
			if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
				next_map[entry.id] = {
					state = type(entry.state) == "string" and entry.state or "inactive",
					unread = entry.unread == true,
					terminalCount = tonumber(entry.terminalCount) or 0,
					lastActivityAt = tonumber(entry.lastActivityAt) or 0,
				}
			end
		end
		live.workspace_statuses = next_map
		return { changed = true, needs_full_refresh = false }
	elseif evt.type == "workspace.created" or evt.type == "workspace.removed" then
		if evt.type == "workspace.removed" then
			if type(evt.workspaceId) == "string" then
				live.agents[evt.workspaceId] = nil
			end
			if type(evt.workspaceListId) == "string" then
				live.agents[evt.workspaceListId] = nil
			end
		end
		return { changed = true, needs_full_refresh = true }
	end

	return { changed = false, needs_full_refresh = false }
end

--- Summarize live agent counts across all workspaces (deduplicated by paneKey).
function M.live_summary(live)
	if type(live) ~= "table" or type(live.agents) ~= "table" then
		return { needs = 0, working = 0 }
	end
	local seen_panes = {}
	local counted_ws = {}
	local needs = 0
	local working = 0
	for ws_id, panes in pairs(live.agents) do
		for pane_key, info in pairs(panes) do
			if not seen_panes[pane_key] then
				seen_panes[pane_key] = true
				local st = normalize_agent_state(type(info) == "table" and info.state or info)
				if st == "needs_you" then
					needs = needs + 1
					counted_ws[ws_id] = true
				elseif st == "working" then
					working = working + 1
					counted_ws[ws_id] = true
				end
			end
		end
	end
	if type(live.workspace_statuses) == "table" then
		for ws_id, snap in pairs(live.workspace_statuses) do
			if not counted_ws[ws_id] and type(snap) == "table" then
				if snap.state == "permission" then
					needs = needs + 1
				elseif snap.state == "working" then
					working = working + 1
				end
			end
		end
	end
	return { needs = needs, working = working }
end

--- Shared fold memory across :Orca hub and per-tab Orca sidebars.
M.shared_collapsed = {}

-- Initialize once so refreshes never undo a manual W toggle.
function M.init_workspace_fold(folds, initial)
	if folds["sec:workspaces"] ~= nil then
		return
	end
	if initial == nil then
		initial = require("orca").config.hub.collapse_workspaces
	end
	folds["sec:workspaces"] = initial ~= false
end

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

local hl_au_setup = false

--- Define sidebar tree highlight groups (idempotent; also refreshes on ColorScheme).
function M.ensure_highlights()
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

	if not hl_au_setup then
		hl_au_setup = true
		vim.api.nvim_create_autocmd("ColorScheme", {
			group = vim.api.nvim_create_augroup("orca_tree_hl", { clear = true }),
			callback = function()
				M.ensure_highlights()
			end,
		})
	end
end

local function fit_tree_name(s, max_w)
	local clean = tostring(s or ""):gsub("[\r\n]+", " ")
	if max_w <= 1 then
		return ""
	end
	if vim.fn.strdisplaywidth(clean) <= max_w then
		return clean
	end
	local out = {}
	local w = 0
	local limit = max_w - 1
	for _, ch in ipairs(vim.fn.split(clean, "\\zs")) do
		local cw = vim.fn.strdisplaywidth(ch)
		if w + cw > limit then
			break
		end
		table.insert(out, ch)
		w = w + cw
	end
	return table.concat(out) .. "…"
end

--- Render tree rows into buffer lines, extmark highlight descriptors, and 1-based line->row lookup.
function M.render_lines(rows, opts)
	opts = opts or {}
	local win_w = math.max(20, tonumber(opts.win_w) or 28)
	local selected_id = opts.selected_id
	local lines = {}
	local hls = {}
	local row_map = {}

	local function push_line(text, segs, row)
		local safe = tostring(text or ""):gsub("[\r\n]+", " ")
		table.insert(lines, safe)
		local lnum = #lines
		if row then
			row_map[lnum] = row
		end
		if segs then
			for _, seg in ipairs(segs) do
				table.insert(hls, { row = lnum - 1, col = seg[1], end_col = seg[2], hl = seg[3] })
			end
		end
	end

	if opts.ws_err then
		push_line(" Error loading tree:", { { 0, -1, "DiagnosticError" } })
		push_line(" " .. fit_tree_name(opts.ws_err, win_w - 2), { { 0, -1, "Comment" } })
		return lines, hls, row_map
	end

	if opts.loading or not rows or #rows == 0 then
		push_line(" Loading Orca tree...", { { 0, -1, "Comment" } })
		return lines, hls, row_map
	end

	for _, row in ipairs(rows) do
		if row.kind == "section" then
			if #lines > 0 then
				push_line("")
			end
			local chev = row.collapsed and "▸ " or "▾ "
			local text = " " .. chev .. row.label
			local segs = { { 0, #text, "OrcaTreeSection" } }
			local st = row.status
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
			local is_selected = selected_id ~= nil and row.id == selected_id
			local st = row.status or { state = "idle", needs = 0, working = 0, unread = false }
			local style = M.status_style(st)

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

	return lines, hls, row_map
end

return M
