local cli = require("orca.cli")
local cache = require("orca.cache")

local M = {}

local function format_ts(ms)
	if type(ms) ~= "number" or ms <= 0 then
		return ""
	end
	return os.date("%Y-%m-%d %H:%M", math.floor(ms / 1000))
end

function M.format_schedule(auto)
	if type(auto.rrule) == "string" and auto.rrule ~= "" then
		return auto.rrule
	end
	if type(auto.once) == "table" and type(auto.once.by) == "number" then
		return "once by " .. format_ts(auto.once.by)
	end
	if type(auto.nextRunAt) == "number" then
		return "next " .. format_ts(auto.nextRunAt)
	end
	return "manual/event"
end

local function read_bot_files(bot_path)
	local files = {}
	local facts = {}
	if type(bot_path) ~= "string" or bot_path == "" or not vim.uv.fs_stat(bot_path) then
		return files, facts
	end

	for _, name in ipairs({ "SOUL.md", "MEMORY.md" }) do
		local full = bot_path .. "/" .. name
		if vim.uv.fs_stat(full) then
			table.insert(files, { label = name, path = full })
		end
	end

	local mem_dir = bot_path .. "/memory"
	local st = vim.uv.fs_stat(mem_dir)
	if st and st.type == "directory" then
		local mem_files = {}
		for entry, ftype in vim.fs.dir(mem_dir) do
			if ftype == "file" and entry:match("%.md$") then
				table.insert(mem_files, entry)
			end
		end
		table.sort(mem_files)
		for _, entry in ipairs(mem_files) do
			table.insert(files, { label = "memory/" .. entry, path = mem_dir .. "/" .. entry })
		end
	end

	local mem_file = bot_path .. "/MEMORY.md"
	if vim.uv.fs_stat(mem_file) then
		local ok, lines = pcall(vim.fn.readfile, mem_file)
		if ok and type(lines) == "table" then
			for lnum, line in ipairs(lines) do
				local fact = line:match("^%s*%-%s+(.+)$")
				if fact and vim.trim(fact) ~= "" then
					table.insert(facts, { text = vim.trim(fact), raw = line, lnum = lnum, path = mem_file })
				end
			end
		end
	end

	return files, facts
end

local function read_bot_id(bot_path)
	if type(bot_path) ~= "string" or bot_path == "" then
		return nil
	end
	local path = bot_path .. "/bot.json"
	if not vim.uv.fs_stat(path) then
		return nil
	end
	local ok, lines = pcall(vim.fn.readfile, path)
	if not ok or type(lines) ~= "table" then
		return nil
	end
	local dec_ok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
	if dec_ok and type(data) == "table" and type(data.id) == "string" then
		return data.id
	end
	return nil
end

--- Load a bot's Soul/Memory files, memory facts, automations, and MCP tools (with shared SWR cache).
function M.load_overview(opts, cb)
	local bot_name = opts.bot_name
	local bot_path = opts.bot_path
	local workspace_id = opts.workspace_id
	local auto_scope = opts.auto_scope or "bot"
	local bot_id = read_bot_id(bot_path)
	local key = "bot:overview:" .. (bot_name or "none") .. ":" .. auto_scope .. ":" .. (bot_path or "")

	cache.fetch(key, {
		bucket = "bot",
		force = opts.force,
		swr = opts.swr,
		on_refresh = opts.on_refresh,
	}, function(done)
		local files, facts = read_bot_files(bot_path)
		local result = {
			files = files,
			facts = facts,
			automations = {},
			tools = nil,
		}

		local pending = bot_name and 2 or 1
		local function finish_one()
			pending = pending - 1
			if pending == 0 then
				done(result, nil)
			end
		end

		cli.run({ "automations", "list", "--json" }, function(res)
			local raw = (res and (res.automations or res)) or {}
			if type(raw) == "table" then
				for _, a in ipairs(raw) do
					if type(a) == "table" then
						local belongs = auto_scope == "all"
							or (workspace_id and a.workspaceId == workspace_id)
							or (bot_id and type(a.bot) == "table" and a.bot.botId == bot_id)
						if belongs then
							table.insert(result.automations, a)
						end
					end
				end
				table.sort(result.automations, function(a, b)
					if (a.enabled ~= false) ~= (b.enabled ~= false) then
						return a.enabled ~= false
					end
					return (a.updatedAt or 0) > (b.updatedAt or 0)
				end)
			end
			finish_one()
		end, { silent = opts.silent })

		if bot_name then
			cli.run({ "bot", "tools", "--bot", bot_name, "--json" }, function(res)
				result.tools = res
				finish_one()
			end, { silent = opts.silent })
		end
	end, function(data)
		cb(data)
	end)
end

function M.forget_fact(bot_name, fact_text, on_done)
	if not bot_name or bot_name == "" then
		cli.notify("No bot resolved for memory forget", vim.log.levels.WARN)
		return
	end
	local preview = fact_text:sub(1, 90) .. (#fact_text > 90 and "..." or "")
	vim.ui.select({ "Forget this fact", "Cancel" }, {
		prompt = "Forget memory fact? " .. preview,
	}, function(choice)
		if choice ~= "Forget this fact" then
			return
		end
		cli.run({ "bot", "memory", "forget", "--fact", fact_text, "--bot", bot_name, "--json" }, function(_, err)
			if err then
				cli.notify("Failed to forget memory fact: " .. err, vim.log.levels.ERROR)
				return
			end
			cache.invalidate("bot:")
			cli.notify("Forgot memory fact from " .. bot_name, vim.log.levels.INFO)
			if on_done then
				on_done()
			end
		end)
	end)
end

function M.run_automation(auto, on_done)
	vim.ui.select({ "Run now", "Cancel" }, {
		prompt = "Run automation '" .. (auto.name or auto.id) .. "' now?",
	}, function(choice)
		if choice ~= "Run now" then
			return
		end
		cli.run({ "automations", "run", auto.id, "--json" }, function(_, err)
			if err then
				cli.notify("Failed to run automation: " .. err, vim.log.levels.ERROR)
				return
			end
			cache.invalidate("bot:")
			cli.notify("Triggered automation: " .. (auto.name or auto.id), vim.log.levels.INFO)
			if on_done then
				on_done()
			end
		end)
	end)
end

function M.toggle_automation(auto, on_done)
	local next_flag = auto.enabled == false and "--enabled" or "--disabled"
	cli.run({ "automations", "edit", auto.id, next_flag, "--json" }, function(_, err)
		if err then
			cli.notify("Failed to update automation: " .. err, vim.log.levels.ERROR)
			return
		end
		cache.invalidate("bot:")
		cli.notify(
			string.format("%s automation: %s", next_flag == "--enabled" and "Enabled" or "Disabled", auto.name or auto.id),
			vim.log.levels.INFO
		)
		if on_done then
			on_done()
		end
	end)
end

function M.remove_automation(auto, on_done)
	vim.ui.select({ "Delete automation & history", "Cancel" }, {
		prompt = "Remove automation '" .. (auto.name or auto.id) .. "'?",
	}, function(choice)
		if choice ~= "Delete automation & history" then
			return
		end
		cli.run({ "automations", "remove", auto.id, "--json" }, function(_, err)
			if err then
				cli.notify("Failed to remove automation: " .. err, vim.log.levels.ERROR)
				return
			end
			cache.invalidate("bot:")
			cli.notify("Removed automation: " .. (auto.name or auto.id), vim.log.levels.INFO)
			if on_done then
				on_done()
			end
		end)
	end)
end

function M.open_automation_detail(auto, on_changed)
	cli.run({ "automations", "runs", "--id", auto.id, "--limit", "8", "--json" }, function(res)
		local lines = {
			"# " .. (auto.name or auto.id),
			"",
			"- **ID:** `" .. (auto.id or "") .. "`",
			"- **Status:** " .. (auto.enabled == false and "`disabled`" or "`enabled`"),
			"- **Schedule:** `" .. M.format_schedule(auto) .. "`",
			"- **Agent:** `" .. (auto.agentId or "bot") .. "`"
				.. (auto.timezone and (" · TZ `" .. auto.timezone .. "`") or ""),
		}
		if type(auto.prompt) == "string" and auto.prompt ~= "" then
			table.insert(lines, "")
			table.insert(lines, "## Prompt")
			table.insert(lines, "")
			for _, l in ipairs(vim.split(auto.prompt, "\n", { plain = true })) do
				table.insert(lines, l)
			end
		end

		local runs = (res and (res.runs or res)) or {}
		if type(runs) == "table" and #runs > 0 then
			table.insert(lines, "")
			table.insert(lines, "## Recent runs")
			for _, r in ipairs(runs) do
				if type(r) == "table" then
					local ts = format_ts(r.startedAt or r.createdAt or r.queuedAt)
					local st = r.status or r.state or "unknown"
					local summary = r.summary or r.error or ""
					table.insert(
						lines,
						string.format("- **%s** `%s` %s", ts ~= "" and ts or (r.id or "run"), st, tostring(summary):sub(1, 140))
					)
				end
			end
		end

		local buf, _, close = cli.open_float({
			lines = lines,
			title = "Automation · " .. (auto.name or auto.id),
			footer = "p: run now · t: toggle enabled · x: remove · q: close",
			ft = "markdown",
		})
		local map_opts = { buffer = buf, nowait = true, silent = true }
		vim.keymap.set("n", "p", function()
			close()
			M.run_automation(auto, on_changed)
		end, map_opts)
		vim.keymap.set("n", "t", function()
			close()
			M.toggle_automation(auto, on_changed)
		end, map_opts)
		vim.keymap.set("n", "x", function()
			close()
			M.remove_automation(auto, on_changed)
		end, map_opts)
	end)
end

return M
