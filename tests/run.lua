-- Headless Neovim test suite for orca-neovim Lua modules.
-- Run: nvim --headless -u NONE -l tests/run.lua

local script_path = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(script_path, ":p")))
vim.opt.rtp:prepend(repo_root)

local cli = require("orca.cli")
local chat = require("orca.chat")
local bot = require("orca.bot")
local comments = require("orca.comments")
local orca = require("orca")

local passed = 0
local failed = 0
local failures = {}

local function eq(actual, expected, msg)
	if not vim.deep_equal(actual, expected) then
		error(
			string.format(
				"%s\n  expected: %s\n  actual:   %s",
				msg or "values not equal",
				vim.inspect(expected),
				vim.inspect(actual)
			),
			2
		)
	end
end

local function ok(cond, msg)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function contains(haystack, needle, msg)
	if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
		error(
			string.format(
				"%s\n  expected substring: %s\n  in: %s",
				msg or "substring not found",
				vim.inspect(needle),
				vim.inspect(haystack)
			),
			2
		)
	end
end

local function test(name, fn)
	local success, err = pcall(fn)
	if success then
		passed = passed + 1
		io.write("✔ " .. name .. "\n")
	else
		failed = failed + 1
		table.insert(failures, { name = name, err = tostring(err) })
		io.write("✖ " .. name .. "\n  " .. tostring(err) .. "\n")
	end
end

-- Silence notifications during tests
vim.notify = function() end

local tmp_dirs = {}
local function make_tmp_dir(prefix)
	local dir = vim.fn.tempname() .. "_" .. (prefix or "orca")
	vim.fn.mkdir(dir, "p")
	table.insert(tmp_dirs, dir)
	return dir
end

-- ============================================================================
-- 1. orca.cli
-- ============================================================================

test("cli.strip_nil removes vim.NIL recursively", function()
	local input = { a = 1, b = vim.NIL, nested = { x = vim.NIL, y = "ok" } }
	local out = cli.strip_nil(input)
	eq(out, { a = 1, nested = { y = "ok" } })
end)

test("cli.short_branch strips refs/heads/ and handles empty/nil", function()
	eq(cli.short_branch("refs/heads/feat/demo"), "feat/demo")
	eq(cli.short_branch("main"), "main")
	eq(cli.short_branch(""), "")
	eq(cli.short_branch(nil), "")
end)

test("cli workspace helpers resolve selectors, folder workspaces, parents, and repo labels", function()
	eq(cli.wt_selector({ worktreeId = "abc" }), "id:abc")
	eq(cli.wt_selector({ worktreeId = "folder:bot-1" }), "folder:bot-1")
	eq(cli.wt_selector({ worktreeId = "abc", address = { worktree = "custom:sel" } }), "custom:sel")
	eq(cli.is_folder_workspace({ worktreeId = "folder:bot-1" }), true)
	eq(cli.is_folder_workspace({ worktreeId = "wt-1", workspaceKind = "git" }), false)

	eq(cli.parent_id_of({ parentWorktreeId = "worktree:p1" }), "p1")
	eq(cli.parent_id_of({ workspaceLineage = { parentWorkspaceKey = "folder:bot-1" } }), "folder:bot-1")
	eq(cli.parent_id_of({ parent = { selector = "id:worktree:p2" } }), "p2")
	eq(cli.parent_id_of({}), nil)

	eq(cli.repo_label({ repo = "orca-neovim" }), "orca-neovim")
	eq(cli.repo_label({ path = "/Users/dev/myrepo/.worktrees/feat-x" }), "myrepo")
	eq(cli.repo_label({ path = "/Users/dev/myrepo/.worktree/feat-x" }), "myrepo")
	eq(cli.session_address("sess-1"), "orca_session_id:sess-1")
	eq(cli.session_address("orca_session_id:sess-1"), "orca_session_id:sess-1")
end)

test("cli.find_current_worktree picks longest matching path prefix", function()
	local wts = {
		{ worktreeId = "root", path = "/tmp/ws" },
		{ worktreeId = "child", path = "/tmp/ws/sub" },
	}
	eq(cli.wt_id(cli.find_current_worktree(wts, "/tmp/ws/sub/file")), "child")
	eq(cli.wt_id(cli.find_current_worktree(wts, "/tmp/ws/other")), "root")
	eq(cli.find_current_worktree(wts, "/tmp/elsewhere"), nil)
end)

test("cli.get_family_subtree walks up to root and collects full subtree safely", function()
	local wts = {
		{ worktreeId = "folder:bot", path = "/bots/pm" },
		{ worktreeId = "wt-1", path = "/repo/a", workspaceLineage = { parentWorkspaceKey = "folder:bot" } },
		{ worktreeId = "wt-2", path = "/repo/b", parentWorktreeId = "wt-1" },
		{ worktreeId = "other", path = "/repo/other" },
	}
	local family, root = cli.get_family_subtree(wts, wts[3])
	eq(cli.wt_id(root), "folder:bot")
	eq(#family, 3)
	local ids = {}
	for _, w in ipairs(family) do
		ids[cli.wt_id(w)] = true
	end
	ok(ids["folder:bot"] and ids["wt-1"] and ids["wt-2"] and not ids["other"], "expected exact family members")
end)

-- ============================================================================
-- 2. orca.chat & orca.bot
-- ============================================================================

test("chat.format_chat_entries formats messages and groups tool calls", function()
	local lines = chat.format_chat_entries({
		entries = {
			{ kind = "message", role = "user", text = "Check this" },
			{ kind = "tool", name = "read_file", state = "completed" },
			{ kind = "tool", name = "run_test", state = "running" },
			{ kind = "message", role = "assistant", text = "Line 1\nLine 2" },
		},
	})
	local joined = table.concat(lines, "\n")
	contains(joined, "## You")
	contains(joined, "Check this")
	contains(joined, "> _Tools: read_file, run_test (running)_")
	contains(joined, "## Bot / Agent")
	contains(joined, "Line 2")

	eq(chat.format_chat_entries({ entries = {} }), { "_No messages yet._" })
end)

test("bot.format_schedule formats rrule, once, nextRunAt, and manual fallback", function()
	eq(bot.format_schedule({ rrule = "FREQ=DAILY;BYHOUR=9" }), "FREQ=DAILY;BYHOUR=9")
	eq(bot.format_schedule({}), "manual/event")
	contains(bot.format_schedule({ once = { by = 1700000000000 } }), "once by ")
	contains(bot.format_schedule({ nextRunAt = 1700000000000 }), "next ")
end)

-- ============================================================================
-- 3. orca.comments
-- ============================================================================

test("comments.resolve_buffer_path handles normal buffers and diffview:// URIs (repo & worktree)", function()
	local dir = make_tmp_dir("diffview")
	local wt_dir = make_tmp_dir("diffview_wt")
	vim.fn.mkdir(dir .. "/.git/worktrees/feat-a", "p")
	vim.fn.mkdir(dir .. "/lua", "p")
	vim.fn.mkdir(wt_dir .. "/src", "p")
	vim.fn.writefile({ "return 1" }, dir .. "/lua/app.lua")
	vim.fn.writefile({ "export const x = 1" }, wt_dir .. "/src/index.ts")
	vim.fn.writefile({ wt_dir .. "/.git" }, dir .. "/.git/worktrees/feat-a/gitdir")

	local buf1 = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_name(buf1, "diffview://" .. dir .. "/.git/:0:/lua/app.lua")
	local r1 = comments.resolve_buffer_path(buf1)
	eq(r1.is_diffview, true)
	eq(r1.file, cli.normalize_path(dir .. "/lua/app.lua"))

	local buf2 = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_name(buf2, "diffview://" .. dir .. "/.git/a1b2c3d/lua/app.lua")
	local r2 = comments.resolve_buffer_path(buf2)
	eq(r2.is_diffview, true)
	eq(r2.file, cli.normalize_path(dir .. "/lua/app.lua"))

	local buf3 = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_name(buf3, "diffview://" .. dir .. "/.git/worktrees/feat-a/:0:/src/index.ts")
	local r3 = comments.resolve_buffer_path(buf3)
	eq(r3.is_diffview, true)
	eq(r3.file, cli.normalize_path(wt_dir .. "/src/index.ts"))

	for _, b in ipairs({ buf1, buf2, buf3 }) do
		vim.api.nvim_buf_delete(b, { force = true })
	end
end)

test("comments.extract_snippet returns 3-line context for single line and truncates long ranges", function()
	local lines = { "l1", "l2", "l3", "l4", "l5", "l6" }

	local s_mid = comments.extract_snippet(lines, 3, 3, 3)
	eq(s_mid.lines, { "l2", "l3", "l4" })
	eq(s_mid.truncated, 0)

	local s_top = comments.extract_snippet(lines, 1, 1, 3)
	eq(s_top.lines, { "l1", "l2", "l3" })

	local s_bot = comments.extract_snippet(lines, 6, 6, 3)
	eq(s_bot.lines, { "l4", "l5", "l6" })

	local s_rng = comments.extract_snippet(lines, 2, 6, 3)
	eq(s_rng.lines, { "l2", "l3", "l4" })
	eq(s_rng.truncated, 2)
end)

test("comments extmarks anchor to lines, shift on edits, update on edit, and clean up on delete", function()
	comments.clear()
	comments.clear_git_cache()
	comments.setup()

	local dir = make_tmp_dir("comments_buf")
	local file = dir .. "/sample.lua"
	vim.fn.writefile({
		"local a = 1",
		"local b = 2",
		"local c = 3",
		"local d = 4",
		"local e = 5",
	}, file)

	vim.cmd.edit(vim.fn.fnameescape(file))
	local bufnr = vim.api.nvim_get_current_buf()

	local added = comments.add({
		bufnr = bufnr,
		start_line = 2,
		end_line = 4,
		text = "Check bounds here",
	})
	ok(added ~= nil, "comment should be added")
	eq(comments.count(), 1)

	local marks = vim.api.nvim_buf_get_extmarks(bufnr, comments.NS, 0, -1, { details = true })
	eq(#marks, 1)
	eq(marks[1][2], 1) -- 0-indexed row for line 2
	eq(marks[1][4].end_row, 3) -- 0-indexed row for line 4
	ok(type(marks[1][4].sign_text) == "string" and marks[1][4].sign_text ~= "", "gutter sign should be set")
	contains(marks[1][4].virt_text[1][1], "Check bounds here")

	-- Insert 3 lines at top of file: extmark should shift range from 2-4 to 5-7
	vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "-- h1", "-- h2", "-- h3" })
	local all = comments.get_all()
	eq(all[1].start_line, 5)
	eq(all[1].end_line, 7)

	-- Edit comment text and verify virtual text updates
	ok(comments.edit(added.id, { text = "Updated review note" }))
	local marks_after_edit = vim.api.nvim_buf_get_extmarks(bufnr, comments.NS, 0, -1, { details = true })
	contains(marks_after_edit[1][4].virt_text[1][1], "Updated review note")

	-- Delete comment and verify extmark is removed
	ok(comments.delete(added.id))
	eq(comments.count(), 0)
	local marks_after_del = vim.api.nvim_buf_get_extmarks(bufnr, comments.NS, 0, -1, {})
	eq(#marks_after_del, 0)

	vim.api.nvim_buf_delete(bufnr, { force = true })
end)

test("comments.format_batch groups by repo/branch with file:L1-L2 and 3-line snippet", function()
	local formatted = comments.format_batch({
		{
			id = 1,
			repo = "repo-a",
			branch = "feat/one",
			display_path = "src/b.ts",
			start_line = 20,
			end_line = 20,
			filetype = "typescript",
			snippet = { lines = { "const a = 1", "const b = 2", "const c = 3" }, truncated = 0 },
			text = "Rename b",
		},
		{
			id = 2,
			repo = "repo-b",
			branch = "main",
			display_path = "lua/init.lua",
			start_line = 5,
			end_line = 10,
			filetype = "lua",
			snippet = { lines = { "local x = 1", "local y = 2", "local z = 3" }, truncated = 3 },
			text = "Split function",
		},
		{
			id = 3,
			repo = "repo-a",
			branch = "feat/one",
			display_path = "src/a.ts",
			start_line = 3,
			end_line = 4,
			filetype = "typescript",
			snippet = { lines = { "if (!x) {", "  return" }, truncated = 0 },
			text = "Log warning",
		},
	})

	contains(formatted, "Code review comments (3):")
	contains(formatted, "### `repo-a` (branch `feat/one`)")
	contains(formatted, "### `repo-b` (branch `main`)")
	contains(formatted, "1. `src/a.ts:L3-L4`")
	contains(formatted, "2. `src/b.ts:20`")
	contains(formatted, "3. `lua/init.lua:L5-L10`")
	contains(formatted, "... (+3 more lines)")
	contains(formatted, "Comment: Split function")
end)

test("comments.send clears queue only on success and preserves queue on failure", function()
	comments.clear()
	local dir = make_tmp_dir("comments_send")
	local file = dir .. "/target.lua"
	vim.fn.writefile({ "print('hello')", "print('world')" }, file)
	vim.cmd.edit(vim.fn.fnameescape(file))
	local bufnr = vim.api.nvim_get_current_buf()

	comments.add({ bufnr = bufnr, start_line = 1, end_line = 1, text = "Avoid print" })
	eq(comments.count(), 1)

	-- Stub resolve_current_bot and send_to_session
	local orig_resolve = cli.resolve_current_bot
	local orig_send_session = chat.send_to_session
	local sent_payload = nil
	local should_succeed = false

	cli.resolve_current_bot = function(_, cb)
		cb({ bot_name = "pm-bot", session_id = "sid-123" }, nil)
	end
	chat.send_to_session = function(sid, label, text, cb)
		eq(sid, "sid-123")
		eq(label, "pm-bot")
		sent_payload = text
		cb(should_succeed, should_succeed and "req-1" or nil)
	end

	-- 1) Failure preserves queue
	should_succeed = false
	comments.send({ target = "bot" })
	eq(comments.count(), 1)
	contains(sent_payload, "Avoid print")

	-- 2) Success clears queue and removes extmarks
	should_succeed = true
	comments.send({ target = "bot" })
	eq(comments.count(), 0)
	eq(#vim.api.nvim_buf_get_extmarks(bufnr, comments.NS, 0, -1, {}), 0)

	-- 3) Terminal paste vs submit
	comments.add({ bufnr = bufnr, start_line = 2, end_line = 2, text = "Handle error" })
	local orig_list_terms = chat.list_agent_terminals
	local orig_send_term = chat.send_to_terminal
	local recorded_submit = nil
	local recorded_text = nil
	chat.list_agent_terminals = function(_, cb)
		cb({ { handle = "term-1", title = "Claude Code" } })
	end
	chat.send_to_terminal = function(handle, _, text, submit, cb)
		eq(handle, "term-1")
		recorded_submit = submit
		recorded_text = text
		cb(true)
	end

	comments.send({ target = "paste" })
	eq(recorded_submit, false)
	contains(recorded_text, "Handle error")
	eq(comments.count(), 0)

	comments.add({ bufnr = bufnr, start_line = 2, end_line = 2, text = "Submit me" })
	comments.send({ target = "submit" })
	eq(recorded_submit, true)
	contains(recorded_text, "Submit me")
	eq(comments.count(), 0)

	-- Restore stubs
	cli.resolve_current_bot = orig_resolve
	chat.send_to_session = orig_send_session
	chat.list_agent_terminals = orig_list_terms
	chat.send_to_terminal = orig_send_term
	vim.api.nvim_buf_delete(bufnr, { force = true })
end)

-- ============================================================================
-- 4. orca.init configurable keymap prefix & commands
-- ============================================================================

local function has_keymap(mode, lhs)
	local maps = vim.api.nvim_get_keymap(mode)
	local norm = vim.api.nvim_replace_termcodes(lhs, true, true, true)
	for _, m in ipairs(maps) do
		local mlhs = vim.api.nvim_replace_termcodes(m.lhs, true, true, true)
		if mlhs == norm then
			return true
		end
	end
	return false
end

test("orca.setup supports single-line prefix remap, re-setup cleanup, and disabling keymaps", function()
	vim.g.mapleader = "\\"

	orca.setup({ prefix = "<leader>o" })
	ok(has_keymap("n", "<leader>oO"), "expected hub keymap with custom prefix")
	ok(has_keymap("n", "<leader>on"), "expected normal comment add keymap")
	ok(has_keymap("v", "<leader>on"), "expected visual comment add keymap")
	ok(has_keymap("n", "<leader>oN"), "expected comment list keymap")
	ok(has_keymap("n", "<leader>os"), "expected comment send keymap")
	ok(not has_keymap("n", "<leader>gO"), "default prefix should not be mapped when overridden")

	-- Re-running setup with another prefix cleans up old mappings
	orca.setup({ keymaps = { prefix = "<leader>k" } })
	ok(has_keymap("n", "<leader>kO"), "expected new prefix keymap")
	ok(not has_keymap("n", "<leader>oO"), "previous prefix keymap should be removed")

	-- Disabling keymaps removes all registered mappings
	orca.setup({ prefix = false })
	ok(not has_keymap("n", "<leader>kO"), "keymaps should be cleared when prefix = false")

	-- Verify user commands exist
	local cmds = vim.api.nvim_get_commands({})
	for _, cmd_name in ipairs({ "Orca", "OrcaComment", "OrcaComments", "OrcaCommentsSend", "OrcaCommentsClear" }) do
		ok(cmds[cmd_name] ~= nil, "expected command :" .. cmd_name)
	end
end)

test("orca.open_path opens directory in tab and file at line/col", function()
	local dir = make_tmp_dir("open_path")
	local file = dir .. "/hello.txt"
	vim.fn.writefile({ "line 1", "line 2", "line 3" }, file)

	orca.setup({ prefix = false, worktrees = { picker = "none" } })
	eq(orca.open_path(dir), "ok")
	eq(cli.normalize_path(vim.fn.getcwd()), cli.normalize_path(dir))

	eq(orca.open_path(file, 3, 2), "ok")
	eq(cli.normalize_path(vim.api.nvim_buf_get_name(0)), cli.normalize_path(file))
	eq(vim.api.nvim_win_get_cursor(0), { 3, 1 })

	eq(orca.open_path(dir .. "/does-not-exist"), "not_found")
	eq(orca.open_path(""), "empty")
end)

-- Cleanup temp directories
for _, d in ipairs(tmp_dirs) do
	vim.fn.delete(d, "rf")
end

io.write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
	vim.cmd("cq 1")
end
