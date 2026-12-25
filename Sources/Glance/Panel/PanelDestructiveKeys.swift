import AppKit
import GlanceCore
import SwiftUI

// MARK: - T12 破坏性键盘操作(CONTEXT.md「破坏性键盘操作」:有键无钮)
//
// ⚠️ 2026-10-16 从 PanelController.swift 平移而来(重构清单第 9 条 ✓):
//   **纯代码搬移,零行为变化** ✓ —— 同类 extension,同一层(Panel ✓)架构检查不变 ✓
//   可访问性:块内原 `private` 成员改为内部(同模块 ✓,见各处标注 ✓)

extension PanelController {
    // MARK: - T12 破坏性键盘操作(CONTEXT.md「破坏性键盘操作」:有键无钮)

    /// 名字是历史(最早只有退出/关窗/最小化):它实际管的是「面板里**直接对窗或 App 生效**的动作」。
    /// 后来进来的 zoom / fullscreen / hide 都**不改列表语义**,只是窗或 App 的状态变了 ——
    /// 所以它们统一走这条"动作 → 重枚举 → 留在原地"的路(Snapshotter.prune 只剪被处决的那扇)。
    enum DestructiveOp { case quit, close, minimize, zoom, fullscreen, hide }

    /// 红绿灯按钮入口(T14):wid 反查组内位置后,走破坏性操作同一闸
    func closeWindowClicked(_ wid: CGWindowID) { trafficOp(wid, .close) }
    func minimizeWindowClicked(_ wid: CGWindowID) { trafficOp(wid, .minimize) }
    func zoomWindowClicked(_ wid: CGWindowID) { trafficOp(wid, .zoom) }

    /// 跨屏送整组时取面板当前选中的 App 组与可见窗快照；非普通环（如启动环）/自身/无可见窗时返回 nil。
    func selectedAppGroupForScreenMove() -> (pid: pid_t, appName: String, windows: [WindowRecord], screen: NSScreen)? {
        guard isVisible, !entrySelected, groups.indices.contains(appIndex), let screen = contextScreen else {
            return nil
        }
        let g = groups[appIndex]
        guard g.pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let visible = g.windows.filter { !$0.isMinimized && $0.bounds.width > 1 && $0.bounds.height > 1 }
        guard !visible.isEmpty else { return nil }
        return (pid: g.pid, appName: g.appName, windows: visible, screen: screen)
    }

    /// 整组送屏派发后立即乐观移除已搬走的窗口（整组搬空则摘掉该组，与 ⌘Q 同款平滑收窄），并失效多屏热缓存。
    func applyOptimisticAppGroupMoved(pid: pid_t, movedWIDs: Set<CGWindowID>) {
        invalidateWarmScreenCaches()
        guard isVisible, !movedWIDs.isEmpty else { return }
        var next: [AppGroup] = []
        var removedGroup: (index: Int, group: AppGroup)?
        for (index, group) in groups.enumerated() {
            guard group.pid == pid else { next.append(group); continue }
            let remaining = group.windows.filter { !movedWIDs.contains($0.wid) }
            if !remaining.isEmpty {
                next.append(AppGroup(pid: group.pid, appName: group.appName,
                                     bundleID: group.bundleID, windows: remaining))
            } else {
                removedGroup = (index: index, group: group)
            }
        }
        let before = groups.reduce(0) { $0 + $1.windows.count }
        let after = next.reduce(0) { $0 + $1.windows.count }
        guard next.count != groups.count || after != before else { return }
        purgedWIDs.formUnion(movedWIDs)
        if let removed = removedGroup, next.count < groups.count, !next.isEmpty {
            let wasSelected = (removed.index == appIndex && !entrySelected)
            let removedMark = mark(for: removed.group.pid)
            applyList(next, keepPID: nil, keepWin: 0, forceReshoot: false, resizeWindow: false)
            startExitingRingSlot(for: removed.group, removedIndex: removed.index,
                                 wasSelected: wasSelected, mark: removedMark)
        } else {
            applyList(next, keepPID: nil, keepWin: 0, forceReshoot: false, resizeWindow: false)
        }
    }

    /// 整组送屏落地后失效热缓存；延迟释放 `purgedWIDs` 并若面板仍可见则异步重枚举对账。
    func reconcileAfterScreenMove(movedWIDs: Set<CGWindowID> = []) {
        invalidateWarmScreenCaches()
        guard isVisible else {
            purgedWIDs.subtract(movedWIDs)
            return
        }
        if !movedWIDs.isEmpty {
            let generation = beginGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.beginGeneration == generation else { return }
                self.purgedWIDs.subtract(movedWIDs)
            }
        }
        refreshAfterAction(delay: 0.15, resizeWindow: false)
    }

    /// **乐观本地摘除** —— 这一条是病例逼出来的,别删:
    ///
    /// 病例(2026-09-14,用户报 H):"隐藏之后 App 还在 Switcher 栏上,松开 ⌥ 就把选中那个又唤起来了"。
    /// 根因不在 H 的语义,而在**时间**:`NSRunningApplication.hide()` / AX 的关闭、最小化都是
    /// **异步**的(隐藏与最小化都有 0.2–0.3s 动画,App 忙时更久),而 `refreshAfterAction()` 只等 0.18s
    /// 重新枚举 —— 那一瞬间系统里那扇窗**还看得见**,分组没变、选中还停在它上面,
    /// 于是松开 ⌥ 走 SLPS 前置,又把刚隐藏的 App 唤起来了(它只是"被隐藏",并没有消失)。
    ///
    /// 所以:发完动作**立刻**按我们已知的结果改本地列表(面板当帧就对上,选中当场被钳走),
    /// 真数据 0.18s 后再来核对。**只摘确定的**:zoom/fullscreen 不摘 ——
    /// 全屏是进出 Space(进入会离开本列表,退出又会回来),猜错方向反而会把窗摘没了。
    private func optimisticRemoval(_ op: DestructiveOp, in g: AppGroup, resizeWindow: Bool = true) {
        // 注意 H **不走这里**(见 .hide:它只清窗、不摘组)
        var next: [AppGroup] = []
        for group in groups {
            guard group.pid == g.pid else { next.append(group); continue }
            switch op {
            case .quit:
                continue // 整组离开:App 真的没了
            case .hide:
                continue // 理论到不了(H 自己处理),留着只为穷尽枚举
            case .close, .minimize:
                // 关掉 / 最小化的那扇窗离开列表(最小化窗我们本来就不列)。
                // ★ 组空了**不再摘组**(2026-09-20 用户:「cmd w 只是关闭窗口,不需要从环里
                //   杀掉」):进程还在 = 无窗应用(T15),原地保留、只清窗卡 —— 与 H 的
                //   "位置不变,只是窗口消失"同一语义。App 若因关末窗自动退出,下一次
                //   重枚举自然摘它(进程不在了)
                let keep = group.windows.enumerated().filter { $0.offset != winIndex }.map(\.element)
                if !keep.isEmpty {
                    next.append(AppGroup(pid: group.pid, appName: group.appName,
                                         bundleID: group.bundleID, windows: keep))
                } else if NSRunningApplication(processIdentifier: group.pid)?.isTerminated == false {
                    next.append(AppGroup(pid: group.pid, appName: group.appName,
                                         bundleID: group.bundleID, windows: []))
                }
            case .zoom, .fullscreen:
                next.append(group) // 不摘(见上面的理由),等核对
            }
        }
        let before = groups.reduce(0) { $0 + $1.windows.count }
        let after = next.reduce(0) { $0 + $1.windows.count }
        guard next.count != groups.count || after != before else { return } // zoom/fullscreen:没摘,不必走这一趟
        trace("[T12] 本地先摘: \(groups.count) 个 App / \(before) 窗 → "
              + "\(next.count) 个 App / \(after) 窗")
        // 乐观摘除直接落本地列表，不走 `applyRefreshed`（跳过主线程同步 `reconcileMinimizedMarks` AX IPC、
        // 冗余 MRU 重排与强制重拍；真实系统对账交给 0.18s 后的异步 `refreshAfterAction` ✓）
        if op == .quit, next.count < groups.count, !next.isEmpty,
           let removedIndex = groups.firstIndex(where: { $0.pid == g.pid }) {
            let wasSelected = (removedIndex == appIndex && !entrySelected)
            let removedMark = mark(for: g.pid)
            applyList(next, keepPID: nil, keepWin: winIndex, forceReshoot: false, resizeWindow: resizeWindow)
            startExitingRingSlot(for: g, removedIndex: removedIndex,
                                 wasSelected: wasSelected, mark: removedMark)
        } else {
            applyList(next, keepPID: nil, keepWin: winIndex, forceReshoot: false, resizeWindow: resizeWindow)
        }
    }

    private func trafficOp(_ wid: CGWindowID, _ op: DestructiveOp) {
        for (ai, g) in groups.enumerated() {
            guard let wi = g.windows.firstIndex(where: { $0.wid == wid }) else { continue }
            appIndex = ai
            winIndex = wi
            destructive(op)
            return
        }
    }

    /// 处决类操作(Q/W/M 与红绿灯共走这里)。
    ///
    /// 2026-09-14 用户改判:处决之后**留在原地**。原语义是"处决三段 = 本轮事务死透"
    /// (避免"走了还是只关窗"的歧义),但实际用起来:关一扇窗、最小化一扇窗之后往往还想接着动
    /// 别的窗 —— 面板一消失,每动一次就要重新 ⌘Tab 开一局。现在动作做完就重枚举刷新,面板不散。
    func destructive(_ op: DestructiveOp) {
        // 第二段：仅支持对后台无窗运行进程执行 ⌘Q 退出；未启动应用与其他处决操作静默忽略
        if entrySelected {
            guard op == .quit,
                  let li = launchIndex,
                  launchables.indices.contains(li) else { return }
            let app = launchables[li]
            guard let pid = app.runningPID,
                  pid != ProcessInfo.processInfo.processIdentifier else { return }
            glog("[T12] 第二段退出后台无窗应用: \(app.name)(pid=\(pid))")
            quitPIDs.insert(pid)
            launchables.remove(at: li)
            WindowFocuser.quitApp(pid: pid)
            if launchables.isEmpty {
                if !groups.isEmpty {
                    setSegment(false, travel: .direct, launchIndex: nil)
                } else {
                    dismiss(reason: "第二段无窗应用已全部退出")
                }
            } else {
                launchIndex = min(li, launchables.count - 1)
            }
            return
        }
        guard groups.indices.contains(appIndex) else { return }
        let g = groups[appIndex]
        // **自保**(2026-09-18 用户裁定):Q(退出)与 H(隐藏)对 Glance 本体 = **按了没反应**。
        // 杀了切换器当场陪葬;H 更糟 —— LSUIElement 没有 Dock 图标,藏了就无处可捞。
        // 不弹提示不说话(v2 裁定:「应该是 cmd q 按了没反应而已」),日志记一笔即可
        if (op == .quit || op == .hide), g.pid == ProcessInfo.processInfo.processIdentifier {
            glog("[T12] 自保:\(g.appName) 不接受 \(op == .quit ? "Q(退出)" : "H(隐藏)"),静默忽略")
            return
        }
        switch op {
        case .quit:
            glog("[T12] 退出应用: \(g.appName)")
            FrameProbe.lastHoverMark = CACurrentMediaTime()
            quitPIDs.insert(g.pid) // 先记后杀:0.18s 后那次重枚举不许把它捞回来(见 quitPIDs 的病例)
            // ★ 立即摘组(不再"留空位再补"):留位那版实测读起来是
            //   「App 已经没了 → 等一下 → 环才变形」,中间那段空档用户直接点了出来
            //   (「到环缩短动效有个间隔,间隔有点长了,杀掉 app 消失同步去变形」)。
            //   ⇒ 退出与变形**同一拍**:摘组 + `resizeWindow: false`(窗框不动 ⇒ 玻璃与退场槽
            //     由同一根弹簧同步收窄 ✓ 不碰 AppKit 的窗口 resize ✓)
            optimisticRemoval(op, in: g, resizeWindow: false)
            let targetPID = g.pid
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                WindowFocuser.quitApp(pid: targetPID)
            }
            refreshAfterAction()
            verifyQuit(pid: g.pid, name: g.appName, group: g, restoreAt: appIndex) // 0.9s 后问进程:真死了没?
        case .close:
            guard g.windows.indices.contains(winIndex) else { return }
            let w = g.windows[winIndex]
            let isLastWindow = g.windows.count <= 1
            let shouldFoldWindowless = isLastWindow
                && g.pid != ProcessInfo.processInfo.processIdentifier
                && Keys.windowlessDisplayMode != .mainRing
            glog("[T12] 关闭窗口: \(g.appName) — \(w.title)")
            // 动效 A：在乐观摘窗之前立即捕获被关窗口的退场快照（向底部图标吸回）
            scheduleCloseEcho(for: g, windowIndex: winIndex)
            if isLastWindow, !closingCardEchoes.isEmpty {
                // 1→0 时在乐观摘窗前就冻结托盘窗框并锁定可见守卫，
                // 确保 optimisticRemoval → applyList → updatePreview 首帧不会把托盘 alpha 置 0 闪黑 1 帧
                holdTrayFrame(seconds: PanelMotion.closeTuckCleanupDelay)
                holdClosingEchoTrayVisible()
            }
            // 动效 B：底部图标原地全彩承接微弹
            triggerCloseBounce(for: g.pid)
            // 先记账并当帧乐观更新 UI，再把 AX 关闭派到后台 `.userInteractive` 队列，按下 ⌘W 0ms 响应 ✓
            // （若目标 App 弹「是否保存」拒绝关闭，`verifyPurged` 0.9s 后照常复核放回）
            purgedWIDs.insert(w.wid) // 先记后摘:复核之前不许它"诈尸"回来
            suppressEchoClearDuringInternalListUpdate = true
            optimisticRemoval(op, in: g, resizeWindow: false)
            suppressEchoClearDuringInternalListUpdate = false
            WindowFocuser.close(window: w)
            verifyPurged(wid: w.wid, name: g.appName, group: g)
            refreshAfterAction()
            // 动效 C：关掉最后一扇窗且处于「移至第二段 / 完全隐藏」模式时，两拍收槽：
            //   · 第 1 拍（0.00–0.13s）：先播预览卡吸回图标 + 图标轻压承接
            //   · 第 2 拍（+0.13s，或仅剩 1 个 App 需直接收起时 +0.18s）：翻入背面收槽 / 插入第二段头部 / 优雅收起
            if shouldFoldWindowless {
                let delay = (groups.count <= 1)
                    ? PanelMotion.closeDismissDelay
                    : PanelMotion.closeFoldDelay
                let generation = beginGeneration
                let pid = g.pid
                let wid = w.wid
                cancelPendingCloseFolds(forPID: pid)
                let foldWork = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.closeFoldWorks.removeValue(forKey: wid)
                    self.closeFoldPIDByWID.removeValue(forKey: wid)
                    guard self.beginGeneration == generation,
                          self.isVisible,
                          !self.quitPIDs.contains(pid),
                          Keys.windowlessDisplayMode != .mainRing,
                          NSRunningApplication(processIdentifier: pid)?.isTerminated == false,
                          let liveIndex = self.groups.firstIndex(where: { $0.pid == pid }) else { return }
                    let live = self.groups[liveIndex]
                    guard live.windows.isEmpty else { return }
                    let currentMode = Keys.windowlessDisplayMode
                    if currentMode == .secondSegment {
                        self.insertWindowlessIntoLaunchables(live)
                    }
                    if self.groups.count > 1 {
                        let wasSelected = (liveIndex == self.appIndex && !self.entrySelected)
                        let removedMark = self.mark(for: live.pid)
                        var next = self.groups
                        next.remove(at: liveIndex)
                        self.suppressEchoClearDuringInternalListUpdate = true
                        self.applyList(next, keepPID: nil, keepWin: self.winIndex,
                                       forceReshoot: false, resizeWindow: false)
                        self.suppressEchoClearDuringInternalListUpdate = false
                        if self.expandedCount > 0 && !self.entrySelected {
                            self.releaseClosingEchoTrayHold(hideIfEmpty: false)
                        }
                        self.startExitingRingSlot(for: live, removedIndex: liveIndex,
                                                  wasSelected: wasSelected, mark: removedMark,
                                                  kind: .foldToBack)
                        glog("[T12] 末窗已关闭(\(currentMode == .secondSegment ? "移至第二段头部" : "完全隐藏")): \(live.appName) → 向后翻入背面收槽")
                    } else if currentMode == .secondSegment, !self.launchables.isEmpty {
                        self.groups = []
                        self.setSegment(true, travel: .direct, launchIndex: 0)
                        glog("[T12] 主环末个 App 关末窗: \(live.appName) → 顺滑翻入第二段")
                    } else {
                        self.dismiss(reason: "末窗已关闭")
                    }
                }
                closeFoldWorks[wid] = foldWork
                closeFoldPIDByWID[wid] = pid
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: foldWork)
            }
            // ★★ 2026-10-27 / 2026-12-04:
            //   末窗关闭后若进程随之退出，优先由 `NSWorkspace.didTerminateApplicationNotification`
            //   → `handleObservedAppTermination(pid:)` 0ms 即时触发与 ⌘Q 同款的平滑收窄；
            //   `probeQuit` 保留为兜底轮询，防止极端情况下系统通知晚到/漏发 ✓
            if isLastWindow, g.pid != ProcessInfo.processInfo.processIdentifier {
                let generation = beginGeneration
                let pid = g.pid, name = g.appName
                func probeQuit(_ attempt: Int) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                        guard let self, self.beginGeneration == generation, self.isVisible else { return }
                        guard !self.quitPIDs.contains(pid) else { return }
                        let dead = (NSRunningApplication(processIdentifier: pid)?.isTerminated ?? true)
                        if dead {
                            self.cancelPendingCloseFolds(forPID: pid)
                            if self.removeWindowlessFromLaunchables(pid: pid) {
                                self.quitPIDs.insert(pid)
                                glog("[T12] 末窗关闭后进程已退出(兜底): \(name) → 从第二段清除(第 \(attempt) 次探测, \(attempt * 80)ms)")
                                if self.entrySelected {
                                    if self.launchables.isEmpty {
                                        if !self.groups.isEmpty {
                                            self.setSegment(false, travel: .direct, launchIndex: nil)
                                        } else {
                                            self.dismiss(reason: "第二段无窗应用已全部退出")
                                        }
                                    } else if let li = self.launchIndex {
                                        self.launchIndex = min(li, self.launchables.count - 1)
                                    }
                                }
                                return
                            }
                            guard let live = self.groups.first(where: { $0.pid == pid }) else { return }
                            glog("[T12] 末窗关闭后进程已退出(⌘W = 退出兜底): \(name) → 按退出收窄(第 \(attempt) 次探测, \(attempt * 80)ms)")
                            self.quitPIDs.insert(pid)
                            self.optimisticRemoval(.quit, in: live, resizeWindow: false)
                            self.refreshAfterAction(delay: 0.22)
                        } else if attempt < 18 {          // ≈1.5s
                            probeQuit(attempt + 1)
                        }
                    }
                }
                probeQuit(1)
            }
        case .minimize:
            guard g.windows.indices.contains(winIndex) else { return }
            let w = g.windows[winIndex]
            guard !w.isMinimized else { return }
            glog("[T12] 最小化: \(g.appName) — \(w.title)")
            // ★★ **先记后做**(与 purgedWIDs/quitPIDs 同一套 ✓)——
            //    用户 2026-09-22:「遗照灰的渲染有点延迟. 是在确认窗口真的缩小了吗」
            //    ⇒ 改成乐观:图**当帧**就变灰 ✓;AX 被拒了再回滚 ✓(不许留假状态 ✓)
            minimizedWIDs[w.wid] = g.pid      // 常驻:环上的"已收纳"记号 ✓
            sessionMinimizedPIDs.insert(g.pid) // 本局:松开时不许唤醒它 ✓
            marksRevision &+= 1               // ⇒ 当帧重绘(不等 AX ✓)
            glog("[记号] 记下已收纳(先记后做):窗 \(w.wid) @ \(g.appName)")

            if Keys.includeMinimized {
                // ★ 开启「显示最小化窗口」：不删除再补回（避免闪没又蹦出），
                //   - 若该窗后面还有未最小化（可见）的窗口：将其标记 `isMinimized = true` 并挪到本组尾部，
                //     由 `ForEach(..., id: \.wid)` + 排序弹簧平滑滑到队尾；
                //   - 若该窗已经是最后一个可见窗（它后面的窗口全都是已最小化窗，或本组仅此 1 窗）：
                //     **保持原位不动**，仅原地将样式变为 `isMinimized = true`（不移除再追加、不改变顺序、不触发跳跃）✓。
                optimisticMinimizedWIDs.insert(w.wid)
                let savedGroups = groups
                let savedWin = winIndex
                let minRecord = WindowRecord(wid: w.wid, pid: w.pid, ownerName: w.ownerName,
                                             title: w.title, bounds: w.bounds, isMinimized: true)
                let hasVisibleAfter = g.windows[(winIndex + 1)...].contains { !$0.isMinimized }
                var reordered = g.windows
                if hasVisibleAfter {
                    reordered.remove(at: winIndex)
                    reordered.append(minRecord)
                } else {
                    reordered[winIndex] = minRecord
                }
                var next = groups
                if let gi = next.firstIndex(where: { $0.pid == g.pid }) {
                    let old = next[gi]
                    next[gi] = AppGroup(pid: old.pid, appName: old.appName,
                                        bundleID: old.bundleID, windows: reordered)
                }
                let visibleCount = reordered.filter { !$0.isMinimized }.count
                let nextWin = visibleCount > 0 ? min(winIndex, visibleCount - 1) : winIndex
                applyList(next, keepPID: g.pid, keepWin: nextWin, forceReshoot: false, resizeWindow: false)

                let accepted = WindowFocuser.minimize(window: w)
                if !accepted {
                    minimizedWIDs.removeValue(forKey: w.wid)
                    sessionMinimizedPIDs.remove(g.pid)
                    optimisticMinimizedWIDs.remove(w.wid)
                    marksRevision &+= 1
                    glog("[记号] 回滚已收纳(原地挪尾):窗 \(w.wid) 最小化未被受理")
                    applyList(savedGroups, keepPID: g.pid, keepWin: savedWin, forceReshoot: false, resizeWindow: false)
                    return
                }
                let wid = w.wid
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    self?.optimisticMinimizedWIDs.remove(wid)
                }
                refreshAfterAction()
                return
            }

            purgedWIDs.insert(w.wid)          // 先记后摘:复核之前不许它"诈尸"回来
            let accepted = WindowFocuser.minimize(window: w)
            if !accepted {
                // 系统没受理(取不到 AX 窗 / 被拒)⇒ **把乐观记的账全撤掉** ✓ 不许留假灰 ✗
                minimizedWIDs.removeValue(forKey: w.wid)
                sessionMinimizedPIDs.remove(g.pid)
                purgedWIDs.remove(w.wid)   // 窗还在屏幕上 ⇒ 别让"复核期"把它按掉 ✗(0.18s 后它会自己回来 ✓)
                marksRevision &+= 1
                glog("[记号] 回滚已收纳:窗 \(w.wid) 最小化未被受理")
            }
            verifyPurged(wid: w.wid, name: g.appName, group: g)
            optimisticRemoval(op, in: g)
            refreshAfterAction()
        case .fullscreen:
            guard g.windows.indices.contains(winIndex) else { return }
            let w = g.windows[winIndex]
            glog("[T29] 全屏切换(F): \(g.appName) — \(w.title)")
            WindowFocuser.toggleFullscreen(window: w)
            // 全屏会**进出独立 Space**:窗可能整扇离开当前语境屏 → 必须重枚举(与 Z 不同)
            refreshAfterAction()
        case .hide:
            let ok = WindowFocuser.hideApp(pid: g.pid)
            hiddenPIDs.insert(g.pid)
            glog("[T29] 隐藏 App(H): \(g.appName) → hide()=\(ok ? "已受理" : "被拒绝")")
            // **不摘组**:图标留在原位,只把它的窗清空 —— 用户实报的首版做法(摘整组)会让整条栏
            // 重排两次("乱跳"),而他期望的是"位置不变,只是窗口消失了"。
            // 系统那边隐藏完之前,枚举仍会报出它的窗,所以 hiddenPIDs 还要压住这一段(见 mergeRefreshed)
            var next = groups
            if let i = next.firstIndex(where: { $0.pid == g.pid }) {
                let keep = next[i]
                next[i] = AppGroup(pid: keep.pid, appName: keep.appName,
                                   bundleID: keep.bundleID, windows: [])
            }
            applyList(next, keepPID: g.pid, keepWin: 0)
            refreshAfterAction()
        case .zoom:
            guard g.windows.indices.contains(winIndex) else { return }
            let w = g.windows[winIndex]
            print("[T12] 缩放(Z): \(g.appName) — \(w.title)")
            WindowFocuser.zoom(window: w)
            // 缩放不改列表:窗还在同一格,只是尺寸剧变 —— 不重枚举,面板继续陪
        }
    }

    /// 退出的**复核**(2026-09-17 初版"放回被拒者"的语义已被 09-18 三修取代 ——
    /// 终案「Q 过的本局不回」与完整三轮弯路记录见函数体内的注释):
    /// 0.9s 后问一次进程死活,只打日志、不再放回;`quitPIDs` 压住本局直到散场。
    ///
    /// 关窗/最小化的**复核**(2026-09-17,与 `verifyQuit` 成对但语义**不同**——
    /// 关窗没有"慢死"问题:窗关就是关,`optionOnScreenOnly` 里报的窗就是真还在的窗;
    /// App 的确认框(modal alert)根本关不掉,摘了会变成"消失又回来"的来回跳。
    /// 0.9s 后重枚举一次:真没了 ⇒ 摘除成立;还在 ⇒ 撤回(放回**原位**,并且保持选中)。
    private func verifyPurged(wid: CGWindowID, name: String, group: AppGroup) {
        let generation = beginGeneration
        let restoreAt = appIndex
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.beginGeneration == generation else { return }
            guard self.purgedWIDs.contains(wid) else { return }
            self.purgedWIDs.remove(wid)   // 复核这次之后,真相由系统说了算
            guard self.isVisible, let screen = self.contextScreen else { return }
            Task.detached(priority: .userInitiated) {
                let raw = WindowEnumerator.rawGroups(on: screen)
                await MainActor.run {
                    guard self.isVisible, self.beginGeneration == generation else { return }
                    let stillThere = raw.contains { $0.windows.contains { $0.wid == wid } }
                    if stillThere {
                        glog("[T12] 关闭被拒(窗还在): \(name) → 放回列表")
                        self.cancelPendingCloseFolds(wid: wid)
                        self.clearClosingCardEchoes(wid: wid)
                        self.removeWindowlessFromLaunchables(pid: group.pid)
                        self.exitingRingSlots.removeAll { $0.pid == group.pid }
                        var next = self.groups
                        if !next.contains(where: { $0.pid == group.pid }) {
                            let wasEmptyAndInLaunch = next.isEmpty && self.entrySelected
                            next.insert(group, at: min(max(0, restoreAt), next.count))
                            if wasEmptyAndInLaunch {
                                self.entrySelected = false
                                self.launchIndex = nil
                                self.ringFlipTarget = false
                                self.ringWidthBlend = 0
                            }
                            self.applyList(next, keepPID: group.pid, keepWin: 0)
                        } else {
                            self.applyRefreshed(raw, keepPID: group.pid, keepWin: 0)
                        }
                    }
                }
            }
        }
    }

    private func verifyQuit(pid: pid_t, name: String, group: AppGroup, restoreAt index: Int) {
        // ★ 2026-09-18 三修(用户拍板「**Q 过的本局不回**」)—— 三轮修到这里才对,把两条弯路记全:
        //   · 一修(quitPIDs,09-17)治了"尾部复活" ✓,但放回逻辑还在;
        //   · 二修(「有窗才放回」,今天上午)被 zoom 实锤误伤 —— 日志:`[510178ms] 退出被拒(窗还在)
        //     → 放回列表` + `[T5] 预截 要拍 1 窗`(连它那扇正在关的窗的图都拍到了)。
        //     **正在关闭动画里的窗**与**确认框**在单一时点的窗口表里长得一模一样,
        //     任何固定时限的复核都是在赌 zoom 们窗消失的时机 —— 赌输一次症状就回来一次。
        //   · 终案语义(用户裁定):**面板反映用户的意图,屏幕反映现实** ——
        //     Q 过的 App 本局绝不自动放回;真被拒的确认框用户在屏幕上自己看得见,
        //     新一局 begin 重枚举,真相自然恢复。zoom 窗拖 1s 还是 10s 都不再有变量。
        //   (放回逻辑随二修撤销;`group`/`index` 参数保留以免动调用方,已无用处。)
        //
        // ★★ 2026-11-14 四修(用户:「原生 switcher 的 Q 对 IDEA 这种带确认框的,会**直接唤起那个 APP**,
        //   比我们做得好」)—— 三修语义里"弹窗由用户处理"有个洞:确认框自己只会 orderFront,
        //   **不会把后台 App 激活到前台** ⇒ 面板散场后,确认框孤零零落在别的窗底下,用户要自己去找 ✗
        //   ⇒ 学原生:探测到"进程还活着且窗还在"= 被确认框拦下 ⇒ **把 App 直接唤起到前台**,
        //     确认框落在视野正中,由用户当场决定 ✓;面板若还开着,一并散场(注意力交给确认框)。
        //   探测节奏从 0.9s 一问改 0.45s 首探 + 0.8s 复探:确认框出得快(IDEA <0.5s),问晚了白等;
        //   复探兼收"慢死"App(首探时窗已空、还没死透的那类)。
        //   ⚠️ 已知代价:纯"退出慢"(无确认框)的 App 也会被误判唤起 —— 它反正马上要死,
        //     前台闪一下就没了;原生 switcher 同款行为,接受 ✓
        //   「Q 过的本局不回」**不变**:环不恢复它;用户取消确认框的话,下一局 begin 以真实状态为准 ✓
        let generation = beginGeneration
        func probe(at delay: Double, attempt: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.beginGeneration == generation else { return }
                let app = NSRunningApplication(processIdentifier: pid)
                guard app != nil, app?.isTerminated == false else {
                    glog("[T12] 退出完成: \(name)")
                    self.quitPIDs.remove(pid) // 死透了;撤掉只是账面干净(下一局 begin 反正会清)
                    return
                }
                // 还活着:本局绝不放回。再问一句窗口表,把"正在死"与"疑似被拒"在日志里分清 ——
                // 今天的误伤就是靠这一行定位的,复盘时对得上账
                guard let screen = self.contextScreen else { return }
                Task.detached(priority: .userInitiated) {
                    let raw = WindowEnumerator.rawGroups(on: screen)
                    await MainActor.run {
                        guard self.beginGeneration == generation else { return }
                        let windows = raw.first { $0.pid == pid }?.windows ?? []
                        if windows.isEmpty {
                            glog("[T12] 退出中(进程在、窗已空): \(name) → 本局不放回")
                            if attempt == 1 { probe(at: 0.8, attempt: 2) }  // 慢死型:再问一次
                            // quitPIDs **故意不撤**:本局后续任何重枚举都不许它回来(「Q 过的本局不回」)
                        } else {
                            // 被拦下了(确认框/拒绝退出):唤起 App,确认框交给用户(原生 Q 同款 ✓)
                            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                            if front != pid {
                                glog("[T12] 退出被拦下(窗还在,确认框): \(name) → 唤起 App 交给用户")
                                WindowFocuser.activateApp(pid: pid)
                            } else {
                                glog("[T12] 退出被拦下(窗还在,确认框): \(name) → 已在前台,弹窗就地处理")
                            }
                            if self.isVisible { self.dismiss(reason: "退出被确认框拦下,唤起 App 处理") }
                            // quitPIDs **故意不撤**(「Q 过的本局不回」不变 ✓):用户取消的话,
                            // 下一局 begin 以真实状态为准 —— 环里它自然回来 ✓
                        }
                    }
                }
            }
        }
        probe(at: 0.45, attempt: 1)
    }

    /// 面板可见期间收到系统 `didTerminateApplicationNotification`：
    /// 例如 ⌘W 关掉最后一个窗口触发 App 退出，0ms 立即走与 ⌘Q 同款的平滑收窄，不再干等 80ms 轮询 ✓
    func handleObservedAppTermination(pid: pid_t) {
        guard isVisible else { return }
        cancelPendingCloseFolds(forPID: pid)
        if removeWindowlessFromLaunchables(pid: pid) {
            quitPIDs.insert(pid)
            glog("[T12] 系统退出通知 ⇒ 从第二段清除已退出无窗应用(pid=\(pid))")
            if entrySelected {
                if launchables.isEmpty {
                    if !groups.isEmpty {
                        setSegment(false, travel: .direct, launchIndex: nil)
                    } else {
                        dismiss(reason: "第二段无窗应用已全部退出")
                    }
                } else if let li = launchIndex {
                    launchIndex = min(li, launchables.count - 1)
                }
            }
            return
        }
        guard !quitPIDs.contains(pid) else { return }
        guard let live = groups.first(where: { $0.pid == pid }) else { return }
        glog("[T12] 系统退出通知 ⇒ 0ms 平滑收窄: \(live.appName)(pid=\(pid))")
        quitPIDs.insert(pid)
        optimisticRemoval(.quit, in: live, resizeWindow: false)
        refreshAfterAction(delay: 0.22)
    }

    /// 处决后的就地刷新:重枚举 + **尽量保住原来的选中**(按 pid 认 App,窗位夹紧)。
    ///
    /// 为什么要延迟一下:AX 的关闭/最小化是**异步生效**的,立刻枚举会把刚处决的那扇窗
    /// 又枚举回来(于是它在面板里"诈尸"一下再消失)。
    /// ★ 2026-12-09：默认 `forceReshoot: false`、`resizeWindow: false` ——
    ///   不在 180ms 动画中途硬切 `panel.setFrame` 砍断 260ms 收窄弹簧，也不抢着全量重拍已有缓存图；
    ///   若列表意外变长超出窗框，`applyList` 会自动扩窗兜底，缩窄留到下一局开局落位 ✓
    private func refreshAfterAction(delay: TimeInterval = 0.18, resizeWindow: Bool = false) {
        guard let screen = contextScreen else { return }
        let generation = beginGeneration
        let fallbackPID = groups.indices.contains(appIndex) ? groups[appIndex].pid : nil
        let fallbackWin = winIndex
        refreshAfterActionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible, self.beginGeneration == generation else { return }
            self.refreshAfterActionWork = nil
            let minimizedPIDs = Set(self.minimizedWIDs.values)
            Task.detached(priority: .userInitiated) {
                let raw = WindowEnumerator.rawGroups(on: screen)
                var axTucked: [pid_t: Bool?] = [:]
                for pid in minimizedPIDs {
                    axTucked[pid] = WindowFocuser.hasMinimizedWindow(ofPID: pid)
                }
                let precomputedAX = axTucked
                await MainActor.run {
                    guard self.isVisible, self.beginGeneration == generation else { return }
                    // 异步枚举期间用户可能已经挪动了 hover/Tab 选中，优先保住当下选中而非旧快照 ✓
                    let currentPID = self.groups.indices.contains(self.appIndex) ? self.groups[self.appIndex].pid : fallbackPID
                    let currentWin = self.groups.indices.contains(self.appIndex) ? self.winIndex : fallbackWin
                    self.applyRefreshed(raw, keepPID: currentPID, keepWin: currentWin,
                                        forceReshoot: false, resizeWindow: resizeWindow,
                                        precomputedAX: precomputedAX)
                }
            }
        }
        refreshAfterActionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// "已收纳"记号的自愈(每次重枚举后跑一遍,很便宜 ✓):
    ///   · 那扇窗**回到屏幕上了**(从 Dock 点回来 / 别的路还原了)⇒ 它不再"在 Dock 里" ⇒ 剪掉 ✓
    ///   · 它的 App 已经不在了 ⇒ 剪掉 ✓(wid 会被系统复用,必须靠 pid 判断,不能只认 wid ✓)
    /// 隐藏标记同理:现读 `isHidden` ⇒ 只有"还藏着"的才留 ✓
    func reconcileMinimizedMarks(_ raw: [AppGroup], precomputedAX: [pid_t: Bool?]? = nil) {
        let before = minimizedWIDs.count
        var onScreen = Set<CGWindowID>()
        for g in raw { for w in g.windows where !w.isMinimized { onScreen.insert(w.wid) } }
        // 优先消费后台预查结果，避免在主线程同步发 AX IPC 阻塞悬停帧率 ✓
        var axTucked: [pid_t: Bool?] = precomputedAX ?? [:]
        if precomputedAX == nil {
            for pid in Set(minimizedWIDs.values) where axTucked[pid] == nil {
                axTucked[pid] = WindowFocuser.hasMinimizedWindow(ofPID: pid)
            }
        }
        minimizedWIDs = minimizedWIDs.filter { wid, pid in
            // ⚠️ **不许拿 purgedWIDs 里的窗当"回来了"** ✗
            //    病例(2026-09-22 用户实报:「没有常驻, 只出现了一下就消失了」):
            //    缩下去之后 0.18s 那次重枚举**还会把它报回来**(本仓早就记过这个"诈尸" ✓
            //    见 purgedWIDs 的注释 ✓),我这里却当场把记号剪掉了 ✗ ⇒ 记号一闪就没 ✓
            //    ⇒ 按 purgedWIDs 的老规矩:复核期(0.9s)内**不算数** ✓
            guard !purgedWIDs.contains(wid) && !optimisticMinimizedWIDs.contains(wid) else { return true } // 复核期内:不动它 ✓
            if onScreen.contains(wid) {                                       // ① 真的回到屏上了 ✓
                glog("[记号] 摘掉已收纳:窗 \(wid) 回到屏上了")
                return false
            }
            // ② AX 说这个 App 已经一扇缩着的窗都没有了 ⇒ 记号失效 ✓
            //    ★ 这条才治得住"还原之后 window id 变了"的 App(见 hasMinimizedWindow 的注释 ✓)
            if let stillTucked = axTucked[pid], stillTucked == false {
                glog("[记号] 摘掉已收纳:App \(pid) 已经没有缩着的窗了")
                return false
            }
            return NSRunningApplication(processIdentifier: pid)?.isTerminated == false
        }
        refreshHidingMarks()
        if minimizedWIDs.count != before { marksRevision &+= 1 }   // 表变了 ⇒ 保证重绘一次 ✓
    }

    /// 重算"哪些 App 现在藏着" —— 角标 `eye.slash` 的唯一数据源 ✓
    ///
    /// ⚠️ 2026-09-22 用户问:「刚才怎么还偶然看到了一个闭眼不可见的角标…是写在哪了, 什么状态下会出现」
    ///   —— 他之所以是"偶然看到",就是因为这里**原来只在**重枚举时才算(唤起 / 我们自己动作之后)
    ///   ⇒ 面板**开着**的时候,别处把 App 藏了/放出来了,角标都要等到下一次刷才跟上 ✗
    /// ⇒ 现在多两个触发源:`NSWorkspace` 的 hide / unhide 通知(见 `observeHidingChanges`)✓
    private func refreshHidingMarks() {
        // ★★ 2026-09-22 修正:`isHidden == true` **不等于**"用户按过 ⌘H" ✗
        //   用户实报:「还是有啊, 是不是之前的状态还在, 所以有残留」⇒ 当场量了系统(只读):
        //   ```
        //   常规 App 共 14 个;其中 isHidden=true 的只有: 文枢(com.meituan.EncryptionBox)
        //   ```
        //   ⇒ 他的截图里那枚角标**不是残留** ✓ —— 是那个 App**自己**报的 hidden ✓
        //      (窗口关掉的工具类 App / 常驻辅助型,没有可见窗口时就会这样 ✗)
        //   ⇒ 上一轮我写的"口径是系统事实"是**错的** ✗ ⇒ 现在:只认**我们按过 ⌘H 的** App ✓
        //      再与系统对一次账 ⇒ "只要还是 hide 就一直有"仍然成立 ✓,但不再给局外 App 乱打 ✓
        //   代价(说清楚):用别的工具隐藏的 App(⌥⌘H"隐藏其他"等)不会有角标 ✓
        let stillHidden = hiddenPIDs.filter {
            NSRunningApplication(processIdentifier: $0)?.isHidden == true
        }
        // 自己从 Dock / 别处放回来了 ⇒ 记号的依据没了 ⇒ 顺手把这笔账也清了 ✓(自愈 ✓)
        if Set(stillHidden) != hiddenPIDs { hiddenPIDs = Set(stillHidden) }
        var hiding = Set<pid_t>()
        for g in groups where hiddenPIDs.contains(g.pid) {
            hiding.insert(g.pid)
        }
        if hiding != hidingPIDs {
            if isTraceEnabled {
                // 谁被判定成 hidden —— 2026-09-22 病例(⌘M 之后冒出"隐藏"角标 ✗)需要这行才能定案:
                // 到底是系统把"窗都收走的 App"报成了 hidden,还是别处动了它 ✓
                let names = hiding.subtracting(hidingPIDs).map {
                    NSRunningApplication(processIdentifier: $0)?.localizedName ?? "\($0)"
                }
                let gone = hidingPIDs.subtracting(hiding).map {
                    NSRunningApplication(processIdentifier: $0)?.localizedName ?? "\($0)"
                }
                if !names.isEmpty { glog("[记号] 系统报告这些 App 变成隐藏: \(names.joined(separator: " · "))") }
                if !gone.isEmpty { glog("[记号] 这些 App 不再隐藏: \(gone.joined(separator: " · "))") }
            }
            hidingPIDs = hiding
        }
    }

    /// 系统的"某个 App 被藏了 / 被放出来了"通知 ⇒ 立刻跟上(全局只装一次 ✓)
    ///
    /// 注意口径:这里认的是**系统事实**(`isHidden`),不是"我们按过 ⌘H" ✓
    /// ⇒ 别的工具 / "隐藏其他(⌥⌘H)" / App 自己藏的,都会让这枚角标出现 ✓ 这是有意的 ✓
    func observeHidingChanges() {
        guard !didObserveHiding else { return }
        didObserveHiding = true
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // `queue: .main` 是**我们的事实**,但编译器不认 ⇒ 显式说明它 ✓
                // (不写它会有三条 warning:读 isVisible / 调 refreshAfterAction 都算跨隔离 ✗
                //   —— 别用"消音"绕过:那会把真正的主线程假设藏起来 ✓)
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // 在台上就顺手重枚举一次:被藏起来的 App,它的窗**还在列表里**(枚举要到下一次
                    // 重枚举才把它们除掉)⇒ 光改角标会留下几张"已经看不见的卡" ✗
                    if self.isVisible { self.refreshAfterAction() } else { self.refreshHidingMarks() }
                }
            }
        }
    }

    /// - Parameter forceReshoot: true = 显示组强制重拍(处决等真变化);
    ///   false = 只补缺图 —— 「陈旧名单 → 新鲜枚举」那一趟用它,免得在入场那几帧里重拍已有的图
    func applyRefreshed(_ raw: [AppGroup], keepPID: pid_t?, keepWin: Int,
                        forceReshoot: Bool = true, resizeWindow: Bool = true,
                        precomputedAX: [pid_t: Bool?]? = nil) {
        // ★★ 2026-11-25:重枚举里冒出来的新 App(刚启动/刚接活的)先派后台预热 ——
        //   已命中 bundleID 二级缓存的当场 0ms 回填,其余抢在本帧之后尽快落账 ✓
        IconProvider.prewarmMissing(for: raw.map { (pid: $0.pid, bundleID: $0.bundleID) })
        reconcileMinimizedMarks(raw, precomputedAX: precomputedAX)
        let merged = mergeRefreshed(raw)
        // ★ 2026-12-15（病例：⌘Q 乐观摘除后 +180ms 对账重枚举拿到完全一致的 8 个 App，仍重写 `@Published groups` + `updatePreview` 白耗 11ms 撞上悬停）：
        //   结构完全一致且非强制重拍时直接短路，零状态重写、零托盘抖动 ✓
        if !forceReshoot, Self.groupsStructurallyEqual(groups, merged) {
            return
        }
        applyList(merged, keepPID: keepPID, keepWin: keepWin,
                  forceReshoot: forceReshoot, resizeWindow: resizeWindow)
    }

    private static func groupsStructurallyEqual(_ lhs: [AppGroup], _ rhs: [AppGroup]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            guard a.pid == b.pid,
                  a.appName == b.appName,
                  a.bundleID == b.bundleID,
                  a.windows.count == b.windows.count else { return false }
            for (wa, wb) in zip(a.windows, b.windows) {
                guard wa.wid == wb.wid,
                      wa.title == wb.title,
                      wa.isMinimized == wb.isMinimized,
                      abs(wa.bounds.minX - wb.bounds.minX) < 1,
                      abs(wa.bounds.minY - wb.bounds.minY) < 1,
                      abs(wa.bounds.width - wb.bounds.width) < 1,
                      abs(wa.bounds.height - wb.bounds.height) < 1 else { return false }
            }
        }
        return true
    }

    /// 一局之内**顺序冻结**:本局的 App 顺序在开局那一刻定下(开局那次才走 MRU 排序),
    /// 中途任何动作都只改"窗",不改"位"。
    ///
    /// 病例(2026-09-14 用户实报):H 之后图标先消失又出现,整条栏跟着重排 ——「乱跳」,
    /// 期望是「位置不变,只是窗口消失了」。根因就是重枚举后又**按 MRU 排了一遍**,
    /// 而动过手之后 MRU 必然变(刚碰过的 App 排到最前)。
    /// macOS 自己的行为也是这样:按住 ⌘ 期间顺序是死的,MRU 只在**开局**那一刻起作用。
    private func mergeRefreshed(_ raw: [AppGroup]) -> [AppGroup] {
        // 只用来决定"本局中途新冒出来的 App"排哪 ⇒ 同样按本局的屏 ✓
        let fresh = WindowEnumerator.orderByMRU(raw, on: contextScreen ?? NSScreen.main ?? NSScreen.screens[0])
        var byPID: [pid_t: AppGroup] = [:]
        for g in fresh { byPID[g.pid] = g }
        var merged: [AppGroup] = []
        var seen = Set<pid_t>()
        for old in groups {
            seen.insert(old.pid)
            if hiddenPIDs.contains(old.pid) {
                // 被我们隐藏:窗当帧就没了,但系统那边的重枚举这 0.2–0.3s 还在骗我们
                merged.append(AppGroup(pid: old.pid, appName: old.appName,
                                       bundleID: old.bundleID, windows: []))
            } else if let f = byPID[old.pid] {
                // 位置不动,只换内容(窗多了少了都还在这格)。但**我们刚摘掉的窗**要按住,
                // 否则 0.2s 后它诈尸回来一次(见 purgedWIDs 的病例)
                var kept = f.windows.filter { !purgedWIDs.contains($0.wid) }
                // ★ 开启「显示最小化窗口」时的防闪没与保序：
                //   ① macOS 执行最后一扇窗最小化的 0.18s 动画期间，该窗已离开在屏列表（`.optionOnScreenOnly`），
                //      但 AX 侧 `kAXMinimized` 可能尚未翻转、或被枚举 0.15s 超时截断 ⇒ `f.windows` 会短暂缺失这扇窗，
                //      甚至整组落入无窗应用 `windows: []`，导致整列标签瞬间消失！
                //      因此：旧列表里已有的最小化窗（或正处于 `optimisticMinimizedWIDs` 保护期的窗），
                //      只要进程还活着且不在 `purgedWIDs` 里，重枚举漏报时**原地保留** ✓。
                //   ② 已最小化窗口之间的相对顺序以当前面板顺序（`old.windows`）为准，
                //      避免 `CGWindowList` 每次返回的非在屏窗口顺序波动导致标签乱跳 ✓。
                if Keys.includeMinimized,
                   NSRunningApplication(processIdentifier: old.pid)?.isTerminated == false {
                    let freshByWID = Dictionary(kept.map { ($0.wid, $0) }, uniquingKeysWith: { a, _ in a })
                    let oldWIDs = Set(old.windows.map(\.wid))
                    var visiblePart: [WindowRecord] = []
                    var minimizedPart: [WindowRecord] = []

                    // 先收本轮枚举里依然可见（且不在最小化乐观保护期）的旧窗，保持当前顺序；再收新冒出来的可见窗
                    for w in old.windows {
                        guard let fw = freshByWID[w.wid] else { continue }
                        let isMin = fw.isMinimized || optimisticMinimizedWIDs.contains(w.wid)
                        if !isMin { visiblePart.append(fw) }
                    }
                    for fw in kept where !oldWIDs.contains(fw.wid) {
                        let isMin = fw.isMinimized || optimisticMinimizedWIDs.contains(fw.wid)
                        if !isMin { visiblePart.append(fw) }
                    }

                    // 再按当前面板里的顺序收已最小化窗（若重枚举暂未报出，则用旧记录兜底保活，防止标签消失）
                    for w in old.windows where !purgedWIDs.contains(w.wid) {
                        if let fw = freshByWID[w.wid] {
                            let isMin = fw.isMinimized || optimisticMinimizedWIDs.contains(w.wid)
                            if isMin {
                                minimizedPart.append(fw.isMinimized ? fw
                                    : WindowRecord(wid: fw.wid, pid: fw.pid, ownerName: fw.ownerName,
                                                   title: fw.title, bounds: fw.bounds, isMinimized: true))
                            }
                        } else if w.isMinimized || optimisticMinimizedWIDs.contains(w.wid) {
                            minimizedPart.append(w.isMinimized ? w
                                : WindowRecord(wid: w.wid, pid: w.pid, ownerName: w.ownerName,
                                               title: w.title, bounds: w.bounds, isMinimized: true))
                        }
                    }
                    for fw in kept where !oldWIDs.contains(fw.wid) {
                        if fw.isMinimized || optimisticMinimizedWIDs.contains(fw.wid) {
                            minimizedPart.append(fw.isMinimized ? fw
                                : WindowRecord(wid: fw.wid, pid: fw.pid, ownerName: fw.ownerName,
                                               title: fw.title, bounds: fw.bounds, isMinimized: true))
                        }
                    }
                    kept = visiblePart + minimizedPart
                }
                if kept.isEmpty {
                    // ★ **窗全没了 ≠ App 没了**(2026-09-20 用户:「cmd w 只是关闭窗口,
                    //    不需要从环里杀掉」):W 关掉最后一扇窗后,进程还活着 —— 它是
                    //    无窗应用(T15),**原地保留**(顺序冻结,不挪窝),只清空窗卡。
                    //    App 真死了的话(有的 App 关末窗即退出),下一次重枚举自然摘它
                    if NSRunningApplication(processIdentifier: old.pid)?.isTerminated == false {
                        merged.append(AppGroup(pid: old.pid, appName: old.appName,
                                               bundleID: old.bundleID, windows: []))
                    }
                } else {
                    merged.append(AppGroup(pid: f.pid, appName: f.appName,
                                           bundleID: f.bundleID, windows: kept))
                }
            } else if Keys.includeMinimized,
                      NSRunningApplication(processIdentifier: old.pid)?.isTerminated == false {
                // ★ 兜底：若另一块屏处于全屏（`fullscreenActive` 为 true，无窗应用分支跳过）
                //   且本 App 最后一扇窗正在最小化过渡中（重枚举尚未在 `minimizedPIDsAdded` 里捞到它），
                //   `byPID[old.pid]` 会暂时为 nil。把旧列表里的已最小化窗（或乐观保护期内的窗）原样保留，绝不让标签或 App 消失 ✓。
                let preserved = old.windows.filter { !purgedWIDs.contains($0.wid) && ($0.isMinimized || optimisticMinimizedWIDs.contains($0.wid)) }.map { w in
                    w.isMinimized ? w : WindowRecord(wid: w.wid, pid: w.pid, ownerName: w.ownerName,
                                                     title: w.title, bounds: w.bounds, isMinimized: true)
                }
                if !preserved.isEmpty {
                    merged.append(AppGroup(pid: old.pid, appName: old.appName,
                                           bundleID: old.bundleID, windows: preserved))
                }
            }
            // 不在 fresh 里 = 这个 App 真的没了(退出)→ 丢掉
        }
        for g in fresh where !seen.contains(g.pid)
            && !hiddenPIDs.contains(g.pid) && !quitPIDs.contains(g.pid) {
            // ★ 无窗条目(T15)照样收 —— 原来的 `guard !kept.isEmpty` 把它拦掉了,
            //   W 之后 0.18s 的重枚举明明带回了它,却没请回环里(用户实报"被杀")
            let kept = g.windows.filter { !purgedWIDs.contains($0.wid) }
            guard !kept.isEmpty || g.windows.isEmpty else { continue }
            // 非主环无窗模式下，不把新冒出来的非本局无窗 App 塞回主环（已在主环里的 old 关光末窗仍原地暂留）
            if g.windows.isEmpty && Keys.windowlessDisplayMode != .mainRing { continue }
            // 本局中途新出现的 App 挂到**尾部**:不插队,免得又跳一次
            merged.append(kept.count == g.windows.count ? g
                          : AppGroup(pid: g.pid, appName: g.appName, bundleID: g.bundleID, windows: kept))
        }
        return merged
    }

    /// 列表落地(内容 → 屏幕):钳选中、剪缓存、重拍、重排长条与托盘。
    private func applyList(_ fresh: [AppGroup], keepPID: pid_t?, keepWin: Int,
                           forceReshoot: Bool = true, resizeWindow: Bool = true) {
        guard !fresh.isEmpty else {
            dismiss(reason: "处决后无窗可切")
            return
        }
        let previousPID = currentGroup?.pid
        let oldCount = groups.count
        let oldMaxWins = groups.map(\.windows.count).max() ?? 0
        let oldWIDs = Set(groups.flatMap { $0.windows.map(\.wid) })
        pruneExitingRingSlots(presentIn: fresh)
        groups = fresh
        if let keepPID, let ai = fresh.firstIndex(where: { $0.pid == keepPID }) {
            appIndex = ai
        } else {
            appIndex = min(appIndex, fresh.count - 1)
        }
        let windowCount = fresh[appIndex].windows.count
        winIndex = min(keepWin, max(windowCount - 1, 0))
        if currentGroup?.pid != previousPID {
            contentSwapUntil = CFAbsoluteTimeGetCurrent() + Self.contentSwapSeconds
        }
        // ⚠️ 2026-10-20 崩过一次,别再这么写:把这几笔包进 `withAnimation` 会让
        //   "列表变化 + 选中变化 + 同一拍里的 setFrame(35ms)"一起进显示刷新 ⇒ AppKit 在
        //   `__NSWindowGetDisplayCycleObserverForLayout` 里 abort:
        //   "The window has been marked as needing another Update Constraints in Window pass…"
        //   ⇒ 想给 ⌘Q 做"滑块滑过去"的动效,只能动**纯绘制**的东西(puck 的 offset),
        //     不许动列表/窗口尺寸 ✗
        // 列表变了 → 截图重拍。同样**剪枝不清场**:别的窗的图还有效,只有被处决那扇会被剪掉
        // (T87 v3 起交给 `reapAlive()`:后台全量保活,被处决的窗在系统清单里消失即被 reap)
        // 面板在台上期间不再因单次 ⌘Q/⌘W 额外发一轮 CGWindowList 扫描 + prune，留待收场/下局统一清理 ✓
        if !isVisible {
            Snapshotter.shared.reapAlive()
        }
        let hasNewWindows = fresh.contains { $0.windows.contains { !oldWIDs.contains($0.wid) } }
        if forceReshoot || hasNewWindows {
            let shown = groups.first?.windows ?? []
            let shownIDs = Set(shown.map(\.wid))
            Snapshotter.shared.precapture(shown, force: forceReshoot)
            Snapshotter.shared.precapture(groups.flatMap { $0.windows }.filter { !shownIDs.contains($0.wid) })
        }
        // ★★ 2026-09-25 病例(用户实报「面板偶发超长,伸到屏幕外面去了」):
        //   sessionCap 原来只在 finishBegin 按**当时的 App 数**算一次,而这里每次刷新都按
        //   paddedSize() 重开窗框 —— 局中 App **变多**(「陈旧名单先上屏」⇒ 枚举带回更多;
        //   钉住期间新 App 冒头)⇒ 窗框按旧 cap 一路撑出屏外 ✗
        //   ⇒ 局中**只收紧、不放松**:重算一次,更紧才采纳(变少 ⇒ 保持原档,
        //     图标不当着用户的面跳大;trayMaxContentSize 的"整局不变"也一并守住 ✓)
        let newMaxWins = fresh.map(\.windows.count).max() ?? 0
        if fresh.count > oldCount || newMaxWins > oldMaxWins {
            let savedCap = PanelMetrics.sessionCap
            let savedTrayCap = PanelMetrics.trayCap
            let savedTrayMax = trayMaxContentSize
            recomputeSessionFit(on: contextScreen)
            if PanelMetrics.sessionCap >= savedCap {
                PanelMetrics.sessionCap = savedCap
                trayMaxContentSize = savedTrayMax
            } else {
                trace(String(format: "[尺寸] 局中名单变多 ⇒ 收紧 %.2f → %.2f(玻璃不超屏)",
                             savedCap == .greatestFiniteMagnitude ? -1 : savedCap, PanelMetrics.sessionCap))
            }
            // ★ 托盘那把尺子同上:**只收紧、不放松**(卡片不当着用户的面变大 ✓)
            if PanelMetrics.trayCap >= savedTrayCap { PanelMetrics.trayCap = savedTrayCap }
        }
        // App 数可能变了 → 长条尺寸变、托盘内容也换;两窗各自就位(banner 不滑)
        // ★ 环变短这一拍**可以不动窗框**(2026-10-20 用户:「环的长度缩短没有动画,是直接生硬地缩短」):
        //   窗框保持不变 ⇒ 玻璃在窗里居中、按 SwiftUI 动画**平滑收窄** ⇒ 有动画、又碰不到
        //   AppKit 的窗口 resize(那一族正是 Update Constraints 崩溃的来源 ✗)。下一局开局再按新尺寸就位 ✓
        if let panel, let target = centerFrame(for: paddedSize()) {
            // 仅在显式要求 resize 或新内容超出当前窗框时才动 NSWindow.frame；
            // ⌘Q 缩窄期间绝不半途硬切窗框，让 SwiftUI 居中玻璃完整播完 260ms 收窄弹簧 ✓
            let needsGrow = target.width > panel.frame.width + 0.5 || target.height > panel.frame.height + 0.5
            if resizeWindow || needsGrow {
                setFrameIfNeeded(panel, target)
            }
        }
        updatePreview()
        if !windowsOnly {
            storeWarmGroups(groups, for: contextScreen)   // 名单已刷新 ⇒ 全显示器热缓存同步跟上 ✓
        }
        print("[处决后] \(groups.count) 个 App,选中 [\(appIndex + 1)/\(groups.count)] \(groups[appIndex].appName)")
        trace("[T12] 处决后顺序 [\(groups.map(\.appName).joined(separator: " | "))]")
    }

    /// 确认 = 唯一的"生效"动作:聚焦选中的那一扇窗(CONTEXT.md「确认」)。
    /// 到达路径:未钉住时松 ⌥;钉住时 Enter。
    /// 点启动行某一格 = 启动它并散场。
    ///
    /// **刻意不走 hoverLaunch/confirmSelection**:指针要从面板的入口槽挪到托盘(另一个窗口),
    /// 中间会经过"离开面板"的一段,`entrySelected` 可能已被复位 ⇒ `hoverLaunch` 的
    /// `guard entrySelected` 挡下 ⇒ `launchIndex` 留不下来 ⇒ `confirmSelection` 静默 no-op。
    /// 用户实报「那俩 app 也点不了」就是这么来的 —— 点击必须自带它的对象,不靠 hover 的记忆。
    private func launchUnlaunchedApp(_ app: DockAppsProvider.LaunchableApp) {
        let targetScreen = contextScreen
        if let pid = app.runningPID {
            glog("[T15] 第二段唤起后台无窗 App: \(app.name)(pid=\(pid))")
            dismiss(reason: "确认(唤起后台无窗 \(app.name))")
            MruEvidence.shared.bump(pid, bundleID: app.bundleID)
            if let targetScreen {
                ScreenRecency.shared.record(pid: pid, bundleID: app.bundleID, on: targetScreen)
            }
            WindowFocuser.focusWindowlessApp(pid: pid, contextScreen: targetScreen)
            return
        }
        let displayID = targetScreen.flatMap(DisplayOrder.displayID(of:))
        let bundleID = app.id.hasPrefix("/")
            ? (Bundle(path: app.path)?.bundleIdentifier ?? app.id)
            : app.id
        glog("[T83] 启动未启动 App: \(app.name)(\(app.path))")
        dismiss(reason: "确认(启动 \(app.name))")                  // ★ 先收面板 ✓
        onUserLaunchedApp?(bundleID, displayID)
        DockAppsProvider.launch(at: app.path)
    }

    func launchAt(_ i: Int) {
        guard launchables.indices.contains(i) else { return }
        launchUnlaunchedApp(launchables[i])
    }

    /// ## ⚡ 关闭顺序:**先收面板,再聚焦**(2026-09-22 用户实报「关闭不干脆, 慢一拍 / 像有残留」)
    ///
    /// 旧顺序是 `WindowFocuser.focus(...)` 然后 `dismiss(...)` ✗ —— 而聚焦要等一次**激活往返**
    /// (实测 30–51ms:`→ emit confirm` 到 `[T7] 已聚焦`),这期间面板还挂在屏幕上 ✗
    /// ⇒ 观感就是"松手了, 面板还赖着" ✓(而且目标 App 已经在往前台动画,面板浮在上面更像残留 ✓)
    /// 新顺序:先 `orderOut`(啪一下就没 —— 与"取消淡出"那次的用户口径一致 ✓),**之后再聚焦** ✓
    /// 代价:旧 App 会露出来几十毫秒 —— 那正是原生切换器的观感,也是用户要的"跟手" ✓
    func confirmSelection() {
        threeFingerDoubleTapSessionGen = nil
        finishRingFlip()   // 同上:点击/回车都可能在翻牌途中到(判定按目标环 ✓)
        // 启动区(方案 E):入口槽选中 = 没有可生效之物(它在等用户进到某格),no-op;
        // 启动图标选中 = **启动并激活**,面板即关(与「确认」的"生效即散场"同款)。
        // 启动失败的兜底在 DockAppsProvider.launch 的日志里 —— 面板已经关了,不回头等
        if entrySelected {
            // ⚠️ 这里**不能**裸 return:用户实报「选中这个之后, 松手, 不消失了」。
            // 松开触发键 = 本局结束 ⇒ **所有**确认路径都必须散场(生效即散场)。
            // 只选中入口槽、还没进到某格 = 没有可生效之物,但面板照样要关。
            guard let j = launchIndex, launchables.indices.contains(j) else {
                dismiss(reason: "确认(入口槽,未进到某格)")
                return
            }
            launchUnlaunchedApp(launchables[j])
            return
        }
        if !listReady, applyCleanStaleListForImmediateConfirm() {
            trace("[T6] 确认(名单未到,命中干净陈旧缓存 ⇒ 0ms 即时兑现)")
        }
        guard listReady else {
            // 名单还在后台枚举 ⇒ **记下意图**,等 finishBegin 兑现 ✓
            cancelPendingReveal()
            confirmBeforeList = true
            let gen = beginGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, gen == self.beginGeneration, self.confirmBeforeList else { return }
                self.confirmBeforeList = false
                self.dismiss(reason: "确认(等名单超时 0.6s)")
            }
            confirmWaitWork?.cancel()
            confirmWaitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
            trace("[T6] 确认(名单未到 ⇒ 记下意图,等枚举落地就兑现)")
            return
        }
        if doubleTapForceAdvance {
            doubleTapForceAdvance = false
            if appIndex == 0 && groups.count >= 2 {
                winIndex = 0
                appIndex = 1
            }
        }
        guard groups.indices.contains(appIndex) else {
            dismiss(reason: "确认(空列表)")
            return
        }
        let g = groups[appIndex]
        // 被 H 隐藏的组:**不许**落到下面那条"无窗应用 = 激活"上 ——
        // 那正是用户实报的原 bug(松开 ⌥ 又把刚隐藏的 App 唤起来了)。本轮到此结束,什么都不动。
        if hiddenPIDs.contains(g.pid) {
            glog("[T29] 选中的组已被隐藏:本轮结束,不唤起它")
            dismiss(reason: "确认(已隐藏)")
            return
        }
        // ★ 本局**被我们缩小过的** App:松开时**什么都不做**(照 H 的先例 ✓)
        //   病例(2026-09-22 用户实报):「cmd m 会缩小…松开之后会立马把缩小的窗口又换起来」✗
        //   ⇒ 它此刻是"无窗应用"(窗都收进 Dock 了 ✓),而下面那条会把 App 激活 ⇒ 系统把窗抬回来 ✗
        //   判据:该 App **在本局**被我们缩小过 ∧ 它在本屏已经没有可选的窗 ✓(还有别的窗就照常切 ✓)
        //   ⚠️ 必须用**会话账**(`sessionMinimizedPIDs`)而不是常驻的记号表 ✗ ——
        //     2026-09-22 用户第二条实报:「关闭再唤起之后, 选中 app 拉不起窗口了」✗
        //     就是拿常驻表当守卫的后果:另起一局再确认也什么都不做 ✗
        //     ⇒ **本局不唤醒**(那次缩小不算白按 ✓)、**下一局能唤醒**(用户的手已离开键盘 ✓)
        if sessionMinimizedPIDs.contains(g.pid),
           (g.windows.isEmpty || g.windows.allSatisfy(\.isMinimized)) {
            dismiss(reason: "确认(刚被缩小收纳 ⇒ 不唤醒它)")
            return
        }
        // 无窗应用(T15)不是"空列表"——确认 = 激活(App 自己处理开窗与还原)
        let targetScreen = contextScreen
        if !g.windows.indices.contains(winIndex) {
            dismiss(reason: "确认(无窗应用)", deferStreamTeardown: 0.25) // ★ 第 0 拍先收面板 ✓
            MruEvidence.shared.bump(g.pid, bundleID: g.bundleID)
            if let targetScreen {
                ScreenRecency.shared.record(pid: g.pid, bundleID: g.bundleID, on: targetScreen)
            }
            WindowFocuser.focusWindowlessApp(pid: g.pid, contextScreen: targetScreen)
            return
        }
        let w = g.windows[winIndex]
        if w.isMinimized && optimisticMinimizedWIDs.contains(w.wid) {
            dismiss(reason: "确认(刚被缩小收纳的单窗 ⇒ 本局不唤醒)")
            return
        }
        dismiss(reason: "确认", deferStreamTeardown: 0.25)         // ★ 第 0 拍先收面板 ✓
        MruEvidence.shared.bump(g.pid, bundleID: g.bundleID)
        if let targetScreen {
            ScreenRecency.shared.record(pid: g.pid, bundleID: g.bundleID, on: targetScreen)
        }
        WindowFocuser.focus(window: w)
    }


    /// 面板外点击 = 放弃(CONTEXT.md)。钉住模式下不装——要的就是能切出去截图
    ///
    /// **两个监听都要装**(2026-09-15 病例:"点面板周围的空白区域不关闭"):
    /// - **全局**监听收"落到别的 App / 桌面"的点击;
    /// - **本地**监听收"落在我们**自己**窗口里"的点击 —— 透明呼吸区只是
    ///   `ClickThroughHostingView.hitTest` 返回 nil(不吃点击),但 AppKit 里这**不会**把事件转给下层
    ///   的 App ✗;面板又是 nonactivating,事件也不进任何 view ✗。于是这一格点击既不属于"别的 App"
    ///   (全局监听收不到),也没人处理 —— 直接掉在地上,用户看到的是"点空白处没反应"。
    /// 两者共用同一条判据 `OutsideClickRule`(纯核 + 单测)。
    func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        // 本地:自己窗口的点击(**能吞**)——点空白就是关面板,不该顺手把下层那个 App 也点开。
        // 同时它也是仲裁账本的采样点:**点击 = 指针发言**(点格选中/点红绿灯必须能立即接管,
        // 哪怕之前一直是键盘在操作)。同步记账 —— 手势处理在同一轮事件里紧随其后,异步就输了
        // ⚠️ 2026-09-19:长条→托盘的点击矛盾不用事件转交解(试过 `sendEvent` 重投 —— 合成事件
        // 进了托盘但 SwiftUI 手势不认,down/up 双双无声)。改用**合成器闸**(见 updateStripClickGate):
        // 指针进托盘玻璃时长条对 WindowServer 隐身,点击由系统直接送托盘 —— 全程真实事件。
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if isTraceEnabled {
                let inTray = self.previewContentRect()?.contains(NSEvent.mouseLocation) ?? false
                let inStrip = self.panelContentRect()?.contains(NSEvent.mouseLocation) ?? false
                let m = NSEvent.mouseLocation
                let pf = self.previewPanel?.frame ?? .zero
                glog("[T6] 本地点击 全局=(\(Int(m.x)),\(Int(m.y))) win=\(event.windowNumber) [长=\(self.panel?.windowNumber ?? -1) 托=\(self.previewPanel?.windowNumber ?? -1) 托可见=\(self.previewPanel?.isVisible ?? false) 托框=\(Int(pf.minX)),\(Int(pf.minY)),\(Int(pf.maxX)),\(Int(pf.maxY))] 托盘内=\(inTray ? "是" : "否") 长条内=\(inStrip ? "是" : "否") 长闸=\(self.panel?.ignoresMouseEvents ?? false)")
            }
            self.notePointerClick()
            return self.dismissIfClickOutside() ? nil : event
        }
        if pinPanel { return }

        // 全局:别人的点击,吞不掉(全局监听没有返回值的权力)
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.dismissIfClickOutside()
            }
        }
    }

    /// 判"这一下点击在不在面板外";在的话关面板并返回 true。判据见 `OutsideClickRule`:
    /// **判玻璃,不判窗口** —— 窗口比玻璃大(透明呼吸区),而托盘还可能按整局最大布局开得更大
    /// (以前把托盘的呼吸区当成"里",点红绿灯就被误关,2026-09-14 实机现形)。
    @discardableResult
    private func dismissIfClickOutside() -> Bool {
        guard let panel, isVisible else { return false }
        let point = NSEvent.mouseLocation
        let panelRect = panelContentRect()
            ?? panel.frame.insetBy(dx: PanelMetrics.shadowPadStrip, dy: PanelMetrics.shadowPadStrip)
        guard OutsideClickRule.isOutside(point: point, panelContent: panelRect,
                                         trayContent: previewContentRect()) else { return false }
        dismiss(reason: "面板外点击,放弃")
        return true
    }

    /// **长条→托盘的合成器闸**(2026-09-19,Bug2 终审):
    /// 托盘被故意压一层(popUpMenu - 1,demo 让长条盖住托盘的阴影尾 —— 黑影防线),而长条
    /// 整窗框带 108pt 呼吸区、与托盘玻璃大幅重叠(实测盖进下排卡片 ~185pt)。落在这条带里的
    /// 点击被 WindowServer 送给长条;长条 hitTest 在呼吸区返回 nil,**事件就地落地** ——
    /// 一锤定音账:`z序=长前托后 长hit=nil 托hit=ClickThroughHostingView`。
    /// 单行托盘的卡片在带外(一直好使),多窗口 App 撑出两行 → 下排整排在死区
    /// —— 用户实报「多窗口 App 的第二张卡要点两遍」,实为**永远点不着**。
    ///
    /// 修法:指针进托盘玻璃时把长条 `ignoresMouseEvents = true`(WindowServer 整窗跳过,
    /// 点击落到下层唯一的自家窗 = 托盘,**真实事件原路进 SwiftUI**);离开玻璃就还回来。
    /// 两扇窗的视觉 z 序一字不动,黑影防线保留。副作用审视:
    ///   · 闸开期间长条收不到任何鼠标事件 —— 指针在托盘玻璃里,本来就轮不到长条,无损;
    ///   · 翻闸有 ≤16ms 帧拍延迟 —— 极快的"划出即点"可能吞一下长条点击,点击先要有
    ///     位移、位移先被帧拍看到,实测窗口足够大;
    ///   · hover 不受影响(长条/托盘的选中都是帧拍几何算的,不靠事件)。
    /// 事件转交方案(重建 NSEvent 重投 `sendEvent`)实测无效 —— 合成事件进了托盘但
    /// SwiftUI 手势不认,down/up 双双无声 —— 别再走回头路。
    func updateStripClickGate() {
        let shouldGate = isVisible
            && previewPanel?.isVisible == true
            && (previewContentRect()?.contains(NSEvent.mouseLocation) ?? false)
        guard shouldGate != stripClickGateOn else { return }
        stripClickGateOn = shouldGate
        panel?.ignoresMouseEvents = shouldGate
        if isTraceEnabled {
            glog("[T6] 长条点击闸 \(shouldGate ? "开(指针在托盘玻璃,点击让给托盘)" : "关")")
        }
    }

    func removeOutsideClickMonitor() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m) }
        outsideClickMonitor = nil
        if let m = localClickMonitor { NSEvent.removeMonitor(m) }
        localClickMonitor = nil
    }

    // MARK: - Esc(2026-10-26:历史遗留「Esc 关不掉面板」)
    //
    // 为什么不能只靠热键 tap:`HotkeyTap` 里 Esc 走 `.cancel`,但那条路要求 tap **正在接管**
    // (state != idle / tapEnabled)。面板如果是"用鼠标点托盘"或"手势唤起"开的,tap 可能压根
    // 没在接管 ⇒ Esc 被前台 App 收下,面板纹丝不动 ✗(用户看到的就是"Esc 没反应")。
    // ⇒ 面板可见期间另挂一对 NSEvent 监听:全局那条保底(吞不掉,但 Esc 发给 App 无害),
    //   本地那条能吞(自己窗口是 key 的情况)。两条幂等,重复 dismiss 有 `isVisible` 兜门 ✓
    func installEscapeMonitor() {
        removeEscapeMonitor()
        escGlobal = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            guard e.keyCode == 53 else { return }
            Task { @MainActor in
                guard let self, self.isVisible else { return }
                if isTraceEnabled { glog("[Esc] 全局监听 ⇒ 关面板") }
                self.dismiss(reason: "Esc(全局)")
            }
        }
        escLocal = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            guard e.keyCode == 53 else { return e }
            Task { @MainActor in
                guard let self, self.isVisible else { return }
                if isTraceEnabled { glog("[Esc] 本地监听 ⇒ 关面板(吞键)") }
                self.dismiss(reason: "Esc(本地)")
            }
            return nil
        }
    }

    func removeEscapeMonitor() {
        if let m = escGlobal { NSEvent.removeMonitor(m) }
        escGlobal = nil
        if let m = escLocal { NSEvent.removeMonitor(m) }
        escLocal = nil
    }
}
