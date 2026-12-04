import Foundation

/// 自动化 / 无头测试浏览器的纯核识别规则（零 AppKit 依赖）。
///
/// 病例（2026-12-03 用户实报）：
/// 后台 Agent / Playwright / Puppeteer 拉起 `Google Chrome for Testing`（`com.google.chrome.for.testing`，
/// 位于 `~/Library/Caches/ms-playwright/...`）或以 `--headless=new` / `--enable-automation` 拉起常规 Chrome
/// 跑任务时，系统会以 `activationPolicy == .regular` 发 `willLaunchApplicationNotification`，
/// 导致 Glance 程序坞探头反复从屏边弹出并把它收入无窗运行列表。
///
/// 口径：只拦明确属于自动化/无头测试的特征（测试专用 bundleID、自动化缓存目录、或无头/WebDriver CLI 参数），
/// 严禁误伤用户正常打开的 Chrome / Firefox / Safari / Chromium / IDE。
public enum AutomatedAppPolicy {
    private static let exactBundleIDs: Set<String> = [
        "com.google.chrome.for.testing",
        "com.microsoft.edgemac.for.testing",
        "org.mozilla.firefox.for.testing",
        "com.google.chrome.headless",
        "org.chromium.headless",
        "org.webkit.playwright",
    ]

    private static let bundleIDSubstrings: [String] = [
        "playwright",
        "puppeteer",
        "chromedriver",
        "geckodriver",
        "webdriver",
        "headless-shell",
        "headless_shell",
    ]

    private static let bundlePathFragments: [String] = [
        "/ms-playwright/",
        "/playwright/",
        "/.cache/puppeteer/",
        "/puppeteer/",
        "/.cache/selenium/",
        "/selenium/",
        "/chrome-headless-shell",
        "/chromium_headless_shell",
        "/node_modules/",
        "google chrome for testing.app",
    ]

    /// 仅靠 bundleID 与 `.app` 磁盘路径即可判定的专用测试/自动化浏览器。
    public static func isAutomatedBundle(bundleID: String?, bundlePath: String?) -> Bool {
        if let rawID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            let lower = rawID.lowercased()
            if exactBundleIDs.contains(lower) || lower.hasSuffix(".for.testing") {
                return true
            }
            if bundleIDSubstrings.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        if let rawPath = bundlePath, !rawPath.isEmpty {
            let lowerPath = rawPath.lowercased()
            if bundlePathFragments.contains(where: { lowerPath.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// 通过进程 CLI 参数（`argv[1...]`）识别由 Agent / Playwright / Puppeteer / Selenium 启动的无头或自动化实例。
    public static func hasAutomatedArguments(_ arguments: [String]) -> Bool {
        guard arguments.count > 1 else { return false }
        for raw in arguments.dropFirst() {
            let arg = raw.lowercased()
            if arg == "--headless"
                || arg.hasPrefix("--headless=")
                || arg == "-headless"
                || arg == "--enable-automation"
                || arg == "--remote-debugging-pipe"
                || arg == "--marionette"
                || arg == "--test-type=webdriver" {
                return true
            }
        }
        return false
    }

    public static func isAutomated(bundleID: String?, bundlePath: String?, arguments: [String]) -> Bool {
        isAutomatedBundle(bundleID: bundleID, bundlePath: bundlePath)
            || hasAutomatedArguments(arguments)
    }
}
