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
    triggerShortcutSupported: true,
    appPath: '/Applications/A2Orca.app',
    version: '3.5.0',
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
      },
      {
        id: '20261215T005000000Z-nochat',
        status: 'pending',
        createdAt: '2026-12-15T00:50:00.000Z',
        updatedAt: '2026-12-15T00:50:00.000Z',
        attempts: 0,
        bot: '主',
        subject: '无会话记录摘要',
        body: '来源：Terminal\n\n指令：测试无会话',
        source: 'Terminal',
        summary: '无会话记录摘要',
        chatMode: 'new',
        chatId: null,
        messageId: null,
        error: null
      }
    ],
    stats: { total: 3, sent: 1, failed: 1, pending: 1 },
    inspectedFiles: 3,
    outboxDir: '/tmp/outbox'
  }
}

test('renders all four control sections without detail pane, jumps to Orca chat on click, formats local time, and keeps failed retry', async () => {
  let snap = makeSnapshot()
  const history = makeHistory()
  const prefWrites: { key: string; value: boolean }[] = []
  const botWrites: string[] = []
  const triggers: string[] = []
  const retries: (string | undefined)[] = []
  const openedChats: { bot: string; chatId: string }[] = []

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
      },
      'a2orca.openChat': (input) => {
        openedChats.push(input)
        return { ok: true, message: `已跳转到「${input.bot}」对应会话。` }
      }
    }
  })

  view = await mount(panel, { host })

  // Must NOT render old 记录详情 pane
  assert.equal(view.find({ text: '记录详情' }), null)
  assert.ok(view.find({ text: '运行中' }))
  assert.ok(view.find({ text: /自动路由未命中专职 Bot 时的默认兜底 Bot/ }))
  const failedItem = view.find({ label: '失败任务摘要' })
  assert.ok(failedItem)
  assert.match(String(failedItem.props.description ?? ''), /orca unreachable/)

  // Local timezone formatting check for 2026-12-15T01:00:00.000Z
  const d = new Date('2026-12-15T01:00:00.000Z')
  const pad = (n: number) => String(n).padStart(2, '0')
  const expectedLocalTime = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`
  const okItem = view.find({ label: '成功任务摘要' })
  assert.ok(okItem)
  assert.match(String(okItem.props.description ?? ''), new RegExp(expectedLocalTime))

  await view.select({ label: '默认目标 Bot' }, '开发')
  await view.select({ label: '默认 Enter 投递方式' }, 'entry')
  await view.toggle({ label: '默认附带窗口截图（AppShot）' })
  await view.toggle({ label: '开机自动启动' })
  await view.toggle({ label: '在 Dock 显示图标' })

  await view.press({ role: 'button', text: '框选截图' })
  await view.press({ role: 'button', text: '试着派活' })

  // Clicking history item with chatId jumps straight to Orca chat
  await view.press({ label: '成功任务摘要' })
  assert.deepEqual(openedChats, [{ bot: '主', chatId: 'chat-1' }])

  // Clicking history item without chatId shows clear hint and does not call openChat
  await view.press({ label: '无会话记录摘要' })
  assert.equal(openedChats.length, 1)
  assert.ok(view.find({ text: /没有对应的 Orca 会话/ }))

  // Inline single-item retry and retry-all still work without detail pane
  await view.press({ role: 'button', text: '重发' })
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
          triggerShortcutSupported: false,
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
  assert.ok(view.find({ text: /未检测到已安装的 A2Orca/ }))
  assert.ok(view.find({ text: /3\.5\.0 起支持在此选择双击修饰键或组合键/ }))
  assert.ok(view.find({ text: '需安装' }))
  assert.ok(view.findAll({ type: 'Callout' }).some((callout) => callout.props.title === '请先安装 A2Orca'))
  assert.equal(view.findAll({ type: 'Callout' }).some((callout) => callout.props.title === '请升级 A2Orca'), false)
  assert.equal(view.find({ text: /v未知/ }), null)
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

test('renders configurable shortcut status, switches double modifier / combo presets / typed combo, and triggers recording', async () => {
  let snap = makeSnapshot({
    settings: {
      ...makeSnapshot().settings,
      triggerShortcut: '⌥⌘J',
      triggerShortcutDisplay: '⌥⌘J',
      triggerShortcutStatus: 'conflict',
      triggerShortcutMessage: '⌥⌘J 已被其他程序占用（status=-9878）；已回退并保留上一个可用快捷键：双击 ⌥。'
    }
  })
  const shortcutWrites: string[] = []
  let recordCalls = 0

  const host = mockHost({
    requests: {
      'a2orca.getSnapshot': () => snap,
      'a2orca.listHistory': () => ({
        entries: [],
        stats: { total: 0, sent: 0, failed: 0, pending: 0 },
        inspectedFiles: 0,
        outboxDir: '/tmp/outbox'
      }),
      'a2orca.setTriggerShortcut': ({ shortcut }) => {
        shortcutWrites.push(shortcut)
        const isDouble = shortcut.startsWith('double-')
        snap = makeSnapshot({
          settings: {
            ...snap.settings,
            triggerShortcut: shortcut,
            triggerShortcutDisplay: isDouble ? '双击 ⌘' : shortcut,
            triggerShortcutStatus: 'active',
            triggerShortcutMessage: `${shortcut} 已生效。`
          }
        })
        return { ok: true, message: `已切换为 ${shortcut}`, snapshot: snap }
      },
      'a2orca.recordTriggerShortcut': () => {
        recordCalls += 1
        return { ok: true, message: '已弹出快捷键录制浮窗：请在浮窗里直接按下组合键，保存后自动生效。' }
      }
    }
  })

  view = await mount(panel, { host })
  assert.ok(view.find({ text: '唤起快捷键' }))
  assert.ok(view.find({ text: /当前生效/ }))
  assert.ok(view.find({ text: /⌥⌘J/ }))
  assert.ok(view.find({ text: /已被其他程序占用/ }))
  assert.ok(view.find({ text: /保留上一个可用快捷键/ }))

  // 组合键冲突状态下切到双击修饰键并选择 ⌘
  await view.select({ label: '唤起方式' }, 'double')
  await view.select({ label: '双击修饰键' }, 'double-command')
  assert.deepEqual(shortcutWrites, ['double-command'])

  // 再切到组合键预设 F6
  await view.select({ label: '唤起方式' }, 'combo')
  await view.select({ label: '组合键预设' }, 'F6')
  assert.deepEqual(shortcutWrites, ['double-command', 'F6'])

  // 手动输入并应用组合键
  await view.type({ label: '组合键' }, 'option+command+j', { replace: true })
  await view.press({ role: 'button', text: '应用组合键' })
  assert.deepEqual(shortcutWrites, ['double-command', 'F6', '⌥⌘J'])

  // 直接按下录制按钮调用 helper 的录制浮窗
  await view.press({ role: 'button', text: '直接按下录制' })
  assert.equal(recordCalls, 1)
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('renders upgrade prompt instead of shortcut controls for app 3.0-3.4 (triggerShortcutSupported=false)', async () => {
  const snap = makeSnapshot({
    version: '3.4.0',
    triggerShortcutSupported: false,
    settings: {
      ...makeSnapshot().settings,
      triggerShortcut: 'double-option',
      triggerShortcutDisplay: '双击 ⌥',
      triggerShortcutStatus: 'inactive',
      triggerShortcutMessage: '当前 A2Orca 版本（v3.4.0）不支持自定义唤起快捷键，仍固定为双击 ⌥；请升级至 3.5.0。'
    }
  })
  const host = mockHost({
    requests: {
      'a2orca.getSnapshot': () => snap,
      'a2orca.listHistory': () => ({
        entries: [],
        stats: { total: 0, sent: 0, failed: 0, pending: 0 },
        inspectedFiles: 0,
        outboxDir: '/tmp/outbox'
      })
    }
  })
  view = await mount(panel, { host })
  assert.ok(view.find({ text: '唤起快捷键' }))
  assert.ok(view.findAll({ type: 'Callout' }).some((callout) => callout.props.title === '请升级 A2Orca'))
  assert.ok(view.find({ text: /不支持自定义唤起快捷键/ }))
  assert.ok(view.find({ text: /当前 A2Orca 版本（v3\.4\.0）/ }))
  assert.ok(view.find({ text: /3\.5\.0/ }))
  assert.ok(view.find({ text: '需升级' }))
  assert.equal(view.find({ label: '唤起方式' }), null)
  assert.equal(view.find({ role: 'button', text: '直接按下录制' }), null)
  assert.equal(view.find({ role: 'button', text: '应用组合键' }), null)
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('panel rejects macOS reserved shortcut input locally without calling setTriggerShortcut', async () => {
  let writes = 0
  const host = mockHost({
    requests: {
      'a2orca.getSnapshot': () => makeSnapshot(),
      'a2orca.listHistory': () => ({
        entries: [],
        stats: { total: 0, sent: 0, failed: 0, pending: 0 },
        inspectedFiles: 0,
        outboxDir: '/tmp/outbox'
      }),
      'a2orca.setTriggerShortcut': () => {
        writes += 1
        return { ok: true, message: 'ok' }
      }
    }
  })
  view = await mount(panel, { host })
  await view.select({ label: '唤起方式' }, 'combo')
  await view.type({ label: '组合键' }, 'option+command+space', { replace: true })
  await view.press({ role: 'button', text: '应用组合键' })
  assert.equal(writes, 0)
  assert.ok(view.find({ text: /系统占用/ }))
  assert.deepEqual(view.errors, [])
})
