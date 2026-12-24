# orca-neovim

Neovim integration & standalone TUI for [Orca ADE](https://orca.dev) in one repository.

Use it either as **one standalone Neovim ("Orca TUI")** in your own terminal emulator (Ghostty, Kitty, WezTerm, Alacritty, tmux) connecting to Orca via CLI across **all** bots & workspaces, or with the optional **Orca desktop plugin** for `Cmd+Opt+V` msgpack-RPC worktree tab switching.

## Choose Your Setup

| Mode | How it works | What to install |
|---|---|---|
| **1. Standalone External Neovim ("Orca TUI")** *(recommended for Ghostty / Kitty / WezTerm / tmux)* | Run **one** standalone `nvim` outside Orca. `:Orca` gives you an Orca-GUI-modeled 2-pane hub (left bots/workspaces tree + right 6-view detail pane) across **all** Orca bots, items, PRs/MRs, live chats, agents, and agent docs. Press `<CR>` on any worktree to open a `:tcd`'d tab with its live agent chat docked on the right. | **Neovim plugin** (`lazy.nvim`). *Recommended:* also install the Orca desktop plugin + start `nvim --listen /tmp/orca-nvim.sock` (`externalSocket`) for real-time `agent.status.changed` push toasts and `Cmd+Opt+V` GUI → Neovim jumps. |
| **2. Embedded Single-Neovim-per-Tree** | Orca runs **one** socket-backed `nvim` tab at each program tree root (`singlePerTree = true`). Pressing `Cmd+Opt+V` in any child worktree focuses that root `nvim` and switches its Neovim tab via `<2ms` direct msgpack-RPC; `Cmd+Opt+Shift+V` opens the cross-tree switcher sidebar. | **Neovim plugin + Orca desktop plugin** |
| **3. Embedded Per-Workspace Neovim** | One embedded `nvim` tab per individual worktree (`singlePerTree = false`). | **Neovim plugin + Orca desktop plugin** |

## Interface Preview

### Orca Desktop Plugin & Cross-Tree Switcher (`Cmd+Opt+Shift+V`)
![Orca Neovim sidebar switcher and status bar](docs/assets/orca-sidebar.png)

### Sticky-Winbar `:Orca` Hub (Items & Nested Worktrees)
![Neovim :Orca sticky-winbar tabbed hub](docs/assets/orca-hub.png)

### Batched Code-Review Annotations (`:OrcaComment` / `:OrcaComments` / `:OrcaCommentsSend`)
![Batched extmark code-review annotations and grouped payload](docs/assets/orca-comments.png)

## Requirements
- **Neovim** `>= 0.10`
- **Orca ADE** `>= 1.4.259` (`orca` CLI on `PATH`)
- Optional: `snacks.nvim`, `diffview.nvim`, `lazygit`, `gh`, `glab`

Run `:checkhealth orca` inside Neovim to verify your setup.

## Install

### Quick Install with Your Coding Agent
Copy-paste this into **Claude Code, Codex, Orca Chat, or any coding agent** to install and wire everything up for your Neovim config automatically:

```text
Install and configure https://github.com/AnhVanGiang/orca-neovim in my Neovim setup:
1. Inspect my Neovim config (usually ~/.config/nvim) to see my plugin manager (lazy.nvim, LazyVim, packer, etc.) and where plugin specs live.
2. Add the plugin spec for "AnhVanGiang/orca-neovim" (with name = "orca.nvim", main = "orca", branch = "main", event = "VeryLazy", and default opts) in the right plugins folder, and wire require("orca").statusline() into my statusline if I use lualine.
3. Sync/install the plugin (for lazy.nvim: `nvim --headless "+Lazy! sync" +qa`) and verify it loads cleanly with `nvim --headless "+doautocmd User VeryLazy" "+checkhealth orca" -c "lua print(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'))" +qa` (confirm Neovim >= 0.10 and `orca` CLI are OK, with zero errors).
4. Check if `orca` CLI is installed (`which orca`). If yes, ask me whether I want:
   - Standalone External Neovim ("Orca TUI") with live status push + Cmd+Opt+V (install Orca desktop plugin via `orca plugin install https://github.com/AnhVanGiang/orca-neovim --json`, then guide me to launch `nvim --listen /tmp/orca-nvim.sock` and set `externalSocket`), OR
   - Embedded Neovim inside Orca (`orca plugin install https://github.com/AnhVanGiang/orca-neovim --json`).
   Never approve plugin capability fingerprints without showing them to me first.
5. Summarize the keymaps (<leader>oO for :Orca hub, <leader>oj for :OrcaJump, <leader>oC for right-side workspace chat dock) and any remaining manual step.
```

### 1. Manual Install — Neovim plugin (`lazy.nvim`)
Use `event = "VeryLazy"` so default keymaps register automatically and eager background preloading warms caches on startup (commands are also lazily bootstrapped via `plugin/orca.lua`):
```lua
return {
  "AnhVanGiang/orca-neovim",
  -- or local checkout: dir = "/path/to/orca-neovim",
  name = "orca.nvim",
  main = "orca",
  branch = "main",
  event = "VeryLazy",
  opts = {
    prefix = "<leader>o", -- remap all bindings in one line (collision-free with LazyVim), or set false
    hub = {
      layout = "tab", -- "tab" | "float"
      sidebar = true, -- 2-pane Orca GUI sidebar tree (toggle with S or <C-b>)
      sidebar_width = "auto", -- tree columns: "auto" = 15% of the screen (32-48), or a number
      collapse_workspaces = true, -- W toggles WORKSPACES in either sidebar. Set false to start expanded.
    },
    worktrees = {
      open = "tab",     -- "tab" (single nvim tab per worktree) | "orca_nvim"
      picker = "files", -- "files" | "explorer" | "none"
      chat_dock = true, -- dock workspace's live agent chat on the right when entering a worktree tab
    },
    notifications = {
      enabled = true, -- in-editor toasts on live agent status transitions (requires Orca desktop plugin push)
      on_needs_you = true,
      on_done = true,
      news = true, -- point to `:help orca-news` once after an update
    },
    comments = {
      sign_text = "◆",
      max_snippet_lines = 3,
      highlight_line = true,
    },
    cache = {
      enabled = true, -- shared SWR cache across :Orca hub and standalone pickers
      ttl = { workspaces = 20, items = 20, mrs = 90, agents = 8, bot = 30 },
    },
    preload = {
      enabled = true, -- eager async background warm-up after startup (0ms startup impact)
      delay_ms = 400,
      mrs = true,
    },
  },
}
```
Existing user/LazyVim mappings are **never overwritten** unless you set `keymaps = { force = true }`.

### 2. Orca desktop plugin *(for live status push, in-editor toasts, `Cmd+Opt+V` jumps & sidebar switcher)*
Install directly from GitHub:
```sh
orca plugin install https://github.com/AnhVanGiang/orca-neovim --json
```
Or load a local checkout for development:
```sh
orca plugin dev load /path/to/orca-neovim --json
```
*(Approve the printed fingerprint when prompted.)*

- **Using Standalone External Neovim (Ghostty / Kitty / WezTerm / tmux)?** Launch your external Neovim with:
  ```sh
  nvim --listen /tmp/orca-nvim.sock
  ```
  Then set **External Neovim RPC socket** (`externalSocket`) to `/tmp/orca-nvim.sock` (and optionally **External terminal app** e.g. `Ghostty` on macOS) in **Orca Settings → Plugins → Neovim**. Now Orca pushes real-time `agent.status.changed` / `workspace.*` events straight into Neovim (updating the sidebar tree, statusline, and in-editor toasts with zero polling), and `Cmd+Opt+V` in any Orca workspace switches tabs straight in your external Neovim.

### 3. Statusline (`lualine.nvim`, optional)
`require("orca").statusline()` shows queued review comment counts (`◆ N`) and `needs-you` bot items (`! M`), returning `""` when idle:
```lua
require("lualine").setup({
  sections = {
    lualine_x = {
      { function() return require("orca").statusline() end },
    },
  },
})
```

## Orca shortcuts, panel & settings
- `Cmd+Opt+V` / `Ctrl+Alt+V` (or click **`nvim`** in the status bar) — open or focus this program tree's persistent `nvim` tab (from any nested child worktree, focuses the root `nvim` and switches its Neovim tab via RPC)
- `Cmd+Opt+Shift+V` — open the **Neovim** right-sidebar switcher panel to jump directly to any other program tree's running `nvim` (or launch one in another workspace)
- `Cmd+Opt+T` — focus the workspace's agent/other terminal tab (jumps back to your child worktree's agent terminal after an RPC switch)
- Palette: **Neovim: Jump to next tree's Neovim** (cycles across all running trees), **Neovim: Restart in workspace** (guards unsaved buffers), **Neovim: Open cross-tree switcher panel**
- Settings (**Orca Settings → Plugins → Neovim**): `command`, `tabTitle`, `singlePerTree` (default `true`), `autoOpen` (default `false`), `externalSocket` (standalone external Neovim socket), `externalApp` (macOS terminal app to focus)

## Neovim keymaps (default `prefix = "<leader>o"`)
Remap every binding in one line with `opts = { prefix = "<leader>g" }`, disable all defaults with `opts = { prefix = false }`, or override individual suffixes via `opts.keymaps`:

| Key | Mode | Action |
|---|---|---|
| `<prefix>O` | `n` | Open 2-pane `:Orca` hub |
| `<prefix>j` | `n` | Jump directly to the latest needs-you agent or bot item (`:OrcaJump`) |
| `<prefix>C` | `n` | Toggle right-side docked live workspace agent chat (`:OrcaChat`) |
| `<prefix>w` / `<prefix>W` | `n` | Worktrees picker (tree / all) |
| `<prefix>a` | `n` | Active agents picker |
| `<prefix>i` | `n` | Bot items picker (`needs-you` first) |
| `<prefix>m` / `<prefix>M` | `n`, `v` | Message tree bot (or pick any chat) with file/selection |
| `<prefix>r` | `n` | Read bot chat in live-polling float |
| `<prefix>p` | `n` | Open PRs / MRs picker (`gh`/`glab` auto-detected from git remote) |
| `<prefix>c` | `n` | Agent docs & changed files (`MD`/`HTML`/`PDF` + `+N -M` git stats). Lists the workspace or bot in focus (Hub selection, docked chat, current file; bots open on their whole tree, `<C-a>` narrows); with nothing in focus, or with `:OrcaFiles pick`, it first asks which; `<C-l>` in the picker switches |
| `<prefix>n` | `n`, `v` | Add extmark-anchored code-review comment (line or visual range, works in `DiffviewOpen`) |
| `<prefix>N` | `n` | List / jump / edit / delete queued review comments |
| `<prefix>s` | `n` | Send batched review comments (grouped by repo/branch with `file:L1-L2` + 3-line snippet) to the agent in each commented file's workspace (asks when the workspace has several) |
| `<prefix>y` / `<prefix>Y` | `n`, `v` | Drop `path:line` ref / bracketed-paste context into live Orca terminal agent |
| `<prefix>o` / `<prefix>D` | `n` | Open current file / diff in Orca GUI |

## Neovim commands & hub (`:Orca`)
See `:help orca` for full reference.
- `:Orca [items|mrs|chat|agents|bot|files|docs|tree|sidebar|jump]` — opens the 2-pane Orca-GUI-modeled hub (**left:** `PINNED`, `BOTS`, active `WORKSPACES`, collapsed `SLEEPING` tree with rolled-up status glyphs `!`/`●`/`•`/`○`; **right:** 6-view detail pane):
  - **Left tree:** WORKSPACES and SLEEPING show root workspaces directly, with child workspaces nested under their Orca parent. `j`/`k` move the cursor, `<CR>` opens a worktree or bot in Chat without changing its fold, `<Space>` or `za` toggles children, `e` opens the worktree tab, `]n`/`[n` jump needs-you rows, `m` replies directly, `S` / `<C-b>` hides/shows sidebar, `W` collapses `WORKSPACES`, `l`/`<C-l>` focuses right pane.
  - **1 Items:** bot items sorted with `! NEEDS YOU` first (`<CR>` detail + interactive decision answers via multi-line composer, `O` Orca GUI, `n` needs-you filter)
  - **2 MRs:** parallel `gh`/`glab` open PRs/MRs (`<CR>` inline summary, `d` unified diff split, `D` `DiffviewOpen`, `L` `lazygit`, `b` browser, `m` ask bot)
  - **3 Chat:** live-polling bot/agent chat (targets blocked/working agent first, `m` multi-line reply composer, `H` hands the chat off to a new agent with its transcript)
  - **4 Agents:** active agents (`<CR>` open in Chat tab, `e` open worktree tab with that chat docked on the right, `O` Orca GUI)
  - **5 Bot:** `SOUL.md` / `MEMORY.md` / `memory/*.md` (`<CR>` edit), memory facts (`x` forgets), automations (`<CR>` details/runs, `p` run, `t` toggle, `x` remove), MCP tools
  - **6 Files:** agent-created docs (`.md`, `.html`, `.pdf`, `.csv`, images), git touched files, and Orca artifacts (`<CR>` smart open — Neovim for markdown/code, browser/viewer for HTML/PDF/images; `p` float preview; `e` edit; `b` browser; `O` Orca GUI; `f` Docs-only filter)
- Workspace chat & attention jumps: `:OrcaChat` (toggle right-side live chat dock in any worktree tab), `:OrcaJump` (jump straight to latest alerted agent/item), `:OrcaNotifyTest [needs_you|done]`.
- Use `<C-w>v` or `<C-w>s` in either the transcript or reply box to split the entire chat. Each chat has independent navigation and its own draft. Opening a file, MR or another Hub view in one pane hides only that pane’s reply box. Returning to Chat restores the draft. Use `/` in a docked chat to switch sessions, `:edit` or `:buffer` to switch files, or `:OrcaPane [chat|mr|item|file]` to open other Orca content in the focused window. `:OrcaSplit [right|below]` picks content and creates a split in one step.
- In Hub views, chat references and attachment pickers, use `<CR>` to open here, `<C-v>` to split right, `<C-s>` to split below, `<C-t>` for a tab or `p` for a floating preview (Normal mode). External files and web links still use their system app. In the reply box, `<C-s>` sends and `<CR>` inserts a newline in Insert mode.
- Use `q` to return from Orca details or `<C-^>` to switch back from a file via the alternate buffer. `gF` still opens references in a new tab. For MRs, `d` opens a unified diff beside the source, `gD` opens it in a tab and `D` opens Diffview.
- Batched code-review annotations: `:OrcaComment [text]` (supports ranges), `:OrcaComments`, `:OrcaCommentsSend [workspace|bot|paste|submit|clipboard|menu]` (default `workspace`; clears only the delivered batch on success), `:OrcaCommentsClear`.
- Diagnostics & docs: `:checkhealth orca`, `:help orca`.

## Development & Tests
```sh
# Orca desktop plugin validation, tests, and panel render checks
orca plugin validate . --json
orca plugin test . --json
orca plugin check . --json

# Headless Neovim Lua test suite
nvim --headless -u NONE -l tests/run.lua
```
