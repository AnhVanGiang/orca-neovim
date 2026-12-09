# orca-neovim

Neovim integration & standalone TUI for [Orca ADE](https://orca.dev) in one repository.

Use it either as **one standalone Neovim ("Orca TUI")** in your own terminal emulator (Ghostty, Kitty, WezTerm, Alacritty, tmux) connecting to Orca via CLI across **all** bots & workspaces, or with the optional **Orca desktop plugin** for `Cmd+Opt+V` msgpack-RPC worktree tab switching.

## Choose Your Setup

| Mode | How it works | What to install |
|---|---|---|
| **1. Standalone External Neovim ("Orca TUI")** *(recommended for Ghostty / Kitty / WezTerm / tmux)* | Run **one** standalone `nvim` outside Orca. `:Orca` gives you full access to **all** Orca bots, items, worktrees (`:tabnew` + `:tcd`), PRs/MRs, live chats, agents, and batched code reviews via `orca` CLI. Press `B` in `:Orca` (or `s` on a tree) to switch active bot/tree context anytime. | **Neovim plugin only** (`lazy.nvim`). *Optional:* start `nvim --listen /tmp/orca-nvim.sock` and set `externalSocket` (+ `externalApp`) in the Orca desktop plugin so `Cmd+Opt+V` in Orca jumps straight into your external Neovim. |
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

### 1. Neovim plugin (`lazy.nvim`) — all you need for Standalone Orca TUI
Use `event = "VeryLazy"` so default keymaps register automatically and eager background preloading warms caches on startup (commands are also lazily bootstrapped via `plugin/orca.lua`):
```lua
return {
  "AnhVanGiang/orca-neovim",
  -- or local checkout: dir = "/path/to/orca-neovim",
  name = "orca.nvim",
  event = "VeryLazy",
  opts = {
    prefix = "<leader>o", -- remap all bindings in one line (collision-free with LazyVim), or set false
    hub = { layout = "tab" }, -- "tab" | "float"
    worktrees = {
      open = "tab",     -- "tab" (single nvim tab per worktree) | "orca_nvim"
      picker = "files", -- "files" | "explorer" | "none"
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

### 2. Orca desktop plugin *(optional — for `Cmd+Opt+V` GUI → Neovim jumps & sidebar switcher)*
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
  Then set **External Neovim RPC socket** (`externalSocket`) to `/tmp/orca-nvim.sock` (and optionally **External terminal app** e.g. `Ghostty` on macOS) in **Orca Settings → Plugins → Neovim**. Now `Cmd+Opt+V` in any Orca workspace switches tabs straight in your external Neovim without opening embedded tabs inside Orca.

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
| `<prefix>O` | `n` | Open sticky-winbar `:Orca` hub |
| `<prefix>w` / `<prefix>W` | `n` | Worktrees picker (tree / all) |
| `<prefix>a` | `n` | Active agents picker |
| `<prefix>i` | `n` | Bot items picker (`needs-you` first) |
| `<prefix>m` / `<prefix>M` | `n`, `v` | Message tree bot (or pick any chat) with file/selection |
| `<prefix>r` | `n` | Read bot chat in live-polling float |
| `<prefix>p` | `n` | Open PRs / MRs picker (`gh`/`glab` auto-detected from git remote) |
| `<prefix>c` | `n` | Changed/touched files (`+N -M`, `new` badge) |
| `<prefix>n` | `n`, `v` | Add extmark-anchored code-review comment (line or visual range, works in `DiffviewOpen`) |
| `<prefix>N` | `n` | List / jump / edit / delete queued review comments |
| `<prefix>s` | `n` | Send batched review comments (grouped by repo/branch with `file:L1-L2` + 3-line snippet) to Bot Home or terminal agent |
| `<prefix>y` / `<prefix>Y` | `n`, `v` | Drop `path:line` ref / bracketed-paste context into live Orca terminal agent |
| `<prefix>o` / `<prefix>D` | `n` | Open current file / diff in Orca GUI |

## Neovim commands & hub (`:Orca`)
See `:help orca` for full reference.
- `:Orca [items|worktrees|mrs|chat|agents|bot|files|comments|message|open|diff]` — opens the sticky-winbar tabbed hub (`1`–`6` / `<Tab>` switch views, `B` switches active bot/tree or All Bots, `/` opens full `Snacks.picker`, `A` toggles tree/bot ↔ all, `R` refreshes, `g?` help, `q` closes):
  - **1 Items:** bot items sorted with `! NEEDS YOU` first (`<CR>` detail + multiple-choice answer via chat, `O` Orca GUI, `n` / `<BS>` needs-you toggle)
  - **2 Worktrees:** nested bot/worktree tree (`<CR>` open/reuse single-`nvim` tab, `s` scope `:Orca` hub to this bot/tree, `o` separate socket-backed Orca `nvim`, `l` `lazygit`, `d` `DiffviewOpen`, `O` Orca GUI, `c` `:tcd`)
  - **3 MRs:** parallel `gh`/`glab` open PRs/MRs across the tree (`<CR>` `DiffviewOpen`, `l` `lazygit`, `b` browser, `m` ask bot)
  - **4 Chat:** live-polling bot/agent chat (pauses off-tab, `m` reply + `agent wait` flush)
  - **5 Agents:** active agents in the tree (`<CR>` opens in Tab 4 Chat, `r` focuses out to Orca GUI)
  - **6 Bot:** `SOUL.md` / `MEMORY.md` / `memory/*.md` (`<CR>` edit), memory facts (`x` calls `orca bot memory forget`), automations (`<CR>` prompt & run history, `p` run, `t` toggle, `x` remove), MCP tools
- Batched code-review annotations: `:OrcaComment [text]` (supports ranges), `:OrcaComments`, `:OrcaCommentsSend [bot|paste|submit|clipboard]` (clears only the delivered batch on success), `:OrcaCommentsClear`.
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
