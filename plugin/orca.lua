-- Lightweight lazy command registration so :Orca* commands work even before require("orca").setup().
if vim.g.loaded_orca_nvim == 1 then
	return
end
vim.g.loaded_orca_nvim = 1

local function ensure_setup()
	local orca = require("orca")
	if not orca._setup_done then
		orca.setup()
	end
	return orca
end

local commands = {
	{
		name = "Orca",
		opts = { nargs = "?", bang = true, desc = "Open unified Orca tabbed hub" },
		run = function(cmd_opts)
			local orca = ensure_setup()
			local sub = vim.trim(cmd_opts.args or ""):lower()
			if sub == "" then
				orca.open_hub()
			elseif sub == "tabs" then
				orca.pick_tabs()
			elseif sub == "launch" then
				orca.launch_agent()
			elseif sub == "usage" then
				orca.open_usage()
			elseif sub == "tree" then
				orca.open_hub(nil, { focus = "tree" })
			elseif sub == "sidebar" then
				orca.toggle_sidebar()
			elseif sub == "jump" then
				orca.jump_to_attention()
			elseif sub == "docs" then
				orca.open_hub("files", { files_docs_only = true })
			elseif
				sub == "items"
				or sub == "worktrees"
				or sub == "mrs"
				or sub == "chat"
				or sub == "agents"
				or sub == "bot"
				or sub == "files"
			then
				orca.open_hub(sub)
			elseif sub == "comments" then
				orca.list_comments()
			elseif sub == "message" then
				orca.message_bot({ pick = cmd_opts.bang })
			elseif sub == "open" then
				orca.open_current_file()
			elseif sub == "diff" then
				orca.diff_current_file()
			end
		end,
	},
	{
		name = "OrcaTabs",
		opts = { bang = true, desc = "Quick-switch between Main Orca Hub, open worktree tabs, and workspaces" },
		run = function(cmd_opts)
			ensure_setup().pick_tabs({ force = cmd_opts.bang })
		end,
	},
	{
		name = "OrcaUsage",
		opts = { bang = true, desc = "Show Orca agent rate limits, managed accounts & token usage" },
		run = function(cmd_opts)
			ensure_setup().open_usage({ force = cmd_opts.bang == true })
		end,
	},
	{
		name = "OrcaUsageBar",
		opts = { desc = "Toggle 1-line bottom agent rate-limits statusbar in the current tab" },
		run = function()
			ensure_setup().toggle_usage_bar()
		end,
	},
	{
		name = "OrcaWorktrees",
		opts = { bang = true, desc = "Pick an Orca workspace in this tree" },
		run = function(cmd_opts)
			ensure_setup().pick_worktrees({ include_archived = cmd_opts.bang, scope = "tree" })
		end,
	},
	{
		name = "OrcaWorktreesAll",
		opts = { bang = true, desc = "Pick any Orca workspace" },
		run = function(cmd_opts)
			ensure_setup().pick_worktrees({ include_archived = cmd_opts.bang, scope = "all" })
		end,
	},
	{
		name = "OrcaAgents",
		opts = { desc = "Pick an active Orca agent (this tree)" },
		run = function()
			ensure_setup().pick_agents({ scope = "tree" })
		end,
	},
	{
		name = "OrcaAgentsAll",
		opts = { desc = "Pick any active Orca agent" },
		run = function()
			ensure_setup().pick_agents({ scope = "all" })
		end,
	},
	{
		name = "OrcaItems",
		opts = { bang = true, desc = "Pick Orca bot items" },
		run = function(cmd_opts)
			ensure_setup().pick_items({ scope = cmd_opts.bang and "all" or "bot" })
		end,
	},
	{
		name = "OrcaItem",
		opts = { nargs = 1, desc = "Open one Orca bot item by number" },
		run = function(cmd_opts)
			local num = tonumber(cmd_opts.args)
			if num then
				ensure_setup().open_item(num)
			end
		end,
	},
	{
		name = "OrcaMessage",
		opts = { bang = true, desc = "Message current tree's bot" },
		run = function(cmd_opts)
			ensure_setup().message_bot({ pick = cmd_opts.bang })
		end,
	},
	{
		name = "OrcaRead",
		opts = { bang = true, desc = "Read current tree's bot chat" },
		run = function(cmd_opts)
			ensure_setup().read_bot({ pick = cmd_opts.bang })
		end,
	},
	{
		name = "OrcaChat",
		opts = { desc = "Toggle right-side docked workspace agent chat" },
		run = function()
			ensure_setup().toggle_chat_dock()
		end,
	},
	{
		name = "OrcaSplit",
		opts = { nargs = "?", desc = "Open chat, MR, item, or file in an Orca split", complete = function()
			return { "right", "below" }
		end },
		run = function(cmd_opts)
			ensure_setup()
			require("orca.split").command(cmd_opts)
		end,
	},
	{
		name = "OrcaPane",
		opts = { nargs = "?", desc = "Open Orca content in the current window", complete = function()
			return { "chat", "mr", "item", "file" }
		end },
		run = function(cmd_opts)
			ensure_setup()
			require("orca.split").pane_command(cmd_opts)
		end,
	},
	{
		name = "OrcaSidebar",
		opts = { desc = "Toggle left docked Orca Bots & Workspaces sidebar" },
		run = function()
			ensure_setup().toggle_sidebar()
		end,
	},
	{
		name = "OrcaLaunch",
		opts = { bang = true, desc = "Launch a new Orca agent chat (pick agent, model, effort; ! = terminal)" },
		run = function(cmd_opts)
			ensure_setup().launch_agent({ surface = cmd_opts.bang and "terminal" or "chat" })
		end,
	},
	{
		name = "OrcaMRs",
		opts = { bang = true, desc = "Pick open MRs/PRs" },
		run = function(cmd_opts)
			ensure_setup().pick_mrs({ scope = cmd_opts.bang and "all" or "tree" })
		end,
	},
	{
		name = "OrcaFiles",
		opts = { bang = true, desc = "Pick changed/touched files with diff stats" },
		run = function(cmd_opts)
			ensure_setup().pick_touched_files({ scope = cmd_opts.bang and "tree" or "current" })
		end,
	},
	{
		name = "OrcaComment",
		opts = { range = true, nargs = "*", desc = "Add a queued code-review comment" },
		run = function(cmd_opts)
			local add_opts = {}
			if cmd_opts.range > 0 then
				add_opts.start_line = cmd_opts.line1
				add_opts.end_line = cmd_opts.line2
			end
			if type(cmd_opts.args) == "string" and vim.trim(cmd_opts.args) ~= "" then
				add_opts.text = cmd_opts.args
			end
			ensure_setup().add_comment(add_opts)
		end,
	},
	{
		name = "OrcaComments",
		opts = { desc = "List/edit/delete queued review comments" },
		run = function()
			ensure_setup().list_comments()
		end,
	},
	{
		name = "OrcaCommentsSend",
		opts = { nargs = "?", desc = "Send queued review comments" },
		run = function(cmd_opts)
			local target = vim.trim(cmd_opts.args or ""):lower()
			ensure_setup().send_comments({ target = target ~= "" and target or nil })
		end,
	},
	{
		name = "OrcaCommentsClear",
		opts = { desc = "Clear queued review comments" },
		run = function()
			ensure_setup().clear_comments()
		end,
	},
	{
		name = "OrcaRef",
		opts = { desc = "Drop file:line reference into live Orca terminal" },
		run = function()
			ensure_setup().drop_reference({ visual = false })
		end,
	},
	{
		name = "OrcaPaste",
		opts = { bang = true, desc = "Paste context into Orca terminal" },
		run = function(cmd_opts)
			ensure_setup().paste_to_terminal({ visual = false, submit = cmd_opts.bang })
		end,
	},
	{
		name = "OrcaOpenFile",
		opts = { desc = "Open current file in Orca GUI" },
		run = function()
			ensure_setup().open_current_file()
		end,
	},
	{
		name = "OrcaDiffFile",
		opts = { desc = "Open current file diff in Orca GUI" },
		run = function()
			ensure_setup().diff_current_file()
		end,
	},
	{
		name = "OrcaOpenChanged",
		opts = { desc = "Open changed files in Orca diff view" },
		run = function()
			ensure_setup().open_changed_files()
		end,
	},
	{
		name = "OrcaPreload",
		opts = { bang = true, desc = "Warm Orca caches in background" },
		run = function(cmd_opts)
			ensure_setup().preload({ force = cmd_opts.bang == true })
		end,
	},
	{
		name = "OrcaJump",
		opts = { desc = "Jump to latest needs-you agent or bot item in :Orca" },
		run = function()
			ensure_setup().jump_to_attention()
		end,
	},
	{
		name = "OrcaCacheClear",
		opts = { desc = "Clear Orca in-memory cache" },
		run = function()
			ensure_setup().cache.clear()
		end,
	},
	{
		name = "OrcaNotifyTest",
		opts = { nargs = "?", desc = "Preview an Orca in-editor agent notification toast" },
		run = function(cmd_opts)
			ensure_setup()
			local kind = vim.trim(cmd_opts.args or ""):lower()
			require("orca.notify").test(kind ~= "" and kind or "needs_you")
		end,
	},
}

for _, def in ipairs(commands) do
	if vim.fn.exists(":" .. def.name) ~= 2 then
		vim.api.nvim_create_user_command(def.name, def.run, def.opts)
	end
end
