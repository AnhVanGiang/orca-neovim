# Changelog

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
