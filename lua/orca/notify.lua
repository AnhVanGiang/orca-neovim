local cli = require("orca.cli")
local cache = require("orca.cache")

local M = {}

local DEFAULT_OPTS = {
	enabled = true,
	on_needs_you = true,
	on_done = true,
	only_outside_hub = false,
	cooldown_ms = 3000,
}

local cfg = vim.deepcopy(DEFAULT_OPTS)
local last_sent = {} -- [pane_key .. ":" .. state] = timestamp_ms

function M.setup(opts)
	cfg = vim.tbl_deep_extend("force", vim.deepcopy(DEFAULT_OPTS), opts or {})
end

function M.reset()
	last_sent = {}
end

local function normalize(state)
	if type(state) ~= "string" then
		return nil
	end
	local s = state:lower()
	if s == "blocked" or s == "waiting" or s == "needs-you" or s == "needs_you" then
		return "needs_you"
	end
	if s == "working" or s == "running" then
		return "working"
	end
	if s == "done" or s == "completed" then
		return "done"
	end
	return nil
end

local function resolve_workspace_label(evt)
	local target_ids = {}
	if type(evt.workspaceId) == "string" and evt.workspaceId ~= "" then
		target_ids[evt.workspaceId] = true
	end
	if type(evt.workspaceListId) == "string" and evt.workspaceListId ~= "" then
		target_ids[evt.workspaceListId] = true
	end
	local cached_wts = cache.get("workspaces")
	if type(cached_wts) == "table" then
		for _, wt in ipairs(cached_wts) do
			local id = cli.wt_id(wt)
			if target_ids[id] or (wt.worktreeInstanceId and target_ids[wt.worktreeInstanceId]) then
				local name = wt.displayName or wt.bot or cli.short_branch(wt.branch) or cli.repo_label(wt)
				local repo = (not cli.is_folder_workspace(wt)) and cli.repo_label(wt) or nil
				if repo and repo ~= "" and repo ~= name then
					return repo .. "/" .. name
				end
				return name
			end
		end
	end
	return nil
end

--- Emit an in-editor Neovim notification toast on meaningful agent state transitions.
--- Returns true when a notification was emitted, false when suppressed.
function M.on_agent_event(evt, prev_state, ctx)
	if not cfg.enabled or type(evt) ~= "table" or evt.type ~= "agent.status.changed" then
		return false
	end
	ctx = ctx or {}
	if cfg.only_outside_hub and ctx.hub_visible then
		return false
	end

	local next_st = normalize(evt.state)
	local prev_st = normalize(prev_state)
	if not next_st or next_st == prev_st then
		return false
	end

	local level = nil
	local prefix = nil
	if next_st == "needs_you" and cfg.on_needs_you ~= false then
		level = vim.log.levels.WARN
		prefix = "! Needs you"
	elseif next_st == "done" and cfg.on_done ~= false and prev_st == "working" then
		level = vim.log.levels.INFO
		prefix = "✓ Agent done"
	else
		return false
	end

	local pane_key = (type(evt.paneKey) == "string" and evt.paneKey ~= "") and evt.paneKey
		or (type(evt.sessionId) == "string" and evt.sessionId ~= "") and evt.sessionId
		or (type(evt.workspaceId) == "string" and evt.workspaceId ~= "") and evt.workspaceId
		or "agent"
	local dedup_key = pane_key .. ":" .. next_st
	local now = vim.uv.now()
	local cooldown = tonumber(cfg.cooldown_ms) or 3000
	if last_sent[dedup_key] and (now - last_sent[dedup_key]) < cooldown then
		return false
	end
	last_sent[dedup_key] = now

	local ws_label = ctx.workspace_label or resolve_workspace_label(evt)
	local title = (type(evt.title) == "string" and vim.trim(evt.title) ~= "") and vim.trim(evt.title) or nil
	local detail_parts = {}
	if ws_label and ws_label ~= "" then
		table.insert(detail_parts, ws_label)
	end
	if title and title ~= ws_label then
		table.insert(detail_parts, title)
	end
	local msg = #detail_parts > 0 and (prefix .. " · " .. table.concat(detail_parts, " — ")) or prefix

	vim.notify(msg, level, { title = "Orca" })
	return true
end

--- Fire a sample in-editor toast to preview notifications immediately (`:OrcaNotifyTest [needs_you|done]`).
function M.test(kind)
	local target = (type(kind) == "string" and kind ~= "") and kind:lower() or "needs_you"
	M.reset()
	if target == "done" then
		return M.on_agent_event({
			type = "agent.status.changed",
			workspaceId = "test-ws",
			paneKey = "test-pane",
			state = "done",
			title = "Sample agent task",
		}, "working", { workspace_label = "demo-workspace" })
	end
	return M.on_agent_event({
		type = "agent.status.changed",
		workspaceId = "test-ws",
		paneKey = "test-pane",
		state = "blocked",
		title = "Waiting for your approval",
	}, "working", { workspace_label = "demo-workspace" })
end

return M
