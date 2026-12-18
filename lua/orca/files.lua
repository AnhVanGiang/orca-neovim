local cli = require("orca.cli")
local cache = require("orca.cache")
local mrs = require("orca.mrs")

local M = {}

local IGNORED_DIRS = {
	[".git"] = true,
	["node_modules"] = true,
	["__pycache__"] = true,
	[".venv"] = true,
	["venv"] = true,
	["dist"] = true,
	["build"] = true,
	[".next"] = true,
	["target"] = true,
}

local SKIP_EXTS = {
	pyc = true,
	pyo = true,
	sha = true,
	jsonl = true,
	lock = true,
	ds_store = true,
}

local DOC_MAP = {
	md = { kind = "doc", open = "nvim", badge = "MD", hl = "DiagnosticInfo" },
	markdown = { kind = "doc", open = "nvim", badge = "MD", hl = "DiagnosticInfo" },
	mdx = { kind = "doc", open = "nvim", badge = "MD", hl = "DiagnosticInfo" },
	html = { kind = "doc", open = "external", badge = "HTML", hl = "Special" },
	htm = { kind = "doc", open = "external", badge = "HTML", hl = "Special" },
	pdf = { kind = "doc", open = "external", badge = "PDF", hl = "DiagnosticWarn" },
	png = { kind = "doc", open = "external", badge = "IMG", hl = "DiagnosticOk" },
	jpg = { kind = "doc", open = "external", badge = "IMG", hl = "DiagnosticOk" },
	jpeg = { kind = "doc", open = "external", badge = "IMG", hl = "DiagnosticOk" },
	webp = { kind = "doc", open = "external", badge = "IMG", hl = "DiagnosticOk" },
	gif = { kind = "doc", open = "external", badge = "IMG", hl = "DiagnosticOk" },
	svg = { kind = "doc", open = "external", badge = "SVG", hl = "DiagnosticOk" },
	csv = { kind = "doc", open = "nvim", badge = "CSV", hl = "DiagnosticOk" },
	tsv = { kind = "doc", open = "nvim", badge = "TSV", hl = "DiagnosticOk" },
	txt = { kind = "doc", open = "nvim", badge = "TXT", hl = "Comment" },
	rst = { kind = "doc", open = "nvim", badge = "RST", hl = "Comment" },
	org = { kind = "doc", open = "nvim", badge = "ORG", hl = "DiagnosticInfo" },
}

local BINARY_EXTS = {
	pdf = true,
	png = true,
	jpg = true,
	jpeg = true,
	webp = true,
	gif = true,
}

local function ext_of(path)
	if type(path) ~= "string" then
		return ""
	end
	local base = vim.fs.basename(path)
	local ext = base:match("%.([^%.]+)$")
	return ext and ext:lower() or ""
end

--- Classify a file path into doc vs code, smart open target (`nvim` vs `external`), and badge metadata.
function M.classify_file(path)
	local ext = ext_of(path)
	local doc = DOC_MAP[ext]
	if doc then
		return {
			ext = ext,
			kind = doc.kind,
			is_doc = true,
			open_mode = doc.open,
			badge = doc.badge,
			hl = doc.hl,
			is_binary = BINARY_EXTS[ext] == true,
		}
	end
	local badge = ext ~= "" and ext:sub(1, 4):upper() or "FILE"
	return {
		ext = ext,
		kind = "code",
		is_doc = false,
		open_mode = "nvim",
		badge = badge,
		hl = "Comment",
		is_binary = BINARY_EXTS[ext] == true,
	}
end

function M.format_age(mtime_sec)
	if not mtime_sec or mtime_sec <= 0 then
		return ""
	end
	local diff = math.max(0, os.time() - mtime_sec)
	if diff < 60 then
		return diff .. "s"
	elseif diff < 3600 then
		return math.floor(diff / 60) .. "m"
	elseif diff < 86400 then
		return math.floor(diff / 3600) .. "h"
	end
	return math.floor(diff / 86400) .. "d"
end

local format_age = M.format_age

local function parse_numstat(stdout, map, mark_added_only_new)
	if type(stdout) ~= "string" or stdout == "" then
		return
	end
	for _, line in ipairs(vim.split(stdout, "\n", { plain = true, trimempty = true })) do
		local a, d, path = line:match("^(%S+)\t(%S+)\t(.+)$")
		if path then
			-- Handle rename syntax `a/{old => new}` cleanly
			path = path:gsub("{[^}]- => ([^}]+)}", "%1"):gsub(".* => ", "")
			local add = tonumber(a) or 0
			local del = tonumber(d) or 0
			local rec = map[path] or { path = path, add = 0, del = 0, is_new = false, dirty = false }
			rec.add = math.max(rec.add, add)
			rec.del = math.max(rec.del, del)
			if mark_added_only_new and add > 0 and del == 0 then
				rec.added_on_branch = true
			end
			map[path] = rec
		end
	end
end

local function count_file_lines(abs_path)
	local ok, lines = pcall(vim.fn.readfile, abs_path, "", 5000)
	if ok and type(lines) == "table" then
		return #lines
	end
	return 0
end

--- Parse `git status --porcelain -z -uall` NUL-delimited output safely (handles spaces, renames, unicode).
function M.parse_porcelain_z(stdout, map)
	map = map or {}
	if type(stdout) ~= "string" or stdout == "" then
		return map
	end
	local entries = vim.split(stdout, "\0", { plain = true })
	local i = 1
	while i <= #entries do
		local entry = entries[i]
		if entry ~= "" and #entry >= 4 then
			local code = entry:sub(1, 2)
			local rel = entry:sub(4)
			local x = code:sub(1, 1)
			local y = code:sub(2, 2)
			-- Renames/copies in -z format emit the original path in the next NUL record.
			if x == "R" or x == "C" or y == "R" or y == "C" then
				i = i + 1
			end
			if rel ~= "" and not code:find("D", 1, true) then
				local rec = map[rel] or { path = rel, add = 0, del = 0, is_new = false, dirty = false }
				rec.dirty = true
				if code == "??" or x == "A" then
					rec.is_new = true
				end
				map[rel] = rec
			end
		end
		i = i + 1
	end
	return map
end

local function enrich_entry(rec)
	local cls = M.classify_file(rec.abs or rec.path)
	rec.ext = cls.ext
	rec.is_doc = rec.is_doc == true or cls.is_doc
	rec.open_mode = rec.open_mode or cls.open_mode
	rec.badge = rec.badge or cls.badge
	rec.badge_hl = rec.badge_hl or cls.hl
	rec.is_binary = cls.is_binary
	return rec
end

local function is_bot_system_file(rel)
	if type(rel) ~= "string" then
		return false
	end
	local lower = rel:lower()
	return lower == "soul.md"
		or lower == "memory.md"
		or lower == "identity.md"
		or lower == "tools.md"
		or vim.startswith(lower, "memory/")
end

--- Walk a bot/folder workspace (non-git) to discover agent-created docs and files, newest first.
--- Sorts all discovered files by mtime BEFORE applying `max_files` so newest reports are never dropped.
function M.scan_folder_files(wt, opts)
	opts = opts or {}
	local root = wt and wt.path
	if type(root) ~= "string" or root == "" then
		return {}
	end
	local root_st = vim.uv.fs_stat(root)
	if not root_st or root_st.type ~= "directory" then
		return {}
	end

	local max_depth = opts.max_depth or 3
	local max_files = opts.max_files or 250
	local hard_walk_cap = math.max(max_files * 8, 2000)
	local norm_root = cli.normalize_path(root)
	local label = wt.displayName or wt.bot or cli.repo_label(wt)
	local out = {}

	local function should_skip_file(name)
		if name:sub(1, 1) == "." then
			return true
		end
		if name:find("%.bak", 1) then
			return true
		end
		local ext = ext_of(name)
		if SKIP_EXTS[ext] then
			return true
		end
		return false
	end

	local function walk(dir, rel_prefix, depth)
		if depth > max_depth or #out >= hard_walk_cap then
			return
		end
		local req = vim.uv.fs_scandir(dir)
		if not req then
			return
		end
		while #out < hard_walk_cap do
			local name, ftype = vim.uv.fs_scandir_next(req)
			if not name then
				break
			end
			local full = dir .. "/" .. name
			if not ftype then
				local st = vim.uv.fs_stat(full)
				ftype = st and st.type or nil
			end
			if ftype == "directory" then
				if name:sub(1, 1) ~= "." and not IGNORED_DIRS[name] then
					local next_rel = rel_prefix ~= "" and (rel_prefix .. "/" .. name) or name
					walk(full, next_rel, depth + 1)
				end
			elseif ftype == "file" and not should_skip_file(name) then
				local st = vim.uv.fs_stat(full)
				if st and st.type == "file" then
					local rel = rel_prefix ~= "" and (rel_prefix .. "/" .. name) or name
					table.insert(
						out,
						enrich_entry({
							path = rel,
							abs = full,
							mtime = st.mtime and st.mtime.sec or 0,
							size = st.size or 0,
							wt = wt,
							repo = label,
							source = "folder",
							is_bot_system = is_bot_system_file(rel),
							add = 0,
							del = 0,
							is_new = false,
							dirty = false,
						})
					)
				end
			end
		end
	end

	walk(norm_root, "", 0)
	table.sort(out, function(a, b)
		if a.mtime ~= b.mtime then
			return a.mtime > b.mtime
		end
		return a.path < b.path
	end)
	if #out > max_files then
		local trimmed = {}
		for i = 1, max_files do
			trimmed[i] = out[i]
		end
		return trimmed
	end
	return out
end

local function scan_worktree_files(wt, cb)
	local root = wt.path
	if type(root) ~= "string" or root == "" or not vim.uv.fs_stat(root) then
		cb({})
		return
	end
	if cli.is_folder_workspace(wt) then
		cb(M.scan_folder_files(wt))
		return
	end

	-- Resolve the true git top-level so subdirectory workspaces join repo-relative paths properly.
	vim.system({ "git", "-C", root, "rev-parse", "--show-toplevel" }, { text = true, timeout = 3000 }, function(top_res)
		vim.schedule(function()
			if top_res.code ~= 0 then
				-- Not a git repo — fall back to folder scan
				cb(M.scan_folder_files(wt))
				return
			end
			local git_root = (top_res.stdout and vim.trim(top_res.stdout) ~= "")
					and cli.normalize_path(vim.trim(top_res.stdout))
				or cli.normalize_path(root)

			local map = {}
			local pending = 4
			local function done_one()
				pending = pending - 1
				if pending > 0 then
					return
				end
				local out = {}
				for rel, rec in pairs(map) do
					local abs = git_root .. "/" .. rel
					local st = vim.uv.fs_stat(abs)
					if st and st.type == "file" then
						rec.abs = abs
						rec.mtime = st.mtime and st.mtime.sec or 0
						rec.size = st.size or 0
						rec.wt = wt
						rec.repo = cli.repo_label(wt)
						rec.source = "git"
						if rec.is_new and rec.add == 0 then
							rec.add = count_file_lines(abs)
						end
						table.insert(out, enrich_entry(rec))
					end
				end
				table.sort(out, function(a, b)
					if a.mtime ~= b.mtime then
						return a.mtime > b.mtime
					end
					return a.path < b.path
				end)
				cb(out)
			end

			-- 1) Untracked + dirty files from git status (-z for safe path parsing)
			vim.system({ "git", "-C", git_root, "status", "--porcelain", "-z", "-uall" }, { text = false, timeout = 5000 }, function(res)
				vim.schedule(function()
					if res.code == 0 and res.stdout then
						M.parse_porcelain_z(res.stdout, map)
					end
					done_one()
				end)
			end)

			-- 2) Unstaged diff stats
			vim.system({ "git", "-C", git_root, "diff", "--numstat" }, { text = true, timeout = 5000 }, function(res)
				vim.schedule(function()
					if res.code == 0 then
						parse_numstat(res.stdout, map, false)
					end
					done_one()
				end)
			end)

			-- 3) Staged diff stats
			vim.system({ "git", "-C", git_root, "diff", "--cached", "--numstat" }, { text = true, timeout = 5000 }, function(res)
				vim.schedule(function()
					if res.code == 0 then
						parse_numstat(res.stdout, map, false)
					end
					done_one()
				end)
			end)

			-- 4) Committed branch diff stats vs default remote HEAD (fallback origin/main, origin/master)
			vim.system({ "git", "-C", git_root, "symbolic-ref", "--short", "refs/remotes/origin/HEAD" }, { text = true, timeout = 3000 }, function(sym_res)
				vim.schedule(function()
					local base_candidates = {}
					if sym_res.code == 0 and sym_res.stdout and vim.trim(sym_res.stdout) ~= "" then
						table.insert(base_candidates, vim.trim(sym_res.stdout))
					end
					for _, fallback in ipairs({ "origin/main", "origin/master" }) do
						if not vim.tbl_contains(base_candidates, fallback) then
							table.insert(base_candidates, fallback)
						end
					end

					local function try_base(idx)
						if idx > #base_candidates then
							done_one()
							return
						end
						vim.system(
							{ "git", "-C", git_root, "diff", "--numstat", base_candidates[idx] .. "...HEAD" },
							{ text = true, timeout = 5000 },
							function(res)
								vim.schedule(function()
									if res.code == 0 then
										parse_numstat(res.stdout, map, true)
										done_one()
									else
										try_base(idx + 1)
									end
								end)
							end
						)
					end
					try_base(1)
				end)
			end)
		end)
	end)
end

local function parse_timestamp_sec(val)
	if type(val) == "number" then
		return val > 1e12 and math.floor(val / 1000) or math.floor(val)
	end
	return 0
end

--- Fetch shared Orca HTML/Markdown artifacts (cached, degrades silently to {}).
function M.fetch_artifacts(cb, opts)
	opts = opts or {}
	cache.fetch("artifacts", {
		ttl = cache.ttl("bot"),
		force = opts.force == true,
		swr = opts.swr ~= false,
		on_refresh = opts.on_refresh,
	}, function(done)
		cli.run({ "artifacts", "list", "--json" }, function(res, err)
			if err or type(res) ~= "table" then
				done({}, nil)
				return
			end
			local list = res.artifacts or {}
			local out = {}
			for _, a in ipairs(list) do
				local title = a.title or a.name or a.fileName or a.id or "artifact"
				local url = a.url or a.shareUrl or a.publicUrl
				local abs = a.filePath or a.path
				local mtime = parse_timestamp_sec(a.updatedAt or a.createdAt)
				table.insert(out, {
					path = title,
					abs = abs,
					url = url,
					mtime = mtime,
					repo = "Artifacts",
					source = "artifact",
					is_doc = true,
					open_mode = (type(url) == "string" and url ~= "") and "external" or "nvim",
					badge = "ART",
					badge_hl = "Special",
					add = 0,
					del = 0,
					is_new = false,
					dirty = false,
				})
			end
			done(out, nil)
		end, { silent = true, timeout = 5000 })
	end, function(list)
		cb(list or {})
	end)
end

local function scan_many(worktrees, cb, opts)
	opts = opts or {}
	local valid_wts = {}
	for _, wt in ipairs(worktrees or {}) do
		if type(wt.path) == "string" and wt.path ~= "" and vim.uv.fs_stat(wt.path) then
			table.insert(valid_wts, wt)
		end
	end

	local include_artifacts = opts.include_artifacts == true
	local pending = #valid_wts + (include_artifacts and 1 or 0)
	if pending == 0 then
		cb({})
		return
	end

	local by_key = {}
	local all = {}

	local function add_entry(e)
		local key = (type(e.abs) == "string" and e.abs ~= "" and cli.normalize_path(e.abs))
			or (type(e.url) == "string" and e.url ~= "" and e.url)
			or ((e.repo or "") .. ":" .. (e.path or ""))
		local prev = by_key[key]
		if not prev then
			by_key[key] = e
			table.insert(all, e)
		elseif prev.source == "folder" and e.source == "git" then
			-- Prefer richer git diff metadata over plain folder scan
			for k, v in pairs(e) do
				prev[k] = v
			end
		end
	end

	local function finish_one()
		pending = pending - 1
		if pending > 0 then
			return
		end
		table.sort(all, function(a, b)
			if (a.mtime or 0) ~= (b.mtime or 0) then
				return (a.mtime or 0) > (b.mtime or 0)
			end
			return (a.path or "") < (b.path or "")
		end)
		cb(all)
	end

	for _, wt in ipairs(valid_wts) do
		scan_worktree_files(wt, function(entries)
			for _, e in ipairs(entries or {}) do
				add_entry(e)
			end
			finish_one()
		end)
	end

	if include_artifacts then
		M.fetch_artifacts(function(arts)
			for _, a in ipairs(arts or {}) do
				add_entry(a)
			end
			finish_one()
		end, { force = opts.force == true })
	end
end

--- Fetch docs + agent-touched files across a set of workspaces (cached with SWR).
function M.fetch_files(worktrees, cb, opts)
	opts = opts or {}
	local ids = {}
	for _, wt in ipairs(worktrees or {}) do
		local id = cli.wt_id(wt)
		table.insert(ids, id ~= "" and id or (wt.path or ""))
	end
	table.sort(ids)
	local key = "files:" .. (#ids == 0 and "empty" or vim.fn.sha256(table.concat(ids, "|")):sub(1, 16))
	if opts.include_artifacts then
		key = key .. ":art"
	end

	cache.fetch(key, {
		ttl = 15,
		force = opts.force == true,
		swr = opts.swr ~= false,
		on_refresh = opts.on_refresh,
	}, function(done)
		scan_many(worktrees, function(entries)
			done(entries, nil)
		end, opts)
	end, function(entries)
		cb(entries or {})
	end)
end

--- Open a file entry smartly by type:
---   - mode="smart" (default): `.md`/`.csv`/`.txt`/code in Neovim tab; `.html`/`.pdf`/images/artifacts in browser/system viewer.
---   - mode="nvim": always open in Neovim tab.
---   - mode="external": always open with `vim.ui.open` (browser / macOS Preview).
---   - mode="orca_gui": open inside Orca GUI via `orca file open --focus`.
---   - mode="preview": quick read-only float preview (falls back to external for binary PDFs/images).
function M.open_file(entry, opts)
	opts = opts or {}
	if type(entry) ~= "table" then
		return
	end
	local mode = opts.mode or "smart"
	local effective = mode == "smart" and (entry.open_mode or "nvim") or mode

	if effective == "external" then
		local target = (type(entry.url) == "string" and entry.url ~= "") and entry.url or entry.abs
		if type(target) == "string" and target ~= "" then
			vim.ui.open(target)
			cli.notify("Opened externally: " .. (entry.path or vim.fs.basename(target)))
		end
		return
	end

	if effective == "orca_gui" then
		if type(entry.abs) == "string" and entry.abs ~= "" then
			cli.run({ "file", "open", entry.abs, "--focus", "--json" }, function(_, err)
				if err then
					cli.notify("Failed to open in Orca GUI: " .. err, vim.log.levels.ERROR)
				end
			end)
		elseif type(entry.url) == "string" and entry.url ~= "" then
			vim.ui.open(entry.url)
		end
		return
	end

	if effective == "preview" then
		if entry.is_binary or not entry.abs or entry.abs == "" then
			M.open_file(entry, { mode = "external" })
			return
		end
		local ok, lines = pcall(vim.fn.readfile, entry.abs, "", 400)
		if not ok or type(lines) ~= "table" then
			cli.notify("Could not read file: " .. tostring(entry.abs), vim.log.levels.WARN)
			return
		end
		local ft = vim.filetype.match({ filename = entry.abs }) or (entry.ext == "md" and "markdown" or "")
		-- Fix B6: cli.open_float returns (buf, win, close)
		local float_buf, float_win, close_float = cli.open_float({
			lines = lines,
			title = string.format(" %s · %s ", entry.badge or "FILE", entry.path or vim.fs.basename(entry.abs)),
			footer = " e: edit · b: browser · O: Orca GUI · q/<Esc>: close ",
			width = math.min(110, math.floor(vim.o.columns * 0.85)),
			ft = ft,
		})
		if float_buf and vim.api.nvim_buf_is_valid(float_buf) then
			local m = { buffer = float_buf, nowait = true, silent = true }
			vim.keymap.set("n", "e", function()
				close_float()
				M.open_file(entry, { mode = "nvim", split = opts.split })
			end, m)
			vim.keymap.set("n", "b", function()
				M.open_file(entry, { mode = "external" })
			end, m)
			vim.keymap.set("n", "O", function()
				M.open_file(entry, { mode = "orca_gui" })
			end, m)
		end
		return
	end

	-- Open in a split unless the caller explicitly chooses a tab or the current window.
	if type(entry.abs) ~= "string" or entry.abs == "" then
		if type(entry.url) == "string" and entry.url ~= "" then
			vim.ui.open(entry.url)
		end
		return
	end
	if not opts.new_tab and (opts.split or opts.new_tab == nil) then
		require("orca.split").open_file(entry.abs, opts.split)
		return
	end
	if opts.new_tab then
		vim.cmd.tabnew()
		if entry.wt and type(entry.wt.path) == "string" and entry.wt.path ~= "" then
			pcall(vim.cmd.tcd, vim.fn.fnameescape(entry.wt.path))
		end
	end
	vim.cmd.edit(vim.fn.fnameescape(entry.abs))
end

--- The workspace or bot in focus: a docked chat's, the Hub's selection, then the current file's.
--- Lazy requires: hub and chat require this module.
local function focused_worktree(visible)
	local dock = require("orca.chat").get_dock_for_window(vim.api.nvim_get_current_win(), true)
	local wt = (dock and dock.get_worktree()) or require("orca.hub").get_worktree(vim.api.nvim_get_current_tabpage())
	if wt then
		return wt
	end
	local file = vim.api.nvim_buf_get_name(0)
	if file ~= "" and vim.bo.buftype == "" then
		return cli.find_current_worktree(visible, file)
	end
end

--- Label for a workspace or bot in the files-target chooser.
local function target_label(wt)
	local name = wt.displayName or vim.fs.basename(wt.path or "")
	if type(wt.bot) == "string" and wt.bot ~= "" then
		return "🤖 " .. (name ~= wt.bot and (wt.bot .. " · " .. name) or wt.bot)
	end
	return name .. "  [" .. cli.repo_label(wt) .. "]"
end

--- Pick any workspace or bot (frequent first, then most recently active) and call `on_pick(wt)`.
function M.pick_workspace(on_pick)
	cli.list_workspaces(function(raw, err)
		if err then
			cli.notify("Failed to list workspaces: " .. err, vim.log.levels.ERROR)
			return
		end
		local list = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw or {})
		local mru = require("orca.mru")
		local now = os.time()
		local score = {}
		for _, w in ipairs(list) do
			score[w] = mru.score(w, now)
		end
		table.sort(list, function(a, b)
			if score[a] ~= score[b] then
				return score[a] > score[b]
			end
			return (tonumber(a.lastActivityAt) or 0) > (tonumber(b.lastActivityAt) or 0)
		end)
		vim.ui.select(list, { prompt = "Orca files in workspace or bot", format_item = target_label }, function(w)
			if w then
				on_pick(w)
			end
		end)
	end)
end

local function open_files_picker(entries, opts)
	opts = opts or {}
	local active_scope = opts.scope or "current"
	local docs_only = opts.docs_only == true
	local has_tree = opts.has_tree == true
	local scope_label = opts.scope_label or "Files"
	local split = opts.split or require("orca.split").adjacent()
	local source_buf = vim.api.nvim_win_get_buf(split.anchor)
	local edit_here = active_scope == "current"
		and vim.bo[source_buf].buftype == ""
		and not vim.wo[split.anchor].winfixbuf

	local function open_selected(entry, mode)
		if edit_here and vim.api.nvim_get_current_win() == split.anchor then
			M.open_file(entry, { mode = mode, new_tab = false })
		else
			M.open_file(entry, { mode = mode, split = split })
		end
	end

	local filtered = {}
	for _, e in ipairs(entries or {}) do
		if not docs_only or (e.is_doc and not e.is_bot_system) then
			table.insert(filtered, e)
		end
	end

	if #filtered == 0 then
		cli.notify(
			docs_only and "No agent docs found in this scope (try all files)" or "No docs or touched files found",
			vim.log.levels.INFO
		)
		return
	end

	local items = {}
	for _, e in ipairs(filtered) do
		table.insert(items, {
			text = table.concat({ e.badge or "", e.repo or "", e.path or "", e.is_new and "new" or "" }, " "),
			file = (not e.is_binary) and e.abs or nil,
			entry = e,
		})
	end

	local toggle_hint = has_tree and (active_scope == "tree" and " · <C-a> current" or " · <C-a> tree") or ""
	local doc_hint = docs_only and " · <C-f> all files" or " · <C-f> docs only"
	local title = string.format(
		"Orca %s: %s (%d) · <CR> open · <C-e> edit · <C-o> browser · <C-l> workspace%s%s",
		docs_only and "Docs" or "Files",
		scope_label,
		#items,
		doc_hint,
		toggle_hint
	)

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		snacks.picker.pick(require("orca.split").picker({
			title = title,
			items = items,
			format = function(item)
				local e = item.entry
				local ret = {}
				if e.badge and e.badge ~= "" then
					table.insert(ret, { string.format("%-4s ", e.badge), e.badge_hl or "Comment" })
				end
				if active_scope ~= "current" and e.repo and e.repo ~= "" then
					table.insert(ret, { "[" .. e.repo .. "] ", "Directory" })
				end
				table.insert(ret, { e.path or "", "Normal" })
				if e.is_new then
					table.insert(ret, { "  new", "DiagnosticOk" })
				elseif e.dirty then
					table.insert(ret, { "  ●", "DiagnosticWarn" })
				end
				if (e.add or 0) > 0 then
					table.insert(ret, { "  +" .. e.add, "DiagnosticOk" })
				end
				if (e.del or 0) > 0 then
					table.insert(ret, { " -" .. e.del, "DiagnosticError" })
				end
				local age = format_age(e.mtime)
				if age ~= "" then
					table.insert(ret, { "  " .. age, "Comment" })
				end
				return ret
			end,
			confirm = function(picker, item)
				picker:close()
				if item and item.entry then
					open_selected(item.entry, "smart")
				end
			end,
			actions = {
				open_edit = function(picker, item)
					picker:close()
					if item and item.entry then
						open_selected(item.entry, "nvim")
					end
				end,
				open_external = function(picker, item)
					picker:close()
					if item and item.entry then
						M.open_file(item.entry, { mode = "external" })
					end
				end,
				open_diffview = function(picker, item)
					picker:close()
					if item and item.entry and item.entry.wt and not cli.is_folder_workspace(item.entry.wt) then
						mrs.open_diffview(item.entry.wt.path, "main")
					end
				end,
				toggle_docs = function(picker)
					picker:close()
					open_files_picker(entries, vim.tbl_extend("force", opts, { docs_only = not docs_only }))
				end,
				toggle_scope = function(picker)
					if not has_tree then
						return
					end
					picker:close()
					M.pick_touched_files({
						scope = active_scope == "tree" and "current" or "tree",
						wt = opts.wt,
						split = opts.split,
						docs_only = docs_only,
					})
				end,
				choose_workspace = function(picker)
					picker:close()
					M.pick_workspace(function(w)
						M.pick_touched_files({ wt = w, split = opts.split, docs_only = docs_only })
					end)
				end,
			},
			win = {
				input = {
					keys = {
						["<C-e>"] = { "open_edit", mode = { "i", "n" } },
						["<C-o>"] = { "open_external", mode = { "i", "n" } },
						["<C-d>"] = { "open_diffview", mode = { "i", "n" } },
						["<C-f>"] = { "toggle_docs", mode = { "i", "n" } },
						["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
						["<C-l>"] = { "choose_workspace", mode = { "i", "n" } },
					},
				},
			},
		}, {split=split}, function(chosen, dest)
			dest.mode = dest.split and dest.split.preview and "preview" or "smart"
			M.open_file(chosen.entry, dest)
		end))
		return
	end

	vim.ui.select(items, {
		prompt = title,
		format_item = function(item)
			local e = item.entry
			return string.format("[%s] %s  %s", e.badge or "FILE", e.path or "", format_age(e.mtime))
		end,
	}, function(choice)
		if choice and choice.entry then
			open_selected(choice.entry, "smart")
		end
	end)
end

--- Pick recently created docs & touched files (supports both bot folders and git worktrees).
function M.pick_touched_files(opts)
	opts = opts or {}
	if type(opts.preloaded) == "table" then
		open_files_picker(opts.preloaded, opts)
		return
	end

	local cwd = vim.uv.cwd() or ""

	cli.list_workspaces(function(raw, err)
		if err then
			cli.notify("Failed to list workspaces: " .. err, vim.log.levels.ERROR)
			return
		end
		local visible = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw)
		local current = opts.wt or focused_worktree(visible) or cli.find_current_worktree(visible, cwd)
		if current then
			local wid = cli.wt_id(current)
			current = vim.iter(visible):find(function(w)
				return cli.wt_id(w) == wid
			end) or current
		end
		if not current or opts.choose then
			-- Nothing in focus and not inside an Orca workspace (or asked): choose which workspace or bot to list.
			M.pick_workspace(function(w)
				M.pick_touched_files({ wt = w, scope = opts.scope, docs_only = opts.docs_only, split = opts.split })
			end)
			return
		end
		local family, family_root = cli.get_family_subtree(visible, current)
		local has_tree = family ~= nil and #family > 1

		-- "current" | "tree" | "all". A bot's own folder holds mostly its system files, so bots open on their tree.
		local active_scope = opts.scope or ((has_tree and cli.is_bot_root(current)) and "tree" or "current")
		local targets = {}
		if active_scope == "all" then
			targets = visible
		elseif active_scope == "tree" and has_tree then
			targets = family
		else
			targets = { current }
		end

		local scope_label = active_scope == "all" and "All Workspaces"
			or (active_scope == "tree" and ("Tree: " .. ((family_root and family_root.displayName) or "tree")))
			or (current.displayName or current.bot or vim.fs.basename(current.path or ""))

		M.fetch_files(targets, function(entries)
			if #entries == 0 and active_scope == "current" and has_tree then
				cli.notify("No docs or changed files here — scanning whole tree...", vim.log.levels.INFO)
				M.pick_touched_files({ scope = "tree", wt = current, docs_only = opts.docs_only, split = opts.split })
				return
			end
			open_files_picker(entries, {
				split = opts.split,
				scope = active_scope,
				wt = current,
				docs_only = opts.docs_only == true,
				has_tree = has_tree,
				scope_label = scope_label,
			})
		end, { include_artifacts = true })
	end)
end

M.parse_numstat = parse_numstat
M.scan_worktree_files = scan_worktree_files

return M
