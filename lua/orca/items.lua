local cli = require("orca.cli")
local chat = require("orca.chat")
local cache = require("orca.cache")
local mrs_mod = require("orca.mrs")

local M = {
	last_needs_you_count = 0,
	bot_needs_counts = {},
}

local item_config = {
	reply_nudge = false, -- false (clean replies, default) | string template with {number}/{status}
}

function M.configure(cfg)
	if type(cfg) == "table" and cfg.reply_nudge ~= nil then
		item_config.reply_nudge = cfg.reply_nudge
	end
end

local replied_items = {} -- [item_number] = { version = number|nil, replied_at = ms, status = string, raw_status = string }

function M.reset_counts()
	M.bot_needs_counts = {}
	M.last_needs_you_count = 0
	replied_items = {}
end

local function is_needs_you(status)
	return status == "needs-you" or status == "needs_you"
end

--- Mark an item with an optimistic local status (`replied`, `done`, `in-progress`, `waiting`, `planned`)
--- until Orca updates its version or real status.
local function mark_replied(item, optimistic_status)
	if type(item) ~= "table" or not item.number then
		return
	end
	local target = optimistic_status or (is_needs_you(item.status) and "replied" or nil)
	if not target then
		return
	end
	replied_items[item.number] = {
		version = tonumber(item.version),
		replied_at = vim.uv.now(),
		status = target,
		raw_status = item.status or "",
	}
end

local function clear_replied(item_number)
	if item_number ~= nil then
		replied_items[item_number] = nil
	end
end

--- Return effective display status (maps locally-updated items to their optimistic status until Orca catches up).
local function effective_status(item)
	if type(item) ~= "table" then
		return ""
	end
	local raw = item.status or ""
	local rec = item.number and replied_items[item.number] or nil
	if not rec then
		return raw
	end
	local expired = rec.replied_at and (vim.uv.now() - rec.replied_at) > 600000
	local ver = tonumber(item.version)
	local version_changed = rec.version ~= nil and ver ~= nil and ver > rec.version
	local status_changed = rec.raw_status ~= "" and raw ~= rec.raw_status
	if expired or version_changed or status_changed then
		replied_items[item.number] = nil
		return raw
	end
	return rec.status or "replied"
end

local function format_reply_payload(item, body_text, target_status)
	local text = tostring(body_text or "")
	if type(item) ~= "table" or not item.number then
		return text
	end
	if type(target_status) == "string" and target_status ~= "" then
		return text
			.. string.format(
				"\n\n_Updated from Neovim — please set item #%d status to %s._",
				item.number,
				target_status
			)
	end
	if not is_needs_you(item.status) then
		return text
	end
	local nudge = item_config.reply_nudge
	if type(nudge) ~= "string" or nudge == "" then
		return text
	end
	local rendered = nudge
		:gsub("{number}", tostring(item.number))
		:gsub("{status}", tostring(item.status or ""))
	return text .. "\n\n" .. rendered
end

local function recompute_total_needs()
	local total = 0
	for _, n in pairs(M.bot_needs_counts) do
		total = total + (tonumber(n) or 0)
	end
	M.last_needs_you_count = total
	return total
end

local STATUS_RANK = {
	["needs-you"] = 1,
	needs_you = 1,
	replied = 2,
	in_progress = 2,
	["in-progress"] = 2,
	waiting = 3,
	planned = 4,
	done = 5,
	canceled = 6,
}

local STATUS_BADGE = {
	["needs-you"] = { text = "! NEEDS YOU", hl = "DiagnosticError" },
	needs_you = { text = "! NEEDS YOU", hl = "DiagnosticError" },
	replied = { text = "◷ replied  ", hl = "DiagnosticInfo" },
	in_progress = { text = "● working  ", hl = "DiagnosticInfo" },
	["in-progress"] = { text = "● working  ", hl = "DiagnosticInfo" },
	waiting = { text = "◷ waiting  ", hl = "DiagnosticWarn" },
	planned = { text = "○ planned  ", hl = "Comment" },
	done = { text = "✓ done     ", hl = "DiagnosticOk" },
	canceled = { text = "× canceled ", hl = "Comment" },
}

local function latest_ask_from_events(events)
	if type(events) ~= "table" then
		return nil
	end
	for i = #events, 1, -1 do
		local ev = events[i]
		if type(ev.data) == "table" and type(ev.data.ask) == "table" and type(ev.data.ask.questions) == "table" then
			return ev.data.ask
		end
	end
	return nil
end

local function append_multiline(lines, text)
	if type(text) ~= "string" or text == "" then
		return
	end
	for _, sub in ipairs(cli.sanitize_lines({ text })) do
		table.insert(lines, sub)
	end
end

--- Normalize both Orca item question schemas into a unified `{ context, questions = { { prompt, options = { { label, detail, recommended } } } } }`.
--- Supports:
---   1) `item.question = { text, gist, decisions = { { question, replies = { { label, detail, recommended } } } } }`
---   2) `ask = { context, questions = { { prompt, options = { { label, detail } }, recommended = 0|1 } } }`
local function normalize_ask(raw_question, events)
	local raw = (type(raw_question) == "table" and raw_question) or latest_ask_from_events(events)
	if type(raw) ~= "table" then
		return nil
	end
	local out = {
		context = (type(raw.text) == "string" and raw.text ~= "" and raw.text)
			or (type(raw.context) == "string" and raw.context ~= "" and raw.context)
			or (type(raw.gist) == "string" and raw.gist ~= "" and raw.gist)
			or nil,
		questions = {},
	}
	if type(raw.decisions) == "table" and #raw.decisions > 0 then
		for _, d in ipairs(raw.decisions) do
			local opts = {}
			for _, rep in ipairs(d.replies or {}) do
				table.insert(opts, {
					label = rep.label or "",
					detail = rep.detail,
					recommended = rep.recommended == true,
				})
			end
			table.insert(out.questions, {
				prompt = d.question or d.prompt or "",
				options = opts,
			})
		end
	elseif type(raw.questions) == "table" and #raw.questions > 0 then
		for _, q in ipairs(raw.questions) do
			local opts = {}
			local raw_rec = q.recommended
			for oi, opt in ipairs(q.options or {}) do
				-- Orca emits 0-based `recommended` in events (e.g. 0 = first option); support boolean on option too.
				local is_rec = opt.recommended == true
					or (type(raw_rec) == "number" and ((raw_rec == 0 and oi == 1) or raw_rec == oi - 1))
				table.insert(opts, {
					label = opt.label or "",
					detail = opt.detail,
					recommended = is_rec,
				})
			end
			table.insert(out.questions, {
				prompt = q.prompt or q.question or "",
				options = opts,
			})
		end
	end
	if not out.context and #out.questions == 0 then
		return nil
	end
	return out
end

local function format_item_preview(item)
	local lines = {
		string.format("# #%d %s", item.number or 0, (item.title or ""):gsub("[\r\n]+", " ")),
		"",
		string.format("- **Bot:** %s", item._botName or (item.owner and item.owner.name) or ""),
		string.format("- **Status:** `%s`", item.status or ""),
	}
	if type(item.doneMeans) == "string" and item.doneMeans ~= "" then
		append_multiline(lines, "- **Done means:** " .. item.doneMeans)
	end
	if type(item.wait) == "table" and type(item.wait.text) == "string" and item.wait.text ~= "" then
		append_multiline(lines, "- **Waiting on:** " .. item.wait.text)
	end
	return lines
end

--- Parse a GitLab MR or GitHub PR URL into structured metadata.
local function parse_mr_url(url)
	if type(url) ~= "string" or url == "" then
		return nil
	end
	local clean = url:gsub("[#?].*$", "")
	-- GitLab: https://<host>/<group/sub/repo>/-/merge_requests/<num>
	local gl_host, gl_repo, gl_num = clean:match("^https?://([^/]+)/(.+)/%-/merge_requests/(%d+)")
	if gl_host and gl_repo and gl_num then
		local short_repo = gl_repo:match("([^/]+)$") or gl_repo
		return {
			forge = "gitlab",
			host = gl_host,
			repo_path = gl_host .. "/" .. gl_repo,
			repo = short_repo,
			number = tonumber(gl_num),
			ref_label = "!" .. gl_num,
			url = clean,
		}
	end
	-- GitHub: https://<host>/<owner>/<repo>/pull/<num>
	local gh_host, gh_owner, gh_repo, gh_num = clean:match("^https?://([^/]+)/([^/]+)/([^/]+)/pull/(%d+)")
	if gh_host and gh_owner and gh_repo and gh_num then
		return {
			forge = "github",
			host = gh_host,
			repo_path = gh_owner .. "/" .. gh_repo,
			repo = gh_repo,
			number = tonumber(gh_num),
			ref_label = "#" .. gh_num,
			url = clean,
		}
	end
	return nil
end

--- Extract all openable attachments (MRs/PRs, Markdown/local files, worker reports, URLs) from a bot item.
local function extract_attachments(item, events)
	local out = {}
	local seen = {}

	local function push(att)
		local key = att.kind .. ":" .. tostring(att.url or att.path or att.ref or att.title or "")
		if seen[key] then
			return
		end
		seen[key] = true
		table.insert(out, att)
	end

	local function try_push_url(raw_url, fallback_title)
		if type(raw_url) ~= "string" or raw_url == "" then
			return
		end
		local mr = parse_mr_url(raw_url)
		if mr then
			push({
				kind = "mr",
				icon = "🔀",
				forge = mr.forge,
				host = mr.host,
				repo_path = mr.repo_path,
				repo = mr.repo,
				number = mr.number,
				ref = mr.ref_label,
				title = (type(fallback_title) == "string" and fallback_title ~= "" and fallback_title ~= raw_url)
						and fallback_title
					or (mr.repo .. " " .. mr.ref_label),
				url = mr.url,
			})
		elseif raw_url:match("^https?://") then
			push({
				kind = "url",
				icon = "🔗",
				title = (type(fallback_title) == "string" and fallback_title ~= "") and fallback_title or raw_url,
				url = raw_url,
			})
		end
	end

	local function expand_home(p)
		if type(p) ~= "string" then
			return ""
		end
		if vim.startswith(p, "~/") then
			return (vim.uv.os_homedir() or "") .. p:sub(2)
		end
		return p
	end

	local function push_file(raw_path, fallback_title, must_exist)
		if type(raw_path) ~= "string" or raw_path == "" then
			return
		end
		local expanded = expand_home(raw_path)
		if must_exist then
			local st = vim.uv.fs_stat(expanded)
			if not (st and st.type == "file") then
				return
			end
		end
		local ext = (expanded:match("%.([%w]+)$") or ""):lower()
		push({
			kind = "file",
			icon = (ext == "md" or ext == "markdown") and "📝" or "📄",
			title = (type(fallback_title) == "string" and fallback_title ~= "") and fallback_title or vim.fs.basename(expanded),
			path = expanded,
			ext = ext,
		})
	end

	--- Scan free text (worker report bodies, item descriptions, question context) for
	--- MR/PR URLs and existing local file paths (e.g. `Wrote /path/to/runbook.md:` or `~/.agents/docs/...md`).
	local function scan_text_for_attachments(text)
		if type(text) ~= "string" or text == "" then
			return
		end
		-- 1. MR/PR URLs
		for raw_url in text:gmatch("https?://[^%s%)%]%>\"'`]+") do
			local cleaned = raw_url:gsub("[.,;:]+$", "")
			if parse_mr_url(cleaned) then
				try_push_url(cleaned)
			end
		end
		-- 2. Existing absolute or ~/ file paths with extensions
		for tok in text:gmatch("([~/][%w%._%-%+/]+%.[%a][%w]*)") do
			local cleaned = tok:gsub("[.,;:%)]+$", "")
			if not cleaned:match("^//") then
				push_file(cleaned, nil, true)
			end
		end
	end

	for idx, lk in ipairs(type(item) == "table" and item.links or {}) do
		if type(lk) == "table" then
			if lk.kind == "url" or lk.kind == "pr" or lk.kind == "mr" then
				try_push_url(lk.url or lk.ref, lk.title)
			elseif type(lk.pr) == "string" and lk.pr ~= "" then
				try_push_url(lk.pr, lk.title)
			elseif type(lk.pr) == "table" then
				try_push_url(lk.pr.url or lk.pr.web_url or lk.pr.ref, lk.pr.title or lk.title)
			end

			if lk.kind == "file" or (type(lk.path) == "string" and lk.path ~= "") then
				push_file(lk.path or lk.ref, lk.title, false)
			end

			if type(lk.report) == "table" and type(lk.report.body) == "string" and vim.trim(lk.report.body) ~= "" then
				scan_text_for_attachments(lk.report.body)
				local subj = (type(lk.report.subject) == "string" and vim.trim(lk.report.subject) ~= "")
						and vim.trim(lk.report.subject)
					or (type(lk.title) == "string" and lk.title ~= "" and lk.title)
					or ("Worker report #" .. tostring(idx))
				push({
					kind = "report",
					icon = "📋",
					ref = lk.ref or ("report-" .. tostring(idx)),
					title = subj,
					body = lk.report.body,
					state = lk.state,
					agent = lk.agent,
					item_number = item.number,
				})
			end
		end
	end

	if type(item) == "table" then
		scan_text_for_attachments(item.description)
		if type(item.question) == "table" then
			scan_text_for_attachments(item.question.context)
		end
	end

	for _, ev in ipairs(type(events) == "table" and events or {}) do
		if type(ev) == "table" and type(ev.data) == "table" and type(ev.data.files) == "table" then
			for _, f in ipairs(ev.data.files) do
				local fpath = type(f) == "string" and f or (type(f) == "table" and (f.path or f.filePath))
				push_file(fpath, type(f) == "table" and f.name or nil, false)
			end
		end
	end

	-- Sort MRs first, then local files/markdown, then worker reports, then generic URLs
	local order = { mr = 1, file = 2, report = 3, url = 4 }
	table.sort(out, function(a, b)
		local oa, ob = order[a.kind] or 9, order[b.kind] or 9
		if oa ~= ob then
			return oa < ob
		end
		return tostring(a.title or "") < tostring(b.title or "")
	end)
	return out
end

local function open_scratch_tab(uri, title_bar, lines, ft, split)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].buflisted = false
	vim.bo[buf].filetype = ft or "markdown"
	vim.b[buf].barbecue_entries = nil
	local name = (split or vim.fn.bufnr(uri) ~= -1) and (uri .. "/" .. buf) or uri
	pcall(vim.api.nvim_buf_set_name, buf, name)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, cli.sanitize_lines(lines))
	vim.bo[buf].modifiable = false
	local win
	if split then
		win = require("orca.split").open_window(split, buf)
		if not win then
			vim.api.nvim_buf_delete(buf, { force = true })
			return
		end
	else
		vim.cmd.tabnew()
		win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_buf(win, buf)
	end
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].winbar = title_bar
	local function close()
		if split and split.inline and vim.api.nvim_buf_is_valid(split.buffer) then
			vim.api.nvim_win_set_buf(win, split.buffer)
		elseif split then
			pcall(vim.api.nvim_win_close, win, false)
		elseif #vim.api.nvim_list_tabpages() > 1 then
			pcall(vim.cmd.tabclose)
		elseif vim.api.nvim_buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_delete, buf, { force = true })
		end
	end
	if split and split.preview then
		vim.keymap.set("n", "<Esc>", close, { buffer = buf, nowait = true, silent = true })
	end
	vim.keymap.set("n", "q", close, { buffer = buf, nowait = true, silent = true })
	return buf, win, close
end

local function mr_cache_id(att)
	if type(att) ~= "table" then
		return ""
	end
	return tostring(att.url or ((att.repo_path or att.repo or "repo") .. "#" .. tostring(att.number or "0")))
end

--- Cached MR/PR metadata fetch (`glab mr view` / `gh pr view`) backed by `orca.cache`.
local function fetch_mr_view(att, cb, opts)
	opts = opts or {}
	local view_cmd = nil
	if att.forge == "gitlab" and vim.fn.executable("glab") == 1 and att.number and att.repo_path then
		view_cmd = { "glab", "mr", "view", tostring(att.number), "--repo", att.repo_path, "--output", "json" }
	elseif att.forge == "github" and vim.fn.executable("gh") == 1 and att.url then
		view_cmd = {
			"gh",
			"pr",
			"view",
			att.url,
			"--json",
			"number,title,state,isDraft,author,headRefName,baseRefName,body,files,url",
		}
	end
	if not view_cmd then
		cb(nil, "no_cli")
		return
	end
	local key = "mr_view:" .. mr_cache_id(att)
	cache.fetch(key, {
		ttl = 120,
		force = opts.force == true,
		on_refresh = opts.on_refresh,
	}, function(done)
		vim.system(view_cmd, { text = true, timeout = 15000 }, function(res)
			vim.schedule(function()
				if res.code ~= 0 or not res.stdout or vim.trim(res.stdout) == "" then
					done(nil, vim.trim(res.stderr or "CLI error"))
					return
				end
				local ok_json, data = pcall(vim.json.decode, res.stdout)
				if not ok_json or type(data) ~= "table" then
					done(nil, "Invalid JSON from forge CLI")
					return
				end
				done(cli.strip_nil(data), nil)
			end)
		end)
	end, function(data, err, info)
		cb(data, err, info)
	end)
end

--- Cached MR/PR unified diff fetch (`glab mr diff` / `gh pr diff`) backed by `orca.cache`.
local function fetch_mr_diff(att, cb, opts)
	opts = opts or {}
	local diff_cmd = nil
	if att.forge == "gitlab" and vim.fn.executable("glab") == 1 and att.number and att.repo_path then
		diff_cmd = { "glab", "mr", "diff", tostring(att.number), "--repo", att.repo_path }
	elseif att.forge == "github" and vim.fn.executable("gh") == 1 and att.url then
		diff_cmd = { "gh", "pr", "diff", att.url }
	end
	if not diff_cmd then
		cb(nil, "no_cli")
		return
	end
	local key = "mr_diff:" .. mr_cache_id(att)
	cache.fetch(key, {
		ttl = 120,
		force = opts.force == true,
		on_refresh = opts.on_refresh,
	}, function(done)
		vim.system(diff_cmd, { text = true, timeout = 20000 }, function(res)
			vim.schedule(function()
				if res.code ~= 0 then
					done(nil, vim.trim(res.stderr or "CLI error"))
					return
				end
				local lines = cli.sanitize_lines({ res.stdout or "" })
				if #lines == 0 then
					lines = { "# Empty diff" }
				end
				done(lines, nil)
			end)
		end)
	end, function(lines, err, info)
		cb(lines, err, info)
	end)
end

--- Open native Neovim DiffviewOpen for an attached MR (resolves branches from cached MR view if needed).
local function open_mr_native_diff(att, mr_data)
	local function launch(data)
		local src = type(data) == "table" and (data.source_branch or data.headRefName) or att.source_branch
		local tgt = type(data) == "table" and (data.target_branch or data.baseRefName) or att.target_branch
		mrs_mod.open_mr_diffview({
			repo = att.repo,
			repo_path = att.repo_path,
			ref = att.ref,
			number = att.number,
			forge = att.forge,
			url = att.url,
			source_branch = src,
			target_branch = tgt,
		})
	end
	if type(mr_data) == "table" and (mr_data.source_branch or mr_data.headRefName) then
		launch(mr_data)
		return
	end
	fetch_mr_view(att, function(data)
		launch(data)
	end)
end

--- Open a cached unified diff for an attached MR/PR.
local function open_mr_diff(att, split)
	local label = (att.repo or "MR") .. " " .. (att.ref or "")
	local uri = "orca://mr/" .. (att.repo or "repo"):gsub("[^%w%-%._]", "_") .. "_" .. tostring(att.number or "0") .. "/diff"
	local winbar = "%#OrcaBrand# 🔀 Diff · " .. label:gsub("%%", "%%%%")
		.. " %=%#Comment# D:git diffview · r:refresh · b:browser · q:close "
	local buf, win = open_scratch_tab(uri, winbar, { "Loading diff…" }, "diff", split)
	if not buf then
		return
	end
	vim.wo[win].wrap = false
	require("orca.split").register_pane(buf, win, function(target)
		open_mr_diff(att, target)
	end)
	local function is_alive()
		return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
	end
	local function write(lines)
		if is_alive() then
			vim.bo[buf].modifiable = true
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, cli.sanitize_lines(lines))
			vim.bo[buf].modifiable = false
		end
	end
	local function refresh(force)
		fetch_mr_diff(att, function(lines, err)
			if lines then
				write(lines)
			elseif err == "no_cli" then
				write({ "Install gh or glab to load the diff, or press b to open the MR in your browser." })
			else
				write({ "Could not load diff: " .. tostring(err or "unknown error") })
			end
		end, { force = force, on_refresh = write })
	end
	local map = { buffer = buf, nowait = true, silent = true }
	for _, key in ipairs({ "r", "R" }) do
		vim.keymap.set("n", key, function()
			refresh(true)
		end, map)
	end
	vim.keymap.set("n", "D", function()
		open_mr_native_diff(att, cache.get("mr_view:" .. mr_cache_id(att)))
	end, map)
	vim.keymap.set("n", "b", function()
		if att.url then
			vim.ui.open(att.url)
		end
	end, map)
	refresh(false)
	return { win = win, is_alive = is_alive, refresh = refresh }
end

--- Open the cached MR/PR summary and its navigation actions.
local function open_mr_tab(att, split)
	local label = (att.repo or "MR") .. " " .. (att.ref or "")
	local uri = "orca://mr/" .. (att.repo or "repo"):gsub("[^%w%-%._]", "_") .. "_" .. tostring(att.number or "0")
	local wb = "%#OrcaBrand# 🔀 "
		.. label:gsub("%%", "%%%%")
		.. " %#WinBar#%%=%#Comment# d:diff · D:git diffview · r:refresh · b:browser · q:close "
	local buf, win = open_scratch_tab(uri, wb, {
		"# 🔀 " .. label,
		"",
		"- **URL:** " .. tostring(att.url or ""),
		"",
		"_Loading MR/PR details..._",
	}, "markdown", split)
	if not buf then
		return
	end
	require("orca.split").register_pane(buf, win, function(target)
		open_mr_tab(att, target)
	end)

	local latest_mr_data = nil
	local diff_view

	local function set_buf_lines(target_buf, new_lines)
		if not (target_buf and vim.api.nvim_buf_is_valid(target_buf)) then
			return
		end
		vim.bo[target_buf].modifiable = true
		vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, cli.sanitize_lines(new_lines))
		vim.bo[target_buf].modifiable = false
	end

	local function render_mr_data(data)
		latest_mr_data = data
		local title = data.title or label
		local state = data.state or ""
		local draft = (data.draft == true or data.isDraft == true) and " [Draft]" or ""
		local author = type(data.author) == "table" and (data.author.username or data.author.login or data.author.name) or ""
		local src = data.source_branch or data.headRefName or ""
		local tgt = data.target_branch or data.baseRefName or ""
		local desc = data.description or data.body or ""
		local out_lines = {
			"# 🔀 " .. (att.ref or "") .. " " .. tostring(title) .. draft,
			"",
			"- **State:** `" .. tostring(state) .. "`"
				.. (author ~= "" and (" · **Author:** @" .. author) or ""),
			(src ~= "" and tgt ~= "") and ("- **Branch:** `" .. src .. "` → `" .. tgt .. "`") or nil,
			"- **URL:** " .. tostring(data.web_url or data.url or att.url or ""),
			"- **Actions:** `d` cached unified diff · `D` native Neovim DiffviewOpen · `r` refresh · `b` browser · `q` close",
			"",
			"---",
			"",
		}
		local clean_out = {}
		for _, l in ipairs(out_lines) do
			if l ~= nil then
				table.insert(clean_out, l)
			end
		end
		if type(desc) == "string" and vim.trim(desc) ~= "" then
			append_multiline(clean_out, desc)
		else
			table.insert(clean_out, "_No description._")
		end
		if type(data.files) == "table" and #data.files > 0 then
			table.insert(clean_out, "")
			table.insert(clean_out, "## Changed files (" .. tostring(#data.files) .. ")")
			for _, f in ipairs(data.files) do
				local p = type(f) == "table" and f.path or tostring(f)
				local add = type(f) == "table" and tonumber(f.additions) or nil
				local del = type(f) == "table" and tonumber(f.deletions) or nil
				local stat = (add and del) and string.format(" (+%d -%d)", add, del) or ""
				table.insert(clean_out, "- `" .. p .. "`" .. stat)
			end
		end
		set_buf_lines(buf, clean_out)
	end

	local function show_diff_split(force)
		if diff_view and diff_view.is_alive() then
			vim.api.nvim_set_current_win(diff_view.win)
			if force then
				diff_view.refresh(true)
			end
			return
		end
		diff_view = open_mr_diff(att, require("orca.split").adjacent(win))
	end

	local function load_mr_view(force)
		fetch_mr_view(att, function(data, err)
			if not vim.api.nvim_buf_is_valid(buf) then
				return
			end
			if err == "no_cli" then
				set_buf_lines(buf, {
					"# 🔀 " .. label,
					"",
					"- **URL:** " .. tostring(att.url or ""),
					"",
					"_Install `glab` (GitLab) or `gh` (GitHub) to preview MR details & diffs inside Neovim. Press `D` for native git DiffviewOpen or `b` to open in browser._",
				})
				return
			end
			if err or type(data) ~= "table" then
				set_buf_lines(buf, {
					"# 🔀 " .. label,
					"",
					"- **URL:** " .. tostring(att.url or ""),
					"",
					"_Could not fetch MR details: " .. tostring(err or "CLI error") .. ". Press `D` for native git DiffviewOpen or `b` to open in browser._",
				})
				return
			end
			render_mr_data(data)
		end, {
			force = force == true,
			on_refresh = function(fresh)
				if vim.api.nvim_buf_is_valid(buf) and type(fresh) == "table" then
					render_mr_data(fresh)
				end
			end,
		})
	end

	vim.keymap.set("n", "b", function()
		if att.url then
			vim.ui.open(att.url)
		end
	end, { buffer = buf, nowait = true, silent = true })

	vim.keymap.set("n", "d", function()
		show_diff_split(false)
	end, { buffer = buf, nowait = true, silent = true })

	vim.keymap.set("n", "gD", function()
		open_mr_diff(att)
	end, { buffer = buf, nowait = true, silent = true })

	vim.keymap.set("n", "D", function()
		open_mr_native_diff(att, latest_mr_data)
	end, { buffer = buf, nowait = true, silent = true })

	vim.keymap.set("n", "r", function()
		cli.notify("Refreshing " .. label .. "…")
		load_mr_view(true)
		if diff_view and diff_view.is_alive() then
			show_diff_split(true)
		end
	end, { buffer = buf, nowait = true, silent = true })

	vim.keymap.set("n", "R", function()
		cli.notify("Refreshing " .. label .. "…")
		load_mr_view(true)
		if diff_view and diff_view.is_alive() then
			show_diff_split(true)
		end
	end, { buffer = buf, nowait = true, silent = true })

	load_mr_view(false)
end

--- Open an item attachment beside the current pane by default.
local function open_attachment(att, opts)
	opts = opts or {}
	if type(att) ~= "table" then
		return
	end
	local split = require("orca.split")
	local placement = not opts.new_tab and (opts.split or split.adjacent()) or nil
	if att.kind == "mr" then
		if opts.browser == true then
			vim.ui.open(att.url)
		elseif opts.native_diff == true then
			open_mr_native_diff(att)
		elseif opts.diff then
			open_mr_diff(att, placement)
		else
			open_mr_tab(att, placement)
		end
	elseif att.kind == "file" and type(att.path) == "string" and att.path ~= "" then
		local ext = (att.ext or ""):lower()
		if opts.browser or ext == "pdf" or ext == "png" or ext == "jpg" or ext == "jpeg" or ext == "gif" or ext == "webp" or ext == "html" then
			vim.ui.open(att.path)
		elseif opts.new_tab then
			vim.cmd("tabedit " .. vim.fn.fnameescape(att.path))
		else
			split.open_file(att.path, placement)
		end
	elseif att.kind == "report" then
		local uri = "orca://report/item_" .. tostring(att.item_number or 0) .. "_" .. tostring(att.ref or "1"):gsub("[^%w%-%._]", "_")
		local wb = "%#OrcaBrand# 📋 Report · "
			.. tostring(att.title or "Worker Report"):gsub("%%", "%%%%")
			.. " %#WinBar#%%=%#Comment# <CR>/o:open file/MR · q:close "
		local lines = {
			"# 📋 " .. tostring(att.title or "Worker Report"),
			"",
			(att.agent or att.state) and string.format("- **Agent:** `%s` · **State:** `%s`", att.agent or "worker", att.state or "") or nil,
			"",
			"---",
			"",
		}
		local clean = {}
		for _, l in ipairs(lines) do
			if l ~= nil then
				table.insert(clean, l)
			end
		end
		append_multiline(clean, att.body or "")
		local rbuf, rwin = open_scratch_tab(uri, wb, clean, "markdown", placement)
		if not rbuf then
			return
		end
		split.register_pane(rbuf, rwin, function(target)
			open_attachment(att, { split = target })
		end)
		chat.apply_chat_highlights(rbuf, nil, clean)
		local function open_report_link(new_tab)
			if not (vim.api.nvim_buf_is_valid(rbuf) and vim.api.nvim_win_is_valid(rwin)) then
				return
			end
			local pos = vim.api.nvim_win_get_cursor(rwin)
			local cur = vim.api.nvim_buf_get_lines(rbuf, pos[1] - 1, pos[1], false)[1] or ""
			local target = chat.resolve_link_in_line(cur, pos[2] + 1, vim.uv.cwd())
			local open_opts = split.destination(rwin, new_tab or "current")
			if target then
				chat.open_link(target, open_opts)
			else
				chat.pick_chat_links(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), vim.uv.cwd(), open_opts)
			end
		end
		split.bind_destinations(rbuf, open_report_link)
		vim.keymap.set("n", "<CR>", open_report_link, { buffer = rbuf, nowait = true, silent = true })
		vim.keymap.set("n", "gf", open_report_link, { buffer = rbuf, nowait = true, silent = true })
		vim.keymap.set("n", "gF", function()
			open_report_link(true)
		end, { buffer = rbuf, nowait = true, silent = true })
		vim.keymap.set("n", "o", function()
			if vim.api.nvim_buf_is_valid(rbuf) then
				chat.pick_chat_links(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), vim.uv.cwd(), split.destination(rwin, "current"))
			end
		end, { buffer = rbuf, nowait = true, silent = true })
	elseif att.url then
		vim.ui.open(att.url)
	end
end

--- Pick & open one of an item's attachments (opens immediately if there is only one).
local function pick_attachments(item, events, opts)
	opts = opts or {}
	if not opts.new_tab and not opts.split then
		opts = vim.tbl_extend("force", opts, { split = require("orca.split").adjacent() })
	end
	local atts = extract_attachments(item, events)
	if opts.only_kind then
		atts = vim.tbl_filter(function(a)
			return a.kind == opts.only_kind
		end, atts)
	end
	if #atts == 0 then
		cli.notify("No MRs, markdown docs, or reports attached to item #" .. tostring(item and item.number or ""), vim.log.levels.INFO)
		return
	end
	if #atts == 1 then
		open_attachment(atts[1], opts)
		return
	end

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		local picker_items = {}
		for _, a in ipairs(atts) do
			table.insert(picker_items, {
				text = table.concat({ a.kind, a.ref or "", a.repo or "", a.title or "", a.url or "", a.path or "" }, " "),
				att = a,
			})
		end
		snacks.picker.pick(require("orca.split").picker({
			title = string.format("Item #%d Attachments · <CR> open · <C-v>/<C-s> split · <C-t> tab · p preview", item.number or 0),
			items = picker_items,
			format = function(p)
				local a = p.att
				local tag = a.kind == "mr" and (a.ref or "MR") or a.kind
				return {
					{ a.icon .. " ", "Special" },
					{ string.format("%-8s ", tag), a.kind == "mr" and "DiagnosticInfo" or "Comment" },
					{ a.title or "", "Normal" },
					{ a.url and ("  " .. a.url) or (a.path and ("  " .. a.path) or ""), "Comment" },
				}
			end,
			confirm = function(picker, chosen)
				picker:close()
				if chosen and chosen.att then
					open_attachment(chosen.att, opts)
				end
			end,
			actions = {
				open_browser = function(picker, chosen)
					picker:close()
					if chosen and chosen.att then
						open_attachment(chosen.att, { browser = true })
					end
				end,
			},
			win = {
				input = {
					keys = {
						["<C-b>"] = { "open_browser", mode = { "i", "n" } },
					},
				},
			},
		}, opts, function(chosen, dest)
			open_attachment(chosen.att, dest)
		end))
		return
	end

	vim.ui.select(atts, {
		prompt = string.format("Open attachment on #%d:", item.number or 0),
		format_item = function(a)
			return string.format("%s [%s] %s", a.icon, a.ref or a.kind, a.title or a.url or a.path or "")
		end,
	}, function(choice)
		if choice then
			open_attachment(choice, opts)
		end
	end)
end

local function format_item_detail(item, events)
	local lines = format_item_preview(item)
	local ask = normalize_ask(item.question, events)
	local atts = extract_attachments(item, events)
	local att_line_map = {}

	-- Show active question/decisions first so the user immediately sees what needs a decision
	if ask then
		table.insert(lines, "")
		table.insert(lines, "## ❓ Needs Your Decision (press `a` to answer)")
		if type(ask.context) == "string" and ask.context ~= "" then
			table.insert(lines, "")
			append_multiline(lines, ask.context)
		end
		if #ask.questions > 0 then
			for idx, q in ipairs(ask.questions) do
				table.insert(lines, "")
				table.insert(lines, string.format("%d. **%s**", idx, (q.prompt or ""):gsub("[\r\n]+", " ")))
				for _, opt in ipairs(q.options or {}) do
					local rec = opt.recommended and " _(recommended)_" or ""
					local detail = (type(opt.detail) == "string" and opt.detail ~= "") and (" — " .. opt.detail) or ""
					append_multiline(lines, string.format("   - %s%s%s", opt.label or "", detail, rec))
				end
			end
		end
	end

	if #atts > 0 then
		table.insert(lines, "")
		table.insert(lines, "## 📎 Attachments (`<CR>` open · `D` git DiffviewOpen · `o` picker · `b` browser)")
		for _, a in ipairs(atts) do
			local suffix = a.url and (" — `" .. a.url .. "`") or (a.path and (" — `" .. a.path .. "`") or "")
			local label = (a.title or "attachment"):gsub("[\r\n]+", " ")
			local tag = a.kind == "mr" and ("`" .. (a.ref or "MR") .. "` ") or ""
			table.insert(lines, string.format("- %s %s**%s**%s", a.icon, tag, label, suffix))
			att_line_map[#lines] = a
		end
	end

	if type(item.description) == "string" and item.description ~= "" then
		table.insert(lines, "")
		table.insert(lines, "## Description")
		table.insert(lines, "")
		append_multiline(lines, item.description)
	end

	if type(item.links) == "table" and #item.links > 0 then
		table.insert(lines, "")
		table.insert(lines, "## Links")
		for _, lk in ipairs(item.links) do
			local title = (lk.title or lk.ref or lk.kind or "link"):gsub("[\r\n]+", " ")
			local state = lk.state and (" [" .. lk.state .. "]") or ""
			table.insert(lines, string.format("- **%s**%s", title, state))
			if type(lk.report) == "table" and type(lk.report.subject) == "string" then
				append_multiline(lines, "  - " .. lk.report.subject)
			end
		end
	end

	if type(events) == "table" and #events > 0 then
		table.insert(lines, "")
		table.insert(lines, "## Recent activity")
		local start_i = math.max(1, #events - 5)
		for i = start_i, #events do
			local ev = events[i]
			local actor = (ev.actor and ev.actor.kind) or "event"
			local text = ev.data and (ev.data.text or ev.data.status or ev.data.title) or ""
			if text ~= "" then
				table.insert(lines, string.format("- **[%s / %s]** %s", actor, ev.kind or "", text:gsub("[\r\n]+", " "):sub(1, 220)))
			end
		end
	end
	return lines, ask, atts, att_line_map
end

local function answer_item(item, ask, opts)
	opts = opts or {}
	local chat_id = item.chat and item.chat.id
	local bot_name = (item.owner and item.owner.name) or item._botName or "Bot"
	if not chat_id then
		cli.notify("Item #" .. tostring(item.number) .. " has no linked bot chat", vim.log.levels.WARN)
		return
	end

	local function deliver(body_text)
		local payload = format_reply_payload(item, body_text)
		chat.send_to_session(chat_id, bot_name, payload, function(ok, req_id)
			if ok then
				mark_replied(item)
				cache.invalidate("items:")
				if opts.on_sent then
					opts.on_sent(item)
				end
				-- Re-sync items once the bot finishes processing the reply so real Orca status replaces optimistic state
				if req_id then
					chat.wait_request(req_id, function()
						clear_replied(item.number)
						cache.invalidate("items:")
						if opts.on_sent then
							opts.on_sent(item)
						end
					end)
				end
			end
		end)
	end

	local questions = (ask and type(ask.questions) == "table") and ask.questions or {}
	if #questions == 0 then
		cli.open_composer({
			title = string.format("Reply on #%d (%s)", item.number, bot_name),
			footer = "<C-s>: send · <Esc>/q: cancel",
			on_submit = function(input)
				deliver(string.format("Re: item #%d (%s)\n\n%s", item.number, item.title or "", input))
			end,
		})
		return
	end

	local answers = {}
	local function ask_next(idx)
		if idx > #questions then
			local body = { string.format("Re: item #%d (%s)", item.number, item.title or ""), "" }
			for _, ans in ipairs(answers) do
				table.insert(body, ans)
			end
			deliver(table.concat(body, "\n"))
			return
		end

		local q = questions[idx]
		local choices = {}
		for oi, opt in ipairs(q.options or {}) do
			local label = opt.label or ""
			local detail = (type(opt.detail) == "string" and opt.detail ~= "") and (" — " .. opt.detail) or ""
			local rec = (opt.recommended == true or q.recommended == oi) and " (Recommended)" or ""
			table.insert(choices, { label = label, display = label .. detail .. rec })
		end
		table.insert(choices, { label = "__custom__", display = "Custom multi-line reply..." })

		vim.ui.select(choices, {
			prompt = string.format("Q%d/%d: %s", idx, #questions, q.prompt or ""),
			format_item = function(c)
				return c.display
			end,
		}, function(choice)
			if not choice then
				return
			end
			if choice.label == "__custom__" then
				cli.open_composer({
					title = string.format("Q%d/%d: %s", idx, #questions, (q.prompt or "Answer"):sub(1, 50)),
					footer = "<C-s>: confirm · <Esc>/q: cancel",
					on_submit = function(custom)
						table.insert(answers, string.format("%d. %s -> %s", idx, q.prompt or "", custom))
						ask_next(idx + 1)
					end,
				})
			else
				table.insert(answers, string.format("%d. %s -> %s", idx, q.prompt or "", choice.label))
				ask_next(idx + 1)
			end
		end)
	end

	ask_next(1)
end

--- Quick 1-click status setter (`s` on Items tab / item detail): asks the bot to set the item's status
--- (`done`, `in-progress`, `waiting`, `planned`) and updates the local optimistic badge immediately.
local function set_item_status(item, opts)
	opts = opts or {}
	if type(item) ~= "table" or not item.number then
		return
	end
	local chat_id = item.chat and item.chat.id
	local bot_name = (item.owner and item.owner.name) or item._botName or "Bot"
	if not chat_id then
		cli.notify("Item #" .. tostring(item.number) .. " has no linked bot chat", vim.log.levels.WARN)
		return
	end

	local choices = {
		{ status = "done", label = "✓ done — mark item completed / closed" },
		{ status = "in-progress", label = "● in-progress — continue working on item" },
		{ status = "waiting", label = "◷ waiting — waiting on external input / CI" },
		{ status = "planned", label = "○ planned — move back to planned backlog" },
	}
	vim.ui.select(choices, {
		prompt = string.format("Set status for item #%d (%s):", item.number, item.title or ""),
		format_item = function(c)
			return c.label
		end,
	}, function(choice)
		if not choice then
			return
		end
		local msg = string.format(
			"Re: item #%d (%s)\n\nPlease update item #%d status to `%s`.",
			item.number,
			item.title or "",
			item.number,
			choice.status
		)
		chat.send_to_session(chat_id, bot_name, msg, function(ok, req_id)
			if ok then
				mark_replied(item, choice.status)
				cache.invalidate("items:")
				if opts.on_sent then
					opts.on_sent(item, choice.status)
				end
				if req_id then
					chat.wait_request(req_id, function()
						clear_replied(item.number)
						cache.invalidate("items:")
						if opts.on_sent then
							opts.on_sent(item, choice.status)
						end
					end)
				end
			end
		end)
	end)
end

function M.open_item_detail(item_number, bot_name, opts)
	local function show_item_detail(item, events, opts)
		local lines, ask, atts, att_line_map = format_item_detail(item, events)

		local title = string.format("📋 %s · Item #%d [%s]", item._botName or "Bot", item.number, item.status or "")
		local footer = "a: answer · gs: status · <CR>/o: open MR/doc · d: diff · D: Diffview · b: browser · r: chat · O: GUI · q: close"
		local buf, win, close
		if opts.split or opts.new_tab then
			local winbar = "%#OrcaBrand# " .. title:gsub("%%", "%%%%") .. " %=%#Comment# " .. footer
			buf, win, close = open_scratch_tab("orca://item/" .. item.number, winbar, lines, "markdown", opts.split)
			if not buf then
				return
			end
			require("orca.split").register_pane(buf, win, function(target)
				show_item_detail(vim.deepcopy(item), events, { split = target })
			end)
		else
			buf, win, close = cli.open_float({ lines = lines, title = title, footer = footer, ft = "markdown" })
		end
		local function attachment_options(new_tab)
			local dest = require("orca.split").destination(win, new_tab)
			if vim.api.nvim_win_get_config(win).relative ~= "" and new_tab ~= "preview" then
				close()
			end
			return dest
		end

		local function open_reference(new_tab)
			local pos = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win) or { 1, 0 }
			local hovered = att_line_map[pos[1]]
			if hovered then
				open_attachment(hovered, attachment_options(new_tab))
				return
			end
			local cur = vim.api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1] or ""
			local inline_target = chat.resolve_link_in_line(cur, pos[2] + 1, vim.uv.cwd())
			if inline_target then
				chat.open_link(inline_target, attachment_options(new_tab))
				return
			end
			if #atts > 0 then
				pick_attachments(item, events, attachment_options(new_tab))
			end
		end
		local map = { buffer = buf, nowait = true, silent = true }
		require("orca.split").bind_destinations(buf, open_reference)
		vim.keymap.set("n", "<CR>", function() open_reference("current") end, map)
		vim.keymap.set("n", "gF", function()
			open_reference(true)
		end, map)

		vim.keymap.set("n", "o", function()
			pick_attachments(item, events, attachment_options("current"))
		end, map)

		local function open_diff(new_tab)
			local row = vim.api.nvim_win_get_cursor(win)[1]
			local hovered = att_line_map[row]
			local attachment_opts = attachment_options(new_tab)
			attachment_opts.diff = true
			if hovered and hovered.kind == "mr" then
				open_attachment(hovered, attachment_opts)
				return
			end
			attachment_opts.only_kind = "mr"
			pick_attachments(item, events, attachment_opts)
		end
		vim.keymap.set("n", "d", open_diff, map)
		vim.keymap.set("n", "gD", function()
			open_diff(true)
		end, map)

		vim.keymap.set("n", "D", function()
			local row = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win)[1] or 1
			local hovered = att_line_map[row]
			if hovered and hovered.kind == "mr" then
				close()
				open_attachment(hovered, { native_diff = true })
				return
			end
			close()
			pick_attachments(item, events, { only_kind = "mr", native_diff = true })
		end, { buffer = buf, nowait = true, silent = true })

		vim.keymap.set("n", "b", function()
			local row = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win)[1] or 1
			local hovered = att_line_map[row]
			if hovered and hovered.url then
				vim.ui.open(hovered.url)
				return
			end
			for _, a in ipairs(atts) do
				if a.url then
					vim.ui.open(a.url)
					return
				end
			end
			cli.notify("No MR or web URL attached to item #" .. tostring(item.number), vim.log.levels.INFO)
		end, { buffer = buf, nowait = true, silent = true })

		-- Keep detail float open while answering so user can read context & option details
		vim.keymap.set("n", "a", function()
			answer_item(item, ask, {
				on_sent = function(sent_item)
					close()
					if opts.on_sent then
						opts.on_sent(sent_item)
					end
				end,
			})
		end, { buffer = buf, nowait = true, silent = true })

		vim.keymap.set("n", "gs", function()
			set_item_status(item, {
				on_sent = function(sent_item)
					close()
					if opts.on_sent then
						opts.on_sent(sent_item)
					end
				end,
			})
		end, { buffer = buf, nowait = true, silent = true })

		vim.keymap.set("n", "r", function()
			close()
			if item.chat and item.chat.id then
				if opts.on_open_chat then
					opts.on_open_chat(item.chat.id, item._botName or "Bot")
				else
					chat.open_reader(item.chat.id, item._botName or "Bot")
				end
			end
		end, { buffer = buf, nowait = true, silent = true })

		local function open_gui()
			close()
			chat.focus_bot_chat_gui(item._botName or (item.owner and item.owner.name), item.chat and item.chat.id)
		end
		vim.keymap.set("n", "O", open_gui, { buffer = buf, nowait = true, silent = true })
		vim.keymap.set("n", "g", open_gui, { buffer = buf, nowait = true, silent = true })
	end

	cli.run({ "bot", "item", "show", tostring(item_number), "--json" }, function(res, err)
		if err then
			cli.notify("Failed to load item #" .. tostring(item_number) .. ": " .. err, vim.log.levels.ERROR)
			return
		end
		local item = res and res.item
		if not item then
			cli.notify("Item #" .. tostring(item_number) .. " not found", vim.log.levels.WARN)
			return
		end
		item._botName = bot_name or (item.owner and item.owner.name)
		show_item_detail(item, res.events or {}, opts or {})
	end)
end

local function fetch_items_for_bots(bot_names, cb, opts)
	opts = opts or {}
	if #bot_names == 0 then
		cb({})
		return
	end
	local all_items = {}
	local remaining = #bot_names
	local any_stale = false
	for _, bname in ipairs(bot_names) do
		cache.fetch("items:bot:" .. bname, {
			bucket = "items",
			force = opts.force,
			swr = opts.swr,
		}, function(done)
			cli.run({ "bot", "item", "list", "--bot", bname, "--limit", "50", "--json" }, function(res, err)
				if err then
					done(nil, err)
					return
				end
				local list = {}
				if res and type(res.items) == "table" then
					for _, it in ipairs(res.items) do
						it._botName = res.botName or bname
						table.insert(list, it)
					end
				end
				done(list, nil)
			end, { silent = opts.silent })
		end, function(list, _, info)
			if type(list) == "table" then
				local bot_ny = 0
				for _, it in ipairs(list) do
					table.insert(all_items, it)
					if is_needs_you(effective_status(it)) then
						bot_ny = bot_ny + 1
					end
				end
				-- Update only this bot's slice so single-bot fetches never wipe other bots' counts
				M.bot_needs_counts[bname] = bot_ny
			end
			if info and info.stale then
				any_stale = true
			end
			remaining = remaining - 1
			if remaining == 0 then
				table.sort(all_items, function(a, b)
					local ra = STATUS_RANK[effective_status(a)] or 99
					local rb = STATUS_RANK[effective_status(b)] or 99
					if ra ~= rb then
						return ra < rb
					end
					return (a.lastActivityAt or 0) > (b.lastActivityAt or 0)
				end)
				recompute_total_needs()
				cb(all_items)
				if any_stale and opts.on_refresh then
					vim.defer_fn(function()
						fetch_items_for_bots(bot_names, function(fresh)
							opts.on_refresh(fresh)
						end, { swr = false, silent = opts.silent })
					end, 800)
				end
			end
		end)
	end
end

local function show_items_picker(all_items, opts)
	local only_needs_you = opts.only_needs_you == true
	local filtered = {}
	local needs_count = 0
	for _, it in ipairs(all_items) do
		local eff = effective_status(it)
		if is_needs_you(eff) then
			needs_count = needs_count + 1
		end
		if not only_needs_you or is_needs_you(eff) then
			table.insert(filtered, it)
		end
	end

	if #filtered == 0 and only_needs_you then
		cli.notify("No items currently need you — showing all open items", vim.log.levels.INFO)
		only_needs_you = false
		filtered = all_items
	end
	if #filtered == 0 then
		cli.notify("No open bot items found", vim.log.levels.INFO)
		return
	end

	local items = {}
	for _, it in ipairs(filtered) do
		local badge = STATUS_BADGE[it.status] or { text = it.status or "", hl = "Comment" }
		local bname = it._botName or (it.owner and it.owner.name) or ""
		table.insert(items, {
			text = table.concat({ it.status or "", bname, "#" .. tostring(it.number or ""), it.title or "" }, " "),
			item = it,
			badge = badge,
			bot_name = bname,
			preview = { text = table.concat((format_item_detail(it, nil)), "\n"), ft = "markdown" },
		})
	end

	local scope_label = opts.scope == "all" and "All Bots" or (opts.bot_name or "Bot")
	local filter_hint = only_needs_you and "<C-n> all open" or ("<C-n> needs-you:" .. needs_count)
	local scope_hint = opts.has_bot and (opts.scope == "all" and "<C-a> this bot" or "<C-a> all bots") or ""
	local title = string.format(
		"Orca Items: %s (%d) · <CR> detail · <C-g> GUI · <C-r> refresh · %s%s",
		scope_label,
		#items,
		filter_hint,
		scope_hint ~= "" and (" · " .. scope_hint) or ""
	)

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		snacks.picker.pick(require("orca.split").picker({
			title = title,
			items = items,
			preview = "preview",
			format = function(entry)
				local it = entry.item
				local ret = {
					{ entry.badge.text, entry.badge.hl },
					{ string.format(" #%-3d ", it.number or 0), "Comment" },
				}
				if opts.scope == "all" then
					table.insert(ret, { "[" .. entry.bot_name .. "] ", "Special" })
				end
				table.insert(ret, { it.title or "", is_needs_you(it.status) and "Title" or "Normal" })
				return ret
			end,
			confirm = function(picker, entry)
				picker:close()
				if entry and entry.item then
					M.open_item_detail(entry.item.number, entry.bot_name, { split = opts.split })
				end
			end,
			actions = {
				open_gui = function(picker, entry)
					picker:close()
					if entry and entry.item then
						local it = entry.item
						chat.focus_bot_chat_gui(entry.bot_name, it.chat and it.chat.id)
					end
				end,
				toggle_needs_you = function(picker)
					picker:close()
					show_items_picker(all_items, vim.tbl_extend("force", opts, { only_needs_you = not only_needs_you }))
				end,
				toggle_scope = function(picker)
					if not opts.has_bot then
						return
					end
					picker:close()
					M.pick_items({
						scope = opts.scope == "all" and "bot" or "all",
						only_needs_you = only_needs_you,
						split = opts.split,
						cwd = opts.cwd,
					})
				end,
				refresh_items = function(picker)
					picker:close()
					M.pick_items({
						scope = opts.scope,
						only_needs_you = only_needs_you,
						force = true,
						split = opts.split,
						cwd = opts.cwd,
					})
				end,
			},
			win = {
				input = {
					keys = {
						["<C-g>"] = { "open_gui", mode = { "i", "n" } },
						["<C-n>"] = { "toggle_needs_you", mode = { "i", "n" } },
						["<C-a>"] = { "toggle_scope", mode = { "i", "n" } },
						["<C-r>"] = { "refresh_items", mode = { "i", "n" } },
					},
				},
			},
		}, opts, function(chosen, dest)
			M.open_item_detail(chosen.item.number, chosen.bot_name, dest)
		end))
		return
	end

	vim.ui.select(items, {
		prompt = title,
		format_item = function(entry)
			return string.format("%s #%d [%s] %s", entry.badge.text, entry.item.number or 0, entry.bot_name, entry.item.title or "")
		end,
	}, function(choice)
		if choice and choice.item then
			M.open_item_detail(choice.item.number, choice.bot_name, { split = opts.split })
		end
	end)
end

function M.pick_items(opts)
	opts = opts or {}
	if type(opts.preloaded) == "table" then
		show_items_picker(opts.preloaded, {
			scope = opts.scope or "bot",
			bot_name = opts.bot_name,
			has_bot = type(opts.bot_name) == "string" and opts.bot_name ~= "",
			only_needs_you = opts.only_needs_you == true,
			split = opts.split,
			cwd = opts.cwd,
		})
		return
	end

	local requested_scope = opts.scope or "bot"
	local only_needs_you = opts.only_needs_you == true
	local force = opts.force == true

	cli.resolve_current_bot(opts.cwd or vim.uv.cwd() or "", function(info)
		local bot_name = info and info.bot_name
		local has_bot = type(bot_name) == "string" and bot_name ~= ""
		local active_scope = (requested_scope == "bot" and has_bot) and "bot" or "all"

		if active_scope == "bot" then
			fetch_items_for_bots({ bot_name }, function(items)
				show_items_picker(items, {
					scope = "bot",
					bot_name = bot_name,
					has_bot = true,
					only_needs_you = only_needs_you,
					split = opts.split,
					cwd = opts.cwd,
				})
			end, { force = force })
			return
		end

		cli.list_bots(function(bots, err)
			if err then
				cli.notify("Failed to list Orca bots: " .. err, vim.log.levels.ERROR)
				return
			end
			local names = {}
			for _, b in ipairs(bots or {}) do
				if type(b.name) == "string" and b.name ~= "" then
					table.insert(names, b.name)
				end
			end
			fetch_items_for_bots(names, function(items)
				show_items_picker(items, {
					scope = "all",
					bot_name = bot_name,
					has_bot = has_bot,
					only_needs_you = only_needs_you,
				split = opts.split,
				cwd = opts.cwd,
				})
			end, { force = force })
		end, { force = force })
	end, { force = force })
end

M.mark_replied = mark_replied
M.clear_replied = clear_replied
M.effective_status = effective_status
M.format_reply_payload = format_reply_payload
M.set_item_status = set_item_status
M.parse_mr_url = parse_mr_url
M.extract_attachments = extract_attachments
M.open_attachment = open_attachment
M.pick_attachments = pick_attachments
M.fetch_mr_view = fetch_mr_view
M.fetch_mr_diff = fetch_mr_diff
M.open_mr_native_diff = open_mr_native_diff
M.fetch_items_for_bots = fetch_items_for_bots
M.show_items_picker = show_items_picker

return M
