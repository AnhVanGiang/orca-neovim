import { spawn } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { assert, test } from 'orca/testing'
import {
  decodeMsgpack,
  encodeMsgpack,
  rpcCall,
  rpcHasModifiedBuffers,
  rpcOpenPath,
  rpcPing,
  rpcPushEvent
} from './nvim-rpc'

test('msgpack codec round-trips primitives, strings, numbers, arrays, and maps', () => {
  const cases: unknown[] = [
    null,
    true,
    false,
    0,
    42,
    -1,
    -32,
    -128,
    -1000,
    300,
    70000,
    3.5,
    '',
    'hello',
    "it's a path\\with 'quotes' & 日本語 ◆",
    'x'.repeat(300),
    [0, 1, 'nvim_exec_lua', ['return ...', ['arg1', 2, true, null]]],
    { ok: true, count: 12, nested: { list: [1, 2, 3] } }
  ]
  for (const input of cases) {
    const encoded = encodeMsgpack(input)
    const decoded = decodeMsgpack(encoded)
    assert.deepEqual(decoded, input)
  }
})

test('rpcCall distinguishes refused (missing/stale) and timeout (unresponsive server)', async () => {
  const base = mkdtempSync(join(tmpdir(), 'orca-msgpack-edge-'))
  try {
    // Missing socket -> refused
    const missing = await rpcCall(join(base, 'does-not-exist.sock'), 'nvim_eval', ['1'], 300)
    assert.equal(missing.status, 'refused')

    // Regular file (not a live socket) -> refused
    const fakeSock = join(base, 'stale.sock')
    writeFileSync(fakeSock, '')
    const stale = await rpcCall(fakeSock, 'nvim_eval', ['1'], 300)
    assert.equal(stale.status, 'refused')

    // Silent server that accepts connections and never replies -> timeout
    const hungSock = join(base, 'hung.sock')
    const server = createServer(() => {
      // Intentionally never write a response
    })
    await new Promise<void>((resolve) => server.listen(hungSock, resolve))
    try {
      const timedOut = await rpcCall(hungSock, 'nvim_eval', ['1'], 120)
      assert.equal(timedOut.status, 'timeout')
    } finally {
      server.close()
    }
  } finally {
    rmSync(base, { recursive: true, force: true })
  }
})

test('direct msgpack-RPC drives live headless Neovim: ping, open_path, injection safety, and modified buffers', async () => {
  const base = mkdtempSync(join(tmpdir(), 'orca-live-rpc-'))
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
      await new Promise((r) => setTimeout(r, 40))
    }
    assert.ok(existsSync(sockPath), 'headless nvim socket should exist')

    // 1. Live ping succeeds
    assert.equal(await rpcPing(sockPath), true)

    // 2. open_path with quote + space succeeds via msgpack data args
    const okRes = await rpcOpenPath(sockPath, quotedDir)
    assert.equal(okRes.ok, true)
    assert.equal(okRes.status, 'ok')

    // 3. Injection payload fails cleanly and never evaluates Vimscript or Lua
    const injected = `x'.writefile([1],'${pocFile}').'`
    const badRes = await rpcOpenPath(sockPath, injected)
    assert.equal(badRes.ok, false)
    assert.equal(badRes.status, 'failed')
    assert.equal(existsSync(pocFile), false)

    // 4. Modified buffer check reflects live buffer state
    assert.equal(await rpcHasModifiedBuffers(sockPath), false)
    const modRes = await rpcCall(
      sockPath,
      'nvim_exec_lua',
      ['vim.api.nvim_buf_set_lines(0, 0, -1, false, {"unsaved line"}); return true', []],
      1000
    )
    assert.equal(modRes.status, 'ok')
    assert.equal(await rpcHasModifiedBuffers(sockPath), true)

    // 5. rpcPushEvent delivers live status events directly into require("orca").on_event
    const pushRes = await rpcPushEvent(sockPath, {
      type: 'agent.status.changed',
      workspaceId: 'wt-rpc-test',
      paneKey: 'pane-rpc-1',
      state: 'working'
    })
    assert.equal(pushRes.ok, true)
    assert.equal(pushRes.status, 'ok')
    const slRes = await rpcCall<string>(sockPath, 'nvim_exec_lua', ['return require("orca").statusline()', []], 1000)
    assert.equal(slRes.status, 'ok')
    if (slRes.status === 'ok') {
      assert.equal(slRes.result, 'Orca ● 1')
    }
  } finally {
    proc.kill('SIGTERM')
    await new Promise((r) => setTimeout(r, 100))
    rmSync(base, { recursive: true, force: true })
  }
})
