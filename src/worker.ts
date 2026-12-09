import { execFile } from 'node:child_process'
import { createHash } from 'node:crypto'
import { accessSync, constants, existsSync, unlinkSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { delimiter, join } from 'node:path'
import type { OrcaWorkerApi } from 'orca/worker'
import {
  rpcHasModifiedBuffers as rpcHasModifiedBuffersDirect,
  rpcOpenPath as rpcOpenPathDirect,
  rpcPing as rpcPingDirect,
  rpcPushEvent as rpcPushEventDirect,
  type AgentUsageEntry,
  type OrcaPushEvent,
  type RpcOpenResult,
  type WorkspaceStatusEntry
} from './nvim-rpc'
import type { NvimSessionItem, NvimSessionsSnapshot } from './protocol'

export type { OrcaPushEvent, RpcOpenResult }

const STORAGE_KEY = 'nvimTerminals'
const STATUS_BAR_ID = 'nvim'
const PANEL_ID = 'switcher'
const ORCA_BIN_FALLBACK = '/Applications/Orca.app/Contents/Resources/bin/orca'
const SHORTCUT_HINT = process.platform === 'darwin' ? 'Cmd+Opt+V' : 'Ctrl+Alt+V'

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
  externalSocket: string
  externalApp: string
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
  rpcOpenPath: (socketPath: string, targetPath: string) => Promise<RpcOpenResult>
  rpcHasModifiedBuffers: (socketPath: string) => Promise<boolean>
  rpcPing: (socketPath: string) => Promise<boolean>
  rpcPushEvent: (socketPath: string, event: OrcaPushEvent) => Promise<RpcOpenResult>
  cleanupStaleSocket: (socketPath: string) => void
  socketExists: (socketPath: string) => boolean
  openPanel: (panelId: string) => Promise<boolean>
  focusExternalApp: (appName: string) => Promise<boolean>
}

function normalizeMap(raw: unknown): TerminalMap {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {}
  const out: TerminalMap = {}
  for (const [k, v] of Object.entries(raw)) {
    if (typeof v === 'string' && v.length > 0) out[k] = v
  }
  return out
}

/** Exact title match only — never substring-match agent tabs like "orca-neovim review". */
function matchesExactNvimTitle(title: string | undefined, tabTitle: string): boolean {
  if (!title) return false
  const clean = title.trim().toLowerCase()
  const target = tabTitle.trim().toLowerCase()
  return target.length > 0 && clean === target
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
  return terminals.find((t) => matchesExactNvimTitle(t.title, tabTitle)) ?? null
}

export function socketDir(): string {
  const xdg = process.env.XDG_RUNTIME_DIR
  if (typeof xdg === 'string' && xdg.length > 0 && existsSync(xdg)) {
    return xdg
  }
  return tmpdir()
}

export function socketPathFor(workspaceId: string): string {
  const digest = createHash('sha256').update(workspaceId).digest('hex').slice(0, 12)
  return join(socketDir(), `orca-nvim-${digest}.sock`)
}

export function buildLaunchCommand(baseCommand: string, socketPath: string): string {
  if (baseCommand.includes('--listen')) return baseCommand
  const escaped = socketPath.replace(/'/g, "'\\''")
  return `${baseCommand} --listen '${escaped}'`
}

/**
 * Quote a value as a Vimscript single-quoted literal (`'...'`).
 * In Vimscript, single-quoted strings have no backslash escapes and no expression
 * evaluation: the only special sequence is `''` for a literal single quote.
 */
export function vimSingleQuote(value: string): string {
  return `'${value.replace(/'/g, "''")}'`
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

function isExecutable(filePath: string): boolean {
  try {
    accessSync(filePath, constants.X_OK)
    return true
  } catch {
    return false
  }
}

/** Prefer executables on PATH first (Linux/macOS/Nix/Homebrew), falling back to default macOS paths. */
export function resolveBin(name: string, fallback: string): string {
  const pathEnv = process.env.PATH || ''
  for (const dir of pathEnv.split(delimiter)) {
    if (!dir) continue
    const candidate = join(dir, name)
    if (isExecutable(candidate)) return candidate
  }
  if (fallback && existsSync(fallback)) return fallback
  return name
}

export const rpcOpenPathReal = rpcOpenPathDirect
export const rpcHasModifiedBuffersReal = rpcHasModifiedBuffersDirect
export const rpcPingReal = rpcPingDirect
export const rpcPushEventReal = rpcPushEventDirect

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

  rpcOpenPath: rpcOpenPathDirect,
  rpcHasModifiedBuffers: rpcHasModifiedBuffersDirect,
  rpcPing: rpcPingDirect,
  rpcPushEvent: rpcPushEventDirect,

  cleanupStaleSocket(socketPath: string): void {
    try {
      if (existsSync(socketPath)) unlinkSync(socketPath)
    } catch {
      // Ignore cleanup errors
    }
  },

  socketExists(socketPath: string): boolean {
    return existsSync(socketPath)
  },

  async openPanel(panelId: string): Promise<boolean> {
    try {
      const orcaBin = resolveBin('orca', ORCA_BIN_FALLBACK)
      let pluginKey = 'local.neovim'
      try {
        const listOut = await execFileAsync(orcaBin, ['plugin', 'list', '--json'], 2000)
        const parsed = JSON.parse(listOut) as {
          result?: { plugins?: { pluginKey?: string; enabled?: boolean }[] }
        }
        const match = parsed.result?.plugins?.find(
          (p) => typeof p.pluginKey === 'string' && p.pluginKey.endsWith('.neovim') && p.enabled !== false
        )
        if (match?.pluginKey) pluginKey = match.pluginKey
      } catch {
        // Fallback to local.neovim
      }
      await execFileAsync(orcaBin, ['plugin', 'open', pluginKey, '--panel', panelId, '--json'], 2500)
      return true
    } catch {
      return false
    }
  },

  async focusExternalApp(appName: string): Promise<boolean> {
    const clean = appName.trim()
    if (!clean || process.platform !== 'darwin') return false
    try {
      await execFileAsync('/usr/bin/open', ['-a', clean], 2000)
      return true
    } catch {
      return false
    }
  }
}

export function createWorker(deps: RuntimeDeps = defaultDeps) {
  return function activate(orca: OrcaWorkerApi): void {
    const autoOpening = new Set<string>()
    const lastOriginByHost = new Map<string, { workspaceId: string; terminalId: string; title?: string }>()
    let storageQueue: Promise<unknown> = Promise.resolve()
    let panelSeen = false
    let lastCycledWorkspaceId: string | null = null

    function serializeStorage<T>(fn: () => Promise<T>): Promise<T> {
      const next = storageQueue.then(fn, fn)
      storageQueue = next.then(
        () => undefined,
        () => undefined
      )
      return next
    }

    async function readConfig(): Promise<PluginConfig> {
      const [rawCommand, rawTitle, rawSinglePerTree, rawAutoOpen, rawExternalSocket, rawExternalApp] =
        await Promise.all([
          orca.settings.get('command'),
          orca.settings.get('tabTitle'),
          orca.settings.get('singlePerTree'),
          orca.settings.get('autoOpen'),
          orca.settings.get('externalSocket'),
          orca.settings.get('externalApp')
        ])
      const command = typeof rawCommand === 'string' && rawCommand.trim() ? rawCommand.trim() : 'nvim'
      const tabTitle = typeof rawTitle === 'string' && rawTitle.trim() ? rawTitle.trim() : 'nvim'
      const singlePerTree = rawSinglePerTree !== false
      const autoOpen = rawAutoOpen === true
      const externalSocket = typeof rawExternalSocket === 'string' ? rawExternalSocket.trim() : ''
      const externalApp = typeof rawExternalApp === 'string' ? rawExternalApp.trim() : ''
      return { command, tabTitle, singlePerTree, autoOpen, externalSocket, externalApp }
    }

    async function readMap(): Promise<TerminalMap> {
      const raw = await orca.storage.get(STORAGE_KEY)
      return normalizeMap(raw)
    }

    function saveTerminalId(workspaceId: string, terminalId: string): Promise<void> {
      return serializeStorage(async () => {
        const map = await readMap()
        if (map[workspaceId] === terminalId) return
        await orca.storage.set(STORAGE_KEY, { ...map, [workspaceId]: terminalId })
      })
    }

    function clearTerminalId(workspaceId: string): Promise<void> {
      return serializeStorage(async () => {
        const map = await readMap()
        if (!(workspaceId in map)) return
        const next = { ...map }
        delete next[workspaceId]
        await orca.storage.set(STORAGE_KEY, next)
      })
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
          ? `Focus ${tabTitle} in ${label} (${SHORTCUT_HINT})`
          : `Open ${tabTitle} in ${label} (${SHORTCUT_HINT})`,
        visible: true
      })
    }

    async function getWorkspaceTerminals(
      workspaceId: string,
      fallbackContext: WorkspaceContext
    ): Promise<readonly TerminalEntry[]> {
      if (fallbackContext && workspaceId === fallbackContext.workspaceId) {
        return fallbackContext.terminals
      }
      try {
        const res = await orca.host.call('terminal.list', { workspaceId })
        return res?.terminals ?? []
      } catch {
        return []
      }
    }

    async function waitAndRpcOpen(socketPath: string, targetPath: string): Promise<boolean> {
      for (let attempt = 0; attempt < 15; attempt++) {
        if (deps.socketExists(socketPath)) {
          const res = await deps.rpcOpenPath(socketPath, targetPath)
          if (res.ok) return true
          if (res.status === 'failed') {
            orca.log(`RPC open_path failed for ${targetPath}: ${res.error ?? 'unknown'}`)
            return false
          }
        }
        await new Promise((r) => setTimeout(r, 200))
      }
      orca.log(`RPC open_path timed out waiting for socket ${socketPath} (${targetPath})`)
      return false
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

    async function collectNvimSessions(config: PluginConfig): Promise<NvimSessionsSnapshot> {
      const [context, listRes, map] = await Promise.all([
        orca.host.call('workspace.readContext').catch(() => null),
        orca.host.call('workspace.list', { includeStatus: true }).catch(() => ({ workspaces: [], truncated: false })),
        readMap()
      ])
      const activeId = context?.workspaceId ?? null
      const workspaces = Array.isArray(listRes?.workspaces) ? listRes.workspaces : []

      const sessions: NvimSessionItem[] = await Promise.all(
        workspaces.map(async (ws) => {
          const remembered = map[ws.id]
          const shouldCheckTerms =
            ws.id === activeId ||
            Boolean(remembered) ||
            (ws.status?.terminalCount ?? 0) > 0 ||
            deps.socketExists(socketPathFor(ws.id))
          const terminals = shouldCheckTerms ? await getWorkspaceTerminals(ws.id, context) : []
          const existing = findNvimTerminal(terminals, remembered, config.tabTitle)
          const sock = socketPathFor(ws.id)
          const socketActive = existing !== null && deps.socketExists(sock) ? await deps.rpcPing(sock) : false
          return {
            workspaceId: ws.id,
            name: ws.name || ws.id,
            project: ws.project || (ws.kind === 'folder' ? 'Bot / Folder' : 'Workspace'),
            branch: ws.branch ? ws.branch.replace(/^refs\/heads\//, '') : '',
            kind: ws.kind,
            terminalId: existing?.id ?? null,
            terminalTitle: existing?.title ?? null,
            running: existing !== null,
            socketActive,
            isCurrent: ws.id === activeId,
            lastActivityAt: ws.status?.lastActivityAt ?? null
          }
        })
      )

      if (config.externalSocket && deps.socketExists(config.externalSocket)) {
        const extAlive = await deps.rpcPing(config.externalSocket)
        if (extAlive) {
          sessions.unshift({
            workspaceId: activeId || 'external-nvim',
            name: config.externalApp ? `External (${config.externalApp})` : 'External Neovim',
            project: 'Standalone TUI',
            branch: config.externalSocket,
            kind: 'folder',
            terminalId: null,
            terminalTitle: config.tabTitle,
            running: true,
            socketActive: true,
            isCurrent: true,
            lastActivityAt: Date.now()
          })
        }
      }

      sessions.sort((a, b) => {
        if (a.running !== b.running) return a.running ? -1 : 1
        if (a.isCurrent !== b.isCurrent) return a.isCurrent ? -1 : 1
        const actA = a.lastActivityAt ?? 0
        const actB = b.lastActivityAt ?? 0
        if (actA !== actB) return actB - actA
        return a.name.localeCompare(b.name)
      })

      return { activeWorkspaceId: activeId, sessions }
    }

    async function broadcastSessions(config: PluginConfig): Promise<void> {
      if (!panelSeen) return
      try {
        const snapshot = await collectNvimSessions(config)
        orca.panels.post('nvim.changed', snapshot)
      } catch {
        // Ignore broadcast errors when no panel or host method unavailable
      }
    }

    async function collectNeovimSockets(config: PluginConfig): Promise<string[]> {
      const targets = new Set<string>()
      if (config.externalSocket && deps.socketExists(config.externalSocket)) {
        targets.add(config.externalSocket)
      }
      const map = await readMap()
      for (const wsId of Object.keys(map)) {
        const sock = socketPathFor(wsId)
        if (deps.socketExists(sock)) {
          targets.add(sock)
        }
      }
      return [...targets]
    }

    async function pushEventToNeovim(event: OrcaPushEvent, config: PluginConfig): Promise<void> {
      const targets = await collectNeovimSockets(config)
      if (targets.length === 0) return
      await Promise.all(
        targets.map(async (sock) => {
          try {
            const res = await deps.rpcPushEvent(sock, event)
            if (!res.ok && res.status !== 'refused') {
              orca.log(`RPC push ${event.type} to ${sock} ${res.status}: ${res.error ?? 'unknown'}`)
            }
          } catch (err) {
            orca.log(`RPC push ${event.type} to ${sock} failed: ${err instanceof Error ? err.message : String(err)}`)
          }
        })
      )
    }

    let lastStatusSnapshotSig = ''
    let statusSnapshotInFlight = false

    async function pushWorkspaceStatusSnapshot(config: PluginConfig, force = false): Promise<void> {
      if (statusSnapshotInFlight) return
      const targets = await collectNeovimSockets(config)
      if (targets.length === 0) return
      statusSnapshotInFlight = true
      try {
        const listRes = await orca.host.call('workspace.list', { includeStatus: true })
        const statuses: WorkspaceStatusEntry[] = []
        for (const ws of listRes?.workspaces ?? []) {
          if (!ws?.id || !ws.status) continue
          statuses.push({
            id: ws.id,
            state: ws.status.state,
            unread: ws.status.unread === true,
            terminalCount: typeof ws.status.terminalCount === 'number' ? ws.status.terminalCount : 0,
            lastActivityAt: typeof ws.status.lastActivityAt === 'number' ? ws.status.lastActivityAt : null
          })
        }
        if (statuses.length === 0) return
        statuses.sort((a, b) => a.id.localeCompare(b.id))
        const sig = statuses
          .map((s) => `${s.id}:${s.state}:${s.unread ? 1 : 0}:${s.terminalCount}:${s.lastActivityAt ?? 0}`)
          .join('|')
        if (!force && sig === lastStatusSnapshotSig) return
        lastStatusSnapshotSig = sig
        await pushEventToNeovim(
          {
            type: 'workspace.status.snapshot',
            statuses,
            receivedAt: Date.now()
          },
          config
        )
      } catch {
        // Host may not support includeStatus on older Orca versions
      } finally {
        statusSnapshotInFlight = false
      }
    }

    let lastUsageSnapshotSig = ''
    let usageSnapshotInFlight = false

    async function pushAgentUsageSnapshot(config: PluginConfig, force = false): Promise<void> {
      if (usageSnapshotInFlight) return
      if (!orca.grantedCapabilities.includes('history:read')) return
      const targets = await collectNeovimSockets(config)
      if (targets.length === 0) return
      usageSnapshotInFlight = true
      try {
        const res = await orca.host.call('agent.listSessions', { limit: 200 })
        const byAgent = new Map<string, AgentUsageEntry>()
        for (const s of res?.sessions ?? []) {
          const id = typeof s?.agent === 'string' && s.agent.length > 0 ? s.agent : null
          if (!id) continue
          const cur = byAgent.get(id) ?? {
            agent: id,
            totalTokens: 0,
            messageCount: 0,
            sessionCount: 0,
            runningCount: 0
          }
          cur.totalTokens += typeof s.totalTokens === 'number' && Number.isFinite(s.totalTokens) ? s.totalTokens : 0
          cur.messageCount += typeof s.messageCount === 'number' && Number.isFinite(s.messageCount) ? s.messageCount : 0
          cur.sessionCount += 1
          if (s.running) cur.runningCount += 1
          byAgent.set(id, cur)
        }
        const usage = [...byAgent.values()].sort((a, b) => b.totalTokens - a.totalTokens || a.agent.localeCompare(b.agent))
        if (usage.length === 0) return
        const sig = usage
          .map((u) => `${u.agent}:${u.totalTokens}:${u.messageCount}:${u.sessionCount}:${u.runningCount}`)
          .join('|')
        if (!force && sig === lastUsageSnapshotSig) return
        lastUsageSnapshotSig = sig
        await pushEventToNeovim(
          {
            type: 'agent.usage.snapshot',
            usage,
            receivedAt: Date.now()
          },
          config
        )
      } catch {
        // Host API < 1.9 or agent.listSessions unavailable
      } finally {
        usageSnapshotInFlight = false
      }
    }

    async function resolveWorkspacePath(workspaceId: string): Promise<string | null> {
      try {
        const listRes = await orca.host.call('workspace.list', { includeStatus: false })
        const found = listRes?.workspaces?.find((w) => w.id === workspaceId)
        if (found?.path) return found.path
      } catch {
        // Fallback to CLI tree resolution below
      }
      const resolved = await deps.resolveTree(workspaceId)
      return resolved.targetPath
    }

    async function openInExternalNvim(
      targetWorkspaceId: string,
      context: WorkspaceContext,
      config: PluginConfig
    ): Promise<string> {
      const targetPath = await resolveWorkspacePath(targetWorkspaceId)
      if (!targetPath) {
        return `Could not resolve filesystem path for workspace ${targetWorkspaceId}`
      }
      const rpc = await deps.rpcOpenPath(config.externalSocket, targetPath)
      if (context && context.workspaceId === targetWorkspaceId) {
        await syncStatusBar(context, rpc.ok, config.tabTitle)
      }
      if (!rpc.ok) {
        orca.log(`External nvim RPC (${rpc.status}) at ${config.externalSocket}: ${rpc.error ?? 'unknown'}`)
        if (rpc.status === 'refused') {
          return `External nvim not listening at ${config.externalSocket} — run: nvim --listen '${config.externalSocket}'`
        }
        return `External nvim RPC ${rpc.status}: ${rpc.error ?? 'tab switch failed'}`
      }
      if (config.externalApp) {
        await deps.focusExternalApp(config.externalApp)
      }
      return `Switched external ${config.tabTitle} tab`
    }

    async function openForWorkspace(
      targetWorkspaceId: string,
      context: WorkspaceContext,
      config: PluginConfig,
      explicitTerminalId?: string | null
    ): Promise<string> {
      if (config.externalSocket) {
        return openInExternalNvim(targetWorkspaceId, context, config)
      }

      if (explicitTerminalId) {
        await saveTerminalId(targetWorkspaceId, explicitTerminalId)
        await orca.host.call('terminal.focus', { terminalId: explicitTerminalId })
        if (context?.workspaceId === targetWorkspaceId) {
          await syncStatusBar(context, true, config.tabTitle)
        }
        return `Focused ${config.tabTitle}`
      }

      const resolved = config.singlePerTree
        ? await deps.resolveTree(targetWorkspaceId)
        : { rootId: targetWorkspaceId, targetPath: null }
      const hostId = resolved.rootId
      const terminals = await getWorkspaceTerminals(hostId, context)

      // Remember the origin child workspace's non-nvim terminal so focusOther can jump back.
      if (hostId !== targetWorkspaceId && context?.workspaceId === targetWorkspaceId) {
        const originTerm = context.terminals.find((t) => !matchesExactNvimTitle(t.title, config.tabTitle))
        if (originTerm) {
          lastOriginByHost.set(hostId, {
            workspaceId: targetWorkspaceId,
            terminalId: originTerm.id,
            title: originTerm.title
          })
        }
      }

      const { terminalId, created, socketPath } = await ensureNvimTerminal(hostId, terminals, config)
      await orca.host.call('terminal.focus', { terminalId })
      if (context && context.workspaceId === targetWorkspaceId) {
        await syncStatusBar(context, true, config.tabTitle)
      }

      if (hostId !== targetWorkspaceId && resolved.targetPath) {
        if (created) {
          void waitAndRpcOpen(socketPath, resolved.targetPath)
        } else {
          const rpc = await deps.rpcOpenPath(socketPath, resolved.targetPath)
          if (!rpc.ok) {
            orca.log(`RPC open_path (${rpc.status}) for ${resolved.targetPath}: ${rpc.error ?? 'unknown'}`)
            return `Focused ${config.tabTitle} (RPC ${rpc.status}: ${rpc.error ?? 'tab switch failed'})`
          }
        }
      }

      return created ? `Opened ${config.tabTitle}` : `Focused ${config.tabTitle}`
    }

    async function restartForWorkspace(
      targetWorkspaceId: string,
      context: WorkspaceContext,
      config: PluginConfig
    ): Promise<string> {
      const resolved = config.singlePerTree
        ? await deps.resolveTree(targetWorkspaceId)
        : { rootId: targetWorkspaceId, targetPath: null }
      const hostId = resolved.rootId
      const terminals = await getWorkspaceTerminals(hostId, context)

      const map = await readMap()
      const existing = findNvimTerminal(terminals, map[hostId], config.tabTitle)
      const socketPath = socketPathFor(hostId)

      if (existing && deps.socketExists(socketPath)) {
        const hasUnsaved = await deps.rpcHasModifiedBuffers(socketPath)
        if (hasUnsaved) {
          return `${config.tabTitle} has unsaved buffers — save before restarting`
        }
      }

      if (existing) {
        await orca.host.call('terminal.close', { terminalId: existing.id })
      }
      await clearTerminalId(hostId)

      deps.cleanupStaleSocket(socketPath)
      const created = await orca.host.call('terminal.create', {
        workspaceId: hostId,
        title: config.tabTitle,
        command: buildLaunchCommand(config.command, socketPath)
      })
      await saveTerminalId(hostId, created.terminalId)
      await orca.host.call('terminal.focus', { terminalId: created.terminalId })
      if (context && context.workspaceId === targetWorkspaceId) {
        await syncStatusBar(context, true, config.tabTitle)
      }
      return `Restarted ${config.tabTitle}`
    }

    // Panel request handlers
    orca.panels.handle('nvim.list', async () => {
      panelSeen = true
      const config = await readConfig()
      return collectNvimSessions(config)
    })

    orca.panels.handle('nvim.focus', async (input) => {
      panelSeen = true
      const config = await readConfig()
      const context = await orca.host.call('workspace.readContext').catch(() => null)
      const message = await openForWorkspace(input.workspaceId, context, config, input.terminalId)
      await broadcastSessions(config)
      return { ok: true, message }
    })

    orca.panels.handle('nvim.restart', async (input) => {
      panelSeen = true
      const config = await readConfig()
      const context = await orca.host.call('workspace.readContext').catch(() => null)
      const message = await restartForWorkspace(input.workspaceId, context, config)
      await broadcastSessions(config)
      return { ok: !message.includes('unsaved buffers'), message }
    })

    // Commands
    orca.commands.register('open', async () => {
      const context = await orca.host.call('workspace.readContext')
      if (!context?.workspaceId) return 'No active workspace'

      const config = await readConfig()
      const message = await openForWorkspace(context.workspaceId, context, config)
      await broadcastSessions(config)
      return message
    })

    orca.commands.register('focusOther', async () => {
      const context = await orca.host.call('workspace.readContext')
      if (!context?.workspaceId) return 'No active workspace'

      const config = await readConfig()
      const map = await readMap()
      const wsId = context.workspaceId

      // If we jumped here from a child worktree via singlePerTree, jump back to that child's terminal.
      const origin = lastOriginByHost.get(wsId)
      if (origin && origin.workspaceId !== wsId) {
        try {
          const originTerms = await getWorkspaceTerminals(origin.workspaceId, context)
          const stillAlive = originTerms.find((t) => t.id === origin.terminalId)
          if (stillAlive) {
            lastOriginByHost.delete(wsId)
            await orca.host.call('terminal.focus', { terminalId: stillAlive.id })
            return `Focused ${stillAlive.title || origin.title || 'terminal'}`
          }
        } catch {
          // Fall through to local workspace terminal
        }
        lastOriginByHost.delete(wsId)
      }

      const nvimTerm = findNvimTerminal(context.terminals, map[wsId], config.tabTitle)
      const other = context.terminals.find((t) => t.id !== nvimTerm?.id)
      if (!other) return 'No other terminal in this workspace'

      await orca.host.call('terminal.focus', { terminalId: other.id })
      return `Focused ${other.title || 'terminal'}`
    })

    orca.commands.register('restart', async () => {
      const context = await orca.host.call('workspace.readContext')
      if (!context?.workspaceId) return 'No active workspace'

      const config = await readConfig()
      const message = await restartForWorkspace(context.workspaceId, context, config)
      await broadcastSessions(config)
      return message
    })

    orca.commands.register('openSwitcher', async () => {
      const opened = await deps.openPanel(PANEL_ID)
      return opened ? 'Opened Neovim switcher panel' : 'Open the Neovim panel in Orca right sidebar'
    })

    orca.commands.register('focusNextTree', async () => {
      const config = await readConfig()
      const snapshot = await collectNvimSessions(config)
      // Deterministic ring order by workspaceId so cycling visits every running tree.
      const running = snapshot.sessions
        .filter((s) => s.running && s.terminalId)
        .sort((a, b) => a.workspaceId.localeCompare(b.workspaceId))
      if (running.length === 0) return 'No running Neovim instances across workspaces'

      const currentIdx = running.findIndex((s) => s.isCurrent)
      const anchorIdx =
        currentIdx >= 0
          ? currentIdx
          : lastCycledWorkspaceId
            ? running.findIndex((s) => s.workspaceId === lastCycledWorkspaceId)
            : -1
      const next = running[(anchorIdx + 1) % running.length]
      if (!next?.terminalId) return 'No running Neovim instances across workspaces'
      lastCycledWorkspaceId = next.workspaceId
      await orca.host.call('terminal.focus', { terminalId: next.terminalId })
      await broadcastSessions(config)
      return `Focused ${config.tabTitle} in ${next.name}`
    })

    // Events
    orca.events.on('agent.status.changed', async (evt) => {
      const config = await readConfig()
      await pushEventToNeovim(
        {
          type: 'agent.status.changed',
          workspaceId: evt.workspaceId,
          workspaceListId: evt.workspaceListId,
          paneKey: evt.paneKey,
          terminalId: evt.terminalId,
          title: evt.title,
          state: evt.state,
          receivedAt: evt.receivedAt,
          sessionId: evt.sessionId
        },
        config
      )
      await pushWorkspaceStatusSnapshot(config, false)
      await pushAgentUsageSnapshot(config, false)
    })

    orca.events.on('workspace.created', async (evt) => {
      const config = await readConfig()
      await pushEventToNeovim(
        {
          type: 'workspace.created',
          workspaceId: evt.workspaceId,
          workspaceListId: evt.workspaceListId,
          kind: evt.kind,
          path: evt.path,
          branch: evt.branch
        },
        config
      )
      await pushWorkspaceStatusSnapshot(config, true)
      await broadcastSessions(config)
    })

    orca.events.on('workspace.changed', async ({ context }) => {
      const config = await readConfig()
      await pushEventToNeovim(
        {
          type: 'workspace.changed',
          workspaceId: context?.workspaceId ?? null,
          displayName: context?.displayName ?? ''
        },
        config
      )
      await pushWorkspaceStatusSnapshot(config, false)
      void pushAgentUsageSnapshot(config, false)
      if (!context?.workspaceId) {
        await syncStatusBar(null, false, config.tabTitle)
        await broadcastSessions(config)
        return
      }
      const workspaceId = context.workspaceId
      if (config.externalSocket) {
        const live = deps.socketExists(config.externalSocket) && (await deps.rpcPing(config.externalSocket))
        await syncStatusBar(context, live, config.tabTitle)
        await broadcastSessions(config)
        return
      }

      const resolved = config.singlePerTree
        ? await deps.resolveTree(workspaceId)
        : { rootId: workspaceId, targetPath: null }
      const hostId = resolved.rootId
      const hostTerminals = await getWorkspaceTerminals(hostId, context)
      const map = await readMap()
      const existing = findNvimTerminal(hostTerminals, map[hostId], config.tabTitle)

      if (existing) {
        await saveTerminalId(hostId, existing.id)
        await syncStatusBar(context, true, config.tabTitle)
        await broadcastSessions(config)
        return
      }

      if (map[hostId]) {
        await clearTerminalId(hostId)
      }

      if (config.autoOpen && !autoOpening.has(hostId)) {
        autoOpening.add(hostId)
        try {
          const socketPath = socketPathFor(hostId)
          deps.cleanupStaleSocket(socketPath)
          const created = await orca.host.call('terminal.create', {
            workspaceId: hostId,
            title: config.tabTitle,
            command: buildLaunchCommand(config.command, socketPath)
          })
          await saveTerminalId(hostId, created.terminalId)
          await syncStatusBar(context, true, config.tabTitle)
          await broadcastSessions(config)
          return
        } catch (err) {
          orca.log(`autoOpen failed for ${hostId}: ${err instanceof Error ? err.message : String(err)}`)
        } finally {
          autoOpening.delete(hostId)
        }
      }

      await syncStatusBar(context, false, config.tabTitle)
      await broadcastSessions(config)
    })

    orca.events.on('workspace.removed', async ({ workspaceId, workspaceListId, kind, path }) => {
      lastOriginByHost.delete(workspaceId)
      await clearTerminalId(workspaceId)
      deps.cleanupStaleSocket(socketPathFor(workspaceId))
      if (workspaceListId && workspaceListId !== workspaceId) {
        lastOriginByHost.delete(workspaceListId)
        await clearTerminalId(workspaceListId)
        deps.cleanupStaleSocket(socketPathFor(workspaceListId))
      }
      const config = await readConfig()
      await pushEventToNeovim(
        {
          type: 'workspace.removed',
          workspaceId,
          workspaceListId,
          kind,
          path
        },
        config
      )
      await pushWorkspaceStatusSnapshot(config, true)
      await broadcastSessions(config)
    })

    // Lightweight in-process status diff heartbeat (~1-2ms host IPC, zero CLI spawns).
    // Only pushes over Unix socket when a workspace's status/unread/terminalCount actually changes.
    let heartbeatTick = 0
    const statusHeartbeat = setInterval(async () => {
      try {
        const config = await readConfig()
        await pushWorkspaceStatusSnapshot(config, false)
        heartbeatTick = (heartbeatTick + 1) % 6
        if (heartbeatTick === 0) {
          await pushAgentUsageSnapshot(config, false)
        }
      } catch {
        // Ignore transient host errors
      }
    }, 1500)
    statusHeartbeat.unref?.()
  }
}

export default createWorker()
