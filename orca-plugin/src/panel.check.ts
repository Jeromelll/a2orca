import { defineCheck } from 'orca/testing'
import type { A2OrcaSnapshot, HistoryResult } from './protocol.ts'

const baseSnapshot: A2OrcaSnapshot = {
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
    launchAtLogin: true,
    targetBot: '主',
    triggerShortcut: 'double-option',
    triggerShortcutDisplay: '双击 ⌥',
    triggerShortcutStatus: 'active',
    triggerShortcutMessage: '双击 ⌥ 已生效。'
  },
  bots: ['主', '开发', '投研｜周会'],
  targetBot: '主',
  checkedAt: 1797264000000,
  error: null
}

const cleanHistory: HistoryResult = {
  entries: [
    {
      id: '20261215T010000000Z-ok1',
      status: 'sent',
      createdAt: '2026-12-15T01:00:00.000Z',
      updatedAt: '2026-12-15T01:00:01.000Z',
      attempts: 1,
      bot: '主',
      subject: '分析这份季度指标',
      body: '来源：Safari\n\n指令：分析这份季度指标\n\n> 营收同比增长 24%',
      source: 'Safari',
      summary: '分析这份季度指标',
      chatMode: 'new',
      chatId: 'chat-ok-1',
      messageId: 'msg-ok-1',
      error: null
    }
  ],
  stats: { total: 1, sent: 1, failed: 0, pending: 0 },
  inspectedFiles: 1,
  outboxDir: '/Users/example/Library/Application Support/a2orca/outbox'
}

const failedHistory: HistoryResult = {
  entries: [
    {
      id: '20261215T010500000Z-fail1',
      status: 'failed',
      createdAt: '2026-12-15T01:05:00.000Z',
      updatedAt: '2026-12-15T01:05:03.000Z',
      attempts: 2,
      bot: '开发',
      subject: '排查日志超时',
      body: '来源：Cursor\n\n指令：帮我看这段报错',
      source: 'Cursor',
      summary: '排查日志超时',
      chatMode: 'entry',
      chatId: 'chat-dev-1',
      messageId: null,
      error: 'orca runtime unreachable'
    },
    ...cleanHistory.entries
  ],
  stats: { total: 2, sent: 1, failed: 1, pending: 0 },
  inspectedFiles: 2,
  outboxDir: '/Users/example/Library/Application Support/a2orca/outbox'
}

const emptyHistory: HistoryResult = {
  entries: [],
  stats: { total: 0, sent: 0, failed: 0, pending: 0 },
  inspectedFiles: 0,
  outboxDir: '/Users/example/Library/Application Support/a2orca/outbox'
}

export default defineCheck({
  runningHealthy: {
    requests: {
      'a2orca.getSnapshot': baseSnapshot,
      'a2orca.listHistory': cleanHistory
    }
  },
  needsPermissions: {
    requests: {
      'a2orca.getSnapshot': {
        ...baseSnapshot,
        accessibilityTrusted: false,
        screenCaptureGranted: false
      },
      'a2orca.listHistory': emptyHistory
    }
  },
  pendingPermissions: {
    requests: {
      'a2orca.getSnapshot': {
        ...baseSnapshot,
        accessibilityTrusted: null,
        screenCaptureGranted: null
      },
      'a2orca.listHistory': emptyHistory
    }
  },
  oldShortcutVersion: {
    requests: {
      'a2orca.getSnapshot': {
        ...baseSnapshot,
        version: '3.4.0',
        triggerShortcutSupported: false,
        settings: {
          ...baseSnapshot.settings,
          triggerShortcut: 'double-option',
          triggerShortcutDisplay: '双击 ⌥',
          triggerShortcutStatus: 'inactive',
          triggerShortcutMessage: '当前 A2Orca 版本（v3.4.0）不支持自定义唤起快捷键，仍固定为双击 ⌥；请升级至 3.5.0。'
        }
      },
      'a2orca.listHistory': emptyHistory
    }
  },
  shortcutConflict: {
    requests: {
      'a2orca.getSnapshot': {
        ...baseSnapshot,
        settings: {
          ...baseSnapshot.settings,
          triggerShortcut: '⌥⌘J',
          triggerShortcutDisplay: '⌥⌘J',
          triggerShortcutStatus: 'conflict',
          triggerShortcutMessage: '⌥⌘J 已被其他程序占用（status=-9878）；已回退并保留上一个可用快捷键：双击 ⌥。'
        }
      },
      'a2orca.listHistory': emptyHistory
    }
  },
  withFailedHistory: {
    requests: {
      'a2orca.getSnapshot': baseSnapshot,
      'a2orca.listHistory': failedHistory
    }
  },
  legacyVersion: {
    requests: {
      'a2orca.getSnapshot': {
        ...baseSnapshot,
        cliSupported: false,
        triggerShortcutSupported: false,
        version: '2.3.2',
        helperRunning: true,
        helperPids: [2320],
        accessibilityTrusted: null,
        screenCaptureGranted: null,
        error: '已安装的 A2Orca 版本（2.3.2）低于 3.0.0，请升级到 3.0.0 后再由插件托管。'
      },
      'a2orca.listHistory': emptyHistory
    }
  },
  uninstalled: {
    requests: {
      'a2orca.getSnapshot': {
        ...baseSnapshot,
        installed: false,
        cliSupported: false,
        triggerShortcutSupported: false,
        version: null,
        helperRunning: false,
        helperPids: [],
        accessibilityTrusted: null,
        screenCaptureGranted: null,
        settings: {
          defaultNewChat: true,
          autoAppShot: true,
          showInDock: false,
          launchAtLogin: false,
          targetBot: null,
          triggerShortcut: 'double-option',
          triggerShortcutDisplay: '双击 ⌥',
          triggerShortcutStatus: 'inactive',
          triggerShortcutMessage: '后台 Helper 未运行，唤起快捷键尚未注册。'
        },
        bots: [],
        targetBot: null
      },
      'a2orca.listHistory': emptyHistory
    }
  }
})
