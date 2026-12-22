import { assert, test } from 'orca/testing'
import {
  buildCleanChildEnv,
  createA2OrcaService,
  formatLocalDateTime,
  isCliSupportedVersion,
  isTriggerShortcutSupportedVersion,
  parseBundleShortVersionFromPlist,
  resolveDefaultBotName,
  type ExecResult
} from './a2orcaService.ts'

const PLIST_V3 = `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key>
  <string>3.0.0</string>
</dict></plist>`

const PLIST_V34 = `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key>
  <string>3.4.0</string>
</dict></plist>`

const PLIST_V35 = `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key>
  <string>3.5.0</string>
</dict></plist>`

const PLIST_V2 = `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key>
  <string>2.3.2</string>
</dict></plist>`

test('buildCleanChildEnv strips all non-whitelisted ORCA_* vars and preserves ORCA_CLI_COMMAND / ORCA_BIN', () => {
  const env = buildCleanChildEnv(
    {
      HOME: '/Users/tester',
      PATH: '/usr/bin:/bin',
      ORCA_CLI_COMMAND: '/usr/local/bin/orca',
      ORCA_BIN: '/usr/local/bin/orca-bin',
      ORCA_SESSION_ID: 'sess-secret',
      ORCA_DISPATCH_ID: 'ctx-secret',
      ORCA_PANE_KEY: 'pane-secret',
      ORCA_ENVIRONMENT: 'remote',
      ORCA_PAIRING_CODE: 'pair-123',
      ORCA_MCP_TOKEN: 'tok-xyz',
      ORCA_FUTURE_UNKNOWN: 'future-leak',
      USER: 'tester'
    },
    '/Users/tester'
  )

  assert.equal(env.ORCA_CLI_COMMAND, '/usr/local/bin/orca')
  assert.equal(env.ORCA_BIN, '/usr/local/bin/orca-bin')
  assert.equal(env.USER, 'tester')
  const leaked = Object.keys(env).filter(
    (k) => k.startsWith('ORCA_') && k !== 'ORCA_CLI_COMMAND' && k !== 'ORCA_BIN'
  )
  assert.deepEqual(leaked, [])
  assert.ok(env.PATH.startsWith('/opt/homebrew/bin:/Users/tester/.local/bin:/usr/local/bin:'))
})

test('plist version parsing and >=3.0.0 CLI support gate', () => {
  assert.equal(parseBundleShortVersionFromPlist(PLIST_V3), '3.0.0')
  assert.equal(parseBundleShortVersionFromPlist(PLIST_V2), '2.3.2')
  assert.equal(isCliSupportedVersion('3.0.0'), true)
  assert.equal(isCliSupportedVersion('3.1.2'), true)
  assert.equal(isCliSupportedVersion('2.3.2'), false)
  assert.equal(isCliSupportedVersion(null), false)
  assert.equal(isTriggerShortcutSupportedVersion('3.0.0'), false)
  assert.equal(isTriggerShortcutSupportedVersion('3.4.9'), false)
  assert.equal(isTriggerShortcutSupportedVersion('3.5.0'), true)
  assert.equal(isTriggerShortcutSupportedVersion('3.5.1'), true)
  assert.equal(isTriggerShortcutSupportedVersion('4.0.0'), true)
  assert.equal(isTriggerShortcutSupportedVersion(null), false)
})

test('getSnapshot degrades gracefully when uninstalled or older than 3.0.0: truthful helperRunning and blocks start/stop/restart', async () => {
  let execCalls = 0
  const uninstalledSvc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => ['b1'],
    readTextFile: async (p) => {
      if (p.endsWith('bot.json')) return JSON.stringify({ name: '主' })
      if (p.endsWith('config.json')) return JSON.stringify({ targetBot: '主' })
      throw new Error('ENOENT')
    },
    execFile: async () => {
      execCalls += 1
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })
  const snapUninstalled = await uninstalledSvc.getSnapshot()
  assert.equal(snapUninstalled.installed, false)
  assert.equal(snapUninstalled.cliSupported, false)
  assert.equal(snapUninstalled.accessibilityTrusted, null)
  assert.equal(snapUninstalled.screenCaptureGranted, null)
  assert.deepEqual(snapUninstalled.bots, ['主'])
  assert.equal(snapUninstalled.targetBot, '主')
  assert.equal(execCalls, 0)

  let helperBinCalls = 0
  const oldSvc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V2
      throw new Error('ENOENT')
    },
    execFile: async (file) => {
      if (file === '/bin/ps') {
        return {
          code: 0,
          stdout: ' 2320 /Applications/A2Orca.app/Contents/MacOS/A2Orca --background\n',
          stderr: '',
          timedOut: false
        }
      }
      helperBinCalls += 1
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })
  const snapOld = await oldSvc.getSnapshot()
  assert.equal(snapOld.installed, true)
  assert.equal(snapOld.cliSupported, false)
  assert.equal(snapOld.version, '2.3.2')
  assert.equal(snapOld.helperRunning, true)
  assert.deepEqual(snapOld.helperPids, [2320])
  assert.equal(snapOld.accessibilityTrusted, null)
  assert.equal(snapOld.screenCaptureGranted, null)
  assert.match(snapOld.error ?? '', /3\.0\.0/)
  assert.equal(helperBinCalls, 0)

  const startOld = await oldSvc.startHelper()
  const stopOld = await oldSvc.stopHelper()
  const restartOld = await oldSvc.restartHelper()
  assert.equal(startOld.ok, false)
  assert.equal(stopOld.ok, false)
  assert.equal(restartOld.ok, false)
  assert.match(startOld.message, /3\.0\.0/)
  assert.match(stopOld.message, /3\.0\.0/)
  assert.match(restartOld.message, /3\.0\.0/)
  assert.equal(helperBinCalls, 0)
})

test('getSnapshot parses 3.0.0 --status-json, startHelper sanitizes ORCA_* env, stopHelper only SIGTERMs installed Helper', async () => {
  const execLog: { file: string; args: readonly string[]; env: Record<string, string> }[] = []
  const killed: { pid: number; signal: NodeJS.Signals }[] = []
  let running = false

  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    env: {
      HOME: '/Users/tester',
      PATH: '/usr/bin:/bin',
      ORCA_CLI_COMMAND: '/usr/local/bin/orca',
      ORCA_SESSION_ID: 'must-strip',
      ORCA_PANE_KEY: 'must-strip'
    },
    sleep: async () => {},
    isExecutable: async () => true,
    readDir: async (dir) => (dir.endsWith('bots') ? ['b1', 'b2'] : []),
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V3
      if (p.endsWith('b1/bot.json')) return JSON.stringify({ name: '开发' })
      if (p.endsWith('b2/bot.json')) return JSON.stringify({ name: '主' })
      if (p.endsWith('config.json')) return JSON.stringify({ targetBot: '主' })
      throw new Error('ENOENT')
    },
    execFile: async (file, args, opts): Promise<ExecResult> => {
      execLog.push({ file, args, env: opts.env })
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: `${JSON.stringify({
            version: '3.0.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: running,
            helperPids: running ? [5001] : [],
            accessibilityTrusted: true,
            screenCaptureGranted: true,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: '主'
            }
          })}\n`,
          stderr: '',
          timedOut: false
        }
      }
      if (file === '/usr/bin/open') {
        running = true
        return { code: 0, stdout: '', stderr: '', timedOut: false }
      }
      if (file === '/bin/ps') {
        return {
          code: 0,
          stdout: [
            running ? ' 5001 /Applications/A2Orca.app/Contents/MacOS/A2Orca --background' : '',
            ' 5002 /Users/tester/a2orca/app/.build/A2Orca.app/Contents/MacOS/A2Orca --background',
            ' 5003 /usr/bin/other'
          ]
            .filter(Boolean)
            .join('\n'),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    },
    killProcess: (pid, signal) => {
      killed.push({ pid, signal })
      if (pid === 5001) running = false
    }
  })

  const startRes = await svc.startHelper()
  assert.equal(startRes.ok, true)
  assert.equal(startRes.snapshot?.helperRunning, true)
  const openCall = execLog.find((c) => c.file === '/usr/bin/open')
  assert.ok(openCall)
  assert.deepEqual(openCall.args, ['-g', '-a', '/Applications/A2Orca.app', '--args', '--background'])
  assert.equal(openCall.env.ORCA_SESSION_ID, undefined)
  assert.equal(openCall.env.ORCA_PANE_KEY, undefined)
  assert.equal(openCall.env.ORCA_CLI_COMMAND, '/usr/local/bin/orca')

  const stopRes = await svc.stopHelper()
  assert.equal(stopRes.ok, true)
  assert.equal(stopRes.snapshot?.helperRunning, false)
  // Must ONLY signal PID 5001 (/Applications/A2Orca.app), never PID 5002 (.build copy) or 5003
  assert.deepEqual(killed, [{ pid: 5001, signal: 'SIGTERM' }])
})

test('setTargetBot, setPref, openPrivacy, triggerHelper and retryHistory pass clean env and validate args', async () => {
  const calls: { file: string; args: readonly string[]; env: Record<string, string> }[] = []
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    env: { HOME: '/Users/tester', ORCA_DISPATCH_ID: 'strip-me', ORCA_BIN: '/usr/local/bin/orca' },
    isExecutable: async () => true,
    pathExists: async () => false,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V3
      throw new Error('ENOENT')
    },
    execFile: async (file, args, opts) => {
      calls.push({ file, args, env: opts.env })
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.0.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: true,
            helperPids: [999],
            accessibilityTrusted: true,
            screenCaptureGranted: true,
            settings: {
              defaultNewChat: false,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: '开发'
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: 'ok', stderr: '', timedOut: false }
    }
  })

  const botRes = await svc.setTargetBot('开发')
  assert.equal(botRes.ok, true)
  const prefRes = await svc.setPref('defaultNewChat', false)
  assert.equal(prefRes.ok, true)
  const privRes = await svc.openPrivacy('accessibility')
  assert.equal(privRes.ok, true)
  const trigRes = await svc.triggerHelper('shot')
  assert.equal(trigRes.ok, true)
  const retryRes = await svc.retryHistory('entry-42')
  assert.equal(retryRes.ok, true)

  assert.ok(calls.some((c) => c.file.endsWith('/.local/bin/a2orca') && c.args[0] === 'target' && c.args[1] === '开发'))
  assert.ok(calls.some((c) => c.args[0] === '--set-pref' && c.args[1] === 'defaultNewChat' && c.args[2] === 'false'))
  assert.ok(calls.some((c) => c.args[0] === '--open-privacy' && c.args[1] === 'accessibility'))
  assert.ok(calls.some((c) => c.args[0] === '--trigger' && c.args[1] === 'shot'))
  assert.ok(calls.some((c) => c.file.endsWith('/.local/bin/a2orca') && c.args[0] === 'retry' && c.args[1] === 'entry-42'))
  for (const call of calls) {
    assert.equal(call.env.ORCA_DISPATCH_ID, undefined)
    assert.equal(call.env.ORCA_BIN, '/usr/local/bin/orca')
  }
})

test('listHistory sorts descending by filename, truncates before parsing, and skips corrupt JSON', async () => {
  const files: Record<string, string> = {
    '20261215T010300000Z-a.json': JSON.stringify({
      id: '20261215T010300000Z-a',
      status: 'failed',
      createdAt: '2026-12-15T01:03:00.000Z',
      attempts: 2,
      bot: '开发',
      subject: '',
      body: '来源：Cursor\n\n指令：检查报错',
      chatMode: 'new',
      error: 'timeout'
    }),
    '20261215T010200000Z-corrupt.json': '{not-valid-json',
    '20261215T010100000Z-b.json': JSON.stringify({
      id: '20261215T010100000Z-b',
      status: 'sent',
      createdAt: '2026-12-15T01:01:00.000Z',
      attempts: 1,
      bot: '主',
      subject: '日报总结',
      body: '来源：Safari\n\n> 正文',
      chatMode: 'entry'
    }),
    '20261215T010000000Z-old.json': JSON.stringify({
      id: '20261215T010000000Z-old',
      status: 'sent',
      createdAt: '2026-12-15T01:00:00.000Z',
      attempts: 1,
      bot: '主',
      subject: '不应被读到',
      body: ''
    })
  }
  const readPaths: string[] = []
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    pathExists: async () => true,
    readDir: async () => Object.keys(files),
    readTextFile: async (p) => {
      const name = p.split('/').pop() ?? ''
      readPaths.push(name)
      return files[name]
    }
  })

  const res = await svc.listHistory(2)
  assert.equal(res.entries.length, 2)
  assert.equal(res.entries[0].id, '20261215T010300000Z-a')
  assert.equal(res.entries[0].source, 'Cursor')
  assert.equal(res.entries[0].summary, '检查报错')
  assert.equal(res.entries[0].error, 'timeout')
  assert.equal(res.entries[1].id, '20261215T010100000Z-b')
  assert.deepEqual(res.stats, { total: 2, sent: 1, failed: 1, pending: 0 })
  assert.equal(res.inspectedFiles, 3)
  assert.equal(readPaths.includes('20261215T010000000Z-old.json'), false)
})

test('getSnapshot preserves null permission values from --status-json (never coerces null to false)', async () => {
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V3
      throw new Error('ENOENT')
    },
    execFile: async (_file, args) => {
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.0.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: true,
            helperPids: [6001],
            accessibilityTrusted: null,
            screenCaptureGranted: null,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: null
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })

  const snap = await svc.getSnapshot()
  assert.equal(snap.helperRunning, true)
  assert.equal(snap.accessibilityTrusted, null)
  assert.equal(snap.screenCaptureGranted, null)
})

test('stopHelper fails truthfully when target PID ignores SIGTERM, and restartHelper does not proceed', async () => {
  let openCalls = 0
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    sleep: async () => {},
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V3
      throw new Error('ENOENT')
    },
    killProcess: () => {
      // Stubborn process ignores SIGTERM
    },
    execFile: async (file, args) => {
      if (file === '/usr/bin/open') {
        openCalls += 1
        return { code: 0, stdout: '', stderr: '', timedOut: false }
      }
      if (file === '/bin/ps') {
        return {
          code: 0,
          stdout: ' 7001 /Applications/A2Orca.app/Contents/MacOS/A2Orca --background\n',
          stderr: '',
          timedOut: false
        }
      }
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.0.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: true,
            helperPids: [7001],
            accessibilityTrusted: true,
            screenCaptureGranted: true,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: null
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })

  const stopRes = await svc.stopHelper()
  assert.equal(stopRes.ok, false)
  assert.match(stopRes.message, /7001/)

  const restartRes = await svc.restartHelper()
  assert.equal(restartRes.ok, false)
  assert.equal(openCalls, 0)
})

test('stopHelper and restartHelper report explicit error when a non-/Applications instance is running', async () => {
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    sleep: async () => {},
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V3
      throw new Error('ENOENT')
    },
    execFile: async (file, args) => {
      if (file === '/bin/ps') {
        return {
          code: 0,
          stdout: ' 8801 /Users/tester/a2orca/app/.build/A2Orca.app/Contents/MacOS/A2Orca --background\n',
          stderr: '',
          timedOut: false
        }
      }
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.0.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: true,
            helperPids: [8801],
            accessibilityTrusted: null,
            screenCaptureGranted: null,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: null
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })

  const stopRes = await svc.stopHelper()
  assert.equal(stopRes.ok, false)
  assert.match(stopRes.message, /\/Applications/)

  const restartRes = await svc.restartHelper()
  assert.equal(restartRes.ok, false)
  assert.match(restartRes.message, /\/Applications/)
})

test('restartHelper succeeds only after old PID stops and a new distinct installed PID appears', async () => {
  let currentPid: number | null = 9001
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    sleep: async () => {},
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V3
      throw new Error('ENOENT')
    },
    killProcess: (pid) => {
      if (pid === currentPid) currentPid = null
    },
    execFile: async (file, args) => {
      if (file === '/usr/bin/open') {
        currentPid = 9002
        return { code: 0, stdout: '', stderr: '', timedOut: false }
      }
      if (file === '/bin/ps') {
        return {
          code: 0,
          stdout: currentPid
            ? ` ${currentPid} /Applications/A2Orca.app/Contents/MacOS/A2Orca --background\n`
            : '',
          stderr: '',
          timedOut: false
        }
      }
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.0.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: currentPid !== null,
            helperPids: currentPid !== null ? [currentPid] : [],
            accessibilityTrusted: currentPid !== null ? true : null,
            screenCaptureGranted: currentPid !== null ? true : null,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: null
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })

  const res = await svc.restartHelper()
  assert.equal(res.ok, true)
  assert.deepEqual(res.snapshot?.helperPids, [9002])
})

test('formatLocalDateTime converts UTC ISO timestamps to local timezone YYYY-MM-DD HH:mm:ss and handles invalid strings', () => {
  const iso = '2026-12-15T02:55:07.123Z'
  const d = new Date(iso)
  const pad = (n: number) => String(n).padStart(2, '0')
  const expected = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`

  assert.equal(formatLocalDateTime(iso), expected)
  assert.equal(formatLocalDateTime(''), '—')
  assert.equal(formatLocalDateTime('not-a-date'), 'not-a-date')
})

test('openHistoryChat validates chatId, strips non-whitelisted ORCA_* env, and invokes orca bot chats open via execFile', async () => {
  const calls: { file: string; args: readonly string[]; env: Record<string, string> }[] = []
  let nextResult: ExecResult = {
    code: 0,
    stdout: JSON.stringify({ ok: true, result: { opened: true } }),
    stderr: '',
    timedOut: false
  }

  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    env: {
      HOME: '/Users/tester',
      PATH: '/usr/bin:/bin',
      ORCA_CLI_COMMAND: '/Applications/Orca.app/Contents/Resources/bin/orca',
      ORCA_SESSION_ID: 'strip-me',
      ORCA_ENVIRONMENT: 'remote-strip',
      ORCA_PAIRING_CODE: 'pair-strip'
    },
    isExecutable: async (p) => p === '/Applications/Orca.app/Contents/Resources/bin/orca',
    execFile: async (file, args, opts) => {
      calls.push({ file, args, env: opts.env })
      return nextResult
    }
  })

  const missingChat = await svc.openHistoryChat({ bot: '主', chatId: '' })
  assert.equal(missingChat.ok, false)
  assert.match(missingChat.message, /没有对应的 Orca 会话/)
  assert.equal(calls.length, 0)

  const okRes = await svc.openHistoryChat({
    bot: '主',
    chatId: '002a0215-9988-4ec3-9044-19547a40c21a'
  })
  assert.equal(okRes.ok, true)
  assert.match(okRes.message, /主/)
  assert.equal(calls.length, 1)
  assert.equal(calls[0].file, '/Applications/Orca.app/Contents/Resources/bin/orca')
  assert.deepEqual(calls[0].args, [
    'bot',
    'chats',
    'open',
    '--environment',
    'local',
    '--bot',
    '主',
    '--chat',
    '002a0215-9988-4ec3-9044-19547a40c21a',
    '--focus',
    '--json'
  ])
  assert.equal(calls[0].env.ORCA_SESSION_ID, undefined)
  assert.equal(calls[0].env.ORCA_ENVIRONMENT, undefined)
  assert.equal(calls[0].env.ORCA_PAIRING_CODE, undefined)
  assert.equal(calls[0].env.ORCA_CLI_COMMAND, '/Applications/Orca.app/Contents/Resources/bin/orca')

  nextResult = {
    code: 1,
    stdout: JSON.stringify({ ok: false, error: { code: 'invalid_argument', message: 'chat not found' } }),
    stderr: '',
    timedOut: false
  }
  const failRes = await svc.openHistoryChat({ bot: '主', chatId: 'missing-id' })
  assert.equal(failRes.ok, false)
  assert.match(failRes.message, /chat not found/)
})


test('resolveDefaultBotName：配置有效优先 → 存在「主」兼容 → 存在「总管」兜底 → 列表第一个 → 空列表返回空', () => {
  assert.equal(resolveDefaultBotName(['助理', '翻译'], '翻译'), '翻译')
  assert.equal(resolveDefaultBotName(['助理', '翻译'], '已删除'), '助理')
  assert.equal(resolveDefaultBotName(['助理', '主', '翻译'], null), '主')
  assert.equal(resolveDefaultBotName(['助理', '翻译'], null), '助理')
  assert.equal(resolveDefaultBotName([], '主'), '')
  assert.equal(resolveDefaultBotName([], null), '')
  assert.equal(resolveDefaultBotName(['总管', '助理'], '主'), '总管')
  assert.equal(resolveDefaultBotName(['A2ORCA', '总管'], ''), '总管')
  assert.equal(resolveDefaultBotName(['A2ORCA', '总管'], '已删除'), '总管')
  assert.equal(resolveDefaultBotName(['主', '总管', '助理'], ''), '主')
  assert.equal(resolveDefaultBotName(['总管', '翻译'], '翻译'), '翻译')
})

test('listHistory 缺 bot 字段时不硬编码「主」', async () => {
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    pathExists: async () => true,
    readDir: async () => ['20261215T010000000Z-no-bot.json'],
    readTextFile: async (p) => {
      if (p.endsWith('no-bot.json')) {
        return JSON.stringify({
          id: '20261215T010000000Z-no-bot',
          status: 'sent',
          createdAt: '2026-12-15T01:00:00.000Z',
          updatedAt: '2026-12-15T01:00:01.000Z',
          attempts: 1,
          subject: '缺 bot 字段',
          body: '来源：Safari\n\n指令：测试',
          chatMode: 'new'
        })
      }
      throw new Error('ENOENT')
    }
  })
  const res = await svc.listHistory()
  assert.equal(res.entries.length, 1)
  assert.notEqual(res.entries[0].bot, '主')
  assert.equal(res.entries[0].bot, '未知 Bot')
})


test('Bot 枚举：统一跳过 paused/meta.paused/group-bot/无名/同名，按名称码点排序并与默认 Bot 解析一致', async () => {
  const entries = ['bot-99', 'bot-00', 'bot-000', 'group-bot-001', 'bot-50', 'bot-03', 'bot-001']
  const metas: Record<string, unknown> = {
    'bot-000': { name: '主', agent: 'pi', paused: true },
    'bot-001': { name: 'AAA元暂停', agent: 'pi', meta: { paused: true } },
    'group-bot-001': { name: 'AAA群聊', agent: 'pi' },
    'bot-00': { name: '翻译', agent: 'pi' },
    'bot-50': { name: '翻译', agent: 'pi' },
    'bot-99': { name: '助理', agent: 'pi' },
    'bot-03': { name: '  ', agent: 'pi' }
  }
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => entries,
    readTextFile: async (p) => {
      const match = /\/([^/]+)\/bot\.json$/.exec(p)
      if (match && Object.prototype.hasOwnProperty.call(metas, match[1])) {
        return JSON.stringify(metas[match[1]])
      }
      throw new Error('ENOENT')
    },
    execFile: async () => ({ code: 0, stdout: '', stderr: '', timedOut: false })
  })
  const snap = await svc.getSnapshot()
  assert.deepEqual(snap.bots, ['助理', '翻译'])
  assert.equal(snap.targetBot, '助理')
})


test('Bot 枚举：paused-only 目录返回空列表且不复活缓存/主 Bot', async () => {
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => ['bot-000', 'group-bot-001', 'bot-03'],
    readTextFile: async (p) => {
      if (p.endsWith('/bot-000/bot.json')) return JSON.stringify({ name: '主', paused: true })
      if (p.endsWith('/group-bot-001/bot.json')) return JSON.stringify({ name: '群聊' })
      if (p.endsWith('/bot-03/bot.json')) return JSON.stringify({ name: '  ' })
      throw new Error('ENOENT')
    },
    execFile: async () => ({ code: 0, stdout: '', stderr: '', timedOut: false })
  })
  const snap = await svc.getSnapshot()
  assert.deepEqual(snap.bots, [])
  assert.equal(snap.targetBot, null)
})

test('Bot 枚举 trim：保留 U+200B/U+0085，按 ECMAScript trim 裁普通空白', async () => {
  const metas: Record<string, unknown> = {
    'bot-01': { name: '\u200B助理' },
    'bot-02': { name: ' \t翻译\n' },
    'bot-03': { name: '\u0085助手' }
  }
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => ['bot-03', 'bot-01', 'bot-02'],
    readTextFile: async (p) => {
      const match = /\/([^/]+)\/bot\.json$/.exec(p)
      if (match && Object.prototype.hasOwnProperty.call(metas, match[1])) {
        return JSON.stringify(metas[match[1]])
      }
      throw new Error('ENOENT')
    },
    execFile: async () => ({ code: 0, stdout: '', stderr: '', timedOut: false })
  })
  const snap = await svc.getSnapshot()
  assert.deepEqual(snap.bots, ['\u0085助手', '\u200B助理', '翻译'])
})

test('Bot 枚举同名：Unicode 规范等价但标量不同的名字均保留，不按 JS 等价或归一化合并', async () => {
  const metas: Record<string, unknown> = {
    'bot-a': { name: 'cafe\u0301' },
    'bot-b': { name: 'caf\u00E9' }
  }
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => ['bot-b', 'bot-a'],
    readTextFile: async (p) => {
      const match = /\/([^/]+)\/bot\.json$/.exec(p)
      if (match && Object.prototype.hasOwnProperty.call(metas, match[1])) {
        return JSON.stringify(metas[match[1]])
      }
      throw new Error('ENOENT')
    },
    execFile: async () => ({ code: 0, stdout: '', stderr: '', timedOut: false })
  })
  const snap = await svc.getSnapshot()
  assert.deepEqual(snap.bots, ['cafe\u0301', 'caf\u00e9'])
})

test('Bot 枚举隐藏目录：只跳过点前缀，chflags hidden 的普通目录仍收录', async () => {
  const metas: Record<string, unknown> = {
    'normal-bot': { name: '正常' },
    'hidden-flag-bot': { name: '隐藏标记' },
    '.git': { name: '点Git' },
    '.hidden-dot': { name: '点隐藏' },
    'group-bot-001': { name: '群聊' }
  }
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => ['hidden-flag-bot', '.git', 'normal-bot', 'group-bot-001', '.hidden-dot'],
    readTextFile: async (p) => {
      const match = /\/([^/]+)\/bot\.json$/.exec(p)
      if (match && Object.prototype.hasOwnProperty.call(metas, match[1])) {
        return JSON.stringify(metas[match[1]])
      }
      throw new Error('ENOENT')
    },
    execFile: async () => ({ code: 0, stdout: '', stderr: '', timedOut: false })
  })
  const snap = await svc.getSnapshot()
  assert.deepEqual(snap.bots, ['正常', '隐藏标记'])
})


test('Bot 默认解析：唯一 Bot 为 NFD 名、config.targetBot 为 NFC 等价名时返回真实 NFD 名', async () => {
  const nfd = 'cafe\u0301'
  const nfc = 'caf\u00E9'
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => false,
    readDir: async () => ['bot-a'],
    readTextFile: async (p) => {
      if (p.endsWith('/bot-a/bot.json')) return JSON.stringify({ name: nfd })
      if (p.endsWith('config.json')) return JSON.stringify({ targetBot: nfc })
      throw new Error('ENOENT')
    },
    execFile: async () => ({ code: 0, stdout: '', stderr: '', timedOut: false })
  })
  const snap = await svc.getSnapshot()
  assert.deepEqual(snap.bots, [nfd])
  assert.equal(snap.targetBot, nfd)
  assert.notEqual(snap.targetBot, nfc)
})

test('getSnapshot parses triggerShortcut fields from --status-json and defaults missing fields to double-option inactive', async () => {
  function makeSvc(settings: Record<string, unknown>) {
    return createA2OrcaService({
      homeDir: '/Users/tester',
      isExecutable: async () => true,
      readDir: async () => [],
      readTextFile: async (p) => {
        if (p.endsWith('Info.plist')) return PLIST_V35
        throw new Error('ENOENT')
      },
      execFile: async (_file, args) => {
        if (args[0] === '--status-json') {
          return {
            code: 0,
            stdout: JSON.stringify({
              version: '3.5.0',
              bundleIdentifier: 'com.onorca.entry',
              helperRunning: true,
              helperPids: [1001],
              accessibilityTrusted: true,
              screenCaptureGranted: true,
              settings
            }),
            stderr: '',
            timedOut: false
          }
        }
        return { code: 0, stdout: '', stderr: '', timedOut: false }
      }
    })
  }

  const active = await makeSvc({
    defaultNewChat: true,
    autoAppShot: true,
    showInDock: false,
    launchAtLogin: false,
    targetBot: null,
    triggerShortcut: '⌥⌘J',
    triggerShortcutDisplay: '⌥⌘J',
    triggerShortcutStatus: 'active',
    triggerShortcutMessage: '⌥⌘J 已生效（Carbon 全局热键，无需辅助功能权限）。'
  }).getSnapshot()
  assert.equal(active.settings.triggerShortcut, '⌥⌘J')
  assert.equal(active.settings.triggerShortcutDisplay, '⌥⌘J')
  assert.equal(active.settings.triggerShortcutStatus, 'active')
  assert.match(active.settings.triggerShortcutMessage ?? '', /已生效/)

  const conflict = await makeSvc({
    defaultNewChat: true,
    autoAppShot: true,
    showInDock: false,
    launchAtLogin: false,
    targetBot: null,
    triggerShortcut: 'double-option',
    triggerShortcutDisplay: '双击 ⌥',
    triggerShortcutStatus: 'conflict',
    triggerShortcutMessage: '⌥⌘J 已被其他程序占用；已回退并保留上一个可用快捷键：双击 ⌥。'
  }).getSnapshot()
  assert.equal(conflict.settings.triggerShortcutStatus, 'conflict')
  assert.match(conflict.settings.triggerShortcutMessage ?? '', /占用/)

  const legacy = await makeSvc({
    defaultNewChat: true,
    autoAppShot: true,
    showInDock: false,
    launchAtLogin: false,
    targetBot: null
  }).getSnapshot()
  assert.equal(legacy.settings.triggerShortcut, 'double-option')
  assert.equal(legacy.settings.triggerShortcutDisplay, '双击 ⌥')
  assert.equal(legacy.settings.triggerShortcutStatus, 'inactive')
  assert.match(legacy.settings.triggerShortcutMessage ?? '', /尚未上报/)
})

test('3.0-3.4 cliSupported stays true but triggerShortcutSupported is false and shortcut actions prompt upgrade', async () => {
  const calls: { args: readonly string[] }[] = []
  const oldSvc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V34
      throw new Error('ENOENT')
    },
    execFile: async (_file, args) => {
      calls.push({ args })
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.4.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: true,
            helperPids: [1001],
            accessibilityTrusted: true,
            screenCaptureGranted: true,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: null
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })
  const snap = await oldSvc.getSnapshot()
  assert.equal(snap.installed, true)
  assert.equal(snap.cliSupported, true)
  assert.equal(snap.version, '3.4.0')
  assert.equal(snap.triggerShortcutSupported, false)
  assert.equal(snap.settings.triggerShortcutStatus, 'inactive')
  assert.match(snap.settings.triggerShortcutMessage ?? '', /3\.5\.0/)

  const before = calls.length
  const setRes = await oldSvc.setTriggerShortcut('option+command+j')
  assert.equal(setRes.ok, false)
  assert.match(setRes.message, /3\.5\.0/)
  const recRes = await oldSvc.recordTriggerShortcut()
  assert.equal(recRes.ok, false)
  assert.match(recRes.message, /3\.5\.0/)
  assert.equal(calls.length, before)
})

test('setTriggerShortcut validates, canonicalizes args, maps conflict exit to failure, and recordTriggerShortcut triggers helper', async () => {
  const calls: { args: readonly string[] }[] = []
  let failWithConflict = false
  let statusShortcut = 'double-option'
  let statusStatus = 'active'
  let statusMessage = '双击 ⌥ 已生效。'
  const svc = createA2OrcaService({
    homeDir: '/Users/tester',
    isExecutable: async () => true,
    readDir: async () => [],
    readTextFile: async (p) => {
      if (p.endsWith('Info.plist')) return PLIST_V35
      throw new Error('ENOENT')
    },
    execFile: async (_file, args) => {
      calls.push({ args })
      if (args[0] === '--set-pref' && args[1] === 'triggerShortcut') {
        if (failWithConflict) {
          statusStatus = 'conflict'
          statusMessage = '⌥⌘J 已被其他程序占用（status=-9878）；已回退并保留上一个可用快捷键：双击 ⌥。'
          return { code: 1, stdout: '', stderr: statusMessage, timedOut: false }
        }
        statusShortcut = args[2]
        statusStatus = 'active'
        statusMessage = `${args[2]} 已生效。`
        return { code: 0, stdout: JSON.stringify({ ok: true, key: 'triggerShortcut', value: args[2] }), stderr: '', timedOut: false }
      }
      if (args[0] === '--status-json') {
        return {
          code: 0,
          stdout: JSON.stringify({
            version: '3.5.0',
            bundleIdentifier: 'com.onorca.entry',
            helperRunning: true,
            helperPids: [1001],
            accessibilityTrusted: true,
            screenCaptureGranted: true,
            settings: {
              defaultNewChat: true,
              autoAppShot: true,
              showInDock: false,
              launchAtLogin: false,
              targetBot: null,
              triggerShortcut: statusShortcut,
              triggerShortcutDisplay: statusShortcut === 'double-option' ? '双击 ⌥' : statusShortcut,
              triggerShortcutStatus: statusStatus,
              triggerShortcutMessage: statusMessage
            }
          }),
          stderr: '',
          timedOut: false
        }
      }
      if (args[0] === '--trigger') {
        return { code: 0, stdout: '', stderr: '', timedOut: false }
      }
      return { code: 0, stdout: '', stderr: '', timedOut: false }
    }
  })

  const bad = await svc.setTriggerShortcut('hyper+O')
  assert.equal(bad.ok, false)
  assert.match(bad.message, /非法唤起快捷键/)
  assert.equal(calls.length, 0)

  const reserved = await svc.setTriggerShortcut('option+command+space')
  assert.equal(reserved.ok, false)
  assert.match(reserved.message, /系统占用/)
  assert.equal(calls.length, 0)

  const ok = await svc.setTriggerShortcut('option+command+j')
  assert.equal(ok.ok, true)
  assert.equal(ok.snapshot?.settings.triggerShortcut, '⌥⌘J')
  assert.ok(calls.some((c) => c.args.join(' ') === '--set-pref triggerShortcut ⌥⌘J'))

  failWithConflict = true
  const conflict = await svc.setTriggerShortcut('⌥⌘J')
  assert.equal(conflict.ok, false)
  assert.match(conflict.message, /占用/)
  assert.equal(conflict.snapshot?.settings.triggerShortcutStatus, 'conflict')

  const rec = await svc.recordTriggerShortcut()
  assert.equal(rec.ok, true)
  assert.ok(calls.some((c) => c.args.join(' ') === '--trigger recordShortcut'))
})
