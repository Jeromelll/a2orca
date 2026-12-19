import { assert, test } from 'orca/testing'
import {
  RESERVED_SYSTEM_SHORTCUTS,
  TRIGGER_SHORTCUT_PRESETS,
  formatTriggerShortcutDisplay,
  isTriggerShortcutSupportedVersion,
  normalizeTriggerShortcutInput,
  resolveTriggerShortcutDisplay,
  triggerShortcutValidationError
} from './protocol.ts'

test('normalizeTriggerShortcutInput canonicalizes double modifiers and HotKeySpec combos', () => {
  assert.equal(normalizeTriggerShortcutInput('double-option'), 'double-option')
  assert.equal(normalizeTriggerShortcutInput(' Double-Command '), 'double-command')
  assert.equal(normalizeTriggerShortcutInput('double-control'), 'double-control')
  assert.equal(normalizeTriggerShortcutInput('double-shift'), 'double-shift')
  assert.equal(normalizeTriggerShortcutInput('⌥⌘J'), '⌥⌘J')
  assert.equal(normalizeTriggerShortcutInput('⌥⌘ J'), '⌥⌘J')
  assert.equal(normalizeTriggerShortcutInput('option+command+j'), '⌥⌘J')
  assert.equal(normalizeTriggerShortcutInput('cmd+opt+O'), '⌥⌘O')
  assert.equal(normalizeTriggerShortcutInput('shift+command+option+s'), '⌥⇧⌘S')
  assert.equal(normalizeTriggerShortcutInput('F6'), 'F6')
  assert.equal(normalizeTriggerShortcutInput('⌥⌘F6'), '⌥⌘F6')
  assert.equal(normalizeTriggerShortcutInput('⌃⌥O'), '⌃⌥O')
  assert.equal(normalizeTriggerShortcutInput('control+command+tab'), '⌃⌘Tab')
  assert.equal(normalizeTriggerShortcutInput('⌃⌘TAB'), '⌃⌘Tab')
  assert.equal(normalizeTriggerShortcutInput('control+command+return'), '⌃⌘Return')
  assert.equal(normalizeTriggerShortcutInput('⌃⌘return'), '⌃⌘Return')
  assert.equal(normalizeTriggerShortcutInput('control+command+esc'), '⌃⌘Esc')
  assert.equal(normalizeTriggerShortcutInput('⌃⌘ESC'), '⌃⌘Esc')
})

test('normalizeTriggerShortcutInput rejects macOS reserved combinations and validationError explains why', () => {
  for (const reserved of ['⌥⌘Space', 'option+command+space', '⌘Space', '⌘Tab', '⌥⌘Esc']) {
    assert.equal(normalizeTriggerShortcutInput(reserved), null)
  }
  assert.ok(RESERVED_SYSTEM_SHORTCUTS['⌥⌘Space']?.includes('Finder'))
  assert.ok(RESERVED_SYSTEM_SHORTCUTS['⌘Space']?.includes('Spotlight'))
  assert.match(triggerShortcutValidationError('option+command+space') ?? '', /系统占用/)
  assert.match(triggerShortcutValidationError('⌥⌘Space') ?? '', /Finder/)
  assert.match(triggerShortcutValidationError('hyper+O') ?? '', /非法唤起快捷键/)
  assert.equal(triggerShortcutValidationError('option+command+j'), null)
  assert.equal(triggerShortcutValidationError('double-option'), null)
  assert.equal(TRIGGER_SHORTCUT_PRESETS.includes('⌥⌘Space'), false)
  assert.ok(TRIGGER_SHORTCUT_PRESETS.includes('⌥⌘J'))
  for (const preset of TRIGGER_SHORTCUT_PRESETS) {
    assert.equal(normalizeTriggerShortcutInput(preset), preset)
  }
})

test('isTriggerShortcutSupportedVersion requires app >= 3.5.0', () => {
  assert.equal(isTriggerShortcutSupportedVersion('3.0.0'), false)
  assert.equal(isTriggerShortcutSupportedVersion('3.4.9'), false)
  assert.equal(isTriggerShortcutSupportedVersion('3.5.0'), true)
  assert.equal(isTriggerShortcutSupportedVersion('3.5.1'), true)
  assert.equal(isTriggerShortcutSupportedVersion('4.0.0'), true)
  assert.equal(isTriggerShortcutSupportedVersion('2.9.9'), false)
  assert.equal(isTriggerShortcutSupportedVersion(null), false)
})

test('normalizeTriggerShortcutInput rejects unknown keys, bare typing keys, and empty input', () => {
  assert.equal(normalizeTriggerShortcutInput(''), null)
  assert.equal(normalizeTriggerShortcutInput('   '), null)
  assert.equal(normalizeTriggerShortcutInput(undefined), null)
  assert.equal(normalizeTriggerShortcutInput('double-unknown'), null)
  assert.equal(normalizeTriggerShortcutInput('A'), null)
  assert.equal(normalizeTriggerShortcutInput('Space'), null)
  assert.equal(normalizeTriggerShortcutInput('hyper+O'), null)
  assert.equal(normalizeTriggerShortcutInput('⌥⌘F13'), null)
  assert.equal(normalizeTriggerShortcutInput('⌘'), null)
})

test('formatTriggerShortcutDisplay and resolveTriggerShortcutDisplay follow the current shortcut', () => {
  assert.equal(formatTriggerShortcutDisplay('double-option'), '双击 ⌥')
  assert.equal(formatTriggerShortcutDisplay('double-command'), '双击 ⌘')
  assert.equal(formatTriggerShortcutDisplay('⌥⌘J'), '⌥⌘J')
  assert.equal(formatTriggerShortcutDisplay('⌃⌘Tab'), '⌃⌘Tab')
  assert.equal(formatTriggerShortcutDisplay(''), '双击 ⌥')
  assert.equal(resolveTriggerShortcutDisplay({ triggerShortcut: 'double-shift' }), '双击 ⇧')
  assert.equal(
    resolveTriggerShortcutDisplay({ triggerShortcut: 'double-shift', triggerShortcutDisplay: '双击 ⇧' }),
    '双击 ⇧'
  )
  assert.equal(resolveTriggerShortcutDisplay(null), '双击 ⌥')
})
