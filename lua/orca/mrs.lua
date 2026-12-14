local cli = require("orca.cli")
local chat = require("orca.chat")
local cache = require("orca.cache")

local M = {}

local DEFAULT_BRANCHES = {
	main = true,
	master = true,
	develop = true,
	dev = true,
}

--- Open lazygit in a floating terminal targeted at a worktree's path.
function M.open_lazygit(path)
	if type(path) ~= "string" or path == "" then
		cli.notify("No path for this workspace", vim.log.levels.WARN)
		return
	end
	if vim.fn.executable("lazygit") ~= 1 then
		cli.notify("lazygit not found on PATH", vim.log.levels.ERROR)
		return
	end

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.terminal then
		snacks.terminal.open({ "lazygit", "-p", path }, {
			cwd = path,
			win = {
				style = "float",
				border = "rounded",
				width = 0.92,
				height = 0.9,
			},
		})
		return
	end

	vim.cmd.tabnew()
	vim.cmd.tcd(vim.fn.fnameescape(path))
	if vim.fn.has("nvim-0.11") == 1 then
		vim.fn.jobstart({ "lazygit", "-p", path }, { term = true })
	else
		vim.fn.termopen({ "lazygit", "-p", path })
	end
	vim.cmd.startinsert()
end

local function resolve_base_ref(path, target_branch, cb)
	local candidates = {}
	if type(target_branch) == "string" and target_branch ~= "" then
		table.insert(candidates, "origin/" .. target_branch)
		table.insert(candidates, target_branch)
	end
	for _, ref in ipairs({ "origin/main", "main", "origin/master", "master" }) do
		if not vim.tbl_contains(candidates, ref) then
			table.insert(candidates, ref)
		end
	end

	local function try_next(idx)
		if idx > #candidates then
			cb("HEAD~1")
			return
		end
		local ref = candidates[idx]
		vim.system({ "git", "-C", path, "rev-parse", "--verify", "--quiet", ref }, { text = true }, function(res)
			vim.schedule(function()
				if res.code == 0 then
					cb(ref)
				else
					try_next(idx + 1)
				end
			end)
		end)
	end

	try_next(1)
end

--- Open diffview.nvim for a worktree's branch diff in a new Neovim tab :tcd'd to that worktree.
---@param path string
---@param target_branch string|nil
---@param head_ref string|nil Optional head ref (defaults to "HEAD")
function M.open_diffview(path, target_branch, head_ref)
	if type(path) ~= "string" or path == "" then
		cli.notify("No path for this workspace", vim.log.levels.WARN)
		return
	end
	local head = (type(head_ref) == "string" and head_ref ~= "") and head_ref or "HEAD"
	resolve_base_ref(path, target_branch, function(base_ref)
		local ok, err = pcall(function()
			vim.cmd.tabnew()
			local scratch_tab = vim.api.nvim_get_current_tabpage()
			vim.cmd.tcd(vim.fn.fnameescape(path))
			vim.cmd("DiffviewOpen " .. vim.fn.fnameescape(base_ref .. "..." .. head))
			-- DiffviewOpen creates its own tabpage; clean up the empty scratch tab if it did.
			if vim.api.nvim_get_current_tabpage() ~= scratch_tab and vim.api.nvim_tabpage_is_valid(scratch_tab) then
				local wins = vim.api.nvim_tabpage_list_wins(scratch_tab)
				if #wins == 1 then
					local b = vim.api.nvim_win_get_buf(wins[1])
					if vim.api.nvim_buf_get_name(b) == "" and not vim.bo[b].modified then
						pcall(vim.api.nvim_win_close, wins[1], true)
					end
				end
			end
		end)
		if not ok then
			cli.notify("DiffviewOpen failed: " .. tostring(err), vim.log.levels.ERROR)
		end
	end)
end

local function normalize_repo_slug(s)
	if type(s) ~= "string" then
		return ""
	end
	local cleaned = s:gsub("%.git$", ""):gsub("^/+", ""):gsub("/+$", ""):lower()
	return cleaned
end

--- Pick the best local git worktree for an MR/PR (`exact_branch` match preferred, else matching repo).
---@param wts table[]
---@param mr_info table { repo?, repo_path?, source_branch?, target_branch? }
---@return table|nil wt, boolean exact_branch
function M.find_worktree_for_mr(wts, mr_info)
	if type(wts) ~= "table" or type(mr_info) ~= "table" then
		return nil, false
	end
	local src = type(mr_info.source_branch) == "string" and cli.short_branch(mr_info.source_branch) or ""
	local want_repo = normalize_repo_slug(mr_info.repo)
	local want_path = normalize_repo_slug(mr_info.repo_path)
	local want_tail = want_path ~= "" and want_path:match("([^/]+)$") or want_repo

	local function repo_matches(wt)
		if want_repo == "" and want_tail == "" then
			return true
		end
		local wt_repo = normalize_repo_slug(cli.repo_label(wt))
		local wt_proj = normalize_repo_slug(wt.projectId)
		local wt_base = type(wt.path) == "string" and normalize_repo_slug(vim.fs.basename(wt.path)) or ""
		if want_repo ~= "" and (wt_repo == want_repo or wt_base == want_repo) then
			return true
		end
		if want_tail ~= "" and (wt_repo == want_tail or wt_base == want_tail) then
			return true
		end
		if want_path ~= "" and wt_proj ~= "" and wt_proj:find(want_path, 1, true) then
			return true
		end
		return false
	end

	local repo_fallback = nil
	local branch_fallback = nil
	for _, wt in ipairs(wts) do
		if type(wt) == "table" and not cli.is_folder_workspace(wt) and type(wt.path) == "string" and wt.path ~= "" then
			local br = cli.short_branch(wt.branch)
			local r_ok = repo_matches(wt)
			if src ~= "" and br == src then
				if r_ok then
					return wt, true
				elseif not branch_fallback then
					branch_fallback = wt
				end
			end
			if r_ok and not repo_fallback then
				repo_fallback = wt
			end
		end
	end
	if branch_fallback then
		return branch_fallback, true
	end
	return repo_fallback, false
end

--- Open native Neovim DiffviewOpen for an MR/PR (uses checked-out worktree if present, else fetches MR ref into local repo without touching working tree).
function M.open_mr_diffview(mr_info)
	if type(mr_info) ~= "table" then
		return
	end
	local label = (mr_info.repo or "MR") .. " " .. (mr_info.ref or (mr_info.number and ("!" .. tostring(mr_info.number)) or ""))
	cli.list_workspaces(function(wts, err)
		if err or type(wts) ~= "table" then
			cli.notify("Could not list Orca workspaces to locate repo for " .. label, vim.log.levels.WARN)
			return
		end
		local active_wts = vim.tbl_filter(function(w)
			return type(w) == "table" and not w.isArchived and type(w.path) == "string" and vim.uv.fs_stat(w.path) ~= nil
		end, wts)
		local wt, exact_branch = M.find_worktree_for_mr(active_wts, mr_info)
		if not wt then
			cli.notify(
				"No local git worktree found for " .. label .. " — press d for unified diff or b for browser",
				vim.log.levels.WARN
			)
			return
		end
		local target = (type(mr_info.target_branch) == "string" and mr_info.target_branch ~= "") and mr_info.target_branch or "main"
		if exact_branch then
			M.open_diffview(wt.path, target, "HEAD")
			return
		end

		-- Matching local repo found on a different branch: fetch MR/branch ref non-destructively and open DiffviewOpen!
		local src = type(mr_info.source_branch) == "string" and cli.short_branch(mr_info.source_branch) or ""
		local num = tonumber(mr_info.number)
		local fetch_specs = {}
		if target ~= "" then
			table.insert(fetch_specs, target)
		end
		local head_ref = nil
		if src ~= "" then
			table.insert(fetch_specs, src)
			head_ref = "origin/" .. src
		elseif num and mr_info.forge == "gitlab" then
			local mr_ref = "refs/remotes/origin/orca-mr-" .. tostring(num)
			table.insert(fetch_specs, string.format("merge-requests/%d/head:%s", num, mr_ref))
			head_ref = mr_ref
		elseif num and mr_info.forge == "github" then
			local pr_ref = "refs/remotes/origin/orca-pr-" .. tostring(num)
			table.insert(fetch_specs, string.format("pull/%d/head:%s", num, pr_ref))
			head_ref = pr_ref
		end
		if not head_ref then
			M.open_diffview(wt.path, target, "HEAD")
			return
		end

		cli.notify("Fetching git refs for " .. label .. "…")
		local cmd = { "git", "-C", wt.path, "fetch", "--quiet", "origin" }
		for _, spec in ipairs(fetch_specs) do
			table.insert(cmd, spec)
		end
		vim.system(cmd, { text = true, timeout = 20000 }, function(res)
			vim.schedule(function()
				if res.code == 0 then
					M.open_diffview(wt.path, target, head_ref)
					return
				end
				-- Fallback: fetch by MR/PR ref directly (works for fork MRs or deleted source branches)
				if num then
					local fallback_ref = mr_info.forge == "github"
							and string.format("pull/%d/head:refs/remotes/origin/orca-pr-%d", num, num)
						or string.format("merge-requests/%d/head:refs/remotes/origin/orca-mr-%d", num, num)
					local resolved_head = mr_info.forge == "github"
							and ("refs/remotes/origin/orca-pr-" .. tostring(num))
						or ("refs/remotes/origin/orca-mr-" .. tostring(num))
					vim.system({ "git", "-C", wt.path, "fetch", "--quiet", "origin", target, fallback_ref }, { text = true, timeout = 20000 }, function(res2)
						vim.schedule(function()
							if res2.code == 0 then
								M.open_diffview(wt.path, target, resolved_head)
							else
								cli.notify(
									"Could not fetch git ref for " .. label .. ": " .. vim.trim(res2.stderr or res.stderr or "git fetch failed"),
									vim.log.levels.WARN
								)
							end
						end)
					end)
				else
					cli.notify(
						"Could not fetch branch `" .. src .. "` for " .. label .. ": " .. vim.trim(res.stderr or "git fetch failed"),
						vim.log.levels.WARN
					)
				end
			end)
		end)
	end)
end

--- Detect forge ("github" | "gitlab") from a git remote URL or workspace metadata.
function M.detect_forge_from_url(remote_url, project_id)
	if type(remote_url) == "string" and remote_url ~= "" then
		local lower = remote_url:lower()
		if lower:find("github%.com") or lower:find("@github") then
			return "github"
		end
		if lower:find("gitlab") then
			return "gitlab"
		end
	end
	if type(project_id) == "string" then
		if vim.startswith(project_id, "github:") then
			return "github"
		end
		if vim.startswith(project_id, "gitlab:") then
			return "gitlab"
		end
	end
	return "gitlab"
end

local function resolve_forge(wt, cb)
	vim.system({ "git", "-C", wt.path, "remote", "get-url", "origin" }, { text = true, timeout = 3000 }, function(res)
		vim.schedule(function()
			local url = (res.code == 0 and res.stdout) and vim.trim(res.stdout) or ""
			cb(M.detect_forge_from_url(url, wt.projectId))
		end)
	end)
end

local function mr_cache_key(wt, branch)
	return "mrs:wt:" .. cli.wt_id(wt) .. ":" .. branch
end

local function fetch_mr_for_worktree(wt, cb, opts)
	opts = opts or {}
	local branch = cli.short_branch(wt.branch)
	if cli.is_folder_workspace(wt) or branch == "" or DEFAULT_BRANCHES[branch] or type(wt.path) ~= "string" then
		cb({}, nil)
		return
	end
	if not vim.uv.fs_stat(wt.path) then
		cb({}, nil)
		return
	end

	local key = mr_cache_key(wt, branch)
	cache.fetch(key, {
		bucket = "mrs",
		force = opts.force,
		swr = opts.swr,
		on_refresh = opts.on_refresh,
	}, function(done)
		resolve_forge(wt, function(forge)
			if forge == "github" then
				if vim.fn.executable("gh") ~= 1 then
					done({}, nil, "gh CLI not found on PATH")
					return
				end
				vim.system({
					"gh",
					"pr",
					"list",
					"--head",
					branch,
					"--state",
					"open",
					"--json",
					"number,title,state,isDraft,baseRefName,url,body,author",
				}, { cwd = wt.path, text = true, timeout = 15000 }, function(res)
					vim.schedule(function()
						if res.code ~= 0 then
							done({}, nil)
							return
						end
						local ok, decoded = pcall(vim.json.decode, res.stdout or "")
						if not ok or type(decoded) ~= "table" then
							done({}, nil)
							return
						end
						decoded = cli.strip_nil(decoded)
						local out = {}
						for _, pr in ipairs(decoded) do
							table.insert(out, {
								kind = "PR",
								number = pr.number,
								ref_label = "#" .. tostring(pr.number),
								title = pr.title or "",
								draft = pr.isDraft == true,
								source_branch = branch,
								target_branch = pr.baseRefName or "main",
								web_url = pr.url or "",
								description = pr.body or "",
								author = (pr.author and (pr.author.login or pr.author.name)) or "",
								wt = wt,
							})
						end
						done(out, nil)
					end)
				end)
				return
			end

			if vim.fn.executable("glab") ~= 1 then
				done({}, nil, "glab CLI not found on PATH")
				return
			end
			vim.system({
				"glab",
				"mr",
				"list",
				"--source-branch",
				branch,
				"-F",
				"json",
			}, { cwd = wt.path, text = true, timeout = 15000 }, function(res)
				vim.schedule(function()
					if res.code ~= 0 then
						done({}, nil)
						return
					end
					local ok, decoded = pcall(vim.json.decode, res.stdout or "")
					if not ok or type(decoded) ~= "table" then
						done({}, nil)
						return
					end
					decoded = cli.strip_nil(decoded)
					local out = {}
					for _, mr in ipairs(decoded) do
						local title = mr.title or ""
						local is_draft = mr.draft == true or mr.work_in_progress == true or vim.startswith(title, "Draft:")
						table.insert(out, {
							kind = "MR",
							number = mr.iid,
							ref_label = "!" .. tostring(mr.iid),
							title = title,
							draft = is_draft,
							source_branch = mr.source_branch or branch,
							target_branch = mr.target_branch or "main",
							web_url = mr.web_url or "",
							description = mr.description or "",
							author = (mr.author and (mr.author.username or mr.author.name)) or "",
							wt = wt,
						})
					end
					done(out, nil)
				end)
			end)
		end)
	end, function(found, _, info)
		cb(found or {}, info and info.meta or nil, info)
	end)
end

local function fetch_mrs_parallel(worktrees, cb, opts)
	opts = opts or {}
	local queue = {}
	for _, wt in ipairs(worktrees) do
		local branch = cli.short_branch(wt.branch)
		if not cli.is_folder_workspace(wt) and branch ~= "" and not DEFAULT_BRANCHES[branch] then
			table.insert(queue, wt)
		end
	end
	if #queue == 0 then
		cb({}, nil)
		return
	end

	local results = {}
	local warnings = {}
	local seen_warn = {}
	local next_idx = 1
	local done = 0
	local any_stale = false
	local concurrency = math.min(6, #queue)

	local function pump()
		while next_idx <= #queue and (next_idx - done - 1) < concurrency do
			local wt = queue[next_idx]
			next_idx = next_idx + 1
			fetch_mr_for_worktree(wt, function(found, warn, info)
				for _, mr in ipairs(found) do
					table.insert(results, mr)
				end
				if warn and not seen_warn[warn] then
					seen_warn[warn] = true
					table.insert(warnings, warn)
				end
				if info and info.stale then
					any_stale = true
				end
				done = done + 1
				if done == #queue then
					table.sort(results, function(a, b)
						return (a.wt.lastActivityAt or 0) > (b.wt.lastActivityAt or 0)
					end)
					cb(results, #warnings > 0 and table.concat(warnings, "; ") or nil)
					if any_stale and opts.on_refresh then
						-- Re-collect once background SWR refreshes finish
						vim.defer_fn(function()
							fetch_mrs_parallel(worktrees, function(fresh, fresh_warn)
								opts.on_refresh(fresh, fresh_warn)
							end, { swr = false })
						end, 1500)
					end
				else
					pump()
				end
			end, { force = opts.force, swr = opts.swr })
		end
	end

	pump()
end

local function format_mr_preview(mr)
	local repo = cli.repo_label(mr.wt)
	local lines = {
		string.format("# %s %s", mr.ref_label, mr.title),
		"",
		string.format("- **Repo:** %s", repo),
		string.format("- **Branches:** `%s` -> `%s`", mr.source_branch, mr.target_branch),
		string.format("- **State:** %s", mr.draft and "Draft (opened)" or "Opened"),
		string.format("- **Author:** %s", mr.author),
		string.format("- **URL:** %s", mr.web_url),
		string.format("- **Worktree:** `%s`", mr.wt.path or ""),
	}
	if type(mr.description) == "string" and vim.trim(mr.description) ~= "" then
		table.insert(lines, "")
		table.insert(lines, "---")
		table.insert(lines, "")
		for _, l in ipairs(vim.split(mr.description, "\n", { plain = true })) do
			table.insert(lines, l)
		end
	end
	return table.concat(lines, "\n")
end

local function message_bot_about_mr(mr)
	local repo = cli.repo_label(mr.wt)
	cli.resolve_current_bot(mr.wt.path or vim.uv.cwd() or "", function(info)
		if not info or not info.session_id or not info.bot_name then
			cli.notify("No bot found for this tree — run :OrcaMessage! to pick any chat", vim.log.levels.WARN)
			return
		end
		vim.ui.input({ prompt = string.format("Ask %s about %s: ", info.bot_name, mr.ref_label) }, function(input)
			if not input or vim.trim(input) == "" then
				return
			end
			local msg = table.concat({
				string.format("%s %s (%s): %s", mr.kind, mr.ref_label, repo, mr.title),
				string.format("URL: %s", mr.web_url),
				string.format("Branch: `%s` -> `%s`", mr.source_branch, mr.target_branch),
				string.format("Worktree: `%s`", mr.wt.path or ""),
				"",
				vim.trim(input),
			}, "\n")
			chat.send_to_session(info.session_id, info.bot_name, msg)
		end)
	end)
end

function M.open_preview(mr, opts)
	local items = require("orca.items")
	local attachment = items.parse_mr_url(mr.web_url)
	if not attachment then
		cli.notify("Could not resolve MR/PR URL for " .. mr.ref_label, vim.log.levels.WARN)
		return
	end
	attachment.kind = "mr"
	attachment.ref = attachment.ref_label
	attachment.source_branch = mr.source_branch
	attachment.target_branch = mr.target_branch
	items.open_attachment(attachment, opts)
end

local function show_mrs_picker(mrs, picker_opts)
	picker_opts = picker_opts or {}
	local active_scope = picker_opts.scope or "tree"
	local has_family = picker_opts.has_family == true
	local scope_name = picker_opts.scope_name or "All"
	local function open_selected(mr)
		if picker_opts.split then
			M.open_preview(mr, { split = picker_opts.split })
		else
			M.open_diffview(mr.wt.path, mr.target_branch)
		end
	end

	if #mrs == 0 then
		local note = picker_opts.warn and (" (" .. picker_opts.warn .. ")") or ""
		cli.notify("No open MRs/PRs found in this scope" .. note, picker_opts.warn and vim.log.levels.WARN or vim.log.levels.INFO)
		return
	end

	local items = {}
	for _, mr in ipairs(mrs) do
		local repo = cli.repo_label(mr.wt)
		table.insert(items, {
			text = table.concat({ mr.ref_label, repo, mr.title, mr.source_branch, mr.author }, " "),
			mr = mr,
			repo = repo,
			preview = { text = format_mr_preview(mr), ft = "markdown" },
		})
	end

	local title = string.format(
		"Orca MRs: %s (%d) · <CR> %s · <C-l> lazygit · <C-b> browser · <C-m> bot · <C-r> refresh",
		scope_name,
		#items,
		picker_opts.split and "open summary" or "diffview"
	)

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		snacks.picker.pick(require("orca.split").picker({
			title = title,
			items = items,
			preview = "preview",
			format = function(entry)
				local mr = entry.mr
				local ret = {
					{ string.format("%-6s ", mr.ref_label), "DiagnosticInfo" },
					{ entry.repo, "Directory" },
					{ "  ", "Comment" },
				}
				if mr.draft then
					table.insert(ret, { "[Draft] ", "DiagnosticWarn" })
				end
				table.insert(ret, { mr.title, "Normal" })
				return ret
			end,
			confirm = function(picker, entry)
				picker:close()
				if entry and entry.mr then
					open_selected(entry.mr)
				end
			end,
			actions = {
				open_lazygit = function(picker, entry)
					picker:close()
					if entry and entry.mr then
						M.open_lazygit(entry.mr.wt.path)
					end
				end,
				open_browser = function(picker, entry)
					picker:close()
					if entry and entry.mr and entry.mr.web_url ~= "" then
						vim.ui.open(entry.mr.web_url)
					end
				end,
				message_bot = function(picker, entry)
					picker:close()
					if entry and entry.mr then
						message_bot_about_mr(entry.mr)
					end
				end,
				toggle_scope = function(picker)
					if not has_family then
						return
					end
					picker:close()
					M.pick_mrs({ scope = active_scope == "tree" and "all" or "tree", split = picker_opts.split, cwd = picker_opts.cwd })
				end,
				refresh_mrs = function(picker)
					picker:close()
					M.pick_mrs({ scope = active_scope, force = true, split = picker_opts.split, cwd = picker_opts.cwd })
				end,
			},
			win = {
				input = {
					keys = {
						["<C-l>"] = { "open_lazygit", mode = { "i", "n" } },
						["<C-b>"] = { "open_browser", mode = { "i", "n" } },
						["<C-m>"] = { "message_bot", mode = { "i", "n" } },
						["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
						["<C-r>"] = { "refresh_mrs", mode = { "i", "n" } },
					},
				},
			},
		}, picker_opts, function(chosen, dest)
			M.open_preview(chosen.mr, dest)
		end))
		return
	end

	vim.ui.select(items, {
		prompt = title,
		format_item = function(entry)
			return string.format("%s [%s] %s", entry.mr.ref_label, entry.repo, entry.mr.title)
		end,
	}, function(choice)
		if choice and choice.mr then
			open_selected(choice.mr)
		end
	end)
end

local function all_mrs_cached(worktrees)
	for _, wt in ipairs(worktrees) do
		local branch = cli.short_branch(wt.branch)
		if not cli.is_folder_workspace(wt) and branch ~= "" and not DEFAULT_BRANCHES[branch] then
			if cache.get(mr_cache_key(wt, branch)) == nil then
				return false
			end
		end
	end
	return true
end

function M.pick_mrs(opts)
	opts = opts or {}
	if type(opts.preloaded) == "table" then
		show_mrs_picker(opts.preloaded, {
			scope = opts.scope or "tree",
			has_family = opts.has_family == true,
			scope_name = opts.scope_name or "All",
			warn = opts.warn,
			split = opts.split,
			cwd = opts.cwd,
		})
		return
	end

	local requested_scope = opts.scope or "tree"
	local force = opts.force == true
	local cwd = opts.cwd or vim.uv.cwd() or ""

	cli.list_workspaces(function(raw, err)
		if err then
			cli.notify("Failed to list workspaces: " .. err, vim.log.levels.ERROR)
			return
		end
		local visible = {}
		for _, wt in ipairs(raw) do
			if not wt.isArchived then
				table.insert(visible, wt)
			end
		end
		local current = cli.find_current_worktree(visible, cwd)
		local family, family_root = cli.get_family_subtree(visible, current)
		local has_family = family ~= nil and #family > 1
		local active_scope = (requested_scope == "tree" and has_family) and "tree" or "all"
		local scoped = active_scope == "tree" and family or visible
		local scope_name = (active_scope == "tree" and family_root)
				and (family_root.displayName or cli.repo_label(family_root))
			or "All"

		if force or not all_mrs_cached(scoped) then
			cli.notify(
				string.format(
					"Checking open MRs across %d %s...",
					#scoped,
					active_scope == "tree" and "tree worktrees" or "worktrees"
				),
				vim.log.levels.INFO
			)
		end

		fetch_mrs_parallel(scoped, function(mrs, warn)
			show_mrs_picker(mrs, {
				scope = active_scope,
				has_family = has_family,
				scope_name = scope_name,
				warn = warn,
				split = opts.split,
				cwd = cwd,
			})
		end, { force = force })
	end, { force = force })
end

M.fetch_mrs_parallel = fetch_mrs_parallel
M.show_mrs_picker = show_mrs_picker
M.message_bot_about_mr = message_bot_about_mr

return M
