local cli = require("orca.cli")
local mrs = require("orca.mrs")

local M = {}

local function format_age(mtime_sec)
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

local function scan_worktree_files(wt, cb)
	local root = wt.path
	if type(root) ~= "string" or root == "" or cli.is_folder_workspace(wt) or not vim.uv.fs_stat(root) then
		cb({})
		return
	end

	-- Resolve the true git top-level so subdirectory workspaces join repo-relative paths properly.
	vim.system({ "git", "-C", root, "rev-parse", "--show-toplevel" }, { text = true, timeout = 3000 }, function(top_res)
		vim.schedule(function()
			local git_root = (top_res.code == 0 and top_res.stdout and vim.trim(top_res.stdout) ~= "")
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
						rec.wt = wt
						rec.repo = cli.repo_label(wt)
						if rec.is_new and rec.add == 0 then
							rec.add = count_file_lines(abs)
						end
						table.insert(out, rec)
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

local function scan_many(worktrees, cb)
	local git_wts = {}
	for _, wt in ipairs(worktrees) do
		if not cli.is_folder_workspace(wt) and type(wt.path) == "string" and vim.uv.fs_stat(wt.path) then
			table.insert(git_wts, wt)
		end
	end
	if #git_wts == 0 then
		cb({})
		return
	end

	local all = {}
	local remaining = #git_wts
	for _, wt in ipairs(git_wts) do
		scan_worktree_files(wt, function(entries)
			for _, e in ipairs(entries) do
				table.insert(all, e)
			end
			remaining = remaining - 1
			if remaining == 0 then
				table.sort(all, function(a, b)
					if a.mtime ~= b.mtime then
						return a.mtime > b.mtime
					end
					return a.abs < b.abs
				end)
				cb(all)
			end
		end)
	end
end

--- Pick recently touched / changed files with +N -M stats and `new` badge, newest first.
function M.pick_touched_files(opts)
	opts = opts or {}
	local requested_scope = opts.scope or "current" -- "current" | "tree"
	local cwd = vim.uv.cwd() or ""

	cli.list_workspaces(function(raw, err)
		if err then
			cli.notify("Failed to list workspaces: " .. err, vim.log.levels.ERROR)
			return
		end
		local visible = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw)
		local current = cli.find_current_worktree(visible, cwd)
		local family, family_root = cli.get_family_subtree(visible, current)
		local has_tree = family ~= nil and #family > 1

		-- If cwd is a bot folder (not a git repo), automatically default to scanning its tree.
		local active_scope = requested_scope
		if active_scope == "current" and (not current or cli.is_folder_workspace(current)) and has_tree then
			active_scope = "tree"
		end

		local targets = {}
		if active_scope == "tree" and has_tree then
			targets = family
		elseif current and not cli.is_folder_workspace(current) then
			targets = { current }
		elseif cwd ~= "" then
			targets = { { path = cwd, displayName = vim.fs.basename(cwd), repo = vim.fs.basename(cwd) } }
		end

		scan_many(targets, function(entries)
			if #entries == 0 then
				if active_scope == "current" and has_tree then
					cli.notify("No changed files in this worktree — scanning whole tree...", vim.log.levels.INFO)
					M.pick_touched_files({ scope = "tree" })
					return
				end
				cli.notify("No changed or agent-touched files found", vim.log.levels.INFO)
				return
			end

			local items = {}
			for _, e in ipairs(entries) do
				table.insert(items, {
					text = table.concat({ e.repo or "", e.path, e.is_new and "new" or "" }, " "),
					file = e.abs,
					entry = e,
				})
			end

			local scope_label = active_scope == "tree"
					and ("Tree: " .. ((family_root and family_root.displayName) or "tree"))
				or ((current and current.displayName) or vim.fs.basename(cwd))
			local toggle_hint = has_tree and (active_scope == "tree" and " · <C-a> current" or " · <C-a> whole tree")
				or ""
			local title = string.format(
				"Orca Touched Files: %s (%d) · <CR> open · <C-d> diff%s",
				scope_label,
				#items,
				toggle_hint
			)

			local function open_entry(e)
				if active_scope == "tree" and e.wt and e.wt.path then
					local cur_norm = cli.normalize_path(vim.uv.cwd() or "")
					if cli.normalize_path(e.wt.path) ~= cur_norm then
						require("orca").open_worktree_tab(e.wt, e.wt.displayName or e.repo)
					end
				end
				vim.cmd.edit(vim.fn.fnameescape(e.abs))
			end

			local has_snacks, snacks = pcall(require, "snacks")
			if has_snacks and snacks.picker then
				snacks.picker.pick({
					title = title,
					items = items,
					format = function(item)
						local e = item.entry
						local ret = {}
						if active_scope == "tree" then
							table.insert(ret, { "[" .. (e.repo or "") .. "] ", "Directory" })
						end
						table.insert(ret, { e.path, "Normal" })
						if e.is_new then
							table.insert(ret, { "  new", "DiagnosticOk" })
						elseif e.dirty then
							table.insert(ret, { "  ●", "DiagnosticWarn" })
						end
						if e.add > 0 then
							table.insert(ret, { "  +" .. e.add, "DiagnosticOk" })
						end
						if e.del > 0 then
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
							open_entry(item.entry)
						end
					end,
					actions = {
						open_diffview = function(picker, item)
							picker:close()
							if item and item.entry and item.entry.wt then
								mrs.open_diffview(item.entry.wt.path, "main")
							end
						end,
						toggle_scope = function(picker)
							if not has_tree then
								return
							end
							picker:close()
							M.pick_touched_files({ scope = active_scope == "tree" and "current" or "tree" })
						end,
					},
					win = {
						input = {
							keys = {
								["<C-d>"] = { "open_diffview", mode = { "i", "n" } },
								["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
							},
						},
					},
				})
				return
			end

			vim.ui.select(items, {
				prompt = title,
				format_item = function(item)
					local e = item.entry
					return string.format("%s  +%d -%d  %s", e.path, e.add, e.del, format_age(e.mtime))
				end,
			}, function(choice)
				if choice and choice.entry then
					open_entry(choice.entry)
				end
			end)
		end)
	end)
end

M.parse_numstat = parse_numstat
M.scan_worktree_files = scan_worktree_files

return M
