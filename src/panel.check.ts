import { defineCheck } from 'orca/testing'

export default defineCheck({
  empty: {
    results: {
      'workspace.readContext': null,
      'workspace.list': { workspaces: [], truncated: false }
    }
  },
  running: {
    storage: {
      nvimTerminals: {
        'folder:bot-pm': 't-nvim-pm',
        'wt-api': 't-nvim-api'
      }
    },
    results: {
      'workspace.readContext': {
        workspaceId: 'folder:bot-pm',
        branch: 'main',
        displayName: 'data-pm',
        terminals: [{ id: 't-nvim-pm', title: 'nvim' }]
      },
      'workspace.list': {
        workspaces: [
          {
            id: 'folder:bot-pm',
            kind: 'folder',
            name: 'data-pm',
            project: 'Bots',
            path: '/bots/data-pm',
            branch: null,
            hostId: 'local',
            status: { state: 'active', unread: false, terminalCount: 1, lastActivityAt: 2000 }
          },
          {
            id: 'wt-api',
            kind: 'worktree',
            name: 'feat-auth',
            project: 'backend-api',
            path: '/repos/backend-api/.worktrees/feat-auth',
            branch: 'feat/auth',
            hostId: 'local',
            status: { state: 'working', unread: false, terminalCount: 2, lastActivityAt: 1500 }
          },
          {
            id: 'wt-web',
            kind: 'worktree',
            name: 'fix-nav',
            project: 'web-app',
            path: '/repos/web-app/.worktrees/fix-nav',
            branch: 'fix/nav',
            hostId: 'local',
            status: { state: 'inactive', unread: false, terminalCount: 0, lastActivityAt: 1000 }
          }
        ],
        truncated: false
      },
      'terminal.list': ({ workspaceId }: { workspaceId: string }) => {
        if (workspaceId === 'wt-api') {
          return { terminals: [{ id: 't-nvim-api', title: 'nvim' }], truncated: false }
        }
        return { terminals: [], truncated: false }
      }
    }
  }
})
