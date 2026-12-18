local cli = require("orca.cli")
local chat = require("orca.chat")

local M = {}

M.NS = vim.api.nvim_create_namespace("orca_comments")

local config = {
	sign_text = "◆",
	max_snippet_lines = 3,
	virt_max_len = 64,
	highlight_line = true,
}

local comments = {}
local next_id = 1
local git_cache = {}
local augroup = nil

local function get_hl(name)
	local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
	return ok and type(hl) == "table" and hl or {}
end

local function blend_color(fg, bg, alpha)
	if type(fg) ~= "number" or type(bg) ~= "number" then
		return nil
	end
	local fr, fg_c, fb = math.floor(fg / 65536) % 256, math.floor(fg / 256) % 256, fg % 256
	local br, bg_c, bb = math.floor(bg / 65536) % 256, math.floor(bg / 256) % 256, bg % 256
	local r = math.floor(fr * alpha + br * (1 - alpha) + 0.5)
	local g = math.floor(fg_c * alpha + bg_c * (1 - alpha) + 0.5)
	local b = math.floor(fb * alpha + bb * (1 - alpha) + 0.5)
	return r * 65536 + g * 256 + b
end

local function ensure_highlights()
	local normal = get_hl("Normal")
	local cursorline = get_hl("CursorLine")
	local info = get_hl("DiagnosticInfo")
	local comment = get_hl("Comment")

	vim.api.nvim_set_hl(0, "OrcaCommentSign", { default = true, fg = info.fg, bold = true })
	vim.api.nvim_set_hl(0, "OrcaCommentVirt", { default = true, fg = comment.fg, italic = true })
	vim.api.nvim_set_hl(0, "OrcaCommentLine", {
		default = true,
		bg = blend_color(info.fg, normal.bg or cursorline.bg, 0.09) or cursorline.bg,
	})
end

local function read_first_line(path)
	local ok, lines = pcall(vim.fn.readfile, path, "", 1)
	if ok and type(lines) == "table" and lines[1] then
		return vim.trim(lines[1])
	end
	return nil
end

--- Resolve a buffer's underlying filesystem path, including `diffview://` virtual buffers.
--- Captures `diff_rev` and `diff_side = "old"` when annotating a non-working-tree diffview revision.
function M.resolve_buffer_path(bufnr, fallback_cwd)
	bufnr = bufnr or 0
	local raw = vim.api.nvim_buf_get_name(bufnr)
	local cwd = fallback_cwd or vim.uv.cwd() or ""
	if raw == "" then
		return { file = "", is_diffview = false, diff_rev = nil, diff_side = nil, raw_name = "" }
	end

	if vim.startswith(raw, "diffview://") then
		local stripped = raw:sub(#"diffview://" + 1)

		-- Worktree diffview URI: <main>/.git/worktrees/<wt>/<rev>/<rel> or //
		local main_root, wt_name, wt_rest = stripped:match("^(.-)/%.git/worktrees/([^/]+)/(.+)$")
		if main_root and wt_name and wt_rest then
			local rev, rel = wt_rest:match("^([^/]+)/(.+)$")
			if not rel then
				rev = ""
				rel = wt_rest:match("^/(.+)$") or wt_rest
			end
			local diff_side = (rev ~= "" and rev ~= nil) and "old" or nil
			local gitdir_file = main_root .. "/.git/worktrees/" .. wt_name .. "/gitdir"
			local wt_gitfile = read_first_line(gitdir_file)
			if wt_gitfile and wt_gitfile ~= "" then
				local wt_root = vim.fs.dirname(wt_gitfile)
				return {
					file = cli.normalize_path(wt_root .. "/" .. rel),
					is_diffview = true,
					diff_rev = rev ~= "" and rev or nil,
					diff_side = diff_side,
					raw_name = raw,
				}
			end
			if cwd ~= "" and vim.uv.fs_stat(cwd .. "/" .. rel) then
				return {
					file = cli.normalize_path(cwd .. "/" .. rel),
					is_diffview = true,
					diff_rev = rev ~= "" and rev or nil,
					diff_side = diff_side,
					raw_name = raw,
				}
			end
			return {
				file = cli.normalize_path(main_root .. "/" .. rel),
				is_diffview = true,
				diff_rev = rev ~= "" and rev or nil,
				diff_side = diff_side,
				raw_name = raw,
			}
		end

		-- Standard repo diffview URI: <root>/.git/<rev>/<rel> or <root>/.git//<rel>
		local repo_root, rest = stripped:match("^(.-)/%.git/(.+)$")
		if repo_root and rest then
			local rev, rel = rest:match("^([^/]+)/(.+)$")
			if not rel then
				rev = ""
				rel = rest:match("^/(.+)$") or rest
			end
			local diff_side = (rev ~= "" and rev ~= nil) and "old" or nil
			if repo_root ~= "" and rel ~= "" then
				return {
					file = cli.normalize_path(repo_root .. "/" .. rel),
					is_diffview = true,
					diff_rev = rev ~= "" and rev or nil,
					diff_side = diff_side,
					raw_name = raw,
				}
			end
		end

		return { file = cli.normalize_path(stripped), is_diffview = true, diff_rev = nil, diff_side = nil, raw_name = raw }
	end

	return { file = cli.normalize_path(raw), is_diffview = false, diff_rev = nil, diff_side = nil, raw_name = raw }
end

function M.clear_git_cache()
	git_cache = {}
end

local GIT_CACHE_TTL_SEC = 10

local function git_stdout(dir, args)
	local cmd = vim.list_extend({ "git", "-C", dir }, args)
	local ok, res = pcall(function()
		return vim.system(cmd, { text = true }):wait(1500)
	end)
	if ok and res and res.code == 0 and type(res.stdout) == "string" then
		return vim.trim(res.stdout)
	end
	return ""
end

local function resolve_git_context(abs_file, fallback_cwd)
	local dir = (abs_file ~= "" and vim.fs.dirname(abs_file)) or fallback_cwd or vim.uv.cwd() or ""
	if dir == "" then
		return { root = "", repo = "workspace", branch = "" }
	end
	local cached = git_cache[dir]
	local now = os.time()
	if cached and (now - (cached._ts or 0)) < GIT_CACHE_TTL_SEC then
		return cached
	end

	local top = ""
	if vim.uv.fs_stat(dir) then
		top = git_stdout(dir, { "rev-parse", "--show-toplevel" })
	end
	local root = top ~= "" and cli.normalize_path(top) or cli.normalize_path(fallback_cwd or dir)
	local branch = ""
	if top ~= "" then
		branch = git_stdout(top, { "branch", "--show-current" })
		if branch == "" then
			branch = git_stdout(top, { "rev-parse", "--short", "HEAD" })
		end
	end
	local repo = cli.repo_label({ path = root })
	if repo == "" then
		repo = vim.fs.basename(root)
	end
	local info = { root = root, repo = repo ~= "" and repo or "workspace", branch = cli.short_branch(branch), _ts = now }
	git_cache[dir] = info
	return info
end

local function relative_path(abs_file, root)
	if abs_file == "" then
		return ""
	end
	local norm_file = cli.normalize_path(abs_file)
	local norm_root = cli.normalize_path(root or "")
	if norm_root ~= "" and vim.startswith(norm_file, norm_root .. "/") then
		return norm_file:sub(#norm_root + 2)
	end
	local cwd = cli.normalize_path(vim.uv.cwd() or "")
	if cwd ~= "" and vim.startswith(norm_file, cwd .. "/") then
		return norm_file:sub(#cwd + 2)
	end
	return abs_file
end

--- Extract a compact snippet (default max 3 lines) for a single line or line range.
function M.extract_snippet(lines, start_line, end_line, max_lines)
	max_lines = max_lines or config.max_snippet_lines or 3
	if type(lines) ~= "table" or #lines == 0 then
		return { lines = {}, start_line = start_line or 1, end_line = end_line or 1, truncated = 0 }
	end
	local total = #lines
	local s = math.max(1, math.min(start_line or 1, total))
	local e = math.max(s, math.min(end_line or s, total))

	local out = {}
	if s == e then
		local win_start = math.max(1, s - math.floor((max_lines - 1) / 2))
		local win_end = math.min(total, win_start + max_lines - 1)
		if (win_end - win_start + 1) < max_lines then
			win_start = math.max(1, win_end - max_lines + 1)
		end
		for i = win_start, win_end do
			table.insert(out, lines[i])
		end
		return { lines = out, start_line = win_start, end_line = win_end, truncated = 0 }
	end

	local span = e - s + 1
	local take = math.min(span, max_lines)
	for i = s, s + take - 1 do
		table.insert(out, lines[i])
	end
	return { lines = out, start_line = s, end_line = s + take - 1, truncated = math.max(0, span - take) }
end

local function one_line_preview(text)
	local first = vim.split(vim.trim(text or ""), "\n", { plain = true })[1] or ""
	local max_len = config.virt_max_len or 64
	if #first > max_len then
		return first:sub(1, max_len - 1) .. "…"
	end
	return first
end

local function attach_extmark(comment, bufnr)
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
		return
	end
	ensure_highlights()
	comment.marks = comment.marks or {}
	local old_id = comment.marks[bufnr]
	if old_id then
		pcall(vim.api.nvim_buf_del_extmark, bufnr, M.NS, old_id)
		comment.marks[bufnr] = nil
	end

	local line_count = vim.api.nvim_buf_line_count(bufnr)
	if line_count <= 0 then
		return
	end
	local s_row = math.max(0, math.min((comment.start_line or 1) - 1, line_count - 1))
	local e_row = math.max(s_row, math.min((comment.end_line or comment.start_line or 1) - 1, line_count - 1))
	local sign = config.sign_text or "◆"
	local preview = one_line_preview(comment.text)
	local virt = "  " .. sign .. " " .. preview

	local ext_opts = {
		end_row = e_row,
		end_col = 0,
		right_gravity = true,
		end_right_gravity = true,
		sign_text = sign,
		sign_hl_group = "OrcaCommentSign",
		virt_text = { { virt, "OrcaCommentVirt" } },
		virt_text_pos = "eol",
		priority = 200,
	}
	if config.highlight_line ~= false then
		ext_opts.line_hl_group = "OrcaCommentLine"
	end
	local ok, mark_id = pcall(vim.api.nvim_buf_set_extmark, bufnr, M.NS, s_row, 0, ext_opts)
	if ok and mark_id then
		comment.marks[bufnr] = mark_id
	end
end

local function detach_all_extmarks(comment)
	if type(comment.marks) ~= "table" then
		return
	end
	for bufnr, mark_id in pairs(comment.marks) do
		if vim.api.nvim_buf_is_valid(bufnr) then
			pcall(vim.api.nvim_buf_del_extmark, bufnr, M.NS, mark_id)
		end
	end
	comment.marks = {}
end

local function refresh_comment_marks(comment)
	for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(bufnr) then
			local info = M.resolve_buffer_path(bufnr)
			if comment.diff_side == "old" then
				-- Old-revision diff comments belong only to that exact revision buffer.
				if info.raw_name ~= "" and info.raw_name == comment.source_raw_name then
					attach_extmark(comment, bufnr)
				end
			elseif info.file ~= "" and info.file == comment.file and info.diff_side ~= "old" then
				attach_extmark(comment, bufnr)
			end
		end
	end
end

local function read_lines_for_comment(comment)
	-- Old-revision diff comments keep their captured old-side snippet unless that exact buffer is still loaded.
	if comment.diff_side == "old" then
		for bufnr in pairs(comment.marks or {}) do
			if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
				local ok, lines = pcall(vim.api.nvim_buf_get_lines, bufnr, 0, -1, false)
				if ok and type(lines) == "table" then
					return lines
				end
			end
		end
		return nil
	end

	-- Prefer a loaded non-diffview buffer, then any attached buffer, then disk file.
	local primary_buf = nil
	local fallback_buf = nil
	for bufnr in pairs(comment.marks or {}) do
		if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
			local raw = vim.api.nvim_buf_get_name(bufnr)
			if not vim.startswith(raw, "diffview://") then
				primary_buf = bufnr
				break
			elseif not fallback_buf then
				fallback_buf = bufnr
			end
		end
	end
	local buf = primary_buf or fallback_buf
	if buf then
		local ok, lines = pcall(vim.api.nvim_buf_get_lines, buf, 0, -1, false)
		if ok and type(lines) == "table" then
			return lines
		end
	end
	if comment.file ~= "" and vim.uv.fs_stat(comment.file) then
		local ok, lines = pcall(vim.fn.readfile, comment.file)
		if ok and type(lines) == "table" then
			return lines
		end
	end
	return nil
end

--- Synchronize line ranges and snippets from live buffer extmarks.
function M.sync_positions()
	for _, c in ipairs(comments) do
		local chosen_buf = nil
		local chosen_mark = nil
		for bufnr, mark_id in pairs(c.marks or {}) do
			if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
				local raw = vim.api.nvim_buf_get_name(bufnr)
				if not vim.startswith(raw, "diffview://") then
					chosen_buf = bufnr
					chosen_mark = mark_id
					break
				elseif not chosen_buf then
					chosen_buf = bufnr
					chosen_mark = mark_id
				end
			else
				c.marks[bufnr] = nil
			end
		end

		if chosen_buf and chosen_mark then
			local pos = vim.api.nvim_buf_get_extmark_by_id(chosen_buf, M.NS, chosen_mark, { details = true })
			if type(pos) == "table" and pos[1] ~= nil then
				local new_start = pos[1] + 1
				local new_end = (pos[3] and pos[3].end_row ~= nil) and (pos[3].end_row + 1) or new_start
				c.start_line = new_start
				c.end_line = math.max(new_start, new_end)
			end
		end

		local lines = read_lines_for_comment(c)
		if lines then
			c.snippet = M.extract_snippet(lines, c.start_line, c.end_line)
		end
	end
end

function M.reattach_buffer(bufnr)
	bufnr = bufnr or vim.api.nvim_get_current_buf()
	if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
		return
	end
	local info = M.resolve_buffer_path(bufnr)
	if info.file == "" then
		return
	end
	for _, c in ipairs(comments) do
		local matches = false
		if c.diff_side == "old" then
			matches = info.raw_name ~= "" and info.raw_name == c.source_raw_name
		else
			matches = c.file == info.file and info.diff_side ~= "old"
		end
		if matches and not (c.marks and c.marks[bufnr]) then
			attach_extmark(c, bufnr)
		end
	end
end

local function format_loc(display_path, start_line, end_line, diff_rev)
	local base
	if start_line == end_line or not end_line then
		base = string.format("%s:%d", display_path, start_line)
	else
		base = string.format("%s:L%d-L%d", display_path, start_line, end_line)
	end
	if type(diff_rev) == "string" and diff_rev ~= "" then
		return string.format("%s (diff %s)", base, diff_rev)
	end
	return base
end

local function open_comment_input(opts, on_submit)
	local buf = vim.api.nvim_create_buf(false, true)
	cli.configure_input_buffer(buf, "orca-input")

	local initial = opts.initial_text and vim.split(opts.initial_text, "\n", { plain = true }) or { "" }
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial)

	local width = math.min(76, math.max(44, math.floor(vim.o.columns * 0.6)))
	local height = math.min(10, math.max(4, #initial + 2))
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2),
		col = math.floor((vim.o.columns - width) / 2),
		style = "minimal",
		border = "rounded",
		title = " " .. (opts.title or "Orca Review Comment") .. " ",
		title_pos = "center",
		footer = " <C-s>: save · <CR> (normal): save · q / <Esc>: cancel ",
		footer_pos = "center",
	})
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true

	local closed = false
	local function close()
		if closed then
			return
		end
		closed = true
		vim.cmd("stopinsert")
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end

	local function submit()
		local raw_lines = vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or {}
		local text = vim.trim(table.concat(raw_lines, "\n"))
		close()
		if text ~= "" then
			on_submit(text)
		end
	end

	local map_opts = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set({ "n", "i" }, "<C-s>", submit, map_opts)
	vim.keymap.set({ "n", "i" }, "<C-CR>", submit, map_opts)
	vim.keymap.set("n", "<CR>", submit, map_opts)
	vim.keymap.set("n", "q", close, map_opts)
	vim.keymap.set("n", "<Esc>", close, map_opts)

	vim.api.nvim_win_set_cursor(win, { #initial, #initial[#initial] })
	vim.cmd("startinsert!")
end

local function create_comment_record(bufnr, start_line, end_line, text)
	local info = M.resolve_buffer_path(bufnr)
	if info.file == "" then
		cli.notify("Current buffer has no file path to annotate", vim.log.levels.WARN)
		return nil
	end

	local git = resolve_git_context(info.file)
	local display_path = relative_path(info.file, git.root)
	local buf_lines = vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_get_lines(bufnr, 0, -1, false) or {}
	local ft = vim.api.nvim_buf_is_valid(bufnr) and (vim.bo[bufnr].filetype or "") or ""

	local comment = {
		id = next_id,
		file = info.file,
		display_path = display_path,
		worktree_path = git.root,
		repo = git.repo,
		branch = git.branch,
		start_line = start_line,
		end_line = end_line,
		text = vim.trim(text),
		snippet = M.extract_snippet(buf_lines, start_line, end_line),
		filetype = ft,
		marks = {},
		diffview = info.is_diffview,
		diff_rev = info.diff_rev,
		diff_side = info.diff_side,
		source_raw_name = info.raw_name,
		created_at = os.time(),
	}
	next_id = next_id + 1
	table.insert(comments, comment)
	attach_extmark(comment, bufnr)
	refresh_comment_marks(comment)
	return comment
end

--- Action 1: Add a review comment on current line (Normal) or selected range (Visual / range).
function M.add(opts)
	opts = opts or {}
	local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
	local info = M.resolve_buffer_path(bufnr)
	if info.file == "" then
		cli.notify("Current buffer has no file path to annotate", vim.log.levels.WARN)
		return nil
	end

	local start_line, end_line
	if type(opts.start_line) == "number" then
		start_line = opts.start_line
		end_line = opts.end_line or start_line
	elseif opts.visual then
		start_line = vim.fn.line("v")
		end_line = vim.fn.line(".")
		local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
		vim.api.nvim_feedkeys(esc, "nx", false)
	else
		start_line = vim.api.nvim_win_get_cursor(0)[1]
		end_line = start_line
	end
	if start_line > end_line then
		start_line, end_line = end_line, start_line
	end

	if type(opts.text) == "string" then
		local trimmed = vim.trim(opts.text)
		if trimmed == "" then
			return nil
		end
		return create_comment_record(bufnr, start_line, end_line, trimmed)
	end

	local git = resolve_git_context(info.file)
	local loc = format_loc(relative_path(info.file, git.root), start_line, end_line)
	open_comment_input({ title = "Comment · " .. loc }, function(text)
		local created = create_comment_record(bufnr, start_line, end_line, text)
		if created then
			cli.notify(string.format("Queued comment #%d on %s (%d total)", created.id, loc, #comments))
		end
	end)
	return nil
end

function M.find_by_id(id)
	for idx, c in ipairs(comments) do
		if c.id == id then
			return c, idx
		end
	end
	return nil, nil
end

--- Edit an existing comment by id (programmatic `opts.text` or floating input).
function M.edit(id, opts)
	opts = opts or {}
	local comment = M.find_by_id(id)
	if not comment then
		return false
	end
	M.sync_positions()
	if type(opts.text) == "string" then
		local trimmed = vim.trim(opts.text)
		if trimmed == "" then
			return false
		end
		comment.text = trimmed
		refresh_comment_marks(comment)
		return true
	end

	local loc = format_loc(comment.display_path, comment.start_line, comment.end_line)
	open_comment_input({
		title = "Edit Comment #" .. comment.id .. " · " .. loc,
		initial_text = comment.text,
	}, function(text)
		comment.text = text
		refresh_comment_marks(comment)
		cli.notify("Updated comment #" .. comment.id)
		if opts.on_done then
			opts.on_done(comment)
		end
	end)
	return true
end

--- Delete a single comment by id and remove its extmarks.
function M.delete(id)
	local comment, idx = M.find_by_id(id)
	if not comment then
		return false
	end
	detach_all_extmarks(comment)
	table.remove(comments, idx)
	return true
end

--- Delete a specific set of comment ids (used to clear only the batch actually sent).
function M.delete_many(ids)
	local id_set = {}
	for _, id in ipairs(ids or {}) do
		id_set[id] = true
	end
	local kept = {}
	for _, c in ipairs(comments) do
		if id_set[c.id] then
			detach_all_extmarks(c)
		else
			table.insert(kept, c)
		end
	end
	comments = kept
end

--- Clear all queued comments and remove all extmarks.
function M.clear()
	for _, c in ipairs(comments) do
		detach_all_extmarks(c)
	end
	comments = {}
end

function M.count()
	return #comments
end

function M.get_all()
	M.sync_positions()
	local out = {}
	for _, c in ipairs(comments) do
		table.insert(out, c)
	end
	return out
end

local function safe_fence(snip_lines)
	local max_ticks = 2
	for _, l in ipairs(snip_lines or {}) do
		for run in tostring(l):gmatch("`+") do
			if #run > max_ticks then
				max_ticks = #run
			end
		end
	end
	return string.rep("`", math.max(3, max_ticks + 1))
end

--- Format comments into a structured markdown batch grouped by repo/branch with file:L1-L2 + 3-line snippet.
function M.format_batch(list)
	list = list or M.get_all()
	if #list == 0 then
		return ""
	end

	local groups = {}
	local group_order = {}
	for _, c in ipairs(list) do
		local repo = (type(c.repo) == "string" and c.repo ~= "") and c.repo or "workspace"
		local branch = (type(c.branch) == "string" and c.branch ~= "") and c.branch or ""
		local key = repo .. "\0" .. branch
		if not groups[key] then
			groups[key] = { repo = repo, branch = branch, items = {} }
			table.insert(group_order, key)
		end
		table.insert(groups[key].items, c)
	end

	local lines = {
		string.format("Code review comments (%d):", #list),
	}
	local num = 0
	for _, key in ipairs(group_order) do
		local g = groups[key]
		table.sort(g.items, function(a, b)
			if a.display_path ~= b.display_path then
				return (a.display_path or "") < (b.display_path or "")
			end
			if a.start_line ~= b.start_line then
				return (a.start_line or 0) < (b.start_line or 0)
			end
			return (a.id or 0) < (b.id or 0)
		end)

		table.insert(lines, "")
		if g.branch ~= "" then
			table.insert(lines, string.format("### `%s` (branch `%s`)", g.repo, g.branch))
		else
			table.insert(lines, string.format("### `%s`", g.repo))
		end

		for _, c in ipairs(g.items) do
			num = num + 1
			local loc = format_loc(c.display_path or c.file, c.start_line, c.end_line, c.diff_rev)
			table.insert(lines, "")
			table.insert(lines, string.format("%d. `%s`", num, loc))

			local snip = c.snippet
			if type(snip) == "table" and type(snip.lines) == "table" and #snip.lines > 0 then
				local fence = safe_fence(snip.lines)
				table.insert(lines, fence .. (c.filetype or ""))
				for _, sl in ipairs(snip.lines) do
					table.insert(lines, sl)
				end
				if type(snip.truncated) == "number" and snip.truncated > 0 then
					table.insert(lines, string.format("... (+%d more lines)", snip.truncated))
				end
				table.insert(lines, fence)
			end

			table.insert(lines, "Comment: " .. (c.text or ""))
		end
	end

	return table.concat(lines, "\n")
end

local function build_comment_preview(c)
	local loc = format_loc(c.display_path or c.file, c.start_line, c.end_line)
	local header = c.branch and c.branch ~= "" and string.format("%s (%s)", c.repo or "", c.branch) or (c.repo or "")
	local lines = {
		"# " .. loc,
		"",
		"- **Repo:** `" .. header .. "`",
		"- **Comment:**",
		"",
	}
	for _, l in ipairs(vim.split(c.text or "", "\n", { plain = true })) do
		table.insert(lines, l)
	end
	if type(c.snippet) == "table" and type(c.snippet.lines) == "table" and #c.snippet.lines > 0 then
		table.insert(lines, "")
		table.insert(lines, "## Snippet")
		table.insert(lines, "")
		table.insert(lines, "```" .. (c.filetype or ""))
		for _, sl in ipairs(c.snippet.lines) do
			table.insert(lines, sl)
		end
		if type(c.snippet.truncated) == "number" and c.snippet.truncated > 0 then
			table.insert(lines, string.format("... (+%d more lines)", c.snippet.truncated))
		end
		table.insert(lines, "```")
	end
	return table.concat(lines, "\n")
end

local function jump_to_comment(c)
	if not c or not c.file or c.file == "" then
		return
	end
	local cur_norm = cli.normalize_path(vim.uv.cwd() or "")
	if c.worktree_path and c.worktree_path ~= "" and cli.normalize_path(c.worktree_path) ~= cur_norm then
		require("orca").open_worktree_tab({ path = c.worktree_path }, c.repo or vim.fs.basename(c.worktree_path))
	end
	vim.cmd.edit(vim.fn.fnameescape(c.file))
	pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, c.start_line or 1), 0 })
end

--- Action 2: List, jump to, edit, delete, or send queued review comments.
function M.list()
	M.sync_positions()
	if #comments == 0 then
		cli.notify("No queued review comments", vim.log.levels.INFO)
		return
	end

	local items = {}
	for _, c in ipairs(comments) do
		local loc = format_loc(c.display_path or c.file, c.start_line, c.end_line)
		local preview_txt = one_line_preview(c.text)
		local repo_tag = c.branch and c.branch ~= "" and (c.repo .. "@" .. c.branch) or (c.repo or "")
		table.insert(items, {
			text = table.concat({ repo_tag, loc, c.text or "" }, " "),
			comment = c,
			loc = loc,
			repo_tag = repo_tag,
			preview_txt = preview_txt,
			preview = { text = build_comment_preview(c), ft = "markdown" },
		})
	end

	local title = string.format(
		"Orca Review Comments (%d) · <CR> jump · <C-e> edit · <C-x> delete · <C-s> send",
		#items
	)

	local has_snacks, snacks = pcall(require, "snacks")
	if has_snacks and snacks.picker then
		snacks.picker.pick({
			title = title,
			items = items,
			preview = "preview",
			format = function(item)
				return {
					{ "[" .. item.repo_tag .. "] ", "Directory" },
					{ item.loc, "DiagnosticInfo" },
					{ "  " .. item.preview_txt, "Normal" },
				}
			end,
			confirm = function(picker, item)
				picker:close()
				if item and item.comment then
					jump_to_comment(item.comment)
				end
			end,
			actions = {
				edit_comment = function(picker, item)
					picker:close()
					if item and item.comment then
						M.edit(item.comment.id, {
							on_done = function()
								M.list()
							end,
						})
					end
				end,
				delete_comment = function(picker, item)
					picker:close()
					if item and item.comment then
						M.delete(item.comment.id)
						cli.notify(string.format("Deleted comment #%d (%d remaining)", item.comment.id, #comments))
						if #comments > 0 then
							M.list()
						end
					end
				end,
				send_batch = function(picker)
					picker:close()
					M.send()
				end,
			},
			win = {
				input = {
					keys = {
						["<C-e>"] = { "edit_comment", mode = { "i", "n" } },
						["<C-x>"] = { "delete_comment", mode = { "i", "n" } },
						["<C-d>"] = { "delete_comment", mode = { "i", "n" } },
						["<C-s>"] = { "send_batch", mode = { "i", "n" } },
					},
				},
			},
		})
		return
	end

	vim.ui.select(items, {
		prompt = title,
		format_item = function(item)
			return string.format("[%s] %s — %s", item.repo_tag, item.loc, item.preview_txt)
		end,
	}, function(choice)
		if choice and choice.comment then
			jump_to_comment(choice.comment)
		end
	end)
end

local function deliver_to_bot(payload, sent_ids, force_pick, cb)
	local cwd = vim.uv.cwd() or ""
	local function send_session(sid, label)
		chat.send_to_session(sid, label, payload, function(ok)
			if ok then
				M.delete_many(sent_ids)
			end
			if cb then
				cb(ok)
			end
		end)
	end

	if force_pick then
		chat.pick_chat_target(send_session)
		return
	end

	cli.resolve_current_bot(cwd, function(info)
		if info and info.session_id and info.bot_name then
			send_session(info.session_id, info.bot_name)
			return
		end
		chat.pick_chat_target(send_session)
	end)
end

local function deliver_to_terminal(payload, sent_ids, submit, cb)
	local cwd = vim.uv.cwd() or ""
	chat.list_agent_terminals(cwd, function(terms)
		chat.pick_terminal_target(
			terms,
			submit and "Submit review batch to Orca terminal agent" or "Paste review batch into Orca terminal (no Enter)",
			function(term, label)
				chat.send_to_terminal(term.handle, label, payload, submit, function(ok)
					if ok then
						M.delete_many(sent_ids)
					end
					if cb then
						cb(ok)
					end
				end)
			end
		)
	end)
end

local function agent_label(ag)
	local name = ag.title or ag.workspace or ag.agent or "agent"
	return string.format("%s %s · %s [%s]", chat.agent_icon(ag.agent), ag.agent or "agent", name, ag.state or "?")
end

--- Send each workspace's comments to an agent in that workspace, one workspace at a time.
--- One agent there: send straight to it. Several: pick among them. None: the workspace's bot chat, else any chat.
local function deliver_to_workspaces(snapshot, cb)
	cli.list_workspaces(function(raw)
		local wts = vim.tbl_filter(function(w)
			return not w.isArchived
		end, raw or {})
		local groups, order = {}, {}
		for _, c in ipairs(snapshot) do
			local wt = cli.find_current_worktree(wts, c.file)
			local key = wt and cli.wt_id(wt) or ""
			if not groups[key] then
				groups[key] = { wt = wt, list = {} }
				table.insert(order, key)
			end
			table.insert(groups[key].list, c)
		end
		cli.list_agents(function(agents)
			local all_ok = true
			local step
			step = function(i)
				if i > #order then
					if cb then
						cb(all_ok)
					end
					return
				end
				local g = groups[order[i]]
				local payload = M.format_batch(g.list)
				local ids = vim.tbl_map(function(c)
					return c.id
				end, g.list)
				local function sent(ok)
					if ok then
						M.delete_many(ids)
					else
						all_ok = false
					end
					step(i + 1)
				end
				local function send(sid, label)
					chat.send_to_session(sid, label, payload, sent)
				end
				local where = g.wt and (g.wt.displayName or g.wt.bot or cli.repo_label(g.wt)) or "files outside Orca"
				local cands = {}
				if g.wt then
					for _, ag in ipairs(agents or {}) do
						if ag.worktreeId == cli.wt_id(g.wt) and type(ag.orcaSessionId) == "string" and ag.orcaSessionId ~= "" then
							table.insert(cands, ag)
						end
					end
					table.sort(cands, function(a, b)
						return (tonumber(a.updatedAt) or 0) > (tonumber(b.updatedAt) or 0)
					end)
				end
				if #cands == 1 then
					send(cands[1].orcaSessionId, agent_label(cands[1]))
				elseif #cands > 1 then
					vim.ui.select(cands, {
						prompt = string.format("Send %d comment(s) on %s to:", #g.list, where),
						format_item = agent_label,
					}, function(ag)
						if ag then
							send(ag.orcaSessionId, agent_label(ag))
						elseif cb then
							cb(false)
						end
					end)
				else
					local dir = g.wt and g.wt.path or vim.fs.dirname(g.list[1].file)
					cli.resolve_current_bot(dir, function(info)
						if info and info.session_id and info.bot_name then
							send(info.session_id, info.bot_name)
						else
							cli.notify("No agent in " .. where .. " — pick a chat", vim.log.levels.INFO)
							chat.pick_chat_target(send)
						end
					end)
				end
			end
			step(1)
		end, { force = true, silent = true })
	end)
end

--- Action 3: Send formatted comment batch to tree Bot Home chat or terminal agent (paste vs submit),
--- clearing ONLY the comments included in the sent batch on successful delivery.
function M.send(opts)
	opts = opts or {}
	M.sync_positions()
	if #comments == 0 then
		cli.notify("No queued review comments to send", vim.log.levels.INFO)
		return
	end

	local snapshot = {}
	local sent_ids = {}
	for _, c in ipairs(comments) do
		table.insert(snapshot, c)
		table.insert(sent_ids, c.id)
	end
	local payload = M.format_batch(snapshot)
	local target = opts.target or "workspace"

	if target == "workspace" then
		deliver_to_workspaces(snapshot, opts.on_done)
		return
	elseif target == "bot" then
		deliver_to_bot(payload, sent_ids, false, opts.on_done)
		return
	elseif target == "bot_pick" then
		deliver_to_bot(payload, sent_ids, true, opts.on_done)
		return
	elseif target == "terminal_paste" or target == "paste" then
		deliver_to_terminal(payload, sent_ids, false, opts.on_done)
		return
	elseif target == "terminal_submit" or target == "submit" then
		deliver_to_terminal(payload, sent_ids, true, opts.on_done)
		return
	elseif target == "clipboard" then
		pcall(vim.fn.setreg, "+", payload)
		cli.notify(string.format("Copied %d review comments to clipboard", #snapshot))
		if opts.on_done then
			opts.on_done(true)
		end
		return
	end

	local choices = {
		{ id = "workspace", label = "Agent in each file's workspace" },
		{ id = "bot", label = "Bot Home chat (current tree)" },
		{ id = "terminal_paste", label = "Terminal agent — Paste (no Enter)" },
		{ id = "terminal_submit", label = "Terminal agent — Submit (with Enter)" },
		{ id = "bot_pick", label = "Pick any Bot / Chat session" },
		{ id = "clipboard", label = "Copy formatted batch to clipboard (keep queue)" },
	}

	vim.ui.select(choices, {
		prompt = string.format("Send %d review comment(s) to:", #snapshot),
		format_item = function(item)
			return item.label
		end,
	}, function(choice)
		if not choice then
			return
		end
		M.send({ target = choice.id, on_done = opts.on_done })
	end)
end

function M.setup(opts)
	if type(opts) == "table" then
		config = vim.tbl_deep_extend("force", config, opts)
	end
	ensure_highlights()
	if augroup then
		pcall(vim.api.nvim_del_augroup_by_id, augroup)
	end
	augroup = vim.api.nvim_create_augroup("orca_comments_au", { clear = true })
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
		group = augroup,
		callback = function(ev)
			M.reattach_buffer(ev.buf)
		end,
	})
	vim.api.nvim_create_autocmd({ "DirChanged", "FocusGained" }, {
		group = augroup,
		callback = function()
			M.clear_git_cache()
		end,
	})
end

return M
