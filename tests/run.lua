-- Headless Neovim test suite for orca-neovim Lua modules.
-- Run: nvim --headless -u NONE -l tests/run.lua

local script_path = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(script_path, ":p")))
vim.opt.rtp:prepend(repo_root)

local cli = require("orca.cli")
local cache = require("orca.cache")
local chat = require("orca.chat")
local bot = require("orca.bot")
local mrs = require("orca.mrs")
local files = require("orca.files")
local items_mod = require("orca.items")
local hub = require("orca.hub")
local tree_mod = require("orca.tree")
local mru_mod = require("orca.mru")
local seen_mod = require("orca.seen")
local notify_mod = require("orca.notify")
local comments = require("orca.comments")
local health = require("orca.health")
local orca = require("orca")

-- Keep test MRU & seen writes isolated from user state
mru_mod._set_store_path(vim.fn.tempname() .. "_orca_test_mru.json")
mru_mod.reset()
seen_mod._set_store_path(vim.fn.tempname() .. "_orca_test_seen.json")
seen_mod.reset()
require("orca.news")._dir = vim.fn.tempname() .. "_orca_test_news"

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

test("cli.is_nvim_terminal uses exact match and socket helpers build deterministic --listen cmd", function()
	eq(cli.is_nvim_terminal({ title = "nvim" }), true)
	eq(cli.is_nvim_terminal({ title = "Neovim" }), true)
	eq(cli.is_nvim_terminal({ title = "orca-neovim review" }), false)
	eq(cli.is_nvim_terminal({ title = "Fix nvim-tree config" }), false)

	local sock = cli.socket_path_for("ws-demo")
	contains(sock, "orca-nvim-")
	local cmd = cli.build_nvim_launch_command("nvim", sock)
	contains(cmd, "--listen")
	eq(cli.build_nvim_launch_command("nvim --listen /tmp/x", sock), "nvim --listen /tmp/x")
end)

-- ============================================================================
-- 2. orca.chat, orca.bot, orca.mrs, orca.files
-- ============================================================================

test("chat.sanitize_terminal_text strips control bytes, bracketed-pastes multiline, and never auto-picks shells", function()
	eq(chat.sanitize_terminal_text("a\27[31mb\7c\nd\te"), "a[31mbc\nd\te")
	eq(chat.wrap_bracketed_paste("l1\nl2"), "\27[200~l1\nl2\27[201~")

	local orig_run = cli.run
	local captured_args = nil
	cli.run = function(args, cb)
		captured_args = args
		cb({ ok = true }, nil)
	end

	chat.send_to_terminal("term-1", "Claude", "line1\n--line2", false)
	local text_arg = nil
	for _, a in ipairs(captured_args) do
		if vim.startswith(a, "--text=") then
			text_arg = a:sub(8)
		end
	end
	ok(text_arg ~= nil, "expected --text= argument")
	contains(text_arg, "\27[200~")
	contains(text_arg, "--line2")
	contains(text_arg, "\27[201~")

	cli.run = orig_run

	-- Plain shell alone must NOT auto-pick (must prompt vim.ui.select)
	local orig_select = vim.ui.select
	local prompted = false
	vim.ui.select = function()
		prompted = true
	end
	local picked = false
	chat.pick_terminal_target({ { handle = "h1", title = "zsh" } }, "Pick", function()
		picked = true
	end)
	eq(picked, false)
	eq(prompted, true)

	-- Single recognized agent terminal DOES auto-pick
	prompted = false
	chat.pick_terminal_target({ { handle = "h2", title = "Claude", agentIdentity = "claude" } }, "Pick", function()
		picked = true
	end)
	eq(picked, true)
	eq(prompted, false)
	vim.ui.select = orig_select
end)

test("chat.open_reader never reopens float after close while read or wait is in flight", function()
	local orig_run = cli.run
	local orig_open_float = cli.open_float
	local read_cbs = {}
	local float_opens = 0
	local last_buf = nil

	cli.run = function(args, cb)
		if args[1] == "agent" and args[2] == "read" then
			table.insert(read_cbs, cb)
		end
		return { kill = function() end }
	end
	cli.open_float = function(opts)
		float_opens = float_opens + 1
		local b, w, c = orig_open_float(opts)
		last_buf = b
		return b, w, c
	end

	chat.open_reader("sess-1", "Bot")
	eq(#read_cbs, 1)
	-- Deliver first read -> opens float
	read_cbs[1]({ state = "idle", entries = { { kind = "message", role = "assistant", text = "hi" } } }, nil)
	eq(float_opens, 1)

	-- Trigger manual refresh, then close buffer BEFORE the refresh returns
	vim.api.nvim_feedkeys("R", "x", false)
	eq(#read_cbs, 2)
	vim.api.nvim_buf_delete(last_buf, { force = true })

	-- Stale in-flight read completes -> must NOT reopen float
	read_cbs[2]({ state = "idle", entries = { { kind = "message", role = "assistant", text = "late" } } }, nil)
	eq(float_opens, 1)

	cli.run = orig_run
	cli.open_float = orig_open_float
end)

test("mrs.detect_forge_from_url detects GitHub and GitLab from origin remote URL", function()
	eq(mrs.detect_forge_from_url("git@github.com:AnhVanGiang/orca-neovim.git", nil), "github")
	eq(mrs.detect_forge_from_url("https://github.com/AnhVanGiang/orca-neovim.git", nil), "github")
	eq(mrs.detect_forge_from_url("git@gitlab.company.co:team/service.git", nil), "gitlab")
	eq(mrs.detect_forge_from_url("", "github:owner/repo"), "github")
	eq(mrs.detect_forge_from_url("", nil), "gitlab")
end)

test("files.parse_porcelain_z handles spaces, untracked files, renames, and skips deletions", function()
	local raw = "?? new file.lua\0M  src/a.lua\0R  new name.lua\0old name.lua\0 D removed.lua\0"
	local map = files.parse_porcelain_z(raw)
	ok(map["new file.lua"] ~= nil and map["new file.lua"].is_new == true)
	ok(map["src/a.lua"] ~= nil and map["src/a.lua"].dirty == true)
	ok(map["new name.lua"] ~= nil and map["old name.lua"] == nil)
	eq(map["removed.lua"], nil)
end)

test("tree names drop the branch type and ticket key before being cut at the end", function()
	local fit = require("orca.tree").fit_tree_name
	eq(fit("short-name", 20), "short-name")
	eq(fit("feat/ABC-101/search-api-cache-warmup-job", 30), "search-api-cache-warmup-job")
	eq(fit("fix--ABC-102--login-form-retry-loop", 30), "login-form-retry-loop")
	eq(fit("[2] feat/ABC-103/realtime-metrics-dashboard", 30), "[2] realtime-metrics-dashboard")
	eq(fit("feat/ABC-101/search-api-cache-warmup-job", 12), "search-api-…")
	eq(fit("Realtime Metrics Dashboard", 20), "Realtime Metrics Da…")
	eq(fit("release/2026-12", 10), "release/2…")
end)

test("chat.format_chat_entries formats messages and groups tool calls", function()
	local lines = chat.format_chat_entries({
		agent = "claude",
		entries = {
			{ kind = "message", role = "user", text = "Check this" },
			{ kind = "tool", name = "read_file", state = "completed" },
			{ kind = "tool", name = "Bash", state = "completed" },
			{ kind = "tool", name = "read_file", state = "completed" },
			{ kind = "tool", name = "Bash", state = "completed" },
			{ kind = "tool", name = "read_file", state = "completed" },
			{ kind = "tool", name = "run_test", state = "running" },
			{ kind = "message", role = "assistant", text = "Line 1\nLine 2" },
		},
	})
	local joined = table.concat(lines, "\n")
	contains(joined, "## 👤 You")
	contains(joined, "Check this")
	contains(joined, "> 🔧 _Tools: read_file ×3, Bash ×2, run_test (running)_")
	contains(joined, "## ✨ Claude")
	contains(joined, "Line 2")

	local fallback = table.concat(chat.format_chat_entries({
		entries = { { kind = "message", role = "assistant", text = "Hi" } },
	}), "\n")
	contains(fallback, "## 🤖")

	eq(chat.format_chat_entries({ entries = {} }), { "_No messages yet._", "" })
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
	eq(r3.diff_side, "old")
	eq(r3.diff_rev, ":0:")
	eq(r3.file, cli.normalize_path(wt_dir .. "/src/index.ts"))

	-- M1: Old-side diffview comment retains old buffer's snippet even if working file differs
	comments.clear()
	vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "-- old line 1", "local risky = compute()" })
	vim.fn.writefile({ "-- new1", "-- new2", "-- new3" }, dir .. "/lua/app.lua")
	local old_c = comments.add({ bufnr = buf2, start_line = 2, end_line = 2, text = "Old side note" })
	local batch_old = comments.format_batch({ old_c })
	contains(batch_old, "local risky = compute()")
	contains(batch_old, "diff a1b2c3d")
	comments.clear()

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

test("comments.send defaults to the agent in each commented file's workspace", function()
	comments.clear()
	local ws_a, ws_b = make_tmp_dir("comments_ws_a"), make_tmp_dir("comments_ws_b")
	local file_a, file_b = ws_a .. "/plan.md", ws_b .. "/notes.md"
	vim.fn.writefile({ "# Plan", "step one" }, file_a)
	vim.fn.writefile({ "# Notes", "idea" }, file_b)
	local orig = {
		list_workspaces = cli.list_workspaces,
		list_agents = cli.list_agents,
		resolve_bot = cli.resolve_current_bot,
		send = chat.send_to_session,
		select = vim.ui.select,
	}
	local sends, prompts, fail_sid = {}, {}, nil
	cli.list_workspaces = function(cb)
		cb({
			{ worktreeId = "wt-a", path = ws_a, displayName = "Workspace A" },
			{ worktreeId = "wt-b", path = ws_b, displayName = "Workspace B" },
		})
	end
	cli.list_agents = function(cb)
		cb({
			{ orcaSessionId = "a-only", worktreeId = "wt-a", agent = "claude", state = "done", updatedAt = 5 },
			{ orcaSessionId = "b-old", worktreeId = "wt-b", agent = "codex", state = "done", updatedAt = 1 },
			{ orcaSessionId = "b-new", worktreeId = "wt-b", agent = "claude", state = "working", updatedAt = 9 },
			{ orcaSessionId = "elsewhere", worktreeId = "wt-c", agent = "claude", updatedAt = 99 },
		})
	end
	cli.resolve_current_bot = function()
		error("bot fallback must not run when the workspace has agents")
	end
	chat.send_to_session = function(sid, _, text, cb)
		table.insert(sends, { sid = sid, text = text })
		cb(sid ~= fail_sid)
	end
	vim.ui.select = function(items, o, on_choice)
		table.insert(prompts, o.prompt)
		eq(vim.tbl_map(function(a)
			return a.orcaSessionId
		end, items), { "b-new", "b-old" }, "only this workspace's agents, most recent first")
		on_choice(items[2])
	end
	local success, err = pcall(function()
		vim.cmd.edit(vim.fn.fnameescape(file_a))
		comments.add({ bufnr = vim.api.nvim_get_current_buf(), start_line = 2, end_line = 2, text = "Clarify step" })
		vim.cmd.edit(vim.fn.fnameescape(file_b))
		comments.add({ bufnr = vim.api.nvim_get_current_buf(), start_line = 2, end_line = 2, text = "Expand idea" })

		fail_sid = "b-old"
		comments.send()
		eq(#sends, 2, "one batch per workspace")
		eq(sends[1].sid, "a-only", "a workspace with one agent gets it without asking")
		contains(sends[1].text, "Clarify step")
		assert(not sends[1].text:find("Expand idea", 1, true), "batches do not mix workspaces")
		eq(sends[2].sid, "b-old")
		contains(prompts[1], "Workspace B")
		eq(comments.count(), 1, "the failed workspace keeps its comment")
		eq(comments.get_all()[1].text, "Expand idea")
	end)
	cli.list_workspaces, cli.list_agents, cli.resolve_current_bot = orig.list_workspaces, orig.list_agents, orig.resolve_bot
	chat.send_to_session, vim.ui.select = orig.send, orig.select
	comments.clear()
	for _, f in ipairs({ file_a, file_b }) do
		local b = vim.fn.bufnr(f)
		if b > 0 then
			vim.api.nvim_buf_delete(b, { force = true })
		end
	end
	if not success then
		error(err)
	end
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
		cb({ { handle = "term-1", title = "Claude Code", agentIdentity = "claude" } })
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

	-- M9: A comment added while send is in flight is NOT cleared when the earlier batch succeeds
	comments.add({ bufnr = bufnr, start_line = 1, end_line = 1, text = "First batch" })
	local pending_cb = nil
	chat.send_to_session = function(_, _, _, cb)
		pending_cb = cb
	end
	comments.send({ target = "bot" })
	comments.add({ bufnr = bufnr, start_line = 2, end_line = 2, text = "Added during send" })
	eq(comments.count(), 2)
	pending_cb(true, "req-2")
	eq(comments.count(), 1)
	eq(comments.get_all()[1].text, "Added during send")
	comments.clear()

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

	-- Non-overwriting protection: existing user keymap is preserved unless force = true
	vim.keymap.set("n", "<leader>oO", function() end, { desc = "User custom map" })
	orca.setup({ prefix = "<leader>o" })
	local info = vim.fn.maparg("<leader>oO", "n", false, true)
	eq(info.desc, "User custom map")
	-- Other non-colliding keys still register
	ok(has_keymap("n", "<leader>on"), "expected non-colliding comment add keymap")

	-- With force = true, Orca overrides it
	orca.setup({ keymaps = { prefix = "<leader>o", force = true } })
	ok(vim.startswith(vim.fn.maparg("<leader>oO", "n", false, true).desc, "Orca:"))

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

test("orca.statusline reports queued comments and needs-you count cleanly", function()
	comments.clear()
	items_mod.last_needs_you_count = 0
	eq(orca.statusline(), "")

	local dir = make_tmp_dir("statusline")
	local file = dir .. "/f.lua"
	vim.fn.writefile({ "return 1" }, file)
	vim.cmd.edit(vim.fn.fnameescape(file))
	local b = vim.api.nvim_get_current_buf()
	comments.add({ bufnr = b, start_line = 1, end_line = 1, text = "Note" })
	eq(orca.statusline(), "Orca ◆ 1")

	items_mod.last_needs_you_count = 2
	eq(orca.statusline(), "Orca ◆ 1 ! 2")

	comments.clear()
	items_mod.last_needs_you_count = 0
	vim.api.nvim_buf_delete(b, { force = true })
end)

test("hub renders errors cleanly on CLI failure and avoids g vs g? conflict", function()
	local orig_list = cli.list_workspaces
	cli.list_workspaces = function(cb)
		cb(nil, "orca daemon unavailable")
	end

	hub.open({ tab = "items", layout = "tab" })
	local hbuf = vim.api.nvim_get_current_buf()
	local text = table.concat(vim.api.nvim_buf_get_lines(hbuf, 0, -1, false), "\n")
	contains(text, "Error loading items: orca daemon unavailable")
	eq(vim.bo[hbuf].filetype, "orca")
	eq(vim.api.nvim_buf_get_name(hbuf), "orca://hub")
	eq(vim.fn.isdirectory(vim.api.nvim_buf_get_name(hbuf)), 0)

	-- Buffer must NOT bind single `g` (so `g?` and `gg` work without conflict)
	local g_map = vim.fn.maparg("g", "n", false, true)
	eq(g_map.buffer, nil)
	local o_map = vim.fn.maparg("O", "n", false, true)
	eq(o_map.buffer, 1)
	-- Standalone TUI bot/tree switcher map `B` exists, and winbar marks the active tab
	eq(vim.fn.maparg("B", "n", false, true).buffer, 1)
	contains(vim.wo[vim.api.nvim_get_current_win()].winbar, "%#OrcaTabActive#")

	vim.api.nvim_feedkeys("q", "x", false)
	cli.list_workspaces = orig_list
end)

test("health.check runs without error", function()
	local calls = {}
	local orig_health = vim.health
	vim.health = {
		start = function(m) table.insert(calls, "start:" .. m) end,
		ok = function(m) table.insert(calls, "ok:" .. m) end,
		info = function(m) table.insert(calls, "info:" .. m) end,
		warn = function(m) table.insert(calls, "warn:" .. m) end,
		error = function(m) table.insert(calls, "error:" .. m) end,
	}
	health.check()
	vim.health = orig_health
	ok(#calls >= 4, "expected health check to report multiple checks")
	eq(calls[1], "start:orca-neovim")
end)

test("cache.fetch handles fresh hit, in-flight dedup, stale-while-revalidate, force, and invalidation", function()
	cache.clear()
	cache.configure({ enabled = true, ttl = { test_bucket = 60 } })

	-- 1) In-flight deduplication: two concurrent callers trigger only one fetcher call
	local calls = 0
	local pending_done = nil
	local results = {}
	local function fetcher(done)
		calls = calls + 1
		pending_done = done
	end
	cache.fetch("k1", { ttl = 60 }, fetcher, function(v) table.insert(results, v) end)
	cache.fetch("k1", { ttl = 60 }, fetcher, function(v) table.insert(results, v) end)
	eq(calls, 1)
	pending_done("val-1", nil)
	eq(results, { "val-1", "val-1" })

	-- 2) Fresh hit returns immediately without calling fetcher
	local hit_info = nil
	local hit_val = nil
	cache.fetch("k1", { ttl = 60 }, fetcher, function(v, _, info)
		hit_val = v
		hit_info = info
	end)
	eq(calls, 1)
	eq(hit_val, "val-1")
	eq(hit_info.cached, true)
	eq(hit_info.stale, false)

	-- 3) Stale-while-revalidate returns cached immediately and triggers background refresh
	local swr_val = nil
	local swr_info = nil
	local refreshed_val = nil
	cache.fetch("k1", {
		ttl = 0,
		swr = true,
		on_refresh = function(v)
			refreshed_val = v
		end,
	}, fetcher, function(v, _, info)
		swr_val = v
		swr_info = info
	end)
	eq(swr_val, "val-1")
	eq(swr_info.cached, true)
	eq(swr_info.stale, true)
	eq(calls, 2)
	pending_done("val-2", nil)
	eq(refreshed_val, "val-2")
	eq((cache.get("k1")), "val-2")

	-- 4) Force refresh bypasses cache
	local forced_val = nil
	cache.fetch("k1", { ttl = 60, force = true }, fetcher, function(v) forced_val = v end)
	eq(calls, 3)
	pending_done("val-3", nil)
	eq(forced_val, "val-3")

	-- 5) Prefix invalidation clears matching keys only
	cache.set("items:bot:a", { 1 })
	cache.set("items:bot:b", { 2 })
	cache.set("mrs:wt:1", { 3 })
	cache.invalidate("items:")
	eq(cache.get("items:bot:a"), nil)
	eq(cache.get("items:bot:b"), nil)
	eq((cache.get("mrs:wt:1")), { 3 })
	cache.clear()
end)

test("orca.preload warms workspaces, agents, items, and updates statusline needs-you count", function()
	cache.clear()
	items_mod.last_needs_you_count = 0

	local orig_run = cli.run
	local orig_bin = cli.orca_bin
	local ran_cmds = {}
	cli.orca_bin = function()
		return "/usr/local/bin/orca"
	end
	cli.run = function(args, cb)
		table.insert(ran_cmds, table.concat(args, " "))
		if args[1] == "worktree" and args[2] == "ps" then
			cb({
				worktrees = {
					{
						worktreeId = "folder:bot-demo",
						workspaceKind = "folder-workspace",
						displayName = "demo-pm",
						bot = "demo-pm",
						path = "/tmp/demo-pm",
					},
				},
			}, nil)
		elseif args[1] == "agent" and args[2] == "list" then
			cb({ agents = { { orcaSessionId = "s1", state = "working", agent = "claude" } } }, nil)
		elseif args[1] == "bot" and args[2] == "item" and args[3] == "list" then
			cb({
				botName = "demo-pm",
				items = {
					{ number = 1, status = "needs-you", title = "Confirm deploy" },
					{ number = 2, status = "in_progress", title = "Run tests" },
				},
			}, nil)
		elseif args[1] == "automations" then
			cb({ automations = {} }, nil)
		elseif args[1] == "bot" and args[2] == "tools" then
			cb({ own = {}, inherited = {} }, nil)
		else
			cb({}, nil)
		end
	end

	local finished = false
	ok(orca.preload({
		force = true,
		cwd = "/tmp/demo-pm",
		mrs = false,
		on_done = function(res)
			finished = res
		end,
	}))
	eq(finished, true)
	ok(cache.get("workspaces") ~= nil, "workspaces should be cached")
	ok(cache.get("agents") ~= nil, "agents should be cached")
	ok(cache.get("items:bot:demo-pm") ~= nil, "bot items should be cached")
	eq(items_mod.last_needs_you_count, 1)
	eq(orca.statusline(), "Orca ! 1")

	-- Subsequent cached list_workspaces call must not re-invoke cli.run
	local prev_count = #ran_cmds
	local got_wts = nil
	cli.list_workspaces(function(w) got_wts = w end)
	eq(#ran_cmds, prev_count)
	eq(#got_wts, 1)

	cli.run = orig_run
	cli.orca_bin = orig_bin
	cache.clear()
	items_mod.last_needs_you_count = 0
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

test("tree builds Orca GUI hierarchy with status rollup and live push overlays", function()
	local wts = {
		{
			worktreeId = "folder:bot-alpha",
			workspaceKind = "folder-workspace",
			botHome = true,
			bot = "bot-alpha",
			displayName = "bot-alpha",
			sidebarStatus = "active",
			lastActivityAt = 100,
			agents = { { paneKey = "p-alpha", state = "done" } },
		},
		{
			worktreeId = "wt-alpha-child",
			workspaceKind = "git",
			repo = "acme-api",
			displayName = "feat-auth",
			parentWorktreeId = "folder:bot-alpha",
			sidebarStatus = "working",
			lastActivityAt = 200,
			agents = { { paneKey = "p-child", state = "working", toolName = "Bash" } },
		},
		{
			worktreeId = "folder:bot-beta",
			workspaceKind = "folder-workspace",
			botHome = true,
			bot = "bot-beta",
			displayName = "bot-beta",
			isPinned = true,
			unread = true,
			sidebarStatus = "inactive",
			lastActivityAt = 50,
		},
		{
			worktreeId = "wt-standalone",
			workspaceKind = "git",
			repo = "acme-web",
			displayName = "fix-css",
			sidebarStatus = "inactive",
			lastActivityAt = 80,
		},
		{
			worktreeId = "wt-sleeping",
			workspaceKind = "git",
			repo = "acme-legacy",
			displayName = "old-branch",
			sidebarStatus = "inactive",
			lastActivityAt = 10,
		},
	}

	-- Live event pushes wt-standalone agent into `blocked` (needs-you)
	local live = tree_mod.new_live_state()
	local ev_res = tree_mod.apply_event(live, {
		type = "agent.status.changed",
		workspaceId = "wt-standalone",
		paneKey = "p-web",
		state = "blocked",
	})
	eq(ev_res.changed, true)
	eq(live.push_connected, true)

	local rows, global_st = tree_mod.build_rows(wts, {
		bot_needs = { ["bot-beta"] = 2 },
		live_agents = live.agents,
	})

	-- Global status rolls up bot-beta's 2 needs-you + wt-standalone's 1 blocked agent = 3 needs, 1 working
	eq(global_st.state, "needs_you")
	eq(global_st.needs, 3)
	eq(global_st.working, 1)

	-- Verify section order & no duplication of bot child inside Workspaces
	local ids = {}
	for _, r in ipairs(rows) do
		table.insert(ids, r.id)
	end
	eq(ids[1], "all")
	ok(vim.tbl_contains(ids, "sec:pinned"), "expected PINNED section")
	ok(vim.tbl_contains(ids, "sec:bots"), "expected BOTS section")
	ok(vim.tbl_contains(ids, "sec:workspaces"), "expected WORKSPACES section")
	ok(vim.tbl_contains(ids, "sec:sleeping"), "expected collapsed SLEEPING section for inactive workspaces")
	ok(not vim.tbl_contains(ids, "wt:wt-sleeping"), "sleeping workspace must stay collapsed by default")
	ok(vim.tbl_contains(ids, "wt:wt-alpha-child"), "bot child expands under active working bot")
	eq(vim.fn.count(ids, "wt:wt-alpha-child"), 1, "bot child must not duplicate under WORKSPACES")

	-- bot-beta sorts ahead of bot-alpha because needs_you > working
	local beta_idx, alpha_idx = nil, nil
	for i, r in ipairs(rows) do
		if r.id == "bot:bot-beta" then
			beta_idx = i
		elseif r.id == "bot:bot-alpha" then
			alpha_idx = i
		end
	end
	ok(beta_idx and alpha_idx and beta_idx < alpha_idx, "bot-beta (needs_you) must sort above bot-alpha (working)")

	-- bot-alpha inherits working status from its child worktree
	eq(rows[alpha_idx].status.state, "working")
	eq(rows[alpha_idx].status.working, 1)
	eq(rows[beta_idx].status.state, "needs_you")
	eq(rows[beta_idx].status.needs, 2)
end)

test("hub 2-pane sidebar renders tree, toggles with <C-b>, and reacts to live push events", function()
	hub.reset_live_state()
	items_mod.last_needs_you_count = 0
	comments.clear()

	local orig_list = cli.list_workspaces
	local orig_resolve = cli.resolve_current_bot
	local orig_bots = cli.list_bots
	cli.list_workspaces = function(cb)
		cb({
			{
				worktreeId = "folder:bot-alpha",
				workspaceKind = "folder-workspace",
				botHome = true,
				bot = "bot-alpha",
				displayName = "bot-alpha",
				sidebarStatus = "active",
				lastActivityAt = 100,
			},
			{
				worktreeId = "wt-1",
				workspaceKind = "git",
				repo = "acme-api",
				displayName = "feat-ui",
				parentWorktreeId = "folder:bot-alpha",
				sidebarStatus = "inactive",
				lastActivityAt = 90,
			},
		}, nil)
	end
	cli.resolve_current_bot = function(_, cb)
		cb(nil)
	end
	cli.list_bots = function(cb)
		cb({}, nil)
	end

	hub.open({ layout = "tab", sidebar = true, poll_interval_ms = 60000 })

	-- Bare hub.open() focuses the left tree sidebar by default
	local tbuf = vim.api.nvim_get_current_buf()
	eq(vim.bo[tbuf].filetype, "orca-tree")
	eq(vim.api.nvim_buf_get_name(tbuf), "orca://tree")
	eq(vim.fn.isdirectory(vim.api.nvim_buf_get_name(tbuf)), 0)
	local ttext = table.concat(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), "\n")
	contains(ttext, "All Workspaces")
	contains(ttext, "BOTS (1)")
	contains(ttext, "bot-alpha")

	-- Push live agent.status.changed event via require("orca").on_event
	eq(orca.on_event({
		type = "agent.status.changed",
		workspaceId = "wt-1",
		paneKey = "pane-live-1",
		state = "blocked",
	}), "ok")

	-- Tree immediately rolls up the blocked child status to bot-alpha & statusline updates
	local updated_tree = table.concat(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), "\n")
	contains(updated_tree, "[1!]")
	eq(orca.statusline(), "Orca ! 1")

	-- Toggle sidebar closed and back open via S (tmux-safe) and <C-b> (with bottom usage bar persistent)
	local wins_before = #vim.api.nvim_tabpage_list_wins(0)
	eq(wins_before, 3)
	vim.api.nvim_feedkeys("S", "x", false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 2)
	eq(vim.bo[vim.api.nvim_get_current_buf()].filetype, "orca")
	vim.api.nvim_feedkeys("S", "x", false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 3)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-b>", true, false, true), "x", false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 2)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-b>", true, false, true), "x", false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 3)

	-- Switching to Tab 3 Chat opens inline reply box, and pressing `1` in Normal mode from reply box switches back to Tab 1
	vim.api.nvim_feedkeys("3", "x", false)
	local input_win = nil
	for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		local b = vim.api.nvim_win_get_buf(w)
		if vim.api.nvim_buf_get_name(b) == "orca://hub-input" then
			input_win = w
			break
		end
	end
	ok(input_win ~= nil, "expected orca://hub-input on Tab 3 Chat")
	local draft_buf = vim.api.nvim_win_get_buf(input_win)
	vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "draft line one", "line two" })
	vim.api.nvim_set_current_win(input_win)
	vim.api.nvim_feedkeys("1", "x", false)
	eq(vim.bo[vim.api.nvim_get_current_buf()].filetype, "orca")
	eq(#vim.api.nvim_tabpage_list_wins(0), 3) -- tree + hub + persistent usage bar
	vim.api.nvim_feedkeys("3", "x", false)
	local _, restored = hub.get_chat_windows(vim.api.nvim_get_current_win())
	eq(restored.buf, draft_buf)
	eq(vim.api.nvim_buf_get_lines(restored.buf, 0, -1, false), { "draft line one", "line two" })

	-- Enter selects a parent bot without toggling its children in either direction.
	local tree_win = vim.fn.bufwinid(tbuf)
	local mru = require("orca.mru")
	local visit, run = mru.record_visit, cli.run
	mru.record_visit = function() end
	cli.run = function(_, cb) cb({ chats = {} }) end
	local success, err = pcall(function()
		for _, key in ipairs({ "zc", "zo" }) do
			vim.api.nvim_set_current_win(tree_win)
			ok(vim.fn.search("bot-alpha", "w") > 0)
			vim.api.nvim_feedkeys(key, "x", false)
			vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
			eq(vim.api.nvim_get_current_buf(), draft_buf)
			local text = table.concat(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), "\n")
			eq(text:find("feat-ui", 1, true) ~= nil, key == "zo")
		end
	end)
	mru.record_visit, cli.run = visit, run
	ok(success, err)

	-- Close cleanly
	vim.api.nvim_feedkeys("q", "x", false)
	hub.reset_live_state()
	cli.list_workspaces = orig_list
	cli.resolve_current_bot = orig_resolve
	cli.list_bots = orig_bots
end)

test("files classifies docs vs code, scans bot folders, and renders in hub Tab 7", function()
	local md = files.classify_file("reports/review.md")
	eq(md.is_doc, true)
	eq(md.open_mode, "nvim")
	eq(md.badge, "MD")

	local html = files.classify_file("charts/summary.html")
	eq(html.is_doc, true)
	eq(html.open_mode, "external")
	eq(html.badge, "HTML")

	local pdf = files.classify_file("brief.pdf")
	eq(pdf.is_doc, true)
	eq(pdf.open_mode, "external")
	eq(pdf.is_binary, true)

	local code = files.classify_file("src/app.ts")
	eq(code.is_doc, false)
	eq(code.open_mode, "nvim")

	local dir = make_tmp_dir("bot_docs")
	vim.fn.mkdir(dir .. "/reports", "p")
	vim.fn.mkdir(dir .. "/node_modules", "p")
	vim.fn.mkdir(dir .. "/.hidden", "p")
	vim.fn.writefile({ "# Summary" }, dir .. "/reports/summary.md")
	vim.fn.writefile({ "<h1>Chart</h1>" }, dir .. "/reports/chart.html")
	vim.fn.writefile({ "print('hi')" }, dir .. "/script.py")
	vim.fn.writefile({ "ignored" }, dir .. "/old.md.bak-1")
	vim.fn.writefile({ "ignored" }, dir .. "/node_modules/pkg.md")
	vim.fn.writefile({ "ignored" }, dir .. "/.hidden/secret.md")

	local found = files.scan_folder_files({
		worktreeId = "folder:bot-docs",
		workspaceKind = "folder-workspace",
		displayName = "bot-docs",
		path = dir,
	})
	eq(#found, 3)
	local rels = {}
	for _, f in ipairs(found) do
		rels[f.path] = f
	end
	ok(rels["reports/summary.md"] and rels["reports/summary.md"].is_doc == true, "md should be classified as doc")
	ok(
		rels["reports/chart.html"] and rels["reports/chart.html"].open_mode == "external",
		"html should open externally"
	)
	ok(rels["script.py"] and rels["script.py"].is_doc == false, "py should not be classified as doc")

	-- Verify hub Tab 7 renders files and `f` filters to docs only
	cache.clear()
	local orig_list = cli.list_workspaces
	local orig_resolve = cli.resolve_current_bot
	local orig_bots = cli.list_bots
	local orig_run = cli.run
	cli.list_workspaces = function(cb)
		cb({
			{
				worktreeId = "folder:bot-docs",
				workspaceKind = "folder-workspace",
				botHome = true,
				bot = "bot-docs",
				displayName = "bot-docs",
				path = dir,
			},
		}, nil)
	end
	cli.resolve_current_bot = function(_, cb)
		cb(nil)
	end
	cli.list_bots = function(cb)
		cb({}, nil)
	end
	cli.run = function(args, cb)
		if args[1] == "artifacts" then
			cb({ artifacts = {} }, nil)
			return
		end
		cb({}, nil)
	end

	hub.open({ tab = "files", layout = "tab", sidebar = false, poll_interval_ms = 60000 })
	local hbuf = vim.api.nvim_get_current_buf()
	local all_text = table.concat(vim.api.nvim_buf_get_lines(hbuf, 0, -1, false), "\n")
	contains(all_text, "reports/summary.md")
	contains(all_text, "reports/chart.html")
	contains(all_text, "script.py")

	-- Press `f` to filter to docs only (script.py disappears, md & html remain)
	vim.api.nvim_feedkeys("f", "x", false)
	local docs_text = table.concat(vim.api.nvim_buf_get_lines(hbuf, 0, -1, false), "\n")
	contains(docs_text, "reports/summary.md")
	contains(docs_text, "reports/chart.html")
	ok(docs_text:find("script.py", 1, true) == nil, "docs-only filter should hide script.py")

	local hub_win = vim.api.nvim_get_current_win()
	local tab = vim.api.nvim_get_current_tabpage()
	local row = vim.fn.search("reports/summary.md", "w")
	ok(row > 0, "expected a report row")
	vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
	eq(vim.api.nvim_get_current_tabpage(), tab)
	eq(cli.normalize_path(vim.api.nvim_buf_get_name(0)), cli.normalize_path(dir .. "/reports/summary.md"))
	eq(vim.api.nvim_get_current_win(), hub_win)
	vim.api.nvim_feedkeys(vim.keycode("<C-^>"), "x", false)
	eq(vim.api.nvim_get_current_buf(), hbuf)
	eq(vim.api.nvim_win_get_cursor(hub_win)[1], row)
	for _, key in ipairs({"<C-v>", "<C-s>"}) do
		vim.api.nvim_feedkeys(vim.keycode(key), "x", false)
		eq(vim.api.nvim_win_get_buf(hub_win), hbuf)
		local axis = key == "<C-v>" and 2 or 1
		ok(vim.api.nvim_win_get_position(0)[axis] > vim.api.nvim_win_get_position(hub_win)[axis], "wrong split direction")
		vim.cmd.close()
	end
	vim.api.nvim_feedkeys("gF", "x", false)
	ok(vim.api.nvim_get_current_tabpage() ~= tab)
	eq(cli.normalize_path(vim.api.nvim_buf_get_name(0)), cli.normalize_path(dir .. "/reports/summary.md"))
	vim.cmd.tabclose()
	vim.api.nvim_feedkeys("q", "x", false)
	cli.list_workspaces = orig_list
	cli.resolve_current_bot = orig_resolve
	cli.list_bots = orig_bots
	cli.run = orig_run
	cache.clear()
end)

test("notify emits in-editor toasts on needs_you and working->done transitions with cooldown", function()
	cache.clear()
	notify_mod.reset()
	notify_mod.setup({ enabled = true, on_needs_you = true, on_done = true, cooldown_ms = 5000 })
	hub.reset_live_state()

	cache.set("workspaces", {
		{
			worktreeId = "wt-demo",
			workspaceKind = "git",
			repo = "acme-api",
			displayName = "feat-auth",
		},
	})

	local captured = {}
	local orig_notify = vim.notify
	vim.notify = function(msg, level, opts)
		table.insert(captured, { msg = msg, level = level, title = opts and opts.title })
	end

	-- 1) Initial idle `done` (prev=nil) must NOT spam a toast
	orca.on_event({ type = "agent.status.changed", workspaceId = "wt-demo", paneKey = "p1", state = "done", title = "Claude" })
	eq(#captured, 0)

	-- 2) Transition into `working` is silent (shown in statusline/tree)
	orca.on_event({ type = "agent.status.changed", workspaceId = "wt-demo", paneKey = "p1", state = "working", title = "Claude" })
	eq(#captured, 0)

	-- 3) Transition `working` -> `blocked` fires WARN toast with resolved repo/workspace label
	orca.on_event({ type = "agent.status.changed", workspaceId = "wt-demo", paneKey = "p1", state = "blocked", title = "Approve deploy" })
	eq(#captured, 1)
	eq(captured[1].level, vim.log.levels.WARN)
	eq(captured[1].title, "Orca")
	contains(captured[1].msg, "! Needs you")
	contains(captured[1].msg, "acme-api/feat-auth")
	contains(captured[1].msg, "Approve deploy")

	-- 4) Repeated identical `blocked` event is suppressed
	orca.on_event({ type = "agent.status.changed", workspaceId = "wt-demo", paneKey = "p1", state = "blocked", title = "Approve deploy" })
	eq(#captured, 1)

	-- 5) `working` -> `done` fires INFO toast
	orca.on_event({ type = "agent.status.changed", workspaceId = "wt-demo", paneKey = "p1", state = "working", title = "Run tests" })
	orca.on_event({ type = "agent.status.changed", workspaceId = "wt-demo", paneKey = "p1", state = "done", title = "Run tests" })
	eq(#captured, 2)
	eq(captured[2].level, vim.log.levels.INFO)
	contains(captured[2].msg, "✓ Agent done")
	contains(captured[2].msg, "acme-api/feat-auth")

	vim.notify = orig_notify
	hub.reset_live_state()
	notify_mod.reset()
	cache.clear()
end)

test("P0 regressions: best agent selection, poll reconciliation, per-bot statusline, preview keys, and OrcaJump", function()
	cache.clear()
	items_mod.reset_counts()
	hub.reset_live_state()
	notify_mod.reset()

	-- 1) B1: pick_best_agent prefers blocked agent over earlier done agent and labels honestly
	local wt = {
		worktreeId = "wt-multi",
		displayName = "feat-auth",
		bot = "bot-alpha",
		agents = {
			{ paneKey = "p-old", orcaSessionId = "s-done", state = "done", updatedAt = 1000, taskTitle = "Old task" },
			{ paneKey = "p-blk", orcaSessionId = "s-blocked", state = "blocked", updatedAt = 2000, taskTitle = "Need approval" },
		},
	}
	local best = tree_mod.pick_best_agent(wt, {})
	eq(best.session_id, "s-blocked")
	contains(best.label, "feat-auth")
	contains(best.label, "Need approval")

	-- 2) B4: newer polled `done` overrides older live `blocked`, and reconcile_live_agents drops stale entries
	local live = tree_mod.new_live_state()
	tree_mod.apply_event(live, {
		type = "agent.status.changed",
		workspaceId = "wt-reconcile",
		paneKey = "p-1",
		state = "blocked",
		receivedAt = 1000,
	})
	local polled_wt = {
		worktreeId = "wt-reconcile",
		displayName = "fix-bug",
		agents = { { paneKey = "p-1", state = "done", updatedAt = 2000 } },
	}
	local st = tree_mod.evaluate_worktree_status(polled_wt, live.agents, 0)
	eq(st.state, "idle")
	tree_mod.reconcile_live_agents(live, { polled_wt })
	eq(live.agents["wt-reconcile"], nil)

	-- 3) B5: single-bot item fetch preserves other bots' needs-you counts in statusline
	local orig_run = cli.run
	cli.run = function(args, cb)
		if args[1] == "bot" and args[2] == "item" and args[3] == "list" then
			local b = args[5]
			if b == "bot-a" then
				cb({ botName = "bot-a", items = { { number = 1, status = "needs-you", title = "Review A" } } }, nil)
			else
				cb({ botName = "bot-b", items = { { number = 2, status = "planned", title = "Plan B" } } }, nil)
			end
			return
		end
		cb({}, nil)
	end
	items_mod.fetch_items_for_bots({ "bot-a", "bot-b" }, function() end, { force = true })
	eq(items_mod.last_needs_you_count, 1)
	items_mod.fetch_items_for_bots({ "bot-b" }, function() end, { force = true })
	eq(items_mod.last_needs_you_count, 1)

	-- 4) B6: files preview float maps e, b, O on the preview buffer
	local dir = make_tmp_dir("preview_keys")
	local md_path = dir .. "/report.md"
	vim.fn.writefile({ "# Agent Report", "Looks good." }, md_path)
	files.open_file({ path = "report.md", abs = md_path, ext = "md", badge = "MD", is_binary = false }, { mode = "preview" })
	local pbuf = vim.api.nvim_get_current_buf()
	eq(vim.fn.maparg("e", "n", false, true).buffer, 1)
	eq(vim.fn.maparg("b", "n", false, true).buffer, 1)
	eq(vim.fn.maparg("O", "n", false, true).buffer, 1)
	vim.api.nvim_feedkeys("q", "x", false)

	-- 5) P0-1: toast stores last_attention and jump_to_attention deep-links :Orca straight into Chat on that session
	local orig_notify = vim.notify
	local orig_list = cli.list_workspaces
	local orig_bots = cli.list_bots
	local read_addrs = {}
	vim.notify = function() end
	cli.list_workspaces = function(cb)
		cb({ wt }, nil)
	end
	cli.list_bots = function(cb)
		cb({}, nil)
	end
	cli.run = function(args, cb)
		if args[1] == "agent" and args[2] == "read" then
			table.insert(read_addrs, args[3])
			cb({ state = "blocked", entries = { { role = "assistant", text = "Please approve" } } }, nil)
			return
		end
		cb({}, nil)
	end
	orca.on_event({
		type = "agent.status.changed",
		workspaceId = "wt-multi",
		paneKey = "p-blk",
		sessionId = "s-blocked",
		state = "blocked",
		title = "Need approval",
	})
	ok(notify_mod.get_last_attention() ~= nil, "expected last_attention recorded")
	eq(orca.jump_to_attention(), true)
	eq(vim.bo[vim.api.nvim_get_current_buf()].filetype, "orca")
	eq(read_addrs[1], "orca_session_id:s-blocked")

	vim.api.nvim_feedkeys("q", "x", false)
	vim.notify = orig_notify
	cli.run = orig_run
	cli.list_workspaces = orig_list
	cli.list_bots = orig_bots
	items_mod.reset_counts()
	hub.reset_live_state()
	notify_mod.reset()
	cache.clear()
end)

test("items.open_item_detail handles multi-line descriptions and question.decisions cleanly", function()
	local orig_run = cli.run
	cli.run = function(args, cb)
		if args[1] == "bot" and args[2] == "item" and args[3] == "show" then
			cb({
				item = {
					number = 42,
					title = "Split service by region",
					status = "needs_you",
					owner = { name = "demo-pm" },
					doneMeans = "Each region has its own deployment",
					description = "Line one of description\nLine two\n\n- bullet A\n- bullet B",
					question = {
						text = "Draft review ask:\nLine 2 of question",
						decisions = {
							{
								question = "Post the review ask?",
								replies = {
									{ label = "Yes, post it", recommended = true },
									{ label = "Skip" },
								},
							},
						},
					},
					chat = { id = "chat-42" },
				},
				events = {},
			}, nil)
			return
		end
		cb({}, nil)
	end

	items_mod.open_item_detail(42, "demo-pm")
	local buf = vim.api.nvim_get_current_buf()
	local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
	contains(text, "# #42 Split service by region")
	contains(text, "Needs Your Decision")
	contains(text, "Line 2 of question")
	contains(text, "Post the review ask?")
	contains(text, "Yes, post it _(recommended)_")
	contains(text, "Line two")
	eq(vim.fn.maparg("a", "n", false, true).buffer, 1)
	eq(vim.fn.maparg("O", "n", false, true).buffer, 1)

	vim.api.nvim_feedkeys("q", "x", false)
	cli.run = orig_run
end)

test("open_worktree_tab opens :tcd tab with right-side docked workspace chat and toggle_chat_dock toggles it", function()
	cache.clear()
	local dir = make_tmp_dir("ws_session")
	local orig_run = cli.run
	local orig_agents = cli.list_agents

	cli.list_agents = function(cb)
		cb({
			{
				orcaSessionId = "sess-chat-1",
				kind = "chat",
				agent = "claude",
				state = "done",
				worktreeId = "wt-session-1",
				workspace = "demo-wt",
				title = "Implement feature",
				updatedAt = 2000,
			},
		}, nil)
	end
	local sent_messages = {}
	cli.run = function(args, cb)
		if args[1] == "agent" and args[2] == "read" and args[3] == "orca_session_id:sess-chat-1" then
			cb({
				state = "done",
				entries = {
					{ kind = "message", role = "user", text = "Hello agent" },
					{ kind = "message", role = "assistant", text = "All tests pass!" },
				},
			}, nil)
			return
		elseif args[1] == "agent" and args[2] == "send" then
			table.insert(sent_messages, table.concat(args, " "))
			cb({ requestId = "req-1" }, nil)
			return
		end
		cb({}, nil)
	end

	local orig_wts = cli.list_workspaces
	cli.list_workspaces = function(cb)
		cb({
			{
				worktreeId = "wt-session-1",
				workspaceKind = "git",
				repo = "acme-api",
				displayName = "demo-wt",
				sidebarStatus = "active",
				path = dir,
			},
		}, nil)
	end

	orca.setup({ prefix = false, worktrees = { picker = "none", sidebar = true, chat_dock = true } })
	local wt = {
		worktreeId = "wt-session-1",
		workspaceKind = "git",
		repo = "acme-api",
		displayName = "demo-wt",
		path = dir,
	}
	orca.open_worktree_tab(wt, "demo-wt")

	-- Tab is :tcd'd to worktree and has 5 windows: far-left Orca sidebar + center editor + right transcript + inline input + bottom usage bar
	eq(cli.normalize_path(vim.fn.getcwd()), cli.normalize_path(dir))
	local wins = vim.api.nvim_tabpage_list_wins(0)
	eq(#wins, 5)
	local sb_buf, sb_win, dock_buf, dock_win, input_buf, input_win, bar_win = nil, nil, nil, nil, nil, nil, nil
	for _, w in ipairs(wins) do
		local b = vim.api.nvim_win_get_buf(w)
		local name = vim.api.nvim_buf_get_name(b)
		if vim.startswith(name, "orca://sidebar/") then
			sb_buf = b
			sb_win = w
		elseif vim.startswith(name, "orca://chat/") then
			dock_buf = b
			dock_win = w
		elseif vim.startswith(name, "orca://chat-input/") then
			input_buf = b
			input_win = w
		elseif vim.startswith(name, "orca://usage-bar#") then
			bar_win = w
		end
	end
	ok(bar_win ~= nil and vim.api.nvim_win_get_height(bar_win) == 1, "expected 1-line bottom orca://usage-bar")
	ok(sb_buf ~= nil and sb_win ~= nil, "expected far-left docked orca://sidebar buffer")
	eq(vim.bo[sb_buf].filetype, "orca-sidebar")
	eq(vim.api.nvim_win_get_position(sb_win)[2], 0)
	local sb_text = table.concat(vim.api.nvim_buf_get_lines(sb_buf, 0, -1, false), "\n")
	contains(sb_text, "demo-wt")

	ok(dock_buf ~= nil and dock_win ~= nil, "expected docked right-side orca://chat buffer")
	ok(input_buf ~= nil, "expected docked inline orca://chat-input buffer below transcript")
	eq(vim.bo[dock_buf].filetype, "markdown")
	eq(vim.bo[input_buf].filetype, "orca-input")
	eq(vim.b[input_buf].completion, false)
	local chat_text = table.concat(vim.api.nvim_buf_get_lines(dock_buf, 0, -1, false), "\n")
	contains(chat_text, "Hello agent")
	contains(chat_text, "All tests pass!")

	-- <CR> inserts a newline without sending; <C-s> submits and clears input (no floating window)
	vim.api.nvim_set_current_win(input_win)
	vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { "Please add a unit test" })
	vim.api.nvim_win_set_cursor(input_win, { 1, #"Please add a unit test" })
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
	eq(#sent_messages, 0)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("a<CR>line 2<Esc>", true, false, true), "x", false)
	eq(#sent_messages, 0)
	eq(vim.api.nvim_buf_get_lines(input_buf, 0, -1, false), { "Please add a unit test", "line 2" })
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-s>", true, false, true), "x", false)
	contains(sent_messages[1], "Please add a unit test\nline 2")
	eq(vim.api.nvim_buf_get_lines(input_buf, 0, -1, false), { "" })

	-- Toggling sidebar hides and restores the left Orca sidebar cleanly
	eq(orca.toggle_sidebar(), false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 4)
	eq(orca.toggle_sidebar(), true)
	eq(#vim.api.nvim_tabpage_list_wins(0), 5)
	eq(orca.toggle_sidebar(), false)

	-- Re-entering the same worktree redirects to this tab without reopening hidden panes or resetting widths
	local wt_tp = vim.api.nvim_get_current_tabpage()
	local tab_count = #vim.api.nvim_list_tabpages()
	pcall(vim.api.nvim_win_set_width, dock_win, 30)
	local custom_w = vim.api.nvim_win_get_width(dock_win)
	vim.api.nvim_set_current_tabpage(vim.api.nvim_list_tabpages()[1])
	orca.open_worktree_tab(wt, "demo-wt")
	eq(vim.api.nvim_get_current_tabpage(), wt_tp)
	eq(#vim.api.nvim_list_tabpages(), tab_count)
	eq(#vim.api.nvim_tabpage_list_wins(0), 4)
	eq(vim.api.nvim_win_get_width(dock_win), custom_w)

	-- Toggling chat dock closes BOTH transcript and inline input box cleanly
	eq(orca.toggle_chat_dock(), false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 2)
	eq(orca.toggle_usage_bar(), false)
	eq(#vim.api.nvim_tabpage_list_wins(0), 1)

	-- Close workspace tab
	vim.cmd.tabclose()
	cli.run = orig_run
	cli.list_agents = orig_agents
	cli.list_workspaces = orig_wts
	cache.clear()
end)

test("chat.format_chat_entries and has_pending_question render Orca question prompts and fallback kinds", function()
	local pending_res = {
		state = "working",
		entries = {
			{ kind = "tool", name = "ask_question", state = "running" },
			{ kind = "question", text = "Which layout do you prefer?", pending = true },
		},
	}
	eq(chat.has_pending_question(pending_res), "Which layout do you prefer?")
	local lines = table.concat(chat.format_chat_entries(pending_res), "\n")
	contains(lines, "## ❓ Waiting for your answer (in Orca)")
	contains(lines, "> Which layout do you prefer?")
	contains(lines, "press `O` to answer in Orca GUI")

	local answered_res = {
		state = "done",
		entries = {
			{
				kind = "question",
				text = "Pick deployment target",
				pending = false,
				options = { "Staging", "Production" },
				answer = "Staging",
			},
			{ kind = "approval", text = "Approve running db migration", pending = true },
		},
	}
	eq(chat.has_pending_question(answered_res), nil)
	local answered_lines = table.concat(chat.format_chat_entries(answered_res), "\n")
	contains(answered_lines, "## 💬 Question")
	contains(answered_lines, "1. Staging")
	contains(answered_lines, "2. Production")
	contains(answered_lines, "_Answer: Staging_")
	contains(answered_lines, "## Approval (pending)")
	contains(answered_lines, "Approve running db migration")
end)

test("orca.build_tab_switch_items orders Main Orca Hub, open tabs, and remaining workspaces by urgency", function()
	local dir_open = make_tmp_dir("tab_open")
	local dir_working = make_tmp_dir("tab_working")
	local dir_sleep = make_tmp_dir("tab_sleep")

	-- Open a tab :tcd'd to dir_open
	vim.cmd.tabnew()
	vim.cmd.tcd(vim.fn.fnameescape(dir_open))
	local open_tp = vim.api.nvim_get_current_tabpage()

	local wts = {
		{
			worktreeId = "wt-open",
			workspaceKind = "git",
			repo = "acme-api",
			displayName = "feat-open",
			branch = "refs/heads/feat/open",
			sidebarStatus = "active",
			path = dir_open,
		},
		{
			worktreeId = "wt-sleep",
			workspaceKind = "git",
			repo = "acme-legacy",
			displayName = "old-sleep",
			sidebarStatus = "inactive",
			lastActivityAt = 100,
			path = dir_sleep,
		},
		{
			worktreeId = "wt-work",
			workspaceKind = "git",
			repo = "acme-web",
			displayName = "hot-working",
			sidebarStatus = "working",
			agents = { { paneKey = "p1", state = "working" } },
			lastActivityAt = 500,
			path = dir_working,
		},
	}

	local list = orca.build_tab_switch_items(wts)
	-- #1 is always Main Orca Hub
	eq(list[1].kind, "hub")
	eq(list[1].name, "Main Orca Hub")

	-- Open tab for wt-open appears as open_tab (and is NOT duplicated in unopened worktrees)
	local found_open_tab = nil
	local wt_names = {}
	for _, it in ipairs(list) do
		if it.kind == "open_tab" and it.tabpage == open_tp then
			found_open_tab = it
		elseif it.kind == "worktree" then
			table.insert(wt_names, it.name)
		end
	end
	ok(found_open_tab ~= nil, "expected open_tab entry for dir_open")
	eq(found_open_tab.name, "feat-open")
	eq(found_open_tab.is_current, true)
	-- Unopened worktrees: working workspace ranks ahead of sleeping workspace, and feat-open is deduplicated
	eq(wt_names, { "hot-working", "old-sleep" })

	-- Cleanup tab
	vim.cmd.tabclose()
end)

test("chat working animation helpers extract running tool, session metadata, and render/clear extmarks", function()
	local res = {
		agent = "claude",
		model = "sonnet",
		effort = "high",
		contextRemainingPercent = 72,
		state = "working",
		entries = {
			{ kind = "tool", name = "read_file", state = "completed" },
			{ kind = "tool", name = "execute", state = "running" },
		},
	}
	eq(chat.active_running_tool(res), "execute")
	eq(chat.format_session_meta(res), "claude · sonnet · high · 72% ctx")
	eq(chat.active_running_tool({ entries = { { kind = "tool", name = "read_file", state = "completed" } } }), nil)

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "## Bot / Agent", "Checking..." })
	local ns = vim.api.nvim_create_namespace("test_chat_anim")
	chat.render_working_extmark(buf, ns, {
		working = true,
		frame = 2,
		tool = "execute",
		since_ms = vim.uv.now() - 4000,
	})
	local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
	eq(#marks, 1)
	local vl = marks[1][4].virt_lines
	ok(type(vl) == "table" and #vl == 2, "expected blank spacer + animated status virtual line")
	contains(vl[2][1][1], chat.SPINNER_FRAMES[2])
	contains(vl[2][1][1], "Working")
	contains(vl[2][2][1], "running execute")

	-- Trailing blank line (real chat buffer layout) renders inline virt_text so animation is never clipped below viewport
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "## ✨ Claude", "Checking...", "" })
	chat.render_working_extmark(buf, ns, {
		working = true,
		frame = 3,
		tool = "execute",
		since_ms = vim.uv.now() - 2000,
	})
	local inline_marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
	eq(#inline_marks, 1)
	local vt = inline_marks[1][4].virt_text
	ok(type(vt) == "table" and #vt >= 1, "expected inline virt_text on trailing blank line")
	contains(vt[1][1], chat.SPINNER_FRAMES[3])
	contains(vt[1][1], "Working")

	-- Clearing removes the extmark completely
	chat.render_working_extmark(buf, ns, { working = false })
	eq(#vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}), 0)
	vim.api.nvim_buf_delete(buf, { force = true })
end)

test("chat renders locally queued user messages immediately and reconciles once delivered", function()
	chat.clear_queued_message("sess-q-1")
	chat.enqueue_local_message("sess-q-1", "Follow-up instruction", "req-q-1")
	local before = table.concat(chat.format_chat_entries({
		orcaSessionId = "sess-q-1",
		entries = {
			{ kind = "message", role = "assistant", text = "Still working on previous step" },
		},
	}), "\n")
	contains(before, "## ⏳ You (queued)")
	contains(before, "Follow-up instruction")

	-- Once the message appears in Orca's transcript entries, the queued duplicate disappears automatically
	local after = table.concat(chat.format_chat_entries({
		orcaSessionId = "sess-q-1",
		entries = {
			{ kind = "message", role = "assistant", text = "Still working on previous step" },
			{ kind = "message", role = "user", text = "Follow-up instruction" },
		},
	}), "\n")
	ok(not after:find("You (queued)", 1, true), "queued duplicate must be pruned once delivered")
	contains(after, "## 👤 You")
	contains(after, "Follow-up instruction")
end)

test("chat launcher builds safe launch args, merges model efforts, and remembers launched model/effort metadata", function()
	local model = {
		id = "claude-demo",
		defaultEffort = "medium",
		efforts = {
			{ value = "low", label = "Low" },
			{ value = "medium", label = "Medium" },
			{ value = "high", label = "High" },
		},
		chatEfforts = {
			{ value = "high", label = "High" }, -- duplicate should be deduped
			{ value = "max", label = "Max" },
		},
	}
	local chat_efforts = chat.collect_model_efforts(model, "chat")
	eq(#chat_efforts, 4)
	eq(chat_efforts[2].is_default, true)
	eq(chat_efforts[4].value, "max")

	local term_efforts = chat.collect_model_efforts(model, "terminal")
	eq(#term_efforts, 3)

	-- --effort requires --model; --prompt uses = so leading dashes are flag-safe
	local full_args = chat.build_launch_args({
		agent = "claude",
		surface = "chat",
		worktree_selector = "id:wt-1",
		model = "claude-demo",
		effort = "high",
		prompt = "--check-this",
	})
	eq(full_args, {
		"agent",
		"launch",
		"--agent",
		"claude",
		"--surface",
		"chat",
		"--worktree",
		"id:wt-1",
		"--model",
		"claude-demo",
		"--effort",
		"high",
		"--prompt=--check-this",
		"--json",
	})

	local no_model_args = chat.build_launch_args({
		agent = "codex",
		effort = "high", -- must be omitted when model is nil
	})
	eq(no_model_args, { "agent", "launch", "--agent", "codex", "--surface", "chat", "--json" })

	eq(chat.extract_launched_session_id({ orcaSessionId = "sid-123" }), "sid-123")
	eq(chat.extract_launched_session_id({ outcome = { orcaSessionId = "sid-456" } }), "sid-456")

	chat.remember_session_meta("sid-123", { agent = "claude", model = "Opus Demo", effort = "high" })
	eq(chat.format_session_meta({ agent = "claude", orcaSessionId = "sid-123" }), "claude · Opus Demo · high")
end)

test("chat shows a dim hint where Orca cut a terminal agent message", function()
	local lines = chat.format_chat_entries({
		entries = {
			{ kind = "message", role = "assistant", text = "first part\nlast kept line\n… (truncated)" },
			{ kind = "message", role = "user", text = "short and whole" },
		},
	})
	local joined = table.concat(lines, "\n")
	assert(not joined:find("(truncated)", 1, true), "raw Orca marker is gone")
	assert(joined:find("last kept line\n\n> _… cut by Orca at 1,200 chars", 1, true), "hint follows the kept text")
	local hints = select(2, joined:gsub("cut by Orca", ""))
	eq(hints, 1, "only the cut message gets a hint")
	assert(joined:find("short and whole", 1, true))
end)

test("handoff prompt carries transcript excerpt, saved path and a safe fence", function()
	local res = {
		agent = "codex",
		entries = {
			{ kind = "message", role = "user", text = "fix the tree" },
			{ kind = "message", role = "assistant", text = "done:\n``````lua\nx()\n``````" },
		},
	}
	local full, prompt = chat.build_handoff_text(res, { session_id = "sid-h1", label = "WS · Codex", cwd = "/repo" }, "/state/h.md")
	assert(full:find("fix the tree", 1, true), "full transcript keeps user message")
	assert(prompt:find("Original agent: codex", 1, true))
	assert(prompt:find("Session: WS · Codex", 1, true))
	assert(prompt:find("Original working directory: /repo", 1, true))
	assert(prompt:find("/state/h.md", 1, true), "prompt names the saved transcript")
	assert(prompt:find("```````text", 1, true), "fence is longer than any backtick run in the transcript")

	local long = { agent = "claude", entries = { { kind = "message", role = "user", text = string.rep("line\n", 2000) .. "TAIL" } } }
	local _, p2 = chat.build_handoff_text(long, { session_id = "sid-h2" }, "/state/h2.md")
	assert(p2:find("[earlier messages omitted]", 1, true))
	assert(p2:find("TAIL", 1, true))
	assert(#p2 < 8000, "excerpt is capped")
	assert(not prompt:find("most recent part", 1, true), "unlimited reads do not claim truncation")
	long.limited = true
	local _, p3 = chat.build_handoff_text(long, { session_id = "sid-h3" }, "/state/h3.md")
	assert(p3:find("most recent part", 1, true), "limited reads say the record is partial")
end)

test("tree applies live workspace.status.snapshot push events without CLI polling", function()
	local live = tree_mod.new_live_state()
	local res = tree_mod.apply_event(live, {
		type = "workspace.status.snapshot",
		statuses = {
			{ id = "wt-a", state = "permission", unread = false, terminalCount = 1, lastActivityAt = 1000 },
			{ id = "wt-b", state = "working", unread = true, terminalCount = 2, lastActivityAt = 900 },
			{ id = "wt-c", state = "inactive", unread = false, terminalCount = 0, lastActivityAt = 100 },
		},
	})
	eq(res.changed, true)
	eq(res.needs_full_refresh, false)
	eq(tree_mod.live_summary(live), { needs = 1, working = 1 })

	local wts = {
		{ worktreeId = "wt-a", workspaceKind = "git", repo = "acme", displayName = "alpha", sidebarStatus = "inactive" },
		{ worktreeId = "wt-b", workspaceKind = "git", repo = "acme", displayName = "beta", sidebarStatus = "inactive" },
		{ worktreeId = "wt-c", workspaceKind = "git", repo = "acme", displayName = "gamma", sidebarStatus = "active", liveTerminalCount = 1 },
	}
	local rows, global_st = tree_mod.build_rows(wts, {
		live_agents = live.agents,
		live_ws_statuses = live.workspace_statuses,
	})
	eq(global_st.needs, 1)
	eq(global_st.working, 1)
	local by_name = {}
	for _, r in ipairs(rows) do
		if r.kind == "worktree" then
			by_name[r.label] = r.status
		end
	end
	eq(by_name.alpha.state, "needs_you")
	eq(by_name.beta.state, "working")
	eq(by_name.beta.unread, true)
	-- wt-c transitioned to inactive/0 terminals in the snapshot so it tucked into collapsed SLEEPING
	eq(by_name.gamma, nil)
end)

test("chat.format_quote_lines formats multi-line selections and cli.clamp_scroll_bottom prevents zz overscroll", function()
	local q = chat.format_quote_lines({ "", "  first line", "  ", "  second line", "" }, { strip_indent = 2 })
	eq(q, { "> first line", ">", "> second line" })

	-- Overscroll clamp: scrolling last line to top (zt/zz) gets pulled back so bottom sits flush
	local buf = vim.api.nvim_create_buf(false, true)
	local lines = {}
	for i = 1, 60 do
		table.insert(lines, "line " .. tostring(i))
	end
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	local win = vim.api.nvim_open_win(buf, true, { split = "below", height = 10 })
	vim.wo[win].wrap = false
	vim.api.nvim_win_set_cursor(win, { 60, 0 })
	vim.cmd("normal! zt")
	local before_top = vim.fn.winsaveview().topline
	ok(before_top > 51, "expected zt on line 60 to overscroll topline past 51")
	cli.clamp_scroll_bottom(win, buf)
	local after_top = vim.fn.winsaveview().topline
	eq(after_top, 51)

	-- Tall wrapped line right above the bottom rows must NEVER push the last line (spinner) off-screen
	vim.wo[win].wrap = true
	local win_w = vim.api.nvim_win_get_width(win)
	local wrapped_lines = {}
	for i = 1, 20 do
		table.insert(wrapped_lines, "top " .. tostring(i))
	end
	table.insert(wrapped_lines, string.rep("x", win_w * 4)) -- 4 screen rows tall (line 21)
	for i = 1, 7 do
		table.insert(wrapped_lines, "tail " .. tostring(i)) -- lines 22..28
	end
	table.insert(wrapped_lines, "") -- line 29 (trailing spinner row)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, wrapped_lines)
	vim.api.nvim_win_set_cursor(win, { 29, 0 })
	vim.cmd("normal! zt")
	cli.clamp_scroll_bottom(win, buf)
	local clamped_top = vim.fn.winsaveview().topline
	local visible_rows = vim.api.nvim_win_text_height(win, { start_row = clamped_top - 1, end_row = 28 }).all
	ok(visible_rows <= 10, "clamp_scroll_bottom must never push the final spinner row off-screen")
	eq(clamped_top, 22)

	vim.api.nvim_win_close(win, true)
	vim.api.nvim_buf_delete(buf, { force = true })
end)

test("items open attached markdown and worker reports beside the source", function()
	local gl = items_mod.parse_mr_url("https://gitlab.example.com/team/sub/service-api/-/merge_requests/412#note_1")
	eq(gl.forge, "gitlab")
	eq(gl.repo, "service-api")
	eq(gl.repo_path, "gitlab.example.com/team/sub/service-api")
	eq(gl.number, 412)
	eq(gl.ref_label, "!412")

	local gh = items_mod.parse_mr_url("https://github.com/acme/web/pull/99")
	eq(gh.forge, "github")
	eq(gh.repo, "web")
	eq(gh.number, 99)
	eq(gh.ref_label, "#99")
	eq(items_mod.parse_mr_url("https://example.com/docs"), nil)

	local dir = make_tmp_dir("item_att")
	local md_path = dir .. "/design.md"
	vim.fn.writefile({ "# Design Doc", "", "Details here." }, md_path)

	local item = {
		number = 77,
		title = "Ship feature",
		links = {
			{ kind = "url", ref = "https://gitlab.example.com/team/service-api/-/merge_requests/412" },
			{ kind = "url", ref = "https://example.com/runbook", title = "Runbook" },
			{
				kind = "dispatch",
				ref = "ctx_abc",
				state = "done",
				agent = "claude",
				report = { subject = "Migration report", body = "## Summary\nAll checks passed." },
			},
			{ kind = "file", path = md_path },
		},
	}

	local atts = items_mod.extract_attachments(item)
	eq(#atts, 4)
	eq(atts[1].kind, "mr")
	eq(atts[1].ref, "!412")
	eq(atts[2].kind, "file")
	eq(atts[2].path, md_path)
	eq(atts[3].kind, "report")
	eq(atts[3].title, "Migration report")
	eq(atts[4].kind, "url")

	local tab = vim.api.nvim_get_current_tabpage()
	local source = vim.api.nvim_get_current_win()
	local source_buf = vim.api.nvim_get_current_buf()
	items_mod.open_attachment(atts[3])
	eq(vim.api.nvim_get_current_tabpage(), tab)
	ok(vim.api.nvim_get_current_win() ~= source)
	local rep_text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
	contains(rep_text, "Migration report")
	contains(rep_text, "All checks passed.")
	vim.cmd.close()

	items_mod.open_attachment(atts[2])
	eq(vim.api.nvim_get_current_tabpage(), tab)
	eq(cli.normalize_path(vim.api.nvim_buf_get_name(0)), cli.normalize_path(md_path))
	eq(vim.api.nvim_win_get_buf(source), source_buf)
	vim.cmd.close()

	items_mod.open_attachment(atts[2], { new_tab = true })
	ok(vim.api.nvim_get_current_tabpage() ~= tab)
	vim.cmd.tabclose()
end)

test("chat resolves file:// URIs, path:line refs, and MR URLs at cursor and opens them at exact line", function()
	local dir = make_tmp_dir("chat_links")
	local f1 = dir .. "/alpha file.lua"
	local f2 = dir .. "/beta.lua"
	vim.fn.writefile({ "one", "two", "three", "four" }, f1)
	vim.fn.writefile({ "a", "b", "c", "d", "e" }, f2)

	-- Percent-decoded file:// URI with #L3-L4
	local parsed = chat.parse_file_uri("file://" .. dir .. "/alpha%20file.lua#L3-L4")
	eq(parsed.kind, "file")
	eq(parsed.path, f1)
	eq(parsed.line, 3)

	-- Two markdown links on one line: resolves whichever link cursor col is on
	local line = string.format("See [alpha](file://%s/alpha%%20file.lua#L2) and [beta](file://%s/beta.lua#L4)", dir, dir)
	local first = chat.resolve_link_in_line(line, 8, dir)
	eq(first.path, f1)
	eq(first.line, 2)
	local beta_col = line:find("%[beta%]")
	local second = chat.resolve_link_in_line(line, beta_col + 2, dir)
	eq(second.path, f2)
	eq(second.line, 4)

	-- Backtick relative path:line resolved against worktree base_cwd
	local rel = chat.resolve_link_in_line("Check `beta.lua:5` for details", 10, dir)
	eq(rel.kind, "file")
	eq(rel.path, f2)
	eq(rel.line, 5)

	-- Opening a file link in a new tab jumps straight to the target line
	local before_tabs = #vim.api.nvim_list_tabpages()
	eq(chat.open_link(second, { new_tab = true }), true)
	eq(#vim.api.nvim_list_tabpages(), before_tabs + 1)
	eq(cli.normalize_path(vim.api.nvim_buf_get_name(0)), cli.normalize_path(f2))
	eq(vim.api.nvim_win_get_cursor(0)[1], 4)
	vim.cmd.tabclose()

	local url = "https://github.com/example/project/pull/34"
	local mr = chat.resolve_link_in_line("Review " .. url, 10, dir)
	cache.set("mr_view:" .. url, { title = "Markdown changes" })
	local source = vim.api.nvim_get_current_win()
	eq(chat.open_link(mr), true)
	eq(#vim.api.nvim_list_tabpages(), before_tabs)
	ok(vim.api.nvim_get_current_win() ~= source)
	contains(vim.api.nvim_buf_get_name(0), "orca://mr/")
	vim.cmd.close()
	eq(chat.open_link(mr, { new_tab = true }), true)
	eq(#vim.api.nvim_list_tabpages(), before_tabs + 1)
	vim.cmd.tabclose()
	cache.invalidate("mr_view:" .. url)
end)

test("mru tracks workspace frecency/pins, persists to state, and powers FREQUENT sidebar and OrcaTabs slots", function()
	local mru = require("orca.mru")
	local dir = make_tmp_dir("mru_store")
	mru._set_store_path(dir .. "/mru.json")
	mru.reset()

	local w1 = { worktreeId = "wt-one", workspaceKind = "git", repo = "acme", displayName = "one", path = dir .. "/one" }
	local w2 = { worktreeId = "wt-two", workspaceKind = "git", repo = "acme", displayName = "two", path = dir .. "/two" }
	local w3 = { worktreeId = "wt-three", workspaceKind = "git", repo = "acme", displayName = "three", path = dir .. "/three" }
	local all = { w1, w2, w3 }

	-- Record 3 visits to w2, 1 visit to w1 -> w2 ranks #1, w1 ranks #2
	mru.record_visit(w1)
	mru.record_visit(w2)
	mru.record_visit(w2)
	mru.record_visit(w2)
	local top = mru.top_workspaces(all, 5)
	eq(#top, 2)
	eq(top[1].worktreeId, "wt-two")
	eq(top[2].worktreeId, "wt-one")

	-- Pinning w3 puts w3 into slot [1] ahead of unpinned w2 & w1, and persists across reload
	eq(mru.toggle_pin(w3), true)
	eq(mru.is_pinned(w3), true)
	mru._set_store_path(dir .. "/mru.json") -- force reload from disk
	local reloaded = mru.top_workspaces(all, 5)
	eq(reloaded[1].worktreeId, "wt-three")
	eq(reloaded[2].worktreeId, "wt-two")
	eq(reloaded[3].worktreeId, "wt-one")

	-- Tree renders ⭐ FREQUENT section with [1]..[3] slots
	local rows = tree_mod.build_rows(all, {
		frequent_wts = reloaded,
		local_pins = { ["wt-three"] = true },
	})
	local fav_labels = {}
	for _, r in ipairs(rows) do
		if vim.startswith(r.id, "fav:") then
			table.insert(fav_labels, r.label)
		end
	end
	eq(#fav_labels, 3)
	contains(fav_labels[1], "[1]")
	contains(fav_labels[1], "three")
	contains(fav_labels[2], "[2]")
	contains(fav_labels[2], "two")

	mru.reset()
end)

test("items marks replied needs-you items optimistically, sends clean replies by default, and tree stores agent.usage.snapshot", function()
	items_mod.reset_counts()
	items_mod.configure({ reply_nudge = false })
	local it = { number = 183, title = "Deploy", status = "needs-you", version = 4 }
	-- Default sends clean reply with no appended nudge line
	eq(items_mod.format_reply_payload(it, "Re: item #183\n\nGo ahead"), "Re: item #183\n\nGo ahead")

	-- Explicit target status (e.g. done) and optional custom template still work when requested
	local done_payload = items_mod.format_reply_payload(it, "Shipped", "done")
	contains(done_payload, "please set item #183 status to done")
	items_mod.configure({ reply_nudge = "Custom #{number} ({status})" })
	contains(items_mod.format_reply_payload(it, "Hi"), "Custom #183 (needs-you)")
	items_mod.configure({ reply_nudge = false })

	-- Optimistic replied / done state flips until version or status advances
	items_mod.mark_replied(it)
	eq(items_mod.effective_status(it), "replied")
	items_mod.mark_replied(it, "done")
	eq(items_mod.effective_status(it), "done")
	-- Newer version or changed status clears optimistic override automatically
	eq(items_mod.effective_status({ number = 183, status = "needs-you", version = 5 }), "needs-you")
	eq(items_mod.effective_status(it), "needs-you")

	-- Live agent.usage.snapshot populates live.usage cleanly
	local live = tree_mod.new_live_state()
	local res = tree_mod.apply_event(live, {
		type = "agent.usage.snapshot",
		usage = {
			{ agent = "claude", totalTokens = 80000, messageCount = 20, sessionCount = 2, runningCount = 1 },
		},
	})
	eq(res.changed, true)
	eq(#live.usage, 1)
	eq(live.usage[1].agent, "claude")
	eq(live.usage[1].totalTokens, 80000)
end)

test("usage parses Orca rateLimits, formats bottom statusbar, and renders 1-line dock cleanly", function()
	local usage_mod = require("orca.usage")
	local sample = {
		claude = {
			activeAccountId = "acc-1",
			accounts = { { id = "acc-1", email = "dev@example.com" } },
		},
		rateLimits = {
			claude = {
				status = "ok",
				planType = "team",
				session = { usedPercent = 12, windowMinutes = 300, resetDescription = "5:50 AM" },
				weekly = { usedPercent = 65, windowMinutes = 10080, resetDescription = "Tue 4:00 PM" },
			},
			codex = {
				status = "ok",
				planType = "plus",
				session = { usedPercent = 5, windowMinutes = 300, resetDescription = "5:30 AM" },
				weekly = { usedPercent = 90, windowMinutes = 10080, resetDescription = "Fri 3:22 AM" },
			},
			antigravity = {
				status = "ok",
				weekly = { usedPercent = 100, windowMinutes = 10080 },
			},
			gemini = { status = "unavailable" },
		},
	}

	local parsed = usage_mod.parse_accounts_result(sample)
	eq(#parsed.providers, 3)
	eq(parsed.providers[1].key, "claude")
	eq(parsed.providers[1].windows[1].label, "5h")
	eq(parsed.providers[1].windows[1].used, 12)
	eq(parsed.providers[1].windows[2].label, "7d")
	eq(parsed.providers[1].windows[2].used, 65)
	eq(parsed.providers[2].key, "codex")
	eq(parsed.providers[3].key, "antigravity")
	eq(#parsed.accounts, 1)
	eq(parsed.accounts[1].active, "dev@example.com")

	eq(usage_mod.percent_hl(12), "DiagnosticOk")
	eq(usage_mod.percent_hl(65), "DiagnosticWarn")
	eq(usage_mod.percent_hl(90), "DiagnosticError")

	local line, hls = usage_mod.format_bar_line(parsed, {}, 120)
	contains(line, "Claude")
	contains(line, "5h 12%")
	contains(line, "7d 65%")
	contains(line, "Codex")
	contains(line, "Agy")
	eq(#hls > 0, true)

	usage_mod._set_cached_raw(sample)
	local stl = usage_mod.statusline()
	contains(stl, "Claude 5h 12%/7d 65%")
	contains(stl, "Codex 5h 5%/7d 90%")

	-- Open dedicated 1-line bottom bar and verify geometry + close cleanup
	local h = usage_mod.open_bar()
	eq(h ~= nil and h.is_alive(), true)
	eq(vim.api.nvim_win_get_height(h.win), 1)
	h.render(sample)
	local bar_line = vim.api.nvim_buf_get_lines(h.buf, 0, 1, false)[1]
	contains(bar_line, "Claude")
	contains(bar_line, "Codex")
	h.close()
	eq(h.is_alive(), false)
	usage_mod._set_cached_raw(nil)
end)

test("items caches MR view/diff and mrs.find_worktree_for_mr resolves exact branch or local repo for D DiffviewOpen", function()
	cache.clear()
	local orig_system = vim.system
	local orig_exec = vim.fn.executable
	local calls = 0

	vim.fn.executable = function(bin)
		if bin == "glab" then
			return 1
		end
		return orig_exec(bin)
	end
	vim.system = function(cmd, _opts, cb)
		calls = calls + 1
		local is_diff = cmd[3] == "diff"
		vim.schedule(function()
			cb({
				code = 0,
				stdout = is_diff and "diff --git a/a.lua b/a.lua\n+local x = 1\n"
					or '{"title":"Demo MR","state":"opened","source_branch":"feat/demo","target_branch":"main"}',
				stderr = "",
			})
		end)
	end

	local att = {
		kind = "mr",
		forge = "gitlab",
		repo = "acme-api",
		repo_path = "group/acme-api",
		number = 42,
		ref = "!42",
		url = "https://gitlab.example.com/group/acme-api/-/merge_requests/42",
	}

	local diff1, diff2, diff3 = nil, nil, nil
	items_mod.fetch_mr_diff(att, function(lines)
		diff1 = lines
	end)
	vim.wait(1000, function()
		return diff1 ~= nil
	end)
	eq(calls, 1)
	contains(table.concat(diff1, "\n"), "+local x = 1")

	-- Second call hits cache synchronously without invoking vim.system again
	items_mod.fetch_mr_diff(att, function(lines)
		diff2 = lines
	end)
	eq(diff2 ~= nil, true)
	eq(calls, 1)

	-- Explicit force = true bypasses cache and re-fetches
	items_mod.fetch_mr_diff(att, function(lines)
		diff3 = lines
	end, { force = true })
	vim.wait(1000, function()
		return diff3 ~= nil
	end)
	eq(calls, 2)

	vim.system = orig_system
	vim.fn.executable = orig_exec
	cache.clear()

	-- mrs.find_worktree_for_mr prefers exact branch match, else falls back to local repo worktree
	local wts = {
		{ worktreeId = "wt-main", workspaceKind = "git", repo = "acme-api", branch = "main", path = "/tmp/acme-main" },
		{ worktreeId = "wt-feat", workspaceKind = "git", repo = "acme-api", branch = "feat/demo", path = "/tmp/acme-feat" },
		{ worktreeId = "wt-other", workspaceKind = "git", repo = "other-repo", branch = "main", path = "/tmp/other" },
	}
	local matched, exact = mrs.find_worktree_for_mr(wts, { repo = "acme-api", repo_path = "group/acme-api", source_branch = "feat/demo" })
	eq(matched.worktreeId, "wt-feat")
	eq(exact, true)

	local fallback, exact2 = mrs.find_worktree_for_mr(wts, { repo = "acme-api", repo_path = "group/acme-api", source_branch = "feat/unfetched" })
	eq(fallback.worktreeId, "wt-main")
	eq(exact2, false)
end)

test("chat.apply_chat_highlights colors code, links, URLs, file:line refs, headers, bold/italic, and diffs", function()
	local buf = vim.api.nvim_create_buf(false, true)
	local ns = vim.api.nvim_create_namespace("test_chat_hl")
	local lines = {
		"  ## 👤 You",
		"  Check `lua/orca/chat.lua` and [hub.lua](file:///tmp/hub.lua#L10) or https://example.com/docs.",
		"  ## ✨ Claude",
		"  - **Fixed** *subtle* bug in src/worker.ts:42",
		"  ```diff",
		"  +local ok = true",
		"  -local ok = false",
		"  ```",
		"  ## ⏳ You (queued)",
	}
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	chat.apply_chat_highlights(buf, ns, lines, { start_row = 0, indent = 2 })

	local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
	local seen = {}
	local conceal_count = 0
	for _, m in ipairs(marks) do
		local d = m[4] or {}
		if d.hl_group then
			seen[d.hl_group] = true
		end
		if d.conceal == "" then
			conceal_count = conceal_count + 1
		end
	end

	eq(seen.OrcaChatYou, true)
	eq(seen.OrcaChatAgent, true)
	eq(seen.OrcaChatPrompt, true)
	eq(seen.OrcaChatCodeInline, true)
	eq(seen.OrcaChatLink, true)
	eq(seen.OrcaChatUrl, true)
	eq(seen.OrcaChatBold, true)
	eq(seen.OrcaChatItalic, true)
	eq(seen.OrcaChatBullet, true)
	eq(seen.OrcaChatFileRef, true)
	eq(seen.OrcaChatCodeFence, true)
	eq(seen.OrcaChatCodeLang, true)
	eq(seen.DiffAdd, true)
	eq(seen.DiffDelete, true)
	eq(conceal_count, 2)

	vim.api.nvim_buf_delete(buf, { force = true })
end)

test("chat.merge_session_history retains older entries across sliding windows and streaming updates", function()
	chat.clear_session_history()
	eq(chat.DEFAULT_HISTORY_LIMIT, 100)

	local sid = "sid-history-1"
	local e1 = { kind = "message", role = "user", text = "first" }
	local e2 = { kind = "message", role = "assistant", text = "second" }
	local e3 = { kind = "message", role = "user", text = "third" }
	local e4 = { kind = "message", role = "assistant", text = "fourth part 1" }
	local e4_full = { kind = "message", role = "assistant", text = "fourth part 1 + part 2" }
	local e5 = { kind = "message", role = "user", text = "fifth" }

	-- Initial window: [e1, e2, e3, e4]
	local r1 = chat.merge_session_history(sid, { state = "working", entries = { e1, e2, e3, e4 } })
	eq(#r1.entries, 4)

	-- Window slides forward AND last entry grew in-place: fresh = [e2, e3, e4_full, e5]
	local r2 = chat.merge_session_history(sid, { state = "done", entries = { e2, e3, e4_full, e5 } })
	eq(#r2.entries, 5)
	eq(r2.entries[1].text, "first")
	eq(r2.entries[4].text, "fourth part 1 + part 2")
	eq(r2.entries[5].text, "fifth")

	-- Subsequent identical poll keeps all 5 retained entries without duplicating
	local r3 = chat.merge_session_history(sid, { state = "done", entries = { e2, e3, e4_full, e5 } })
	eq(#r3.entries, 5)
	eq(r3.entries[1].text, "first")

	chat.clear_session_history(sid)
end)

test("chat resolves multi-root/bare filenames, :L10-L20, Item #N, and extracts chat references for o picker", function()
	local bot_dir = make_tmp_dir("chat-bot")
	local wt_dir = make_tmp_dir("chat-wt")
	vim.fn.mkdir(wt_dir .. "/sub", "p")
	local report = bot_dir .. "/REPORT.md"
	local code = wt_dir .. "/sub/worker.lua"
	vim.fn.writefile({ "# Report", "line 2", "line 3" }, report)
	vim.fn.writefile({ "local a = 1", "local b = 2", "local c = 3" }, code)

	local roots = { wt_dir, bot_dir }
	-- Relative file inside bot folder resolved via multi-root list
	local r_rep = chat.resolve_link_in_line("See `REPORT.md` for findings", 8, roots)
	eq(r_rep.kind, "file")
	eq(cli.normalize_path(r_rep.path), cli.normalize_path(report))

	-- Bare filename found in subdirectory + :L2-L3 range parsed cleanly
	local r_bare = chat.resolve_link_in_line("Updated `worker.lua:L2-L3`.", 12, roots)
	eq(r_bare.kind, "file")
	eq(cli.normalize_path(r_bare.path), cli.normalize_path(code))
	eq(r_bare.line, 2)

	-- Item #183 and Markdown [Report](item:183) / (chat:sid-1) Orca URIs resolved cleanly
	local r_item = chat.resolve_link_in_line("Ready for review on Item #183", 25, roots)
	eq(r_item.kind, "item")
	eq(r_item.number, 183)

	local r_item_uri = chat.resolve_link_in_line("The full report is on [Deployment report](item:183).", 30, roots)
	eq(r_item_uri.kind, "item")
	eq(r_item_uri.number, 183)
	eq(r_item_uri.label, "Deployment report")

	local r_chat_uri = chat.resolve_link_in_line("See [worker thread](chat:sid-99).", 10, roots)
	eq(r_chat_uri.kind, "chat")
	eq(r_chat_uri.session_id, "sid-99")

	-- extract_links_from_lines collects unique refs newest-first (including item:N Markdown URIs)
	local refs = chat.extract_links_from_lines({
		"Check `REPORT.md` first",
		"Opened https://gitlab.example.com/group/repo/-/merge_requests/99",
		"Full report on [Deployment report](item:183)",
		"Fixed `sub/worker.lua:L2-L3`",
	}, roots)
	eq(#refs, 4)
	eq(refs[1].target.kind, "file")
	eq(refs[2].target.kind, "item")
	eq(refs[2].title, "Deployment report")
	eq(refs[3].icon, "🔀")
	eq(refs[4].icon, "📝")

	local tab = vim.api.nvim_get_current_tabpage()
	local origin = vim.api.nvim_get_current_win()
	eq(chat.open_link(r_bare), true)
	eq(vim.api.nvim_get_current_tabpage(), tab)
	ok(vim.api.nvim_get_current_win() ~= origin)
	eq(cli.normalize_path(vim.api.nvim_buf_get_name(0)), cli.normalize_path(code))
	eq(vim.api.nvim_win_get_cursor(0)[1], 2)
	local wins = #vim.api.nvim_tabpage_list_wins(tab)
	vim.api.nvim_set_current_win(origin)
	eq(chat.open_link(r_bare), true)
	eq(#vim.api.nvim_tabpage_list_wins(tab), wins)
	vim.cmd.close()
end)

test("mentions discovers skills & files, guards emails, and inserts @ mentions at cursor", function()
	local mentions = require("orca.mentions")
	local dir = make_tmp_dir("mentions-test")
	vim.fn.mkdir(dir .. "/.claude/skills/code-review", "p")
	vim.fn.mkdir(dir .. "/.claude/skills/debug-issue", "p")
	vim.fn.mkdir(dir .. "/src", "p")
	vim.fn.writefile({ "# Skill" }, dir .. "/.claude/skills/code-review/SKILL.md")
	vim.fn.writefile({ "# Doc" }, dir .. "/README.md")
	vim.fn.writefile({ "return 1" }, dir .. "/src/app.lua")

	local skills = mentions.collect_skills(dir, { dir .. "/.claude/skills", dir .. "/.claude/skills" })
	eq(#skills, 2)
	eq(skills[1].name, "code-review")
	eq(skills[1].insert_text, "@code-review")
	eq(skills[1].slash_text, "/code-review")
	eq(skills[2].name, "debug-issue")

	local files = nil
	mentions.collect_files(dir, function(res)
		files = res
	end, { force = true })
	vim.wait(2000, function()
		return files ~= nil
	end)
	eq(#files, 2)
	eq(files[1].label, "README.md")
	eq(files[1].icon, "📝")
	eq(files[1].insert_text, "@README.md")
	eq(files[2].label, "src/app.lua")
	eq(files[2].insert_text, "@src/app.lua")

	-- Smart trigger: start of line or after space triggers; mid-word (email) does not
	eq(mentions.should_trigger_at("", 0), true)
	eq(mentions.should_trigger_at("check ", 6), true)
	eq(mentions.should_trigger_at("dev", 3), false)

	-- Exact insertion at cursor
	local buf = vim.api.nvim_create_buf(false, true)
	local win = vim.api.nvim_get_current_win()
	local prev_buf = vim.api.nvim_win_get_buf(win)
	vim.api.nvim_win_set_buf(win, buf)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "please review now" })
	mentions.insert_at_cursor(buf, win, "@src/app.lua", false, { pos = { 1, 14 } })
	eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "please review @src/app.lua now" })

	mentions.insert_at_cursor(buf, win, "@", false, { pos = { 1, 0 }, trailing_space = false })
	eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "@please review @src/app.lua now" })

	vim.api.nvim_win_set_buf(win, prev_buf)
	vim.api.nvim_buf_delete(buf, { force = true })
	cache.clear()
end)

test("working counts leave a cell after the icon in narrow sidebars", function()
	local lines = tree_mod.render_lines({
		{ id = "wt:demo", kind = "worktree", label = "Long workspace title for testing", prefix = "", status = { state = "working", needs = 0, working = 2 } },
	}, { win_w = 32 })
	contains(lines[1], "⟳ 2")
	ok(vim.fn.strdisplaywidth(lines[1]) <= 32)
end)

test("tree.render_lines makes waiting-for-reply, unread, working, and done agents visually distinct", function()
	tree_mod.ensure_highlights()
	local rows = {
		{ id = "wt:1", kind = "worktree", label = "alpha", prefix = "", status = { state = "needs_you", needs = 1, working = 0 } },
		{ id = "wt:2", kind = "worktree", label = "beta", prefix = "", status = { state = "unread", needs = 0, working = 0, unread = true } },
		{ id = "wt:3", kind = "worktree", label = "gamma", prefix = "", status = { state = "working", needs = 0, working = 1 } },
		{ id = "wt:4", kind = "worktree", label = "delta", prefix = "", status = { state = "done", needs = 0, working = 0 } },
	}
	local lines, hls = tree_mod.render_lines(rows, { win_w = 32 })
	contains(lines[1], "!reply")
	contains(lines[2], "new")
	contains(lines[3], "run")
	contains(lines[4], "✓")

	local by_row = {}
	for _, h in ipairs(hls) do
		by_row[h.row] = by_row[h.row] or {}
		by_row[h.row][h.hl] = true
	end
	eq(by_row[0].OrcaTreeNeedsYouName, true)
	eq(by_row[1].OrcaTreeUnreadName, true)
	eq(by_row[2].OrcaTreeWorkingName, true)
	eq(by_row[3].OrcaTreeDoneName, true)

	local ny_hl = vim.api.nvim_get_hl(0, { name = "OrcaTreeNeedsYouName", link = false })
	eq(ny_hl.bold, true)
end)

test("seen tracker marks workspaces unseen on working->done, clears on read in Neovim, and supports u toggle", function()
	local dir = make_tmp_dir("seen-test")
	local path = dir .. "/seen.json"
	seen_mod._set_store_path(path)
	seen_mod.reset()

	local wt = { worktreeId = "wt-msg-1", workspaceKind = "git", repo = "acme", displayName = "chat-wt", unread = true, lastActivityAt = 1000 }
	-- Unread from Orca starts UNSEEN
	local st1 = tree_mod.evaluate_worktree_status(wt, {}, 0, nil)
	eq(st1.state, "unread")
	eq(st1.unread, true)

	-- Opening/reading in Neovim marks it SEEN immediately (even though Orca still says unread = true)
	seen_mod.mark_seen(wt)
	local st2 = tree_mod.evaluate_worktree_status(wt, {}, 0, nil)
	eq(st2.unread, false)

	-- Persistence across reload
	seen_mod._set_store_path(path)
	local st2_reloaded = tree_mod.evaluate_worktree_status(wt, {}, 0, nil)
	eq(st2_reloaded.unread, false)

	-- Live working -> done transition flips workspace back to UNSEEN automatically
	local live = tree_mod.new_live_state()
	tree_mod.apply_event(live, { type = "agent.status.changed", workspaceId = "wt-msg-1", paneKey = "p1", state = "working" })
	tree_mod.apply_event(live, { type = "agent.status.changed", workspaceId = "wt-msg-1", paneKey = "p1", state = "done" })
	local st3 = tree_mod.evaluate_worktree_status(wt, live.agents, 0, nil)
	eq(st3.state, "unread")
	eq(st3.unread, true)

	-- Manual toggle (`u`) marks SEEN, then UNSEEN again
	eq(seen_mod.toggle(wt, true), false)
	eq(tree_mod.evaluate_worktree_status(wt, {}, 0, nil).unread, false)
	eq(seen_mod.toggle(wt, false), true)
	eq(tree_mod.evaluate_worktree_status(wt, {}, 0, nil).unread, true)

	seen_mod._set_store_path(vim.fn.tempname() .. "_orca_test_seen.json")
	seen_mod.reset()
end)

test("workspace roots are peers across repositories and only real children are nested", function()
	local roots = {
		{ worktreeId = "deploy", repo = "project", displayName = "Deploy", sidebarStatus = "done" },
		{ worktreeId = "peer", repo = "project", displayName = "Peer", sidebarStatus = "active" },
		{ worktreeId = "features", repo = "warehouse", parentWorktreeId = "deploy", displayName = "Features" },
		{ worktreeId = "service", repo = "api", parentWorktreeId = "deploy", displayName = "Service" },
		{ worktreeId = "other", repo = "other", displayName = "main", sidebarStatus = "active" },
	}
	local rows = tree_mod.build_rows(roots, { collapsed = { ["wt:deploy"] = false } })
	local by_id = {}
	for _, row in ipairs(rows) do
		ok(row.kind ~= "repo")
		by_id[row.id] = row
	end
	for _, id in ipairs({ "deploy", "peer", "other" }) do
		eq(by_id["wt:" .. id].parent_id, "sec:workspaces")
		eq(by_id["wt:" .. id].depth, 1)
	end
	eq(by_id["wt:other"].label, "other/main")
	for _, id in ipairs({ "features", "service" }) do
		eq(by_id["wt:" .. id].parent_id, "wt:deploy")
		eq(by_id["wt:" .. id].depth, 2)
	end
end)

test("completed workspaces stay under WORKSPACES until Orca reports them inactive", function()
	local wt = { worktreeId = "finished", repo = "demo", displayName = "completed job", sidebarStatus = "done", liveTerminalCount = 0 }
	local function section(snapshot)
		local rows = tree_mod.build_rows({ wt }, {
			collapsed = { ["sec:workspaces"] = false, ["sec:sleeping"] = false },
			live_ws_statuses = snapshot and { finished = { state = snapshot, terminalCount = 0 } } or nil,
		})
		for _, row in ipairs(rows) do
			if row.id == "wt:finished" then return row.parent_id end
		end
	end
	eq(section(), "sec:workspaces")
	eq(section("inactive"), "sec:sleeping")
	wt.sidebarStatus = "inactive"
	wt.agents = { { state = "done", paneKey = "old" } }
	eq(section(), "sec:sleeping")
	eq(section("done"), "sec:workspaces")
	wt.sidebarStatus = nil
	wt.status = "done"
	eq(section(), "sec:workspaces")
end)

test("WORKSPACES resets on Hub and sidebar reopen but stays expanded through refresh", function()
	local list, bots, resolve = cli.list_workspaces, cli.list_bots, cli.resolve_current_bot
	cli.list_workspaces = function(cb)
		cb({ { worktreeId = "fold-test", workspaceKind = "git", repo = "example", displayName = "open-job", sidebarStatus = "active" } })
	end
	cli.list_bots = function(cb) cb({}) end
	cli.resolve_current_bot = function(_, cb) cb(nil) end
	local function open(initial)
		hub.open({ sidebar = true, usage_bar = false, collapse_workspaces = initial })
	end
	local function check(marker)
		contains(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"), marker .. " 🌿 WORKSPACES")
	end
	local success, err = pcall(function()
		open(nil)
		check("▸")
		vim.api.nvim_feedkeys("WR", "x", false)
		check("▾")
		open(nil)
		check("▸")
		vim.api.nvim_feedkeys("WSS", "x", false)
		check("▸")
		vim.api.nvim_feedkeys("Wq", "x", false)
		open(nil)
		check("▸")
		open(false)
		check("▾")
		vim.api.nvim_feedkeys("q", "x", false)
	end)
	cli.list_workspaces, cli.list_bots, cli.resolve_current_bot = list, bots, resolve
	ok(success, err)
end)

test("tree collapses quiet child worktree subtrees by default and expands active ones", function()
	local wts = {
		{ worktreeId = "wt-parent-quiet", workspaceKind = "git", repo = "acme", displayName = "coord", sidebarStatus = "active", liveTerminalCount = 1 },
		{ worktreeId = "wt-child-idle", workspaceKind = "git", repo = "other", displayName = "idle-kid", parentWorktreeId = "wt-parent-quiet", sidebarStatus = "inactive", liveTerminalCount = 0 },
		{ worktreeId = "wt-parent-busy", workspaceKind = "git", repo = "acme", displayName = "busy-parent", sidebarStatus = "active", liveTerminalCount = 1 },
		{ worktreeId = "wt-child-run", workspaceKind = "git", repo = "other", displayName = "busy-kid", parentWorktreeId = "wt-parent-busy", sidebarStatus = "working", liveTerminalCount = 1 },
	}
	local rows = tree_mod.build_rows(wts, {})
	local labels = {}
	local collapsed_by_label = {}
	for _, r in ipairs(rows) do
		labels[r.label] = true
		collapsed_by_label[r.label] = r.collapsed
	end
	eq(labels["coord"], true)
	eq(collapsed_by_label["coord"], true)
	eq(labels["idle-kid"], nil) -- hidden under collapsed quiet parent
	eq(labels["busy-parent"], true)
	eq(collapsed_by_label["busy-parent"], false)
	eq(labels["busy-kid"], true) -- visible under expanded active parent
end)

test("items.extract_attachments extracts existing markdown file paths and MR URLs from worker report bodies", function()
	local dir = make_tmp_dir("item-report-files")
	local md_path = dir .. "/cutover-runbook-draft.md"
	vim.fn.writefile({ "# Cutover Runbook", "", "## Gate 1" }, md_path)

	local item = {
		number = 186,
		title = "Runbook draft",
		status = "needs_you",
		links = {
			{
				kind = "dispatch",
				ref = "ctx_demo",
				title = "Draft runbook (markdown)",
				report = {
					subject = "Runbook written",
					body = "Wrote " .. md_path .. ": 8 gates and 51 steps. Also opened https://gitlab.example.com/group/app/-/merge_requests/315.",
				},
			},
		},
	}

	local atts = items_mod.extract_attachments(item)
	eq(#atts, 3)
	-- Sorted: MR first, then extracted .md file, then worker report summary
	eq(atts[1].kind, "mr")
	eq(atts[1].number, 315)
	eq(atts[2].kind, "file")
	eq(atts[2].icon, "📝")
	eq(atts[2].path, md_path)
	eq(atts[2].title, "cutover-runbook-draft.md")
	eq(atts[3].kind, "report")
end)

test("reference picker preserves the source and offers directional opens without swallowing typed p", function()
	local split = require("orca.split")
	local win = vim.api.nvim_get_current_win()
	local config = { actions = {}, win = { input = { keys = {} } } }
	local result
	split.picker(config, split.destination(win, "current"), function(_, dest)
		result = dest
	end)
	local keys = config.win.input.keys
	eq(keys.p.mode, { "n" })
	local picker = { close = function() end }
	for key, direction in pairs({ ["<C-v>"] = "right", ["<C-s>"] = "below" }) do
		config.actions[keys[key][1]](picker, {})
		eq(result.split.anchor, win)
		eq(result.split.direction, direction)
		eq(result.split.explicit, true)
	end
	config.actions[keys["<C-t>"][1]](picker, {})
	eq(result.new_tab, true)
	config.actions[keys.p[1]](picker, {})
	eq(result.split.preview, true)
end)

test("pane headers fit narrow splits, mark focus and escape percent signs", function()
	local header = require("orca.header")
	local tabs = {}
	for i, name in ipairs({"Items","MRs","Chat","Agents","Bot","Files"}) do
		tabs[i]={id=name:lower(),label=i.." "..name}
	end
	local function badge(id) return id=="chat" and "[done]" or "" end
	vim.cmd.tabnew()
	vim.cmd.vsplit()
	local win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_width(win,38)
	local function render()
		local bar=header.hub(win,tabs,3,badge,"项目 100% / very long workspace",true)
		return vim.api.nvim_eval_statusline(bar,{winid=win,use_winbar=true,maxwidth=vim.api.nvim_win_get_width(win)}).str
	end
	local active=render()
	contains(active,"▸")
	contains(active,"项目 100%")
	contains(active,"3 Chat [done]")
	vim.cmd.wincmd("w")
	ok(not render():find("▸",1,true))
	vim.cmd.tabclose()
end)

test("native splits can independently open Orca chats, MRs, items, and files", function()
	local split = require("orca.split")
	local dir = make_tmp_dir("orca-split")
	local path = dir .. "/notes with spaces.md"
	vim.fn.writefile({ "# Split notes" }, path)
	local wt = { worktreeId = "split-worktree", path = dir }
	local original_run, original_agents, original_workspaces = cli.run, cli.list_agents, cli.list_workspaces
	local original_select = vim.ui.select
	local original_mrs, original_items = mrs.pick_mrs, items_mod.pick_items
	local sent = {}
	local mr_url = "https://github.com/example/project/pull/37"
	cache.set("mr_view:" .. mr_url, { title = "Split MR", body = "Changes available for review" })
	local columns, lines = vim.o.columns, vim.o.lines
	vim.o.columns, vim.o.lines = 160, 42
	cli.list_workspaces = function(cb)
		cb({ wt })
	end
	cli.list_agents = function(cb)
		cb({
			{ orcaSessionId = "split-a", worktreeId = wt.worktreeId, kind = "chat", title = "First" },
			{ orcaSessionId = "split-b", worktreeId = wt.worktreeId, kind = "chat", title = "Second" },
			{ orcaSessionId = "split-c", worktreeId = wt.worktreeId, kind = "chat", title = "Third" },
		})
	end
	cli.run = function(args, cb)
		if args[1] == "agent" and args[2] == "read" then
			local entries = { { kind = "message", role = "assistant", text = args[3] } }
			if sent[args[3]] then
				table.insert(entries, { kind = "message", role = "user", text = sent[args[3]] })
			end
			cb({ state = "done", entries = entries })
			return
		end
		if args[1] == "agent" and args[2] == "send" then
			sent[args[4]] = args[5]:sub(#"--text=" + 1)
			cb({})
			return
		end
		if args[1] == "bot" and args[3] == "show" then
			cb({ item = { number = 47, title = "Split Item", status = "needs-you", description = "Item details" } })
			return
		end
		cb({})
	end
	mrs.pick_mrs = function(opts)
		opts.preloaded = {
			{ ref_label = "#37", title = "Split MR", source_branch = "feature", author = "dev", web_url = mr_url, wt = wt },
		}
		original_mrs(opts)
	end
	items_mod.pick_items = function(opts)
		opts.preloaded = { { number = 47, title = "Split Item", status = "needs-you" } }
		original_items(opts)
	end

	vim.cmd.tabnew()
	local tab = vim.api.nvim_get_current_tabpage()
	local code = vim.api.nvim_get_current_win()
	local first = chat.open_dock({ wt = wt, session_id = "split-a", focus = true })
	local input_a = first.get_input_box()
	vim.api.nvim_buf_set_lines(input_a.buf, 0, -1, false, { "first draft" })

	local success, err = pcall(function()
		vim.api.nvim_create_augroup("OrcaSplitKeymaps", { clear = true })
		vim.keymap.set("n", "<C-w>v", function()
			error("the former Orca split mapping must be removed")
		end, { buffer = first.buf, desc = "Orca: Open split picker" })
		split.setup()
		vim.api.nvim_set_current_win(first.win)
		local here = split.destination(first.win, "current")
		eq(split.open_file(path,here.split),first.win)
		ok(not input_a.is_alive(), "inline file must occupy the whole chat column")
		eq(vim.api.nvim_buf_get_lines(0,0,-1,false),{"# Split notes"})
		vim.api.nvim_feedkeys(vim.keycode("<C-^>"),"x",false)
		ok(first.is_alive() and input_a.is_alive(), "dock and reply must survive inline file opens")
		eq(vim.api.nvim_buf_get_lines(input_a.buf,0,-1,false),{"first draft"})
		ok(vim.wo[first.win].winfixbuf)
		for _, from_reply in ipairs({ true, false }) do
			for _, key in ipairs({ "<C-w>v", "<C-w>s" }) do
				vim.api.nvim_set_current_win(from_reply and input_a.win or first.win)
				vim.api.nvim_feedkeys(vim.keycode(key), "x", false)
				local clone_win = vim.api.nvim_get_current_win()
				ok(vim.wait(500, function()
					local dock = chat.get_dock_for_window(clone_win)
					return dock and dock.win == clone_win and dock.get_input_box() ~= nil
				end), "expected independent chat " .. key)
				local clone = chat.get_dock_for_window(clone_win)
				eq(vim.api.nvim_win_get_height(input_a.win), 4, "source composer height " .. key)
				local reply = clone.get_input_box()
				for _, pair in ipairs({ { first.win, input_a.win }, { clone_win, reply.win } }) do
					local top, bottom = unpack(pair)
					eq(vim.api.nvim_win_get_width(top), vim.api.nvim_win_get_width(bottom))
					eq(vim.api.nvim_win_get_position(top)[2], vim.api.nvim_win_get_position(bottom)[2])
					eq(vim.api.nvim_win_call(top, function() return vim.fn.win_getid(vim.fn.winnr("j")) end), bottom)
				end
				clone.close()
				ok(input_a.is_alive())
			end
		end
		local picker_calls = 0
		vim.ui.select = function(entries, _, cb)
			picker_calls = picker_calls + 1
			cb(vim.iter(entries):find(function(entry)
				return entry.ag.orcaSessionId == "split-b"
			end))
		end
		vim.api.nvim_set_current_win(first.win)
		vim.api.nvim_feedkeys(vim.keycode("<C-w>v"), "x", false)
		local native_win = vim.api.nvim_get_current_win()
		ok(native_win ~= first.win, "expected native split window")
		ok(vim.wait(500, function()
			return chat.get_dock_for_window(native_win) ~= nil
		end), "expected an independent chat pane")
		local second = chat.get_dock_for_window(native_win)
		ok(first.buf ~= second.buf, "expected a new transcript")
		contains(table.concat(vim.api.nvim_buf_get_lines(second.buf, 0, -1, false), "\n"), "split-a")
		eq(picker_calls, 0)
		vim.api.nvim_feedkeys("/", "x", false)
		eq(second.win, native_win)
		eq(picker_calls, 1)
		local input_b = second.get_input_box()
		ok(input_a.buf ~= input_b.buf, "expected a new composer")
		eq(vim.api.nvim_get_current_tabpage(), tab)
		contains(table.concat(vim.api.nvim_buf_get_lines(first.buf, 0, -1, false), "\n"), "split-a")
		contains(table.concat(vim.api.nvim_buf_get_lines(second.buf, 0, -1, false), "\n"), "split-b")
		eq(vim.api.nvim_win_get_position(second.win)[2], vim.api.nvim_win_get_position(input_b.win)[2])
		ok(vim.api.nvim_win_get_position(first.win)[2] ~= vim.api.nvim_win_get_position(second.win)[2])
		vim.api.nvim_win_set_cursor(first.win, { 1, 0 })
		local first_view = vim.api.nvim_win_call(first.win, vim.fn.winsaveview)
		local first_lines = vim.api.nvim_buf_get_lines(first.buf, 0, -1, false)
		vim.ui.select = function(entries, _, cb)
			cb(vim.iter(entries):find(function(entry)
				return entry.ag.orcaSessionId == "split-c"
			end))
		end
		vim.api.nvim_set_current_win(second.win)
		vim.api.nvim_feedkeys("/", "x", false)
		contains(table.concat(vim.api.nvim_buf_get_lines(second.buf, 0, -1, false), "\n"), "split-c")
		vim.api.nvim_buf_set_lines(input_b.buf, 0, -1, false, { "second draft" })
		vim.api.nvim_set_current_win(input_b.win)
		vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
		eq(sent, { ["orca_session_id:split-c"] = "second draft" })
		eq(vim.api.nvim_buf_get_lines(input_b.buf, 0, -1, false), { "" })
		eq(vim.api.nvim_buf_get_lines(input_a.buf, 0, -1, false), { "first draft" })
		eq(vim.api.nvim_buf_get_lines(first.buf, 0, -1, false), first_lines)
		eq(vim.api.nvim_win_call(first.win, vim.fn.winsaveview), first_view)
		vim.api.nvim_set_current_win(second.win)
		vim.api.nvim_buf_set_lines(input_b.buf, 0, -1, false, { "saved draft" })
		chat.open_link({ kind = "url", url = mr_url }, split.destination(second.win, "current"))
		ok(not input_b.is_alive() and input_a.is_alive(), "only the MR pane should lose its composer")
		vim.api.nvim_feedkeys("q", "x", false)
		ok(input_b.is_alive() and second.is_alive())
		eq(vim.api.nvim_buf_get_lines(input_b.buf, 0, -1, false), { "saved draft" })
		vim.cmd.edit(vim.fn.fnameescape(path))
		ok(vim.wait(500, function()
			return not input_b.is_alive()
		end), "expected replacing a chat to clean up its composer")
		eq(vim.api.nvim_get_current_win(), native_win)
		eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "# Split notes" })
		vim.api.nvim_feedkeys(vim.keycode("<C-^>"), "x", false)
		ok(second.is_alive() and input_b.is_alive(), "native alternate buffer should restore the chat")
		eq(vim.api.nvim_buf_get_lines(input_b.buf, 0, -1, false), { "saved draft" })
		second.close()
		ok(first.is_alive() and input_a.is_alive())

		for _, kind in ipairs({ "mr", "item" }) do
			vim.ui.select = function(entries, _, cb)
				cb(entries[1])
			end
			vim.api.nvim_set_current_win(first.win)
			vim.api.nvim_feedkeys(vim.keycode("<C-w>v"), "x", false)
			local target = vim.api.nvim_get_current_win()
			vim.cmd.OrcaPane(kind)
			eq(vim.api.nvim_get_current_win(), target)
			eq(vim.api.nvim_get_current_tabpage(), tab)
			local expected = kind == "item" and "orca://item/" or "orca://mr/"
			contains(vim.api.nvim_buf_get_name(0), expected)
			local source = vim.api.nvim_get_current_buf()
			vim.api.nvim_feedkeys(vim.keycode("<C-w>v"), "x", false)
			local duplicate = vim.api.nvim_get_current_win()
			ok(vim.wait(500, function()
				return vim.api.nvim_win_get_buf(duplicate) ~= source
			end), "expected an independent " .. kind .. " pane")
			vim.fn.maparg("q", "n", false, true).callback()
			eq(vim.api.nvim_win_get_buf(target), source)
			vim.api.nvim_set_current_win(target)
			vim.fn.maparg("q", "n", false, true).callback()
			eq(vim.api.nvim_get_current_tabpage(), tab)
			ok(first.is_alive())
		end

		vim.ui.select = function(entries, _, cb)
			cb(entries[1])
		end
		vim.api.nvim_set_current_win(first.win)
		vim.api.nvim_feedkeys(vim.keycode("<C-w>s"), "x", false)
		local file_win = vim.api.nvim_get_current_win()
		ok(file_win ~= first.win, "expected native horizontal split window")
		ok(vim.wait(500, function()
			return chat.get_dock_for_window(file_win) ~= nil
		end))
		vim.cmd.OrcaPane("file")
		local opened = vim.wait(2000, function()
			return vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0)) == vim.uv.fs_realpath(path)
		end)
		ok(opened, "expected local file in a split, got " .. vim.api.nvim_buf_get_name(0))
		eq(vim.api.nvim_get_current_tabpage(), tab)
		eq(vim.api.nvim_get_current_win(), file_win)
		eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "# Split notes" })
		ok(vim.api.nvim_win_get_position(file_win)[1] ~= vim.api.nvim_win_get_position(first.win)[1])
		ok(first.is_alive())

		vim.api.nvim_set_current_win(first.win)
		local windows_before_file = #vim.api.nvim_tabpage_list_wins(tab)
		vim.cmd.vsplit(vim.fn.fnameescape(path))
		local native_file = vim.api.nvim_get_current_win()
		local scheduled = false
		vim.schedule(function()
			scheduled = true
		end)
		ok(vim.wait(500, function()
			return scheduled
		end))
		eq(#vim.api.nvim_tabpage_list_wins(tab), windows_before_file + 1)
		eq(vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0)), vim.uv.fs_realpath(path))
		eq(chat.get_dock_for_window(native_file), nil)
		eq(vim.api.nvim_win_get_width(first.win), vim.api.nvim_win_get_width(input_a.win), "vsplit file must span the whole chat")

		vim.ui.select = function(_, _, cb)
			cb(nil)
		end
		local before = #vim.api.nvim_tabpage_list_wins(tab)
		split.pick("right")
		eq(#vim.api.nvim_tabpage_list_wins(tab), before)
		vim.api.nvim_set_current_win(code)
		eq(vim.fn.maparg("<C-w>v", "n"), "")

		hub.open({ tab = "items", sidebar = false, usage_bar = false })
		local hub_tab = vim.api.nvim_get_current_tabpage()
		local original_hub_win = vim.api.nvim_get_current_win()
		local original_hub_buf = vim.api.nvim_get_current_buf()
		contains(vim.wo[original_hub_win].winbar, "%#OrcaTabActive# 1")
		vim.api.nvim_feedkeys(vim.keycode("<C-w>v"), "x", false)
		local cloned_hub_win = vim.api.nvim_get_current_win()
		ok(vim.wait(500, function()
			return vim.api.nvim_win_get_buf(cloned_hub_win) ~= original_hub_buf
		end), "expected an independent hub view")
		contains(vim.wo[cloned_hub_win].winbar, "%#OrcaTabActive# 1")
		vim.api.nvim_feedkeys("3", "x", false)
		contains(vim.wo[cloned_hub_win].winbar, "%#OrcaTabActive# 3")
		contains(vim.wo[original_hub_win].winbar, "%#OrcaTabActive# 1")
		local _, cloned_reply = hub.get_chat_windows(cloned_hub_win)
		ok(cloned_reply and cloned_reply.is_alive())
		vim.api.nvim_buf_set_lines(cloned_reply.buf, 0, -1, false, { "hub draft" })
		vim.api.nvim_set_current_win(cloned_reply.win)
		vim.api.nvim_feedkeys(vim.keycode("<C-w>v"), "x", false)
		local third = vim.api.nvim_get_current_win()
		ok(vim.wait(500, function() return hub.get_chat_windows(third) == third end))
		local _, third_reply = hub.get_chat_windows(third)
		eq(vim.api.nvim_win_get_width(cloned_hub_win), vim.api.nvim_win_get_width(cloned_reply.win))
		eq(vim.api.nvim_win_get_width(third), vim.api.nvim_win_get_width(third_reply.win))
		eq(vim.api.nvim_buf_get_lines(third_reply.buf, 0, -1, false), { "" })
		vim.api.nvim_feedkeys("2", "x", false)
		ok(not third_reply.is_alive() and cloned_reply.is_alive())
		vim.api.nvim_feedkeys("q", "x", false)
		vim.api.nvim_set_current_win(cloned_hub_win)
		eq(vim.api.nvim_buf_get_lines(cloned_reply.buf, 0, -1, false), { "hub draft" })
		vim.api.nvim_feedkeys("q", "x", false)
		eq(vim.api.nvim_get_current_tabpage(), hub_tab)
		ok(vim.api.nvim_win_is_valid(original_hub_win))
		ok(not cloned_reply.is_alive())
		vim.cmd.tabclose()
	end)
	first.close()
	vim.cmd.tabclose()
	mrs.pick_mrs, items_mod.pick_items = original_mrs, original_items
	cache.invalidate("mr_view:" .. mr_url)
	cli.run, cli.list_agents, cli.list_workspaces = original_run, original_agents, original_workspaces
	vim.ui.select = original_select
	vim.o.columns, vim.o.lines = columns, lines
	if not success then
		error(err)
	end
end)

test("visible Orca chats keep polling after FocusLost, fast while working and slow while idle", function()
	local original_run, original_workspaces = cli.run, cli.list_workspaces
	local original_idle_ms = chat.IDLE_POLL_MS
	chat.IDLE_POLL_MS = 1500
	local original_bots, original_resolve = cli.list_bots, cli.resolve_current_bot
	local tab, dock, reader
	local workspace_reads = 0
	local reads = {}
	local wt = { worktreeId = "polling-test", path = make_tmp_dir("polling-test"), repo = "example" }
	cli.list_workspaces = function(cb)
		workspace_reads = workspace_reads + 1
		cb({ wt })
	end
	cli.list_bots = function(cb)
		cb({})
	end
	cli.resolve_current_bot = function(_, cb)
		cb(nil)
	end
	cli.run = function(args, cb)
		if args[1] == "agent" and args[2] == "read" then
			local address = args[3]
			reads[address] = (reads[address] or 0) + 1
			cb({ state = address == "orca_session_id:polling-hub" and "working" or "done", entries = {
				{ kind = "message", role = "assistant", text = address .. " read " .. reads[address] },
			} })
			return
		end
		cb({})
	end
	local success, err = pcall(function()
		hub.open({
			tab = "chat",
			sidebar = false,
			usage_bar = false,
			workspace_id = wt.worktreeId,
			session_id = "polling-hub",
			poll_interval_ms = 2000,
		})
		tab = vim.api.nvim_get_current_tabpage()
		local hub_buf = vim.api.nvim_get_current_buf()
		local hub_win = vim.api.nvim_get_current_win()
		contains(vim.wo[hub_win].winbar, "[working]")
		dock = chat.open_dock({ wt = wt, session_id = "polling-dock" })
		chat.open_reader("polling-reader", "Reader")
		reader = vim.api.nvim_get_current_win()
		local baseline = workspace_reads
		vim.api.nvim_exec_autocmds("FocusLost", { modeline = false })
		ok(vim.wait(3500, function()
			return workspace_reads > baseline
				and (reads["orca_session_id:polling-hub"] or 0) >= 3
				and (reads["orca_session_id:polling-dock"] or 0) >= 2
				and (reads["orca_session_id:polling-reader"] or 0) >= 2
		end), "expected chat and workspace polls while unfocused")
		-- The working Hub chat polls every POLL_MS; the idle dock waits IDLE_POLL_MS between reads.
		local before = vim.deepcopy(reads)
		vim.wait(2000, function()
			return false
		end)
		local hub_delta = reads["orca_session_id:polling-hub"] - before["orca_session_id:polling-hub"]
		local dock_delta = reads["orca_session_id:polling-dock"] - before["orca_session_id:polling-dock"]
		ok(hub_delta >= 3, "working chat should poll fast, got " .. hub_delta .. " reads in 2s")
		ok(dock_delta <= 2, "idle chat should back off, got " .. dock_delta .. " reads in 2s")
		contains(vim.wo[hub_win].winbar, "[working]")
		contains(table.concat(vim.api.nvim_buf_get_lines(hub_buf, 0, -1, false), "\n"), "polling-hub read " .. reads["orca_session_id:polling-hub"])
		contains(table.concat(vim.api.nvim_buf_get_lines(dock.buf, 0, -1, false), "\n"), "polling-dock read " .. reads["orca_session_id:polling-dock"])

		vim.cmd.tabnew()
		local paused = vim.deepcopy(reads)
		ok(not vim.wait(1300, function()
			return not vim.deep_equal(reads, paused)
		end), "hidden tab should not poll chats")
		vim.cmd.tabclose()
		ok(vim.wait(1800, function()
			return reads["orca_session_id:polling-hub"] > paused["orca_session_id:polling-hub"]
				and reads["orca_session_id:polling-dock"] > paused["orca_session_id:polling-dock"]
				and reads["orca_session_id:polling-reader"] > paused["orca_session_id:polling-reader"]
		end), "chats should resume polling on tab return")
	end)
	if reader and vim.api.nvim_win_is_valid(reader) then
		vim.api.nvim_win_close(reader, true)
	end
	if dock then
		dock.close()
	end
	if tab and vim.api.nvim_tabpage_is_valid(tab) then
		vim.api.nvim_set_current_tabpage(tab)
		vim.cmd.tabclose()
	end
	cli.run, cli.list_workspaces = original_run, original_workspaces
	cli.list_bots, cli.resolve_current_bot = original_bots, original_resolve
	chat.IDLE_POLL_MS = original_idle_ms
	vim.api.nvim_exec_autocmds("FocusGained", { modeline = false })
	if not success then
		error(err)
	end
end)

test("Hub MRs and item attachments open unified diffs in one same-tab split", function()
	local original_run, original_workspaces = cli.run, cli.list_workspaces
	local original_bots, original_mrs = cli.list_bots, mrs.fetch_mrs_parallel
	local original_exec = vim.fn.executable
	local url = "https://github.com/example/project/pull/42"
	local wt = { worktreeId = "mr-diff-split", path = make_tmp_dir("mr-diff-split"), branch = "topic", repo = "example" }
	local changed_lines = { "diff --git a/main.lua b/main.lua", "+return 42" }
	local tab
	cache.set("mr_diff:" .. url, changed_lines)
	cache.set("mr_view:" .. url, { title = "Diff candidate", body = "Review in a tab" })
	vim.fn.executable = function(bin)
		return bin == "gh" and 1 or original_exec(bin)
	end
	cli.list_workspaces = function(cb)
		cb({ wt })
	end
	cli.list_bots = function(cb)
		cb({})
	end
	cli.run = function(args, cb)
		if args[1] == "bot" and args[3] == "show" then
			cb({ item = { number = 42, title = "Review example", links = { { kind = "url", ref = url } } } })
			return
		end
		cb({})
	end
	mrs.fetch_mrs_parallel = function(_, cb)
		cb({ { ref_label = "#42", title = "Diff candidate", web_url = url, wt = wt, target_branch = "main" } })
	end
	local success, err = pcall(function()
		hub.open({ tab = "mrs", sidebar = false, usage_bar = false })
		tab = vim.api.nvim_get_current_tabpage()
		local hub_win = vim.api.nvim_get_current_win()
		local hub_buf = vim.api.nvim_get_current_buf()
		local windows = #vim.api.nvim_tabpage_list_wins(tab)
		ok(vim.fn.search("Diff candidate", "w") > 0)
		for _, key in ipairs({"<CR>", "p"}) do
			vim.api.nvim_feedkeys(vim.keycode(key), "x", false)
			eq(vim.bo.filetype,"markdown")
			eq(vim.api.nvim_win_get_config(0).relative, key == "p" and "editor" or "")
			eq(#vim.api.nvim_tabpage_list_wins(tab), windows + (key == "p" and 1 or 0))
			vim.api.nvim_feedkeys("q","x",false)
			eq(vim.api.nvim_get_current_buf(),hub_buf)
		end
		vim.api.nvim_feedkeys("d", "x", false)
		eq(vim.api.nvim_get_current_tabpage(), tab)
		eq(#vim.api.nvim_tabpage_list_wins(tab), windows + 1)
		eq(vim.bo.filetype, "diff")
		eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), changed_lines)
		eq(vim.api.nvim_win_get_buf(hub_win), hub_buf)
		vim.api.nvim_feedkeys("q", "x", false)
		vim.api.nvim_feedkeys("gD", "x", false)
		ok(vim.api.nvim_get_current_tabpage() ~= tab, "expected unified diff in a new tab")
		eq(vim.bo.filetype, "diff")
		eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), changed_lines)
		vim.cmd.tabclose()
		vim.api.nvim_feedkeys("gF", "x", false)
		ok(vim.api.nvim_get_current_tabpage() ~= tab, "expected MR summary in a new tab")
		eq(vim.bo.filetype, "markdown")
		contains(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"), "Review in a tab")
		vim.cmd.tabclose()

		items_mod.open_item_detail(42, "Review bot")
		vim.api.nvim_feedkeys("d", "x", false)
		eq(vim.api.nvim_get_current_tabpage(), tab)
		eq(#vim.api.nvim_tabpage_list_wins(tab), windows + 1)
		eq(vim.bo.filetype, "diff")
		eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), changed_lines)
		eq(vim.api.nvim_win_get_buf(hub_win), hub_buf)
		vim.api.nvim_feedkeys("q", "x", false)
		items_mod.open_item_detail(42, "Review bot")
		vim.api.nvim_feedkeys("gD", "x", false)
		ok(vim.api.nvim_get_current_tabpage() ~= tab, "expected the attached diff in a new tab")
		eq(vim.bo.filetype, "diff")
		eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), changed_lines)
		vim.cmd.tabclose()
	end)
	if tab and vim.api.nvim_tabpage_is_valid(tab) then
		vim.api.nvim_set_current_tabpage(tab)
		vim.cmd.tabclose()
	end
	vim.fn.executable = original_exec
	cli.run, cli.list_workspaces = original_run, original_workspaces
	cli.list_bots, mrs.fetch_mrs_parallel = original_bots, original_mrs
	cache.invalidate("mr_diff:" .. url)
	cache.invalidate("mr_view:" .. url)
	if not success then
		error(err)
	end
end)

test("Hub replies reach the exact terminal agent and retain a rejected draft", function()
	local original_run, original_agents = cli.run, cli.list_agents
	local original_workspaces, original_bots = cli.list_workspaces, cli.list_bots
	local wt = { worktreeId = "reply-routing", path = make_tmp_dir("reply-routing") }
	local pane = "terminal-tab:terminal-leaf"
	local sends = {}
	local available = true
	local effects_applied = false
	local tab
	local input
	cli.list_workspaces = function(cb)
		cb({ wt })
	end
	cli.list_bots = function(cb)
		cb({})
	end
	cli.list_agents = function(cb)
		cb({ { orcaSessionId = "terminal-reply", kind = "terminal", agent = "claude", worktreeId = wt.worktreeId, paneKey = pane } })
	end
	cli.run = function(args, cb)
		if args[1] == "agent" and args[2] == "send" then
			cb(nil, "Terminal agents cannot receive chat sends", {
				code = "agent_terminal_unsupported",
				data = { effectsApplied = effects_applied },
			})
		elseif args[1] == "terminal" and args[2] == "list" then
			local terminals = { { handle = "term_decoy", agentIdentity = "claude", recordedPaneKey = "wrong:pane" } }
			if available then
				table.insert(terminals, { handle = "term_exact", agentIdentity = "claude", recordedPaneKey = pane, writable = true })
			end
			cb({ terminals = terminals })
		elseif args[1] == "terminal" and args[2] == "send" then
			table.insert(sends, args)
			cb({})
		else
			cb({ entries = {}, state = "done" })
		end
	end
	local success, err = pcall(function()
		hub.open({ tab = "chat", sidebar = false, usage_bar = false, workspace_id = wt.worktreeId, session_id = "terminal-reply" })
		tab = vim.api.nvim_get_current_tabpage()
		local _, reply = hub.get_chat_windows(vim.api.nvim_get_current_win())
		input = reply
		ok(input and input.is_alive())
		vim.api.nvim_set_current_win(input.win)
		vim.api.nvim_buf_set_lines(input.buf, 0, -1, false, { "synthetic reply" })
		vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
		eq(sends[1], { "terminal", "send", "--terminal", "term_exact", "--text=synthetic reply", "--json", "--enter" })
		eq(vim.api.nvim_buf_get_lines(input.buf, 0, -1, false), { "" })
		available = false
		vim.api.nvim_buf_set_lines(input.buf, 0, -1, false, { "keep this draft" })
		vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
		eq(#sends, 1)
		eq(vim.api.nvim_buf_get_lines(input.buf, 0, -1, false), { "keep this draft" })
		available = true
		effects_applied = true
		vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
		eq(#sends, 1, "a send that may have applied must not fall back to terminal input")
		eq(vim.api.nvim_buf_get_lines(input.buf, 0, -1, false), { "keep this draft" })
	end)
	if input and input.is_alive() then
		input.close()
	end
	if tab and vim.api.nvim_tabpage_is_valid(tab) then
		vim.api.nvim_set_current_tabpage(tab)
		vim.cmd.tabclose({ bang = true })
	end
	cli.run, cli.list_agents = original_run, original_agents
	cli.list_workspaces, cli.list_bots = original_workspaces, original_bots
	if not success then
		error(err)
	end
end)

test("Hub Chat tab keeps b/e as Vim motions instead of row actions", function()
	local original_run, original_agents = cli.run, cli.list_agents
	local original_workspaces, original_bots = cli.list_workspaces, cli.list_bots
	local wt = { worktreeId = "chat-motions", path = make_tmp_dir("chat-motions") }
	local tab
	cli.list_workspaces = function(cb)
		cb({ wt })
	end
	cli.list_bots = function(cb)
		cb({})
	end
	cli.list_agents = function(cb)
		cb({ { orcaSessionId = "motion-chat", kind = "chat", agent = "claude", worktreeId = wt.worktreeId } })
	end
	cli.run = function(_, cb)
		cb({ entries = { { kind = "message", role = "assistant", text = "alpha beta gamma" } }, state = "done" })
	end
	local success, err = pcall(function()
		hub.open({ tab = "chat", sidebar = false, usage_bar = false, workspace_id = wt.worktreeId, session_id = "motion-chat" })
		tab = vim.api.nvim_get_current_tabpage()
		local win = vim.api.nvim_get_current_win()
		local buf = vim.api.nvim_win_get_buf(win)
		local row
		ok(vim.wait(1000, function()
			for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
				if l:find("alpha beta gamma", 1, true) then
					row = i
					return true
				end
			end
		end), "chat transcript rendered")
		local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
		local col = line:find("gamma", 1, true) - 1
		vim.api.nvim_win_set_cursor(win, { row, col })
		vim.api.nvim_feedkeys("b", "x", false)
		eq(vim.api.nvim_win_get_cursor(win), { row, line:find("beta", 1, true) - 1 })
		vim.api.nvim_feedkeys("e", "x", false)
		eq(vim.api.nvim_win_get_cursor(win), { row, line:find("beta", 1, true) + 2 })
		vim.api.nvim_feedkeys("bb", "x", false)
		eq(vim.api.nvim_win_get_cursor(win), { row, line:find("alpha", 1, true) - 1 })
	end)
	if tab and vim.api.nvim_tabpage_is_valid(tab) then
		vim.api.nvim_set_current_tabpage(tab)
		vim.cmd.tabclose({ bang = true })
	end
	cli.run, cli.list_agents = original_run, original_agents
	cli.list_workspaces, cli.list_bots = original_workspaces, original_bots
	if not success then
		error(err)
	end
end)

test("OrcaFiles lists the focused workspace or bot, else asks which one", function()
	local original_list, original_select, original_fetch = cli.list_workspaces, vim.ui.select, files.fetch_files
	local bot = { worktreeId = "folder:bot-1", path = make_tmp_dir("files-bot"), displayName = "Slack Watch Bot", bot = "Slack Watch Bot", lastActivityAt = 20 }
	local bot_child = { worktreeId = "bot-child", parentWorktreeId = "folder:bot-1", path = make_tmp_dir("files-bot-child"), displayName = "adhoc review", bot = "Slack Watch Bot", lastActivityAt = 15 }
	local ws = { worktreeId = "ws-1", path = make_tmp_dir("files-ws"), displayName = "MP-1 Feature", repo = "repo-a", lastActivityAt = 10 }
	local old = { worktreeId = "ws-old", path = make_tmp_dir("files-old"), displayName = "Archived", isArchived = true }
	local prompts, chooser_labels, fetched = {}, nil, nil
	cli.list_workspaces = function(cb)
		cb({ ws, bot, bot_child, old })
	end
	files.fetch_files = function(targets, cb)
		fetched = targets
		cb({ { abs = targets[1].path .. "/notes.md", path = "notes.md", badge = "MD", is_doc = true, wt = targets[1] } })
	end
	vim.ui.select = function(items, o, on_choice)
		table.insert(prompts, o.prompt)
		if #prompts == 1 then
			chooser_labels = vim.tbl_map(o.format_item, items)
			on_choice(items[1])
		end
	end
	local original_cwd = vim.uv.cwd()
	local success, err = pcall(function()
		vim.cmd.cd(make_tmp_dir("not-a-workspace"))
		files.pick_touched_files({})
		eq(prompts[1], "Orca files in workspace or bot")
		eq(#chooser_labels, 3, "archived workspaces are hidden")
		eq(chooser_labels[1], "🤖 Slack Watch Bot", "most recently active first, bots marked")
		eq(fetched, { bot, bot_child }, "a bot opens on its whole tree, nested workspaces included")
		assert(prompts[2]:find("Slack Watch Bot", 1, true), "files picker is titled with the chosen bot")

		prompts, fetched = {}, nil
		files.pick_touched_files({ wt = ws })
		eq(fetched, { ws }, "an explicit workspace skips the chooser")
		eq(#prompts, 1)

		-- The workspace or bot in focus wins over the chooser: first the Hub's selection...
		local original_hub_wt = hub.get_worktree
		hub.get_worktree = function()
			return { worktreeId = "folder:bot-1" }
		end
		prompts, fetched = {}, nil
		local ok_focus, focus_err = pcall(files.pick_touched_files, {})
		hub.get_worktree = original_hub_wt
		assert(ok_focus, focus_err)
		eq(fetched, { bot, bot_child }, "Hub selection is matched to the full workspace record")
		eq(#prompts, 1, "no chooser when the Hub has a workspace in focus")

		prompts, fetched = {}, nil
		files.pick_touched_files({ wt = bot, scope = "current" })
		eq(fetched, { bot }, "an explicit scope (<C-a>) narrows a bot to its own folder")

		-- ...then the workspace that holds the current file.
		local doc = ws.path .. "/plan.md"
		vim.fn.writefile({ "# Plan" }, doc)
		vim.cmd.edit(vim.fn.fnameescape(doc))
		prompts, fetched = {}, nil
		files.pick_touched_files({})
		eq(fetched, { ws }, "the current file's workspace is used")
		eq(#prompts, 1)
		vim.api.nvim_buf_delete(0, { force = true })
	end)
	cli.list_workspaces, vim.ui.select, files.fetch_files = original_list, original_select, original_fetch
	vim.cmd.cd(original_cwd)
	if not success then
		error(err)
	end
end)

test("CLI preserves structured Orca errors from nonzero exits", function()
	local original_system, original_bin = vim.system, cli.orca_bin
	local detail = { code = "agent_terminal_unsupported", message = "Terminal send unavailable", data = { effectsApplied = false } }
	local reply
	cli.orca_bin = function()
		return "orca"
	end
	vim.system = function(_, _, cb)
		cb({ code = 1, stdout = vim.json.encode({ ok = false, error = detail }), stderr = "" })
	end
	cli.run({ "agent", "send", "--json" }, function(result, err, structured)
		reply = { result = result, err = err, detail = structured }
	end)
	vim.system, cli.orca_bin = original_system, original_bin
	ok(vim.wait(500, function()
		return reply ~= nil
	end))
	eq(reply, { err = detail.message, detail = detail })
end)

test("the Hub points to :help orca-news once per release, never on a fresh install", function()
	local news = require("orca.news")
	local orig = { open = hub.open, notify = vim.notify, dir = news._dir, news = orca.config.notifications.news }
	local shown = {}
	hub.open = function() end
	vim.notify = function(msg)
		table.insert(shown, msg)
	end
	local function open_with(dir)
		shown, news._dir = {}, dir
		orca.open_hub()
		orca.open_hub()
		vim.wait(20)
		return #shown
	end
	local success, err = pcall(function()
		eq(open_with(make_tmp_dir("news-fresh")), 0, "fresh install stays quiet")

		local used = make_tmp_dir("news-used")
		vim.fn.writefile({ "{}" }, used .. "/mru.json")
		orca.config.notifications.news = false
		eq(open_with(used), 0, "news = false stays quiet")
		orca.config.notifications.news = true
		vim.fn.delete(repo_root .. "/doc/tags") -- generated file; a leftover would hide a missing rebuild
		eq(open_with(used), 1, "existing user sees it once")
		contains(shown[1], ":help orca-news")
		eq(vim.fn.getcompletion("orca-news", "help"), { "orca-news" }, "the help link opens without prebuilt tags")
		vim.fn.writefile({ "0.0.1" }, used .. "/news")
		eq(open_with(used), 1, "next release shows it again")
	end)
	hub.open, vim.notify, news._dir, orca.config.notifications.news = orig.open, orig.notify, orig.dir, orig.news
	ok(success, err)

	local help = table.concat(vim.fn.readfile(repo_root .. "/doc/orca.txt"), "\n")
	contains(help, "*orca-news*")
	contains(help, "\n" .. news.version .. " ~\n", "help page describes the announced release")
	local plugin = vim.json.decode(table.concat(vim.fn.readfile(repo_root .. "/orca-plugin.json"), "\n"))
	eq(plugin.version:match("^%d+%.%d+"), news.version:match("^%d+%.%d+"), "news version matches the plugin release")
end)

-- Cleanup temp directories
for _, d in ipairs(tmp_dirs) do
	vim.fn.delete(d, "rf")
end

io.write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
	vim.cmd("cq 1")
end
