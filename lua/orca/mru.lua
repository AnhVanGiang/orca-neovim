local cli = require("orca.cli")

local M = {}

local store_path_override = nil
local loaded = false
local state = {
	visits = {}, -- [wt_id] = { count = number, last = epoch_sec, label = string, path = string }
	pinned = {}, -- [wt_id] = true
}

local function store_path()
	if store_path_override then
		return store_path_override
	end
	local base = vim.fn.stdpath("state")
	return base .. "/orca-neovim/mru.json"
end

function M._set_store_path(path)
	store_path_override = path
	loaded = false
	state = { visits = {}, pinned = {} }
end

function M.reset()
	loaded = true
	state = { visits = {}, pinned = {} }
end

local function ensure_loaded()
	if loaded then
		return
	end
	loaded = true
	local p = store_path()
	if not p or p == "" then
		return
	end
	local stat = vim.uv.fs_stat(p)
	if not stat or stat.type ~= "file" then
		return
	end
	local ok_read, raw_lines = pcall(vim.fn.readfile, p)
	if not ok_read or type(raw_lines) ~= "table" or #raw_lines == 0 then
		return
	end
	local ok_json, decoded = pcall(vim.json.decode, table.concat(raw_lines, "\n"))
	if not ok_json or type(decoded) ~= "table" then
		return
	end
	decoded = cli.strip_nil(decoded)
	state.visits = type(decoded.visits) == "table" and decoded.visits or {}
	state.pinned = type(decoded.pinned) == "table" and decoded.pinned or {}
end

local function save()
	local p = store_path()
	if not p or p == "" then
		return
	end
	local dir = vim.fs.dirname(p)
	if dir and dir ~= "" then
		pcall(vim.fn.mkdir, dir, "p")
	end
	local ok_enc, encoded = pcall(vim.json.encode, state)
	if not ok_enc or type(encoded) ~= "string" then
		return
	end
	pcall(vim.fn.writefile, { encoded }, p)
end

local function wt_key(wt_or_id)
	if type(wt_or_id) == "string" then
		return wt_or_id
	end
	if type(wt_or_id) == "table" then
		return cli.wt_id(wt_or_id)
	end
	return ""
end

--- Record a workspace visit (increments frequency & updates recency timestamp).
function M.record_visit(wt)
	ensure_loaded()
	local id = wt_key(wt)
	if id == "" then
		return
	end
	local prev = state.visits[id] or { count = 0, last = 0 }
	state.visits[id] = {
		count = (tonumber(prev.count) or 0) + 1,
		last = os.time(),
		label = type(wt) == "table" and (wt.displayName or wt.bot or cli.short_branch(wt.branch) or cli.repo_label(wt))
			or prev.label
			or "",
		path = type(wt) == "table" and wt.path or prev.path or "",
	}
	save()
end

--- Toggle local Neovim favorite pin on a workspace (pinned workspaces always occupy top slots).
function M.toggle_pin(wt)
	ensure_loaded()
	local id = wt_key(wt)
	if id == "" then
		return false
	end
	local next_val = not (state.pinned[id] == true)
	if next_val then
		state.pinned[id] = true
		if not state.visits[id] then
			state.visits[id] = {
				count = 1,
				last = os.time(),
				label = type(wt) == "table" and (wt.displayName or wt.bot or cli.repo_label(wt)) or "",
				path = type(wt) == "table" and wt.path or "",
			}
		end
	else
		state.pinned[id] = nil
	end
	save()
	return next_val
end

function M.is_pinned(wt_or_id)
	ensure_loaded()
	local id = wt_key(wt_or_id)
	return id ~= "" and state.pinned[id] == true
end

--- Compute frecency score: pinned workspaces always outrank unpinned; frequency + exponential recency decay break ties.
function M.score(wt_or_id, now_sec)
	ensure_loaded()
	local id = wt_key(wt_or_id)
	if id == "" then
		return 0
	end
	local is_pin = state.pinned[id] == true
	local v = state.visits[id]
	if not is_pin and not v then
		return 0
	end
	local count = v and (tonumber(v.count) or 0) or 0
	local last = v and (tonumber(v.last) or 0) or 0
	local age_hours = math.max(0, ((now_sec or os.time()) - last) / 3600)
	local recency_bonus = 100 / (1 + age_hours / 24)
	return (is_pin and 100000 or 0) + (count * 12) + recency_bonus
end

--- Return top `limit` (default 5) non-archived workspaces ordered by pinned + frecency score.
function M.top_workspaces(all_wts, limit, now_sec)
	ensure_loaded()
	local max_n = tonumber(limit) or 5
	if type(all_wts) ~= "table" or #all_wts == 0 or max_n <= 0 then
		return {}
	end
	local now = now_sec or os.time()
	local scored = {}
	for _, wt in ipairs(all_wts) do
		if not wt.isArchived then
			local id = cli.wt_id(wt)
			local s = M.score(id, now)
			if s > 0 then
				table.insert(scored, {
					wt = wt,
					id = id,
					score = s,
					pinned = state.pinned[id] == true,
				})
			end
		end
	end
	table.sort(scored, function(a, b)
		if a.score ~= b.score then
			return a.score > b.score
		end
		return tostring(a.id) < tostring(b.id)
	end)
	local out = {}
	for i = 1, math.min(max_n, #scored) do
		table.insert(out, scored[i].wt)
	end
	return out
end

--- Return slot index (1..limit) for each frequent workspace id: `{ [wt_id] = slot }`.
function M.slot_map(all_wts, limit, now_sec)
	local top = M.top_workspaces(all_wts, limit, now_sec)
	local map = {}
	for idx, wt in ipairs(top) do
		map[cli.wt_id(wt)] = idx
	end
	return map, top
end

return M
