// Typed panel <-> worker contract shared by src/panel.tsx and src/worker.ts.
export type NvimSessionItem = {
  workspaceId: string
  name: string
  project: string
  branch: string
  kind: 'worktree' | 'folder'
  terminalId: string | null
  terminalTitle: string | null
  running: boolean
  socketActive: boolean
  isCurrent: boolean
  lastActivityAt: number | null
}

export type NvimSessionsSnapshot = {
  activeWorkspaceId: string | null
  sessions: NvimSessionItem[]
}

declare module 'orca' {
  interface PluginRequests {
    /** Lists all workspaces and their live Neovim status across program trees. */
    'nvim.list': { output: NvimSessionsSnapshot }
    /** Focuses (or launches) Neovim for a given workspace/tree. */
    'nvim.focus': {
      input: { workspaceId: string; terminalId?: string | null }
      output: { ok: boolean; message: string }
    }
    /** Restarts Neovim for a given workspace/tree. */
    'nvim.restart': {
      input: { workspaceId: string }
      output: { ok: boolean; message: string }
    }
  }
  interface PluginPanelEvents {
    /** Posted to open panels whenever running Neovim sessions change. */
    'nvim.changed': NvimSessionsSnapshot
  }
}
