// Panel <-> Worker typed contract for a2orca-control.
export type HelperPrefKey = 'defaultNewChat' | 'autoAppShot' | 'showInDock' | 'launchAtLogin' | 'visionWindowText'
export type PrivacyKind = 'accessibility' | 'screen'
export type TriggerKind = 'compose' | 'shot'

export type HelperSettings = {
  defaultNewChat: boolean
  autoAppShot: boolean
  showInDock: boolean
  launchAtLogin: boolean
  visionWindowText?: boolean
  targetBot: string | null
}

export type A2OrcaSnapshot = {
  installed: boolean
  cliSupported: boolean
  appPath: string
  version: string | null
  bundleIdentifier: string
  helperRunning: boolean
  helperPids: number[]
  accessibilityTrusted: boolean | null
  screenCaptureGranted: boolean | null
  settings: HelperSettings
  bots: string[]
  targetBot: string | null
  checkedAt: number
  error: string | null
}

export type HistoryEntryStatus = 'sent' | 'failed' | 'pending' | 'unknown'

export type HistoryEntryItem = {
  id: string
  status: HistoryEntryStatus
  createdAt: string
  updatedAt: string
  attempts: number
  bot: string
  subject: string
  body: string
  source: string
  summary: string
  chatMode: string
  chatId: string | null
  messageId: string | null
  error: string | null
}

export type HistoryStats = {
  total: number
  sent: number
  failed: number
  pending: number
}

export type HistoryResult = {
  entries: HistoryEntryItem[]
  stats: HistoryStats
  inspectedFiles: number
  outboxDir: string
}

// 与 ECMAScript String.prototype.trim 的空白集合一致（不含 U+200B/U+0085/U+180E）。
const ECMA_WS = '\u0009\u000A\u000B\u000C\u000D\u0020\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF'
const ECMA_TRIM_START_RE = new RegExp(`^[${ECMA_WS}]+`)
const ECMA_TRIM_END_RE = new RegExp(`[${ECMA_WS}]+$`)

export function trimBotName(value: unknown): string {
  return String(value ?? '')
    .replace(ECMA_TRIM_START_RE, '')
    .replace(ECMA_TRIM_END_RE, '')
}

/** 按 Unicode 码点排序（与 bridge / App Swift 实现等价），不使用 localeCompare。 */
export function compareBotCodePoints(a: string, b: string): number {
  const left = Array.from(String(a ?? ''))
  const right = Array.from(String(b ?? ''))
  const limit = Math.min(left.length, right.length)
  for (let i = 0; i < limit; i += 1) {
    const ca = left[i].codePointAt(0) ?? 0
    const cb = right[i].codePointAt(0) ?? 0
    if (ca !== cb) return ca < cb ? -1 : 1
  }
  if (left.length === right.length) return 0
  return left.length < right.length ? -1 : 1
}

/**
 * 默认/兜底 Bot 共享解析规则（与 bridge/lib/default-bot.js、App 一致）：
 * 配置的 targetBot 有效时优先 → 存在名为「主」的 Bot 时兼容用它 → 列表第一个；
 * 列表为空返回空字符串，绝不凭空发明「主」。
 */
export function resolveDefaultBotName(
  bots: readonly string[],
  configured: string | null | undefined
): string {
  const names: string[] = []
  for (const raw of Array.isArray(bots) ? bots : []) {
    const name = trimBotName(raw)
    if (name && !names.includes(name)) names.push(name)
  }
  if (names.length === 0) return ''
  const wanted = trimBotName(configured)
  if (wanted && names.includes(wanted)) return wanted
  if (names.includes('主')) return '主'
  return names[0]
}

export type ActionResult = {
  ok: boolean
  message: string
  snapshot?: A2OrcaSnapshot
}

export type RetryHistoryResult = {
  ok: boolean
  message: string
  history: HistoryResult
}

/**
 * Formats an ISO-8601 timestamp string into local timezone `YYYY-MM-DD HH:mm:ss`.
 * Falls back cleanly to the original trimmed string when invalid, or `—` when empty.
 */
export function formatLocalDateTime(iso: string): string {
  const trimmed = typeof iso === 'string' ? iso.trim() : ''
  if (!trimmed) return '—'
  const date = new Date(trimmed)
  if (Number.isNaN(date.getTime())) return trimmed
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`
}

declare module 'orca' {
  interface PluginRequests {
    'a2orca.getSnapshot': { input?: { refresh?: boolean }; output: A2OrcaSnapshot }
    'a2orca.startHelper': { output: ActionResult }
    'a2orca.stopHelper': { output: ActionResult }
    'a2orca.restartHelper': { output: ActionResult }
    'a2orca.setTargetBot': { input: { bot: string }; output: ActionResult }
    'a2orca.setPref': { input: { key: HelperPrefKey; value: boolean }; output: ActionResult }
    'a2orca.openPrivacy': { input: { kind: PrivacyKind }; output: ActionResult }
    'a2orca.triggerHelper': { input: { kind: TriggerKind }; output: ActionResult }
    'a2orca.listHistory': { input?: { limit?: number }; output: HistoryResult }
    'a2orca.retryHistory': { input?: { id?: string }; output: RetryHistoryResult }
    'a2orca.openChat': { input: { bot: string; chatId: string }; output: ActionResult }
  }

  interface PluginPanelEvents {
    'a2orca.snapshot': A2OrcaSnapshot
    'a2orca.historyChanged': HistoryResult
  }
}
