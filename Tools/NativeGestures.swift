// 原生调度中心上滑手势状态的只读检查与应急复原。
//
//   swift Tools/NativeGestures.swift status    # 只读查看触控板与 Dock 的调度中心手势偏好及快照
//   swift Tools/NativeGestures.swift restore   # 归还手势偏好（优先按备份快照精确还原，否则恢复安全默认）并重载 Dock
//
// 为什么需要这个工具：App 接管系统调度中心上滑手势时写入的是持久化系统偏好
// （com.apple.AppleMultitouchTrackpad / com.apple.driver.AppleBluetoothMultitouch.trackpad / com.apple.dock）。
// 若 App 被 SIGKILL 或极端异常退出而未能走到兜底恢复，可用本脚本一键还原。
// 硬红线：本工具永远不修改 TrackpadThreeFingerDrag。

import Foundation

private let builtInDomain = "com.apple.AppleMultitouchTrackpad" as CFString
private let bluetoothDomain = "com.apple.driver.AppleBluetoothMultitouch.trackpad" as CFString
private let dockDomain = "com.apple.dock" as CFString
private let appDomain = "com.cheney12138.macswitcher" as CFString

private let threeFingerDragKey = "TrackpadThreeFingerDrag" as CFString
private let threeFingerVertKey = "TrackpadThreeFingerVertSwipeGesture" as CFString
private let fourFingerVertKey = "TrackpadFourFingerVertSwipeGesture" as CFString
private let dockMissionControlGestureKey = "showMissionControlGestureEnabled" as CFString
private let snapshotKey = "stage.nativeGestureSnapshot" as CFString

private struct GestureSnapshot: Codable {
    let builtInThreeFingerVert: Int?
    let builtInFourFingerVert: Int?
    let bluetoothThreeFingerVert: Int?
    let bluetoothFourFingerVert: Int?
    let dockShowMissionControlGesture: Bool?
    let capturedTargetFingers: Int
}

private var markerURL: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory())
    return base
        .appendingPathComponent("Glance", isDirectory: true)
        .appendingPathComponent("stage-gesture-takeover.marker")
}

private func readBool(_ domain: CFString, _ key: CFString) -> Bool? {
    guard let raw = CFPreferencesCopyAppValue(key, domain) else { return nil }
    if let b = raw as? Bool { return b }
    if let n = raw as? NSNumber { return n.boolValue }
    return nil
}

private func readInt(_ domain: CFString, _ key: CFString) -> Int? {
    guard let raw = CFPreferencesCopyAppValue(key, domain) else { return nil }
    if let i = raw as? Int { return i }
    if let n = raw as? NSNumber { return n.intValue }
    return nil
}

private func readSavedSnapshot() -> (rawPresent: Bool, snapshot: GestureSnapshot?) {
    guard let raw = CFPreferencesCopyAppValue(snapshotKey, appDomain) else {
        return (false, nil)
    }
    let data: Data?
    if let d = raw as? Data {
        data = d
    } else if let s = raw as? String {
        data = s.data(using: .utf8)
    } else {
        data = nil
    }
    guard let data else { return (true, nil) }
    return (true, try? JSONDecoder().decode(GestureSnapshot.self, from: data))
}

private func formatOptional<T>(_ value: T?) -> String {
    value.map { "\($0)" } ?? "<未设置 (nil)>"
}

private func synchronizeAllDomains() {
    _ = CFPreferencesAppSynchronize(builtInDomain)
    _ = CFPreferencesAppSynchronize(bluetoothDomain)
    _ = CFPreferencesAppSynchronize(dockDomain)
}

private func restartDock() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
    task.arguments = ["Dock"]
    do {
        try task.run()
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            fputs("警告: killall Dock 退出码 \(task.terminationStatus)\n", stderr)
        }
    } catch {
        fputs("错误: 无法重启 Dock: \(error.localizedDescription)\n", stderr)
    }
}

private func printStatus() {
    let builtInDrag = readBool(builtInDomain, threeFingerDragKey)
    let builtInThree = readInt(builtInDomain, threeFingerVertKey)
    let builtInFour = readInt(builtInDomain, fourFingerVertKey)

    let btDrag = readBool(bluetoothDomain, threeFingerDragKey)
    let btThree = readInt(bluetoothDomain, threeFingerVertKey)
    let btFour = readInt(bluetoothDomain, fourFingerVertKey)

    let dockGesture = readBool(dockDomain, dockMissionControlGestureKey)
    let markerExists = FileManager.default.fileExists(atPath: markerURL.path)
    let (hasRawSnapshot, snapshot) = readSavedSnapshot()

    print("调度中心上滑手势当前状态:")
    print("  [内建触控板] \(builtInDomain)")
    print("    TrackpadThreeFingerDrag            = \(formatOptional(builtInDrag))")
    print("    TrackpadThreeFingerVertSwipeGesture = \(formatOptional(builtInThree))")
    print("    TrackpadFourFingerVertSwipeGesture  = \(formatOptional(builtInFour))")
    print("  [蓝牙触控板] \(bluetoothDomain)")
    print("    TrackpadThreeFingerDrag            = \(formatOptional(btDrag))")
    print("    TrackpadThreeFingerVertSwipeGesture = \(formatOptional(btThree))")
    print("    TrackpadFourFingerVertSwipeGesture  = \(formatOptional(btFour))")
    print("  [程序坞] \(dockDomain)")
    print("    showMissionControlGestureEnabled   = \(formatOptional(dockGesture))")
    print("  脏标记文件 = \(markerExists ? "存在 (\(markerURL.path))" : "无")")

    if let snapshot {
        print("  备份快照   = 存在 (capturedTargetFingers=\(snapshot.capturedTargetFingers), builtIn3=\(formatOptional(snapshot.builtInThreeFingerVert)), builtIn4=\(formatOptional(snapshot.builtInFourFingerVert)), bt3=\(formatOptional(snapshot.bluetoothThreeFingerVert)), bt4=\(formatOptional(snapshot.bluetoothFourFingerVert)), dock=\(formatOptional(snapshot.dockShowMissionControlGesture)))")
    } else if hasRawSnapshot {
        print("  备份快照   = 存在但无法解析")
    } else {
        print("  备份快照   = 无")
    }

    let threeFingerDragOn = (builtInDrag == true) || (btDrag == true)
    let looksTakenOver = markerExists || dockGesture == false
    print("  三指拖移   = \(threeFingerDragOn ? "开启（有效接管指型须为 4）" : "关闭")")
    print("  接管态判定 = \(looksTakenOver ? "疑似已被 Glance 接管" : "正常")")
}

private func restoreInt(_ domain: CFString, _ key: CFString, _ value: Int?) {
    if let value {
        CFPreferencesSetAppValue(key, NSNumber(value: value), domain)
    } else {
        CFPreferencesSetAppValue(key, nil, domain)
    }
}

private func restoreBool(_ domain: CFString, _ key: CFString, _ value: Bool?) {
    if let value {
        CFPreferencesSetAppValue(key, value ? kCFBooleanTrue : kCFBooleanFalse, domain)
    } else {
        CFPreferencesSetAppValue(key, nil, domain)
    }
}

private func restoreGestures() {
    let (hasRawSnapshot, snapshot) = readSavedSnapshot()
    if let snapshot {
        if snapshot.capturedTargetFingers == 3 {
            restoreInt(builtInDomain, threeFingerVertKey, snapshot.builtInThreeFingerVert)
            restoreInt(bluetoothDomain, threeFingerVertKey, snapshot.bluetoothThreeFingerVert)
        } else {
            restoreInt(builtInDomain, fourFingerVertKey, snapshot.builtInFourFingerVert)
            restoreInt(bluetoothDomain, fourFingerVertKey, snapshot.bluetoothFourFingerVert)
        }
        restoreBool(dockDomain, dockMissionControlGestureKey, snapshot.dockShowMissionControlGesture)
        synchronizeAllDomains()
        CFPreferencesSetAppValue(snapshotKey, nil, appDomain)
        _ = CFPreferencesAppSynchronize(appDomain)
        try? FileManager.default.removeItem(at: markerURL)
        restartDock()
        print("已按备份快照精确还原调度中心上滑手势偏好 (capturedTargetFingers=\(snapshot.capturedTargetFingers)) 并重载 Dock。")
    } else {
        if hasRawSnapshot {
            fputs("警告: 发现 stage.nativeGestureSnapshot 但无法解码，改用安全默认恢复策略。\n", stderr)
        }
        CFPreferencesSetAppValue(fourFingerVertKey, NSNumber(value: 2), builtInDomain)
        CFPreferencesSetAppValue(fourFingerVertKey, NSNumber(value: 2), bluetoothDomain)
        CFPreferencesSetAppValue(dockMissionControlGestureKey, kCFBooleanTrue, dockDomain)
        synchronizeAllDomains()
        CFPreferencesSetAppValue(snapshotKey, nil, appDomain)
        _ = CFPreferencesAppSynchronize(appDomain)
        try? FileManager.default.removeItem(at: markerURL)
        restartDock()
        print("未找到可用快照，已恢复为安全默认值: TrackpadFourFingerVertSwipeGesture=2, showMissionControlGestureEnabled=true，并重载 Dock（未触碰 TrackpadThreeFingerDrag / TrackpadThreeFingerVertSwipeGesture）。")
    }
}

switch CommandLine.arguments.dropFirst().first {
case "status":
    printStatus()
case "restore":
    restoreGestures()
default:
    print("""
    用法: swift Tools/NativeGestures.swift <status|restore>
      status   只读打印当前触控板与 Dock 的调度中心上滑手势偏好、脏标记与快照
      restore  归还手势偏好（优先按 com.cheney12138.macswitcher 的 stage.nativeGestureSnapshot 精确还原，
               否则恢复四指竖滑=2、showMissionControlGestureEnabled=true 并重载 Dock）
    """)
}
