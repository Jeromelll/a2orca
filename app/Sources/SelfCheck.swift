import AppKit
import Carbon.HIToolbox

/// `--self-check`：不显示任何界面，跑完打印结果并退出（0 通过 / 1 失败）。
/// 只覆盖能机器判定的部分：热键换算、argv 拼装、截图坐标换算、bot 列表、权限状态打印。
enum SelfCheck {
    static func run() -> Bool {
        var total = 0
        var failed = 0

        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            total += 1
            if !ok { failed += 1 }
            let suffix = detail.isEmpty ? "" : " —— \(detail)"
            print("  \(ok ? "✓" : "✗") \(name)\(suffix)")
        }

        print("A2Orca \(AppInfo.version) --self-check")
        print("")

        // 1. 热键字符串 ↔ Carbon 键码/修饰键
        print("[1] 热键换算")
        for preset in HotKeySpec.textPresets + HotKeySpec.shotPresets {
            guard let spec = HotKeySpec.parse(preset) else {
                check("解析 \(preset)", false, "parse 返回 nil")
                continue
            }
            let formatted = HotKeySpec.format(spec)
            let reparsed = HotKeySpec.parse(formatted)
            let stable = reparsed == spec
            check(
                "往返 \(preset) → \(formatted)",
                stable,
                stable ? "keyCode=\(spec.keyCode) mods=\(spec.carbonModifiers)" : "再解析得到 \(String(describing: reparsed))"
            )
        }
        if let longForm = HotKeySpec.parse("option+command+O"),
           let symbols = HotKeySpec.parse("⌥⌘O") {
            check(
                "长写法与符号写法同值",
                longForm == symbols,
                "\(HotKeySpec.format(longForm)) keyCode=\(longForm.keyCode)"
            )
        } else {
            check("长写法与符号写法同值", false, "option+command+O 或 ⌥⌘O 解析失败")
        }
        if let spec = HotKeySpec.parse("⌥⌘O") {
            let expected = UInt32(optionKey) | UInt32(cmdKey)
            check(
                "修饰键位对应 Carbon",
                spec.carbonModifiers == expected,
                "得到 \(spec.carbonModifiers)，期望 \(expected)（optionKey|cmdKey）"
            )
            check("⌘O 的键码是 kVK_ANSI_O", spec.keyCode == UInt32(kVK_ANSI_O), "得到 \(spec.keyCode)")
        } else {
            check("修饰键位对应 Carbon", false, "⌥⌘O 解析失败")
        }
        check("F6 解析到 kVK_F6", HotKeySpec.parse("F6")?.keyCode == UInt32(kVK_F6), "")
        check("shift 顺序不影响规范写法", HotKeySpec.parse("⌥⌘⇧S").map { HotKeySpec.format($0) } == "⌥⇧⌘S", "")
        check("拒绝未知修饰键", HotKeySpec.parse("hyper+O") == nil, "")
        check("拒绝只有修饰键", HotKeySpec.parse("⌘") == nil, "")

        // 双击 Option 检测器纯逻辑（2.1.0+ 生产不再注册 Carbon 全局热键，移除旧 F19 探针避免热键被占误报）
        var detector = DoubleTapOptionDetector()
        let doubleTapOK = !detector.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.00)
            && !detector.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.10)
            && !detector.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.22)
            && detector.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.32)
        let cooldownOK = !detector.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 1.40)
            && !detector.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 1.48)
        check("双击 ⌥ 检测器（正常双击 + 冷却期防三击）", doubleTapOK && cooldownOK)

        var blockedDet = DoubleTapOptionDetector()
        _ = blockedDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 10.0)
        blockedDet.resetForBlocked(optionStillDown: false)
        let afterBlockedOK = !blockedDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 11.00)
            && !blockedDet.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 11.08)
            && !blockedDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.option], timestamp: 11.18)
            && blockedDet.handleFlagsChanged(keyCode: 58, modifierFlags: [], timestamp: 11.26)
        check("双击 ⌥ 检测器：resetForBlocked 解除阻塞后正常双击两下即触发", afterBlockedOK)

        // 3.5.0 唤起快捷键：泛化双击修饰键 / 解析格式化 / 设置回退 / 状态映射 / 录制映射
        var modifierDoubleOK = true
        for modifier in DoubleTapModifier.allCases {
            var det = DoubleTapModifierDetector(modifier: modifier)
            let down = modifier.flag
            let leftFired = !det.handleFlagsChanged(keyCode: modifier.leftKeyCode, modifierFlags: down, timestamp: 1.0)
                && !det.handleFlagsChanged(keyCode: modifier.leftKeyCode, modifierFlags: [], timestamp: 1.08)
                && !det.handleFlagsChanged(keyCode: modifier.leftKeyCode, modifierFlags: down, timestamp: 1.16)
                && det.handleFlagsChanged(keyCode: modifier.leftKeyCode, modifierFlags: [], timestamp: 1.24)
            let rightFired = !det.handleFlagsChanged(keyCode: modifier.rightKeyCode, modifierFlags: down, timestamp: 2.0)
                && !det.handleFlagsChanged(keyCode: modifier.rightKeyCode, modifierFlags: [], timestamp: 2.08)
                && !det.handleFlagsChanged(keyCode: modifier.rightKeyCode, modifierFlags: down, timestamp: 2.16)
                && det.handleFlagsChanged(keyCode: modifier.rightKeyCode, modifierFlags: [], timestamp: 2.24)
            if !leftFired || !rightFired { modifierDoubleOK = false }
        }
        check("双击修饰键泛化（⌥/⌘/⌃/⇧ 左右键都识别）", modifierDoubleOK)

        var commandDet = DoubleTapModifierDetector(modifier: .command)
        let nonTargetOK = !commandDet.handleFlagsChanged(keyCode: 55, modifierFlags: [.command], timestamp: 1.0)
            && !commandDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.command, .option], timestamp: 1.05)
            && !commandDet.handleFlagsChanged(keyCode: 58, modifierFlags: [.command], timestamp: 1.10)
            && !commandDet.handleFlagsChanged(keyCode: 55, modifierFlags: [], timestamp: 1.15)
            && !commandDet.handleFlagsChanged(keyCode: 55, modifierFlags: [.command], timestamp: 1.25)
            && !commandDet.handleFlagsChanged(keyCode: 55, modifierFlags: [], timestamp: 1.32)
        check("双击修饰键遇到非目标修饰键重置（不误触 ⌥⌘ 等组合键）", nonTargetOK)

        let canonicalJ = TriggerShortcut.parse("option+command+j")
        check("TriggerShortcut 组合键规范写法 ⌥⌘J（无多余空格且往返稳定）",
              canonicalJ?.storageValue == "⌥⌘J"
                && TriggerShortcut.parse(canonicalJ?.storageValue ?? "") == canonicalJ
                && HotKeySpec.format(HotKeySpec.parse("⌥⌘J")!) == "⌥⌘J")
        check("TriggerShortcut 拦截系统占用组合 ⌥⌘Space 并给出清晰原因",
              TriggerShortcut.parse("⌥⌘Space") == nil
                && TriggerShortcut.validationError(for: "⌥⌘Space")?.contains("系统占用") == true
                && TriggerShortcut.validationError(for: "⌥⌘J") == nil
                && TriggerShortcut.parse("control+command+tab")?.storageValue == "⌃⌘Tab"
                && TriggerShortcut.parse("control+command+return")?.storageValue == "⌃⌘Return"
                && TriggerShortcut.parse("control+command+esc")?.storageValue == "⌃⌘Esc")
        check("TriggerShortcut 双击修饰键与非法值回退默认",
              TriggerShortcut.parse("double-option") == .doubleModifier(.option)
                && TriggerShortcut.parse("double-command") == .doubleModifier(.command)
                && TriggerShortcut.parse("double-control") == .doubleModifier(.control)
                && TriggerShortcut.parse("double-shift") == .doubleModifier(.shift)
                && TriggerShortcut.parse("A") == nil
                && TriggerShortcut.parse("Space") == nil
                && TriggerShortcut.resolve("hyper+O") == .defaultShortcut)

        let regSpec = HotKeySpec.parse("⌥⌘J")!
        let conflictStatus = TriggerShortcutStatus.fromHotKeyRegistration(
            spec: regSpec,
            result: .conflict(OSStatus(eventHotKeyExistsErr))
        )
        check("快捷键注册结果映射 active / conflict / error 且带中文提示",
              TriggerShortcutStatus.fromHotKeyRegistration(spec: regSpec, result: .registered).state == .active
                && conflictStatus.state == .conflict
                && conflictStatus.message.contains("占用")
                && TriggerShortcutStatus.fromHotKeyRegistration(spec: regSpec, result: .failed(-50)).state == .error
                && TriggerShortcutStatus.forDoubleModifier(.option, accessibilityTrusted: false).state == .error)
        let optionPDual = TriggerShortcutStatus.forHotKeyWithDoubleOption(
            spec: HotKeySpec.parse("⌥P")!,
            result: .registered,
            accessibilityTrusted: true
        )
        let optionPDualNoAX = TriggerShortcutStatus.forHotKeyWithDoubleOption(
            spec: HotKeySpec.parse("⌥P")!,
            result: .registered,
            accessibilityTrusted: false
        )
        check("组合键 ⌥P 状态同时说明双击 ⌥ 备用触发与辅助功能依赖",
              optionPDual.state == .active
                && optionPDual.message.contains("⌥P")
                && optionPDual.message.contains("双击 ⌥")
                && optionPDualNoAX.state == .active
                && optionPDualNoAX.message.contains("未授权"))
        check("录制映射：⌥⌘J 与 F6 生成规范 HotKeySpec，裸字母与系统占用组合被拒绝",
              ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_ANSI_J), modifierFlags: [.option, .command])
                == HotKeySpec.parse("⌥⌘J")
                && ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_F6), modifierFlags: []) == HotKeySpec.parse("F6")
                && ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_ANSI_A), modifierFlags: []) == nil
                && ShortcutRecorderMapping.hotKeySpec(keyCode: UInt16(kVK_Space), modifierFlags: [.option, .command]) == nil)
        print("")

        // 2. 发送 argv 拼装
        print("[2] 发送 argv")
        let simple = Bridge.arguments(for: SendRequest(
            bot: "主", text: "hello", files: [], instruction: "", sourceApp: "Safari"
        ))
        check(
            "默认新建会话（含 --from app:a2orca 与 --new-chat）",
            simple == ["send", "--bot", "主", "--source-app", "Safari", "--text-file", "-", "--from", "app:a2orca", "--new-chat"],
            simple.joined(separator: " ")
        )

        let reuseEntry = Bridge.arguments(for: SendRequest(
            bot: "主", text: "hello", files: [], instruction: "", sourceApp: "Safari", newChat: false
        ))
        check(
            "复用固定入口会话（不含 --new-chat，保留 --from app:a2orca）",
            reuseEntry == ["send", "--bot", "主", "--source-app", "Safari", "--text-file", "-", "--from", "app:a2orca"],
            reuseEntry.joined(separator: " ")
        )

        let withShot = Bridge.arguments(for: SendRequest(
            bot: "投研｜周会", text: "第一行\n第二行", images: ["/tmp/app shot.png"], files: [], title: "财报 PDF", instruction: "看看这个", sourceApp: "Preview"
        ))
        check(
            "有窗口截图、标题与强调选字（含空格路径）",
            withShot == ["send", "--bot", "投研｜周会", "--source-app", "Preview", "--text-file", "-", "--from", "app:a2orca", "--new-chat", "--title", "财报 PDF", "--image", "/tmp/app shot.png", "--instruction", "看看这个"],
            withShot.joined(separator: " ")
        )

        let emptyText = Bridge.arguments(for: SendRequest(
            bot: "主", text: "", images: ["/tmp/x.png"], files: [], instruction: "  \n ", sourceApp: ""
        ))
        check(
            "只有截图、指令空白（传 --image，不传 --instruction 交给桥的默认指令）",
            emptyText == ["send", "--bot", "主", "--source-app", "", "--text-file", "-", "--from", "app:a2orca", "--new-chat", "--image", "/tmp/x.png"],
            emptyText.joined(separator: " ")
        )

        let twoFiles = Bridge.arguments(for: SendRequest(
            bot: "主", text: "", files: ["/a.png", "/b.png"], instruction: "两图", sourceApp: "Finder"
        ))
        check(
            "两个附件",
            twoFiles == ["send", "--bot", "主", "--source-app", "Finder", "--text-file", "-", "--from", "app:a2orca", "--new-chat", "--file", "/a.png", "--file", "/b.png", "--instruction", "两图"],
            twoFiles.joined(separator: " ")
        )
        let withContext = Bridge.arguments(for: SendRequest(
            bot: "主", text: "", images: ["/tmp/a.png"], files: [], instruction: "看图", sourceApp: "Safari", appshotContextPath: "/tmp/appshot-context.json"
        ))
        check(
            "AppShot 上下文经 --appshot-context 传 sidecar 路径（不把 AX 文本塞进 argv）",
            withContext == ["send", "--bot", "主", "--source-app", "Safari", "--text-file", "-", "--from", "app:a2orca", "--new-chat", "--image", "/tmp/a.png", "--appshot-context", "/tmp/appshot-context.json", "--instruction", "看图"],
            withContext.joined(separator: " ")
        )
        check(
            "retry / sweep / target 参数拼装（全部重发、单条重发、陈旧清扫与切换默认 bot）",
            Bridge.retryArguments(entryId: nil) == ["retry"]
                && Bridge.retryArguments(entryId: "entry-123") == ["retry", "entry-123"]
                && Bridge.sweepArguments() == ["sweep"]
                && Bridge.targetArguments(bot: "开发") == ["target", "开发"]
        )

        // GUI 启动（Finder / Launchpad / 登录项）只拿到 PATH=/usr/bin:/bin:/usr/sbin:/sbin，
        // 而发送桥的 shebang 是 `#!/usr/bin/env node`：不补 PATH 时每次发送都是 exit 127。
        // 同时验证全部非白名单 ORCA_*（含 16 个已知键及任意未来未知键）会被清除、仅保留 ORCA_CLI_COMMAND 与 ORCA_BIN。
        let home = BotCatalog.homeDirectory().path
        var pollutedBase: [String: String] = [
            "HOME": home,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "ORCA_CLI_COMMAND": "/usr/local/bin/orca",
            "ORCA_BIN": "/usr/local/bin/orca-bin",
            "ORCA_FUTURE_TEST_KEY": "future_val",
        ]
        for key in Bridge.knownStrippedOrcaEnvKeys {
            pollutedBase[key] = "fake_\(key)"
        }
        let guiEnv = Bridge.childEnvironment(base: pollutedBase)
        let leakedOrcaKeys = guiEnv.keys.filter { $0.hasPrefix("ORCA_") && !Bridge.preservedOrcaEnvKeys.contains($0) }
        let strippedOK = leakedOrcaKeys.isEmpty
            && guiEnv["ORCA_CLI_COMMAND"] == "/usr/local/bin/orca"
            && guiEnv["ORCA_BIN"] == "/usr/local/bin/orca-bin"
        check(
            "子进程环境按前缀剔除非白名单 ORCA_*（含 16 已知键与未知键）并保留 ORCA_CLI_COMMAND/ORCA_BIN",
            strippedOK,
            leakedOrcaKeys.isEmpty ? "" : "leaked=\(leakedOrcaKeys)"
        )
        let guiDirs = (guiEnv["PATH"] ?? "").split(separator: ":").map(String.init)
        let requiredDirs = ["/opt/homebrew/bin", "\(home)/.local/bin", "/usr/local/bin"]
        let pathOK = guiDirs.first == "/opt/homebrew/bin"
            && requiredDirs.allSatisfy { guiDirs.contains($0) }
            && ["/usr/bin", "/bin", "/usr/sbin", "/sbin"].allSatisfy { guiDirs.contains($0) }

        let node = spawnNodeVersion(env: guiEnv)
        let bridgePath = Bridge.executableURL()
        let bridgeOK = FileManager.default.isExecutableFile(atPath: bridgePath.path)
        check(
            "发送桥可执行 + GUI 极简 PATH 下能起来 node（exit 127 回归）",
            bridgeOK && pathOK && node.ok,
            "\(bridgePath.path) · PATH=\(guiEnv["PATH"] ?? "") · node=\(node.detail)"
        )
        print("")

        // 3. 截图坐标换算
        print("[3] 截图坐标（AppKit points → screencapture -R，含 Retina）")
        let mainFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let mainTop = ScreenGeometry.mainScreenTop(screens: [mainFrame])
        let selection = CGRect(x: 100, y: 200, width: 300, height: 100)
        let region = ScreenGeometry.regionArgument(selection: selection, screenFrame: mainFrame, mainTop: mainTop)
        check("主屏 2x：选 300×100 点 → \"100,600,300,100\"", region == "100,600,300,100", region ?? "nil")
        let pixels = ScreenGeometry.expectedPixelSize(selection: selection, scale: 2)
        check(
            "主屏 2x：落盘像素 600×200（-R 用点，Retina 由 screencapture 处理）",
            pixels == CGSize(width: 600, height: 200),
            "\(Int(pixels.width))×\(Int(pixels.height))"
        )

        let leftFrame = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let leftSelection = CGRect(x: -1820, y: 100, width: 200, height: 200)
        let leftRegion = ScreenGeometry.regionArgument(selection: leftSelection, screenFrame: leftFrame, mainTop: mainTop)
        check("左侧副屏（负坐标）：-R 允许负数", leftRegion == "-1820,600,200,200", leftRegion ?? "nil")

        let clipped = ScreenGeometry.regionArgument(
            selection: CGRect(x: 1400, y: 850, width: 300, height: 300),
            screenFrame: mainFrame,
            mainTop: mainTop
        )
        check("越界选区先夹到屏内", clipped == "1400,0,40,50", clipped ?? "nil")

        check(
            "太小的选区不出图",
            ScreenGeometry.regionArgument(
                selection: CGRect(x: 10, y: 10, width: 2, height: 2),
                screenFrame: mainFrame,
                mainTop: mainTop
            ) == nil,
            ""
        )
        let notchVisible = CGRect(x: 0, y: 0, width: 1728, height: 1079)
        let clampedOrigin = ScreenGeometry.panelOrigin(
            near: CGPoint(x: 1700, y: 1100),
            panelSize: CGSize(width: 480, height: 320),
            visibleFrame: notchVisible
        )
        check(
            "刘海屏右上角面板原点落在 visibleFrame 内",
            clampedOrigin.x >= notchVisible.minX + 8
                && clampedOrigin.x + 480 <= notchVisible.maxX - 8
                && clampedOrigin.y >= notchVisible.minY + 8
                && clampedOrigin.y + 320 <= notchVisible.maxY - 8,
            "\(clampedOrigin)"
        )
        let bottomExpandedOrigin = ScreenGeometry.panelRefitOrigin(
            currentFrame: CGRect(x: 100, y: 8, width: 460, height: 320),
            newSize: CGSize(width: 460, height: 390),
            visibleFrame: notchVisible
        )
        let topExpandedOrigin = ScreenGeometry.panelRefitOrigin(
            currentFrame: CGRect(x: 100, y: 400, width: 460, height: 320),
            newSize: CGSize(width: 460, height: 390),
            visibleFrame: notchVisible
        )
        let twoScreenFrames = [
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        ]
        check(
            "面板动态展开：底部贴边时保持底边向上长、顶部有空间时保持顶边、按面板所在屏取 visibleFrame",
            abs(bottomExpandedOrigin.y - 8) < 0.01
                && bottomExpandedOrigin.y + 390 <= notchVisible.maxY - 8
                && abs(topExpandedOrigin.y - 330) < 0.01
                && ScreenGeometry.screenIndexContaining(
                    rect: CGRect(x: -300, y: 100, width: 200, height: 200),
                    screenFrames: twoScreenFrames
                ) == 1
                && ScreenGeometry.screenIndexContaining(
                    rect: CGRect(x: 1500, y: 100, width: 200, height: 200),
                    screenFrames: twoScreenFrames
                ) == nil,
            "bottom=\(bottomExpandedOrigin) top=\(topExpandedOrigin)"
        )
        print("")

        // 3.5 双击 ⌥ 一键通吃判定、AX 三态与 Esc 判定纯逻辑
        print("[3.5] 双击 ⌥ 一键通吃、AX 三态与 Esc 判定")
        let untrustedNoScreen = TextTriggerPolicy.decideBeforeReading(
            source: .doubleTapOption, accessibilityTrusted: false, screenCaptureGranted: false
        )
        if case .notifyOnly = untrustedNoScreen {
            check("未授辅助功能+无录屏双击 ⌥：仅轻量通知、不开空面板", true)
        } else {
            check("未授辅助功能+无录屏双击 ⌥：仅轻量通知、不开空面板", false, "\(String(describing: untrustedNoScreen))")
        }
        let untrustedWithScreen = TextTriggerPolicy.decideBeforeReading(
            source: .doubleTapOption, accessibilityTrusted: false, screenCaptureGranted: true, autoAppShot: false
        )
        if case .startScreenshot = untrustedWithScreen {
            check("未授辅助功能+有录屏双击 ⌥（autoAppShot=false）：直接切入框选截图、不开空面板", true)
        } else {
            check("未授辅助功能+有录屏双击 ⌥（autoAppShot=false）：直接切入框选截图、不开空面板", false, "\(String(describing: untrustedWithScreen))")
        }
        let emptyWithScreen = TextTriggerPolicy.decideAfterReading(
            source: .doubleTapOption, text: "   \n\t ", screenCaptureGranted: true
        )
        check("双击 ⌥ 无选字且有录屏（autoAppShot=false）：自动切入框选截图", emptyWithScreen == .startScreenshot(notice: nil))
        let emptyNoScreen = TextTriggerPolicy.decideAfterReading(
            source: .doubleTapOption, text: "", screenCaptureGranted: false
        )
        if case .notifyOnly = emptyNoScreen {
            check("双击 ⌥ 无选字且无录屏：仅轻量通知、不开空面板", true)
        } else {
            check("双击 ⌥ 无选字且无录屏：仅轻量通知、不开空面板", false, "\(emptyNoScreen)")
        }
        let validSelection = TextTriggerPolicy.decideAfterReading(
            source: .doubleTapOption, text: "hello", screenCaptureGranted: true
        )
        check("双击 ⌥ 抓到有效文字：打开文字派活面板", validSelection == .openPanel(text: "hello", screenshot: nil, notice: nil))
        let demoShot = AppShotResult(url: URL(fileURLWithPath: "/tmp/demo.png"), kind: .window(title: "Demo"), windowTitle: "Demo")
        check(
            "2.3.0 AppShot 分流：有图+有字同开面板，有图+无字直接带图开面板",
            TextTriggerPolicy.decideAfterCapture(
                source: .doubleTapOption, text: "重点", appShot: demoShot, autoAppShot: true, screenCaptureGranted: true
            ) == .openPanel(text: "重点", screenshot: demoShot, notice: nil)
                && TextTriggerPolicy.decideAfterCapture(
                    source: .doubleTapOption, text: "", appShot: demoShot, autoAppShot: true, screenCaptureGranted: true
                ) == .openPanel(text: "", screenshot: demoShot, notice: nil)
        )
        let sampleWin = WindowTargetSelector.pickFrontmostWindow(
            forPID: 42,
            from: [
                WindowSnapshotInfo(windowID: 1, ownerPID: 42, layer: 25, alpha: 1, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), title: "Overlay", ownerName: "App"),
                WindowSnapshotInfo(windowID: 2, ownerPID: 42, layer: 0, alpha: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), title: "Main", ownerName: "App"),
            ]
        )
        check("WindowTargetSelector 跳过 layer!=0 选中最顶层普通窗口", sampleWin?.windowID == 2 && sampleWin?.title == "Main")
        let axTree = AXNode(role: "AXWindow", title: "财报", children: [
            AXNode(role: "AXHeading", title: "摘要"),
            AXNode(role: "AXStaticText", value: "营收 42%"),
        ])
        let axFormatted = AXWindowTextFormatter.format(root: axTree)
        check(
            "AX 文本树输出可读扁平文本：空容器不出行、不拼 AXRole 字段、title/desc 不重复",
            axFormatted.text == "摘要\n营收 42%",
            axFormatted.text
        )
        let manyNodes = AXNode(role: "AXWindow", title: "T", children: (0..<605).map { _ in AXNode(role: "AXStaticText", value: "行") })
        let axNodeCut = AXWindowTextFormatter.format(root: manyNodes)
        check(
            "AX 文本节点上限 600（容器不占预算）与截断标记",
            axNodeCut.renderedNodeCount == 600 && axNodeCut.text.contains("窗口文字超过 600 个文本节点，已截断"),
            "nodes=\(axNodeCut.renderedNodeCount)"
        )
        var deepTree = AXNode(role: "AXStaticText", value: "深层正文")
        for _ in 0..<35 { deepTree = AXNode(role: "AXGroup", children: [deepTree]) }
        let deepFormatted = AXWindowTextFormatter.format(root: deepTree)
        check(
            "AX 不设固定深度截断：35 层包装后的正文仍输出",
            deepFormatted.text == "深层正文" && deepFormatted.contentNodeCount == 1,
            deepFormatted.text
        )
        let longParagraph = String(repeating: "段", count: 260)
        let paragraphFormatted = AXWindowTextFormatter.format(root: AXNode(role: "AXStaticText", value: longParagraph))
        check(
            "AX 段落不再按 200 字截断",
            paragraphFormatted.text == longParagraph && paragraphFormatted.text.count == 260,
            "chars=\(paragraphFormatted.text.count)"
        )
        let longAX = AXNode(role: "AXWindow", title: "T", children: (0..<80).map { _ in AXNode(role: "AXStaticText", value: "中文字符😀") })
        let axCharCut = AXWindowTextFormatter.format(root: longAX, maxChars: 120)
        check(
            "3.1.0 AX 文本树：字符上限截断安全且带省略标记",
            axCharCut.text.count <= 120
                && axCharCut.text.contains("窗口文字过长已截断：原")
                && !axCharCut.text.contains("\u{FFFD}"),
            "chars=\(axCharCut.text.count)"
        )
        var stubBackend = SelfCheckAXBackend(
            result: .success(
                windows: [AXWindowSnapshot(title: "Demo", bounds: CGRect(x: 0, y: 0, width: 800, height: 600), root: axTree)],
                focused: nil
            )
        )
        let collected = AXWindowTextCollector.collect(
            target: AXCaptureTarget(pid: 42, windowTitle: "Demo", windowBounds: CGRect(x: 0, y: 0, width: 800, height: 600), appName: "Demo", bundleId: "com.demo"),
            backend: stubBackend
        )
        stubBackend.trusted = false
        let noGrant = AXWindowTextCollector.collect(
            target: AXCaptureTarget(pid: 42, windowTitle: "Demo", windowBounds: .zero, appName: "Demo", bundleId: "com.demo"),
            backend: stubBackend
        )
        let noWindow = AXWindowTextCollector.collect(target: nil, backend: stubBackend)
        check(
            "3.1.0 AX 采集状态：ok / ax_not_granted / ax_no_window",
            collected.status == .ok
                && collected.text.contains("摘要")
                && noGrant.status == .notGranted
                && noWindow.status == .noWindow
        )
        let timeoutBackend = SelfCheckAXBackend(result: .timeout)
        let timeoutAX = AXWindowTextCollector.collect(
            target: AXCaptureTarget(pid: 42, windowTitle: "Demo", windowBounds: .zero, appName: "Demo", bundleId: "com.demo"),
            backend: timeoutBackend
        )
        let unavailableBackend = SelfCheckAXBackend(result: .unavailable)
        let unavailableAX = AXWindowTextCollector.collect(
            target: AXCaptureTarget(pid: 42, windowTitle: "Demo", windowBounds: .zero, appName: "Demo", bundleId: "com.demo"),
            backend: unavailableBackend
        )
        check(
            "3.1.0 AX 采集降级状态：ax_timeout / ax_unavailable",
            timeoutAX.status == .timeout && unavailableAX.status == .unavailable
        )
        let containerOnlyTree = AXNode(role: "AXWindow", title: "空壳", children: [
            AXNode(role: "AXGroup", children: [AXNode(role: "AXList", children: [AXNode(role: "AXRow")])]),
        ])
        let containerOnlyBackend = SelfCheckAXBackend(
            result: .success(
                windows: [AXWindowSnapshot(title: "Demo", bounds: CGRect(x: 0, y: 0, width: 800, height: 600), root: containerOnlyTree)],
                focused: nil
            )
        )
        let containerOnlyAX = AXWindowTextCollector.collect(
            target: AXCaptureTarget(pid: 42, windowTitle: "Demo", windowBounds: CGRect(x: 0, y: 0, width: 800, height: 600), appName: "Demo", bundleId: "com.demo"),
            backend: containerOnlyBackend
        )
        check(
            "3.1.0 AX 仅容器无文字判 ax_empty（contentNodeCount == 0）且文本清空",
            AXWindowTextFormatter.format(root: containerOnlyTree).contentNodeCount == 0
                && containerOnlyAX.status == .empty
                && containerOnlyAX.text.isEmpty
        )
        var attemptedAttributes: [String] = []
        let enablerResults = AXAccessibilityEnabler.enable(element: 0) { _, attribute in
            attemptedAttributes.append(attribute)
            return attribute == "AXManualAccessibility"
        }
        check(
            "3.1.0 Chromium/Electron AX 访问会尝试设置 AXManualAccessibility 与 AXEnhancedUserInterface（失败忽略）",
            AXAccessibilityEnabler.attributeNames == ["AXManualAccessibility", "AXEnhancedUserInterface"]
                && attemptedAttributes == AXAccessibilityEnabler.attributeNames
                && enablerResults["AXManualAccessibility"] == true
                && enablerResults["AXEnhancedUserInterface"] == false
        )
        let secureFormatted = AXWindowTextFormatter.format(root: AXNode(role: "AXWindow", children: [
            AXNode(role: "AXTextField", value: "visible-user"),
            AXNode(role: "AXSecureTextField", value: "hunter2"),
            AXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "real-secret"),
        ]))
        check(
            "AXSecureTextField 值脱敏（含真实密码框 AXTextField + AXSecureTextField subrole，不读取/不输出）",
            !secureFormatted.text.contains("hunter2")
                && !secureFormatted.text.contains("real-secret")
                && secureFormatted.text.contains("visible-user")
                && AXSecureFieldPolicy.shouldSkipValueRead(role: "AXSecureTextField")
                && AXSecureFieldPolicy.shouldSkipValueRead(role: "AXTextField", subrole: "AXSecureTextField")
                && !AXSecureFieldPolicy.shouldSkipValueRead(role: "AXTextField", subrole: "")
                && AXSecureFieldPolicy.sanitizedValue(role: "AXTextField", subrole: "AXSecureTextField", value: "secret") == ""
        )
        let mergedText = WindowTextMerger.merge(
            axText: "营收 42%\n详情（https://a.test）",
            ocrText: "营收 42%\n截图新增 99%"
        )
        let ocrOnlyMerge = WindowTextMerger.merge(axText: "", ocrText: "OCR 正文")
        check(
            "AX + OCR 合并去重：重复行不重复输出、补充行带 [OCR 补充]、来源标注正确",
            mergedText.source == "ax+ocr"
                && mergedText.addedLineCount == 1
                && mergedText.text.contains("[OCR 补充]")
                && mergedText.text.contains("截图新增 99%")
                && mergedText.text.components(separatedBy: "营收 42%").count - 1 == 1
                && ocrOnlyMerge.source == "ocr"
                && ocrOnlyMerge.text == "OCR 正文",
            "source=\(mergedText.source) added=\(mergedText.addedLineCount)"
        )
        check(
            "视觉模型开关默认关闭，环境变量 1/0 可显式覆盖",
            Settings.visionEnabled(envValue: nil, stored: false) == false
                && Settings.visionEnabled(envValue: "1", stored: false) == true
                && Settings.visionEnabled(envValue: "0", stored: true) == false
        )
        let contextShot = AppShotCapturer.makeWindowResult(
            url: URL(fileURLWithPath: "/tmp/demo.png"),
            target: WindowCaptureTarget(windowID: 1, title: "Demo", ownerName: "Safari", bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
            identity: AppShotAppIdentity(appName: "Safari", bundleId: "com.apple.Safari"),
            ax: collected
        )
        let fallbackShot = AppShotCapturer.makeFallbackResult(
            url: URL(fileURLWithPath: "/tmp/demo.png"),
            identity: AppShotAppIdentity(appName: "Safari", bundleId: "com.apple.Safari")
        )
        check(
            "3.1.0 AppShotResult 带 App/bundleId/AX 上下文，screenFallback 标 ax_no_window",
            contextShot.appshotContext.appName == "Safari"
                && contextShot.appshotContext.bundleId == "com.apple.Safari"
                && contextShot.appshotContext.windowTitle == "Demo"
                && contextShot.appshotContext.axStatus == .ok
                && contextShot.appshotContext.axText.contains("摘要")
                && fallbackShot.appName == "Safari"
                && fallbackShot.bundleId == "com.apple.Safari"
                && fallbackShot.windowTitle == ""
                && fallbackShot.axStatus == .noWindow
                && fallbackShot.axText == ""
        )
        let sidecarDir = FileManager.default.temporaryDirectory.appendingPathComponent("a2orca-sc-sidecar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sidecarDir) }
        let sidecarURL = contextShot.appshotContext.writeTemporarySidecar(directory: sidecarDir)
        let decodedSidecar = sidecarURL.flatMap { try? Data(contentsOf: $0) }.flatMap { AppShotContext.decode(from: $0) }
        let sidecarPerms = sidecarURL
            .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }?[.posixPermissions] as? NSNumber
        check(
            "3.1.0 AppShotContext sidecar 写入/回读且含 appName/bundleId/windowTitle/axStatus/axText、权限 0600",
            sidecarURL != nil
                && decodedSidecar == contextShot.appshotContext
                && (sidecarPerms?.intValue ?? 0) & 0o777 == 0o600,
            sidecarURL?.lastPathComponent ?? "nil"
        )
        var skippedCopy = true
        let emptyAX = SelectionReader.readSelection(probeAX: { .confirmedEmpty }, copyFallback: { skippedCopy = false; return "bad" })
        check("AX 明确空选区（range.length==0）跳过 ⌘C 回退", emptyAX == nil && skippedCopy)
        var unavailableCopy = true
        let unavailableSelection = SelectionReader.readSelection(probeAX: { .unavailable }, copyFallback: { unavailableCopy = false; return "bad" })
        check("AX 无真实选区/不安全上下文绝不回退 ⌘C（防锁定 PDF/图片查看器复制）", unavailableSelection == nil && unavailableCopy)
        let lockedObs = AXSelectionObservation(
            role: "AXGroup", selectedTextStatus: .noValue, selectedText: nil,
            selectedRangeStatus: .attributeUnsupported, selectedRangeLength: nil
        )
        var secureCopy = true
        let secureAX = SelectionReader.readSelection(
            probeAX: { .copyFallbackAllowed },
            secureInputActive: true,
            copyFallback: { secureCopy = false; return "bad" }
        )
        check(
            "AX 选区链条：锁定 PDF 无选区 → .unavailable；密码框/安全输入绝不复制；仅 AX 确认真实选区才允许复制回退",
            SelectionReader.classifyAXSelectionChain([lockedObs]) == .unavailable
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXSecureTextField", selectedTextStatus: .success, selectedText: "x", selectedRangeStatus: .success, selectedRangeLength: 1)]) == .unavailable
                && secureAX == nil && secureCopy
        )
        check(
            "AX confirmedEmpty 仅限原生单一文本控件双确认空，容器角色 AXWebArea 退回 .unavailable",
            SelectionReader.classifyEmptyAXSelection(
                role: "AXTextField", selectedTextStatus: .success, selectedText: "", selectedRangeStatus: .success, selectedRangeLength: 0
            ) == .confirmedEmpty
                && SelectionReader.classifyEmptyAXSelection(
                    role: "AXWebArea", selectedTextStatus: .success, selectedText: "", selectedRangeStatus: .success, selectedRangeLength: 0
                ) == .unavailable
        )

        // 独立复审补充：真实 AppKit 密码框/弹窗是 role + subrole 组合；支持 marker range / selected ranges 与精确回退策略。
        let realisticSecureObs = AXSelectionObservation(
            role: "AXTextField",
            subrole: "AXSecureTextField",
            selectedTextStatus: .success,
            selectedText: "hunter2",
            selectedRangeStatus: .success,
            selectedRangeLength: 7,
            rangedTextStatus: .success,
            rangedText: "hunter2",
            markerRangeStatus: .success,
            markerTextStatus: .success,
            markerText: "hunter2",
            selectedRangesStatus: .success,
            selectedRangesLengths: [7],
            selectedRangesTextStatus: .success,
            selectedRangesText: "hunter2"
        )
        check(
            "AXSubrole：真实密码框（AXTextField + AXSecureTextField）即使带全部选区文字也判 .unavailable",
            SelectionReader.classifyAXSelectionChain([realisticSecureObs]) == .unavailable
                && SelectionReader.classifyElementSelection(realisticSecureObs) == .unavailable
                && SelectionReader.classifyEmptyAXSelection(
                    role: "AXTextField", subrole: "AXSecureTextField",
                    selectedTextStatus: .success, selectedText: "",
                    selectedRangeStatus: .success, selectedRangeLength: 0
                ) == .unavailable
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXSecureTextField", selectedTextStatus: .success, selectedText: "x", selectedRangeStatus: .success, selectedRangeLength: 1)]) == .unavailable
        )
        let rangeOnlyForChain = AXSelectionObservation(
            role: "AXWebArea",
            selectedRangeStatus: .success,
            selectedRangeLength: 5
        )
        let modalWindowDialog = AXSelectionObservation(role: "AXWindow", subrole: "AXDialog")
        let modalWindowSystem = AXSelectionObservation(role: "AXWindow", subrole: "AXSystemDialog")
        let modalWithText = AXSelectionObservation(
            role: "AXTextArea",
            selectedTextStatus: .success,
            selectedText: "弹窗里的文字"
        )
        check(
            "AXSubrole：真实弹窗（AXWindow + AXDialog/AXSystemDialog）禁止复制回退，且不因先读到 text 提前放行",
            SelectionReader.classifyAXSelectionChain([rangeOnlyForChain, modalWindowDialog], appBundleIdentifier: "com.google.Chrome") == .unavailable
                && SelectionReader.classifyAXSelectionChain([rangeOnlyForChain, modalWindowSystem], appBundleIdentifier: "com.google.Chrome") == .unavailable
                && SelectionReader.classifyAXSelectionChain([modalWithText, modalWindowDialog], appBundleIdentifier: "com.apple.TextEdit") == .unavailable
        )
        let safariMarkerObs = AXSelectionObservation(
            role: "AXWebArea",
            markerRangeStatus: .success,
            markerTextStatus: .success,
            markerText: "Safari 选中"
        )
        let safariEmptyMarkerObs = AXSelectionObservation(
            role: "AXWebArea",
            markerRangeStatus: .success,
            markerTextStatus: .success,
            markerText: ""
        )
        let selectedRangesObs = AXSelectionObservation(
            role: "AXWebArea",
            selectedRangesStatus: .success,
            selectedRangesLengths: [4],
            selectedRangesTextStatus: .success,
            selectedRangesText: "多选文本"
        )
        let emptyRangesObs = AXSelectionObservation(
            role: "AXWebArea",
            selectedRangesStatus: .success,
            selectedRangesLengths: []
        )
        check(
            "AX 选区支持：Safari MarkerRange / SelectedTextRanges 读文本；容器角色空 marker/ranges 不判 confirmedEmpty（仍允许回退）",
            SelectionReader.classifyAXSelectionChain([safariMarkerObs], appBundleIdentifier: "com.apple.Safari") == .text("Safari 选中")
                && SelectionReader.classifyAXSelectionChain([safariEmptyMarkerObs], appBundleIdentifier: "com.apple.Safari") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([selectedRangesObs], appBundleIdentifier: "com.google.Chrome") == .text("多选文本")
                && SelectionReader.classifyAXSelectionChain([emptyRangesObs], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
        )
        let previewTextObs = AXSelectionObservation(
            role: "AXGroup",
            selectedTextStatus: .success,
            selectedText: "解锁 PDF 选区"
        )
        let lockedContainerObs = AXSelectionObservation(
            role: "AXGroup",
            selectedTextStatus: .noValue,
            selectedRangeStatus: .attributeUnsupported
        )
        let imageViewerObs = AXSelectionObservation(role: "AXImage")
        let containerOnlyObs = AXSelectionObservation(role: "AXGroup")
        check(
            "精确回退策略：Chrome/Electron WebArea 与终端允许 ⌘C；Preview 全程禁回退只用只读 AX；图片查看器/未知容器禁回退",
            SelectionReader.classifyAXSelectionChain([rangeOnlyForChain], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([rangeOnlyForChain], appBundleIdentifier: "com.apple.Safari") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXTextArea")], appBundleIdentifier: "com.apple.Terminal") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXGroup")], appBundleIdentifier: "com.googlecode.iterm2") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([previewTextObs], appBundleIdentifier: "com.apple.Preview") == .text("解锁 PDF 选区")
                && SelectionReader.classifyAXSelectionChain([lockedContainerObs, AXSelectionObservation(role: "AXWindow")], appBundleIdentifier: "com.apple.Preview") == .unavailable
                && SelectionReader.classifyAXSelectionChain([rangeOnlyForChain], appBundleIdentifier: "com.apple.Preview") == .unavailable
                && SelectionReader.classifyAXSelectionChain([imageViewerObs], appBundleIdentifier: "com.tencent.xinWeChat") == .unavailable
                && SelectionReader.classifyAXSelectionChain([containerOnlyObs], appBundleIdentifier: "com.example.unknown") == .unavailable
        )

        // 仪器化探针：真实密码框 subrole 出现后绝不读取 SelectedText / SelectedTextRange / StringForRange。
        let secureNode = SelfCheckSelectionNode(role: "AXTextField", subrole: "AXSecureTextField")
        secureNode.parent = SelfCheckSelectionNode(role: "AXWindow")
        let secureResult = SelectionReader.probeSelectionChain(from: secureNode)
        let secureRequested = Set(secureNode.requested)
        check(
            "AX 遍历安全门：密码框 subrole 只读 role+subrole，不读取选区属性也不上探父节点",
            secureResult == .unavailable
                && secureNode.requested == [kAXRoleAttribute as String, kAXSubroleAttribute as String]
                && !secureRequested.contains(kAXSelectedTextAttribute as String)
                && !secureRequested.contains(kAXSelectedTextRangeAttribute as String)
                && !secureRequested.contains(kAXStringForRangeParameterizedAttribute as String)
                && !secureRequested.contains(kAXSelectedTextMarkerRangeAttribute as String)
                && !secureRequested.contains(kAXSelectedTextRangesAttribute as String)
                && secureNode.parentRequests == 0
        )

        // 深层祖先里的模态弹窗（>6 层）也要被捕获，且模态节点不读取选区属性。
        let deepModalWindow = SelfCheckSelectionNode(role: "AXWindow", subrole: "AXDialog")
        var deepParent = deepModalWindow
        var deepNodes: [SelfCheckSelectionNode] = [deepModalWindow]
        for _ in 0..<10 {
            let group = SelfCheckSelectionNode(role: "AXGroup")
            group.parent = deepParent
            deepParent = group
            deepNodes.append(group)
        }
        let deepFocus = SelfCheckSelectionNode(role: "AXGroup")
        deepFocus.parent = deepParent
        deepNodes.append(deepFocus)
        let deepModalResult = SelectionReader.probeSelectionChain(from: deepFocus, appBundleIdentifier: "com.google.Chrome")
        let deepParentRequests = deepNodes.reduce(0) { $0 + $1.parentRequests }
        check(
            "AX 遍历祖先深度 >6 仍能发现 AXWindow+AXDialog 模态并禁用回退",
            deepModalResult == .unavailable
                && deepParentRequests > 6
                && deepModalWindow.requested == [kAXRoleAttribute as String, kAXSubroleAttribute as String]
        )

        // AXParent 自循环不能无限遍历。
        let cycleNode = SelfCheckSelectionNode(role: "AXGroup")
        cycleNode.parent = cycleNode
        let cycleResult = SelectionReader.probeSelectionChain(from: cycleNode)
        let cycleRoleReads = cycleNode.requested.filter { $0 == kAXRoleAttribute as String }.count
        check(
            "AX 遍历循环守卫：AXParent 自循环只访问一次且安全返回",
            cycleResult == .unavailable && cycleRoleReads == 1
        )

        // AX 错误早退：cannotComplete 立刻中止，不继续读 subrole/选区属性。
        let abortNode = SelfCheckSelectionNode(role: "AXGroup")
        abortNode.attributes[kAXRoleAttribute as String] = SelfCheckAXResponse(status: .cannotComplete, value: nil)
        let abortResult = SelectionReader.probeSelectionChain(from: abortNode)
        check(
            "AX 遍历遇到 .cannotComplete 立即早退，不再读取后续属性",
            abortResult == .unavailable && abortNode.requested == [kAXRoleAttribute as String]
        )

        // 总时间预算：时钟快速推进时在 deadline 处停止，不会遍历完整链条。
        var fakeClock = Date(timeIntervalSince1970: 1000)
        var budgetChainNodes: [SelfCheckSelectionNode] = []
        for index in 0..<20 {
            let node = SelfCheckSelectionNode(role: "AXGroup")
            node.onAccess = { _ in fakeClock = fakeClock.addingTimeInterval(0.2) }
            budgetChainNodes.append(node)
            if index > 0 { budgetChainNodes[index - 1].parent = node }
        }
        let budgetResult = SelectionReader.probeSelectionChain(
            from: budgetChainNodes[0],
            deadline: Date(timeIntervalSince1970: 1000.5),
            now: { fakeClock }
        )
        let visitedBeforeBudget = budgetChainNodes.filter { !$0.requested.isEmpty }.count
        check(
            "AX 遍历总时间预算生效：慢 App 下按 deadline 提前终止，不无限挂起",
            budgetResult == .unavailable && visitedBeforeBudget < budgetChainNodes.count
        )

        // Eggbot 最终复审：容器空标记/malformed 数组不误判空、parent 状态 fail-closed、找到文本后祖先零选区 IPC、
        // 无焦点元素（Chromium/GPU 终端/WeChat 聊天窗）安全回退、模态/安全输入仍拦截、enabler 每 Set 重算超时。
        let containerEmptyMarker = AXSelectionObservation(
            role: "AXGroup", markerRangeStatus: .success, markerTextStatus: .success, markerText: ""
        )
        let containerEmptyRanges = AXSelectionObservation(
            role: "AXGroup", selectedRangesStatus: .success, selectedRangesLengths: []
        )
        check(
            "容器角色空 marker/ranges 不判 confirmedEmpty：Canvas/iframe/Feishu/Notion/Safari 白名单 Web 仍允许回退",
            SelectionReader.classifyAXSelectionChain([containerEmptyMarker], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([containerEmptyRanges], appBundleIdentifier: "notion.id") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([containerEmptyMarker], appBundleIdentifier: "com.bytedance.feishu") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXWebArea", markerRangeStatus: .success, markerTextStatus: .success, markerText: "")], appBundleIdentifier: "com.apple.Safari") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXWebArea", selectedRangesStatus: .success, selectedRangesLengths: [])], appBundleIdentifier: "com.google.Chrome") == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXTextArea", markerRangeStatus: .success, markerTextStatus: .success, markerText: "")]) == .confirmedEmpty
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXTextArea", selectedRangesStatus: .success, selectedRangesLengths: [])]) == .confirmedEmpty
        )
        let rangesPositiveTextEmpty = AXSelectionObservation(
            role: "AXTextArea", selectedRangesStatus: .success, selectedRangesLengths: [5],
            selectedRangesTextStatus: .success, selectedRangesText: ""
        )
        let markerEmptyPositiveRange = AXSelectionObservation(
            role: "AXTextArea", selectedRangeStatus: .success, selectedRangeLength: 5,
            markerRangeStatus: .success, markerTextStatus: .success, markerText: ""
        )
        check(
            "空选区反例：lengths=[5]+text=\"\" 与 markerText=\"\"+正 rangeLength 不判 confirmedEmpty",
            SelectionReader.classifyAXSelectionChain([rangesPositiveTextEmpty]) == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([markerEmptyPositiveRange]) == .copyFallbackAllowed
        )
        let malformedNode = SelfCheckSelectionNode(role: "AXTextArea")
        let malformedArray = NSMutableArray()
        malformedArray.add("not-a-range")
        malformedArray.add(NSNumber(value: 9))
        malformedNode.attributes[kAXSelectedTextRangesAttribute as String] = SelfCheckAXResponse(status: .success, value: malformedArray)
        let malformedProbe = SelectionReader.probeSelectionChain(from: malformedNode, appBundleIdentifier: "com.apple.TextEdit")
        var zeroRanges: [CFTypeRef] = []
        for _ in 0..<17 {
            var range = CFRange(location: 0, length: 0)
            zeroRanges.append(AXValueCreate(.cfRange, &range) as CFTypeRef)
        }
        let tooManyRangesNode = SelfCheckSelectionNode(role: "AXTextArea")
        tooManyRangesNode.attributes[kAXSelectedTextRangesAttribute as String] = SelfCheckAXResponse(status: .success, value: (zeroRanges as CFArray))
        check(
            "malformed / >16 条 SelectedTextRanges 不写 lengths，不误判 confirmedEmpty",
            malformedProbe == .copyFallbackAllowed
                && SelectionReader.probeSelectionChain(from: tooManyRangesNode, appBundleIdentifier: "com.apple.TextEdit") == .copyFallbackAllowed
        )
        var parentAbortOk = true
        for status in [AXError.cannotComplete, .invalidUIElement, .apiDisabled] {
            let node = SelfCheckSelectionNode(role: "AXGroup")
            node.attributes[kAXSelectedTextAttribute as String] = SelfCheckAXResponse(status: .success, value: "文字" as CFTypeRef)
            node.parentStatus = status
            if SelectionReader.probeSelectionChain(from: node, appBundleIdentifier: "com.google.Chrome") != .unavailable {
                parentAbortOk = false
            }
        }
        check("AXParent 返回 .cannotComplete/.invalidUIElement/.apiDisabled → .unavailable（fail-closed）", parentAbortOk)
        let modalFocus = SelfCheckSelectionNode(role: "AXGroup")
        modalFocus.attributes[kAXSelectedTextAttribute as String] = SelfCheckAXResponse(status: .success, value: "弹窗文字" as CFTypeRef)
        modalFocus.window = SelfCheckSelectionNode(role: "AXWindow", subrole: "AXDialog")
        let sheetFocus = SelfCheckSelectionNode(role: "AXGroup")
        sheetFocus.window = SelfCheckSelectionNode(role: "AXSheet")
        let windowAbortFocus = SelfCheckSelectionNode(role: "AXGroup")
        windowAbortFocus.windowStatus = .cannotComplete
        check(
            "焦点元素 kAXWindowAttribute 直接检查：AXDialog/AXSheet/窗口查询中止 → .unavailable",
            SelectionReader.probeSelectionChain(from: modalFocus, appBundleIdentifier: "com.apple.TextEdit") == .unavailable
                && SelectionReader.probeSelectionChain(from: sheetFocus, appBundleIdentifier: "com.apple.TextEdit") == .unavailable
                && SelectionReader.probeSelectionChain(from: windowAbortFocus, appBundleIdentifier: "com.apple.TextEdit") == .unavailable
        )
        let textRootWindow = SelfCheckSelectionNode(role: "AXWindow")
        var textDeepest = textRootWindow
        var textAncestors: [SelfCheckSelectionNode] = []
        for _ in 0..<5 {
            let group = SelfCheckSelectionNode(role: "AXGroup")
            group.parent = textDeepest
            textDeepest = group
            textAncestors.append(group)
        }
        let textFocus = SelfCheckSelectionNode(role: "AXTextArea")
        textFocus.parent = textDeepest
        textFocus.attributes[kAXSelectedTextAttribute as String] = SelfCheckAXResponse(status: .success, value: "有效选区" as CFTypeRef)
        let foundTextProbe = SelectionReader.probeSelectionChain(from: textFocus, appBundleIdentifier: "com.google.Chrome")
        let selectionAttrs: Set<String> = [
            kAXSelectedTextAttribute as String, kAXSelectedTextRangeAttribute as String,
            kAXStringForRangeParameterizedAttribute as String, kAXSelectedTextMarkerRangeAttribute as String,
            kAXStringForTextMarkerRangeParameterizedAttribute as String, kAXSelectedTextRangesAttribute as String,
        ]
        let ancestorQueries = ([textRootWindow] + textAncestors).flatMap { $0.requested }
        check(
            "找到文本后当前节点跳过剩余选区属性，祖先只读 role+subrole（零选区 IPC）",
            foundTextProbe == .text("有效选区")
                && textFocus.requested.filter { selectionAttrs.contains($0) } == [kAXSelectedTextAttribute as String]
                && ancestorQueries.filter { selectionAttrs.contains($0) }.isEmpty
                && ancestorQueries.allSatisfy { $0 == kAXRoleAttribute as String || $0 == kAXSubroleAttribute as String }
        )
        var enablerTimeouts: [Float?] = [0.45, 0.12]
        var enablerAssigned: [Float] = []
        var enablerSet: [String] = []
        let enablerRecomputed = AXAccessibilityEnabler.enable(
            element: 0,
            remainingTimeout: { enablerTimeouts.isEmpty ? nil : enablerTimeouts.removeFirst() },
            setTimeout: { _, timeout in enablerAssigned.append(timeout) },
            setValue: { _, attribute in enablerSet.append(attribute); return true }
        )
        var expiredTimeouts: [Float?] = [0.2, nil]
        var expiredSet: [String] = []
        let enablerExpired = AXAccessibilityEnabler.enable(
            element: 0,
            remainingTimeout: { expiredTimeouts.isEmpty ? nil : expiredTimeouts.removeFirst() },
            setTimeout: { _, _ in },
            setValue: { _, attribute in expiredSet.append(attribute); return true }
        )
        check(
            "AXAccessibilityEnabler 每次 Set 前重算剩余超时，耗尽后不再发 Set",
            enablerAssigned == [0.45, 0.12]
                && enablerSet == AXAccessibilityEnabler.attributeNames
                && enablerRecomputed.values.allSatisfy { $0 }
                && expiredSet == ["AXManualAccessibility"]
                && enablerExpired["AXEnhancedUserInterface"] == false
        )
        let wechatChatWindow = AXWindowCharacteristics(role: "AXWindow", title: "微信")
        let wechatImageViewerWindow = AXWindowCharacteristics(role: "AXWindow", title: "图片查看")
        let wechatBubbleObs = AXSelectionObservation(role: "AXGroup", selectedTextStatus: .noValue, selectedRangeStatus: .attributeUnsupported)
        check(
            "WeChat：聊天窗气泡（非 AXTextArea）允许回退；图片查看器 / AXImage / 无窗口特征禁止回退；不整包加白名单",
            SelectionReader.classifyAXSelectionChain([wechatBubbleObs], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatChatWindow) == .copyFallbackAllowed
                && SelectionReader.classifyAXSelectionChain([wechatBubbleObs], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatImageViewerWindow) == .unavailable
                && SelectionReader.classifyAXSelectionChain([AXSelectionObservation(role: "AXImage")], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: wechatChatWindow) == .unavailable
                && SelectionReader.classifyAXSelectionChain([wechatBubbleObs], appBundleIdentifier: "com.tencent.xinWeChat", windowContext: nil) == .unavailable
                && !SelectionReader.isCopyFallbackSafeBundle("com.tencent.xinWeChat")
        )
        let safeWindowNode = SelfCheckSelectionNode(role: "AXWindow")
        let safeWindowInspection = SelectionReader.inspectFocusedWindow(fetchWindow: { _ in (.success, safeWindowNode) })
        let modalWindowInspection = SelectionReader.inspectFocusedWindow(
            fetchWindow: { _ in (.success, SelfCheckSelectionNode(role: "AXWindow", subrole: "AXDialog")) }
        )
        let abortedWindowInspection = SelectionReader.inspectFocusedWindow(fetchWindow: { _ in (.cannotComplete, nil) })
        let wechatTitleNode = SelfCheckSelectionNode(role: "AXWindow")
        wechatTitleNode.attributes[kAXTitleAttribute as String] = SelfCheckAXResponse(status: .success, value: "微信" as CFTypeRef)
        let wechatImageTitleNode = SelfCheckSelectionNode(role: "AXWindow")
        wechatImageTitleNode.attributes[kAXTitleAttribute as String] = SelfCheckAXResponse(status: .success, value: "图片查看" as CFTypeRef)
        check(
            "无焦点元素回退：首次触发 Chromium/GPU 终端（benign 状态）经窗口安全门放行；模态/安全输入/中止/Preview 仍拒绝",
            SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: false) == .copyFallbackAllowed
                && ["org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm"].allSatisfy {
                    SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .attributeUnsupported, bundleIdentifier: $0, windowInspection: safeWindowInspection, secureInputActive: false) == .copyFallbackAllowed
                }
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: modalWindowInspection, secureInputActive: false) == .unavailable
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: abortedWindowInspection, secureInputActive: false) == .unavailable
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: true) == .unavailable
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .cannotComplete, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .apiDisabled, bundleIdentifier: "com.google.Chrome", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.apple.Preview", windowInspection: safeWindowInspection, secureInputActive: false) == .unavailable
        )
        let wechatChatInspection = SelectionReader.inspectFocusedWindow(fetchWindow: { _ in (.success, wechatTitleNode) }, includeTitle: true)
        let wechatImageInspection = SelectionReader.inspectFocusedWindow(fetchWindow: { _ in (.success, wechatImageTitleNode) }, includeTitle: true)
        check(
            "无焦点元素 WeChat 配对：聊天窗标题=微信允许回退，图片查看器标题=图片查看禁止回退",
            SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.tencent.xinWeChat", windowInspection: wechatChatInspection, secureInputActive: false) == .copyFallbackAllowed
                && SelectionReader.resolveNoFocusedElementFallback(focusedElementStatus: .noValue, bundleIdentifier: "com.tencent.xinWeChat", windowInspection: wechatImageInspection, secureInputActive: false) == .unavailable
        )

        // Chromium/Electron 访问开关按 bundle id 限制且每个 PID 只尝试一次。
        check(
            "Chromium/Electron AX 打开开关只对白名单应用生效且按 PID 缓存一次",
            SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: "com.google.Chrome")
                && SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: "com.bytedance.feishu")
                && !SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: "com.apple.Safari")
                && !SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: "com.apple.Preview")
                && !SelectionReader.shouldAttemptAXAccessibilityEnabler(bundleIdentifier: nil)
                && SelectionReader.claimAXAccessibilityEnablerAttempt(pid: -424242)
                && !SelectionReader.claimAXAccessibilityEnablerAttempt(pid: -424242)
        )
        check(
            "Esc 判定：IME 组字态交给输入法，发送中拦截防丢草稿，正常状态关闭",
            ComposePanelController.evaluateEscAction(hasMarkedText: true, isSending: false) == .passToInputMethod
                && ComposePanelController.evaluateEscAction(hasMarkedText: false, isSending: true) == .blockedWhileSending
                && ComposePanelController.evaluateEscAction(hasMarkedText: false, isSending: false) == .closePanel
        )
        check(
            "3.5.1 窗口控制按钮 tooltip：关闭 / 最小化 / 最大化与还原，发送中标明暂不可用",
            ComposePanelController.windowControlToolTip(kind: .close, isZoomed: false, isSending: false).contains("关闭")
                && ComposePanelController.windowControlToolTip(kind: .minimize, isZoomed: false, isSending: false).contains("最小化")
                && ComposePanelController.windowControlToolTip(kind: .zoom, isZoomed: false, isSending: false).contains("最大化")
                && ComposePanelController.windowControlToolTip(kind: .zoom, isZoomed: true, isSending: false) == "还原窗口"
                && [WindowControlButton.Kind.close, .minimize, .zoom].allSatisfy {
                    let tip = ComposePanelController.windowControlToolTip(kind: $0, isZoomed: false, isSending: true)
                    return tip.contains("发送中")
                }
                && ComposePanelController.windowControlToolTip(kind: .zoom, isZoomed: true, isSending: true) == "还原窗口（发送中暂不可用）"
                && ComposePanelController.windowControlToolTip(kind: .zoom, isZoomed: false, isSending: true) == "最大化（发送中暂不可用）"
        )
        let zoomVisible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let zoomFrame = ComposePanelController.zoomedFrame(in: zoomVisible)
        let leftZoomFrame = ComposePanelController.zoomedFrame(in: CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        let tinyZoomFrame = ComposePanelController.zoomedFrame(in: CGRect(x: 100, y: 50, width: 20, height: 20))
        check(
            "3.5.1 最大化 frame：当前屏 visibleFrame 内留 12pt 边距（含负坐标副屏与极小屏夹取）",
            zoomFrame == CGRect(x: 12, y: 12, width: 1416, height: 876)
                && leftZoomFrame == CGRect(x: -1908, y: 12, width: 1896, height: 1056)
                && tinyZoomFrame.width >= 1 && tinyZoomFrame.height >= 1
                && tinyZoomFrame.minX >= 100 && tinyZoomFrame.minY >= 50
                && tinyZoomFrame.maxX <= 120.001 && tinyZoomFrame.maxY <= 70.001
        )
        check(
            "面板 Enter/⌘Enter 默认投递映射与文案随 defaultNewChat 正确切换",
            ComposePanelController.resolvedNewChat(isCommandModifier: false, defaultNewChat: true) == true
                && ComposePanelController.resolvedNewChat(isCommandModifier: true, defaultNewChat: true) == false
                && ComposePanelController.resolvedNewChat(isCommandModifier: false, defaultNewChat: false) == false
                && ComposePanelController.resolvedNewChat(isCommandModifier: true, defaultNewChat: false) == true
                && ComposePanelController.shortcutHintText(defaultNewChat: false).contains("Enter 入口（固定入口）")
                && ComposePanelController.shortcutHintText(defaultNewChat: false).contains("⌘Enter 新建（自动路由）")
        )
        let selfCheckBots = [BotInfo(name: "助理", directory: URL(fileURLWithPath: "/tmp/bot-assistant")), BotInfo(name: "翻译", directory: URL(fileURLWithPath: "/tmp/bot-translator"))]
        let selfCheckBotsWithLegacy = [BotInfo(name: "助理", directory: URL(fileURLWithPath: "/tmp/bot-assistant")), BotInfo(name: "主", directory: URL(fileURLWithPath: "/tmp/bot-main")), BotInfo(name: "总管", directory: URL(fileURLWithPath: "/tmp/bot-overseer"))]
        let selfCheckBotsWithOverseer = [BotInfo(name: "A2ORCA", directory: URL(fileURLWithPath: "/tmp/bot-a2orca")), BotInfo(name: "总管", directory: URL(fileURLWithPath: "/tmp/bot-overseer"))]
        check(
            "3.2.1 面板自动路由提示（指令开头 @，不写死 Bot 名）与 Enter/⌘Enter 入口分流文案",
            ComposePanelController.routingHintText.contains("自动路由")
                && ComposePanelController.routingHintText.contains("指令开头写")
                && ComposePanelController.routingHintText.contains("@Bot名 / @新会话")
                && !ComposePanelController.routingHintText.contains("@主")
                && ComposePanelController.instructionPlaceholder == "要它做什么…"
                && ComposePanelController.shortcutHintText(defaultNewChat: true).contains("Enter 新建（自动路由）")
                && ComposePanelController.shortcutHintText(defaultNewChat: true).contains("⌘Enter 入口（固定入口）")
                && !ComposePanelController.shortcutHintText(defaultNewChat: true).contains("固定主入口")
                && ComposePanelController.sendButtonToolTip(defaultNewChat: true).contains("跳过自动路由")
                && ComposePanelController.sendButtonToolTip(defaultNewChat: false).contains("固定入口")
                && !ComposePanelController.sendButtonToolTip(defaultNewChat: false).contains("固定主入口")
        )
        check(
            "默认 Bot 动态解析：配置有效优先 → 有「主」兼容 → 否则有「总管」兜底 → 否则列表第一个 → 空列表返回空",
            BotCatalog.resolveDefaultBot(bots: selfCheckBots, configured: "翻译") == "翻译"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBots, configured: "已删除") == "助理"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBots, configured: nil) == "助理"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBotsWithLegacy, configured: nil) == "主"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBotsWithOverseer, configured: nil) == "总管"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBotsWithOverseer, configured: "主") == "总管"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBotsWithOverseer, configured: "已删除") == "总管"
                && BotCatalog.resolveDefaultBot(bots: selfCheckBotsWithOverseer, configured: "A2ORCA") == "A2ORCA"
                && BotCatalog.resolveDefaultBot(bots: [], configured: "主") == ""
                && ComposePanelController.autoRouteBot(bots: selfCheckBots) == "助理"
                && Settings.initialBot(bots: selfCheckBots, configured: "翻译") == "翻译"
        )
        check(
            "HistoryStore 来源与摘要提取纯逻辑",
            HistoryStore.extractSource(from: "来源：Safari\n\n指令：帮我总结") == "Safari"
                && HistoryStore.extractSummary(subject: "", body: "来源：Safari\n\n指令：帮我总结", fallback: "id") == "帮我总结"
        )
        var selfCheckTracker = ExternalAppTracker<String>(isSelf: { $0 == "A2Orca" })
        selfCheckTracker.recordActivated("Safari")
        selfCheckTracker.recordActivated("A2Orca")
        check(
            "单实例策略与 ExternalAppTracker 外部焦点还原纯逻辑",
            SingleInstancePolicy.decide(hasOtherRunningInstance: true, launchInBackground: true) == .exitSilently
                && SingleInstancePolicy.decide(hasOtherRunningInstance: true, launchInBackground: false) == .notifyExistingAndExit
                && selfCheckTracker.resolveTargetApp(frontmost: "A2Orca") == "Safari"
        )
        check(
            "浮动面板激活策略采用强制跨应用激活（ignoringOtherApps，避免 macOS 14+ 协作式激活被忽略）",
            AppActivation.mode == .ignoringOtherApps
        )

        // 3.0.0：showInDock 默认 false + HelperCLI 纯逻辑（隔离临时 suite，不触碰真实偏好与进程）
        let scSuite = "com.onorca.entry.selfcheck.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
        if let scDefaults = UserDefaults(suiteName: scSuite) {
            scDefaults.removePersistentDomain(forName: scSuite)
            let prevStorage = Settings.storage
            Settings.storage = scDefaults
            let defaultDockIsFalse = (Settings.showInDock == false)
            Settings.storage = prevStorage

            var postedNotifications: [(name: String, object: String?)] = []
            var openedPrivacy: [Bool] = []
            let fixedNow = Date(timeIntervalSince1970: 1_797_300_000)
            let mockDeps = HelperCLIDependencies(
                versionProvider: { AppInfo.version },
                bundleIdentifierProvider: { AppInfo.bundleIdentifier },
                runningPidsProvider: { _ in [4242] },
                nowProvider: { fixedNow },
                postDistributedNotification: { name, obj in postedNotifications.append((name, obj)) },
                openPrivacyPane: { acc in openedPrivacy.append(acc) }
            )
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("a2orca-sc-\(UUID().uuidString)")
            let statusFile = tmpDir.appendingPathComponent("helper-status.json")
            defer {
                scDefaults.removePersistentDomain(forName: scSuite)
                try? FileManager.default.removeItem(at: tmpDir)
            }
            try? HelperStatusStore.writeLiveSnapshot(
                pid: 4242,
                version: AppInfo.version,
                bundleIdentifier: AppInfo.bundleIdentifier,
                accessibilityTrusted: true,
                screenCaptureGranted: false,
                now: fixedNow,
                to: statusFile
            )
            let statusRes = HelperCLI.execute(
                command: .statusJSON,
                options: HelperCLIOptions(
                    defaultsSuite: scSuite,
                    configPath: tmpDir.appendingPathComponent("config.json").path,
                    launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path,
                    statusFilePath: statusFile.path
                ),
                dependencies: mockDeps
            )
            let statusLine = statusRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedObj = (try? JSONSerialization.jsonObject(with: Data(statusLine.utf8))) as? [String: Any]
            let parsedSettings = parsedObj?["settings"] as? [String: Any]
            let statusOK = statusRes.exitCode == 0
                && !statusLine.contains("\n")
                && (parsedObj?["helperRunning"] as? Bool) == true
                && (parsedObj?["accessibilityTrusted"] as? Bool) == true
                && (parsedObj?["screenCaptureGranted"] as? Bool) == false
                && (parsedSettings?["showInDock"] as? Bool) == false
                && (parsedSettings?["defaultNewChat"] as? Bool) == true
                && (parsedSettings?["autoAppShot"] as? Bool) == true
                && (parsedSettings?["launchAtLogin"] as? Bool) == false
                && parsedSettings?.keys.contains("targetBot") == true
                && (parsedSettings?["triggerShortcut"] as? String) == "double-option"
                && (parsedSettings?["triggerShortcutDisplay"] as? String) == "双击 ⌥"
                && (parsedSettings?["triggerShortcutStatus"] as? String) == "inactive"
                && (parsedSettings?["triggerShortcutMessage"] as? String) != nil
            check("3.0.0 Settings.showInDock 默认 false 且 --status-json 从匹配 PID 的状态文件读真实权限", defaultDockIsFalse && statusOK, statusLine)
            check("3.5.0 Settings.triggerShortcut 默认 double-option 且 --status-json 输出快捷键字段",
                  defaultDockIsFalse && (parsedSettings?["triggerShortcut"] as? String) == "double-option", statusLine)

            let missingFileStatus = HelperCLI.execute(
                command: .statusJSON,
                options: HelperCLIOptions(
                    defaultsSuite: scSuite,
                    configPath: tmpDir.appendingPathComponent("config.json").path,
                    launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path,
                    statusFilePath: tmpDir.appendingPathComponent("nonexistent-status.json").path
                ),
                dependencies: mockDeps
            )
            let missingObj = (try? JSONSerialization.jsonObject(with: Data(missingFileStatus.stdout.utf8))) as? [String: Any]
            let nullOnMissing = missingFileStatus.exitCode == 0
                && (missingObj?["accessibilityTrusted"] is NSNull)
                && (missingObj?["screenCaptureGranted"] is NSNull)
            check("3.0.0 --status-json 无状态文件或 PID 不匹配时权限返回 null（不自调 TCC）", nullOnMissing, missingFileStatus.stdout.trimmingCharacters(in: .whitespacesAndNewlines))

            let badKey = HelperCLI.execute(
                command: .setPref(keyRaw: "unknownKey", valueRaw: "true"),
                options: HelperCLIOptions(defaultsSuite: scSuite, launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path),
                dependencies: mockDeps
            )
            let badVal = HelperCLI.execute(
                command: .setPref(keyRaw: "showInDock", valueRaw: "yes"),
                options: HelperCLIOptions(defaultsSuite: scSuite, launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path),
                dependencies: mockDeps
            )
            let goodSet = HelperCLI.execute(
                command: .setPref(keyRaw: "showInDock", valueRaw: "true"),
                options: HelperCLIOptions(
                    defaultsSuite: scSuite,
                    launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path,
                    notifyNameOverride: "com.onorca.entry.selfcheck.prefs"
                ),
                dependencies: mockDeps
            )
            let trigOK = HelperCLI.execute(
                command: .trigger(kindRaw: "shot"),
                options: HelperCLIOptions(notifyNameOverride: "com.onorca.entry.selfcheck.shot"),
                dependencies: mockDeps
            )
            let privOK = HelperCLI.execute(
                command: .openPrivacy(kindRaw: "accessibility"),
                dependencies: mockDeps
            )
            let shortcutSet = HelperCLI.execute(
                command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+j"),
                options: HelperCLIOptions(
                    defaultsSuite: scSuite,
                    launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path,
                    notifyNameOverride: "com.onorca.entry.selfcheck.prefs"
                ),
                dependencies: mockDeps
            )
            let shortcutBad = HelperCLI.execute(
                command: .setPref(keyRaw: "triggerShortcut", valueRaw: "hyper+O"),
                options: HelperCLIOptions(defaultsSuite: scSuite, launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path),
                dependencies: mockDeps
            )
            check(
                "3.0.0 HelperCLI --set-pref（携带 key=value 通知负载）/ --trigger / --open-privacy 校验与错误码正确",
                badKey.exitCode != 0
                    && badVal.exitCode != 0
                    && goodSet.exitCode == 0
                    && scDefaults.bool(forKey: "showInDock") == true
                    && trigOK.exitCode == 0
                    && privOK.exitCode == 0
                    && postedNotifications.count == 3
                    && postedNotifications[0].name == "com.onorca.entry.selfcheck.prefs"
                    && postedNotifications[0].object == "showInDock=true"
                    && postedNotifications[1].name == "com.onorca.entry.selfcheck.shot"
                    && postedNotifications[2].name == "com.onorca.entry.selfcheck.prefs"
                    && postedNotifications[2].object == "triggerShortcut=⌥⌘J"
                    && openedPrivacy == [true]
            )
            let shortcutReserved = HelperCLI.execute(
                command: .setPref(keyRaw: "triggerShortcut", valueRaw: "option+command+space"),
                options: HelperCLIOptions(defaultsSuite: scSuite, launchAgentDir: tmpDir.appendingPathComponent("LaunchAgents").path),
                dependencies: mockDeps
            )
            check("3.5.0 HelperCLI --set-pref triggerShortcut 规范化保存、拒绝非法值与系统占用组合",
                  shortcutSet.exitCode == 0
                    && scDefaults.string(forKey: "triggerShortcut") == "⌥⌘J"
                    && shortcutBad.exitCode != 0
                    && shortcutReserved.exitCode == 2
                    && shortcutReserved.stderr.contains("系统占用")
                    && scDefaults.string(forKey: "triggerShortcut") == "⌥⌘J")
        } else {
            check("3.0.0 HelperCLI 隔离自检", false, "无法创建临时 UserDefaults suite")
        }
        print("")

        // 4. 状态项可见性（菜单栏满了会把图标挤到屏幕外）
        print("[4] 状态项是否在屏幕上")
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        check(
            "正常位置（菜单栏里）判为可见",
            StatusItemVisibility.isVisible(
                itemFrame: CGRect(x: 1610, y: 1096, width: 24, height: 22),
                screenFrames: [screen]
            ),
            ""
        )
        check(
            "被挤到屏幕右外侧判为不可见",
            !StatusItemVisibility.isVisible(
                itemFrame: CGRect(x: 1740, y: 1096, width: 24, height: 22),
                screenFrames: [screen]
            ),
            ""
        )
        check(
            "本机实测的「被挤出去」frame（0,-6,24,22，只有 16 点压到屏幕）判为不可见",
            !StatusItemVisibility.isVisible(
                itemFrame: CGRect(x: 0, y: -6, width: 24, height: 22),
                screenFrames: [screen]
            ),
            ""
        )
        check(
            "只剩 1 点贴在屏幕顶边（AX 报的 -1,1116）判为不可见",
            !StatusItemVisibility.isVisible(
                itemFrame: CGRect(x: -1, y: 1116, width: 24, height: 22),
                screenFrames: [screen]
            ),
            ""
        )
        check(
            "拿不到屏幕信息时判为不可见",
            !StatusItemVisibility.isVisible(
                itemFrame: CGRect(x: 0, y: 0, width: 24, height: 22),
                screenFrames: []
            ),
            ""
        )
        print("")

        // 5. bot 列表
        print("[5] bot 列表")
        let bots = BotCatalog.load()
        check(
            "读 \(BotCatalog.botsDirectory().path) 得到 bot 名",
            bots.count > 0,
            "\(bots.count) 个"
        )
        if !bots.isEmpty {
            print("     前 5 个：\(bots.prefix(5).map { $0.name }.joined(separator: "、"))")
        }
        print("")

        // 6. 权限：只打印，且不计入通过率
        print("[6] 权限状态（仅供参考，不计入通过率）")
        print("  AXIsProcessTrusted() = \(Permissions.accessibilityTrusted)")
        print("  CGPreflightScreenCaptureAccess() = \(Permissions.screenCaptureGranted)")
        print("  仅供参考：从终端 / CLI 跑时这两个值可能继承调用方的授权（例如终端本身已授权），")
        print("            不代表 app 本体被授权。以 App 的引导窗口或「权限…」窗口里的实时状态为准。")
        print("")

        print("汇总：\(total - failed)/\(total) 项通过（权限两项仅供参考，未计入）")
        if failed > 0 { print("有 \(failed) 项失败") }
        return failed == 0
    }

    /// 用给定的子进程环境把 `env node -v` 拉起来：验证 PATH 里真能找到 node（不是只看字符串）。
    private static func spawnNodeVersion(env: [String: String]) -> (ok: Bool, detail: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "-v"]
        process.environment = env
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return (false, "启动 env 失败：\(error.localizedDescription)")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = process.terminationStatus == 0 && text.hasPrefix("v")
        return (ok, ok ? text : "exit \(process.terminationStatus) \(text)")
    }
}


private struct SelfCheckAXResponse {
    let status: AXError
    let value: CFTypeRef?
}

private final class SelfCheckSelectionNode: AXSelectionNode {
    var role: String?
    var subrole: String?
    var attributes: [String: SelfCheckAXResponse] = [:]
    var parameterized: [String: SelfCheckAXResponse] = [:]
    var parent: SelfCheckSelectionNode?
    var parentStatus: AXError?
    var window: SelfCheckSelectionNode?
    var windowStatus: AXError?
    var requested: [String] = []
    var parentRequests = 0
    var onAccess: ((String) -> Void)?

    init(role: String? = nil, subrole: String? = nil) {
        self.role = role
        self.subrole = subrole
    }

    func copyAttribute(_ attribute: String, timeout: Float) -> (status: AXError, value: CFTypeRef?) {
        requested.append(attribute)
        onAccess?(attribute)
        if let explicit = attributes[attribute] {
            return (explicit.status, explicit.value)
        }
        if attribute == kAXRoleAttribute as String {
            guard let role else { return (.noValue, nil) }
            return (.success, role as CFTypeRef)
        }
        if attribute == kAXSubroleAttribute as String {
            guard let subrole else { return (.noValue, nil) }
            return (.success, subrole as CFTypeRef)
        }
        return (.attributeUnsupported, nil)
    }

    func copyParameterizedAttribute(
        _ attribute: String,
        parameter: CFTypeRef,
        timeout: Float
    ) -> (status: AXError, value: CFTypeRef?) {
        requested.append(attribute)
        onAccess?(attribute)
        if let explicit = parameterized[attribute] {
            return (explicit.status, explicit.value)
        }
        return (.attributeUnsupported, nil)
    }

    func parentNode(timeout: Float) -> (status: AXError, node: AXSelectionNode?) {
        parentRequests += 1
        if let parentStatus { return (parentStatus, nil) }
        if let parent { return (.success, parent) }
        return (.noValue, nil)
    }

    func windowNode(timeout: Float) -> (status: AXError, node: AXSelectionNode?) {
        if let windowStatus { return (windowStatus, nil) }
        if let window { return (.success, window) }
        return (.noValue, nil)
    }

    func isSameElement(as other: AXSelectionNode) -> Bool {
        (other as? SelfCheckSelectionNode) === self
    }
}

private struct SelfCheckAXBackend: AXWindowBackend {
    var isLive: Bool { false }
    var trusted: Bool = true
    var result: AXFetchResult = .unavailable

    func isAccessibilityTrusted() -> Bool { trusted }

    func fetchWindows(
        target: AXCaptureTarget,
        deadline: Date,
        cancellation: ReadCancellationToken,
        axTimeout: Float
    ) -> AXFetchResult { result }
}
