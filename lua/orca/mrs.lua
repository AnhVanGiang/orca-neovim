local cli = require("orca.cli")
local chat = require("orca.chat")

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
	vim.fn.termopen({ "lazygit", "-p", path })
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
function M.open_diffview(path, target_branch)
	if type(path) ~= "string" or path == "" then
		cli.notify("No path for this workspace", vim.log.levels.WARN)
		return
	end
	resolve_base_ref(path, target_branch, function(base_ref)
		vim.cmd.tabnew()
		vim.cmd.tcd(vim.fn.fnameescape(path))
		local ok, err = pcall(vim.cmd, "DiffviewOpen " .. base_ref .. "...HEAD")
		if not ok then
			cli.notify("DiffviewOpen failed: " .. tostring(err), vim.log.levels.ERROR)
		end
	end)
end

local function fetch_mr_for_worktree(wt, cb)
	local branch = cli.short_branch(wt.branch)
	if cli.is_folder_workspace(wt) or branch == "" or DEFAULT_BRANCHES[branch] or type(wt.path) ~= "string" then
		cb({})
		return
	end
	if not vim.uv.fs_stat(wt.path) then
		cb({})
		return
	end

	local is_github = type(wt.projectId) == "string" and vim.startswith(wt.projectId, "github:")
	if is_github then
		if vim.fn.executable("gh") ~= 1 then
			cb({})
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
		}, { cwd = wt.path, text = true }, function(res)
			vim.schedule(function()
				if res.code ~= 0 then
					cb({})
					return
				end
				local ok, decoded = pcall(vim.json.decode, res.stdout or "")
				if not ok or type(decoded) ~= "table" then
					cb({})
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
				cb(out)
			end)
		end)
		return
	end

	if vim.fn.executable("glab") ~= 1 then
		cb({})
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
	}, { cwd = wt.path, text = true }, function(res)
		vim.schedule(function()
			if res.code ~= 0 then
				cb({})
				return
			end
			local ok, decoded = pcall(vim.json.decode, res.stdout or "")
			if not ok or type(decoded) ~= "table" then
				cb({})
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
			cb(out)
		end)
	end)
end

local function fetch_mrs_parallel(worktrees, cb)
	local queue = {}
	for _, wt in ipairs(worktrees) do
		local branch = cli.short_branch(wt.branch)
		if not cli.is_folder_workspace(wt) and branch ~= "" and not DEFAULT_BRANCHES[branch] then
			table.insert(queue, wt)
		end
	end
	if #queue == 0 then
		cb({})
		return
	end

	local results = {}
	local next_idx = 1
	local done = 0
	local concurrency = math.min(6, #queue)

	local function pump()
		while next_idx <= #queue and (next_idx - done - 1) < concurrency do
			local wt = queue[next_idx]
			next_idx = next_idx + 1
			fetch_mr_for_worktree(wt, function(found)
				for _, mr in ipairs(found) do
					table.insert(results, mr)
				end
				done = done + 1
				if done == #queue then
					table.sort(results, function(a, b)
						return (a.wt.lastActivityAt or 0) > (b.wt.lastActivityAt or 0)
					end)
					cb(results)
				else
					pump()
				end
			end)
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
			cli.notify("No bot found for this tree — use \\gM to pick a chat", vim.log.levels.WARN)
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

function M.pick_mrs(opts)
	opts = opts or {}
	local requested_scope = opts.scope or "tree"
	local cwd = vim.uv.cwd() or ""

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

		cli.notify(
			string.format(
				"Checking open MRs across %d %s...",
				#scoped,
				active_scope == "tree" and "tree worktrees" or "worktrees"
			),
			vim.log.levels.INFO
		)

		fetch_mrs_parallel(scoped, function(mrs)
			if #mrs == 0 then
				cli.notify("No open MRs/PRs found in this scope", vim.log.levels.INFO)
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

			local scope_name = (active_scope == "tree" and family_root)
					and (family_root.displayName or cli.repo_label(family_root))
				or "All"
			local title = string.format(
				"Orca MRs: %s (%d) · <CR> diffview · <C-l> lazygit · <C-b> browser · <C-m> bot",
				scope_name,
				#items
			)

			local has_snacks, snacks = pcall(require, "snacks")
			if has_snacks and snacks.picker then
				snacks.picker.pick({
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
							M.open_diffview(entry.mr.wt.path, entry.mr.target_branch)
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
							M.pick_mrs({ scope = active_scope == "tree" and "all" or "tree" })
						end,
					},
					win = {
						input = {
							keys = {
								["<C-l>"] = { "open_lazygit", mode = { "i", "n" } },
								["<C-b>"] = { "open_browser", mode = { "i", "n" } },
								["<C-m>"] = { "message_bot", mode = { "i", "n" } },
								["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
							},
						},
					},
				})
				return
			end

			vim.ui.select(items, {
				prompt = title,
				format_item = function(entry)
					return string.format("%s [%s] %s", entry.mr.ref_label, entry.repo, entry.mr.title)
				end,
			}, function(choice)
				if choice and choice.mr then
					M.open_diffview(choice.mr.wt.path, choice.mr.target_branch)
				end
			end)
		end)
	end)
end

M.fetch_mrs_parallel = fetch_mrs_parallel
M.message_bot_about_mr = message_bot_about_mr

return M
