// Panel <-> Worker typed contract for a2orca-control.
export type HelperPrefKey = 'defaultNewChat' | 'autoAppShot' | 'showInDock' | 'launchAtLogin' | 'visionWindowText'
export type PrivacyKind = 'accessibility' | 'screen'
export type TriggerKind = 'compose' | 'shot'

export type TriggerShortcutStatus = 'active' | 'conflict' | 'error' | 'inactive'
export type DoubleTapShortcut = 'double-option' | 'double-command' | 'double-control' | 'double-shift'

export type HelperSettings = {
  defaultNewChat: boolean
  autoAppShot: boolean
  showInDock: boolean
  launchAtLogin: boolean
  visionWindowText?: boolean
  targetBot: string | null
  /** 规范存储值：double-option 等，或 HotKeySpec 写法如 ⌥⌘Space、F6。 */
  triggerShortcut?: string
  triggerShortcutDisplay?: string
  triggerShortcutStatus?: TriggerShortcutStatus
  triggerShortcutMessage?: string
}

export const DEFAULT_TRIGGER_SHORTCUT: DoubleTapShortcut = 'double-option'

export const DOUBLE_TAP_SHORTCUT_OPTIONS: readonly { value: DoubleTapShortcut; label: string; display: string }[] = [
  { value: 'double-option', label: '双击 ⌥（Option，左或右）', display: '双击 ⌥' },
  { value: 'double-command', label: '双击 ⌘（Command，左或右）', display: '双击 ⌘' },
  { value: 'double-control', label: '双击 ⌃（Control，左或右）', display: '双击 ⌃' },
  { value: 'double-shift', label: '双击 ⇧（Shift，左或右）', display: '双击 ⇧' }
]

export const TRIGGER_SHORTCUT_PRESETS: readonly string[] = [
  '⌥⌘J',
  '⌥⌘O',
  '⌃⌥O',
  'F6',
  'F7',
  '⌥⇧⌘S'
]

/** 与 Swift TriggerShortcut.systemReservedShortcuts 保持一致：macOS 系统占用的常用组合（规范显示名）。 */
export const RESERVED_SYSTEM_SHORTCUTS: Readonly<Record<string, string>> = {
  '⌥⌘Space': 'Finder 搜索窗口（⌥⌘Space）',
  '⌘Space': 'Spotlight 聚焦搜索（⌘Space）',
  '⌃⌘Space': '表情与符号（⌃⌘Space）',
  '⌃Space': '输入法切换（⌃Space）',
  '⌃⌥Space': '输入法切换（⌃⌥Space）',
  '⌘Tab': '切换应用（⌘Tab）',
  '⇧⌘Tab': '切换应用（⇧⌘Tab）',
  '⇧⌘3': '系统截图（⇧⌘3）',
  '⇧⌘4': '系统截图（⇧⌘4）',
  '⇧⌘5': '系统截图（⇧⌘5）',
  '⌥⌘Esc': '强制退出（⌥⌘Esc）',
  '⌃⌘Q': '锁定屏幕（⌃⌘Q）',
  '⇧⌘Q': '注销（⇧⌘Q）',
  '⌥⌘D': '显示/隐藏程序坞（⌥⌘D）'
}

export const MIN_TRIGGER_SHORTCUT_VERSION = '3.5.0'

const DOUBLE_TAP_DISPLAY: Record<string, string> = {
  'double-option': '双击 ⌥',
  'double-command': '双击 ⌘',
  'double-control': '双击 ⌃',
  'double-shift': '双击 ⇧'
}

const MODIFIER_ALIASES: Record<string, string> = {
  cmd: '⌘',
  command: '⌘',
  '⌘': '⌘',
  opt: '⌥',
  option: '⌥',
  alt: '⌥',
  '⌥': '⌥',
  shift: '⇧',
  '⇧': '⇧',
  ctrl: '⌃',
  control: '⌃',
  '⌃': '⌃'
}

const MODIFIER_ORDER = ['⌃', '⌥', '⇧', '⌘'] as const

const KEY_NAMES: Record<string, string> = (() => {
  const names: Record<string, string> = {}
  for (let i = 0; i < 26; i += 1) {
    const letter = String.fromCharCode(65 + i)
    names[letter] = letter
  }
  for (let i = 0; i <= 9; i += 1) names[String(i)] = String(i)
  for (let i = 1; i <= 12; i += 1) names[`F${i}`] = `F${i}`
  names.SPACE = 'Space'
  names.TAB = 'Tab'
  names.RETURN = 'Return'
  names.ESC = 'Esc'
  return names
})()

export function isDoubleTapShortcut(value: unknown): value is DoubleTapShortcut {
  return typeof value === 'string' && Object.prototype.hasOwnProperty.call(DOUBLE_TAP_DISPLAY, value)
}

export function formatTriggerShortcutDisplay(value: unknown): string {
  if (typeof value !== 'string') return DOUBLE_TAP_DISPLAY[DEFAULT_TRIGGER_SHORTCUT]
  const trimmed = value.trim()
  if (!trimmed) return DOUBLE_TAP_DISPLAY[DEFAULT_TRIGGER_SHORTCUT]
  return DOUBLE_TAP_DISPLAY[trimmed] ?? trimmed
}

/**
 * 规范化用户输入的唤起快捷键，与 Swift TriggerShortcut / HotKeySpec 的规范写法对齐：
 * 双击修饰键返回 double-option 等；组合键返回 ⌃⌥⇧⌘ 顺序 + 键名（如 ⌥⌘Space、⌥⌘F6、F6）。
 * 非法输入（纯字母/空格无修饰键、未知键名）返回 null。
 */
function parseTriggerShortcutRaw(raw: unknown): { canonical: string; reservedReason: string | null } | null {
  if (typeof raw !== 'string') return null
  const text = raw.trim()
  if (!text) return null
  const lower = text.toLowerCase()
  if (Object.prototype.hasOwnProperty.call(DOUBLE_TAP_DISPLAY, lower)) {
    return { canonical: lower, reservedReason: null }
  }

  const mods = new Set<string>()
  let keyPart = ''
  if (text.includes('+')) {
    const tokens = text
      .split('+')
      .map((token) => token.trim())
      .filter((token) => token.length > 0)
    if (tokens.length === 0) return null
    for (let i = 0; i < tokens.length; i += 1) {
      const token = tokens[i]
      const alias = MODIFIER_ALIASES[token.toLowerCase()]
      if (alias) {
        mods.add(alias)
      } else if (i === tokens.length - 1) {
        keyPart = token
      } else {
        return null
      }
    }
    if (!keyPart) return null
  } else {
    for (const character of text) {
      if (character === '⌃' || character === '⌥' || character === '⇧' || character === '⌘') {
        mods.add(character)
      } else {
        keyPart += character
      }
    }
  }

  const keyName = KEY_NAMES[keyPart.trim().toUpperCase()]
  if (!keyName) return null
  const isFunctionKey = /^F([1-9]|1[0-2])$/.test(keyName)
  if (mods.size === 0 && !isFunctionKey) return null
  const prefix = MODIFIER_ORDER.filter((mod) => mods.has(mod)).join('')
  const canonical = `${prefix}${keyName}`
  const reservedReason = RESERVED_SYSTEM_SHORTCUTS[canonical] ?? null
  return { canonical, reservedReason }
}

export function normalizeTriggerShortcutInput(raw: unknown): string | null {
  const parsed = parseTriggerShortcutRaw(raw)
  if (!parsed || parsed.reservedReason) return null
  return parsed.canonical
}

/** 校验唤起快捷键并返回具体中文错误（合法返回 null；系统占用组合给出明确冲突原因）。 */
export function triggerShortcutValidationError(raw: unknown): string | null {
  if (typeof raw !== 'string' || !raw.trim()) {
    return '非法唤起快捷键：（空）；支持 double-option / double-command / double-control / double-shift，或组合键如 ⌥⌘J、F6'
  }
  const parsed = parseTriggerShortcutRaw(raw)
  if (!parsed) {
    return `非法唤起快捷键：${raw}；支持 double-option / double-command / double-control / double-shift，或组合键如 ⌥⌘J、F6`
  }
  if (parsed.reservedReason) {
    return `唤起快捷键 ${parsed.canonical} 已被 macOS 系统占用（${parsed.reservedReason}），请换一个组合，原快捷键保持不变。`
  }
  return null
}

function parseVersionParts(version: string | null): [number, number, number] | null {
  if (!version) return null
  const match = version.trim().match(/^(\d+)(?:\.(\d+))?(?:\.(\d+))?/)
  if (!match) return null
  return [
    Number.parseInt(match[1], 10),
    Number.parseInt(match[2] ?? '0', 10),
    Number.parseInt(match[3] ?? '0', 10)
  ]
}

/** 唤起快捷键自定义协议（3.5.0 起：--set-pref triggerShortcut、状态字段、录制浮窗）。 */
export function isTriggerShortcutSupportedVersion(version: string | null): boolean {
  const parts = parseVersionParts(version)
  if (!parts) return false
  const [major, minor, patch] = parts
  const [minMajor, minMinor, minPatch] = MIN_TRIGGER_SHORTCUT_VERSION.split('.').map((n) => Number.parseInt(n, 10))
  if (major !== minMajor) return major > minMajor
  if (minor !== minMinor) return minor > minMinor
  return patch >= minPatch
}

export function resolveTriggerShortcutDisplay(settings: Partial<HelperSettings> | undefined | null): string {
  if (typeof settings?.triggerShortcutDisplay === 'string' && settings.triggerShortcutDisplay.trim()) {
    return settings.triggerShortcutDisplay.trim()
  }
  return formatTriggerShortcutDisplay(settings?.triggerShortcut)
}

export type A2OrcaSnapshot = {
  installed: boolean
  cliSupported: boolean
  /** 3.5.0 起才支持唤起快捷键自定义 UI（旧版 3.0–3.4 只能双击 ⌥）。 */
  triggerShortcutSupported?: boolean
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
 * 配置的 targetBot 有效时优先 → 存在名为「主」的 Bot 时兼容用它 →
 * 存在名为「总管」的 Bot 时兜底用它 → 列表第一个；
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
  if (names.includes('总管')) return '总管'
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
    'a2orca.setTriggerShortcut': { input: { shortcut: string }; output: ActionResult }
    'a2orca.recordTriggerShortcut': { output: ActionResult }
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
