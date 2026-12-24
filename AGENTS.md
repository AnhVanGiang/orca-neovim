# AGENTS.md

Guide for contributors and coding agents working on `orca-neovim`.

## Repository Layout

Single-repo dual plugin:

- **Orca desktop plugin** (`orca-plugin.json`, `src/`):
  - `src/protocol.ts` — typed panel ↔ worker RPC & push event contract (`PluginRequests`, `PluginPanelEvents`).
  - `src/nvim-rpc.ts` — zero-dependency Node `net` + msgpack-RPC client for direct Neovim socket calls (`nvim_exec_lua`, `nvim_input`, `rpcPing`, distinct `ok`/`refused`/`timeout`/`failed` states).
  - `src/worker.ts` — `trusted-worker` managing socket-backed Neovim per program tree (`--listen`), direct msgpack-RPC tab switching (`open_path`), unsaved-buffer restart guard, cross-tree cycling, and status bar updates.
  - `src/panel.tsx` — Orca right-sidebar `components` panel (`switcher`).
  - `src/panel.check.ts` — deterministic scenarios for `orca plugin check`.
  - `src/nvim-rpc.test.ts`, `src/worker.test.ts`, `src/panel.test.tsx` — `orca/testing` suite (includes live headless Neovim msgpack-RPC tests).
- **Neovim plugin** (`plugin/`, `lua/orca/`, `doc/`):
  - `plugin/orca.lua` — lazy user command bootstrap.
  - `lua/orca/init.lua` — `setup()`, config defaults, non-overwriting keymaps, worktree/agent pickers, `open_path()` RPC entrypoint, `statusline()`.
  - `lua/orca/cli.lua` — async `orca` CLI runner (with timeouts), workspace tree lineage helpers, shared terminal/socket helpers.
  - `lua/orca/cache.lua` — shared in-memory TTL + stale-while-revalidate + in-flight deduplication cache.
  - `lua/orca/tree.lua` — Orca GUI-style sidebar tree builder, hierarchical status rollup, and real-time push event reducer.
  - `lua/orca/hub.lua` — 2-pane Orca-GUI-modeled `:Orca` hub (left `orca://tree` sidebar + right `orca://hub` 6-view detail pane, `<C-b>` toggle, live push + background sync).
  - `lua/orca/comments.lua` — extmark-anchored batched code-review annotations (normal buffers + `DiffviewOpen`).
  - `lua/orca/chat.lua` — bot/agent chat reader float, session messaging, safe bracketed-paste terminal sending.
  - `lua/orca/items.lua`, `lua/orca/mrs.lua`, `lua/orca/bot.lua`, `lua/orca/files.lua` — feature modules.
  - `lua/orca/news.lua` — one-time pointer to `:help orca-news` after an update (bump `M.version` with the help page).
  - `lua/orca/health.lua` — `:checkhealth orca`.
  - `tests/run.lua` — zero-dependency headless Neovim Lua test suite.
  - `doc/orca.txt` — vimdoc (`:help orca`).

## Verification Commands

Run all four checks before committing or releasing:

```sh
orca plugin validate . --json
orca plugin test . --json
orca plugin check . --json
nvim --headless -u NONE -l tests/run.lua
```

## Conventions & Safety Rules

- **Neovim compatibility:** Target Neovim `>= 0.10`. Avoid deprecated APIs (`nvim_buf_add_highlight`, `termopen` on 0.11+).
- **RPC safety:** Always pass arguments as native msgpack data via `nvim_exec_lua` (`src/nvim-rpc.ts`) rather than interpolating paths into Vimscript or Lua strings. Distinguish `refused`, `timeout`, and `failed` states and verify `open_path` returns `'ok'`.
- **Terminal matching:** Never substring-match terminal titles (e.g. `nvim` inside `"orca-neovim review"`). Match only by remembered terminal ID or exact `tabTitle`.
- **Terminal paste:** Sanitize ASCII control bytes, wrap multi-line non-submit pastes in bracketed paste sequences, use `--text=...` to avoid flag ambiguity, and never auto-select plain shells without `agentIdentity`.
- **Keymaps:** Default prefix is `<leader>o` (collision-free with LazyVim). Never overwrite existing user mappings unless `keymaps.force = true`.
- **No personal paths or data:** Keep `README.md`, `AGENTS.md`, tests, and `docs/assets/` screenshots strictly free of machine-specific paths or private workspace/repo names.
