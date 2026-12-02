import AppKit
import ApplicationServices

/// AXObserver C 回调入口（只挂在主 RunLoop 上，必定在主线程执行）。
private func frontmostAXHubCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard Thread.isMainThread else { return }
    MainActor.assumeIsolated {
        FrontmostAXHub.shared.handleAXCallback(
            observer: observer,
            element: element,
            notification: notification
        )
    }
}

/// 共享的「当前前台应用 + 单一 AXObserver」事件中心。
///
/// 统一收口 `FocusReturnOnWindowClose` 与 `DockWindowReserveGuard` 的前台应用监听：
/// 1. **最多 1 个 AXObserver**：同一时刻最多只对当前前台非自身进程挂载 1 个 `AXObserver`；
/// 2. **零空闲开销**：最后一个订阅者退订后立即拆掉 `AXObserver` 与 `NSWorkspace` 激活监听；
/// 3. **零主线程 AX IPC**：全部 `AXObserverCreate`、`AXObserverAddNotification`、
///    `AXObserverRemoveNotification` 与 `kAXFocusedWindowAttribute` 查询严格隔离在后台串行队列
///    `axSetupQueue` 上执行，主线程只做纯进程内 `CFRunLoopAddSource` / `CFRunLoopRemoveSource`（0ms）。
@MainActor
final class FrontmostAXHub {
    static let shared = FrontmostAXHub()

    struct SubscriptionToken: Hashable, Sendable {
        fileprivate let id: UUID
    }

    enum Event: Sendable {
        case frontmostAppChanged(pid: pid_t, bundleID: String?, localizedName: String?)
        case appNotification(pid: pid_t, name: String)
        case focusedWindowDestroyed(pid: pid_t)
    }

    private struct Subscription {
        let id: UUID
        let appNotifications: Set<String>
        let trackFocusedWindowDestruction: Bool
        let handler: @MainActor (Event) -> Void
    }

    private static let observerTimeout: Float = 0.15
    private nonisolated static let axSetupQueue = DispatchQueue(
        label: "glance.frontmost.ax",
        qos: .userInitiated
    )

    private var subscriptions: [UUID: Subscription] = [:]
    private var workspaceObserver: NSObjectProtocol?

    private var axObserver: AXObserver?
    private var observedAppElement: AXUIElement?
    private var observedWindowElement: AXUIElement?
    private var observedPID: pid_t?
    private var observedAppNotifications: Set<String> = []
    private var observingFocusedWindowDestruction = false
    private var observerGeneration: UInt64 = 0

    private init() {}

    // MARK: - 公开接口

    /// 注册对前台应用切换及 AX 通知的订阅。
    /// - Parameters:
    ///   - appNotifications: 需要监听的应用级 AX 通知名称集合（如 `kAXWindowMovedNotification` 等）
    ///   - trackFocusedWindowDestruction: 为 `true` 时，中心会同步监听 `kAXFocusedWindowChangedNotification`
    ///     并在后台队列为当前聚焦窗口挂载 `kAXUIElementDestroyedNotification`，触发时派发 `.focusedWindowDestroyed(pid)`
    ///   - handler: 在 `@MainActor` 上接收匹配的事件
    @discardableResult
    func subscribe(
        appNotifications: Set<String>,
        trackFocusedWindowDestruction: Bool = false,
        handler: @escaping @MainActor (Event) -> Void
    ) -> SubscriptionToken {
        let wasEmpty = subscriptions.isEmpty
        let prevNotifications = effectiveAppNotifications
        let prevTrackFocused = effectiveTrackFocusedWindow

        let id = UUID()
        subscriptions[id] = Subscription(
            id: id,
            appNotifications: appNotifications,
            trackFocusedWindowDestruction: trackFocusedWindowDestruction,
            handler: handler
        )

        if wasEmpty {
            installWorkspaceObserverIfNeeded()
            attachObserverForFrontmostApp()
        } else if prevNotifications != effectiveAppNotifications || prevTrackFocused != effectiveTrackFocusedWindow {
            attachObserverForFrontmostApp()
        }

        return SubscriptionToken(id: id)
    }

    /// 取消订阅；最后一个订阅者离开时彻底卸载全部监听与 AXObserver（空闲 0 唤醒）。
    func unsubscribe(_ token: SubscriptionToken) {
        let prevNotifications = effectiveAppNotifications
        let prevTrackFocused = effectiveTrackFocusedWindow
        guard subscriptions.removeValue(forKey: token.id) != nil else { return }

        if subscriptions.isEmpty {
            detachAXObserver()
            removeWorkspaceObserver()
        } else if prevNotifications != effectiveAppNotifications || prevTrackFocused != effectiveTrackFocusedWindow {
            attachObserverForFrontmostApp()
        }
    }

    /// 强制为当前前台应用重装 AXObserver（例如辅助功能权限刚放行或需要刷新焦点监听时）。
    func refreshFrontmostObserver() {
        guard !subscriptions.isEmpty else { return }
        detachAXObserver()
        attachObserverForFrontmostApp()
    }

    // MARK: - 有效订阅聚合

    private var effectiveTrackFocusedWindow: Bool {
        subscriptions.values.contains(where: \.trackFocusedWindowDestruction)
    }

    private var effectiveAppNotifications: Set<String> {
        var union: Set<String> = []
        var needsFocusedChanged = false
        for sub in subscriptions.values {
            union.formUnion(sub.appNotifications)
            if sub.trackFocusedWindowDestruction {
                needsFocusedChanged = true
            }
        }
        if needsFocusedChanged {
            union.insert(kAXFocusedWindowChangedNotification as String)
        }
        return union
    }

    // MARK: - NSWorkspace 激活监听

    private func installWorkspaceObserverIfNeeded() {
        guard workspaceObserver == nil else { return }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, Thread.isMainThread else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                self.handleFrontmostAppChanged(app: app)
            }
        }
    }

    private func removeWorkspaceObserver() {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
    }

    private func handleFrontmostAppChanged(app activatedApp: NSRunningApplication?) {
        guard !subscriptions.isEmpty else { return }
        guard let app = activatedApp ?? NSWorkspace.shared.frontmostApplication else {
            detachAXObserver()
            return
        }

        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        let localizedName = app.localizedName

        if pid == ProcessInfo.processInfo.processIdentifier {
            detachAXObserver()
        } else {
            attachAXObserver(for: pid)
        }

        let snapshot = Array(subscriptions.values)
        let event = Event.frontmostAppChanged(pid: pid, bundleID: bundleID, localizedName: localizedName)
        for sub in snapshot {
            guard subscriptions[sub.id] != nil else { continue }
            sub.handler(event)
        }
    }

    // MARK: - AXObserver 生命周期

    private func attachObserverForFrontmostApp() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            detachAXObserver()
            return
        }
        attachAXObserver(for: front.processIdentifier)
    }

    private func attachAXObserver(for pid: pid_t) {
        guard !subscriptions.isEmpty,
              pid != ProcessInfo.processInfo.processIdentifier,
              AXIsProcessTrusted() else {
            detachAXObserver()
            return
        }

        let desiredNotifications = effectiveAppNotifications
        let desiredTrackFocused = effectiveTrackFocusedWindow
        guard !desiredNotifications.isEmpty || desiredTrackFocused else {
            detachAXObserver()
            return
        }

        if observedPID == pid,
           observedAppNotifications == desiredNotifications,
           observingFocusedWindowDestruction == desiredTrackFocused,
           axObserver != nil {
            return
        }

        detachAXObserver()
        observedPID = pid
        observedAppNotifications = desiredNotifications
        observingFocusedWindowDestruction = desiredTrackFocused
        observerGeneration &+= 1
        let targetGen = observerGeneration
        let timeout = Self.observerTimeout

        Self.axSetupQueue.async { [weak self] in
            var observer: AXObserver?
            guard AXObserverCreate(pid, frontmostAXHubCallback, &observer) == .success,
                  let observer else { return }

            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, timeout)

            for notif in desiredNotifications {
                _ = AXObserverAddNotification(observer, appElement, notif as CFString, nil)
            }

            var focusedWindow: AXUIElement?
            if desiredTrackFocused {
                var ref: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &ref)
                if status == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                    let window = (ref as! AXUIElement)
                    _ = AXObserverAddNotification(observer, window, kAXUIElementDestroyedNotification as CFString, nil)
                    focusedWindow = window
                }
            }

            DispatchQueue.main.async {
                guard let self,
                      !self.subscriptions.isEmpty,
                      self.observedPID == pid,
                      self.observerGeneration == targetGen else {
                    Self.cleanupAXObserverInBackground(
                        observer: observer,
                        appElement: appElement,
                        notifications: desiredNotifications,
                        windowElement: focusedWindow
                    )
                    return
                }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                self.axObserver = observer
                self.observedAppElement = appElement
                self.observedWindowElement = focusedWindow
            }
        }
    }

    private func refreshObservedFocusedWindow(for pid: pid_t) {
        guard observingFocusedWindowDestruction,
              let observer = axObserver,
              let appElement = observedAppElement,
              observedPID == pid else { return }
        let targetGen = observerGeneration
        let oldWindow = observedWindowElement

        Self.axSetupQueue.async { [weak self] in
            var ref: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &ref)
            let newWindow: AXUIElement? = (status == .success && ref != nil && CFGetTypeID(ref!) == AXUIElementGetTypeID())
                ? (ref as! AXUIElement)
                : nil

            if let oldWindow, let newWindow, CFEqual(oldWindow, newWindow) {
                return
            }
            if let oldWindow {
                _ = AXObserverRemoveNotification(observer, oldWindow, kAXUIElementDestroyedNotification as CFString)
            }
            if let newWindow {
                _ = AXObserverAddNotification(observer, newWindow, kAXUIElementDestroyedNotification as CFString, nil)
            }

            DispatchQueue.main.async {
                guard let self,
                      !self.subscriptions.isEmpty,
                      self.observedPID == pid,
                      self.observerGeneration == targetGen,
                      self.axObserver === observer else { return }
                self.observedWindowElement = newWindow
            }
        }
    }

    private func detachAXObserver() {
        observerGeneration &+= 1
        let oldObserver = axObserver
        let oldApp = observedAppElement
        let oldWindow = observedWindowElement
        let oldNotifications = observedAppNotifications

        if let oldObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(oldObserver), .commonModes)
        }

        axObserver = nil
        observedAppElement = nil
        observedWindowElement = nil
        observedPID = nil
        observedAppNotifications = []
        observingFocusedWindowDestruction = false

        if let oldObserver {
            Self.cleanupAXObserverInBackground(
                observer: oldObserver,
                appElement: oldApp,
                notifications: oldNotifications,
                windowElement: oldWindow
            )
        }
    }

    private nonisolated static func cleanupAXObserverInBackground(
        observer: AXObserver,
        appElement: AXUIElement?,
        notifications: Set<String>,
        windowElement: AXUIElement?
    ) {
        axSetupQueue.async {
            if let windowElement {
                _ = AXObserverRemoveNotification(observer, windowElement, kAXUIElementDestroyedNotification as CFString)
            }
            if let appElement {
                for notif in notifications {
                    _ = AXObserverRemoveNotification(observer, appElement, notif as CFString)
                }
            }
        }
    }

    // MARK: - AX 通知分发

    fileprivate func handleAXCallback(
        observer: AXObserver,
        element: AXUIElement,
        notification: CFString
    ) {
        guard !subscriptions.isEmpty,
              observer === axObserver,
              let pid = observedPID else { return }

        let name = notification as String
        if observingFocusedWindowDestruction,
           name == (kAXFocusedWindowChangedNotification as String)
            || name == (kAXWindowCreatedNotification as String)
            || name == (kAXMainWindowChangedNotification as String) {
            refreshObservedFocusedWindow(for: pid)
        }

        let snapshot = Array(subscriptions.values)

        if name == (kAXUIElementDestroyedNotification as String),
           let observedWindow = observedWindowElement,
           CFEqual(element, observedWindow) {
            for sub in snapshot where sub.trackFocusedWindowDestruction {
                guard subscriptions[sub.id] != nil else { continue }
                sub.handler(.focusedWindowDestroyed(pid: pid))
            }
        }

        for sub in snapshot where sub.appNotifications.contains(name) {
            guard subscriptions[sub.id] != nil else { continue }
            sub.handler(.appNotification(pid: pid, name: name))
        }
    }
}
