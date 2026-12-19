import { execFile as nodeExecFile } from 'node:child_process'
import * as fs from 'node:fs/promises'
import * as os from 'node:os'
import * as path from 'node:path'
import {
  compareBotCodePoints,
  DEFAULT_TRIGGER_SHORTCUT,
  formatLocalDateTime,
  formatTriggerShortcutDisplay,
  isTriggerShortcutSupportedVersion,
  normalizeTriggerShortcutInput,
  resolveDefaultBotName,
  trimBotName,
  triggerShortcutValidationError,
  type A2OrcaSnapshot,
  type ActionResult,
  type HelperPrefKey,
  type HelperSettings,
  type HistoryEntryItem,
  type HistoryEntryStatus,
  type HistoryResult,
  type PrivacyKind,
  type RetryHistoryResult,
  type TriggerKind,
  type TriggerShortcutStatus
} from './protocol.ts'

export {
  formatLocalDateTime,
  resolveDefaultBotName,
  compareBotCodePoints,
  trimBotName,
  normalizeTriggerShortcutInput,
  formatTriggerShortcutDisplay,
  triggerShortcutValidationError,
  isTriggerShortcutSupportedVersion
}

export const DEFAULT_APP_PATH = '/Applications/A2Orca.app'
export const DEFAULT_ORCA_BIN_PATH = '/Applications/Orca.app/Contents/Resources/bin/orca'
export const DEFAULT_BUNDLE_ID = 'com.onorca.entry'
export const MIN_CLI_MAJOR_VERSION = 3

/**
 * Only ORCA_CLI_COMMAND and ORCA_BIN may cross into child processes;
 * all other ORCA_* variables (session/dispatch/pairing/pane/tokens) are stripped.
 */
export const PRESERVED_ORCA_ENV_KEYS = new Set<string>(['ORCA_CLI_COMMAND', 'ORCA_BIN'])

export const VALID_PREF_KEYS = new Set<HelperPrefKey>([
  'defaultNewChat',
  'autoAppShot',
  'showInDock',
  'launchAtLogin',
  'visionWindowText'
])

export type ExecResult = {
  code: number
  stdout: string
  stderr: string
  timedOut: boolean
}

export type ExecFileFn = (
  file: string,
  args: readonly string[],
  options: { timeoutMs: number; env: Record<string, string> }
) => Promise<ExecResult>

export type A2OrcaServiceDeps = {
  appPath?: string
  bridgeBinPath?: string
  orcaBinPath?: string
  botsDir?: string
  configPath?: string
  outboxDir?: string
  homeDir?: string
  env?: Record<string, string | undefined>
  now?: () => number
  sleep?: (ms: number) => Promise<void>
  execFile?: ExecFileFn
  killProcess?: (pid: number, signal: NodeJS.Signals) => void
  pathExists?: (targetPath: string) => Promise<boolean>
  isExecutable?: (targetPath: string) => Promise<boolean>
  readTextFile?: (targetPath: string) => Promise<string>
  readDir?: (dirPath: string) => Promise<string[]>
}

export type A2OrcaService = {
  getSnapshot(): Promise<A2OrcaSnapshot>
  startHelper(): Promise<ActionResult>
  stopHelper(): Promise<ActionResult>
  restartHelper(): Promise<ActionResult>
  setTargetBot(bot: string): Promise<ActionResult>
  setPref(key: HelperPrefKey, value: boolean): Promise<ActionResult>
  setTriggerShortcut(shortcut: string): Promise<ActionResult>
  recordTriggerShortcut(): Promise<ActionResult>
  openPrivacy(kind: PrivacyKind): Promise<ActionResult>
  triggerHelper(kind: TriggerKind): Promise<ActionResult>
  listHistory(limit?: number): Promise<HistoryResult>
  retryHistory(id?: string): Promise<RetryHistoryResult>
  openHistoryChat(params: { bot: string; chatId: string }): Promise<ActionResult>
}

export function buildCleanChildEnv(
  baseEnv: Record<string, string | undefined> = process.env,
  homeDir: string = baseEnv.HOME || os.homedir()
): Record<string, string> {
  const clean: Record<string, string> = {}
  for (const [key, value] of Object.entries(baseEnv)) {
    if (value === undefined) continue
    if (key.startsWith('ORCA_') && !PRESERVED_ORCA_ENV_KEYS.has(key)) continue
    clean[key] = value
  }
  const prefixes = ['/opt/homebrew/bin', path.join(homeDir, '.local', 'bin'), '/usr/local/bin']
  const inherited = (clean.PATH || '').split(':').filter(Boolean)
  const fallback = ['/usr/bin', '/bin', '/usr/sbin', '/sbin']
  const merged: string[] = []
  for (const dir of [...prefixes, ...(inherited.length ? inherited : fallback)]) {
    if (dir && !merged.includes(dir)) merged.push(dir)
  }
  clean.PATH = merged.join(':')
  if (!clean.HOME) clean.HOME = homeDir
  return clean
}

export function parseBundleShortVersionFromPlist(plistXml: string): string | null {
  const match = plistXml.match(
    /<key>\s*CFBundleShortVersionString\s*<\/key>\s*<string>\s*([^<\s][^<]*?)\s*<\/string>/
  )
  return match ? match[1].trim() : null
}

export function isCliSupportedVersion(version: string | null): boolean {
  if (!version) return false
  const majorMatch = version.trim().match(/^(\d+)(?:\.(\d+))?(?:\.(\d+))?/)
  if (!majorMatch) return false
  return Number.parseInt(majorMatch[1], 10) >= MIN_CLI_MAJOR_VERSION
}

export const MIN_TRIGGER_SHORTCUT_VERSION = '3.5.0'

function defaultExecFile(
  file: string,
  args: readonly string[],
  options: { timeoutMs: number; env: Record<string, string> }
): Promise<ExecResult> {
  return new Promise((resolve) => {
    nodeExecFile(
      file,
      [...args],
      {
        timeout: options.timeoutMs,
        env: options.env,
        maxBuffer: 4 * 1024 * 1024,
        killSignal: 'SIGKILL'
      },
      (error, stdout, stderr) => {
        if (!error) {
          resolve({ code: 0, stdout: String(stdout ?? ''), stderr: String(stderr ?? ''), timedOut: false })
          return
        }
        const errObj = error as NodeJS.ErrnoException & { killed?: boolean; signal?: string; code?: number | string }
        const timedOut = Boolean(errObj.killed && errObj.signal === 'SIGKILL')
        const numericCode = typeof errObj.code === 'number' ? errObj.code : timedOut ? 124 : 1
        const errText = String(stderr ?? '').trim() || error.message
        resolve({
          code: numericCode,
          stdout: String(stdout ?? ''),
          stderr: errText,
          timedOut
        })
      }
    )
  })
}

async function defaultPathExists(targetPath: string): Promise<boolean> {
  try {
    await fs.access(targetPath)
    return true
  } catch {
    return false
  }
}

async function defaultIsExecutable(targetPath: string): Promise<boolean> {
  try {
    await fs.access(targetPath, 0o1)
    return true
  } catch {
    return false
  }
}

function defaultSleep(ms: number): Promise<void> {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms)
    timer.unref?.()
  })
}

const TRIGGER_SHORTCUT_STATUSES: ReadonlySet<TriggerShortcutStatus> = new Set([
  'active',
  'conflict',
  'error',
  'inactive'
])

function normalizeShortcutStatus(raw: unknown): TriggerShortcutStatus | null {
  return typeof raw === 'string' && TRIGGER_SHORTCUT_STATUSES.has(raw as TriggerShortcutStatus)
    ? (raw as TriggerShortcutStatus)
    : null
}

function defaultSettings(targetBot: string | null = null): HelperSettings {
  return {
    defaultNewChat: true,
    autoAppShot: true,
    showInDock: false,
    launchAtLogin: false,
    visionWindowText: false,
    targetBot,
    triggerShortcut: DEFAULT_TRIGGER_SHORTCUT,
    triggerShortcutDisplay: formatTriggerShortcutDisplay(DEFAULT_TRIGGER_SHORTCUT),
    triggerShortcutStatus: 'inactive',
    triggerShortcutMessage: '后台 Helper 未运行，唤起快捷键尚未注册。'
  }
}

function normalizeStatus(raw: unknown): HistoryEntryStatus {
  if (typeof raw !== 'string') return 'unknown'
  const lower = raw.trim().toLowerCase()
  if (lower === 'sent' || lower === 'failed' || lower === 'pending') return lower
  return 'unknown'
}

function collapseWhitespace(raw: string): string {
  return raw.replace(/\s+/g, ' ').trim()
}

function clipText(text: string, maxLength: number): string {
  if (text.length <= maxLength) return text
  return `${text.slice(0, maxLength)}…`
}

export function extractHistorySource(body: string): string {
  for (const rawLine of body.split('\n')) {
    const line = rawLine.trim()
    if (line.startsWith('来源：')) return line.slice('来源：'.length).trim()
    if (line.startsWith('来源 App：')) return line.slice('来源 App：'.length).trim()
  }
  return ''
}

export function extractHistorySummary(subject: string, body: string, fallback: string): string {
  const cleanSubject = collapseWhitespace(subject)
  if (cleanSubject) return clipText(cleanSubject, 80)
  let instruction = ''
  let quote = ''
  for (const rawLine of body.split('\n')) {
    const line = rawLine.trim()
    if (!line) continue
    if (line.startsWith('指令：')) {
      const candidate = line.slice('指令：'.length).trim()
      if (candidate) instruction = candidate
    } else if (!quote && line.startsWith('>')) {
      const candidate = line.slice(1).trim()
      if (candidate) quote = candidate
    }
  }
  if (instruction) return clipText(collapseWhitespace(instruction), 80)
  if (quote) return clipText(collapseWhitespace(quote), 80)
  const source = extractHistorySource(body)
  if (source) return clipText(source, 80)
  return clipText(fallback, 80)
}

function nonEmptyString(value: unknown): string | null {
  if (typeof value !== 'string') return null
  const trimmed = trimBotName(value)
  return trimmed.length > 0 ? trimmed : null
}

function parseOutboxJson(filename: string, rawText: string): HistoryEntryItem | null {
  let parsed: unknown
  try {
    parsed = JSON.parse(rawText)
  } catch {
    return null
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null
  const obj = parsed as Record<string, unknown>
  const fallbackId = filename.replace(/\.json$/i, '')
  const id = nonEmptyString(obj.id) ?? fallbackId
  if (!id) return null

  const createdAt = typeof obj.createdAt === 'string' ? obj.createdAt : ''
  const updatedAt = typeof obj.updatedAt === 'string' ? obj.updatedAt : createdAt
  const attempts = typeof obj.attempts === 'number' && Number.isFinite(obj.attempts) ? obj.attempts : 0
  const bot = nonEmptyString(obj.bot) ?? '未知 Bot'
  const subject = typeof obj.subject === 'string' ? obj.subject : ''
  const body = typeof obj.body === 'string' ? obj.body : ''
  const chatMode = nonEmptyString(obj.chatMode) ?? 'entry'
  const chatId = nonEmptyString(obj.chatId)
  const messageId = nonEmptyString(obj.messageId)
  const error = nonEmptyString(obj.lastError) ?? nonEmptyString(obj.error)

  return {
    id,
    status: normalizeStatus(obj.status),
    createdAt,
    updatedAt,
    attempts,
    bot,
    subject,
    body,
    source: extractHistorySource(body),
    summary: extractHistorySummary(subject, body, id),
    chatMode,
    chatId,
    messageId,
    error
  }
}

function parseTriggerShortcutSettings(
  rawSettings: Record<string, unknown>,
  helperRunning: boolean,
  triggerShortcutSupported: boolean,
  version: string | null
): Pick<HelperSettings, 'triggerShortcut' | 'triggerShortcutDisplay' | 'triggerShortcutStatus' | 'triggerShortcutMessage'> {
  if (!triggerShortcutSupported) {
    return {
      triggerShortcut: DEFAULT_TRIGGER_SHORTCUT,
      triggerShortcutDisplay: formatTriggerShortcutDisplay(DEFAULT_TRIGGER_SHORTCUT),
      triggerShortcutStatus: 'inactive',
      triggerShortcutMessage: `当前 A2Orca 版本（v${version ?? '未知'}）不支持自定义唤起快捷键，仍固定为双击 ⌥；请升级至 ${MIN_TRIGGER_SHORTCUT_VERSION}。`
    }
  }
  const hasShortcut = typeof rawSettings.triggerShortcut === 'string' && rawSettings.triggerShortcut.trim().length > 0
  const normalized = hasShortcut ? normalizeTriggerShortcutInput(rawSettings.triggerShortcut) : null
  const triggerShortcut = normalized ?? DEFAULT_TRIGGER_SHORTCUT
  const display =
    typeof rawSettings.triggerShortcutDisplay === 'string' && rawSettings.triggerShortcutDisplay.trim()
      ? rawSettings.triggerShortcutDisplay.trim()
      : formatTriggerShortcutDisplay(triggerShortcut)
  const parsedStatus = normalizeShortcutStatus(rawSettings.triggerShortcutStatus)
  let status: TriggerShortcutStatus = parsedStatus ?? 'inactive'
  let message = typeof rawSettings.triggerShortcutMessage === 'string' ? rawSettings.triggerShortcutMessage.trim() : ''
  if (!hasShortcut) {
    status = 'inactive'
    message = helperRunning
      ? '运行中的 Helper 尚未上报唤起快捷键注册状态，请升级或重启 Helper。'
      : '后台 Helper 未运行，唤起快捷键尚未注册。'
  } else if (!parsedStatus) {
    status = 'inactive'
    message = message || '等待 Helper 上报唤起快捷键注册状态。'
  } else if (!message) {
    message = status === 'active'
      ? `${display} 已生效。`
      : status === 'conflict'
        ? `${display} 已被其他程序占用。`
        : status === 'error'
          ? `${display} 注册失败。`
          : '后台 Helper 未运行，唤起快捷键尚未注册。'
  }
  return {
    triggerShortcut,
    triggerShortcutDisplay: display,
    triggerShortcutStatus: status,
    triggerShortcutMessage: message
  }
}

export function createA2OrcaService(deps: A2OrcaServiceDeps = {}): A2OrcaService {
  const baseEnv = deps.env ?? process.env
  const homeDir = deps.homeDir ?? baseEnv.HOME ?? os.homedir()
  const appPath = deps.appPath ?? DEFAULT_APP_PATH
  const helperBinPath = path.join(appPath, 'Contents', 'MacOS', 'A2Orca')
  const infoPlistPath = path.join(appPath, 'Contents', 'Info.plist')
  const bridgeBinPath = deps.bridgeBinPath ?? path.join(homeDir, '.local', 'bin', 'a2orca')
  const botsDir = deps.botsDir ?? path.join(homeDir, '.orca', 'bots')
  const a2orcaHome = path.join(homeDir, 'Library', 'Application Support', 'a2orca')
  const configPath = deps.configPath ?? path.join(a2orcaHome, 'config.json')
  const outboxDir = deps.outboxDir ?? path.join(a2orcaHome, 'outbox')

  const now = deps.now ?? (() => Date.now())
  const sleep = deps.sleep ?? defaultSleep
  const execFile = deps.execFile ?? defaultExecFile
  const killProcess = deps.killProcess ?? ((pid, signal) => process.kill(pid, signal))
  const pathExists = deps.pathExists ?? defaultPathExists
  const isExecutable = deps.isExecutable ?? defaultIsExecutable
  const readTextFile = deps.readTextFile ?? ((p) => fs.readFile(p, 'utf8'))
  const readDir = deps.readDir ?? ((p) => fs.readdir(p))

  const cleanEnv = () => buildCleanChildEnv(baseEnv, homeDir)

  async function resolveOrcaBinPath(env: Record<string, string>): Promise<string | null> {
    const candidates: string[] = []
    if (deps.orcaBinPath?.trim()) candidates.push(deps.orcaBinPath.trim())
    if (env.ORCA_CLI_COMMAND?.trim()) candidates.push(env.ORCA_CLI_COMMAND.trim())
    if (env.ORCA_BIN?.trim()) candidates.push(env.ORCA_BIN.trim())
    candidates.push(DEFAULT_ORCA_BIN_PATH)
    for (const dir of (env.PATH || '').split(':').filter(Boolean)) {
      candidates.push(path.join(dir, 'orca'))
    }
    const seen = new Set<string>()
    for (const candidate of candidates) {
      if (!candidate || seen.has(candidate)) continue
      seen.add(candidate)
      if (await isExecutable(candidate)) return candidate
    }
    return null
  }

  async function readBots(): Promise<string[]> {
    let entries: string[]
    try {
      entries = await readDir(botsDir)
    } catch {
      return []
    }
    const orderedEntries = entries.map((entry) => String(entry)).sort(compareBotCodePoints)
    const seen = new Set<string>()
    const names: string[] = []
    for (const entry of orderedEntries) {
      if (entry.startsWith('.') || entry.startsWith('group-bot-')) continue
      try {
        const raw = await readTextFile(path.join(botsDir, entry, 'bot.json'))
        const parsed = JSON.parse(raw) as unknown
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) continue
        const obj = parsed as Record<string, unknown>
        if (obj.paused === true) continue
        const meta = obj.meta
        if (meta && typeof meta === 'object' && !Array.isArray(meta) && (meta as Record<string, unknown>).paused === true) {
          continue
        }
        const name = nonEmptyString(obj.name)
        if (name && !seen.has(name)) {
          seen.add(name)
          names.push(name)
        }
      } catch {
        // Ignore directories without valid bot.json
      }
    }
    return names.sort(compareBotCodePoints)
  }

  async function readConfiguredTargetBot(): Promise<string | null> {
    try {
      const raw = await readTextFile(configPath)
      const parsed = JSON.parse(raw) as Record<string, unknown>
      return nonEmptyString(parsed?.targetBot)
    } catch {
      return null
    }
  }

  async function readInstalledVersion(): Promise<{
    installed: boolean
    version: string | null
    cliSupported: boolean
    triggerShortcutSupported: boolean
  }> {
    const installed = await isExecutable(helperBinPath)
    if (!installed) {
      return { installed: false, version: null, cliSupported: false, triggerShortcutSupported: false }
    }
    try {
      const plist = await readTextFile(infoPlistPath)
      const version = parseBundleShortVersionFromPlist(plist)
      return {
        installed: true,
        version,
        cliSupported: isCliSupportedVersion(version),
        triggerShortcutSupported: isTriggerShortcutSupportedVersion(version)
      }
    } catch {
      return { installed: true, version: null, cliSupported: false, triggerShortcutSupported: false }
    }
  }

  /**
   * Lists PIDs whose command is strictly `/Applications/A2Orca.app/Contents/MacOS/A2Orca`.
   */
  async function findInstalledHelperPids(): Promise<number[]> {
    const psRes = await execFile('/bin/ps', ['-axo', 'pid=,command='], {
      timeoutMs: 3000,
      env: cleanEnv()
    })
    if (psRes.code !== 0) return []
    const pids: number[] = []
    for (const line of psRes.stdout.split('\n')) {
      const match = line.trim().match(/^(\d+)\s+(.+)$/)
      if (!match) continue
      const pid = Number.parseInt(match[1], 10)
      const cmd = match[2].trim()
      if (!Number.isInteger(pid) || pid <= 1) continue
      if (cmd === helperBinPath || cmd.startsWith(`${helperBinPath} `)) {
        pids.push(pid)
      }
    }
    return pids.sort((a, b) => a - b)
  }

  async function getSnapshot(): Promise<A2OrcaSnapshot> {
    const [bots, configTargetBot, installInfo] = await Promise.all([
      readBots(),
      readConfiguredTargetBot(),
      readInstalledVersion()
    ])
    const checkedAt = now()
    const resolvedTargetBot = resolveDefaultBotName(bots, configTargetBot) || null

    if (!installInfo.installed) {
      return {
        installed: false,
        cliSupported: false,
        triggerShortcutSupported: false,
        appPath,
        version: null,
        bundleIdentifier: DEFAULT_BUNDLE_ID,
        helperRunning: false,
        helperPids: [],
        accessibilityTrusted: null,
        screenCaptureGranted: null,
        settings: defaultSettings(resolvedTargetBot),
        bots,
        targetBot: resolvedTargetBot,
        checkedAt,
        error: null
      }
    }

    if (!installInfo.cliSupported) {
      const legacyPids = await findInstalledHelperPids()
      return {
        installed: true,
        cliSupported: false,
        triggerShortcutSupported: false,
        appPath,
        version: installInfo.version,
        bundleIdentifier: DEFAULT_BUNDLE_ID,
        helperRunning: legacyPids.length > 0,
        helperPids: legacyPids,
        accessibilityTrusted: null,
        screenCaptureGranted: null,
        settings: defaultSettings(resolvedTargetBot),
        bots,
        targetBot: resolvedTargetBot,
        checkedAt,
        error: `已安装的 A2Orca 版本（${installInfo.version ?? '未知'}）低于 3.0.0，请升级到 3.0.0 后再由插件托管。`
      }
    }

    const res = await execFile(helperBinPath, ['--status-json'], {
      timeoutMs: 3000,
      env: cleanEnv()
    })
    if (res.code !== 0) {
      const fallbackPids = await findInstalledHelperPids()
      const reason = res.timedOut
        ? '查询 A2Orca 状态超时（3s）'
        : `查询 A2Orca 状态失败（exit ${res.code}）：${res.stderr.trim() || '无输出'}`
      return {
        installed: true,
        cliSupported: true,
        triggerShortcutSupported: installInfo.triggerShortcutSupported,
        appPath,
        version: installInfo.version,
        bundleIdentifier: DEFAULT_BUNDLE_ID,
        helperRunning: fallbackPids.length > 0,
        helperPids: fallbackPids,
        accessibilityTrusted: null,
        screenCaptureGranted: null,
        settings: defaultSettings(resolvedTargetBot),
        bots,
        targetBot: resolvedTargetBot,
        checkedAt,
        error: reason
      }
    }

    const firstLine = res.stdout.trim().split('\n')[0] ?? ''
    try {
      const parsed = JSON.parse(firstLine) as Record<string, unknown>
      const rawSettings = (parsed.settings && typeof parsed.settings === 'object'
        ? parsed.settings
        : {}) as Record<string, unknown>
      const mergedTargetBot = resolveDefaultBotName(
        bots,
        nonEmptyString(rawSettings.targetBot) ?? configTargetBot
      ) || null
      const helperPids = Array.isArray(parsed.helperPids)
        ? parsed.helperPids.filter((n): n is number => typeof n === 'number' && Number.isInteger(n))
        : []
      const helperRunning =
        typeof parsed.helperRunning === 'boolean' ? parsed.helperRunning : helperPids.length > 0
      const accessibilityTrusted =
        typeof parsed.accessibilityTrusted === 'boolean' ? parsed.accessibilityTrusted : null
      const screenCaptureGranted =
        typeof parsed.screenCaptureGranted === 'boolean' ? parsed.screenCaptureGranted : null
      return {
        installed: true,
        cliSupported: true,
        triggerShortcutSupported: installInfo.triggerShortcutSupported,
        appPath,
        version: nonEmptyString(parsed.version) ?? installInfo.version,
        bundleIdentifier: nonEmptyString(parsed.bundleIdentifier) ?? DEFAULT_BUNDLE_ID,
        helperRunning,
        helperPids,
        accessibilityTrusted,
        screenCaptureGranted,
        settings: {
          defaultNewChat:
            typeof rawSettings.defaultNewChat === 'boolean' ? rawSettings.defaultNewChat : true,
          autoAppShot:
            typeof rawSettings.autoAppShot === 'boolean' ? rawSettings.autoAppShot : true,
          showInDock:
            typeof rawSettings.showInDock === 'boolean' ? rawSettings.showInDock : false,
          launchAtLogin:
            typeof rawSettings.launchAtLogin === 'boolean' ? rawSettings.launchAtLogin : false,
          visionWindowText:
            typeof rawSettings.visionWindowText === 'boolean' ? rawSettings.visionWindowText : false,
          targetBot: mergedTargetBot,
          ...parseTriggerShortcutSettings(
            rawSettings,
            helperRunning,
            installInfo.triggerShortcutSupported,
            nonEmptyString(parsed.version) ?? installInfo.version
          )
        },
        bots,
        targetBot: mergedTargetBot,
        checkedAt,
        error: null
      }
    } catch {
      const fallbackPids = await findInstalledHelperPids()
      return {
        installed: true,
        cliSupported: true,
        triggerShortcutSupported: installInfo.triggerShortcutSupported,
        appPath,
        version: installInfo.version,
        bundleIdentifier: DEFAULT_BUNDLE_ID,
        helperRunning: fallbackPids.length > 0,
        helperPids: fallbackPids,
        accessibilityTrusted: null,
        screenCaptureGranted: null,
        settings: defaultSettings(resolvedTargetBot),
        bots,
        targetBot: resolvedTargetBot,
        checkedAt,
        error: 'A2Orca --status-json 返回了无法解析的 JSON。'
      }
    }
  }

  async function startHelper(): Promise<ActionResult> {
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed) {
      const snapshot = await getSnapshot()
      return { ok: false, message: `未找到 ${appPath}，请先运行 ./app/install.sh 安装。`, snapshot }
    }
    if (!installInfo.cliSupported) {
      const snapshot = await getSnapshot()
      return {
        ok: false,
        message: '已安装的 A2Orca 版本低于 3.0.0，请先升级到 3.0.0 再由插件托管。',
        snapshot
      }
    }
    const before = await getSnapshot()
    if (before.helperRunning) {
      const installedPids = await findInstalledHelperPids()
      if (installedPids.length === 0) {
        return {
          ok: false,
          message: `检测到非 ${appPath} 路径的 A2Orca 实例正在运行（PID: ${before.helperPids.join(', ') || '未知'}），请先退出该实例后再由插件启动。`,
          snapshot: before
        }
      }
      return { ok: true, message: 'A2Orca 后台 Helper 已在运行中。', snapshot: before }
    }

    const res = await execFile('/usr/bin/open', ['-g', '-a', appPath, '--args', '--background'], {
      timeoutMs: 10000,
      env: cleanEnv()
    })
    if (res.code !== 0) {
      const snapshot = await getSnapshot()
      return {
        ok: false,
        message: `启动 A2Orca 失败：${res.stderr.trim() || `exit ${res.code}`}`,
        snapshot
      }
    }

    let installedPids = await findInstalledHelperPids()
    let snapshot = await getSnapshot()
    for (let attempt = 0; attempt < 12 && (!snapshot.helperRunning || installedPids.length === 0); attempt += 1) {
      await sleep(200)
      installedPids = await findInstalledHelperPids()
      snapshot = await getSnapshot()
    }
    if (!snapshot.helperRunning || installedPids.length === 0) {
      return {
        ok: false,
        message: '已发送后台启动指令，但 2.5 秒内未检测到已安装的 A2Orca Helper 进程。',
        snapshot
      }
    }
    return {
      ok: true,
      message: '已静默启动 A2Orca 后台 Helper。',
      snapshot
    }
  }

  async function stopHelper(): Promise<ActionResult> {
    const installInfo = await readInstalledVersion()
    if (installInfo.installed && !installInfo.cliSupported) {
      const snapshot = await getSnapshot()
      return {
        ok: false,
        message: '已安装的 A2Orca 版本低于 3.0.0，请先升级到 3.0.0 再由插件托管。',
        snapshot
      }
    }

    const targetPids = await findInstalledHelperPids()
    if (targetPids.length === 0) {
      const snapshot = await getSnapshot()
      if (snapshot.helperRunning) {
        return {
          ok: false,
          message: `检测到非 ${appPath} 路径的 A2Orca 实例仍在运行（PID: ${snapshot.helperPids.join(', ') || '未知'}），插件仅允许停止 ${appPath}。`,
          snapshot
        }
      }
      return { ok: true, message: 'A2Orca 后台 Helper 当前未运行。', snapshot }
    }

    for (const pid of targetPids) {
      try {
        killProcess(pid, 'SIGTERM')
      } catch (err) {
        const code = (err as NodeJS.ErrnoException)?.code
        if (code !== 'ESRCH') {
          const snapshot = await getSnapshot()
          return {
            ok: false,
            message: `向 PID ${pid} 发送 SIGTERM 失败：${(err as Error).message}`,
            snapshot
          }
        }
      }
    }

    let remaining = (await findInstalledHelperPids()).filter((p) => targetPids.includes(p))
    for (let attempt = 0; attempt < 12 && remaining.length > 0; attempt += 1) {
      await sleep(200)
      remaining = (await findInstalledHelperPids()).filter((p) => targetPids.includes(p))
    }

    const snapshot = await getSnapshot()
    if (remaining.length > 0) {
      return {
        ok: false,
        message: `发送 SIGTERM 后超过 2.5 秒仍有 A2Orca 进程未退出（PID: ${remaining.join(', ')}）。`,
        snapshot
      }
    }
    if (snapshot.helperRunning) {
      return {
        ok: false,
        message: `目标进程已退出，但仍有非 ${appPath} 路径的 A2Orca 实例在运行（PID: ${snapshot.helperPids.join(', ') || '未知'}）。`,
        snapshot
      }
    }
    return {
      ok: true,
      message: '已停止 A2Orca 后台 Helper。',
      snapshot
    }
  }

  async function restartHelper(): Promise<ActionResult> {
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed) {
      const snapshot = await getSnapshot()
      return { ok: false, message: `未找到 ${appPath}，请先运行 ./app/install.sh 安装。`, snapshot }
    }
    if (!installInfo.cliSupported) {
      const snapshot = await getSnapshot()
      return {
        ok: false,
        message: '已安装的 A2Orca 版本低于 3.0.0，请先升级到 3.0.0 再由插件托管。',
        snapshot
      }
    }

    const oldPids = await findInstalledHelperPids()
    const stopRes = await stopHelper()
    if (!stopRes.ok) return stopRes

    const openRes = await execFile('/usr/bin/open', ['-g', '-a', appPath, '--args', '--background'], {
      timeoutMs: 10000,
      env: cleanEnv()
    })
    if (openRes.code !== 0) {
      const snapshot = await getSnapshot()
      return {
        ok: false,
        message: `重启启动阶段失败：${openRes.stderr.trim() || `exit ${openRes.code}`}`,
        snapshot
      }
    }

    let newPids = await findInstalledHelperPids()
    let snapshot = await getSnapshot()
    const hasFreshPid = () =>
      newPids.length > 0 && newPids.some((pid) => !oldPids.includes(pid)) && snapshot.helperRunning
    for (let attempt = 0; attempt < 12 && !hasFreshPid(); attempt += 1) {
      await sleep(200)
      newPids = await findInstalledHelperPids()
      snapshot = await getSnapshot()
    }
    if (!hasFreshPid()) {
      return {
        ok: false,
        message: '重启未能确认新的 A2Orca 后台 Helper 进程启动，请刷新查看状态。',
        snapshot
      }
    }
    return {
      ok: true,
      message: '已重启 A2Orca 后台 Helper。',
      snapshot
    }
  }

  async function setTargetBot(bot: string): Promise<ActionResult> {
    const trimmed = bot.trim()
    if (!trimmed) {
      return { ok: false, message: '目标 Bot 不能为空。' }
    }
    if (!(await isExecutable(bridgeBinPath))) {
      return { ok: false, message: `找不到发送桥 ${bridgeBinPath}。` }
    }
    const res = await execFile(bridgeBinPath, ['target', trimmed], {
      timeoutMs: 15000,
      env: cleanEnv()
    })
    const snapshot = await getSnapshot()
    if (res.code !== 0) {
      return {
        ok: false,
        message: `切换默认 Bot 失败：${res.stderr.trim() || `exit ${res.code}`}`,
        snapshot
      }
    }
    return { ok: true, message: `默认目标 Bot 已切换为「${trimmed}」。`, snapshot }
  }

  async function setPref(key: HelperPrefKey, value: boolean): Promise<ActionResult> {
    if (!VALID_PREF_KEYS.has(key) || typeof value !== 'boolean') {
      return { ok: false, message: `非法设置参数：${String(key)}=${String(value)}` }
    }
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed) {
      return { ok: false, message: `未找到 ${appPath}，无法修改设置。` }
    }
    if (!installInfo.cliSupported) {
      return {
        ok: false,
        message: `当前 A2Orca 版本（${installInfo.version ?? '未知'}）不支持 --set-pref，请先升级至 3.0.0。`
      }
    }
    const res = await execFile(helperBinPath, ['--set-pref', key, value ? 'true' : 'false'], {
      timeoutMs: 5000,
      env: cleanEnv()
    })
    const snapshot = await getSnapshot()
    if (res.code !== 0) {
      return {
        ok: false,
        message: `更新设置失败：${res.stderr.trim() || `exit ${res.code}`}`,
        snapshot
      }
    }
    return { ok: true, message: `已更新设置 ${key}。`, snapshot }
  }

  async function setTriggerShortcut(shortcut: string): Promise<ActionResult> {
    const validationError = triggerShortcutValidationError(shortcut)
    if (validationError) {
      return { ok: false, message: validationError }
    }
    const canonical = normalizeTriggerShortcutInput(shortcut)
    if (!canonical) {
      return {
        ok: false,
        message: `非法唤起快捷键：${String(shortcut)}；支持双击修饰键（double-option/double-command/double-control/double-shift）或组合键（如 ⌥⌘J、F6）。`
      }
    }
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed) {
      return { ok: false, message: `未找到 ${appPath}，无法修改唤起快捷键。` }
    }
    if (!installInfo.triggerShortcutSupported) {
      return {
        ok: false,
        message: `当前 A2Orca 版本（v${installInfo.version ?? '未知'}）不支持自定义唤起快捷键，请先升级至 ${MIN_TRIGGER_SHORTCUT_VERSION}。`
      }
    }
    const res = await execFile(helperBinPath, ['--set-pref', 'triggerShortcut', canonical], {
      timeoutMs: 8000,
      env: cleanEnv()
    })
    const snapshot = await getSnapshot()
    if (res.code !== 0) {
      const detail =
        res.stderr.trim() ||
        res.stdout.trim() ||
        (res.timedOut ? '切换唤起快捷键超时' : `exit ${res.code}`)
      return { ok: false, message: detail, snapshot }
    }
    if (snapshot.settings.triggerShortcutStatus === 'conflict' || snapshot.settings.triggerShortcutStatus === 'error') {
      return {
        ok: false,
        message: snapshot.settings.triggerShortcutMessage || `${formatTriggerShortcutDisplay(canonical)} 注册失败。`,
        snapshot
      }
    }
    const active = snapshot.settings.triggerShortcut ?? canonical
    return {
      ok: true,
      message: snapshot.helperRunning
        ? `唤起快捷键已切换为 ${formatTriggerShortcutDisplay(active)}，立即生效。`
        : `已保存唤起快捷键 ${formatTriggerShortcutDisplay(active)}，后台 Helper 启动后生效。`,
      snapshot
    }
  }

  async function recordTriggerShortcut(): Promise<ActionResult> {
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed || !installInfo.triggerShortcutSupported) {
      return {
        ok: false,
        message: installInfo.installed
          ? `当前 A2Orca 版本（v${installInfo.version ?? '未知'}）不支持录制唤起快捷键，请先升级至 ${MIN_TRIGGER_SHORTCUT_VERSION}。`
          : `未找到 ${appPath}，无法录制唤起快捷键。`
      }
    }
    const res = await execFile(helperBinPath, ['--trigger', 'recordShortcut'], {
      timeoutMs: 5000,
      env: cleanEnv()
    })
    if (res.code !== 0) {
      return {
        ok: false,
        message: res.stderr.trim() || res.stdout.trim() || `打开快捷键录制浮窗失败（exit ${res.code}）`
      }
    }
    return {
      ok: true,
      message: '已弹出快捷键录制浮窗：请在浮窗里直接按下组合键，保存后自动生效。'
    }
  }

  async function openPrivacy(kind: PrivacyKind): Promise<ActionResult> {
    if (kind !== 'accessibility' && kind !== 'screen') {
      return { ok: false, message: `不支持的隐私页类型：${String(kind)}` }
    }
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed || !installInfo.cliSupported) {
      return { ok: false, message: '需要已安装 A2Orca 3.0.0 以上版本才能直达系统隐私设置页。' }
    }
    const res = await execFile(helperBinPath, ['--open-privacy', kind], {
      timeoutMs: 5000,
      env: cleanEnv()
    })
    if (res.code !== 0) {
      return { ok: false, message: `打开系统隐私设置失败：${res.stderr.trim() || `exit ${res.code}`}` }
    }
    return {
      ok: true,
      message: kind === 'accessibility' ? '已打开「辅助功能」设置页。' : '已打开「屏幕录制」设置页。'
    }
  }

  async function triggerHelper(kind: TriggerKind): Promise<ActionResult> {
    if (kind !== 'compose' && kind !== 'shot') {
      return { ok: false, message: `不支持的触发动作：${String(kind)}` }
    }
    const installInfo = await readInstalledVersion()
    if (!installInfo.installed || !installInfo.cliSupported) {
      return { ok: false, message: '需要已安装 A2Orca 3.0.0 以上版本才能远程触发。' }
    }
    const res = await execFile(helperBinPath, ['--trigger', kind], {
      timeoutMs: 5000,
      env: cleanEnv()
    })
    if (res.code !== 0) {
      return {
        ok: false,
        message: res.stderr.trim() || `触发 ${kind} 失败（exit ${res.code}）`
      }
    }
    return {
      ok: true,
      message: kind === 'shot' ? '已触发框选截图。' : '已触发快捷派活面板。'
    }
  }

  async function listHistory(limit = 50): Promise<HistoryResult> {
    const safeLimit = Number.isFinite(limit) && limit > 0 ? Math.min(Math.floor(limit), 200) : 50
    if (!(await pathExists(outboxDir))) {
      return {
        entries: [],
        stats: { total: 0, sent: 0, failed: 0, pending: 0 },
        inspectedFiles: 0,
        outboxDir
      }
    }
    let files: string[]
    try {
      files = await readDir(outboxDir)
    } catch {
      return {
        entries: [],
        stats: { total: 0, sent: 0, failed: 0, pending: 0 },
        inspectedFiles: 0,
        outboxDir
      }
    }

    const sortedJson = files
      .filter((name) => !name.startsWith('.') && name.toLowerCase().endsWith('.json'))
      .sort((a, b) => (a < b ? 1 : a > b ? -1 : 0))

    const maxInspect = safeLimit + 25
    const entries: HistoryEntryItem[] = []
    let inspectedFiles = 0

    for (const filename of sortedJson) {
      if (entries.length >= safeLimit || inspectedFiles >= maxInspect) break
      inspectedFiles += 1
      try {
        const raw = await readTextFile(path.join(outboxDir, filename))
        const item = parseOutboxJson(filename, raw)
        if (item) entries.push(item)
      } catch {
        // Ignore unreadable/corrupt outbox file
      }
    }

    entries.sort((a, b) => {
      if (a.createdAt !== b.createdAt) return a.createdAt < b.createdAt ? 1 : -1
      return a.id < b.id ? 1 : a.id > b.id ? -1 : 0
    })

    let sent = 0
    let failed = 0
    let pending = 0
    for (const item of entries) {
      if (item.status === 'sent') sent += 1
      else if (item.status === 'failed') failed += 1
      else if (item.status === 'pending') pending += 1
    }

    return {
      entries,
      stats: { total: entries.length, sent, failed, pending },
      inspectedFiles,
      outboxDir
    }
  }

  async function retryHistory(id?: string): Promise<RetryHistoryResult> {
    const trimmedId = typeof id === 'string' ? id.trim() : ''
    if (!(await isExecutable(bridgeBinPath))) {
      const history = await listHistory()
      return { ok: false, message: `找不到发送桥 ${bridgeBinPath}。`, history }
    }
    const args = trimmedId ? ['retry', trimmedId] : ['retry']
    const res = await execFile(bridgeBinPath, args, {
      timeoutMs: 60000,
      env: cleanEnv()
    })
    const history = await listHistory()
    const stdoutText = res.stdout.trim()
    const stderrText = res.stderr.trim()
    if (res.code === 0) {
      return {
        ok: true,
        message: stdoutText || (trimmedId ? `已重发记录 ${trimmedId}。` : '失败记录重发完成。'),
        history
      }
    }
    const detail = stderrText || stdoutText || (res.timedOut ? '重发超时（60s）' : `exit ${res.code}`)
    return {
      ok: false,
      message: `重发失败：${detail}`,
      history
    }
  }

  async function openHistoryChat(params: { bot: string; chatId: string }): Promise<ActionResult> {
    const bot = typeof params?.bot === 'string' ? params.bot.trim() : ''
    const chatId = typeof params?.chatId === 'string' ? params.chatId.trim() : ''
    if (!chatId) {
      return { ok: false, message: '这条记录没有对应的 Orca 会话，无法跳转。' }
    }
    if (!bot) {
      return { ok: false, message: '这条记录缺少目标 Bot 信息，无法跳转。' }
    }

    const env = cleanEnv()
    const orcaBin = await resolveOrcaBinPath(env)
    if (!orcaBin) {
      return { ok: false, message: '未找到本机 orca 命令，无法跳转到对应会话。' }
    }

    const res = await execFile(
      orcaBin,
      ['bot', 'chats', 'open', '--environment', 'local', '--bot', bot, '--chat', chatId, '--focus', '--json'],
      { timeoutMs: 10000, env }
    )

    let parsed: Record<string, unknown> | null = null
    const rawOut = res.stdout.trim()
    if (rawOut) {
      try {
        const obj = JSON.parse(rawOut)
        if (obj && typeof obj === 'object' && !Array.isArray(obj)) {
          parsed = obj as Record<string, unknown>
        }
      } catch {
        // Ignore non-JSON stdout
      }
    }

    if (res.code === 0 && parsed?.ok !== false) {
      return { ok: true, message: `已跳转到「${bot}」对应会话。` }
    }

    const parsedErr =
      parsed?.error && typeof parsed.error === 'object'
        ? nonEmptyString((parsed.error as Record<string, unknown>).message)
        : null
    const detail =
      parsedErr ||
      res.stderr.trim() ||
      (res.timedOut ? '跳转会话超时（10s）' : `exit ${res.code}`)
    return { ok: false, message: `跳转会话失败：${detail}` }
  }

  return {
    getSnapshot,
    startHelper,
    stopHelper,
    restartHelper,
    setTargetBot,
    setPref,
    setTriggerShortcut,
    recordTriggerShortcut,
    openPrivacy,
    triggerHelper,
    listHistory,
    retryHistory,
    openHistoryChat
  }
}
