local cli = require("orca.cli")

local M = {}

local store_path = nil
local loaded = false
local state = {
	seen_at = {}, -- [ws_id] = epoch_ms
	unseen_at = {}, -- [ws_id] = epoch_ms
}

local function now_ms()
	return os.time() * 1000
end

local function to_epoch_ms(ts)
	if type(ts) ~= "number" or ts <= 0 then
		return 0
	end
	if ts >= 1e9 and ts < 1e11 then
		return ts * 1000
	end
	return ts
end

local function default_store_path()
	local base = vim.fn.stdpath("state")
	return base .. "/orca-neovim/seen.json"
end

local function get_store_path()
	return store_path or default_store_path()
end

local function ensure_loaded()
	if loaded then
		return
	end
	loaded = true
	state = { seen_at = {}, unseen_at = {} }
	local path = get_store_path()
	local f = io.open(path, "r")
	if not f then
		return
	end
	local content = f:read("*a")
	f:close()
	if type(content) ~= "string" or content == "" then
		return
	end
	local ok, decoded = pcall(vim.json.decode, content)
	if ok and type(decoded) == "table" then
		if type(decoded.seen_at) == "table" then
			state.seen_at = decoded.seen_at
		end
		if type(decoded.unseen_at) == "table" then
			state.unseen_at = decoded.unseen_at
		end
	end
end

local function save()
	local path = get_store_path()
	local dir = vim.fs.dirname(path)
	if dir and dir ~= "" then
		pcall(vim.fn.mkdir, dir, "p")
	end
	local ok, encoded = pcall(vim.json.encode, state)
	if not ok or type(encoded) ~= "string" then
		return
	end
	local f = io.open(path, "w")
	if not f then
		return
	end
	f:write(encoded)
	f:close()
end

local function resolve_id(wt_or_id)
	if type(wt_or_id) == "string" then
		return wt_or_id
	end
	if type(wt_or_id) == "table" then
		local id = cli.wt_id(wt_or_id)
		if id ~= "" then
			return id
		end
		return wt_or_id.worktreeId or wt_or_id.id or wt_or_id.worktreeInstanceId or ""
	end
	return ""
end

local function wt_activity_ms(wt)
	if type(wt) ~= "table" then
		return 0
	end
	local best = math.max(to_epoch_ms(wt.lastActivityAt), to_epoch_ms(wt.updatedAt))
	if type(wt.agents) == "table" then
		for _, ag in ipairs(wt.agents) do
			best = math.max(best, to_epoch_ms(ag.updatedAt))
		end
	end
	return best
end

--- Mark a workspace/bot as SEEN (clears bold unread indicator until newer activity arrives).
function M.mark_seen(wt_or_id, activity_ms)
	ensure_loaded()
	local id = resolve_id(wt_or_id)
	if id == "" then
		return false
	end
	local act = math.max(to_epoch_ms(activity_ms), wt_activity_ms(wt_or_id))
	local ts = math.max(now_ms(), act + 1)
	state.seen_at[id] = math.max(tonumber(state.seen_at[id]) or 0, ts)
	state.unseen_at[id] = nil
	save()
	return true
end

--- Mark a workspace/bot as UNSEEN (bold unread indicator with `●` / `new` until opened in Neovim).
function M.mark_unseen(wt_or_id, event_ms)
	ensure_loaded()
	local id = resolve_id(wt_or_id)
	if id == "" then
		return false
	end
	local prev_seen = tonumber(state.seen_at[id]) or 0
	local ts = math.max(now_ms(), to_epoch_ms(event_ms), prev_seen + 1)
	state.unseen_at[id] = ts
	save()
	return true
end

--- Toggle seen/unseen state for a workspace (like Slack/Discord "Mark as unread").
--- Returns `true` if now UNSEEN, `false` if now SEEN.
function M.toggle(wt_or_id, current_unseen)
	if current_unseen then
		M.mark_seen(wt_or_id)
		return false
	end
	M.mark_unseen(wt_or_id)
	return true
end

--- Compute whether a workspace should display as UNSEEN (bold unread) given Orca's unread flag
--- and the workspace's latest activity timestamp.
---@param wt_or_id table|string
---@param opts table|nil { orca_unread?: boolean, activity_ms?: number, recently_done?: boolean }
---@return boolean
function M.is_unseen(wt_or_id, opts)
	ensure_loaded()
	opts = opts or {}
	local id = resolve_id(wt_or_id)
	if id == "" then
		return opts.orca_unread == true
	end
	local seen_ts = tonumber(state.seen_at[id]) or 0
	local unseen_ts = tonumber(state.unseen_at[id]) or 0

	-- 1. Explicit unseen (agent finished while unfocused, or user pressed `u` to mark unread)
	if unseen_ts > seen_ts then
		return true
	end

	-- 2. Orca reports unread: suppress if Neovim already marked this workspace seen at/after its latest activity
	if opts.orca_unread == true then
		local act = math.max(to_epoch_ms(opts.activity_ms), wt_activity_ms(wt_or_id))
		if seen_ts > 0 and (act == 0 or seen_ts >= act) then
			return false
		end
		return true
	end

	return false
end

function M.get_seen_at(wt_or_id)
	ensure_loaded()
	local id = resolve_id(wt_or_id)
	return id ~= "" and (tonumber(state.seen_at[id]) or 0) or 0
end

--- Override storage path (used by headless tests so user state is never touched).
function M._set_store_path(path)
	store_path = path
	loaded = false
	state = { seen_at = {}, unseen_at = {} }
end

function M.reset()
	state = { seen_at = {}, unseen_at = {} }
	loaded = true
	save()
end

return M
