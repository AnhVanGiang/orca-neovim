local cli = require("orca.cli")
local chat = require("orca.chat")
local cache = require("orca.cache")

local M = {
	last_needs_you_count = 0,
	bot_needs_counts = {},
}

function M.reset_counts()
	M.bot_needs_counts = {}
	M.last_needs_you_count = 0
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
	in_progress = { text = "● working  ", hl = "DiagnosticInfo" },
	["in-progress"] = { text = "● working  ", hl = "DiagnosticInfo" },
	waiting = { text = "◷ waiting  ", hl = "DiagnosticWarn" },
	planned = { text = "○ planned  ", hl = "Comment" },
	done = { text = "✓ done     ", hl = "DiagnosticOk" },
	canceled = { text = "× canceled ", hl = "Comment" },
}

local function is_needs_you(status)
	return status == "needs-you" or status == "needs_you"
end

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

local function format_item_detail(item, events)
	local lines = format_item_preview(item)
	local ask = normalize_ask(item.question, events)

	-- Show active question/decisions first so the user immediately sees what needs a decision
	if ask then
		table.insert(lines, "")
		table.insert(lines, "## Needs Your Decision (press `a` to answer)")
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
	return lines, ask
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
		chat.send_to_session(chat_id, bot_name, body_text, function(ok, req_id)
			if ok then
				cache.invalidate("items:")
				if opts.on_sent then
					opts.on_sent(item)
				end
				-- Re-sync items once the bot finishes processing the reply so `needs-you` clears automatically
				if req_id then
					chat.wait_request(req_id, function()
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

function M.open_item_detail(item_number, bot_name, opts)
	opts = opts or {}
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
		local events = res and res.events or {}
		local lines, ask = format_item_detail(item, events)

		local buf, _, close = cli.open_float({
			lines = lines,
			title = string.format("%s · Item #%d [%s]", item._botName or "Bot", item.number, item.status or ""),
			footer = "a: answer · r: open chat · O: Orca GUI · q: close",
			ft = "markdown",
		})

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
					if is_needs_you(it.status) then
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
					local ra = STATUS_RANK[a.status] or 99
					local rb = STATUS_RANK[b.status] or 99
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
		if is_needs_you(it.status) then
			needs_count = needs_count + 1
		end
		if not only_needs_you or is_needs_you(it.status) then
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
		snacks.picker.pick({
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
					M.open_item_detail(entry.item.number, entry.bot_name)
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
					})
				end,
				refresh_items = function(picker)
					picker:close()
					M.pick_items({
						scope = opts.scope,
						only_needs_you = only_needs_you,
						force = true,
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
		})
		return
	end

	vim.ui.select(items, {
		prompt = title,
		format_item = function(entry)
			return string.format("%s #%d [%s] %s", entry.badge.text, entry.item.number or 0, entry.bot_name, entry.item.title or "")
		end,
	}, function(choice)
		if choice and choice.item then
			M.open_item_detail(choice.item.number, choice.bot_name)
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
		})
		return
	end

	local requested_scope = opts.scope or "bot"
	local only_needs_you = opts.only_needs_you == true
	local force = opts.force == true

	cli.resolve_current_bot(vim.uv.cwd() or "", function(info)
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
				})
			end, { force = force })
		end, { force = force })
	end, { force = force })
end

M.fetch_items_for_bots = fetch_items_for_bots
M.show_items_picker = show_items_picker

return M
