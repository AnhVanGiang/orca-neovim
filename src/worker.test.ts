import { assert, mockHost, mountWorker, test } from 'orca/testing'
import { buildLaunchCommand, createWorker, resolveTreeFromPs, socketPathFor } from './worker'
import type { RuntimeDeps } from './worker'

const CAPABILITIES = ['workspace:read', 'workspace:write', 'terminal:send', 'storage:own', 'settings:own'] as const

const SETTINGS = {
  command: 'nvim',
  tabTitle: 'nvim',
  singlePerTree: true,
  autoOpen: false
}

function makeDeps(overrides: Partial<RuntimeDeps> = {}): RuntimeDeps {
  return {
    resolveTree: async (id) => ({ rootId: id, targetPath: null }),
    rpcOpenPath: async () => true,
    cleanupStaleSocket: () => {},
    socketExists: () => true,
    openPanel: async () => true,
    ...overrides
  }
}

test('open creates a socket-backed Neovim terminal when none exists, stores its id, and focuses it', async () => {
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: SETTINGS,
    results: {
      'workspace.readContext': {
        workspaceId: 'ws-1',
        branch: 'feat/demo',
        displayName: 'demo',
        terminals: [{ id: 't-agent', title: 'Claude Code' }]
      },
      'terminal.create': { terminalId: 't-nvim-1' },
      'terminal.focus': { focused: true },
      'statusBar.update': { ok: true }
    }
  })

  const worker = await mountWorker({ default: createWorker(makeDeps()) }, { host })
  const result = await worker.command('open')

  assert.equal(result, 'Opened nvim')
  assert.deepEqual(host.callsOf('terminal.create'), [
    { workspaceId: 'ws-1', title: 'nvim', command: buildLaunchCommand('nvim', socketPathFor('ws-1')) }
  ])
  assert.deepEqual(host.callsOf('terminal.focus'), [{ terminalId: 't-nvim-1' }])
  assert.deepEqual(host.data().storage.nvimTerminals, { 'ws-1': 't-nvim-1' })
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('open from a child worktree reuses the tree root nvim and calls RPC open_path', async () => {
  const rpcCalls: { sock: string; path: string }[] = []
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: SETTINGS,
    storage: { nvimTerminals: { 'folder:bot-root': 't-root-nvim' } },
    results: {
      'workspace.readContext': {
        workspaceId: 'child-wt',
        branch: 'feat/MP-1154/ksa-feast-snapshots',
        displayName: 'ksa-feast-snapshots',
        terminals: [{ id: 't-child-shell', title: 'zsh' }]
      },
      'terminal.list': {
        terminals: [{ id: 't-root-nvim', title: 'init.lua' }],
        truncated: false
      },
      'terminal.focus': { focused: true },
      'statusBar.update': { ok: true }
    }
  })

  const deps = makeDeps({
    resolveTree: async () => ({
      rootId: 'folder:bot-root',
      targetPath: '/repo/.worktree/hatta/ksa-feast-snapshots'
    }),
    rpcOpenPath: async (sock, path) => {
      rpcCalls.push({ sock, path })
      return true
    }
  })

  const worker = await mountWorker({ default: createWorker(deps) }, { host })
  const result = await worker.command('open')

  assert.equal(result, 'Focused nvim')
  assert.equal(host.callsOf('terminal.create').length, 0)
  assert.deepEqual(host.callsOf('terminal.focus'), [{ terminalId: 't-root-nvim' }])
  assert.deepEqual(rpcCalls, [
    { sock: socketPathFor('folder:bot-root'), path: '/repo/.worktree/hatta/ksa-feast-snapshots' }
  ])
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('resolveTreeFromPs walks multi-level git and bot folder lineage to the root', () => {
  const res = resolveTreeFromPs(
    [
      { worktreeId: 'folder:bot-1', path: '/bots/data-segg-pm' },
      {
        worktreeId: 'wt-mid',
        path: '/repo/pm',
        workspaceLineage: { parentWorkspaceKey: 'folder:bot-1' }
      },
      {
        worktreeId: 'wt-leaf',
        path: '/repo/hatta-child',
        parentWorktreeId: 'wt-mid'
      }
    ],
    'wt-leaf'
  )
  assert.deepEqual(res, { rootId: 'folder:bot-1', targetPath: '/repo/hatta-child' })
})

test('focusOther jumps to the first non-Neovim terminal in the workspace', async () => {
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: SETTINGS,
    storage: { nvimTerminals: { 'ws-1': 't-nvim-1' } },
    results: {
      'workspace.readContext': {
        workspaceId: 'ws-1',
        branch: 'feat/demo',
        displayName: 'demo',
        terminals: [
          { id: 't-nvim-1', title: 'nvim' },
          { id: 't-agent', title: 'Claude Code' }
        ]
      },
      'terminal.focus': { focused: true }
    }
  })

  const worker = await mountWorker({ default: createWorker(makeDeps()) }, { host })
  const result = await worker.command('focusOther')

  assert.equal(result, 'Focused Claude Code')
  assert.deepEqual(host.callsOf('terminal.focus'), [{ terminalId: 't-agent' }])
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('restart closes existing Neovim terminal and creates a fresh socket-backed one', async () => {
  const cleaned: string[] = []
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: SETTINGS,
    storage: { nvimTerminals: { 'ws-1': 't-old' } },
    results: {
      'workspace.readContext': {
        workspaceId: 'ws-1',
        branch: 'feat/demo',
        displayName: 'demo',
        terminals: [{ id: 't-old', title: 'nvim' }]
      },
      'terminal.close': { closed: true },
      'terminal.create': { terminalId: 't-new' },
      'terminal.focus': { focused: true },
      'statusBar.update': { ok: true }
    }
  })

  const worker = await mountWorker(
    { default: createWorker(makeDeps({ cleanupStaleSocket: (s) => cleaned.push(s) })) },
    { host }
  )
  const result = await worker.command('restart')

  assert.equal(result, 'Restarted nvim')
  assert.deepEqual(host.callsOf('terminal.close'), [{ terminalId: 't-old' }])
  assert.deepEqual(host.callsOf('terminal.create'), [
    { workspaceId: 'ws-1', title: 'nvim', command: buildLaunchCommand('nvim', socketPathFor('ws-1')) }
  ])
  assert.deepEqual(cleaned, [socketPathFor('ws-1')])
  assert.deepEqual(host.callsOf('terminal.focus'), [{ terminalId: 't-new' }])
  assert.deepEqual(host.data().storage.nvimTerminals, { 'ws-1': 't-new' })
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('workspace.changed updates status bar tone and optionally auto-opens Neovim', async () => {
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: { ...SETTINGS, autoOpen: true },
    results: {
      'terminal.create': { terminalId: 't-auto' },
      'statusBar.update': { ok: true }
    }
  })

  const worker = await mountWorker({ default: createWorker(makeDeps()) }, { host })

  await worker.emit('workspace.changed', {
    context: {
      workspaceId: 'ws-2',
      branch: 'main',
      displayName: 'app',
      terminals: [{ id: 't-shell', title: 'zsh' }]
    }
  })

  assert.deepEqual(host.callsOf('terminal.create'), [
    { workspaceId: 'ws-2', title: 'nvim', command: buildLaunchCommand('nvim', socketPathFor('ws-2')) }
  ])
  assert.equal(host.callsOf('terminal.focus').length, 0)
  assert.equal(host.callsOf('statusBar.update').at(-1)?.tone, 'accent')

  await worker.emit('workspace.removed', {
    workspaceId: 'ws-2',
    kind: 'worktree',
    path: '/tmp/app'
  })
  assert.deepEqual(host.data().storage.nvimTerminals, {})
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('panel requests list running Neovim sessions across trees, focus another tree, and broadcast updates', async () => {
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: SETTINGS,
    storage: { nvimTerminals: { 'folder:bot-pm': 't-nvim-pm', 'wt-api': 't-nvim-api' } },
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
            branch: 'refs/heads/feat/auth',
            hostId: 'local',
            status: { state: 'working', unread: false, terminalCount: 2, lastActivityAt: 1500 }
          },
          {
            id: 'wt-idle',
            kind: 'worktree',
            name: 'idle-branch',
            project: 'web',
            path: '/repos/web',
            branch: 'main',
            hostId: 'local',
            status: { state: 'inactive', unread: false, terminalCount: 0, lastActivityAt: 500 }
          }
        ],
        truncated: false
      },
      'terminal.list': ({ workspaceId }: { workspaceId: string }) => {
        if (workspaceId === 'wt-api') {
          return { terminals: [{ id: 't-nvim-api', title: 'nvim' }], truncated: false }
        }
        return { terminals: [], truncated: false }
      },
      'terminal.focus': { focused: true }
    }
  })

  const openedPanels: string[] = []
  const worker = await mountWorker(
    {
      default: createWorker(
        makeDeps({
          openPanel: async (id) => {
            openedPanels.push(id)
            return true
          }
        })
      )
    },
    { host }
  )

  const snapshot = await worker.request('nvim.list')
  assert.equal(snapshot.activeWorkspaceId, 'folder:bot-pm')
  assert.equal(snapshot.sessions.length, 3)
  assert.equal(snapshot.sessions[0]?.workspaceId, 'folder:bot-pm')
  assert.equal(snapshot.sessions[0]?.running, true)
  assert.equal(snapshot.sessions[1]?.workspaceId, 'wt-api')
  assert.equal(snapshot.sessions[1]?.branch, 'feat/auth')
  assert.equal(snapshot.sessions[1]?.running, true)
  assert.equal(snapshot.sessions[2]?.workspaceId, 'wt-idle')
  assert.equal(snapshot.sessions[2]?.running, false)

  // Focus another tree's running nvim via panel request
  const focusRes = await worker.request('nvim.focus', { workspaceId: 'wt-api', terminalId: 't-nvim-api' })
  assert.equal(focusRes.ok, true)
  assert.deepEqual(host.callsOf('terminal.focus'), [{ terminalId: 't-nvim-api' }])
  assert.equal(worker.posts.at(-1)?.event, 'nvim.changed')

  // openSwitcher command opens the switcher panel
  const switchRes = await worker.command('openSwitcher')
  assert.equal(switchRes, 'Opened Neovim switcher panel')
  assert.deepEqual(openedPanels, ['switcher'])

  // focusNextTree jumps directly to the next other running nvim
  const nextRes = await worker.command('focusNextTree')
  assert.equal(nextRes, 'Focused nvim in feat-auth')
  assert.deepEqual(host.callsOf('terminal.focus').at(-1), { terminalId: 't-nvim-api' })

  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})
