import { afterEach, assert, mockHost, mount, test, type TestPanel } from 'orca/testing'
import * as panel from './panel'
import type { A2OrcaSnapshot, HistoryResult } from './protocol.ts'

let view: TestPanel | undefined
afterEach(async () => {
  if (view) {
    await view.unmount()
    view = undefined
  }
})

function makeSnapshot(overrides: Partial<A2OrcaSnapshot> = {}): A2OrcaSnapshot {
  return {
    installed: true,
    cliSupported: true,
    appPath: '/Applications/A2Orca.app',
    version: '3.0.0',
    bundleIdentifier: 'com.onorca.entry',
    helperRunning: true,
    helperPids: [4102],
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
    checkedAt: 1797264000000,
    error: null,
    ...overrides
  }
}

function makeHistory(): HistoryResult {
  return {
    entries: [
      {
        id: '20261215T010500000Z-fail1',
        status: 'failed',
        createdAt: '2026-12-15T01:05:00.000Z',
        updatedAt: '2026-12-15T01:05:03.000Z',
        attempts: 2,
        bot: '开发',
        subject: '失败任务摘要',
        body: '来源：Cursor\n\n指令：检查日志',
        source: 'Cursor',
        summary: '失败任务摘要',
        chatMode: 'entry',
        chatId: null,
        messageId: null,
        error: 'orca unreachable'
      },
      {
        id: '20261215T010000000Z-ok1',
        status: 'sent',
        createdAt: '2026-12-15T01:00:00.000Z',
        updatedAt: '2026-12-15T01:00:01.000Z',
        attempts: 1,
        bot: '主',
        subject: '成功任务摘要',
        body: '来源：Safari\n\n指令：汇总新闻',
        source: 'Safari',
        summary: '成功任务摘要',
        chatMode: 'new',
        chatId: 'chat-1',
        messageId: 'msg-1',
        error: null
      }
    ],
    stats: { total: 2, sent: 1, failed: 1, pending: 0 },
    inspectedFiles: 2,
    outboxDir: '/tmp/outbox'
  }
}

test('renders all four control sections and wires actions, settings, and history retry cleanly', async () => {
  let snap = makeSnapshot()
  const history = makeHistory()
  const prefWrites: { key: string; value: boolean }[] = []
  const botWrites: string[] = []
  const triggers: string[] = []
  const retries: (string | undefined)[] = []

  const host = mockHost({
    requests: {
      'a2orca.getSnapshot': () => snap,
      'a2orca.listHistory': () => history,
      'a2orca.setPref': ({ key, value }) => {
        prefWrites.push({ key, value })
        snap = { ...snap, settings: { ...snap.settings, [key]: value } }
        return { ok: true, message: `已更新 ${key}`, snapshot: snap }
      },
      'a2orca.setTargetBot': ({ bot }) => {
        botWrites.push(bot)
        snap = { ...snap, targetBot: bot, settings: { ...snap.settings, targetBot: bot } }
        return { ok: true, message: `已切换至 ${bot}`, snapshot: snap }
      },
      'a2orca.triggerHelper': ({ kind }) => {
        triggers.push(kind)
        return { ok: true, message: `已触发 ${kind}` }
      },
      'a2orca.retryHistory': (input) => {
        retries.push(input?.id)
        return { ok: true, message: '重发完成', history }
      }
    }
  })

  view = await mount(panel, { host })

  assert.ok(view.find({ text: '运行中' }))
  assert.ok(view.find({ text: /失败任务摘要/ }))
  assert.ok(view.find({ text: /orca unreachable/ }))

  await view.select({ label: '默认目标 Bot' }, '开发')
  await view.select({ label: '默认 Enter 投递方式' }, 'entry')
  await view.toggle({ label: '默认附带窗口截图（AppShot）' })
  await view.toggle({ label: '开机自动启动' })
  await view.toggle({ label: '在 Dock 显示图标' })

  await view.press({ role: 'button', text: '框选截图' })
  await view.press({ role: 'button', text: '试着派活' })
  await view.press({ role: 'button', text: '重发此条' })
  await view.press({ role: 'button', text: '重发全部失败' })

  assert.deepEqual(botWrites, ['开发'])
  assert.deepEqual(prefWrites, [
    { key: 'defaultNewChat', value: false },
    { key: 'autoAppShot', value: false },
    { key: 'launchAtLogin', value: true },
    { key: 'showInDock', value: true }
  ])
  assert.deepEqual(triggers, ['shot', 'compose'])
  assert.deepEqual(retries, ['20261215T010500000Z-fail1', undefined])

  // Selecting the second history entry switches detail view
  await view.press({ text: /成功任务摘要/ })
  assert.ok(view.find({ text: /汇总新闻/ }))

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('renders uninstalled fallback state and disables helper-only controls', async () => {
  const host = mockHost({
    requests: {
      'a2orca.getSnapshot': () =>
        makeSnapshot({
          installed: false,
          cliSupported: false,
          version: null,
          helperRunning: false,
          helperPids: [],
          accessibilityTrusted: false,
          screenCaptureGranted: false,
          bots: [],
          targetBot: null
        }),
      'a2orca.listHistory': () => ({
        entries: [],
        stats: { total: 0, sent: 0, failed: 0, pending: 0 },
        inspectedFiles: 0,
        outboxDir: '/tmp/outbox'
      })
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: '未安装' }))
  assert.ok(view.find({ text: /install\.sh/ }))
  assert.ok(view.find({ label: '暂无发送记录' }))
  assert.equal(view.find({ role: 'button', text: '启动 Helper' })?.disabled, true)
  assert.equal(view.find({ role: 'button', text: '框选截图' })?.disabled, true)
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('renders null permission states truthfully when helper is stopped or awaiting status report, and blocks legacy <3.0.0 controls', async () => {
  const emptyHistory: HistoryResult = {
    entries: [],
    stats: { total: 0, sent: 0, failed: 0, pending: 0 },
    inspectedFiles: 0,
    outboxDir: '/tmp/outbox'
  }

  // 1) Stopped helper: never shows 已授权, explains permissions are checked after start
  const stoppedHost = mockHost({
    requests: {
      'a2orca.getSnapshot': () =>
        makeSnapshot({
          helperRunning: false,
          helperPids: [],
          accessibilityTrusted: null,
          screenCaptureGranted: null
        }),
      'a2orca.listHistory': () => emptyHistory
    }
  })
  view = await mount(panel, { host: stoppedHost })
  assert.equal(view.find({ text: '已授权' }), null)
  assert.ok(view.find({ text: /Helper 未运行，启动后可检测真实权限/ }))
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
  await view.unmount()

  // 2) Running helper with null permissions (just started, awaiting helper-status.json)
  const pendingHost = mockHost({
    requests: {
      'a2orca.getSnapshot': () =>
        makeSnapshot({
          helperRunning: true,
          helperPids: [4102],
          accessibilityTrusted: null,
          screenCaptureGranted: null
        }),
      'a2orca.listHistory': () => emptyHistory
    }
  })
  view = await mount(panel, { host: pendingHost })
  assert.equal(view.find({ text: '已授权' }), null)
  assert.ok(view.find({ text: /待 Helper 上报真实权限，请稍候刷新/ }))
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
  await view.unmount()

  // 3) Legacy <3.0.0 running helper: disables restart and stop buttons
  const legacyHost = mockHost({
    requests: {
      'a2orca.getSnapshot': () =>
        makeSnapshot({
          installed: true,
          cliSupported: false,
          version: '2.3.2',
          helperRunning: true,
          helperPids: [2320],
          accessibilityTrusted: null,
          screenCaptureGranted: null,
          error: '已安装的 A2Orca 版本（2.3.2）低于 3.0.0，请升级后启用原生控制协议。'
        }),
      'a2orca.listHistory': () => emptyHistory
    }
  })
  view = await mount(panel, { host: legacyHost })
  assert.equal(view.find({ role: 'button', text: '重启' })?.disabled, true)
  assert.equal(view.find({ role: 'button', text: '停止' })?.disabled, true)
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})
