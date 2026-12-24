local M = {}

--- Release described by `:help orca-news`. Bump it together with that page.
M.version = "0.5.0"

--- Point to `:help orca-news` once per release. A fresh install (no visit history
--- yet) only records the version, so new users are not told about "new" features.
function M.announce()
	local dir = M._dir or (vim.fn.stdpath("state") .. "/orca-neovim")
	local path = dir .. "/news"
	local ok, seen = pcall(vim.fn.readfile, path)
	if ok and seen[1] == M.version then
		return
	end
	local fresh = not ok and not vim.uv.fs_stat(dir .. "/mru.json")
	pcall(vim.fn.mkdir, dir, "p")
	-- If the version can't be saved, stay quiet instead of repeating the message.
	if not pcall(vim.fn.writefile, { M.version }, path) or fresh then
		return
	end
	vim.schedule(function()
		-- Local and manual installs have no help tags yet, so the link would not open.
		local help = vim.api.nvim_get_runtime_file("doc/orca.txt", false)[1]
		if help and #vim.fn.getcompletion("orca-news", "help") == 0 then
			pcall(vim.cmd.helptags, vim.fn.fnameescape(vim.fs.dirname(help)))
		end
		vim.notify("Orca " .. M.version .. " has new features. See :help orca-news", vim.log.levels.INFO, { title = "Orca" })
	end)
end

return M
