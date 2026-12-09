import { assert, mockHost, mount, test } from 'orca/testing'
import * as panel from './panel'
import type { NvimSessionsSnapshot } from './protocol'

const SNAPSHOT: NvimSessionsSnapshot = {
  activeWorkspaceId: 'folder:bot-pm',
  sessions: [
    {
      workspaceId: 'folder:bot-pm',
      name: 'data-pm',
      project: 'Bots',
      branch: '',
      kind: 'folder',
      terminalId: 't-nvim-pm',
      terminalTitle: 'nvim',
      running: true,
      socketActive: true,
      isCurrent: true,
      lastActivityAt: 2000
    },
    {
      workspaceId: 'wt-api',
      name: 'feat-auth',
      project: 'backend-api',
      branch: 'feat/auth',
      kind: 'worktree',
      terminalId: 't-nvim-api',
      terminalTitle: 'nvim',
      running: true,
      socketActive: true,
      isCurrent: false,
      lastActivityAt: 1500
    },
    {
      workspaceId: 'wt-web',
      name: 'fix-nav',
      project: 'web-app',
      branch: 'fix/nav',
      kind: 'worktree',
      terminalId: null,
      terminalTitle: null,
      running: false,
      socketActive: false,
      isCurrent: false,
      lastActivityAt: 1000
    }
  ]
}

test('panel lists running Neovim sessions, filters by query, and focuses another tree on press', async () => {
  const focused: { workspaceId: string; terminalId?: string | null }[] = []
  const host = mockHost({
    requests: {
      'nvim.list': () => SNAPSHOT,
      'nvim.focus': (input) => {
        focused.push(input)
        return { ok: true, message: 'Focused nvim' }
      }
    }
  })

  const view = await mount(panel, { host })

  assert.ok(view.find({ text: /2 running/ }))
  assert.ok(view.find({ label: 'data-pm (current)' }))
  assert.ok(view.find({ label: 'feat-auth' }))
  assert.equal(view.find({ label: 'fix-nav' }), null)

  // Jump directly to another program tree's running nvim
  await view.press({ label: 'feat-auth' })
  assert.deepEqual(focused, [{ workspaceId: 'wt-api', terminalId: 't-nvim-api' }])

  // Filter narrows visible running sessions
  await view.type({ label: 'Filter workspaces' }, 'backend')
  assert.equal(view.find({ label: 'data-pm (current)' }), null)
  assert.ok(view.find({ label: 'feat-auth' }))

  // Clear filter and expand inactive workspaces to launch nvim in another tree
  await view.type({ label: 'Filter workspaces' }, '', { replace: true })
  await view.press({ text: /All workspaces \(1\)/ })
  assert.ok(view.find({ label: 'fix-nav' }))
  await view.press({ label: 'fix-nav' })
  assert.deepEqual(focused.at(-1), { workspaceId: 'wt-web', terminalId: null })

  // Live worker push updates badge count
  await view.post('nvim.changed', {
    activeWorkspaceId: 'wt-web',
    sessions: SNAPSHOT.sessions.map((s) =>
      s.workspaceId === 'wt-web' ? { ...s, running: true, terminalId: 't-nvim-web', isCurrent: true } : { ...s, isCurrent: false }
    )
  })
  assert.ok(view.find({ text: /3 running/ }))

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
  await view.unmount()
})

test('panel shows empty state when no Neovim instances are running', async () => {
  const host = mockHost({
    requests: {
      'nvim.list': () => ({ activeWorkspaceId: null, sessions: [] })
    }
  })

  const view = await mount(panel, { host })
  assert.ok(view.find({ text: /No running Neovim instances/ }))
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
  await view.unmount()
})
