local cache = require("orca.cache")

local M = {}

local SKILL_TTL = 60
local FILE_TTL = 30
local MAX_FILES = 1500

--- Return ordered candidate skill directories (project-local first, then user/agent global dirs).
function M.skill_dirs(cwd)
	local dirs = {}
	local seen = {}
	local function add(p)
		if type(p) ~= "string" or p == "" then
			return
		end
		local norm = p:gsub("/+$", "")
		if norm ~= "" and not seen[norm] then
			seen[norm] = true
			table.insert(dirs, norm)
		end
	end

	if type(cwd) == "string" and cwd ~= "" then
		local root = cwd:gsub("/+$", "")
		add(root .. "/.claude/skills")
		add(root .. "/.agents/skills")
		add(root .. "/.codex/skills")
	end

	local home = vim.uv.os_homedir() or ""
	if home ~= "" then
		add(home .. "/.claude/skills")
		add(home .. "/.codex/skills")
		add(home .. "/.agents/skills")
		add(home .. "/Library/Application Support/orca/antigravity-agy-chat/skills")
		add(home .. "/Library/Application Support/orca/antigravity-agy-chat/config/skills")
		add(home .. "/Library/Application Support/orca/skills")
		add(home .. "/.config/orca/skills")
	end

	return dirs
end

--- Fast synchronous discovery of installed skills via `vim.uv.fs_scandir` (deduplicated by name).
---@param cwd string|nil
---@param custom_dirs string[]|nil Optional explicit dir list (used in tests)
---@return table[]
function M.collect_skills(cwd, custom_dirs)
	local dirs = custom_dirs or M.skill_dirs(cwd)
	local out = {}
	local seen = {}

	for idx, dir in ipairs(dirs) do
		local handle = vim.uv.fs_scandir(dir)
		if handle then
			local is_local = type(cwd) == "string" and cwd ~= "" and vim.startswith(dir, cwd:gsub("/+$", "") .. "/")
			local source = is_local and "project"
				or (dir:find("/%.claude/", 1) and "claude")
				or (dir:find("/%.codex/", 1) and "codex")
				or (dir:find("/%.agents/", 1) and "agents")
				or (dir:find("/orca/", 1) and "orca")
				or ("dir" .. tostring(idx))
			while true do
				local name, ftype = vim.uv.fs_scandir_next(handle)
				if not name then
					break
				end
				if not vim.startswith(name, ".") and not seen[name] then
					local full = dir .. "/" .. name
					local is_dir = ftype == "directory"
					if not is_dir and (ftype == "link" or ftype == nil) then
						local st = vim.uv.fs_stat(full)
						is_dir = st ~= nil and st.type == "directory"
					end
					if is_dir then
						seen[name] = true
						table.insert(out, {
							kind = "skill",
							icon = "⚡",
							tag = "skill",
							name = name,
							label = name,
							detail = source .. " skill",
							insert_text = "@" .. name,
							slash_text = "/" .. name,
							path = full .. "/SKILL.md",
						})
					end
				end
			end
		end
	end

	table.sort(out, function(a, b)
		return a.name < b.name
	end)
	return out
end

--- Collect cached bot items from `orca.cache` (0ms, zero CLI spawn).
function M.collect_cached_items()
	local out = {}
	local seen = {}
	-- Check any cached item lists via `orca.items` or direct cache inspection if needed
	local ok_hub, hub_mod = pcall(require, "orca.hub")
	if ok_hub and hub_mod and type(hub_mod.get_cached_items) == "function" then
		for _, it in ipairs(hub_mod.get_cached_items() or {}) do
			if type(it) == "table" and tonumber(it.number) and not seen[it.number] then
				seen[it.number] = true
				local title = tostring(it.title or ("Item #" .. tostring(it.number)))
				table.insert(out, {
					kind = "item",
					icon = "📋",
					tag = "#" .. tostring(it.number),
					name = "item:" .. tostring(it.number),
					label = string.format("#%d %s", it.number, title),
					detail = (it._botName or (it.owner and it.owner.name) or "item") .. " · " .. tostring(it.status or ""),
					insert_text = string.format("[%s](item:%d)", title:gsub("[%[%]]", ""), it.number),
				})
			end
		end
	end
	return out
end

--- Async file list for `cwd` (cached 30s; uses `git ls-files`, falling back to shallow `fs_scandir`).
function M.collect_files(cwd, cb, opts)
	opts = opts or {}
	if type(cwd) ~= "string" or cwd == "" or not vim.uv.fs_stat(cwd) then
		cb({})
		return
	end
	local norm = cwd:gsub("/+$", "")
	local key = "mentions:files:" .. norm
	cache.fetch(key, {
		ttl = FILE_TTL,
		force = opts.force == true,
	}, function(done)
		local function build_entries(rel_paths)
			local out = {}
			local seen = {}
			for _, rel in ipairs(rel_paths) do
				if rel ~= "" and not seen[rel] then
					seen[rel] = true
					local ext = (rel:match("%.([%w]+)$") or ""):lower()
					local is_doc = ext == "md" or ext == "markdown" or ext == "txt"
					table.insert(out, {
						kind = "file",
						icon = is_doc and "📝" or "📄",
						tag = is_doc and "doc" or "file",
						name = rel,
						label = rel,
						detail = vim.fs.basename(rel),
						insert_text = "@" .. rel,
						path = norm .. "/" .. rel,
					})
					if #out >= MAX_FILES then
						break
					end
				end
			end
			done(out, nil)
		end

		vim.system(
			{ "git", "-C", norm, "ls-files", "--cached", "--others", "--exclude-standard" },
			{ text = true, timeout = 3000 },
			function(res)
				vim.schedule(function()
					if res.code == 0 and type(res.stdout) == "string" and vim.trim(res.stdout) ~= "" then
						local rels = vim.split(res.stdout, "\n", { plain = true, trimempty = true })
						build_entries(rels)
						return
					end
					-- Non-git folder (e.g. Orca bot home folder): fast 2-level scan
					local rels = {}
					local function scan(dir, prefix, depth)
						if depth > 2 or #rels >= 400 then
							return
						end
						local h = vim.uv.fs_scandir(dir)
						if not h then
							return
						end
						while #rels < 400 do
							local name, ftype = vim.uv.fs_scandir_next(h)
							if not name then
								break
							end
							if not vim.startswith(name, ".") and name ~= "node_modules" and name ~= "__pycache__" then
								local rel = prefix ~= "" and (prefix .. "/" .. name) or name
								if ftype == "file" then
									table.insert(rels, rel)
								elseif ftype == "directory" then
									scan(dir .. "/" .. name, rel, depth + 1)
								end
							end
						end
					end
					scan(norm, "", 0)
					table.sort(rels)
					build_entries(rels)
				end)
			end
		)
	end, function(entries)
		cb(type(entries) == "table" and entries or {})
	end)
end

--- Insert `text` into `buf` at `opts.pos` (or current cursor of `win`) and resume Insert mode.
function M.insert_at_cursor(buf, win, text, resume_insert, opts)
	opts = opts or {}
	if not (buf and vim.api.nvim_buf_is_valid(buf) and win and vim.api.nvim_win_is_valid(win)) then
		return false
	end
	vim.api.nvim_set_current_win(win)
	local pos = type(opts.pos) == "table" and opts.pos or vim.api.nvim_win_get_cursor(win)
	local row = math.max(1, math.min(tonumber(pos[1]) or 1, vim.api.nvim_buf_line_count(buf)))
	local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
	local col = math.max(0, math.min(tonumber(pos[2]) or #line, #line))
	local before = line:sub(1, col)
	local after = line:sub(col + 1)
	local inserted = text
	-- Add a trailing space when inserting a mention unless disabled or already followed by space
	if opts.trailing_space ~= false and not vim.endswith(inserted, " ") and not vim.startswith(after, " ") then
		inserted = inserted .. " "
	end
	vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { before .. inserted .. after })
	local new_col = col + #inserted
	pcall(vim.api.nvim_win_set_cursor, win, { row, math.min(new_col, math.max(0, #(before .. inserted .. after))) })
	if resume_insert ~= false and #vim.api.nvim_list_uis() > 0 then
		vim.schedule(function()
			if vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
				local cur_line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
				if new_col >= #cur_line then
					vim.cmd("startinsert!")
				else
					pcall(vim.api.nvim_win_set_cursor, win, { row, new_col })
					vim.cmd("startinsert")
				end
			end
		end)
	end
	return true
end

--- True when typing `@` at `col` (0-based) on `line` should open the mention picker
--- (at start of line or after whitespace; never inside emails like `user@example.com`).
function M.should_trigger_at(line, col)
	if type(line) ~= "string" then
		return true
	end
	local c = math.max(0, math.min(tonumber(col) or 0, #line))
	if c == 0 then
		return true
	end
	local prev = line:sub(c, c)
	return prev:match("[%s%(%[%{,]") ~= nil
end

--- Open the fuzzy `@` mention picker (files, skills, and cached Orca bot items) and insert the selection into `buf`/`win`.
function M.open_picker(buf, win, opts)
	opts = opts or {}
	local cwd = (type(opts.get_cwd) == "function" and opts.get_cwd()) or opts.cwd or vim.uv.cwd() or ""
	local fallback_literal = opts.fallback_literal -- e.g. "@" if cancelled from Insert `@`
	local resume_insert = opts.resume_insert ~= false

	local skills = cache.get("mentions:skills:" .. cwd)
	if not skills then
		skills = M.collect_skills(cwd)
		cache.set("mentions:skills:" .. cwd, skills)
	end
	local items = M.collect_cached_items()

	local function show_picker(files)
		if not (buf and vim.api.nvim_buf_is_valid(buf) and win and vim.api.nvim_win_is_valid(win)) then
			return
		end
		local all = {}
		for _, f in ipairs(files or {}) do
			table.insert(all, f)
		end
		for _, s in ipairs(skills or {}) do
			table.insert(all, s)
		end
		for _, it in ipairs(items or {}) do
			table.insert(all, it)
		end

		local confirmed = false
		local insert_opts = { pos = opts.pos }
		local function finish_insert(text)
			confirmed = true
			M.insert_at_cursor(buf, win, text, resume_insert, insert_opts)
		end
		local function on_cancel()
			if confirmed then
				return
			end
			if type(fallback_literal) == "string" and fallback_literal ~= "" then
				M.insert_at_cursor(buf, win, fallback_literal, resume_insert, {
					pos = opts.pos,
					trailing_space = false,
				})
			elseif resume_insert and vim.api.nvim_win_is_valid(win) and #vim.api.nvim_list_uis() > 0 then
				vim.schedule(function()
					if vim.api.nvim_win_is_valid(win) then
						vim.api.nvim_set_current_win(win)
						vim.cmd("startinsert")
					end
				end)
			end
		end

		local has_snacks, snacks = pcall(require, "snacks")
		if has_snacks and snacks.picker then
			local picker_items = {}
			for _, entry in ipairs(all) do
				table.insert(picker_items, {
					text = table.concat({ entry.tag, entry.label, entry.detail or "" }, " "),
					entry = entry,
				})
			end
			snacks.picker.pick({
				title = string.format("@ Mention (%d files · %d skills · %d items) · <CR> insert · <C-l> /skill", #(files or {}), #(skills or {}), #(items or {})),
				items = picker_items,
				format = function(p)
					local e = p.entry
					local tag_hl = e.kind == "skill" and "Special"
						or (e.kind == "item" and "DiagnosticWarn" or "DiagnosticInfo")
					return {
						{ e.icon .. " ", tag_hl },
						{ string.format("%-6s ", e.tag), tag_hl },
						{ e.label .. "  ", "Normal" },
						{ e.detail or "", "Comment" },
					}
				end,
				confirm = function(picker, chosen)
					picker:close()
					if chosen and chosen.entry then
						finish_insert(chosen.entry.insert_text)
					else
						on_cancel()
					end
				end,
				actions = {
					insert_slash = function(picker, chosen)
						picker:close()
						if chosen and chosen.entry then
							finish_insert(chosen.entry.slash_text or chosen.entry.insert_text)
						else
							on_cancel()
						end
					end,
				},
				win = {
					input = {
						keys = {
							["<C-l>"] = { "insert_slash", mode = { "i", "n" } },
						},
					},
				},
				on_close = function()
					vim.schedule(on_cancel)
				end,
			})
			return
		end

		vim.ui.select(all, {
			prompt = "@ Mention (file / skill / item):",
			format_item = function(e)
				return string.format("%s [%s] %s — %s", e.icon, e.tag, e.label, e.detail or "")
			end,
		}, function(choice)
			if choice then
				finish_insert(choice.insert_text)
			else
				on_cancel()
			end
		end)
	end

	M.collect_files(cwd, show_picker)
end

return M
