import Foundation

// 早分支入口：以 `--multitouch-helper` 启动时直接进入无头触控辅助进程，
// 绝不初始化 NSApplication / SwiftUI / AppKit / Sparkle / 单实例守卫。
if CommandLine.arguments.contains(MultitouchHelperMain.flag) {
    MultitouchHelperMain.run()
} else {
    GlanceApp.main()
}
