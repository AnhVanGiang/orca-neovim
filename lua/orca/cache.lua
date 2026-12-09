-- Shared in-memory TTL + stale-while-revalidate + in-flight deduplication cache.
local M = {}

local DEFAULT_CONFIG = {
	enabled = true,
	ttl = {
		workspaces = 20,
		items = 20,
		mrs = 90,
		agents = 8,
		bot = 30,
		bot_list = 60,
		bot_chat = 60,
	},
}

local config = vim.deepcopy(DEFAULT_CONFIG)
local store = {}
local inflight = {}

local function now_sec()
	return vim.uv.hrtime() / 1e9
end

function M.configure(opts)
	config = vim.tbl_deep_extend("force", vim.deepcopy(DEFAULT_CONFIG), opts or {})
end

function M.is_enabled()
	return config.enabled ~= false
end

function M.ttl(bucket)
	if type(bucket) == "number" then
		return bucket
	end
	return (config.ttl and config.ttl[bucket]) or 20
end

function M.get(key)
	local entry = store[key]
	if not entry then
		return nil
	end
	return entry.value, entry.meta, now_sec() - entry.updated_at
end

function M.set(key, value, meta)
	store[key] = {
		value = value,
		meta = meta,
		updated_at = now_sec(),
	}
end

function M.age(key)
	local entry = store[key]
	if not entry then
		return nil
	end
	return math.max(0, now_sec() - entry.updated_at)
end

function M.format_age(sec)
	if type(sec) ~= "number" or sec < 0 then
		return ""
	end
	if sec < 2 then
		return "just now"
	elseif sec < 60 then
		return math.floor(sec) .. "s ago"
	elseif sec < 3600 then
		return math.floor(sec / 60) .. "m ago"
	end
	return math.floor(sec / 3600) .. "h ago"
end

function M.invalidate(key_or_prefix)
	if type(key_or_prefix) ~= "string" or key_or_prefix == "" then
		return
	end
	store[key_or_prefix] = nil
	for k in pairs(store) do
		if vim.startswith(k, key_or_prefix) then
			store[k] = nil
		end
	end
end

function M.clear()
	store = {}
	inflight = {}
end

function M.stats()
	local count = 0
	for _ in pairs(store) do
		count = count + 1
	end
	local active = 0
	for _ in pairs(inflight) do
		active = active + 1
	end
	return { entries = count, inflight = active }
end

local function start_fetch(key, fetcher, cb)
	if inflight[key] then
		if cb then
			table.insert(inflight[key], cb)
		end
		return
	end
	local waiters = {}
	if cb then
		table.insert(waiters, cb)
	end
	inflight[key] = waiters

	fetcher(function(val, err, meta)
		local cbs = inflight[key] or {}
		inflight[key] = nil
		if err == nil then
			M.set(key, val, meta)
		end
		for _, fn in ipairs(cbs) do
			fn(val, err, { cached = false, stale = false, age = 0, meta = meta })
		end
	end)
end

--- Fetch a resource with TTL caching, stale-while-revalidate, and in-flight deduplication.
--- `fetcher(done)` must call `done(value, err, meta)`.
--- `cb(value, err, info)` receives `info = { cached, stale, age, meta }`.
function M.fetch(key, opts, fetcher, cb)
	opts = opts or {}
	local force = opts.force == true
	local ttl = M.ttl(opts.ttl or opts.bucket)
	local swr = opts.swr ~= false

	if not M.is_enabled() then
		fetcher(function(val, err, meta)
			if cb then
				cb(val, err, { cached = false, stale = false, age = 0, meta = meta })
			end
		end)
		return
	end

	local entry = store[key]
	if not force and entry then
		local age = math.max(0, now_sec() - entry.updated_at)
		if age < ttl then
			if cb then
				cb(entry.value, nil, { cached = true, stale = false, age = age, meta = entry.meta })
			end
			return
		end
		if swr then
			if cb then
				cb(entry.value, nil, { cached = true, stale = true, age = age, meta = entry.meta })
			end
			start_fetch(key, fetcher, function(val, err, info)
				if err == nil and opts.on_refresh then
					opts.on_refresh(val, info)
				end
			end)
			return
		end
	end

	start_fetch(key, fetcher, cb)
end

return M
