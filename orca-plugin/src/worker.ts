import type { Disposable, OrcaWorkerApi } from 'orca/worker'
import { createA2OrcaService, type A2OrcaService } from './a2orcaService.ts'
import { resolveTriggerShortcutDisplay, type A2OrcaSnapshot } from './protocol.ts'

export const STATUS_BAR_ITEM_ID = 'a2orca-status'
export const DEFAULT_POLL_INTERVAL_MS = 15_000

export type StatusBarPatch = {
  id: string
  text: string
  icon: 'check' | 'warning' | 'zap'
  tone: 'success' | 'warning' | 'neutral'
  tooltip: string
}

export function buildStatusBarPatch(snapshot: A2OrcaSnapshot): StatusBarPatch {
  if (snapshot.helperRunning) {
    const shortcutDisplay = resolveTriggerShortcutDisplay(snapshot.settings)
    if (snapshot.settings.triggerShortcutStatus === 'conflict' || snapshot.settings.triggerShortcutStatus === 'error') {
      const conflict = snapshot.settings.triggerShortcutStatus === 'conflict'
      return {
        id: STATUS_BAR_ITEM_ID,
        text: conflict ? 'A2Orca · 快捷键冲突' : 'A2Orca · 快捷键异常',
        icon: 'warning',
        tone: 'warning',
        tooltip: snapshot.settings.triggerShortcutMessage || `唤起快捷键 ${shortcutDisplay} 未生效（点击查看摘要）`
      }
    }
    if (snapshot.accessibilityTrusted === true && snapshot.screenCaptureGranted === true) {
      return {
        id: STATUS_BAR_ITEM_ID,
        text: 'A2Orca',
        icon: 'check',
        tone: 'success',
        tooltip: `A2Orca ${snapshot.version ?? ''} 运行中 · ${shortcutDisplay} 派活（点击查看摘要）`.trim()
      }
    }
    if (snapshot.accessibilityTrusted === false || snapshot.screenCaptureGranted === false) {
      const missing: string[] = []
      if (snapshot.accessibilityTrusted === false) missing.push('辅助功能')
      if (snapshot.screenCaptureGranted === false) missing.push('屏幕录制')
      return {
        id: STATUS_BAR_ITEM_ID,
        text: 'A2Orca · 待授权',
        icon: 'warning',
        tone: 'warning',
        tooltip: `A2Orca 运行中，尚缺权限：${missing.join('、')}（点击查看摘要，右侧栏打开控制面板）`
      }
    }
    return {
      id: STATUS_BAR_ITEM_ID,
      text: 'A2Orca · 检测中',
      icon: 'zap',
      tone: 'neutral',
      tooltip: !snapshot.cliSupported
        ? `已安装旧版 A2Orca ${snapshot.version ?? ''}（运行中），请升级至 3.0.0`
        : 'A2Orca 运行中，待 Helper 上报真实权限状态'
    }
  }

  return {
    id: STATUS_BAR_ITEM_ID,
    text: 'A2Orca · 未启动',
    icon: 'zap',
    tone: 'neutral',
    tooltip: !snapshot.installed
      ? '未检测到 /Applications/A2Orca.app，请先安装 A2Orca'
      : !snapshot.cliSupported
        ? `已安装 A2Orca ${snapshot.version ?? ''}，需升级至 3.0.0 以上`
        : 'A2Orca 后台 Helper 未启动（请在右侧栏 A2Orca 面板启动）'
  }
}

function isAutomatedCheckOrTestEnv(): boolean {
  if (process.env.NODE_TEST_CONTEXT) return true
  if (process.env.A2ORCA_PLUGIN_SKIP_POLL === '1') return true
  const joined = process.argv.join(' ')
  if (/\bplugin\s+(check|test)\b/.test(joined)) return true
  return false
}

export type WorkerFactoryOptions = {
  service?: A2OrcaService
  pollIntervalMs?: number
  enablePolling?: boolean
  refreshOnActivate?: boolean
}

export function createWorkerModule(options: WorkerFactoryOptions = {}) {
  let pollTimer: ReturnType<typeof setInterval> | null = null
  let disposables: Disposable[] = []
  let activeGeneration = 0

  function cleanup(): void {
    activeGeneration += 1
    if (pollTimer !== null) {
      clearInterval(pollTimer)
      pollTimer = null
    }
    for (const item of disposables) {
      try {
        item.dispose()
      } catch {
        // Ignore disposal errors during shutdown
      }
    }
    disposables = []
  }

  function activate(orca: OrcaWorkerApi): void {
    cleanup()
    const generation = activeGeneration
    const service = options.service ?? createA2OrcaService()
    const inAutomatedEnv = isAutomatedCheckOrTestEnv()
    const shouldRefreshOnActivate = options.refreshOnActivate ?? !inAutomatedEnv
    const shouldPoll = options.enablePolling ?? !inAutomatedEnv
    const pollIntervalMs = options.pollIntervalMs ?? DEFAULT_POLL_INTERVAL_MS

    let refreshInFlight = false

    async function pushStatusBar(snapshot: A2OrcaSnapshot): Promise<void> {
      if (generation !== activeGeneration) return
      try {
        await orca.host.call('statusBar.update', buildStatusBarPatch(snapshot))
      } catch (err) {
        orca.log(`statusBar.update failed: ${(err as Error).message}`)
      }
    }

    async function notifySafe(title: string, body: string): Promise<void> {
      if (generation !== activeGeneration) return
      try {
        await orca.host.call('notifications.show', { title, body })
      } catch (err) {
        orca.log(`notifications.show failed: ${(err as Error).message}`)
      }
    }

    async function syncSnapshotAndBroadcast(): Promise<A2OrcaSnapshot> {
      const snapshot = await service.getSnapshot()
      if (generation !== activeGeneration) return snapshot
      await pushStatusBar(snapshot)
      orca.panels.post('a2orca.snapshot', snapshot)
      return snapshot
    }

    async function pollOnce(): Promise<void> {
      if (refreshInFlight || generation !== activeGeneration) return
      refreshInFlight = true
      try {
        const snapshot = await service.getSnapshot()
        if (generation !== activeGeneration) return
        await pushStatusBar(snapshot)
        orca.panels.post('a2orca.snapshot', snapshot)
      } catch (err) {
        orca.log(`status poll failed: ${(err as Error).message}`)
      } finally {
        refreshInFlight = false
      }
    }

    // Panel request handlers
    disposables.push(
      orca.panels.handle('a2orca.getSnapshot', async () => {
        const snapshot = await service.getSnapshot()
        await pushStatusBar(snapshot)
        return snapshot
      }),

      orca.panels.handle('a2orca.startHelper', async () => {
        const res = await service.startHelper()
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        return res
      }),

      orca.panels.handle('a2orca.stopHelper', async () => {
        const res = await service.stopHelper()
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        return res
      }),

      orca.panels.handle('a2orca.restartHelper', async () => {
        const res = await service.restartHelper()
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        return res
      }),

      orca.panels.handle('a2orca.setTargetBot', async (input) => {
        const res = await service.setTargetBot(input.bot)
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        return res
      }),

      orca.panels.handle('a2orca.setPref', async (input) => {
        const res = await service.setPref(input.key, input.value)
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        return res
      }),

      orca.panels.handle('a2orca.setTriggerShortcut', async (input) => {
        if (!input || typeof input.shortcut !== 'string' || !input.shortcut.trim()) {
          return { ok: false, message: '缺少唤起快捷键参数。' }
        }
        const res = await service.setTriggerShortcut(input.shortcut)
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        return res
      }),

      orca.panels.handle('a2orca.recordTriggerShortcut', async () => {
        return service.recordTriggerShortcut()
      }),

      orca.panels.handle('a2orca.openPrivacy', async (input) => {
        return service.openPrivacy(input.kind)
      }),

      orca.panels.handle('a2orca.triggerHelper', async (input) => {
        return service.triggerHelper(input.kind)
      }),

      orca.panels.handle('a2orca.listHistory', async (input) => {
        return service.listHistory(input?.limit)
      }),

      orca.panels.handle('a2orca.retryHistory', async (input) => {
        const res = await service.retryHistory(input?.id)
        orca.panels.post('a2orca.historyChanged', res.history)
        return res
      }),

      orca.panels.handle('a2orca.openChat', async (input) => {
        return service.openHistoryChat(input)
      })
    )

    // Contributed commands
    disposables.push(
      orca.commands.register('a2orca.openPanel', async () => {
        const snapshot = await syncSnapshotAndBroadcast()
        const statusText = snapshot.helperRunning
          ? !snapshot.cliSupported
            ? `运行中（旧版 v${snapshot.version ?? '未知'}，需升级至 3.0.0）`
            : snapshot.accessibilityTrusted === true && snapshot.screenCaptureGranted === true
              ? `运行中（v${snapshot.version ?? '3.0.0'}，权限已就绪）`
              : snapshot.accessibilityTrusted === false || snapshot.screenCaptureGranted === false
                ? '运行中但待授权'
                : '运行中，待 Helper 上报真实权限'
          : snapshot.installed
            ? '后台 Helper 未启动'
            : '尚未安装 A2Orca.app'
        const summary = `A2Orca 状态：${statusText}。请点击 Orca 右侧栏 A2Orca 图标打开控制面板。`
        await notifySafe('A2Orca 运行状态摘要', summary)
        return summary
      }),

      orca.commands.register('a2orca.restartHelper', async () => {
        const res = await service.restartHelper()
        if (res.snapshot) {
          await pushStatusBar(res.snapshot)
          orca.panels.post('a2orca.snapshot', res.snapshot)
        }
        await notifySafe('A2Orca', res.message)
        return res.message
      }),

      orca.commands.register('a2orca.triggerShot', async () => {
        const res = await service.triggerHelper('shot')
        if (!res.ok) {
          await notifySafe('A2Orca 框选截图失败', res.message)
        }
        return res.message
      }),

      orca.commands.register('a2orca.retryFailed', async () => {
        const res = await service.retryHistory()
        orca.panels.post('a2orca.historyChanged', res.history)
        await notifySafe('A2Orca 历史重发', res.message)
        return res.message
      })
    )

    // Never auto-start, restart, or kill /Applications/A2Orca.app on activate.
    // Only run read-only status refresh when explicitly enabled in live runtime.
    if (shouldRefreshOnActivate) {
      void pollOnce()
    }
    if (shouldPoll && pollIntervalMs > 0) {
      pollTimer = setInterval(() => {
        void pollOnce()
      }, pollIntervalMs)
      pollTimer.unref?.()
    }
  }

  function deactivate(): void {
    cleanup()
  }

  return { default: activate, deactivate }
}

const defaultWorker = createWorkerModule()

export default function activate(orca: OrcaWorkerApi): void {
  defaultWorker.default(orca)
}

export function deactivate(): void {
  defaultWorker.deactivate()
}
