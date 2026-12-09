import { execFile } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, unlinkSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import type { OrcaWorkerApi } from 'orca/worker'

const STORAGE_KEY = 'nvimTerminals'
const STATUS_BAR_ID = 'nvim'
const ORCA_BIN_FALLBACK = '/Applications/Orca.app/Contents/Resources/bin/orca'
const NVIM_BIN_FALLBACK = '/opt/homebrew/bin/nvim'

type TerminalEntry = { id: string; title?: string }
type WorkspaceContext = {
  workspaceId?: string
  branch: string
  displayName: string
  terminals: TerminalEntry[]
} | null

type TerminalMap = Record<string, string>

type PluginConfig = {
  command: string
  tabTitle: string
  singlePerTree: boolean
  autoOpen: boolean
}

type PsWorkspace = {
  worktreeId?: string
  id?: string
  path?: string
  parentWorktreeId?: string | null
  workspaceLineage?: { parentWorkspaceKey?: string | null } | null
  parent?: { selector?: string | null } | null
}

type TreeResolution = {
  rootId: string
  targetPath: string | null
}

export type RuntimeDeps = {
  resolveTree: (workspaceId: string) => Promise<TreeResolution>
  rpcOpenPath: (socketPath: string, targetPath: string) => Promise<boolean>
  cleanupStaleSocket: (socketPath: string) => void
  socketExists: (socketPath: string) => boolean
}

function normalizeMap(raw: unknown): TerminalMap {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {}
  const out: TerminalMap = {}
  for (const [k, v] of Object.entries(raw)) {
    if (typeof v === 'string' && v.length > 0) out[k] = v
  }
  return out
}

function matchesNvimTitle(title: string | undefined, tabTitle: string): boolean {
  if (!title) return false
  const clean = title.trim().toLowerCase()
  const target = tabTitle.trim().toLowerCase()
  if (target.length > 0 && clean === target) return true
  return /\b(nvim|neovim)\b/i.test(clean)
}

export function findNvimTerminal(
  terminals: readonly TerminalEntry[],
  rememberedId: string | undefined,
  tabTitle: string
): TerminalEntry | null {
  if (rememberedId) {
    const byId = terminals.find((t) => t.id === rememberedId)
    if (byId) return byId
  }
  return terminals.find((t) => matchesNvimTitle(t.title, tabTitle)) ?? null
}

export function socketPathFor(workspaceId: string): string {
  const digest = createHash('sha256').update(workspaceId).digest('hex').slice(0, 12)
  return join(tmpdir(), `orca-nvim-${digest}.sock`)
}

export function buildLaunchCommand(baseCommand: string, socketPath: string): string {
  if (baseCommand.includes('--listen')) return baseCommand
  const escaped = socketPath.replace(/'/g, "'\\''")
  return `${baseCommand} --listen '${escaped}'`
}

function parentIdOf(wt: PsWorkspace): string | null {
  if (typeof wt.parentWorktreeId === 'string' && wt.parentWorktreeId.length > 0) {
    return wt.parentWorktreeId.replace(/^worktree:/, '')
  }
  const lineageParent = wt.workspaceLineage?.parentWorkspaceKey
  if (typeof lineageParent === 'string' && lineageParent.length > 0) {
    return lineageParent.replace(/^worktree:/, '')
  }
  const sel = wt.parent?.selector
  if (typeof sel === 'string' && sel.length > 0) {
    return sel.replace(/^id:/, '').replace(/^worktree:/, '')
  }
  return null
}

export function resolveTreeFromPs(worktrees: readonly PsWorkspace[], workspaceId: string): TreeResolution {
  const byId = new Map<string, PsWorkspace>()
  for (const wt of worktrees) {
    const id = wt.worktreeId || wt.id
    if (id) byId.set(id, wt)
  }
  const current = byId.get(workspaceId)
  if (!current) return { rootId: workspaceId, targetPath: null }

  let rootId = workspaceId
  const visited = new Set<string>([rootId])
  while (true) {
    const cur = byId.get(rootId)
    if (!cur) break
    const pid = parentIdOf(cur)
    if (!pid || !byId.has(pid) || visited.has(pid)) break
    visited.add(pid)
    rootId = pid
  }
  return {
    rootId,
    targetPath: typeof current.path === 'string' && current.path.length > 0 ? current.path : null
  }
}

function execFileAsync(bin: string, args: readonly string[], timeoutMs: number): Promise<string> {
  return new Promise((resolve, reject) => {
    execFile(bin, [...args], { timeout: timeoutMs, maxBuffer: 8 * 1024 * 1024 }, (err, stdout) => {
      if (err) reject(err)
      else resolve(stdout)
    })
  })
}

function resolveBin(name: string, fallback: string): string {
  if (existsSync(fallback)) return fallback
  return name
}

function luaQuote(value: string): string {
  return `'${value.replace(/\\/g, '\\\\').replace(/'/g, "\\'")}'`
}

const defaultDeps: RuntimeDeps = {
  async resolveTree(workspaceId: string): Promise<TreeResolution> {
    try {
      const orcaBin = resolveBin('orca', ORCA_BIN_FALLBACK)
      const stdout = await execFileAsync(orcaBin, ['worktree', 'ps', '--limit', '500', '--json'], 2500)
      const parsed = JSON.parse(stdout) as { ok?: boolean; result?: { worktrees?: PsWorkspace[] } }
      const list = parsed.result?.worktrees
      if (!Array.isArray(list)) return { rootId: workspaceId, targetPath: null }
      return resolveTreeFromPs(list, workspaceId)
    } catch {
      return { rootId: workspaceId, targetPath: null }
    }
  },

  async rpcOpenPath(socketPath: string, targetPath: string): Promise<boolean> {
    if (!existsSync(socketPath)) return false
    const nvimBin = resolveBin('nvim', NVIM_BIN_FALLBACK)
    const expr = `luaeval('require("orca").open_path(_A)', ${luaQuote(targetPath)})`
    try {
      await execFileAsync(nvimBin, ['--server', socketPath, '--remote-expr', expr], 2500)
      return true
    } catch {
      // If nvim is mid-prompt or insert mode, escape to normal mode and retry once (herdr-nvim pattern).
      try {
        await execFileAsync(nvimBin, ['--server', socketPath, '--remote-send', '<C-\\><C-n>'], 1500)
        await execFileAsync(nvimBin, ['--server', socketPath, '--remote-expr', expr], 2500)
        return true
      } catch {
        return false
      }
    }
  },

  cleanupStaleSocket(socketPath: string): void {
    try {
      if (existsSync(socketPath)) unlinkSync(socketPath)
    } catch {
      // Ignore cleanup errors
    }
  },

  socketExists(socketPath: string): boolean {
    return existsSync(socketPath)
  }
}

export function createWorker(deps: RuntimeDeps = defaultDeps) {
  return function activate(orca: OrcaWorkerApi): void {
    const autoOpening = new Set<string>()

    async function readConfig(): Promise<PluginConfig> {
      const [rawCommand, rawTitle, rawSinglePerTree, rawAutoOpen] = await Promise.all([
        orca.settings.get('command'),
        orca.settings.get('tabTitle'),
        orca.settings.get('singlePerTree'),
        orca.settings.get('autoOpen')
      ])
      const command = typeof rawCommand === 'string' && rawCommand.trim() ? rawCommand.trim() : 'nvim'
      const tabTitle = typeof rawTitle === 'string' && rawTitle.trim() ? rawTitle.trim() : 'nvim'
      const singlePerTree = rawSinglePerTree !== false
      const autoOpen = rawAutoOpen === true
      return { command, tabTitle, singlePerTree, autoOpen }
    }

    async function readMap(): Promise<TerminalMap> {
      const raw = await orca.storage.get(STORAGE_KEY)
      return normalizeMap(raw)
    }

    async function saveTerminalId(workspaceId: string, terminalId: string): Promise<void> {
      const map = await readMap()
      if (map[workspaceId] === terminalId) return
      await orca.storage.set(STORAGE_KEY, { ...map, [workspaceId]: terminalId })
    }

    async function clearTerminalId(workspaceId: string): Promise<void> {
      const map = await readMap()
      if (!(workspaceId in map)) return
      const next = { ...map }
      delete next[workspaceId]
      await orca.storage.set(STORAGE_KEY, next)
    }

    async function syncStatusBar(context: WorkspaceContext, hasNvim: boolean, tabTitle: string): Promise<void> {
      if (!context?.workspaceId) {
        await orca.host.call('statusBar.update', { id: STATUS_BAR_ID, visible: false })
        return
      }
      const label = context.displayName || context.branch || 'workspace'
      await orca.host.call('statusBar.update', {
        id: STATUS_BAR_ID,
        text: tabTitle,
        icon: 'code',
        tone: hasNvim ? 'accent' : 'neutral',
        tooltip: hasNvim
          ? `Focus ${tabTitle} in ${label} (Cmd+Opt+V)`
          : `Open ${tabTitle} in ${label} (Cmd+Opt+V)`,
        visible: true
      })
    }

    async function getWorkspaceTerminals(
      workspaceId: string,
      fallbackContext: NonNullable<WorkspaceContext>
    ): Promise<readonly TerminalEntry[]> {
      if (workspaceId === fallbackContext.workspaceId) {
        return fallbackContext.terminals
      }
      try {
        const res = await orca.host.call('terminal.list', { workspaceId })
        return res.terminals
      } catch {
        return []
      }
    }

    async function waitAndRpcOpen(socketPath: string, targetPath: string): Promise<void> {
      for (let attempt = 0; attempt < 12; attempt++) {
        if (deps.socketExists(socketPath)) {
          const ok = await deps.rpcOpenPath(socketPath, targetPath)
          if (ok) return
        }
        await new Promise((r) => setTimeout(r, 300))
      }
    }

    async function ensureNvimTerminal(
      hostWorkspaceId: string,
      terminals: readonly TerminalEntry[],
      config: PluginConfig
    ): Promise<{ terminalId: string; created: boolean; socketPath: string }> {
      const map = await readMap()
      const socketPath = socketPathFor(hostWorkspaceId)
      const existing = findNvimTerminal(terminals, map[hostWorkspaceId], config.tabTitle)
      if (existing) {
        await saveTerminalId(hostWorkspaceId, existing.id)
        return { terminalId: existing.id, created: false, socketPath }
      }
      deps.cleanupStaleSocket(socketPath)
      const launchCommand = buildLaunchCommand(config.command, socketPath)
      const created = await orca.host.call('terminal.create', {
        workspaceId: hostWorkspaceId,
        title: config.tabTitle,
        command: launchCommand
      })
      await saveTerminalId(hostWorkspaceId, created.terminalId)
      return { terminalId: created.terminalId, created: true, socketPath }
    }

    orca.commands.register('open', async () => {
      const context = await orca.host.call('workspace.readContext')
      if (!context?.workspaceId) return 'No active workspace'

      const config = await readConfig()
      const activeId = context.workspaceId
      const resolved = config.singlePerTree
        ? await deps.resolveTree(activeId)
        : { rootId: activeId, targetPath: null }
      const hostId = resolved.rootId
      const terminals = await getWorkspaceTerminals(hostId, context)

      const { terminalId, created, socketPath } = await ensureNvimTerminal(hostId, terminals, config)
      await orca.host.call('terminal.focus', { terminalId })
      await syncStatusBar(context, true, config.tabTitle)

      if (hostId !== activeId && resolved.targetPath) {
        if (created) {
          void waitAndRpcOpen(socketPath, resolved.targetPath)
        } else {
          void deps.rpcOpenPath(socketPath, resolved.targetPath)
        }
      }

      return created ? `Opened ${config.tabTitle}` : `Focused ${config.tabTitle}`
    })

    orca.commands.register('focusOther', async () => {
      const context = await orca.host.call('workspace.readContext')
      if (!context?.workspaceId) return 'No active workspace'

      const config = await readConfig()
      const map = await readMap()
      const nvimTerm = findNvimTerminal(context.terminals, map[context.workspaceId], config.tabTitle)
      const other = context.terminals.find((t) => t.id !== nvimTerm?.id)
      if (!other) return 'No other terminal in this workspace'

      await orca.host.call('terminal.focus', { terminalId: other.id })
      return `Focused ${other.title || 'terminal'}`
    })

    orca.commands.register('restart', async () => {
      const context = await orca.host.call('workspace.readContext')
      if (!context?.workspaceId) return 'No active workspace'

      const config = await readConfig()
      const activeId = context.workspaceId
      const resolved = config.singlePerTree
        ? await deps.resolveTree(activeId)
        : { rootId: activeId, targetPath: null }
      const hostId = resolved.rootId
      const terminals = await getWorkspaceTerminals(hostId, context)

      const map = await readMap()
      const existing = findNvimTerminal(terminals, map[hostId], config.tabTitle)
      if (existing) {
        await orca.host.call('terminal.close', { terminalId: existing.id })
      }
      await clearTerminalId(hostId)

      const socketPath = socketPathFor(hostId)
      deps.cleanupStaleSocket(socketPath)
      const created = await orca.host.call('terminal.create', {
        workspaceId: hostId,
        title: config.tabTitle,
        command: buildLaunchCommand(config.command, socketPath)
      })
      await saveTerminalId(hostId, created.terminalId)
      await orca.host.call('terminal.focus', { terminalId: created.terminalId })
      await syncStatusBar(context, true, config.tabTitle)
      return `Restarted ${config.tabTitle}`
    })

    orca.events.on('workspace.changed', async ({ context }) => {
      const config = await readConfig()
      if (!context?.workspaceId) {
        await syncStatusBar(null, false, config.tabTitle)
        return
      }
      const workspaceId = context.workspaceId
      const map = await readMap()
      const existing = findNvimTerminal(context.terminals, map[workspaceId], config.tabTitle)

      if (existing) {
        await saveTerminalId(workspaceId, existing.id)
        await syncStatusBar(context, true, config.tabTitle)
        return
      }

      if (map[workspaceId]) {
        await clearTerminalId(workspaceId)
      }

      if (config.autoOpen && !autoOpening.has(workspaceId)) {
        autoOpening.add(workspaceId)
        try {
          const socketPath = socketPathFor(workspaceId)
          deps.cleanupStaleSocket(socketPath)
          const created = await orca.host.call('terminal.create', {
            workspaceId,
            title: config.tabTitle,
            command: buildLaunchCommand(config.command, socketPath)
          })
          await saveTerminalId(workspaceId, created.terminalId)
          await syncStatusBar(context, true, config.tabTitle)
          return
        } catch (err) {
          orca.log(`autoOpen failed for ${workspaceId}: ${err instanceof Error ? err.message : String(err)}`)
        } finally {
          autoOpening.delete(workspaceId)
        }
      }

      await syncStatusBar(context, false, config.tabTitle)
    })

    orca.events.on('workspace.removed', async ({ workspaceId, workspaceListId }) => {
      await clearTerminalId(workspaceId)
      deps.cleanupStaleSocket(socketPathFor(workspaceId))
      if (workspaceListId && workspaceListId !== workspaceId) {
        await clearTerminalId(workspaceListId)
        deps.cleanupStaleSocket(socketPathFor(workspaceListId))
      }
    })
  }
}

export default createWorker()
