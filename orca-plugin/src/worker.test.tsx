import { assert, mockHost, mountWorker, test } from 'orca/testing'
import type { A2OrcaService } from './a2orcaService.ts'
import type { A2OrcaSnapshot, HistoryResult } from './protocol.ts'
import { buildStatusBarPatch, createWorkerModule } from './worker.ts'

function makeSnapshot(overrides: Partial<A2OrcaSnapshot> = {}): A2OrcaSnapshot {
  return {
    installed: true,
    cliSupported: true,
    triggerShortcutSupported: true,
    appPath: '/Applications/A2Orca.app',
    version: '3.5.0',
    bundleIdentifier: 'com.onorca.entry',
    helperRunning: true,
    helperPids: [4321],
    accessibilityTrusted: true,
    screenCaptureGranted: true,
    settings: {
      defaultNewChat: true,
      autoAppShot: true,
      showInDock: false,
      launchAtLogin: false,
      targetBot: '主'
    },
    bots: ['主', '开发'],
    targetBot: '主',
    checkedAt: 1000,
    error: null,
    ...overrides
  }
}

function makeHistory(overrides: Partial<HistoryResult> = {}): HistoryResult {
  return {
    entries: [],
    stats: { total: 0, sent: 0, failed: 0, pending: 0 },
    inspectedFiles: 0,
    outboxDir: '/tmp/outbox',
    ...overrides
  }
}

test('buildStatusBarPatch maps healthy, missing-permissions, pending-null, and stopped states accurately', () => {
  const healthy = buildStatusBarPatch(makeSnapshot())
  assert.equal(healthy.id, 'a2orca-status')
  assert.equal(healthy.tone, 'success')
  assert.equal(healthy.text, 'A2Orca')

  const missingPerm = buildStatusBarPatch(makeSnapshot({ screenCaptureGranted: false }))
  assert.equal(missingPerm.tone, 'warning')
  assert.equal(missingPerm.text, 'A2Orca · 待授权')

  const pendingPerm = buildStatusBarPatch(
    makeSnapshot({ accessibilityTrusted: null, screenCaptureGranted: null })
  )
  assert.equal(pendingPerm.tone, 'neutral')
  assert.equal(pendingPerm.text, 'A2Orca · 检测中')

  const stopped = buildStatusBarPatch(
    makeSnapshot({
      helperRunning: false,
      helperPids: [],
      accessibilityTrusted: null,
      screenCaptureGranted: null
    })
  )
  assert.equal(stopped.tone, 'neutral')
  assert.equal(stopped.text, 'A2Orca · 未启动')
})

test('worker handles panel requests, updates status bar, executes commands, and never auto-starts helper on activate', async () => {
  let current = makeSnapshot({ helperRunning: false, helperPids: [] })
  let startCalls = 0
  let stopCalls = 0
  let restartCalls = 0
  let triggerCalls: string[] = []
  let privacyCalls: string[] = []
  let retryCalls: (string | undefined)[] = []
  let openChatCalls: { bot: string; chatId: string }[] = []

  const service: A2OrcaService = {
    getSnapshot: async () => current,
    startHelper: async () => {
      startCalls += 1
      current = makeSnapshot({ helperRunning: true, helperPids: [7777] })
      return { ok: true, message: '已启动', snapshot: current }
    },
    stopHelper: async () => {
      stopCalls += 1
      current = makeSnapshot({ helperRunning: false, helperPids: [] })
      return { ok: true, message: '已停止', snapshot: current }
    },
    restartHelper: async () => {
      restartCalls += 1
      current = makeSnapshot({ helperRunning: true, helperPids: [8888] })
      return { ok: true, message: '已重启', snapshot: current }
    },
    setTargetBot: async (bot) => {
      current = makeSnapshot({ ...current, targetBot: bot, settings: { ...current.settings, targetBot: bot } })
      return { ok: true, message: `已切换至 ${bot}`, snapshot: current }
    },
    setPref: async (key, value) => {
      current = makeSnapshot({ ...current, settings: { ...current.settings, [key]: value } })
      return { ok: true, message: `已设置 ${key}`, snapshot: current }
    },
    setTriggerShortcut: async (shortcut) => {
      current = makeSnapshot({ ...current, settings: { ...current.settings, triggerShortcut: shortcut } })
      return { ok: true, message: `已切换 ${shortcut}`, snapshot: current }
    },
    recordTriggerShortcut: async () => ({ ok: true, message: '已打开录制浮窗' }),
    openPrivacy: async (kind) => {
      privacyCalls.push(kind)
      return { ok: true, message: `已打开 ${kind}` }
    },
    triggerHelper: async (kind) => {
      triggerCalls.push(kind)
      return { ok: true, message: `已触发 ${kind}` }
    },
    listHistory: async () => makeHistory(),
    retryHistory: async (id) => {
      retryCalls.push(id)
      return { ok: true, message: '重发完成', history: makeHistory() }
    },
    openHistoryChat: async (params) => {
      openChatCalls.push(params)
      return { ok: true, message: `已跳转到「${params.bot}」对应会话。` }
    }
  }

  const host = mockHost({ capabilities: ['notifications:show'] })
  const workerModule = createWorkerModule({
    service,
    enablePolling: false,
    refreshOnActivate: true
  })
  const worker = await mountWorker(workerModule, { host })

  // activate() must NEVER start/stop/restart helper
  assert.equal(startCalls, 0)
  assert.equal(stopCalls, 0)
  assert.equal(restartCalls, 0)

  const snap = await worker.request('a2orca.getSnapshot')
  assert.equal(snap.helperRunning, false)

  const started = await worker.request('a2orca.startHelper')
  assert.equal(started.ok, true)
  assert.equal(startCalls, 1)

  const prefRes = await worker.request('a2orca.setPref', { key: 'showInDock', value: true })
  assert.equal(prefRes.ok, true)
  assert.equal(prefRes.snapshot?.settings.showInDock, true)

  const botRes = await worker.request('a2orca.setTargetBot', { bot: '开发' })
  assert.equal(botRes.ok, true)
  assert.equal(botRes.snapshot?.targetBot, '开发')

  await worker.request('a2orca.openPrivacy', { kind: 'accessibility' })
  await worker.request('a2orca.triggerHelper', { kind: 'compose' })
  await worker.request('a2orca.retryHistory', { id: 'entry-1' })
  const openChatRes = await worker.request('a2orca.openChat', { bot: '主', chatId: 'chat-abc' })
  assert.equal(openChatRes.ok, true)

  const openMsg = await worker.command('a2orca.openPanel')
  assert.match(String(openMsg), /A2Orca/)
  await worker.command('a2orca.restartHelper')
  await worker.command('a2orca.triggerShot')
  await worker.command('a2orca.retryFailed')

  assert.equal(restartCalls, 1)
  assert.deepEqual(privacyCalls, ['accessibility'])
  assert.deepEqual(triggerCalls, ['compose', 'shot'])
  assert.deepEqual(retryCalls, ['entry-1', undefined])
  assert.deepEqual(openChatCalls, [{ bot: '主', chatId: 'chat-abc' }])
  assert.ok(worker.host.callsOf('statusBar.update').length >= 4)
  assert.ok(worker.host.callsOf('notifications.show').length >= 3)
  assert.ok(worker.posts.some((p) => p.event === 'a2orca.snapshot'))
  assert.ok(worker.posts.some((p) => p.event === 'a2orca.historyChanged'))
  assert.deepEqual(worker.refusals, [])

  await worker.deactivate()
})

test('worker initial/poll refresh posts a2orca.snapshot to open panels', async () => {
  const snap = makeSnapshot({ accessibilityTrusted: true, screenCaptureGranted: true })
  const service: A2OrcaService = {
    getSnapshot: async () => snap,
    startHelper: async () => ({ ok: true, message: 'ok', snapshot: snap }),
    stopHelper: async () => ({ ok: true, message: 'ok', snapshot: snap }),
    restartHelper: async () => ({ ok: true, message: 'ok', snapshot: snap }),
    setTargetBot: async () => ({ ok: true, message: 'ok', snapshot: snap }),
    setPref: async () => ({ ok: true, message: 'ok', snapshot: snap }),
    setTriggerShortcut: async () => ({ ok: true, message: 'ok', snapshot: snap }),
    recordTriggerShortcut: async () => ({ ok: true, message: 'ok' }),
    openPrivacy: async () => ({ ok: true, message: 'ok' }),
    triggerHelper: async () => ({ ok: true, message: 'ok' }),
    listHistory: async () => makeHistory(),
    retryHistory: async () => ({ ok: true, message: 'ok', history: makeHistory() }),
    openHistoryChat: async () => ({ ok: true, message: 'ok' })
  }

  const host = mockHost({ capabilities: ['notifications:show'] })
  const workerModule = createWorkerModule({
    service,
    enablePolling: false,
    refreshOnActivate: true
  })
  const worker = await mountWorker(workerModule, { host })
  await new Promise((resolve) => setTimeout(resolve, 10))
  assert.ok(worker.posts.some((p) => p.event === 'a2orca.snapshot'))
  await worker.deactivate()
})

test('buildStatusBarPatch surfaces shortcut conflict/error and uses the configured shortcut display', () => {
  const conflict = buildStatusBarPatch(
    makeSnapshot({
      settings: {
        ...makeSnapshot().settings,
        triggerShortcut: '⌥⌘J',
        triggerShortcutDisplay: '⌥⌘J',
        triggerShortcutStatus: 'conflict',
        triggerShortcutMessage: '⌥⌘J 已被其他程序占用（status=-9878）'
      }
    })
  )
  assert.equal(conflict.tone, 'warning')
  assert.match(conflict.text, /快捷键冲突/)
  assert.match(conflict.tooltip, /占用/)

  const error = buildStatusBarPatch(
    makeSnapshot({
      settings: {
        ...makeSnapshot().settings,
        triggerShortcutStatus: 'error',
        triggerShortcutMessage: '组合键注册失败'
      }
    })
  )
  assert.equal(error.tone, 'warning')
  assert.match(error.text, /快捷键异常/)

  const combo = buildStatusBarPatch(
    makeSnapshot({
      settings: {
        ...makeSnapshot().settings,
        triggerShortcut: '⌥⌘J',
        triggerShortcutDisplay: '⌥⌘J',
        triggerShortcutStatus: 'active'
      }
    })
  )
  assert.match(combo.tooltip, /⌥⌘J 派活/)
})

test('worker validates and forwards setTriggerShortcut / recordTriggerShortcut requests', async () => {
  let current = makeSnapshot()
  const shortcutCalls: string[] = []
  let recordCalls = 0
  const service: A2OrcaService = {
    getSnapshot: async () => current,
    startHelper: async () => ({ ok: true, message: 'ok', snapshot: current }),
    stopHelper: async () => ({ ok: true, message: 'ok', snapshot: current }),
    restartHelper: async () => ({ ok: true, message: 'ok', snapshot: current }),
    setTargetBot: async () => ({ ok: true, message: 'ok', snapshot: current }),
    setPref: async () => ({ ok: true, message: 'ok', snapshot: current }),
    setTriggerShortcut: async (shortcut) => {
      shortcutCalls.push(shortcut)
      current = makeSnapshot({
        settings: {
          ...current.settings,
          triggerShortcut: shortcut,
          triggerShortcutStatus: 'active'
        }
      })
      return { ok: true, message: `已切换为 ${shortcut}`, snapshot: current }
    },
    recordTriggerShortcut: async () => {
      recordCalls += 1
      return { ok: true, message: '已打开录制浮窗' }
    },
    openPrivacy: async () => ({ ok: true, message: 'ok' }),
    triggerHelper: async () => ({ ok: true, message: 'ok' }),
    listHistory: async () => makeHistory(),
    retryHistory: async () => ({ ok: true, message: 'ok', history: makeHistory() }),
    openHistoryChat: async () => ({ ok: true, message: 'ok' })
  }
  const host = mockHost({ capabilities: ['notifications:show'] })
  const worker = await mountWorker(
    createWorkerModule({ service, enablePolling: false, refreshOnActivate: false }),
    { host }
  )

  const invalid = await worker.request('a2orca.setTriggerShortcut', { shortcut: '   ' })
  assert.equal(invalid.ok, false)
  assert.equal(shortcutCalls.length, 0)

  const ok = await worker.request('a2orca.setTriggerShortcut', { shortcut: '⌥⌘J' })
  assert.equal(ok.ok, true)
  assert.deepEqual(shortcutCalls, ['⌥⌘J'])
  assert.equal(ok.snapshot?.settings.triggerShortcut, '⌥⌘J')
  assert.ok(worker.posts.some((p) => p.event === 'a2orca.snapshot'))

  const rec = await worker.request('a2orca.recordTriggerShortcut')
  assert.equal(rec.ok, true)
  assert.equal(recordCalls, 1)
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})
