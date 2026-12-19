import {
  atom,
  Badge,
  Button,
  Callout,
  Card,
  EmptyState,
  Heading,
  IconButton,
  Input,
  List,
  ListItem,
  plugin,
  RadioGroup,
  read,
  Row,
  Select,
  set,
  Spinner,
  Stack,
  Switch,
  Text,
  type IconName,
  type PanelContext,
  type Tone
} from 'orca'
import {
  DEFAULT_TRIGGER_SHORTCUT,
  DOUBLE_TAP_SHORTCUT_OPTIONS,
  TRIGGER_SHORTCUT_PRESETS,
  formatLocalDateTime,
  formatTriggerShortcutDisplay,
  isDoubleTapShortcut,
  isTriggerShortcutSupportedVersion,
  normalizeTriggerShortcutInput,
  resolveDefaultBotName,
  triggerShortcutValidationError,
  type A2OrcaSnapshot,
  type HelperPrefKey,
  type HistoryEntryItem,
  type HistoryResult,
  type PrivacyKind,
  type TriggerKind,
  type TriggerShortcutStatus
} from './protocol.ts'

type FeedbackState = { tone: Tone; text: string } | null

const snapshotAtom = atom<A2OrcaSnapshot | null>(null)
const historyAtom = atom<HistoryResult | null>(null)
const loadingAtom = atom<boolean>(true)
const busyActionAtom = atom<string | null>(null)
const feedbackAtom = atom<FeedbackState>(null)
const historyFeedbackAtom = atom<FeedbackState>(null)
const shortcutModeOverrideAtom = atom<'double' | 'combo' | null>(null)
const shortcutDraftAtom = atom<string>('')
const lastKnownShortcutAtom = atom<string>('')

function formatStatusBadge(snapshot: A2OrcaSnapshot): { label: string; tone: Tone } {
  if (!snapshot.installed) return { label: '未安装', tone: 'warning' }
  if (!snapshot.cliSupported) return { label: '需升级', tone: 'warning' }
  if (!snapshot.helperRunning) return { label: '未启动', tone: 'neutral' }
  if (snapshot.accessibilityTrusted === true && snapshot.screenCaptureGranted === true) {
    return { label: '运行中', tone: 'success' }
  }
  if (snapshot.accessibilityTrusted === false || snapshot.screenCaptureGranted === false) {
    return { label: '待授权', tone: 'warning' }
  }
  return { label: '检测中', tone: 'neutral' }
}

function formatPermissionBadge(
  value: boolean | null,
  helperRunning: boolean
): { label: string; tone: Tone; buttonLabel: string } {
  if (!helperRunning) {
    return { label: '未检测', tone: 'neutral', buttonLabel: '打开设置' }
  }
  if (value === true) {
    return { label: '已授权', tone: 'success', buttonLabel: '打开设置' }
  }
  if (value === false) {
    return { label: '未授权', tone: 'warning', buttonLabel: '去授权' }
  }
  return { label: '检测中', tone: 'neutral', buttonLabel: '打开设置' }
}

function formatEntryStatus(status: HistoryEntryItem['status']): { label: string; icon: IconName; tone: Tone } {
  switch (status) {
    case 'sent':
      return { label: '已送达', icon: 'check', tone: 'success' }
    case 'failed':
      return { label: '失败', icon: 'error', tone: 'danger' }
    case 'pending':
      return { label: '待发', icon: 'activity', tone: 'warning' }
    default:
      return { label: '未知', icon: 'info', tone: 'neutral' }
  }
}

function clipSingleLine(text: string, maxChars = 60): string {
  const flat = text.replace(/\s+/g, ' ').trim()
  if (flat.length <= maxChars) return flat
  return `${flat.slice(0, maxChars)}…`
}

function applySnapshot(next: A2OrcaSnapshot): void {
  set(snapshotAtom, next)
  const current = next.settings.triggerShortcut ?? DEFAULT_TRIGGER_SHORTCUT
  if (read(lastKnownShortcutAtom) !== current) {
    set(lastKnownShortcutAtom, current)
    set(shortcutModeOverrideAtom, null)
    set(shortcutDraftAtom, isDoubleTapShortcut(current) ? '' : current)
  }
}

async function refreshSnapshot(signal?: AbortSignal): Promise<void> {
  try {
    const snap = await plugin.request('a2orca.getSnapshot', { refresh: true }, { signal })
    if (signal?.aborted) return
    applySnapshot(snap)
  } catch (err) {
    if (signal?.aborted) return
    set(feedbackAtom, { tone: 'danger', text: `获取状态失败：${(err as Error).message}` })
  }
}

async function refreshHistory(signal?: AbortSignal): Promise<void> {
  try {
    const history = await plugin.request('a2orca.listHistory', { limit: 50 }, { signal })
    if (signal?.aborted) return
    set(historyAtom, history)
  } catch (err) {
    if (signal?.aborted) return
    set(historyFeedbackAtom, { tone: 'danger', text: `读取历史台账失败：${(err as Error).message}` })
  }
}

async function refreshAll(signal?: AbortSignal): Promise<void> {
  set(busyActionAtom, 'refresh')
  try {
    await Promise.all([refreshSnapshot(signal), refreshHistory(signal)])
  } finally {
    if (!signal?.aborted) {
      set(loadingAtom, false)
      set(busyActionAtom, null)
    }
  }
}

async function runAction(
  tag: string,
  fn: () => Promise<{ ok: boolean; message: string; snapshot?: A2OrcaSnapshot }>
): Promise<void> {
  set(busyActionAtom, tag)
  set(feedbackAtom, null)
  try {
    const res = await fn()
    if (res.snapshot) applySnapshot(res.snapshot)
    set(feedbackAtom, { tone: res.ok ? 'success' : 'danger', text: res.message })
  } catch (err) {
    set(feedbackAtom, { tone: 'danger', text: (err as Error).message || '操作失败' })
  } finally {
    set(busyActionAtom, null)
  }
}

async function onStartHelper(): Promise<void> {
  await runAction('start', () => plugin.request('a2orca.startHelper'))
}

async function onRestartHelper(): Promise<void> {
  await runAction('restart', () => plugin.request('a2orca.restartHelper'))
}

async function onStopHelper(): Promise<void> {
  await runAction('stop', () => plugin.request('a2orca.stopHelper'))
}

async function onTrigger(kind: TriggerKind): Promise<void> {
  await runAction(`trigger:${kind}`, () => plugin.request('a2orca.triggerHelper', { kind }))
}

async function onOpenPrivacy(kind: PrivacyKind): Promise<void> {
  await runAction(`privacy:${kind}`, () => plugin.request('a2orca.openPrivacy', { kind }))
}

async function onTargetBotChange(bot: string): Promise<void> {
  if (!bot || bot === '__none__') return
  await runAction('targetBot', () => plugin.request('a2orca.setTargetBot', { bot }))
}

async function onPrefChange(key: HelperPrefKey, value: boolean): Promise<void> {
  await runAction(`pref:${key}`, () => plugin.request('a2orca.setPref', { key, value }))
}

async function onShortcutSave(raw: string): Promise<void> {
  const validationError = triggerShortcutValidationError(raw)
  const canonical = normalizeTriggerShortcutInput(raw)
  if (validationError || !canonical) {
    set(feedbackAtom, {
      tone: 'danger',
      text: validationError ?? `非法唤起快捷键：${raw || '（空）'}；请输入 double-option 等双击修饰键，或 ⌥⌘J、F6 这类组合键。`
    })
    return
  }
  await runAction('shortcut', () => plugin.request('a2orca.setTriggerShortcut', { shortcut: canonical }))
  set(shortcutModeOverrideAtom, null)
}

async function onRecordShortcut(): Promise<void> {
  await runAction('shortcut:record', () => plugin.request('a2orca.recordTriggerShortcut'))
}

async function onRetryHistory(id?: string): Promise<void> {
  if (read(busyActionAtom) !== null) return
  set(busyActionAtom, id ? `retry:${id}` : 'retry:all')
  set(historyFeedbackAtom, null)
  try {
    const res = await plugin.request('a2orca.retryHistory', id ? { id } : {})
    set(historyAtom, res.history)
    set(historyFeedbackAtom, { tone: res.ok ? 'success' : 'danger', text: res.message })
  } catch (err) {
    set(historyFeedbackAtom, { tone: 'danger', text: `重发失败：${(err as Error).message}` })
  } finally {
    set(busyActionAtom, null)
  }
}

async function onOpenHistoryChat(entry: HistoryEntryItem): Promise<void> {
  if (read(busyActionAtom) !== null) return
  if (!entry.chatId) {
    set(historyFeedbackAtom, {
      tone: 'warning',
      text: '这条记录没有对应的 Orca 会话，无法跳转。'
    })
    return
  }
  set(busyActionAtom, `openChat:${entry.id}`)
  set(historyFeedbackAtom, null)
  try {
    const res = await plugin.request('a2orca.openChat', {
      bot: entry.bot,
      chatId: entry.chatId
    })
    set(historyFeedbackAtom, { tone: res.ok ? 'success' : 'danger', text: res.message })
  } catch (err) {
    set(historyFeedbackAtom, { tone: 'danger', text: `跳转会话失败：${(err as Error).message}` })
  } finally {
    set(busyActionAtom, null)
  }
}

export function setup(ctx: PanelContext): void {
  ctx.subscriptions.push(
    plugin.on('a2orca.snapshot', (nextSnapshot) => {
      applySnapshot(nextSnapshot)
    }),
    plugin.on('a2orca.historyChanged', (nextHistory) => {
      set(historyAtom, nextHistory)
    })
  )
  void refreshAll(ctx.signal)
}

export default function A2OrcaControlPanel() {
  const snapshot = read(snapshotAtom)
  const history = read(historyAtom)
  const loading = read(loadingAtom)
  const busy = read(busyActionAtom) !== null
  const feedback = read(feedbackAtom)
  const historyFeedback = read(historyFeedbackAtom)

  if (loading && !snapshot) {
    return (
      <Stack gap="md">
        <Row justify="between" align="center">
          <Heading level={2}>A2Orca</Heading>
          <Badge tone="neutral">加载中</Badge>
        </Row>
        <Spinner label="正在读取 A2Orca 状态与历史台账" />
      </Stack>
    )
  }

  const snap: A2OrcaSnapshot = snapshot ?? {
    installed: false,
    cliSupported: false,
    triggerShortcutSupported: false,
    appPath: '/Applications/A2Orca.app',
    version: null,
    bundleIdentifier: 'com.onorca.entry',
    helperRunning: false,
    helperPids: [],
    accessibilityTrusted: null,
    screenCaptureGranted: null,
    settings: {
      defaultNewChat: true,
      autoAppShot: true,
      showInDock: false,
      launchAtLogin: false,
      visionWindowText: false,
      targetBot: null,
      triggerShortcut: DEFAULT_TRIGGER_SHORTCUT,
      triggerShortcutDisplay: '双击 ⌥',
      triggerShortcutStatus: 'inactive',
      triggerShortcutMessage: '后台 Helper 未运行，唤起快捷键尚未注册。'
    },
    bots: [],
    targetBot: null,
    checkedAt: 0,
    error: null
  }

  const badge = formatStatusBadge(snap)
  const canControlHelper = snap.installed && snap.cliSupported
  const canTrigger = canControlHelper && snap.helperRunning
  const accessibilityView = formatPermissionBadge(snap.accessibilityTrusted, snap.helperRunning)
  const screenView = formatPermissionBadge(snap.screenCaptureGranted, snap.helperRunning)
  const awaitingPermissionReport =
    snap.helperRunning &&
    snap.cliSupported &&
    (snap.accessibilityTrusted === null || snap.screenCaptureGranted === null)

  const shortcutSupported =
    snap.triggerShortcutSupported ?? isTriggerShortcutSupportedVersion(snap.version)
  const currentShortcut = snap.settings.triggerShortcut ?? DEFAULT_TRIGGER_SHORTCUT
  const currentShortcutDisplay =
    snap.settings.triggerShortcutDisplay ?? formatTriggerShortcutDisplay(currentShortcut)
  const shortcutStatus: TriggerShortcutStatus = snap.settings.triggerShortcutStatus ?? 'inactive'
  const shortcutMessage = snap.settings.triggerShortcutMessage ?? ''
  const shortcutMode =
    read(shortcutModeOverrideAtom) ?? (isDoubleTapShortcut(currentShortcut) ? 'double' : 'combo')
  const shortcutStatusView: { label: string; tone: Tone } =
    shortcutStatus === 'active'
      ? { label: '已生效', tone: 'success' }
      : shortcutStatus === 'conflict'
        ? { label: '冲突', tone: 'warning' }
        : shortcutStatus === 'error'
          ? { label: '异常', tone: 'danger' }
          : { label: '未生效', tone: 'neutral' }
  const presetValue =
    !isDoubleTapShortcut(currentShortcut) && TRIGGER_SHORTCUT_PRESETS.includes(currentShortcut)
      ? currentShortcut
      : '__custom__'
  const doubleValue =
    isDoubleTapShortcut(currentShortcut) && shortcutMode === 'double'
      ? currentShortcut
      : DEFAULT_TRIGGER_SHORTCUT

  const botOptions =
    snap.bots.length > 0
      ? snap.bots.map((name) => ({ value: name, label: name }))
      : [{ value: '__none__', label: '未找到 Bot', disabled: true }]
  const resolvedDefaultBot = resolveDefaultBotName(snap.bots, snap.targetBot)
  const selectedBot = resolvedDefaultBot || '__none__' 

  const entries = history?.entries ?? []
  const stats = history?.stats ?? { total: 0, sent: 0, failed: 0, pending: 0 }
  const visibleEntries = entries.slice(0, 20)

  const pidLabel = snap.helperPids.length > 0 ? `PID ${snap.helperPids.join(', ')}` : '未运行'
  const versionLabel = snap.version ? `v${snap.version}` : '未安装'
  const statsText =
    stats.total === 0
      ? '暂无记录 · 点击记录可直接跳转到对应会话'
      : stats.pending > 0
        ? `共 ${stats.total} 条 · 已送达 ${stats.sent} · 失败 ${stats.failed} · 待发 ${stats.pending} · 点击跳转会话`
        : `共 ${stats.total} 条 · 已送达 ${stats.sent} · 失败 ${stats.failed} · 点击跳转会话`

  return (
    <Stack gap="md">
      <Row justify="between" align="center">
        <Row gap="xs" align="center">
          <Heading level={2}>A2Orca</Heading>
          <Badge tone={badge.tone}>{badge.label}</Badge>
        </Row>
        <IconButton
          icon="refresh"
          label="刷新全部状态"
          variant="ghost"
          size="sm"
          disabled={busy}
          onPress={() => void refreshAll()}
        />
      </Row>

      {feedback ? (
        <Callout tone={feedback.tone} title={feedback.tone === 'danger' ? '操作提示' : '已完成'}>
          <Text size="xs">{feedback.text}</Text>
        </Callout>
      ) : null}

      {!snap.installed ? (
        <Callout tone="warning" title="未检测到 A2Orca.app" icon="warning">
          <Text size="xs">
            请先在仓库目录运行 ./app/install.sh 将 A2Orca 安装至 {snap.appPath}，安装完成后点击右上角刷新。
          </Text>
        </Callout>
      ) : null}

      {snap.installed && snap.error ? (
        <Callout tone="warning" title="Helper 状态异常" icon="warning">
          <Text size="xs">{snap.error}</Text>
        </Callout>
      ) : null}

      <Card
        title="状态与快捷控制"
        description={`${versionLabel} · ${pidLabel} · 唤起快捷键：${currentShortcutDisplay}`}
      >
        <Stack gap="sm">
          <Text size="xs" muted>
            {snap.settings.autoAppShot
              ? `${currentShortcutDisplay} 默认附带前台窗口截图（AppShot）并并行附带选中文字重点强调；没抓到窗口截图也没有选中文字时只发系统通知，不弹空面板。`
              : `${currentShortcutDisplay} 当前为经典模式：有选字发文字，无选字自动进入框选截图；缺少权限且没有可读选字时只发系统通知，不弹空面板。`}
          </Text>
          <Row gap="xs" wrap>
            {snap.helperRunning ? (
              <Button
                size="sm"
                variant="outline"
                icon="refresh"
                disabled={!canControlHelper || busy}
                onPress={onRestartHelper}
              >
                重启
              </Button>
            ) : (
              <Button
                size="sm"
                tone="accent"
                icon="play"
                disabled={!canControlHelper || busy}
                onPress={onStartHelper}
              >
                启动 Helper
              </Button>
            )}
            <Button
              size="sm"
              variant="outline"
              tone="danger"
              icon="stop"
              disabled={!canControlHelper || !snap.helperRunning || busy}
              onPress={onStopHelper}
            >
              停止
            </Button>
            <Button
              size="sm"
              variant="outline"
              disabled={!canTrigger || busy}
              onPress={() => void onTrigger('shot')}
            >
              框选截图
            </Button>
            <Button
              size="sm"
              variant="outline"
              disabled={!canTrigger || busy}
              onPress={() => void onTrigger('compose')}
            >
              试着派活
            </Button>
          </Row>
        </Stack>
      </Card>

      <Card title="系统权限" description="真实权限由运行中的 Helper 本体上报，绝不继承终端或 Orca 权限">
        <Stack gap="sm">
          {!snap.helperRunning ? (
            <Callout tone="neutral" title="权限暂未检测" icon="info">
              <Text size="xs">Helper 未运行，启动后可检测真实权限。</Text>
            </Callout>
          ) : awaitingPermissionReport ? (
            <Callout tone="neutral" title="正在等待权限上报" icon="info">
              <Text size="xs">待 Helper 上报真实权限，请稍候刷新。</Text>
            </Callout>
          ) : null}

          <Row justify="between" align="center" gap="xs">
            <Row gap="xs" align="center">
              <Text size="sm" weight="medium">
                辅助功能
              </Text>
              <Badge tone={accessibilityView.tone}>{accessibilityView.label}</Badge>
            </Row>
            <Button
              size="xs"
              variant="outline"
              disabled={!canControlHelper || busy}
              onPress={() => void onOpenPrivacy('accessibility')}
            >
              {accessibilityView.buttonLabel}
            </Button>
          </Row>

          <Row justify="between" align="center" gap="xs">
            <Row gap="xs" align="center">
              <Text size="sm" weight="medium">
                屏幕录制
              </Text>
              <Badge tone={screenView.tone}>{screenView.label}</Badge>
            </Row>
            <Button
              size="xs"
              variant="outline"
              disabled={!canControlHelper || busy}
              onPress={() => void onOpenPrivacy('screen')}
            >
              {screenView.buttonLabel}
            </Button>
          </Row>

          <Text size="xs" muted>
            辅助功能授权后自动生效；屏幕录制首次授权后请点上方「重启」使 Helper 生效。
          </Text>
        </Stack>
      </Card>

      <Card title="常规设置" description="修改实时同步至后台 Helper，无需重启">
        <Stack gap="sm">
          <Stack gap="xs">
            <Row justify="between" align="center" gap="xs">
              <Text size="sm" weight="medium">唤起快捷键</Text>
              <Row gap="xs" align="center">
                <Text size="xs" muted>当前生效：{currentShortcutDisplay}</Text>
                <Badge tone={shortcutSupported ? shortcutStatusView.tone : 'warning'}>
                  {shortcutSupported ? shortcutStatusView.label : snap.installed ? '需升级' : '需安装'}
                </Badge>
              </Row>
            </Row>
            {!shortcutSupported ? (
              snap.installed ? (
                <Callout tone="warning" title="请升级 A2Orca" icon="warning">
                  <Text size="xs">
                    {`当前 A2Orca 版本（${snap.version ? `v${snap.version}` : '未知版本'}）不支持自定义唤起快捷键，仍固定为双击 ⌥；升级到 3.5.0 后可在此选择双击修饰键或组合键。`}
                  </Text>
                </Callout>
              ) : (
                <Callout tone="warning" title="请先安装 A2Orca" icon="warning">
                  <Text size="xs">
                    未检测到已安装的 A2Orca，当前无法使用自定义唤起快捷键；A2Orca 3.5.0 起支持在此选择双击修饰键或组合键，请先运行 ./app/install.sh 安装。
                  </Text>
                </Callout>
              )
            ) : (
              <>
                {shortcutStatus === 'conflict' || shortcutStatus === 'error' ? (
                  <Callout
                    tone={shortcutStatus === 'conflict' ? 'warning' : 'danger'}
                    title={shortcutStatus === 'conflict' ? '快捷键冲突' : '快捷键异常'}
                    icon={shortcutStatus === 'conflict' ? 'warning' : 'error'}
                  >
                    <Text size="xs">{shortcutMessage || `${currentShortcutDisplay} 未生效。`}</Text>
                  </Callout>
                ) : shortcutMessage ? (
                  <Text size="xs" muted>{shortcutMessage}</Text>
                ) : null}
                <RadioGroup
                  label="唤起方式"
                  value={shortcutMode}
                  options={[
                    { value: 'double', label: '双击修饰键', description: '沿用辅助功能权限，左或右键都识别' },
                    {
                      value: 'combo',
                      label: '组合键',
                      description: 'Carbon 全局热键，触发本身不需要辅助功能权限；抓选字仍需辅助功能'
                    }
                  ]}
                  orientation="horizontal"
                  disabled={!canControlHelper || busy}
                  onChange={(value) => set(shortcutModeOverrideAtom, value === 'combo' ? 'combo' : 'double')}
                />
                {shortcutMode === 'double' ? (
                  <Select
                    label="双击修饰键"
                    value={doubleValue}
                    options={DOUBLE_TAP_SHORTCUT_OPTIONS.map((option) => ({
                      value: option.value,
                      label: option.label
                    }))}
                    disabled={!canControlHelper || busy}
                    onChange={(value) => void onShortcutSave(value)}
                  />
                ) : (
                  <Stack gap="xs">
                    <Select
                      label="组合键预设"
                      value={presetValue}
                      options={[
                        { value: '__custom__', label: '自定义 / 直接录制', disabled: true },
                        ...TRIGGER_SHORTCUT_PRESETS.map((preset) => ({ value: preset, label: preset }))
                      ]}
                      disabled={!canControlHelper || busy}
                      onChange={(value) => {
                        if (value !== '__custom__') void onShortcutSave(value)
                      }}
                    />
                    <Input
                      label="组合键"
                      value={read(shortcutDraftAtom)}
                      placeholder="点「直接按下录制」，或手动输入如 ⌥⌘J / F6"
                      disabled={!canControlHelper || busy}
                      onChange={(value) => set(shortcutDraftAtom, value)}
                      onSubmit={(value) => void onShortcutSave(value)}
                    />
                    <Row gap="xs" wrap>
                      <Button
                        size="sm"
                        tone="accent"
                        icon="play"
                        disabled={!canControlHelper || busy}
                        onPress={() => void onRecordShortcut()}
                      >
                        直接按下录制
                      </Button>
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={!canControlHelper || busy}
                        onPress={() => void onShortcutSave(read(shortcutDraftAtom))}
                      >
                        应用组合键
                      </Button>
                    </Row>
                  </Stack>
                )}
                <Text size="xs" muted>
                  双击修饰键沿用辅助功能权限；组合键走 Carbon 全局热键，触发本身不需要辅助功能权限，抓取选中文字仍需「辅助功能」。系统占用组合（如 ⌥⌘Space、⌘Space）会被拦截且不改动原设置；冲突或失败时显示原因并保留上一个可用快捷键。
                </Text>
              </>
            )}
          </Stack>
          <Stack gap="xs">
            <Select
              label="默认目标 Bot"
              value={selectedBot}
              options={botOptions}
              disabled={snap.bots.length === 0 || busy}
              onChange={(value) => void onTargetBotChange(value)}
            />
            <Text size="xs" muted>
              自动路由未命中专职 Bot 时的默认兜底 Bot，同时兼容 CLI / 旧入口。
            </Text>
          </Stack>
          <Select
            label="默认 Enter 投递方式"
            value={snap.settings.defaultNewChat ? 'new' : 'entry'}
            options={[
              { value: 'new', label: '新建独立会话' },
              { value: 'entry', label: '复用固定入口会话' }
            ]}
            disabled={!canControlHelper || busy}
            onChange={(value) => void onPrefChange('defaultNewChat', value === 'new')}
          />
          <Switch
            label="默认附带窗口截图（AppShot）"
            checked={snap.settings.autoAppShot}
            disabled={!canControlHelper || busy}
            onChange={(checked) => void onPrefChange('autoAppShot', checked)}
          />
          <Switch
            label="开机自动启动"
            checked={snap.settings.launchAtLogin}
            disabled={!canControlHelper || busy}
            onChange={(checked) => void onPrefChange('launchAtLogin', checked)}
          />
          <Switch
            label="在 Dock 显示图标"
            checked={snap.settings.showInDock}
            disabled={!canControlHelper || busy}
            onChange={(checked) => void onPrefChange('showInDock', checked)}
          />
          <Switch
            label="用本机视觉模型补充窗口文字（较慢，默认关闭）"
            checked={snap.settings.visionWindowText === true}
            disabled={!canControlHelper || busy}
            onChange={(checked) => void onPrefChange('visionWindowText', checked)}
          />
        </Stack>
      </Card>

      <Card title="历史运行台账" description={statsText}>
        <Stack gap="sm">
          <Row gap="xs" wrap>
            <Button
              size="xs"
              variant="outline"
              icon="refresh"
              disabled={busy}
              onPress={() => void refreshHistory()}
            >
              刷新
            </Button>
            <Button
              size="xs"
              tone="accent"
              disabled={stats.failed === 0 || busy}
              onPress={() => void onRetryHistory()}
            >
              重发全部失败
            </Button>
          </Row>

          {historyFeedback ? (
            <Callout
              tone={historyFeedback.tone}
              title={historyFeedback.tone === 'success' ? '会话跳转' : '台账提示'}
            >
              <Text size="xs">{historyFeedback.text}</Text>
            </Callout>
          ) : null}

          {visibleEntries.length === 0 ? (
            <EmptyState
              title="暂无发送记录"
              description={`通过${currentShortcutDisplay}或快捷派活发送任务后，历史台账会展示在这里。`}
              icon="file-text"
            />
          ) : (
            <List label="最近发送记录">
              {visibleEntries.map((entry) => {
                const st = formatEntryStatus(entry.status)
                const modeLabel = entry.chatMode === 'new' ? '新建会话' : '固定入口'
                const timeLabel = formatLocalDateTime(entry.createdAt)
                const baseDesc = `${st.label} · ${entry.bot}（${modeLabel}）· ${timeLabel}`
                if (entry.status === 'failed') {
                  const description = entry.error
                    ? `${baseDesc} · ${clipSingleLine(entry.error)}`
                    : baseDesc
                  return (
                    <ListItem
                      key={entry.id}
                      title={entry.summary}
                      description={description}
                      icon={st.icon}
                    >
                      <Row gap="xs">
                        {entry.chatId ? (
                          <Button
                            size="xs"
                            variant="ghost"
                            disabled={busy}
                            onPress={() => void onOpenHistoryChat(entry)}
                          >
                            跳转
                          </Button>
                        ) : null}
                        <Button
                          size="xs"
                          variant="outline"
                          tone="accent"
                          disabled={busy}
                          onPress={() => void onRetryHistory(entry.id)}
                        >
                          重发
                        </Button>
                      </Row>
                    </ListItem>
                  )
                }
                return (
                  <ListItem
                    key={entry.id}
                    title={entry.summary}
                    description={baseDesc}
                    icon={st.icon}
                    disabled={busy}
                    onPress={() => void onOpenHistoryChat(entry)}
                  />
                )
              })}
            </List>
          )}
        </Stack>
      </Card>
    </Stack>
  )
}
