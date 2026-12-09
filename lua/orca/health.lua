local cli = require("orca.cli")

local M = {}

local function run_sync(cmd)
	local ok, res = pcall(function()
		return vim.system(cmd, { text = true, timeout = 3000 }):wait(3000)
	end)
	if ok and res and res.code == 0 then
		return vim.trim(res.stdout or "")
	end
	return nil
end

function M.check()
	local health = vim.health
	health.start("orca-neovim")

	-- 1. Neovim version (>= 0.10 required for vim.system, vim.uv, float footer)
	if vim.fn.has("nvim-0.10") == 1 then
		local v = vim.version()
		health.ok(string.format("Neovim %d.%d.%d (>= 0.10 required)", v.major, v.minor, v.patch))
	else
		health.error("Neovim >= 0.10 is required (for vim.system, vim.uv, and floating window footers)")
	end

	-- 2. Orca CLI binary
	local orca_bin = cli.orca_bin()
	if orca_bin then
		local ver = run_sync({ orca_bin, "--version" })
		health.ok("orca CLI found at " .. orca_bin .. (ver and ver ~= "" and (" (" .. ver .. ")") or ""))
	else
		health.error("orca CLI not found on PATH or in /Applications/Orca.app/Contents/Resources/bin/orca")
	end

	-- 3. RPC socket check
	local server = vim.v.servername
	if type(server) == "string" and server ~= "" then
		if server:find("orca-nvim-", 1, true) then
			health.ok("Neovim RPC server active on Orca socket: " .. server)
		else
			health.ok("Neovim RPC server active at " .. server .. " (compatible with standalone Orca externalSocket mode)")
		end
	else
		health.info("No --listen RPC socket set (fine for standalone Orca TUI; add --listen /tmp/orca-nvim.sock for Orca GUI -> external Neovim jumps)")
	end

	-- 4. Optional Neovim plugins
	local has_snacks = pcall(require, "snacks")
	if has_snacks then
		health.ok("snacks.nvim found (rich pickers and floating lazygit enabled)")
	else
		health.info("snacks.nvim not installed — falling back to vim.ui.select")
	end

	local has_diffview = pcall(require, "diffview")
	if has_diffview then
		health.ok("diffview.nvim found (MR/PR and worktree diff views enabled)")
	else
		health.warn("diffview.nvim not installed — :Orca MRs/worktree diff shortcuts require diffview.nvim")
	end

	-- 5. Optional CLI tools
	local tools = {
		{ bin = "git", req = true, desc = "required for touched files, comments, and forge detection" },
		{ bin = "gh", req = false, desc = "GitHub PR lookup in :OrcaMRs / :Orca mrs" },
		{ bin = "glab", req = false, desc = "GitLab MR lookup in :OrcaMRs / :Orca mrs" },
		{ bin = "lazygit", req = false, desc = "floating git UI from worktrees and MRs views" },
	}
	for _, t in ipairs(tools) do
		if vim.fn.executable(t.bin) == 1 then
			health.ok(t.bin .. " found on PATH (" .. t.desc .. ")")
		elseif t.req then
			health.error(t.bin .. " not found on PATH (" .. t.desc .. ")")
		else
			health.info(t.bin .. " not found on PATH (" .. t.desc .. ")")
		end
	end
end

return M
