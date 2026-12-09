# orca-neovim

Neovim integration for [Orca ADE](https://orca.dev) in one repository:

1. **Orca desktop plugin** (`orca-plugin.json` + `src/worker.ts`) — one-hotkey (`Cmd+Opt+V`) persistent, socket-backed Neovim per Orca program tree (`--listen`), automatic RPC worktree switching from child worktrees, status bar indicator, and quick jump back to agent terminals (`Cmd+Opt+T`).
2. **Neovim plugin** (`lua/orca/`) — a `kubectl.nvim`-style sticky-tab `:Orca` hub plus `Snacks.picker` workflows for nested worktree trees, bot items & multiple-choice questions, open GitLab MRs / GitHub PRs (`diffview.nvim` + `lazygit`), live-streaming bot/agent chat, agent-touched files with `+N -M` diff stats, inline `path:line` reference drops, and bot Soul/Memory/Automations/Tools.

## Install

### 1. Orca plugin
```sh
orca plugin dev load /path/to/orca-neovim --json
```
*(Approve the printed fingerprint when prompted.)*

### 2. Neovim (`lazy.nvim`)
```lua
return {
  "AnhVanGiang/orca-neovim",
  -- or local checkout: dir = "/path/to/orca-neovim",
  name = "orca.nvim",
  cmd = {
    "Orca", "OrcaWorktrees", "OrcaWorktreesAll", "OrcaAgents", "OrcaAgentsAll",
    "OrcaItems", "OrcaItem", "OrcaMessage", "OrcaRead", "OrcaMRs",
    "OrcaFiles", "OrcaRef", "OrcaPaste", "OrcaOpenFile", "OrcaDiffFile", "OrcaOpenChanged",
  },
  opts = {
    hub = { layout = "tab" }, -- "tab" | "float"
    worktrees = {
      open = "tab",     -- "tab" (single nvim tab per worktree) | "orca_nvim"
      picker = "files", -- "files" | "explorer" | "none"
    },
  },
  config = function(_, opts)
    require("orca").setup(opts)
  end,
}
```

## Orca shortcuts & settings
- `Cmd+Opt+V` (or click **`nvim`** in the status bar) — open or focus this program tree's persistent `nvim` tab (from any nested child worktree, focuses the root `nvim` and switches its Neovim tab via RPC)
- `Cmd+Opt+T` — focus the workspace's agent/other terminal tab
- Palette: **Neovim: Restart in workspace**
- Settings (**Orca Settings → Plugins → Neovim**): `command`, `tabTitle`, `singlePerTree` (default `true`), `autoOpen` (default `false`)

## Neovim commands & hub (`:Orca`)
- `:Orca [items|worktrees|mrs|chat|agents|bot|files|message|open|diff]` — opens the sticky-winbar tabbed hub (`1`–`6` / `<Tab>` switch views, `/` opens full `Snacks.picker`, `A` toggles tree/bot ↔ all, `R` refreshes, `g?` help, `q` closes):
  - **1 Items:** bot items sorted with `! NEEDS YOU` first (`<CR>` detail + multiple-choice answer via chat, `g` Orca GUI, `n` / `<BS>` needs-you toggle)
  - **2 Worktrees:** nested bot/worktree tree (`<CR>` open/reuse single-`nvim` tab, `o` separate Orca `nvim`, `l` `lazygit`, `d` `DiffviewOpen`, `g` Orca GUI, `c` `:tcd`)
  - **3 MRs:** parallel `glab`/`gh` open MRs/PRs across the tree (`<CR>` `DiffviewOpen`, `l` `lazygit`, `b` browser, `m` ask bot)
  - **4 Chat:** live-polling bot/agent chat (pauses off-tab, `m` reply + `agent wait` flush)
  - **5 Agents:** active agents in the tree (`<CR>` opens in Tab 4 Chat, `r` focuses out to Orca GUI)
  - **6 Bot:** `SOUL.md` / `MEMORY.md` / `memory/*.md` (`<CR>` edit), memory facts (`x` calls `orca bot memory forget`), automations (`<CR>` prompt & run history, `p` run, `t` toggle, `x` remove), MCP tools
- Standalone commands: `:OrcaFiles` (agent-touched files with `+N -M` stats), `:OrcaRef` (drop `path:line ` into terminal agent without Enter), `:OrcaPaste` (paste context into terminal agent without Enter, `!` submits), `:OrcaMessage` (send file/selection to bot chat), `:OrcaOpenFile` / `:OrcaDiffFile` / `:OrcaOpenChanged`.

## Development
```sh
orca plugin validate . --json
orca plugin test . --json
orca plugin check . --json
```
