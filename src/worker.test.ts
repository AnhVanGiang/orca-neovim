import { spawn } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { assert, mockHost, mountWorker, test } from 'orca/testing'
import {
  buildLaunchCommand,
  createWorker,
  findNvimTerminal,
  resolveTreeFromPs,
  rpcOpenPathReal,
  socketPathFor,
  vimSingleQuote
} from './worker'
import type { RuntimeDeps } from './worker'

const CAPABILITIES = [
  'workspace:read',
  'workspace:write',
  'agent:read',
  'history:read',
  'terminal:send',
  'storage:own',
  'settings:own'
] as const

const SETTINGS = {
  command: 'nvim',
  tabTitle: 'nvim',
  singlePerTree: true,
  autoOpen: false,
  externalSocket: '',
  externalApp: ''
}

function makeDeps(overrides: Partial<RuntimeDeps> = {}): RuntimeDeps {
  return {
    resolveTree: async (id) => ({ rootId: id, targetPath: null }),
    rpcOpenPath: async () => ({ ok: true, status: 'ok' }),
    rpcHasModifiedBuffers: async () => false,
    rpcPing: async () => true,
    rpcPushEvent: async () => ({ ok: true, status: 'ok' }),
    cleanupStaleSocket: () => {},
    socketExists: () => true,
    openPanel: async () => true,
    focusExternalApp: async () => true,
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
        branch: 'feat/ABC-104/daily-report-export',
        displayName: 'daily-report-export',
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
      targetPath: '/repo/.worktree/myrepo/daily-report-export'
    }),
    rpcOpenPath: async (sock, path) => {
      rpcCalls.push({ sock, path })
      return { ok: true, status: 'ok' }
    }
  })

  const worker = await mountWorker({ default: createWorker(deps) }, { host })
  const result = await worker.command('open')

  assert.equal(result, 'Focused nvim')
  assert.equal(host.callsOf('terminal.create').length, 0)
  assert.deepEqual(host.callsOf('terminal.focus'), [{ terminalId: 't-root-nvim' }])
  assert.deepEqual(rpcCalls, [
    { sock: socketPathFor('folder:bot-root'), path: '/repo/.worktree/myrepo/daily-report-export' }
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
        path: '/repo/myrepo-child',
        parentWorktreeId: 'wt-mid'
      }
    ],
    'wt-leaf'
  )
  assert.deepEqual(res, { rootId: 'folder:bot-1', targetPath: '/repo/myrepo-child' })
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

test('findNvimTerminal requires rememberedId or exact tabTitle match (never matches agent tabs)', () => {
  const terms = [
    { id: 't-agent-1', title: 'orca-neovim review' },
    { id: 't-agent-2', title: 'Fix nvim-tree config' },
    { id: 't-shell', title: 'zsh' }
  ]
  assert.equal(findNvimTerminal(terms, undefined, 'nvim'), null)
  assert.deepEqual(
    findNvimTerminal([...terms, { id: 't-real', title: 'nvim' }], undefined, 'nvim'),
    { id: 't-real', title: 'nvim' }
  )
  assert.deepEqual(findNvimTerminal(terms, 't-agent-1', 'nvim'), { id: 't-agent-1', title: 'orca-neovim review' })
})

test('restart refuses when Neovim reports unsaved modified buffers', async () => {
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
      }
    }
  })

  const worker = await mountWorker(
    { default: createWorker(makeDeps({ rpcHasModifiedBuffers: async () => true })) },
    { host }
  )
  const result = await worker.command('restart')
  assert.match(String(result), /unsaved buffers/i)
  assert.equal(host.callsOf('terminal.close').length, 0)
  assert.equal(host.callsOf('terminal.create').length, 0)
  await worker.deactivate()
})

test('focusOther jumps back to child origin terminal after singlePerTree jump, and focusNextTree cycles 3 trees', async () => {
  let activeWs = 'child-wt'
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: SETTINGS,
    storage: {
      nvimTerminals: {
        'root-a': 't-nvim-a',
        'root-b': 't-nvim-b',
        'root-c': 't-nvim-c'
      }
    },
    results: {
      'workspace.readContext': () => {
        if (activeWs === 'child-wt') {
          return {
            workspaceId: 'child-wt',
            branch: 'feat/child',
            displayName: 'child',
            terminals: [{ id: 't-child-claude', title: 'Claude Code' }]
          }
        }
        return {
          workspaceId: activeWs,
          branch: 'main',
          displayName: activeWs,
          terminals: [{ id: `t-nvim-${activeWs.slice(-1)}`, title: 'nvim' }]
        }
      },
      'workspace.list': {
        workspaces: [
          { id: 'root-a', kind: 'folder', name: 'tree-a', project: 'Bots', path: '/a', branch: null, hostId: 'local' },
          { id: 'root-b', kind: 'folder', name: 'tree-b', project: 'Bots', path: '/b', branch: null, hostId: 'local' },
          { id: 'root-c', kind: 'folder', name: 'tree-c', project: 'Bots', path: '/c', branch: null, hostId: 'local' }
        ],
        truncated: false
      },
      'terminal.list': ({ workspaceId }: { workspaceId: string }) => {
        if (workspaceId === 'child-wt') {
          return { terminals: [{ id: 't-child-claude', title: 'Claude Code' }], truncated: false }
        }
        return { terminals: [{ id: `t-nvim-${workspaceId.slice(-1)}`, title: 'nvim' }], truncated: false }
      },
      'terminal.focus': { focused: true },
      'statusBar.update': { ok: true }
    }
  })

  const deps = makeDeps({
    resolveTree: async (id) =>
      id === 'child-wt' ? { rootId: 'root-a', targetPath: '/repo/child' } : { rootId: id, targetPath: null }
  })
  const worker = await mountWorker({ default: createWorker(deps) }, { host })

  // Jump from child-wt -> root-a nvim
  await worker.command('open')
  assert.deepEqual(host.callsOf('terminal.focus').at(-1), { terminalId: 't-nvim-a' })

  // Now focused on root-a: focusOther jumps straight back to child-wt's Claude Code terminal
  activeWs = 'root-a'
  const back = await worker.command('focusOther')
  assert.equal(back, 'Focused Claude Code')
  assert.deepEqual(host.callsOf('terminal.focus').at(-1), { terminalId: 't-child-claude' })

  // focusNextTree cycles across all 3 trees: root-a -> root-b -> root-c -> root-a
  activeWs = 'root-a'
  assert.equal(await worker.command('focusNextTree'), 'Focused nvim in tree-b')
  activeWs = 'root-b'
  assert.equal(await worker.command('focusNextTree'), 'Focused nvim in tree-c')
  activeWs = 'root-c'
  assert.equal(await worker.command('focusNextTree'), 'Focused nvim in tree-a')

  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('vimSingleQuote and real rpcOpenPath handle quotes/spaces safely and block Vimscript injection', async () => {
  assert.equal(vimSingleQuote("it's\\path"), "'it''s\\path'")

  const base = mkdtempSync(join(tmpdir(), 'orca-rpc-test-'))
  const quotedDir = join(base, "it's a dir")
  const pocFile = join(base, 'should-not-exist')
  const sockPath = join(base, 'nvim.sock')
  mkdirSync(quotedDir, { recursive: true })

  const proc = spawn(
    'nvim',
    [
      '--headless',
      '-u',
      'NONE',
      '--listen',
      sockPath,
      '--cmd',
      `set rtp^=${process.cwd().replace(/ /g, '\\ ')}`,
      '--cmd',
      'lua require("orca").setup({ prefix = false, worktrees = { picker = "none" } })'
    ],
    { stdio: 'ignore' }
  )

  try {
    const deadline = Date.now() + 4000
    while (!existsSync(sockPath) && Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 50))
    }
    assert.ok(existsSync(sockPath), 'headless nvim socket should exist')

    // Path with single quote and space succeeds
    const res = await rpcOpenPathReal(sockPath, quotedDir)
    assert.equal(res.ok, true)
    assert.equal(res.status, 'ok')

    // Injection attempt fails cleanly without executing Vimscript
    const injected = `x'.writefile([1],'${pocFile}').'`
    const bad = await rpcOpenPathReal(sockPath, injected)
    assert.equal(bad.ok, false)
    assert.equal(bad.status, 'failed')
    assert.equal(existsSync(pocFile), false)
  } finally {
    proc.kill('SIGTERM')
    await new Promise((r) => setTimeout(r, 100))
    rmSync(base, { recursive: true, force: true })
  }
})

test('externalSocket mode switches tabs in standalone external Neovim without creating embedded terminals', async () => {
  const rpcCalls: { sock: string; path: string }[] = []
  const focusedApps: string[] = []
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: { ...SETTINGS, externalSocket: '/tmp/orca-nvim.sock', externalApp: 'Ghostty' },
    results: {
      'workspace.readContext': {
        workspaceId: 'wt-api',
        branch: 'feat/auth',
        displayName: 'feat-auth',
        terminals: [{ id: 't-claude', title: 'Claude Code' }]
      },
      'workspace.list': {
        workspaces: [
          {
            id: 'wt-api',
            kind: 'worktree',
            name: 'feat-auth',
            project: 'acme-api',
            path: '/repos/acme-api/.worktrees/feat-auth',
            branch: 'feat/auth',
            hostId: 'local'
          }
        ],
        truncated: false
      },
      'statusBar.update': { ok: true }
    }
  })

  const deps = makeDeps({
    rpcOpenPath: async (sock, path) => {
      rpcCalls.push({ sock, path })
      return { ok: true, status: 'ok' }
    },
    focusExternalApp: async (app) => {
      focusedApps.push(app)
      return true
    }
  })

  const worker = await mountWorker({ default: createWorker(deps) }, { host })
  const res = await worker.command('open')

  assert.equal(res, 'Switched external nvim tab')
  assert.equal(host.callsOf('terminal.create').length, 0)
  assert.equal(host.callsOf('terminal.focus').length, 0)
  assert.deepEqual(rpcCalls, [{ sock: '/tmp/orca-nvim.sock', path: '/repos/acme-api/.worktrees/feat-auth' }])
  assert.deepEqual(focusedApps, ['Ghostty'])
  assert.equal((host.callsOf('statusBar.update').at(-1) as { tone?: string })?.tone, 'accent')
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('worker pushes agent.status.changed and workspace.created events to Neovim sockets over RPC', async () => {
  const pushed: { sock: string; event: unknown }[] = []
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: { ...SETTINGS, externalSocket: '/tmp/orca-ext.sock' },
    storage: { nvimTerminals: { 'folder:bot-alpha': 't-nvim-1' } },
    results: {
      'statusBar.update': { ok: true }
    }
  })

  const deps = makeDeps({
    socketExists: (s) => s === '/tmp/orca-ext.sock' || s === socketPathFor('folder:bot-alpha'),
    rpcPushEvent: async (sock, event) => {
      pushed.push({ sock, event })
      return { ok: true, status: 'ok' }
    }
  })

  const worker = await mountWorker({ default: createWorker(deps) }, { host })
  await worker.emit('agent.status.changed', {
    workspaceId: 'wt-1',
    workspaceListId: 'wt-1',
    paneKey: 'pane-1',
    state: 'blocked',
    title: 'Claude Code',
    receivedAt: 123456,
    sessionId: 'sess-1'
  })
  await worker.emit('workspace.created', {
    workspaceId: 'wt-2',
    workspaceListId: 'wt-2',
    kind: 'worktree',
    path: '/repos/acme/.worktrees/wt-2',
    branch: 'feat/new'
  })

  assert.equal(pushed.length, 6)
  assert.deepEqual(
    pushed.filter((p) => p.sock === '/tmp/orca-ext.sock').map((p) => (p.event as { type: string }).type),
    ['workspace.changed', 'agent.status.changed', 'workspace.created']
  )
  assert.deepEqual(
    pushed.filter((p) => p.sock === socketPathFor('folder:bot-alpha')).map((p) => (p.event as { type: string }).type),
    ['workspace.changed', 'agent.status.changed', 'workspace.created']
  )
  const agentEv = pushed.find((p) => (p.event as { type?: string }).type === 'agent.status.changed')
  assert.equal((agentEv?.event as { state?: string })?.state, 'blocked')
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('worker pushes diffed workspace.status.snapshot over RPC using in-process workspace.list', async () => {
  const pushed: {
    sock: string
    event: { type: string; statuses?: { id: string; state: string; unread: boolean; terminalCount: number }[] }
  }[] = []
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: { ...SETTINGS, externalSocket: '/tmp/orca-ext.sock' },
    results: {
      'statusBar.update': { ok: true },
      'workspace.list': {
        workspaces: [
          {
            id: 'wt-1',
            kind: 'worktree',
            name: 'feat-a',
            path: '/repos/acme/feat-a',
            branch: 'feat/a',
            hostId: 'local',
            status: { state: 'working', unread: true, terminalCount: 2, lastActivityAt: 999 }
          },
          {
            id: 'wt-2',
            kind: 'worktree',
            name: 'feat-b',
            path: '/repos/acme/feat-b',
            branch: 'feat/b',
            hostId: 'local',
            status: { state: 'permission', unread: false, terminalCount: 1, lastActivityAt: 888 }
          }
        ],
        truncated: false
      }
    }
  })

  const deps = makeDeps({
    socketExists: (s) => s === '/tmp/orca-ext.sock',
    rpcPushEvent: async (sock, event) => {
      pushed.push({ sock, event: event as (typeof pushed)[number]['event'] })
      return { ok: true, status: 'ok' }
    }
  })

  const worker = await mountWorker({ default: createWorker(deps) }, { host })
  await worker.emit('agent.status.changed', {
    workspaceId: 'wt-1',
    paneKey: 'p1',
    state: 'working',
    receivedAt: 1000
  })

  const snapshots = pushed.filter((p) => p.event.type === 'workspace.status.snapshot')
  // Deduped: initial workspace.changed pushed once, unchanged agent.status.changed did not push a duplicate
  assert.equal(snapshots.length, 1)
  assert.equal(snapshots[0]?.event.statuses?.length, 2)
  assert.equal(snapshots[0]?.event.statuses?.[0]?.id, 'wt-1')
  assert.equal(snapshots[0]?.event.statuses?.[0]?.state, 'working')
  assert.equal(snapshots[0]?.event.statuses?.[0]?.unread, true)
  assert.equal(snapshots[0]?.event.statuses?.[1]?.id, 'wt-2')
  assert.equal(snapshots[0]?.event.statuses?.[1]?.state, 'permission')
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('worker aggregates agent.listSessions token usage and pushes diffed agent.usage.snapshot', async () => {
  const pushed: {
    sock: string
    event: {
      type: string
      usage?: { agent: string; totalTokens: number; messageCount: number; sessionCount: number; runningCount: number }[]
    }
  }[] = []
  const host = mockHost({
    capabilities: CAPABILITIES,
    settings: { ...SETTINGS, externalSocket: '/tmp/orca-ext.sock' },
    results: {
      'statusBar.update': { ok: true },
      'agent.listSessions': {
        sessions: [
          {
            sessionId: 's1',
            agent: 'claude',
            title: 'Task 1',
            workspaceId: 'wt-1',
            hostId: 'local',
            branch: 'main',
            createdAt: 100,
            updatedAt: 200,
            messageCount: 12,
            totalTokens: 50000,
            running: true
          },
          {
            sessionId: 's2',
            agent: 'claude',
            title: 'Task 2',
            workspaceId: 'wt-2',
            hostId: 'local',
            branch: 'feat',
            createdAt: 100,
            updatedAt: 300,
            messageCount: 8,
            totalTokens: 30000,
            running: false
          },
          {
            sessionId: 's3',
            agent: 'codex',
            title: 'Task 3',
            workspaceId: 'wt-3',
            hostId: 'local',
            branch: 'fix',
            createdAt: 100,
            updatedAt: 400,
            messageCount: 5,
            totalTokens: 15000,
            running: false
          }
        ],
        truncated: false
      }
    }
  })

  const deps = makeDeps({
    socketExists: (s) => s === '/tmp/orca-ext.sock',
    rpcPushEvent: async (sock, event) => {
      pushed.push({ sock, event: event as (typeof pushed)[number]['event'] })
      return { ok: true, status: 'ok' }
    }
  })

  const worker = await mountWorker({ default: createWorker(deps) }, { host })
  await worker.emit('agent.status.changed', {
    workspaceId: 'wt-1',
    paneKey: 'p1',
    state: 'working',
    receivedAt: 1000
  })

  const usageSnaps = pushed.filter((p) => p.event.type === 'agent.usage.snapshot')
  assert.equal(usageSnaps.length, 1)
  assert.deepEqual(usageSnaps[0]?.event.usage, [
    { agent: 'claude', totalTokens: 80000, messageCount: 20, sessionCount: 2, runningCount: 1 },
    { agent: 'codex', totalTokens: 15000, messageCount: 5, sessionCount: 1, runningCount: 0 }
  ])
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})
