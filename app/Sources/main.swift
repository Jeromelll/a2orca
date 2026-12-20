import AppKit

// MARK: 入口

let arguments = CommandLine.arguments

if arguments.contains("--self-check") {
    let ok = SelfCheck.run()
    exit(ok ? 0 : 1)
}

if arguments.contains("--version") {
    print("A2Orca \(AppInfo.version)")
    exit(0)
}

// 3.0.0 纯 CLI 协议（--status-json / --set-pref / --open-privacy / --trigger）：
// 在单实例判断与 NSApplication 初始化之前执行完直接退出，零窗口、零激活。
HelperCLI.handleAndExitIfMatched(arguments: arguments)

// --show：已经在跑就把控制台窗口叫出来（跨进程通知），不然就带着窗口启动。
// --background：后台静默常驻（app/install.sh 与开机 LaunchAgent 使用），不弹主窗口不抢焦点。
// 单实例保护：防止 LaunchAgent 与手动运行同时拉起双进程。
let showRequested = arguments.contains("--show")
let backgroundRequested = arguments.contains("--background")
let ownBundleID = Bundle.main.bundleIdentifier ?? AppInfo.bundleIdentifier
let otherRunningInstances = NSRunningApplication
    .runningApplications(withBundleIdentifier: ownBundleID)
    .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
switch SingleInstancePolicy.decide(
    hasOtherRunningInstance: !otherRunningInstances.isEmpty,
    launchInBackground: backgroundRequested && !showRequested
) {
case .continueLaunch:
    break
case .exitSilently:
    exit(0)
case .notifyExistingAndExit:
    if let running = otherRunningInstances.first {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(A2OrcaNotification.show),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("已通知运行中的 A2Orca（pid \(running.processIdentifier)）把控制台窗口叫出来")
    }
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate(
    launchShowsDashboard: showRequested,
    launchInBackground: backgroundRequested
)
application.delegate = delegate
application.run()
