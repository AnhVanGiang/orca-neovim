import {
  atom,
  Badge,
  Button,
  derived,
  EmptyState,
  Heading,
  IconButton,
  Input,
  List,
  ListItem,
  on,
  plugin,
  read,
  Row,
  Separator,
  set,
  Spinner,
  Stack,
  Text,
  update,
  type PanelContext
} from 'orca'
import type { NvimSessionItem, NvimSessionsSnapshot } from './protocol'

const snapshot = atom<NvimSessionsSnapshot | null>(null)
const loading = atom<boolean>(true)
const busyId = atom<string | null>(null)
const query = atom<string>('')
const showInactive = atom<boolean>(false)
const feedback = atom<string | null>(null)

function matchesQuery(item: NvimSessionItem, q: string): boolean {
  if (!q) return true
  const hay = `${item.name} ${item.project} ${item.branch} ${item.terminalTitle ?? ''}`.toLowerCase()
  return hay.includes(q)
}

const runningSessions = derived(() => {
  const snap = read(snapshot)
  const q = read(query).trim().toLowerCase()
  if (!snap) return []
  return snap.sessions.filter((s) => s.running && matchesQuery(s, q))
})

const inactiveSessions = derived(() => {
  const snap = read(snapshot)
  const q = read(query).trim().toLowerCase()
  if (!snap) return []
  return snap.sessions.filter((s) => !s.running && matchesQuery(s, q))
})

async function refresh(): Promise<void> {
  set(loading, true)
  try {
    const next = await plugin.request('nvim.list')
    set(snapshot, next)
    set(feedback, null)
  } catch (err) {
    set(feedback, err instanceof Error ? err.message : 'Failed to load Neovim sessions')
  } finally {
    set(loading, false)
  }
}

async function focusSession(item: NvimSessionItem): Promise<void> {
  set(busyId, item.workspaceId)
  set(feedback, null)
  try {
    const res = await plugin.request('nvim.focus', {
      workspaceId: item.workspaceId,
      terminalId: item.terminalId
    })
    set(feedback, res.message)
  } catch (err) {
    set(feedback, err instanceof Error ? err.message : 'Failed to focus Neovim')
  } finally {
    set(busyId, null)
  }
}

async function restartCurrent(): Promise<void> {
  const snap = read(snapshot)
  const target = snap?.sessions.find((s) => s.isCurrent && s.running)
  if (!target) return
  set(busyId, target.workspaceId)
  set(feedback, null)
  try {
    const res = await plugin.request('nvim.restart', { workspaceId: target.workspaceId })
    set(feedback, res.message)
  } catch (err) {
    set(feedback, err instanceof Error ? err.message : 'Failed to restart Neovim')
  } finally {
    set(busyId, null)
  }
}

function describeSession(item: NvimSessionItem): string {
  const parts: string[] = [item.project]
  if (item.branch && item.branch !== item.name) parts.push(item.branch)
  if (item.running) {
    parts.push(item.socketActive ? 'RPC ready' : 'running')
  } else {
    parts.push('click to launch')
  }
  return parts.join(' · ')
}

export function setup(ctx: PanelContext): void {
  ctx.subscriptions.push(
    plugin.on('nvim.changed', (next) => {
      set(snapshot, next)
      set(loading, false)
    })
  )
  ctx.subscriptions.push(
    on('workspace.changed', () => {
      void refresh()
    })
  )
  void refresh()
}

export default function SwitcherPanel() {
  const snap = read(snapshot)
  const isLoading = read(loading)
  const activeBusy = read(busyId)
  const q = read(query)
  const showAll = read(showInactive)
  const msg = read(feedback)

  const running = read(runningSessions)
  const inactive = read(inactiveSessions)
  const totalRunning = snap ? snap.sessions.filter((s) => s.running).length : 0
  const totalInactive = snap ? snap.sessions.filter((s) => !s.running).length : 0
  const currentRunning = snap ? snap.sessions.some((s) => s.isCurrent && s.running) : false

  return (
    <Stack gap="sm">
      <Row justify="between" align="center">
        <Row gap="xs" align="center">
          <Heading level={2}>Neovim</Heading>
          <Badge tone={totalRunning > 0 ? 'accent' : 'neutral'}>{totalRunning} running</Badge>
        </Row>
        <Row gap="xs" align="center">
          <IconButton
            icon="refresh"
            label="Refresh Neovim sessions"
            size="sm"
            variant="ghost"
            disabled={isLoading}
            onPress={refresh}
          />
        </Row>
      </Row>

      <Input
        label="Filter workspaces"
        labelHidden
        type="search"
        value={q}
        placeholder="Filter trees, repos, branches..."
        onChange={(val) => set(query, val)}
      />

      {msg ? (
        <Text size="xs" muted>
          {msg}
        </Text>
      ) : null}

      {isLoading && !snap ? (
        <Row gap="xs" align="center">
          <Spinner label="Loading Neovim instances" />
          <Text size="sm" muted>
            Scanning workspaces…
          </Text>
        </Row>
      ) : running.length === 0 ? (
        <EmptyState
          icon="code"
          title={q ? 'No matching Neovim sessions' : 'No running Neovim instances'}
          description={
            q
              ? 'Try clearing your filter or expanding inactive workspaces.'
              : 'Press Cmd+Opt+V in any workspace or launch one below.'
          }
        >
          {totalInactive > 0 && !showAll ? (
            <Button size="sm" variant="outline" onPress={() => set(showInactive, true)}>
              Show workspaces ({totalInactive})
            </Button>
          ) : null}
        </EmptyState>
      ) : (
        <List label="Running Neovim instances">
          {running.map((item) => (
            <ListItem
              key={item.workspaceId}
              icon={item.kind === 'folder' ? 'bot' : 'code'}
              title={item.isCurrent ? `${item.name} (current)` : item.name}
              description={describeSession(item)}
              current={item.isCurrent}
              disabled={activeBusy === item.workspaceId}
              onPress={() => focusSession(item)}
            />
          ))}
        </List>
      )}

      {totalRunning > 0 ? (
        <Row gap="xs" justify="between" align="center">
          <Button
            size="xs"
            variant="ghost"
            icon="refresh"
            disabled={activeBusy !== null || !currentRunning}
            onPress={restartCurrent}
          >
            Restart current
          </Button>
          {totalInactive > 0 ? (
            <Button
              size="xs"
              variant="ghost"
              onPress={() => update(showInactive, (v) => !v)}
            >
              {showAll ? 'Hide inactive' : `All workspaces (${totalInactive})`}
            </Button>
          ) : null}
        </Row>
      ) : null}

      {showAll && inactive.length > 0 ? (
        <Stack gap="sm">
          <Separator />
          <Text size="xs" muted weight="medium">
            Launch Neovim in another workspace
          </Text>
          <List label="Inactive workspaces">
            {inactive.map((item) => (
              <ListItem
                key={item.workspaceId}
                icon={item.kind === 'folder' ? 'folder' : 'branch'}
                title={item.name}
                description={describeSession(item)}
                disabled={activeBusy === item.workspaceId}
                onPress={() => focusSession(item)}
              />
            ))}
          </List>
        </Stack>
      ) : null}
    </Stack>
  )
}
