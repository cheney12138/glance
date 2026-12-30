# Changelog

本文件记录 Glance 的版本演进与未发版开发分支改动（格式参考 Keep a Changelog，每条重要缺陷修复都会同时在代码注释、[调试病例库](docs/debugging.md) 与 [开发手册](docs/开发手册-面板与窗口生命期.md) 留下判读口径）。

## [Unreleased]

### Added
- **前台关窗焦点自动归还（`FocusReturnOnWindowClose` + `FrontmostAXHub`）**：新增设置项「关窗后自动归还焦点」（`switch.autoReturnFocus`，默认开启）；当前台应用（如微信、访达等常驻无窗应用）关闭或隐藏最后一扇可见实窗时，自动将键盘焦点归还给当前语境屏最近使用过的有窗应用，并缓存前台已验证实窗集合，使日常鼠标点击保持 0 跨进程 AX IPC。
- **程序坞应用启动与后台新消息提醒微动效（`DockAttentionMonitor` + `DockAttentionState`）**：新增设置项「应用启动与消息提醒动效」（`dock.attentionEnabled`，默认开启）；通过 `LSASN` Dock 角标读取与严格绑定 `_AXUIElementGetWindow` 的后台新窗检测，常驻模式轻探 2 下后静驻染色指示点（无角标外部提醒 120s 自动过期、触发弹窗关闭立即消退），自动隐藏模式边缘探出图标芯片 2.5s 后自动收回。
- **跨子系统交互仲裁器（`InteractionArbiter`）**：统一收口切换器面板、替代程序坞、边缘传感器与关窗归焦之间的互斥让位逻辑。

### Changed
- **切换器唤起与预览系统性性能优化**：
  - **常驻热窗口池与 35ms 微渐入显影**：面板与预览托盘由每局销毁重建改为常驻热 `NSPanel` 复用（退场 `alpha = 0` + `orderOut` + 空闲离屏清缓冲），以 `FirstFrameRevealGate` 配合 35ms 微渐入取代 52ms VSync 硬等 + 130ms 淡入，并将 `SCShareableContent` 补截、`SCStream` 实时流与候选刷新隔离至首帧落定后 `+45ms` 执行；
  - **枚举前置过滤与多核并发 AX 采集**：黑名单（大小写无关）与系统权限弹窗宿主前置到 AX IPC 之前拦截，`AXWindowList.inspect` 合并为单次遍历并通过 `DispatchQueue.concurrentPerform` 并发查询各进程窗口；
  - **多显示器独立热名单缓存**：`warmGroupsByDisplay` 按显示器独立保鲜，消除跨屏首次唤起冷启动与超快切换等待。
- **菜单栏状态图标像素级重绘**：升级为 `20×18pt`（`@1x/@2x/@3x`）模板图标，外缘与内部三枚圆角方（`7/10/7`）严格吸附整数像素网格，对齐 macOS 原生状态栏 `SF Symbol Medium` 字重并通过 `100% / 56%` 透明度拉开聚焦主次层级。

### Fixed
- **修复超快 `⌘Tab`（≤5ms 内松开 `⌘`）偶发面板悬停 3 秒不切换的跨通道竞态**：`flagsTap` 早于 Carbon `kEventHotKeyPressed` 3ms 送达松键复位时，通过 `HotkeySessionRule` 实时核验物理/会话修饰键状态，当拍连发 `begin + confirm` 静默快切；同步补齐 `kEventHotKeyReleased` 与 `flagsTap` 超时重开对账，并将 `PanelController` 快切延迟门禁收敛至会话语义（`!isPinnedSession && !pinPanel`）。
- **修复点击系统权限弹窗时程序坞探头芯片闪出旧应用图标残帧**：`DockPeekChipController` 在 `orderFrontRegardless` 前强制同步 `layoutSubtreeIfNeeded` + `displayIfNeeded` + `CATransaction.flush()`，隐藏时清空旧图标载荷，并在目标应用激活/启动落定时立即收起探头芯片。
- **修复触控板微小电容底噪阻塞三指轻点抬手结算**：`TapRound` 引入 `ghostContactFloor = 0.08` 过滤微弱残余噪点，避免干净三指轻点因底噪未清零而漏触发或延迟。

---

## [v1.3.5.3] - 2026-12-30

### 新增功能
- **工作台底栏双击直开窗口**：在自由排窗工作台底部窗口栏中，双击任意窗口卡片即可直接打开该窗口并退出工作台，首次使用时提供轻量气泡提示

### 优化与修复
- **GPU 滑块渲染与悬停触觉补震**：程序坞与 `⌘Tab` 面板的悬停指示滑块升级为 GPU 渲染，大幅提升 60Hz 显示器下的跟手流畅度；优化触控板悬停震动节流与落点补震，高速划过不再偶发漏震
- **工作台与应用聚焦视觉及手势打磨**：拦截五指缩放避免误唤起接管手势；优化深色模式层次与预设切换流畅度，修复切换布局或呼出聚焦窗格时的图标与卡片抖动
- **快捷键速查卡与设置页重做**：快捷键速查改为单屏 2×2 卡片并精简保留 22 条高频操作；「手感预览」按实际玻璃环与指示滑块 1:1 仿真重绘，「强制完整动效」仅在系统开启减弱动态效果时展示

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.5.2...v1.3.5.3

---

## [v1.3.5.2] - 2026-12-29

### 优化与修复
- **原生全屏不再误弹系统程序坞**：在多屏原生全屏应用下向边缘滑动或滚动时，已接管的系统原生程序坞不再弹出，同时保持指针移动顺滑
- **侧边程序坞切桌面无缝过渡**：悬停唤出程序坞期间直接切换桌面（含触控板多指拖切与键盘切屏）不再短暂闪现「无本屏窗口」空白态，平滑形变切换至目标桌面应用
- **热键、触控板与权限稳定性加固**：修复同应用多窗切换（⌘`）与单窗切焦串屏问题、消除空闲态全局按键监听，并加固外接触控板热插拔及权限变更后的自动恢复

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.5.1...v1.3.5.2

---

## [v1.3.5.1] - 2026-12-28

### 新增功能
- **程序坞小尺寸调节**：图标尺寸下限扩展至 `20 pt`（支持 `20…96 pt`），小尺寸下的圆角、计数点、未启动文件夹与废纸篓图标同步精细适配
- **跟随系统程序坞顺序**：在「设置 → 程序坞」新增开关（默认开启），让替代程序坞里的应用排序与系统原生程序坞保持一致，同时 `⌘Tab` 仍保留最近使用顺序

### 优化与修复
- **工作台动效与图标清晰度优化**：修复自由排窗工作台唤出时应用图标掉帧、边缘发虚以及槽位偶发从左展开的问题
- **多屏壁纸与原生全屏防误弹修复**：修复重启、休眠唤醒或自动更新后部分显示器壁纸偶发黑屏的问题；加快原生全屏下误弹系统程序坞的自动收起速度
- **更轻的后台资源占用**：大幅降低空闲状态下的 CPU 占用与后台唤醒频率

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.5...v1.3.5.1

---

## [v1.3.5] - 2026-12-27

### 新增功能
- **程序坞废纸篓**：尾部新增极简废纸篓，支持拖入文件丢弃（自动隐藏模式下拖文件贴边即可自动唤出）、拖入外置磁盘或镜像自动切换为「推出」，右键支持在访达中打开、确认清倒或隐藏；可在「设置 → 程序坞」自由开关
- **程序坞应用右键菜单**：右键任意程序坞图标即以气泡动效展开液态玻璃菜单，支持一键关闭本屏全部窗口（按住 `⌥` 切换为关闭所有屏幕窗口）、还原全部最小化、隐藏/隐藏其他、退出/强制退出、在访达中显示及访达快捷操作
- **拖文件到程序坞应用图标打开**：将文件或文件夹拖至支持的应用图标即可直接打开（按住 `⌘⌥` 支持强制打开），拖至尾部 2×2 按钮悬停片刻即可自动翻入未启动区继续投放

### 优化与修复
- **设置页重组与体验打磨**：合并「外观」相关选项至「外观与布局」，优化左侧二级目录滚动跟随高亮与页面视觉细节
- **侧边程序坞与多窗口切换优化**：修复微信登录窗等窄竖窗在侧边程序坞下芯片过宽未居中问题（与 `⌘Tab` 保持一致），优化访达等多窗口应用悬停切窗的跟手度与窗口前置顺序
- **闲置资源占用优化**：降低工作台、程序坞与预览缓存长时间闲置及休眠时的内存占用，首次唤出保持丝滑无飞入

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.4.1...v1.3.5

---

## [v1.3.4.1] - 2026-12-25

- 优化自由排窗（上滑）与当前应用窗口聚焦（下滑）触控板手势识别，消除搭手/掌缘触碰、三指拖拽蹭指及四指捏合时的误触发，并提升四指快速滑动的跟手度
- 补齐上下滑手势防打扰保护：使用禁用手势应用、截图、拖拽窗口、按住快捷键或打开切换面板时不再误弹出工作台，跟手滑到一半取消也不再抢走当前输入焦点
- 同步修复系统切换「三指拖移」后的手势指型即时更新与权限变动时的原生手势自动还原

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.4...v1.3.4.1

---

## [v1.3.4] - 2026-12-25

### 新增功能
- **自由排窗工作台**：在「设置 → 自由排窗」开启后，可用触控板上滑（或随时按 `⌃⌥↩`）仅在当前屏幕唤出排窗工作台，副屏保持原样且不再误弹系统程序坞（原生调度中心永久保留 `⌥F3` 直达）
  - 内置多套分屏预设并自动适配屏幕比例；画布内支持自由竖切、横切、合并、删格、拖动分割线微调比例，以及在画布四边一键新增通栏/通列，随时保存为当前屏幕专属版式（支持 `⌃⌥1–9` 一键套用）
  - 底部仅列出当前屏幕窗口，支持按应用图标筛选、点击或拖拽填格、一键「全部还原」最小化窗口、应用时自动「收起其他窗口」、双屏布局一键互换及本屏窗口「全部撑满」（收起与撑满后 6 秒内支持一键「恢复原位」）
- **当前应用窗口聚焦**：在「设置 → 自由排窗」开启触控板下滑接管后，可高清平铺查看当前应用在本屏或全部屏幕上的所有窗口（含已最小化窗口），支持一键并排平铺、全部撑满、单窗撑满聚焦、关闭、最小化与跨屏移动
- **无窗口应用三档收纳**：切换器新增无窗口应用展示方式，可按习惯选择「显示在主环」「移至第二段」或「完全隐藏」，替代程序坞同步支持该模式

### 优化与修复
- **设置页面重新分组**：侧边栏重新整理为「通用 / 切换器 / 程序坞 / 自由排窗 / 手势与触感 / 快捷键 / 关于」，功能分区更清晰
- **交互动效与体验打磨**：`⌘Tab` 内使用 `⌘W` 关闭窗口新增专属轻盈收拢动效（与 `⌘Q` 退出应用清晰区分）；修复同应用多窗切换（⌘`）预览卡片未居中的问题；提升工作台唤起与滚动顺滑度，并进一步降低闲置时的内存占用

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.3...v1.3.4

---

## [v1.3.3] - 2026-12-23

- 预览托盘升级为统一流体视口，程序坞悬停切应用支持整盘锁相滑行与芯片轨道无缝收拢，消除切卡残影并保持高频悬停满帧流畅
- 通用设置新增「在菜单栏显示图标」开关（隐藏后重新打开 Glance 即可唤出设置），并新增 GitHub 主页与一键反馈入口
- 过滤纯空壳后台托盘窗口避免黑屏无标题卡片，切换 macOS 26 原生 `.icon` 考拉图标消除系统设置图标嵌套白框

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.2...v1.3.3

---

## [v1.3.2] - 2026-12-22

- 菜单栏快捷设置新增考拉 Logo 品牌头与版本号胶囊（本地开发构建自动标注 `-dev`），更新弹窗同步展示版本更新日志
- 预览卡升级为「光学叠化」切卡过渡，程序坞新增 2×2 未启动收纳翻页与未启动环拉起应用屏边探头弹跳动效
- 优化 `⌘Tab` 与程序坞全链路流畅度、跨屏搬移（`⌘⇧M` / `⌘⌥⇧M`）无闪屏自适应尺寸，并加固原生程序坞拦截与 MRU 排序

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.1.3...v1.3.2

---

## [v1.3.1.3] - 2026-12-15

- 菜单栏快捷设置升级为新版网格浮窗，新增三指双击快切与 App 整组窗口跨屏搬移
- 根治从 Chrome 等全屏应用退出时焦点反复误切回上一个应用的问题
- 加固原生程序坞拦截与调度中心退场自动收起，并将多指识别隔离至独立子进程提升稳定性

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.1.2...v1.3.1.3

---

## [v1.3.1.2] - 2026-12-10

- 修复从全屏应用（如 Chrome）退出时焦点误切回上一个应用的问题
- 修复从全屏切回桌面时程序坞偶发误弹后台应用提醒的问题
- 优化 `⌘Tab` 面板中 `⌘Q` 退出应用的退场顺滑度与指针命中对齐

Full Changelog: https://github.com/cheney12138/glance/compare/v1.3.1.1...v1.3.1.2

---

## [v1.3.1.1] - 2026-12-07

- 修复触控板驱动自愈重启期间重载原生程序坞导致顶部菜单栏偶发闪一下的问题

完整变更：https://github.com/cheney12138/glance/compare/v1.3.1...v1.3.1.1

---

## [v1.3.1] - 2026-12-04

- 不同尺寸窗口切换新增流畅形变与轻柔焦过渡，侧边多窗展开与 `⌘W` 关窗更跟手
- 程序坞原生接管加固并支持悬停期新应用弹簧入场，自动过滤自动化测试浏览器
- 关窗焦点自动归还、应用图标对齐 macOS 26 圆角曲率、更新提示改弹窗确认

完整变更：https://github.com/cheney12138/glance/compare/v1.3.0...v1.3.1

---

## [v1.3.0] - 2026-11-28

### Added
- **原生程序坞替代（`Dock` 独立模块）**：新增 [ADR-0018](docs/adr/0018-dock-replacement-isolation.md)、`GlanceCore/Dock/` 纯核与 `Sources/Glance/Dock/`，与 `Panel/` 架构硬隔离：
  - 支持接管隐藏 macOS 原生程序坞（默认关闭，持久化备份 `autohide`/`autohide-delay`，接入四重退出恢复守卫与 `Tools/NativeDock.swift` 应急还原脚本）；
  - 支持**左 / 下 / 右**三向位置与**自动隐藏 / 常驻悬浮（含全屏自动避让）**双显示模式；
  - 严格按语境屏隔离、MRU 排序并兼容最小化窗口，尾部提供纯点击 2×2 未启动文件夹入口切换已启动/未启动应用；
  - 窗口预览托盘跟随全局布局（卡片行 / 芯片轨道），侧边提供 macOS 通知式不透明阶梯芯片叠卡与 Safe-Triangle 斜向护航；
  - 设置页新增「程序坞」独立分节（显示方式、屏幕位置、图标尺寸、预览尺寸、贴边延迟、预览居中与一键还原）。
- **统一液态玻璃容器 `RingGlassSurface`**：程序坞条带与 `⌘Tab` 主环共用同一套液态玻璃材质（macOS 26+ 原生 `.glassEffect(.clear)`，macOS 14–25 自动降级为毛玻璃 + 光学补偿层）。
- **0 窗僵尸查看器自动安静退出**：新增 `ZombieAppReaper.swift`、`AXWindowList.hasZeroRealWindows` 与设置项「自动退出无窗僵尸应用」（`ring.autoQuitZombies`，默认开启）；针对 `预览`、`QuickTime Player`、`文本编辑`，在关光全部实窗并切走后约 `0.6s` 自动安静 `terminate`，过渡期内亦不再占据切换器列表。

### Changed
- **程序坞与面板点击落焦提速**：单可见窗 App 走纯 `(wid: 0, mode: 0x100)` SLPS 前置路径；程序坞悬停增加 120ms 驻留后再起 `SCStream`/抓图（0ms 先垫缓存帧与预热 `AXUIElement`），点击确认立即摘屏并延后 250ms 拆流、延后 450ms 刷新后台枚举，实测 Dock 落焦中位耗时由 79ms 降至 36ms 并消除 500ms 级主线程卡顿。

### Fixed
- **修复外接鼠标 / 跨屏键鼠共享工具频繁误触发三指自重启与菜单栏闪黑**：`ThreeFingerTap` 死亡检测从 `leftMouseDown` 迁至物理触控板专属硬件事件（精密滚动 / Force Touch 压感 / 多指手势且 `eventSourceUnixProcessID == 0`）；同时补齐 `screensDidWakeNotification` / `sessionDidBecomeActiveNotification` 监听，修复睡醒/屏变/久闲对同硬件 ID 内建板空跑跳过与 `frameAt == 0` 无法自重启的缺口。
- **修复三指唤起后点击芯片轨道上半截打不开窗口**：修正 `ClickThroughHostingView.hitTest(_:)` 在 `NSHostingView.isFlipped == true` 下将 `padTop = 0` 的 96pt 底部阴影留白错扣到顶部的坐标系反转问题。
- **根治面板首帧灰/黑矩形闪烁与程序坞细节打磨**：新增 `FirstFrameRevealGate` 门控显影、修复退出应用后程序坞斜上方滑出及分割线间距、优化深/浅模式下叠卡不透明阶梯层次。
- **修复三指唤起 / 钉住态下裸按 `Q / W / M / F / H` 误触发窗口动作**：`HotkeyTap.swift` 对动作键收紧门禁，三指/四指唤起或已松开触发修饰键时仅响应全匹配 `⌘Q / ⌘W / ⌘M / ⌘F / ⌘H`，单独按字母直接按别处输入收起面板并放行；同步更新设置页与快捷键速查键位文案。

---

## [v1.2.0] - 2026-11-22

### Added
- **数字键直达 App / 窗口**：导航态按 `1–9` 直达环上第 N 个 App（未启动环内直达未启动 App），`⇧+数字` 选当前 App 第 N 扇窗，并在设置「快捷键」页支持开关。
- **快速上手引导与快捷键速查窗**：新增 3 步交互配置引导页（[OnboardingView.swift](file:///Users/qianyuchen/work/glance/Sources/Glance/Settings/OnboardingView.swift)）与快捷键速查页（[ShortcutCheatSheetView.swift](file:///Users/qianyuchen/work/glance/Sources/Glance/Settings/ShortcutCheatSheetView.swift)，面板内按 `?` 或 `/` 呼出）。
- **脱敏诊断转储与环形缓冲**：新增 [DiagnosticReport.swift](file:///Users/qianyuchen/work/glance/Packages/GlanceCore/Sources/GlanceCore/DiagnosticReport.swift)、[DiagnosticCollector.swift](file:///Users/qianyuchen/work/glance/Sources/Glance/App/DiagnosticCollector.swift) 与 [DiagnosticRingBuffer.swift](file:///Users/qianyuchen/work/glance/Sources/Glance/Diagnostics/DiagnosticRingBuffer.swift)，支持一键复制 JSON 或导出环境、帧账、卡死与脱敏崩溃栈摘要。
- **设置面板互动玩具与趣味细节**：新增 [SettingsToys.swift](file:///Users/qianyuchen/work/glance/Sources/Glance/Settings/SettingsToys.swift)（外观条形预览、芯片轨道/多卡布局示意、3D 键帽组合、Koala 头像微交互与时辰问候彩蛋），分组标题图标与光束标记、行悬浮高亮及触感实时试震反馈。

### Changed
- **超快切静默延迟上屏（默认 130ms）**：新增 `debug.summonRevealDelayMs`（默认 `130`，可设为 `0` 关闭）；短于阈值松手直接静默切换聚焦、零窗体创建与上屏，等待期内连按二次导航键立即取消定时器并显影。
- **最小化窗口卡片纯展示 App Logo 占位，不启动实时流**：最小化窗口在 `PreviewPanelView`、`PanelTrayWindow` 与 `Snapshotter` 中均跳过 live 流与缓存画面预填，避免无效功耗与旧帧误现。
- **跨屏送窗与单窗取消最小化加固**：`WindowFocuser.move` 改为分步读回验证与渐进平滑定位；`unminimize` 仅恢复目标单窗。

### Fixed
- **彻底修复快速切换 / 截图退出后切换 / 从引导页或设置窗 `⌘Tab` 切走后的坦克形残帧与面板卡死**（[病例 #21](docs/debugging.md#21-坦克形残帧与面板卡死收场后异步回拉--切焦未-flush2026-11-22)）：
  - `ClickThroughHostingView` 禁用 `sizingOptions` 自适应回推尺寸，修正 `PreviewPanelView` 顶部阴影边距（`padTop = 0`）与 `contentMinSize = .zero`，消除托盘窗首帧 `317 → 412pt` 拉伸透穿；`TrayGeometry` 同步扣回 `shadowPadPop`，确保托盘与环间距严格保持 `trayRingGap`。
  - 每局退场改为 `alpha = 0 → orderOut → close()` 销毁旧窗并异步预建下一局全新离屏 `NSPanel`，`scheduleAfterDisplayCommit` 等 CA 渲染提交完成后再入场显影，彻底断绝跨局复用 `CGWindowID` 残留旧帧。
  - 加固 `begin` / `showPanel` / `fadeInWindow` / `updatePreview` 代际锁与 `teardownPanel` 同步 `CATransaction.flush()`。
- **修复设置面板误触发三指自动重启及菜单栏常驻窗阻塞自愈的问题**：`ThreeFingerTap.reviveIfFramesDead()` 改为点击后延迟 `0.35s` 复查（过滤敲键盘停手误判，冷却 `60s`）且必须“静默之后确实执行过投递死亡重挂（`reviveAttachAt > frameAt`）且 `>= 3s` 仍零新帧”才判死；窗口打开判定显式排除 `NSStatusBarWindow`，仅在激活/设置/引导/速查/切换面板可见时及冷启动 `60s` 内暂缓重启；同步消除 `ContentBottomKey` 同帧多次回写及 `didResize` `-layoutSubtreeIfNeeded` 告警。
- **修复设置 / 引导 / 快捷键速查 / 权限窗口打开时先偏右再往左跳回屏幕中心的问题**：开窗前预居中、首帧在 `alpha = 0` 下完成 `.contentSize` 定框后显影，并在 `SettingsWindowChrome` 监听 `didResize` 保持相对整块屏幕居中。
- **修复单个 App 全部窗口最小化后的位置跳跃与图标消失**：最后一个可见窗口被最小化时保持原位、仅切换为最小化样式，其余最小化窗口移至尾部并保持相对顺序。
- **三指轻点重量门与多指账本隔离**：`TapRound` 最低接触门限由 `0.6` 调优至 `0.45`，按硬件 `MTDeviceGetDeviceID` 独立分账，避免多块触控板/掌缘相互污染。

---

## [v1.1.1] - 2026-11-10

### Fixed / Added
- 权限门禁加固：辅助功能授权被删后安全停用，不再同步卡死。
- 首轮残帧对策（`glassEpoch` 递增与首帧门禁）。
- IDE 窗口标题显示工程名与芯片退场动画。
