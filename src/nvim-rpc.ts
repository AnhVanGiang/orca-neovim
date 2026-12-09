import { existsSync } from 'node:fs'
import { createConnection, type Socket } from 'node:net'

export type RpcStatus = 'ok' | 'refused' | 'timeout' | 'failed'

export type RpcCallResult<T = unknown> =
  | { status: 'ok'; result: T }
  | { status: 'refused' | 'timeout' | 'failed'; error: string }

export type RpcOpenResult = {
  ok: boolean
  status: RpcStatus
  error?: string
}

export type WorkspaceStatusEntry = {
  id: string
  state: 'working' | 'permission' | 'done' | 'active' | 'inactive'
  unread: boolean
  terminalCount: number
  lastActivityAt: number | null
}

export type AgentUsageEntry = {
  agent: string
  totalTokens: number
  messageCount: number
  sessionCount: number
  runningCount: number
}

export type OrcaPushEvent = {
  type:
    | 'agent.status.changed'
    | 'agent.usage.snapshot'
    | 'workspace.changed'
    | 'workspace.created'
    | 'workspace.removed'
    | 'workspace.status.snapshot'
  workspaceId?: string | null
  workspaceListId?: string | null
  paneKey?: string
  terminalId?: string
  title?: string
  state?: 'working' | 'blocked' | 'waiting' | 'done'
  receivedAt?: number
  sessionId?: string
  kind?: string
  path?: string
  branch?: string
  displayName?: string
  statuses?: WorkspaceStatusEntry[]
  usage?: AgentUsageEntry[]
}

// ============================================================================
// Minimal zero-dependency MessagePack encoder / streaming decoder for Neovim RPC
// ============================================================================

export function encodeMsgpack(value: unknown): Buffer {
  const chunks: Buffer[] = []
  encodeInto(value, chunks)
  return Buffer.concat(chunks)
}

function encodeInto(value: unknown, out: Buffer[]): void {
  if (value === null || value === undefined) {
    out.push(Buffer.from([0xc0]))
    return
  }
  if (typeof value === 'boolean') {
    out.push(Buffer.from([value ? 0xc3 : 0xc2]))
    return
  }
  if (typeof value === 'number') {
    if (Number.isInteger(value)) {
      if (value >= 0 && value <= 0x7f) {
        out.push(Buffer.from([value]))
      } else if (value < 0 && value >= -32) {
        out.push(Buffer.from([value & 0xff]))
      } else if (value >= 0 && value <= 0xff) {
        out.push(Buffer.from([0xcc, value]))
      } else if (value >= 0 && value <= 0xffff) {
        const b = Buffer.allocUnsafe(3)
        b[0] = 0xcd
        b.writeUInt16BE(value, 1)
        out.push(b)
      } else if (value >= 0 && value <= 0xffffffff) {
        const b = Buffer.allocUnsafe(5)
        b[0] = 0xce
        b.writeUInt32BE(value, 1)
        out.push(b)
      } else if (value >= -128 && value <= 127) {
        const b = Buffer.allocUnsafe(2)
        b[0] = 0xd0
        b.writeInt8(value, 1)
        out.push(b)
      } else if (value >= -32768 && value <= 32767) {
        const b = Buffer.allocUnsafe(3)
        b[0] = 0xd1
        b.writeInt16BE(value, 1)
        out.push(b)
      } else if (value >= -2147483648 && value <= 2147483647) {
        const b = Buffer.allocUnsafe(5)
        b[0] = 0xd2
        b.writeInt32BE(value, 1)
        out.push(b)
      } else {
        const b = Buffer.allocUnsafe(9)
        b[0] = 0xcb
        b.writeDoubleBE(value, 1)
        out.push(b)
      }
    } else {
      const b = Buffer.allocUnsafe(9)
      b[0] = 0xcb
      b.writeDoubleBE(value, 1)
      out.push(b)
    }
    return
  }
  if (typeof value === 'string') {
    const strBuf = Buffer.from(value, 'utf8')
    const len = strBuf.length
    if (len <= 31) {
      out.push(Buffer.from([0xa0 | len]), strBuf)
    } else if (len <= 0xff) {
      out.push(Buffer.from([0xd9, len]), strBuf)
    } else if (len <= 0xffff) {
      const b = Buffer.allocUnsafe(3)
      b[0] = 0xda
      b.writeUInt16BE(len, 1)
      out.push(b, strBuf)
    } else {
      const b = Buffer.allocUnsafe(5)
      b[0] = 0xdb
      b.writeUInt32BE(len, 1)
      out.push(b, strBuf)
    }
    return
  }
  if (Buffer.isBuffer(value) || value instanceof Uint8Array) {
    const binBuf = Buffer.isBuffer(value) ? value : Buffer.from(value)
    const len = binBuf.length
    if (len <= 0xff) {
      out.push(Buffer.from([0xc4, len]), binBuf)
    } else if (len <= 0xffff) {
      const b = Buffer.allocUnsafe(3)
      b[0] = 0xc5
      b.writeUInt16BE(len, 1)
      out.push(b, binBuf)
    } else {
      const b = Buffer.allocUnsafe(5)
      b[0] = 0xc6
      b.writeUInt32BE(len, 1)
      out.push(b, binBuf)
    }
    return
  }
  if (Array.isArray(value)) {
    const len = value.length
    if (len <= 15) {
      out.push(Buffer.from([0x90 | len]))
    } else if (len <= 0xffff) {
      const b = Buffer.allocUnsafe(3)
      b[0] = 0xdc
      b.writeUInt16BE(len, 1)
      out.push(b)
    } else {
      const b = Buffer.allocUnsafe(5)
      b[0] = 0xdd
      b.writeUInt32BE(len, 1)
      out.push(b)
    }
    for (const item of value) encodeInto(item, out)
    return
  }
  if (typeof value === 'object') {
    const entries = Object.entries(value as Record<string, unknown>)
    const len = entries.length
    if (len <= 15) {
      out.push(Buffer.from([0x80 | len]))
    } else if (len <= 0xffff) {
      const b = Buffer.allocUnsafe(3)
      b[0] = 0xde
      b.writeUInt16BE(len, 1)
      out.push(b)
    } else {
      const b = Buffer.allocUnsafe(5)
      b[0] = 0xdf
      b.writeUInt32BE(len, 1)
      out.push(b)
    }
    for (const [k, v] of entries) {
      encodeInto(k, out)
      encodeInto(v, out)
    }
    return
  }
  throw new Error(`Unsupported msgpack value type: ${typeof value}`)
}

const INCOMPLETE = Symbol('INCOMPLETE')

type DecodeStep = { value: unknown; nextOffset: number } | typeof INCOMPLETE

function decodeAt(buf: Buffer, offset: number): DecodeStep {
  if (offset >= buf.length) return INCOMPLETE
  const byte = buf[offset]!
  let pos = offset + 1

  // Positive fixint (0x00..0x7f)
  if (byte <= 0x7f) return { value: byte, nextOffset: pos }
  // Fixmap (0x80..0x8f)
  if (byte >= 0x80 && byte <= 0x8f) return decodeMap(buf, pos, byte & 0x0f)
  // Fixarray (0x90..0x9f)
  if (byte >= 0x90 && byte <= 0x9f) return decodeArray(buf, pos, byte & 0x0f)
  // Fixstr (0xa0..0xbf)
  if (byte >= 0xa0 && byte <= 0xbf) {
    const len = byte & 0x1f
    if (pos + len > buf.length) return INCOMPLETE
    return { value: buf.toString('utf8', pos, pos + len), nextOffset: pos + len }
  }
  // Negative fixint (0xe0..0xff)
  if (byte >= 0xe0) return { value: byte - 256, nextOffset: pos }

  switch (byte) {
    case 0xc0:
      return { value: null, nextOffset: pos }
    case 0xc2:
      return { value: false, nextOffset: pos }
    case 0xc3:
      return { value: true, nextOffset: pos }
    // bin 8/16/32
    case 0xc4: {
      if (pos + 1 > buf.length) return INCOMPLETE
      const len = buf[pos]!
      pos += 1
      if (pos + len > buf.length) return INCOMPLETE
      return { value: buf.subarray(pos, pos + len), nextOffset: pos + len }
    }
    case 0xc5: {
      if (pos + 2 > buf.length) return INCOMPLETE
      const len = buf.readUInt16BE(pos)
      pos += 2
      if (pos + len > buf.length) return INCOMPLETE
      return { value: buf.subarray(pos, pos + len), nextOffset: pos + len }
    }
    case 0xc6: {
      if (pos + 4 > buf.length) return INCOMPLETE
      const len = buf.readUInt32BE(pos)
      pos += 4
      if (pos + len > buf.length) return INCOMPLETE
      return { value: buf.subarray(pos, pos + len), nextOffset: pos + len }
    }
    // ext 8/16/32
    case 0xc7:
    case 0xc8:
    case 0xc9: {
      const sizeBytes = byte === 0xc7 ? 1 : byte === 0xc8 ? 2 : 4
      if (pos + sizeBytes + 1 > buf.length) return INCOMPLETE
      const len = sizeBytes === 1 ? buf[pos]! : sizeBytes === 2 ? buf.readUInt16BE(pos) : buf.readUInt32BE(pos)
      pos += sizeBytes
      const type = buf.readInt8(pos)
      pos += 1
      if (pos + len > buf.length) return INCOMPLETE
      return { value: { extType: type, data: buf.subarray(pos, pos + len) }, nextOffset: pos + len }
    }
    // float 32/64
    case 0xca: {
      if (pos + 4 > buf.length) return INCOMPLETE
      return { value: buf.readFloatBE(pos), nextOffset: pos + 4 }
    }
    case 0xcb: {
      if (pos + 8 > buf.length) return INCOMPLETE
      return { value: buf.readDoubleBE(pos), nextOffset: pos + 8 }
    }
    // uint 8/16/32/64
    case 0xcc: {
      if (pos + 1 > buf.length) return INCOMPLETE
      return { value: buf[pos]!, nextOffset: pos + 1 }
    }
    case 0xcd: {
      if (pos + 2 > buf.length) return INCOMPLETE
      return { value: buf.readUInt16BE(pos), nextOffset: pos + 2 }
    }
    case 0xce: {
      if (pos + 4 > buf.length) return INCOMPLETE
      return { value: buf.readUInt32BE(pos), nextOffset: pos + 4 }
    }
    case 0xcf: {
      if (pos + 8 > buf.length) return INCOMPLETE
      return { value: Number(buf.readBigUInt64BE(pos)), nextOffset: pos + 8 }
    }
    // int 8/16/32/64
    case 0xd0: {
      if (pos + 1 > buf.length) return INCOMPLETE
      return { value: buf.readInt8(pos), nextOffset: pos + 1 }
    }
    case 0xd1: {
      if (pos + 2 > buf.length) return INCOMPLETE
      return { value: buf.readInt16BE(pos), nextOffset: pos + 2 }
    }
    case 0xd2: {
      if (pos + 4 > buf.length) return INCOMPLETE
      return { value: buf.readInt32BE(pos), nextOffset: pos + 4 }
    }
    case 0xd3: {
      if (pos + 8 > buf.length) return INCOMPLETE
      return { value: Number(buf.readBigInt64BE(pos)), nextOffset: pos + 8 }
    }
    // fixext 1/2/4/8/16 (used by Neovim Buffer/Window/Tabpage ext values)
    case 0xd4:
    case 0xd5:
    case 0xd6:
    case 0xd7:
    case 0xd8: {
      const len = 1 << (byte - 0xd4)
      if (pos + 1 + len > buf.length) return INCOMPLETE
      const type = buf.readInt8(pos)
      pos += 1
      return { value: { extType: type, data: buf.subarray(pos, pos + len) }, nextOffset: pos + len }
    }
    // str 8/16/32
    case 0xd9: {
      if (pos + 1 > buf.length) return INCOMPLETE
      const len = buf[pos]!
      pos += 1
      if (pos + len > buf.length) return INCOMPLETE
      return { value: buf.toString('utf8', pos, pos + len), nextOffset: pos + len }
    }
    case 0xda: {
      if (pos + 2 > buf.length) return INCOMPLETE
      const len = buf.readUInt16BE(pos)
      pos += 2
      if (pos + len > buf.length) return INCOMPLETE
      return { value: buf.toString('utf8', pos, pos + len), nextOffset: pos + len }
    }
    case 0xdb: {
      if (pos + 4 > buf.length) return INCOMPLETE
      const len = buf.readUInt32BE(pos)
      pos += 4
      if (pos + len > buf.length) return INCOMPLETE
      return { value: buf.toString('utf8', pos, pos + len), nextOffset: pos + len }
    }
    // array 16/32
    case 0xdc: {
      if (pos + 2 > buf.length) return INCOMPLETE
      return decodeArray(buf, pos + 2, buf.readUInt16BE(pos))
    }
    case 0xdd: {
      if (pos + 4 > buf.length) return INCOMPLETE
      return decodeArray(buf, pos + 4, buf.readUInt32BE(pos))
    }
    // map 16/32
    case 0xde: {
      if (pos + 2 > buf.length) return INCOMPLETE
      return decodeMap(buf, pos + 2, buf.readUInt16BE(pos))
    }
    case 0xdf: {
      if (pos + 4 > buf.length) return INCOMPLETE
      return decodeMap(buf, pos + 4, buf.readUInt32BE(pos))
    }
    default:
      throw new Error(`Unsupported msgpack prefix byte: 0x${byte.toString(16)}`)
  }
}

function decodeArray(buf: Buffer, offset: number, length: number): DecodeStep {
  const arr: unknown[] = []
  let pos = offset
  for (let i = 0; i < length; i++) {
    const step = decodeAt(buf, pos)
    if (step === INCOMPLETE) return INCOMPLETE
    arr.push(step.value)
    pos = step.nextOffset
  }
  return { value: arr, nextOffset: pos }
}

function decodeMap(buf: Buffer, offset: number, length: number): DecodeStep {
  const obj: Record<string, unknown> = {}
  let pos = offset
  for (let i = 0; i < length; i++) {
    const k = decodeAt(buf, pos)
    if (k === INCOMPLETE) return INCOMPLETE
    const v = decodeAt(buf, k.nextOffset)
    if (v === INCOMPLETE) return INCOMPLETE
    obj[String(k.value)] = v.value
    pos = v.nextOffset
  }
  return { value: obj, nextOffset: pos }
}

export function decodeMsgpack(buf: Buffer): unknown {
  const step = decodeAt(buf, 0)
  if (step === INCOMPLETE) throw new Error('Incomplete msgpack buffer')
  return step.value
}

// ============================================================================
// Direct Unix-socket / named-pipe Neovim msgpack-RPC transport
// ============================================================================

let nextMsgId = 1

function formatRpcError(err: unknown): string {
  if (Array.isArray(err) && err.length >= 2) {
    return String(err[1])
  }
  if (err instanceof Error) return err.message
  return String(err)
}

/**
 * Send one msgpack-RPC request directly over Neovim's `--listen` socket.
 * Distinguishes `refused` (missing/stale socket), `timeout` (hung/busy nvim),
 * and `failed` (RPC error from Neovim).
 */
export function rpcCall<T = unknown>(
  socketPath: string,
  method: string,
  params: readonly unknown[],
  timeoutMs = 2000
): Promise<RpcCallResult<T>> {
  if (!socketPath || !existsSync(socketPath)) {
    return Promise.resolve({ status: 'refused', error: 'Socket does not exist' })
  }

  return new Promise((resolve) => {
    const msgId = nextMsgId++
    let settled = false
    let rxBuf = Buffer.alloc(0)
    let socket: Socket | null = null

    const timer = setTimeout(() => {
      finish({ status: 'timeout', error: `Neovim RPC timed out after ${timeoutMs}ms (${method})` })
    }, timeoutMs)

    function finish(result: RpcCallResult<T>): void {
      if (settled) return
      settled = true
      clearTimeout(timer)
      if (socket) {
        socket.removeAllListeners()
        socket.destroy()
        socket = null
      }
      resolve(result)
    }

    socket = createConnection(socketPath)

    socket.on('connect', () => {
      const packet = encodeMsgpack([0, msgId, method, params])
      socket?.write(packet)
    })

    socket.on('data', (chunk: Buffer) => {
      rxBuf = rxBuf.length === 0 ? chunk : Buffer.concat([rxBuf, chunk])
      while (rxBuf.length > 0 && !settled) {
        let step: DecodeStep
        try {
          step = decodeAt(rxBuf, 0)
        } catch (err) {
          finish({ status: 'failed', error: err instanceof Error ? err.message : String(err) })
          return
        }
        if (step === INCOMPLETE) return
        rxBuf = rxBuf.subarray(step.nextOffset)

        const msg = step.value
        if (Array.isArray(msg) && msg[0] === 1 && msg[1] === msgId) {
          const rpcErr = msg[2]
          const rpcRes = msg[3] as T
          if (rpcErr !== null && rpcErr !== undefined) {
            finish({ status: 'failed', error: formatRpcError(rpcErr) })
          } else {
            finish({ status: 'ok', result: rpcRes })
          }
          return
        }
      }
    })

    socket.on('error', (err: NodeJS.ErrnoException) => {
      const code = err.code || ''
      if (code === 'ENOENT' || code === 'ECONNREFUSED' || code === 'ENOTSOCK') {
        finish({ status: 'refused', error: err.message })
      } else {
        finish({ status: 'failed', error: err.message })
      }
    })

    socket.on('close', () => {
      finish({ status: 'refused', error: 'Neovim closed RPC socket before replying' })
    })
  })
}

/**
 * Call `require("orca").open_path(targetPath)` directly via `nvim_exec_lua` with native
 * msgpack data arguments (zero Vimscript/Lua string escaping).
 * If Neovim is busy/blocked in prompt or insert mode (`timeout`), sends `<C-\><C-n>` via
 * non-blocking `nvim_input` and retries once.
 */
export async function rpcOpenPath(socketPath: string, targetPath: string, timeoutMs = 1500): Promise<RpcOpenResult> {
  const luaCode = 'local p = ...; return require("orca").open_path(p)'
  const first = await rpcCall<unknown>(socketPath, 'nvim_exec_lua', [luaCode, [targetPath]], timeoutMs)

  if (first.status === 'ok') {
    const out = typeof first.result === 'string' ? first.result.trim() : String(first.result ?? '')
    return out === 'ok'
      ? { ok: true, status: 'ok' }
      : { ok: false, status: 'failed', error: `open_path returned "${out}"` }
  }

  if (first.status === 'timeout') {
    // `nvim_input` is a fast API call that executes even when Neovim is mid-prompt/cmdline.
    await rpcCall(socketPath, 'nvim_input', ['<C-\\><C-n>'], 800)
    await new Promise((r) => setTimeout(r, 60))
    const retry = await rpcCall<unknown>(socketPath, 'nvim_exec_lua', [luaCode, [targetPath]], timeoutMs)
    if (retry.status === 'ok') {
      const out = typeof retry.result === 'string' ? retry.result.trim() : String(retry.result ?? '')
      return out === 'ok'
        ? { ok: true, status: 'ok' }
        : { ok: false, status: 'failed', error: `open_path returned "${out}"` }
    }
    return { ok: false, status: retry.status, error: retry.error }
  }

  return { ok: false, status: first.status, error: first.error }
}

/** Check whether any listed buffer in Neovim has unsaved modifications. */
export async function rpcHasModifiedBuffers(socketPath: string, timeoutMs = 1200): Promise<boolean> {
  const luaCode =
    'return #vim.tbl_filter(function(b) return vim.bo[b].modified and vim.bo[b].buflisted end, vim.api.nvim_list_bufs())'
  const res = await rpcCall<unknown>(socketPath, 'nvim_exec_lua', [luaCode, []], timeoutMs)
  if (res.status !== 'ok') return false
  return typeof res.result === 'number' && res.result > 0
}

/** Fast live liveness probe (distinguishes live Neovim from stale dead socket files). */
export async function rpcPing(socketPath: string, timeoutMs = 350): Promise<boolean> {
  const res = await rpcCall<unknown>(socketPath, 'nvim_eval', ['1'], timeoutMs)
  return res.status === 'ok'
}

/**
 * Push a live Orca event (`agent.status.changed`, `workspace.*`) to Neovim via native msgpack-RPC.
 * Safe no-op if the `orca` Lua plugin is not loaded in the target Neovim instance.
 */
export async function rpcPushEvent(
  socketPath: string,
  event: OrcaPushEvent,
  timeoutMs = 500
): Promise<RpcOpenResult> {
  const luaCode =
    'local ev = ...; local ok, m = pcall(require, "orca"); if ok and m.on_event then return m.on_event(ev) end; return "ok"'
  const res = await rpcCall<unknown>(socketPath, 'nvim_exec_lua', [luaCode, [event]], timeoutMs)
  if (res.status === 'ok') {
    return { ok: true, status: 'ok' }
  }
  return { ok: false, status: res.status, error: res.error }
}
