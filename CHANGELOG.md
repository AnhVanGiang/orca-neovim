# Changelog

## Unreleased
### Added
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

### Improved & Fixed
- **Exact wrap/conceal-aware bottom scroll clamping:** Switched `cli.clamp_scroll_bottom` to Neovim's `nvim_win_text_height` with a strict non-overshoot guard so scrolling up and back down past tall wrapped paragraphs never pushes the bottom line / working spinner off-screen.
- **Explicit `<CR>` loading in `:Orca` sidebar:** Removed `CursorMoved` auto-preview in the left tree so scrolling with `j`/`k` or `]n`/`[n` is instant, never spawns wasted CLI fetches, and only loads a worktree's chat/items when you press `<CR>`.
- **Immediate queued-message display & always-visible working spinner:** Replies sent while an agent is busy now render immediately at the bottom of the transcript under `## ⏳ You (queued)` and auto-reconcile once delivered. Anchored the working spinner as inline `virt_text` on the trailing blank row (and kept it running during post-send grace polls & while queued messages are pending) so the animation never disappears prematurely or clips below the viewport.
- **Faster non-blocking refreshes:** Reduced active chat polling to `450ms` and `:Orca` background status sync to `3000ms` (fully async `vim.system` with `in_flight` guards and signature diffing), and wired `chat.wait_request` on bot item replies so `! NEEDS YOU` clears automatically once the bot finishes processing.
- **Bot item details & multi-line safety:** Fixed `E5555` crash on multi-line item descriptions/questions (`cli.sanitize_lines`) and added support for Orca's `item.question.decisions[].replies` schema.
- **Explorer hijack & CI reliability:** Named hub/tree/sidebar/chat buffers with `orca://` URIs to prevent directory explorer hijacks, and streamlined GitHub Actions CI (`lua-tests` on `ubuntu-latest`).

## 0.4.0 — 2026-12-09
### Security & Reliability Fixes
- **Safe RPC path quoting:** Replaced Lua string quoting with Vimscript single-quote escaping (`vimSingleQuote`) in `src/worker.ts`, preventing path-quoting failures and Vimscript evaluation on directories containing `'`. Verified RPC return output (`=== 'ok'`) and logged failures instead of ignoring them.
- **Chat reader float lifecycle:** Fixed `lua/orca/chat.lua` reopening and stealing focus when closed while `agent read` or `agent wait` is in flight; active `agent wait` processes are now cancelled on close.
- **Exact Neovim terminal matching:** Removed broad `\b(nvim|neovim)\b` substring matching so `open` and `restart` never target or close unrelated agent terminals (e.g. `"orca-neovim review"`). Synced Lua launcher (`o` / `<C-o>`) to launch with matching `--listen` sockets.
- **Safe terminal paste:** Sanitized control bytes, wrapped multi-line non-submit pastes in bracketed paste sequences (`\x1b[200~...\x1b[201~`), prevented `--` flag ambiguity via `--text=`, and stopped auto-selecting plain shells without `agentIdentity`.
- **GitHub PR detection:** Fixed `lua/orca/mrs.lua` forge detection to inspect `git remote get-url origin` instead of relying on `wt.projectId`, restoring GitHub PR lookup on current Orca.
- **Worker ergonomics:** Made `autoOpen` and status bar respect `singlePerTree`, added modified-buffer check before restarting Neovim, restricted panel "Restart current" to the active workspace, remembered child workspace origin for `Cmd+Opt+T` return, made `focusNextTree` cycle deterministically across 3+ trees, and prioritized `PATH` + `$XDG_RUNTIME_DIR` for Linux support.
- **Hub, Comments & Files fixes:** Upgraded `:Orca` hub with colorscheme-aware pill/keycap highlights, `filetype = "orca"`, `barbecue.nvim` winbar guard, display-width column padding, visible CLI errors + timeouts, moved GUI focus from `g` to `O` (fixing `g?` and `gg`), preserved old-side `diffview://` comment snippets/revisions, cleared only the sent batch IDs on delivery, and fixed subdirectory git root & NUL-delimited `git status -z` parsing in `lua/orca/files.lua`.

### Packaging & Polish
- Added lazy command bootstrap in `plugin/orca.lua` and switched default keymap prefix to `<leader>o` (collision-free with LazyVim) with non-overwriting `maparg` checks (`keymaps.force = false`).
- Added `:checkhealth orca` (`lua/orca/health.lua`), `require("orca").statusline()` for `lualine.nvim`, `doc/orca.txt` vimdoc, and GitHub Actions CI (`.github/workflows/ci.yml`).

## 0.3.0 — 2026-12-09
- Added extmark-anchored batched code-review annotations (`lua/orca/comments.lua`) with `DiffviewOpen` support.
- Added single-line configurable keymap `prefix` and headless Neovim Lua test suite (`tests/run.lua`).
- Added Orca right-sidebar cross-tree Neovim switcher panel (`src/panel.tsx`, `Cmd+Opt+Shift+V`) and `focusNextTree`.
- Added README interface screenshots and published public repository.

## 0.2.0 — 2026-12-09
- Single socket-backed Neovim per Orca program tree (`--listen`), RPC worktree switching (`Cmd+Opt+V`), `:Orca` sticky-winbar hub with 6 views (Items, Worktrees, MRs, Chat, Agents, Bot), touched files picker, and terminal ref/paste helpers.
