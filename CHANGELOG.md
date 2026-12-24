# Changelog

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [Unreleased]

## [0.5.0] - 2026-12-24

### Added

- **What's new:** `:help orca-news` lists the main changes in each release. The Hub points to it once after an update; turn that off with `notifications.news = false`.

- Review comments (`<prefix>s`, `:OrcaCommentsSend`) go to the agent in the commented file's own workspace by default, one batch per workspace. A workspace with several agents asks which; one with none falls back to its bot chat, then any chat. `:OrcaCommentsSend menu` shows the old target menu.

- `:OrcaFiles` (`<prefix>c`) lists the workspace or bot in focus: a docked chat's, the Hub's selection, then the current file's. With nothing in focus, or with `:OrcaFiles pick`, it first asks which one (frequent and recently active first). A bot opens on its whole tree, nested workspaces included; `<C-a>` narrows it to the bot's own folder. `<C-l>` in the files picker switches to another.

- `H` in any agent chat (Hub Chat tab, docked Workspace Chat, float reader) hands the conversation off to a newly launched agent. You pick the agent, model and effort; the new agent gets the recent transcript plus a path to the full saved record under `stdpath("state")/orca/handoffs`, and the chat switches to it.

- WORKSPACES and SLEEPING list root workspaces directly. Both sidebars follow Orca’s parent links across repositories.

- Splitting a transcript or reply box keeps each chat and its composer together. Other views take the full pane and returning to Chat restores its draft.

- WORKSPACES starts collapsed each time you open the Hub or a sidebar. Background refreshes preserve manual toggles. Enter opens a bot chat without toggling its children. Press `W` to toggle it or set `hub.collapse_workspaces = false` to start expanded.

- Responsive Hub, chat and reply headers mark the focused pane and shorten hints in narrow splits. Open documents and references inline with Enter, right with Ctrl-v, below with Ctrl-s, in a tab with Ctrl-t or in a floating preview with p. Ctrl-s still sends inside a reply box.

- **Orca panes:** Native Neovim splits open an independent copy of the current Orca view with no picker. Each chat pane has its own session selection and reply draft. Use `:OrcaPane` to open other Orca content in the focused window, or `:OrcaSplit` to pick content and create a split in one step.
- **Messenger-style Seen / Unseen tracking (`lua/orca/seen.lua`):** Workspaces and bots with unread/new agent replies display in **bold** (`●` + `new`) until you open & read their chat in Neovim (`:Orca` Tab `3 💬 Chat` or docked Workspace Chat), at which point Neovim automatically marks them **seen** (persisted to `stdpath("state")/orca-neovim/seen.json`) even without clicking them in Orca GUI. Live `working → done` transitions automatically mark unfocused workspaces **unseen** again, and pressing **`u`** in either sidebar manually toggles Seen / Unseen ("Mark as unread").
- **`@` Mention Picker for Files, Skills & Bot Items in Chat Reply Boxes (`lua/orca/mentions.lua`):** Typing `@` at the start of a line or after whitespace in Insert mode (or pressing `@` in Normal mode / `<C-f>` in Insert mode) inside any Orca chat reply box or composer opens a fuzzy picker of worktree files (`@path/to/file`), installed skills (`⚡ @skill` from project `.claude/.agents/.codex/skills`, user skill dirs, and Orca skills — `<C-l>` inserts `/skill`), and cached bot items (`📋 [Title](item:N)`). Typing `@` mid-word (e.g. emails) inserts a literal `@` without interrupting, and pressing `<Esc>` cancels cleanly back into Insert mode.
- **Colorscheme-adaptive Markdown & syntax highlighting in all Chat views:** Added `chat.apply_chat_highlights` (auto-refreshed on `ColorScheme`) across `:Orca` Tab `3 💬 Chat`, docked Workspace Chat, and the float reader. Distinctly highlights speaker headers (`👤 You` vs. agent vs. `⏳`/`❓` prompts), fenced code blocks (with subtle surface tint & `diff` `+/-`/`@@` coloring), inline `` `code` ``, concealed `[label](uri)` links, bare URLs, `file:line` refs, `**bold**`, `*italic*`, headings, bullets, blockquotes, and rules using your active Neovim colorscheme.
- **Cached MR details/diffs & `D` native Neovim `DiffviewOpen` for item MR attachments:** Cached `glab`/`gh` MR metadata (`mr_view`) and unified diffs (`mr_diff`) in `orca.cache` (120s TTL + SWR, `r` to force-refresh, duplicate split reuse). Added `D` across the MR viewer tab, diff split, item detail float, and `:Orca` Tab `1 📋 Items` to open native Neovim `DiffviewOpen` (reusing a matching checked-out worktree directly or non-destructively fetching the MR ref into the local repo).
- **Dedicated bottom Agent Rate-Limits & Usage statusbar (`orca://usage-bar`, `:OrcaUsage`, `:OrcaUsageBar`, `<leader>ou`):** Added `lua/orca/usage.lua` to parse live provider rate limits (`5h`/`7d` used %, reset times, plan type, and multi-account limits) from `orca account list --json`. Docks a color-coded 1-line full-width statusbar across the bottom of `:Orca` Hub and worktree tabs (`📊 ✨ Claude 5h 6% · 7d 31% │ ⚡ Codex 5h 5% · 7d 42% │ 🪐 Agy 7d 100%`), opens a detailed progress-bar breakdown on `U` / `<CR>` / `<leader>ou`, and exposes `require("orca").usage_statusline()` for custom statuslines.
- **Optimistic bot-item status & quick `gs` status setter:** Replying to a `! NEEDS YOU` bot item immediately flips it locally to `◷ replied` (sending your reply cleanly with no appended footer line). Added **`gs`** on `:Orca` Tab `1 📋 Items` and inside Item detail to quickly set an item's status (`done`, `in-progress`, `waiting`, `planned`) with immediate optimistic badge feedback (`✓ done`, etc.), keeping `s` free for `flash.nvim` across all chat and hub buffers.
- **Agent Usage & Accounts panel in `:Orca` Tab `4 🤖 Agents`:** Added live per-agent token/message/session aggregation (`agent.usage.snapshot` pushed from `src/worker.ts` via `agent.listSessions` with `history:read` capability) alongside active managed accounts from `orca account list`.
- **⭐ Frequent & Pinned Workspaces with Harpoon-style Jumps (`<leader>o1`..`<leader>o5`):** Added `lua/orca/mru.lua` to persist workspace visit frecency and local favorite pins (`P` in `:Orca` tree / `orca://sidebar`, or `<C-p>` in `:OrcaTabs`) to `stdpath("state")/orca-neovim/mru.json`. Displays a compact `⭐ FREQUENT` section with `[1]`..`[5]` slots at the top of the left sidebar and `:OrcaTabs`, with instant 1-chord jumps (`<leader>o1`..`<leader>o5`, plus `1`..`5` inside per-tab `orca://sidebar`).
- **Clickable `file://` URIs & `path:line` links in Chat (`<CR>` / `gf` / `gF`):** Concealed Markdown `[file](file://...#L10-L20)` links as clean underlined filenames in both docked Workspace Chat and `:Orca` Tab `3 💬 Chat`. Pressing `<CR>` or `gf` opens the file at the exact line (right next to docked Chat or via `orca.open_path`, `gF` for a new tab), opens MR URLs in the new-tab MR viewer, and opens other web URLs in the browser.
- **Bot item MR, Markdown & worker report viewer:** Surfaced attached MRs (`🔀 !N`), Markdown docs (`📝`), and worker reports (`📋`) directly as inline pills on `:Orca` Tab `1 📋 Items` and inside item details. Press `o` (from Items or detail) or `<CR>` on any attachment line to open MRs (live `glab`/`gh` summary + `d` unified diff split + `b` browser), Markdown files, or worker reports cleanly in a new Neovim tab.
- **Visual quote-reply (`v`/`V` + `<CR>` or `r`) & scroll-bottom clamping:** Visually selecting any lines in docked Workspace Chat or `:Orca` Tab `3 Chat` and pressing `<CR>` (or `r`) automatically quotes them (`> ...`) into the inline reply box ready to type. Added wrap-aware `cli.clamp_scroll_bottom` so `zz`/`zt`/`<C-e>` never overscrolls past the bottom of chat transcripts into empty space.
- **Lively icons across chat, hub & sidebars:** Replaced plain `Bot / Agent` headers with per-agent icons (`🪐 Antigravity`, `✨ Claude`, `⚡ Codex`, `✦ Gemini`, `🤖` fallback, `👤 You`, `🔧 Tools`, `❓`/`💬` prompts) and added crisp icons across `🐋 Orca` headers, the 6 hub tabs (`📋`, `🔀`, `💬`, `🤖`, `🧠`, `📄`), sidebar sections (`📌`, `🤖`, `🌿`, `💤`), and `:OrcaTabs`.
- **2-pane `:Orca` hub & persistent 3-pane worktree tabs:** Added Orca-GUI-modeled left Bots & Workspaces sidebar (`lua/orca/tree.lua`, `lua/orca/sidebar.lua`) with hierarchical status rollup, active vs. collapsed `SLEEPING` workspaces, `S`/`<C-b>`/`<leader>oS`/`:OrcaSidebar` toggle, and `W` workspaces-section fold memory.
- **In-place Chat & 50:50 worktree code tabs:** Pressing `<CR>` on a worktree/bot in `:Orca`'s left tree opens Tab `3 Chat` with a persistent 4-line inline bottom reply box (no floating composer, `blink.cmp`/`nvim-cmp` popups disabled). Pressing `e` opens a full 3-pane worktree tab (`[Orca Sidebar | 50% Dir Tree | 50% Live Chat + Inline Reply]`), reusing existing tabs without disturbing hidden panes or custom widths.
- **Unified Quick Switcher (`<leader>ot` / `:OrcaTabs`):** Single fuzzy picker pinning `◆ Main Orca Hub` at `#1`, currently open worktree/diff tabs next, and remaining Orca workspaces below sorted by urgency (with `<C-x>` tab close).
- **Interactive Agent Chat Launcher (`<leader>oL` / `:OrcaLaunch` / `N` in Chat):** Pick installed agent, model, reasoning effort (`efforts` + `chatEfforts`), and optional initial prompt, launch directly in the current worktree, attach the chat pane, and display the agent/model/effort badge in the chat winbar.
- **Live chat working animation & prompt visibility:** Added 120ms zero-flicker Braille spinner extmark (`virt_lines`) + animated winbar showing active tool and elapsed time while working; rendered Orca `kind = "question"` interactive prompts with `O` jump-to-Orca hints and queued-reply warnings.
- **Sub-5ms live status snapshot push:** Upgraded `src/worker.ts` to push diffed `workspace.status.snapshot` updates from in-process `workspace.list({ includeStatus: true })` over Unix msgpack-RPC sockets (`< 5ms`, zero CLI spawn overhead), plus live `agent.status.changed` and `workspace.*` events.
- **Docs & Files tab, toasts & quick jump:** Added Tab `6 Files` (`lua/orca/files.lua`) with bot-folder doc scanner and Orca artifacts, in-editor `vim.notify` toasts (`lua/orca/notify.lua`), `:OrcaJump` (`<leader>oj`), and copy-pasteable agent install instructions in `README.md`.

### Fixed

- Messages Orca cuts at 1,200 characters (agents in terminal tabs) end with a dimmed "cut by Orca" hint pointing to `O`, instead of a bare `… (truncated)`.

- In the Hub Chat tab, `b`, `e`, `f`, `t` and `n` work as Vim motions again instead of doing nothing as row actions.

- Completed workspaces stay under WORKSPACES even with no live terminals. Polling now uses the same workspace states as live updates.

- **Replies to terminal agents:** The chat composer can route a reply to the exact terminal when Orca rejects a chat-ID send. Failed replies stay in the draft.

- **Forced docked middle-pane `snacks.explorer` layout & exact height above usage bar:** Passed explicit `layout = { preset = "sidebar", preview = false, layout = { position = "left", width = half_width } }` to `snacks.explorer` so global `snacks.picker.layout.preset = "telescope"` overrides cannot turn the worktree directory tree into a float, and opened `orca://usage-bar` before `rebalance_worktree_panes()` so `snacks_picker_list` fits cleanly above the bottom bar without overlap.
- **Reliable `<CR>` & new `o` Chat References Picker for files, reports, MRs & items:** Fixed `chat.open_link` opening files cleanly in a new tab (`tabedit`) instead of routing through `open_worktree_tab` (where `snacks.explorer` could swallow the file open). Added multi-root resolution across the selected worktree, bot home folder (`family_root`), sibling worktrees, bare filenames (`REPORT.md`, `run.lua`), `:L10-L20` line ranges, and Orca `[Title](item:N)` / `item:N` / `Item #N` / `chat:ID` URIs, plus an **`o`** picker in `:Orca` Tab `3 💬 Chat`, docked Workspace Chat, and the float reader to jump to any file/report/MR mentioned anywhere in the conversation.
- **Fixed `:Orca` Tab `4 🤖 Agents` stuck on `Loading active Orca agents...`:** Fixed an argument-order bug in `cache.fetch("accounts", ...)` that threw before `cli.list_agents` could run, and ensured `reset_tab_caches()` clears all `*_loading` flags when switching sidebar context mid-flight.
- **Exact wrap/conceal-aware bottom scroll clamping:** Switched `cli.clamp_scroll_bottom` to Neovim's `nvim_win_text_height` with a strict non-overshoot guard so scrolling up and back down past tall wrapped paragraphs never pushes the bottom line / working spinner off-screen.
- **Bot item details & multi-line safety:** Fixed `E5555` crash on multi-line item descriptions/questions (`cli.sanitize_lines`) and added support for Orca's `item.question.decisions[].replies` schema.
- **Explorer hijack & CI reliability:** Named hub/tree/sidebar/chat buffers with `orca://` URIs to prevent directory explorer hijacks, and streamlined GitHub Actions CI (`lua-tests` on `ubuntu-latest`).

### Changed

- **Split or tab opening:** Use `<CR>` to open files, reports, and MR summaries beside the source, or `gF` for a new tab. For a unified diff, use `d` for a split or `gD` for a new tab. `D` opens Diffview, and `<C-t>` opens picker selections in a new tab.
- **Steady Orca refresh:** Chats and Hub status in the current Neovim tab keep refreshing when Neovim loses focus.
- **Readable tree names:** A name too long for the tree drops its branch type and ticket key (`feat/ABC-101/search-api-cache-warmup-job` shows as `search-api-cache-warmup-job`) and is then cut at the end, not the middle. The Hub tree is 15% of the screen wide (32-48 columns) unless `hub.sidebar_width` is set to a number.
- **Shorter tool lines:** Repeated tool calls in a chat show once with a count (`Bash ×3`).
- **Lighter polling:** Each refresh starts an `orca` process (about 0.2 s of CPU), so chats now re-read every 0.45 s only while the agent works, and every 5 s when idle; Orca's push events still refresh them on any status change. The Hub's background sync default (`hub.poll_interval_ms`) goes from 3 s to 10 s for the same reason.
- **Auto-extracted Markdown files & MR URLs from bot worker reports (`extract_attachments`):** Bot items whose dispatch `report.body`, `description`, or `question.context` reference existing local files (e.g. `Wrote /path/to/runbook.md:`) or MR/PR URLs now surface those actual `.md` files (`📝`) and MRs (`🔀`) directly as first-class attachments ahead of the 1-paragraph worker summary, and `<CR>`/`gf`/`o` inside worker report tabs and item details open referenced files directly in a new tab.
- **Auto-collapsed quiet child worktree subtrees (matching Orca GUI):** Parent worktrees whose children are all sleeping/inactive now start collapsed (`▸`) by default in both sidebars, auto-expanding only when a child is `needs_you`, `working`, `unread`, `active`, or current (still manually expandable anytime with `<Space>` / `l`).
- **Normal-mode `1`..`6` / `<Tab>` / `<S-Tab>` / `<C-b>` hub switching from inline chat reply box & persistent bottom usage bar:** Pressing `1`..`6` (or `<Tab>`/`<S-Tab>`/`<C-b>`) in Normal mode inside `:Orca`'s inline reply box now jumps directly to Items / MRs / Chat / Agents / Bot / Files without needing `<C-k>` first, and fixed `close_chat_input()` accidentally closing the bottom `orca://usage-bar` when leaving Tab `3 💬 Chat`.
- **High-contrast agent/workspace status emphasis across sidebars, Tab `4 🤖 Agents` & `:OrcaTabs`:** Workspaces/agents waiting for your reply now highlight their name in **bold red** (`OrcaTreeNeedsYouName`) with an explicit `!reply` / `! REPLY` badge; unread finished replies highlight in **bold amber** (`new`); running agents show `⟳` + `run` in cyan; finished agents show `✓` in green; idle rows dim to `Comment`.
- **Expanded & retained Chat history (`--limit 100` + up to 500 retained entries):** Raised `orca agent read` default limit from `12`/`16` to `100` (Orca CLI's maximum — zero latency increase) across `:Orca` Tab `3 💬 Chat`, docked Workspace Chat, and the float reader, and added per-session sliding-window history stitching (`chat.merge_session_history`) so older messages stay visible in Neovim even after a long conversation scrolls past 100 entries.
- **`<C-s>`-only submit across all agent/chat reply boxes:** Changed `<CR>` in inline reply boxes (docked Workspace Chat & `:Orca` Tab `3 💬 Chat`) to insert a newline instead of sending; `<C-s>` is now the unified send key across every chat and composer box.
- **Explicit `<CR>` loading in `:Orca` sidebar:** Removed `CursorMoved` auto-preview in the left tree so scrolling with `j`/`k` or `]n`/`[n` is instant, never spawns wasted CLI fetches, and only loads a worktree's chat/items when you press `<CR>`.
- **Immediate queued-message display & always-visible working spinner:** Replies sent while an agent is busy now render immediately at the bottom of the transcript under `## ⏳ You (queued)` and auto-reconcile once delivered. Anchored the working spinner as inline `virt_text` on the trailing blank row (and kept it running during post-send grace polls & while queued messages are pending) so the animation never disappears prematurely or clips below the viewport.
- **Faster non-blocking refreshes:** Reduced active chat polling to `450ms` and `:Orca` background status sync to `3000ms` (fully async `vim.system` with `in_flight` guards and signature diffing), and wired `chat.wait_request` on bot item replies so `! NEEDS YOU` clears automatically once the bot finishes processing.

## [0.4.0] - 2026-12-09

### Added

- Added lazy command bootstrap in `plugin/orca.lua` and switched default keymap prefix to `<leader>o` (collision-free with LazyVim) with non-overwriting `maparg` checks (`keymaps.force = false`).
- Added `:checkhealth orca` (`lua/orca/health.lua`), `require("orca").statusline()` for `lualine.nvim`, `doc/orca.txt` vimdoc, and GitHub Actions CI (`.github/workflows/ci.yml`).

### Fixed

- **Chat reader float lifecycle:** Fixed `lua/orca/chat.lua` reopening and stealing focus when closed while `agent read` or `agent wait` is in flight; active `agent wait` processes are now cancelled on close.
- **Exact Neovim terminal matching:** Removed broad `\b(nvim|neovim)\b` substring matching so `open` and `restart` never target or close unrelated agent terminals (e.g. `"orca-neovim review"`). Synced Lua launcher (`o` / `<C-o>`) to launch with matching `--listen` sockets.
- **GitHub PR detection:** Fixed `lua/orca/mrs.lua` forge detection to inspect `git remote get-url origin` instead of relying on `wt.projectId`, restoring GitHub PR lookup on current Orca.
- **Hub, Comments & Files fixes:** Upgraded `:Orca` hub with colorscheme-aware pill/keycap highlights, `filetype = "orca"`, `barbecue.nvim` winbar guard, display-width column padding, visible CLI errors + timeouts, moved GUI focus from `g` to `O` (fixing `g?` and `gg`), preserved old-side `diffview://` comment snippets/revisions, cleared only the sent batch IDs on delivery, and fixed subdirectory git root & NUL-delimited `git status -z` parsing in `lua/orca/files.lua`.

### Changed

- **Worker ergonomics:** Made `autoOpen` and status bar respect `singlePerTree`, added modified-buffer check before restarting Neovim, restricted panel "Restart current" to the active workspace, remembered child workspace origin for `Cmd+Opt+T` return, made `focusNextTree` cycle deterministically across 3+ trees, and prioritized `PATH` + `$XDG_RUNTIME_DIR` for Linux support.

### Security

- **Safe RPC path quoting:** Replaced Lua string quoting with Vimscript single-quote escaping (`vimSingleQuote`) in `src/worker.ts`, preventing path-quoting failures and Vimscript evaluation on directories containing `'`. Verified RPC return output (`=== 'ok'`) and logged failures instead of ignoring them.
- **Safe terminal paste:** Sanitized control bytes, wrapped multi-line non-submit pastes in bracketed paste sequences (`\x1b[200~...\x1b[201~`), prevented `--` flag ambiguity via `--text=`, and stopped auto-selecting plain shells without `agentIdentity`.

## [0.3.0] - 2026-12-09

### Added

- Added extmark-anchored batched code-review annotations (`lua/orca/comments.lua`) with `DiffviewOpen` support.
- Added single-line configurable keymap `prefix` and headless Neovim Lua test suite (`tests/run.lua`).
- Added Orca right-sidebar cross-tree Neovim switcher panel (`src/panel.tsx`, `Cmd+Opt+Shift+V`) and `focusNextTree`.
- Added README interface screenshots and published public repository.

## [0.2.0] - 2026-12-09

### Added

- Single socket-backed Neovim per Orca program tree (`--listen`), RPC worktree switching (`Cmd+Opt+V`), `:Orca` sticky-winbar hub with 6 views (Items, Worktrees, MRs, Chat, Agents, Bot), touched files picker, and terminal ref/paste helpers.
