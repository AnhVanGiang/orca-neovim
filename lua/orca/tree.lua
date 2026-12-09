local cli = require("orca.cli")

local M = {}

M.STATUS_RANK = {
	idle = 0,
	done = 1,
	unread = 2,
	working = 3,
	needs_you = 4,
}

M.STATUS_STYLE = {
	needs_you = { glyph = "!", hl = "OrcaTreeNeedsYou" },
	working = { glyph = "●", hl = "OrcaTreeWorking" },
	unread = { glyph = "•", hl = "OrcaTreeUnread" },
	done = { glyph = "✓", hl = "OrcaTreeDone" },
	idle = { glyph = "·", hl = "Comment" },
}

local function normalize_agent_state(state)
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
	if s == "done" or s == "completed" or s == "idle" then
		return "done"
	end
	return nil
end

local function make_status(needs, working, unread, has_active_or_done, active_tool)
	local state = "idle"
	if needs > 0 then
		state = "needs_you"
	elseif working > 0 then
		state = "working"
	elseif unread then
		state = "unread"
	elseif has_active_or_done then
		state = "done"
	end
	return {
		state = state,
		rank = M.STATUS_RANK[state] or 0,
		needs = needs,
		working = working,
		unread = unread == true,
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

--- Compute the direct status of a single workspace/worktree, overlaying real-time push state.
function M.evaluate_worktree_status(wt, live_agents, bot_needs_count)
	local agent_map = {}
	local active_tool = nil

	if type(wt.agents) == "table" then
		for idx, ag in ipairs(wt.agents) do
			local key = ag.paneKey or ag.orcaSessionId or ("idx:" .. tostring(idx))
			local st = normalize_agent_state(ag.state)
			agent_map[key] = st
			if st == "working" and not active_tool and type(ag.toolName) == "string" and ag.toolName ~= "" then
				active_tool = ag.toolName
			end
		end
	end

	local live = live_agents_for_wt(wt, live_agents)
	if live then
		for pane_key, info in pairs(live) do
			local st = normalize_agent_state(type(info) == "table" and info.state or info)
			if st then
				agent_map[pane_key] = st
			end
		end
	end

	local needs_agents = 0
	local working = 0
	local done = 0
	for _, st in pairs(agent_map) do
		if st == "needs_you" then
			needs_agents = needs_agents + 1
		elseif st == "working" then
			working = working + 1
		elseif st == "done" then
			done = done + 1
		end
	end

	-- Only fall back to sidebarStatus=="working" when no live override contradicts all agents
	if working == 0 and needs_agents == 0 and not live then
		if wt.sidebarStatus == "working" or wt.status == "working" then
			working = 1
		end
	end

	local needs = needs_agents + (tonumber(bot_needs_count) or 0)
	local unread = wt.unread == true
	local has_done = done > 0 or wt.sidebarStatus == "active" or wt.status == "active"
	return make_status(needs, working, unread, has_done, active_tool)
end

--- Roll up status from a node's own status and its child statuses (highest priority wins).
function M.rollup_status(own, child_statuses)
	local needs = own and own.needs or 0
	local working = own and own.working or 0
	local unread = own and own.unread == true or false
	local has_done = own and (own.state == "done" or own.rank >= M.STATUS_RANK.done) or false
	local active_tool = own and own.active_tool or nil

	for _, cs in ipairs(child_statuses or {}) do
		needs = needs + (cs.needs or 0)
		working = working + (cs.working or 0)
		if cs.unread then
			unread = true
		end
		if cs.state == "done" or (cs.rank or 0) >= M.STATUS_RANK.done then
			has_done = true
		end
		if not active_tool and cs.active_tool then
			active_tool = cs.active_tool
		end
	end

	return make_status(needs, working, unread, has_done, active_tool)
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
			direct_status[id] = M.evaluate_worktree_status(wt, live_agents, bneeds)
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
	local under_repo_root = {}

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
				under_repo_root[id] = true
			end
		end
	end

	-- Helper: does subtree rooted at wt_id contain current_wt_id?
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

	-- Aggregate global totals for the top "All" node
	local all_child_stats = {}
	for _, bwt in ipairs(bot_roots) do
		table.insert(all_child_stats, get_rolled(bwt))
	end
	for _, rname in ipairs(repo_order) do
		for _, rwt in ipairs(repo_groups[rname]) do
			table.insert(all_child_stats, get_rolled(rwt))
		end
	end
	-- Include needs-you counts for any bots that didn't have a workspace row in wts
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
	local global_status = M.rollup_status(make_status(extra_needs, 0, false, false, nil), all_child_stats)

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
				local next_guide = guide_prefix .. (is_last and "   " or "│  ")
				local grandkids = children[cid] or {}
				local row_id = "wt:" .. cid
				local st = get_rolled(child)
				local col = #grandkids > 0 and is_collapsed(row_id, false) or false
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
			label = string.format("PINNED (%d)", #pinned),
			depth = 0,
			prefix = "",
			has_children = true,
			collapsed = sec_col,
			status = make_status(0, 0, false, false, nil),
		})
		if not sec_col then
			for _, pwt in ipairs(pinned) do
				local pid = cli.wt_id(pwt)
				local is_bot = is_bot_root(pwt)
				table.insert(rows, {
					id = "pin:" .. pid,
					kind = is_bot and "bot" or "worktree",
					label = wt_display_name(pwt),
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
			label = string.format("BOTS (%d)", #bot_roots),
			depth = 0,
			prefix = "",
			has_children = true,
			collapsed = sec_col,
			status = make_status(0, 0, false, false, nil),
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
					prefix = "",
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

	-- 4. WORKSPACES section (grouped by repo)
	if #repo_order > 0 then
		local repo_status = {}
		local repo_has_current = {}
		local repo_all_wts = {}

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

		for _, rname in ipairs(repo_order) do
			local stats = {}
			local flat = {}
			local seen = {}
			local has_cur = false
			for _, rwt in ipairs(repo_groups[rname]) do
				table.insert(stats, get_rolled(rwt))
				collect_subtree_wts(rwt, flat, seen)
				if subtree_contains(cli.wt_id(rwt), current_wt_id) then
					has_cur = true
				end
			end
			repo_status[rname] = M.rollup_status(nil, stats)
			repo_has_current[rname] = has_cur
			repo_all_wts[rname] = flat
		end

		table.sort(repo_order, function(a, b)
			local sa = repo_status[a]
			local sb = repo_status[b]
			if (sa.needs or 0) ~= (sb.needs or 0) then
				return (sa.needs or 0) > (sb.needs or 0)
			end
			if (sa.working or 0) ~= (sb.working or 0) then
				return (sa.working or 0) > (sb.working or 0)
			end
			if (sa.unread == true) ~= (sb.unread == true) then
				return sa.unread == true
			end
			if repo_has_current[a] ~= repo_has_current[b] then
				return repo_has_current[a]
			end
			return a:lower() < b:lower()
		end)

		local sec_id = "sec:workspaces"
		local sec_col = is_collapsed(sec_id, false)
		table.insert(rows, {
			id = sec_id,
			kind = "section",
			label = string.format("WORKSPACES (%d)", #repo_order),
			depth = 0,
			prefix = "",
			has_children = true,
			collapsed = sec_col,
			status = make_status(0, 0, false, false, nil),
		})
		if not sec_col then
			for _, rname in ipairs(repo_order) do
				local row_id = "repo:" .. rname
				local rst = repo_status[rname]
				local rwts = repo_groups[rname]
				local default_col = not (
					#repo_order <= 4
					or repo_has_current[rname]
					or rst.state == "needs_you"
					or rst.state == "working"
				)
				local col = is_collapsed(row_id, default_col)
				table.insert(rows, {
					id = row_id,
					kind = "repo",
					label = rname,
					depth = 1,
					prefix = "",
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
							local next_guide = "  " .. (is_last and "   " or "│  ")
							local kids = children[rid] or {}
							local wt_row_id = "wt:" .. rid
							local wt_col = #kids > 0 and is_collapsed(wt_row_id, false) or false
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
	end

	return rows, global_status
end

--- Create a fresh live-event state container (shared across hub + statusline).
function M.new_live_state()
	return {
		agents = {}, -- [workspace_id] = { [paneKey] = { state, title, sessionId, updatedAt } }
		active_gui_ws_id = nil,
		push_connected = false,
		last_event_at = nil,
	}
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
			updatedAt = evt.receivedAt or vim.uv.now(),
		}
		for _, ws_id in ipairs(ws_ids) do
			live.agents[ws_id] = live.agents[ws_id] or {}
			live.agents[ws_id][pane_key] = entry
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
	local needs = 0
	local working = 0
	for _, panes in pairs(live.agents) do
		for pane_key, info in pairs(panes) do
			if not seen_panes[pane_key] then
				seen_panes[pane_key] = true
				local st = normalize_agent_state(type(info) == "table" and info.state or info)
				if st == "needs_you" then
					needs = needs + 1
				elseif st == "working" then
					working = working + 1
				end
			end
		end
	end
	return { needs = needs, working = working }
end

return M
