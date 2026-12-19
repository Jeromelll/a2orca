import { assert, test } from 'orca/testing'
import {
  formatTriggerShortcutDisplay,
  normalizeTriggerShortcutInput,
  resolveTriggerShortcutDisplay
} from './protocol.ts'

test('normalizeTriggerShortcutInput canonicalizes double modifiers and HotKeySpec combos', () => {
  assert.equal(normalizeTriggerShortcutInput('double-option'), 'double-option')
  assert.equal(normalizeTriggerShortcutInput(' Double-Command '), 'double-command')
  assert.equal(normalizeTriggerShortcutInput('double-control'), 'double-control')
  assert.equal(normalizeTriggerShortcutInput('double-shift'), 'double-shift')
  assert.equal(normalizeTriggerShortcutInput('⌥⌘Space'), '⌥⌘Space')
  assert.equal(normalizeTriggerShortcutInput('⌥⌘ Space'), '⌥⌘Space')
  assert.equal(normalizeTriggerShortcutInput('option+command+space'), '⌥⌘Space')
  assert.equal(normalizeTriggerShortcutInput('cmd+opt+O'), '⌥⌘O')
  assert.equal(normalizeTriggerShortcutInput('shift+command+option+s'), '⌥⇧⌘S')
  assert.equal(normalizeTriggerShortcutInput('F6'), 'F6')
  assert.equal(normalizeTriggerShortcutInput('⌥⌘F6'), '⌥⌘F6')
  assert.equal(normalizeTriggerShortcutInput('⌃⌥O'), '⌃⌥O')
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
  assert.equal(formatTriggerShortcutDisplay('⌥⌘Space'), '⌥⌘Space')
  assert.equal(formatTriggerShortcutDisplay(''), '双击 ⌥')
  assert.equal(resolveTriggerShortcutDisplay({ triggerShortcut: 'double-shift' }), '双击 ⇧')
  assert.equal(
    resolveTriggerShortcutDisplay({ triggerShortcut: 'double-shift', triggerShortcutDisplay: '双击 ⇧' }),
    '双击 ⇧'
  )
  assert.equal(resolveTriggerShortcutDisplay(null), '双击 ⌥')
})
