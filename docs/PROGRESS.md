# Pipi 工程进度与跨会话交接看板（PROGRESS）

> **强制规则**：任何 Agent / 模型在完成一个原子 Task 或遇到阻塞时，必须更新本文件后再结束会话。下一会话接手时以此文件为唯一进度基准。

---

## 1. Current Snapshot

- **Current Milestone**: **M3（一键分发与移动工作台体验升级）**（M0–M2 与 `M3-01` 均已达成 🎉）
- **Last Completed Task**: **`UI-07`**（Antigravity 风格双行液态玻璃输入框：模型/思考复合选择器、斜杠命令 `/`、`@` 文件引用、单一右侧主操作圆钮，打通 `pi-rpc` + `pi-bridge`）
- **Next Recommended Task**: 按需规划后续增强（如 `M3-03` 图片附件加密上传）或开启日常 Dogfooding 反馈迭代
- **Active Prerequisites**:
  1. 本机执行 Go 1.27.5 构建时需注意 `gvm` 环境变量会设置旧版 `GOROOT`；运行前执行 `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH"` 即可命中 `/opt/homebrew/bin/go`（`1.27.5`）。
  2. `M1-07` 已部署公网 `pipi-relay`。客户端联调使用包含 `618c311` 冷启动握手修复的 `pipid`；5G 锁屏推送验收归 `M1-10`。

---

## 2. Task Status Matrix

| Task ID | 标题 | 状态 | Commit | 备注 |
| :--- | :--- | :---: | :---: | :--- |
| `M0-01` | 同步需求优化文档与协议黄金向量（纯原生审阅 + 持久化 `epoch` + M0–M3 切片） | `[x]` | `99bf5dc` | 已推送至 `origin/main` |
| `M0-02` | 升级本机 Go 1.27+ 与 VPS/APNs 前置核对 | `[x]` | `8f11bf0` | `/opt/homebrew/bin/go` 已升至 `1.27.5` |
| `M0-03` | Pi RPC 与 Plannotator 0.29.24 实测探针（产出 `docs/spike-findings.md`） | `[x]` | `8f11bf0` | 锁定 `setStatus` 过滤、`/api/deny` vs `/api/feedback`、`serverSession` 乐观锁 |
| `M1-01` | 初始化 Go 1.27 工程骨架与共享协议模型 | `[x]` | `1a1666d` | `CGO_ENABLED=0` 构建、`protocol_frames.json` 与 Schema 枚举校验 100% 通过 |
| `M1-02` | E2EE 密码学引擎与持久化 `epoch` 防重放 | `[x]` | `8e311e1` | Go 1.27 标准库实现，`e2ee_v1.json` 正负向全通过，`-race` 语句覆盖率 92.1% |
| `M1-03` | `pipi-relay` 配对撮合 + WSS 盲路由 + 集中 `.p8` APNs 网关 | `[x]` | `2dd7e5d` | 纯 Go SQLite + `coder/websocket` + `.p8` ES256 HTTP/2，`make verify` 与 `-race` 全绿 |
| `M1-04` | `pipid` 配置管理、SQLite 持久化与 `pair`/`devices`/`doctor` CLI | `[x]` | `2dd7e5d` | 纯 Go `modernc.org/sqlite` 5 表 + `crypto.EpochStore` + `0600` 校验 + 脱敏日志，`make verify` 全绿 |
| `M1-05` | `agent.Provider` + `PiRPCProvider` 基础版 + 按需防休眠 | `[x]` | `2dd7e5d` | 100% 通过 `jsonl_framing.json`（含 `U+2028`/`U+2029`、256KB & >16MB）、`EvalSymlinks` 沙箱与 macOS `caffeinate` |
| `M1-06` | Plannotator 监听、原生 JSON 适配器（含独立跨 Agent 审批）与脱敏推送触发 | `[x]` | `810db01` | 双层 `127.0.0.1` 防 SSRF、支持 `sessionId=nil` 独立审批、`plan`/`annotate` 自动路由、`409`→`REVIEW_STALE`，`-race` 与 `golangci-lint` 全绿 |
| `M1-07` | VPS 部署 `pipi-relay` 与 M1 服务端端到端集成测试 | `[x]` | `fb348b8` | `pipid start` 接线 + 真 `pipi-relay` E2E 测试 + 公网 VPS 443 TLS & `.p8` 上线验收全绿 |
| `M1-08` | Swift 6 Xcode 工程 + `Core/Crypto` + `RelayWSTransport` + 扫码配对 | `[x]` | `1431996` | Xcode 27 `project.xcproj` + Local SPM 4 模块 + `e2ee_v1.json` & `protocol_frames.json` 100% 全绿 + CI 阶段二 |
| `M1-09` | 会话/待审列表与极简流式对话页（含双向 UI 弹窗与草稿暂存） | `[x]` | `9db86ac` | `PipiRuntime` 33ms 合帧 + 完整 `Home`/`Chat`/`UIRequestSheet` + `DraftStore`，`make verify` 全绿并已真机部署 |
| `M1-10` | 纯原生 `PlanReviewView` + APNs 锁屏推送 DeepLink 直达 | `[x]` | — | 真机 WYQ 签名（`aps-environment=development`）与真实 Plannotator APNs 推送 → 原生审阅 → 批准回传闭环验收全绿 |
| `M2-01` | 跨平台交叉编译、常驻保活模板（`launchd`/`systemd`）与设备吊销打磨 | `[x]` | — | 6 平台静态产物 + `deploy/` `launchd`/`systemd` 模板 + 吊销实时通知/幂等补同步 + 本机 `launchd` 实测常驻在线 |
| `M2-02` | 终端双模式无缝接管（`PiBridgeProvider` + TS `pi-extension`） | `[x]` | — | `127.0.0.1` + `0600` `bridge.secret` + `clientSessionKey` 幂等复用 + TS 零噪音扩展 + iOS「终端同步」徽标 |
| `M2-03` | 轻量交互体验补齐（`Plan-Only` + `follow_up` + 当前会话向上分页） | `[x]` | — | `plan_only` 只读工具集约束 + `steer`/`follow_up` 切换 + `session.get_events` 分页与锚点稳定 |
| `M2-04` | 轻量 Git 状态条与原生 Diff Review | `[x]` | `bc8369c` | 第二核心护城河：对话页 Git 状态条 + 原生 Diff 列表与行级评论闭环 |
| `M3-01` | 统一 `pi-pipi` 扩展分发 + Compact Binary Pairing QR v2 | `[x]` | — | `pipi://p/<base64url>`（51×26 QR）、`pi install npm:pi-pipi`、`/pipi` Overlay、`pipid service`/`config`、敏感目录黑名单 |
| `M3-02` | 首页项目分组、Scratchpad 模式与远程目录浏览 | `[x]` | — | `fs.list_dir` 远程目录浏览、Scratchpad 隔离目录、首页可折叠项目分组卡片 |
| `UI-01` 至 `UI-06` | iOS 界面精简 | `[x]` | — | 六项实现通过自动验证，真机已安装，在线联调待验 |
| `UI-07` | 输入框重构（模型/思考复合选择 · `/` 斜杠命令 · `@` 文件引用 · 单圆钮） | `[x]` | — | 协议升至 36 类型，打通 `pi-rpc` + `pi-bridge`（含终端双向实时同步）与 `session.search_files` 沙箱检索；修复复合输入卡 `interactive` 玻璃与 `Menu` 点击冲突；新增仿 Antigravity 独立全高 Sheet 双入口（`+` 菜单进入带底部 Liquid Glass 搜索栏的独立列表，直接输入 `/` 与 `@` 保留内联浮层） |

---

## 3. Session Handoff Log

### 2027-01-01 — 消息列表 100% 纯 UIKit `UICollectionViewCell` 全量重构（零 `UIHostingConfiguration`）

- **Completed**（纯 iOS 客户端改动，无需重启宿主机 `pipid` 或 `pi-extension`；`PipiRuntime` / `PipiMarkdown` 零改动）：
  - 新增统一纯 UIKit 基类与卡片表面 [ChatTranscriptBaseCell.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptBaseCell.swift)（`safeAreaInsets = .zero`、宽度锁定 `ceil` 整点取整、`ChatCardSurfaceView` 动态浅/深色 `borderColor`、`ChatAssistantContextMenuDriver` 与统一编辑菜单助手），移除原 `ChatTranscriptCell`。
  - 扩展 [ChatProseAttributedBuilder+Formatting.swift](../ios-app/Pipi/Features/Chat/ChatProseAttributedBuilder+Formatting.swift) 新增代码块、表格单元格、思考与工具输出 4 套动态字体/语义色富文本构建方法。
  - 新增 6 类纯 UIKit Cell 及其布局拆分文件：
    - [ChatCopyBarCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatCopyBarCollectionViewCell.swift)（双按钮 + 可取消 1.5s 复制重置任务）；
    - [ChatThinkingCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatThinkingCollectionViewCell.swift)（固定标题 + 惰性展开可划选 TextKit 2 引文与左侧竖条）；
    - [ChatCodeBlockCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatCodeBlockCollectionViewCell.swift)（动态高亮缓存 + `100_000` 有界横滑/换行 + 局部划选）；
    - [ChatChromeCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatChromeCollectionViewCell.swift) + [ChatChromeCollectionViewCell+Layout.swift](../ios-app/Pipi/Features/Chat/ChatChromeCollectionViewCell+Layout.swift)（5 合 1 辅助条 + 可划选错误条）；
    - [ChatToolStepView.swift](../ios-app/Pipi/Features/Chat/ChatToolStepView.swift) + [ChatToolStepView+Layout.swift](../ios-app/Pipi/Features/Chat/ChatToolStepView+Layout.swift) 与 [ChatToolRunCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatToolRunCollectionViewCell.swift) + [ChatToolRunCollectionViewCell+Header.swift](../ios-app/Pipi/Features/Chat/ChatToolRunCollectionViewCell+Header.swift)（单步/多步聚合 + 池化步骤视图 + 惰性 8,000 字折叠大输出可划选）；
    - [ChatTableCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatTableCollectionViewCell.swift)（两阶段 `UILabel` 表格 + 单层平直表头 + 单层分隔线 + 原生菜单「复制表格」）。
  - 重写 [ChatTranscriptCellViews.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptCellViews.swift) 为 8 类 100% 纯 UIKit `CellRegistration` 池；迁移 `ChatProseCollectionViewCell` 与 `ChatUserBubbleCollectionViewCell` 继承 `ChatTranscriptBaseCell`；删除 7 份旧 SwiftUI Cell 文件（`ChatHistoryHeaderView.swift`、`MessageRowView.swift`、`ChatMarkdownView.swift`、`MarkdownTableView.swift`、`ThinkingBlockView.swift`、`ToolCallViews.swift`、`ToolCallStepRow.swift`）。
  - 同步更新 [ios-design.md](ios-design.md) §2.6 / §3.2 并清理历史日志中指向已删除文件的失效链接。
- **Verification**:
  - 消息流零 `UIHostingConfiguration` 代码引用、`./scripts/verify.sh base`、`swiftlint lint --config .swiftlint.yml`、`swift test --package-path ios-app` 与 iOS Simulator `xcodebuild` 构建全绿。

### 2027-01-01 — 对话流连续 Markdown 正文合并 + 纯 UIKit TextKit 2 文本 Cell 自由划选 + 全文「选择文本」Sheet

- **Completed**（纯 iOS 客户端改动，无需重启宿主机 `pipid` 或 `pi-extension`）：
  - **`PipiRuntime` 连续正文合并投影**：
    - 更新 [ChatTranscriptProjection.swift](../ios-app/Sources/PipiRuntime/ChatTranscriptProjection.swift) 与 [ChatTranscriptProjector.swift](../ios-app/Sources/PipiRuntime/ChatTranscriptProjector.swift)：新增 `.assistantMarkdownProse` 分支，自动将相邻纯正文 Markdown 块（`heading` / `paragraph` / `list` / `blockquote` / `thematicBreak`）合并为单一 Cell（`4,000` 字符 / `20` 块软上限保护超长文章虚拟化），`.codeBlock` 与 `.table` 保持独立交互 Cell，流式 33ms 刷新维持尾部单 Cell `O(1)` 重配与跨页锚点稳定。
    - 更新 [ChatTranscriptProjectionTests.swift](../ios-app/Tests/PipiRuntimeTests/ChatTranscriptProjectionTests.swift) 并新增 [ChatTranscriptProseGroupingTests.swift](../ios-app/Tests/PipiRuntimeTests/ChatTranscriptProseGroupingTests.swift) 覆盖跨表格/代码块切分、软上限分片与流式前序冻结。
  - **纯 UIKit TextKit 2 高频文本 Cell（去掉文本层 `UIHostingConfiguration` 包装）**：
    - 新增 [ChatProseAttributedBuilder.swift](../ios-app/Pipi/Features/Chat/ChatProseAttributedBuilder.swift) 与 [ChatProseAttributedBuilder+Formatting.swift](../ios-app/Pipi/Features/Chat/ChatProseAttributedBuilder+Formatting.swift)：基于系统动态字体与语义色将预解析 Markdown 块构建为 TextKit 2 `NSAttributedString`（还原标题层级、行距、嵌套有序/无序/复选框悬挂缩进列表、行内等宽代码、链接、引用块与分割线，以及 Sheet 专用代码块/表格可读文本与原文模式）。
    - 新增 [ChatProseCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatProseCollectionViewCell.swift)：纯 UIKit `UICollectionViewCell` + 非滚动纯 TextKit 2 `ChatProseTextView`（`CAShapeLayer` 绘制 3pt 圆角引用竖条与 0.5pt 全宽分割线），支持原地长按唤起 iOS 蓝点跨段划选，系统编辑菜单扩展「复制整条回复」与「选择全文」，保留 `safeAreaInsets = .zero` 与 `ceil` 同步整点高度护栏。
    - 新增 [ChatUserBubbleCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatUserBubbleCollectionViewCell.swift)：用户消息气泡同样切换为纯 UIKit 连续圆角气泡 + `UITextView`，支持原地局部划选与原生编辑菜单展示时间/发送方式/复制整条/选择全文。
  - **全文「选择文本」Sheet 与接线**：
    - 新增 [ChatMessageSelectTextSheet.swift](../ios-app/Pipi/Features/Chat/ChatMessageSelectTextSheet.swift) 并接线 [ChatTranscriptCellViews.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptCellViews.swift)、`MessageRowView.swift`（已迁纯 UIKit）、[ChatCollectionCoordinator.swift](../ios-app/Pipi/Features/Chat/ChatCollectionCoordinator.swift)、[MessageListView.swift](../ios-app/Pipi/Features/Chat/MessageListView.swift) 与 [ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift)：消息底部操作条新增「选择文本」按钮，代码块/表格/思考/工具长按菜单与正文/气泡编辑菜单均可一键打开单 `UITextView` 全文选择 Sheet（支持「排版 / 原文」切换与跨表格代码块自由划选）。
    - 同步更新 [ios-design.md](ios-design.md) §2.6。
- **Verification**:
  - `./scripts/verify.sh base`、`swiftlint lint --config .swiftlint.yml`（139 文件 0 error / 0 新增 warning）、`swift test --package-path ios-app` 全部套件与 `xcodebuild` iOS Simulator 构建（`BUILD SUCCEEDED`、改动文件 0 警告）全绿。

### 2027-01-01 — 修复对话 GFM 表格表头胶囊样式与多行单元格文字重叠

- **Root Causes**:
  1. 原 `ChatMarkdownView.swift` 将 `.background(PipiColor.bgSurface)` 直接挂在 `GridRow` 上，SwiftUI 将背景拆到逐个单元格并呈现圆角胶囊，列间出现白缝。
  2. 原实现在 `ScrollView(.horizontal)` + `Grid` 内对单元格设置 `.frame(minWidth: 72, maxWidth: 260)`：`ScrollView(.horizontal)` 向下传递 `width: nil` 时，`FlexibleFrame` 将 `width: nil` 透传给 `Text` 测出单行高度后再夹逼宽度至 `260pt`，导致实际渲染换行到 2–3 行时仍按单行行高布局，上下相邻行文字互相叠压。
- **Completed**:
  - 拆分新建 `MarkdownTableView.swift` 并清理 `ChatMarkdownView.swift` 内联旧表格实现（后于同日迁为纯 UIKit [ChatTableCollectionViewCell.swift](../ios-app/Pipi/Features/Chat/ChatTableCollectionViewCell.swift)）：
    - 实现纯同步两阶段自定义 SwiftUI `MarkdownTableLayout`（零 `@State`、零二次测量震荡，兼容 `UICollectionView` `selfSizingInvalidation = .disabled`）：先测自然列宽并夹逼至 `[72, 260]`，再以最终列宽 `ProposedViewSize(width: colWidth, height: nil)` 精确测量每个单元格真实换行行高并取行最大值，彻底消除多行文字叠压与底部裁切。
    - 表头背景改为单层整行铺满 `Rectangle().fill(PipiColor.bgSurface)`（覆盖全表宽与表头全高，由外层卡片连续圆角统一裁切），搭配全宽 `0.5pt` `PipiColor.borderSubtle` 行间分隔线与数据行顶对齐。
    - 借助 `ViewThatFits(in: .horizontal)` 使窄表格自动按比例铺满卡片宽度且免横向滚动，宽表格无缝切换为横向滚动。
- **Verification**:
  - `./scripts/verify.sh base`、`swiftlint lint --config .swiftlint.yml`（133 文件 0 error / 0 新增 warning）、`swift test --package-path ios-app` 全部套件与 `xcodebuild` iOS Simulator 构建（`BUILD SUCCEEDED`、改动文件 0 警告）全绿；并完成宽表多行换行与窄表铺满快照核验。

### 2027-01-01 — 斜杠命令与引用文件双入口独立 Sheet（仿 Antigravity + 底部 Liquid Glass 搜索栏）

- **Completed**（纯 iOS 客户端改动，无需重启宿主机 `pipid` 或 `pi-extension`）：
  - 新增 [ComposerSheetSearchBar.swift](../ios-app/Pipi/Features/Chat/ComposerSheetSearchBar.swift)：底部悬浮单层 Liquid Glass 搜索胶囊（`interactive: false`）与仿 Antigravity 黑白反转横向筛选胶囊栏 `ComposerFilterPillRow`。
  - 新增 [ComposerSlashCommandsSheet.swift](../ios-app/Pipi/Features/Chat/ComposerSlashCommandsSheet.swift)：全高 `NavigationStack` Sheet，右上角原生圆形 `×`，按 `最近使用` / `内置与扩展` / `提示词模板` / `技能` 分组展示（`36×36` 圆角语义图标徽章），多分类自动出现横向筛选胶囊，搜索框通过 `.safeAreaInset(edge: .bottom)` 常驻拇指区并联动 `.scrollDismissesKeyboard(.interactively)`。
  - 新增 [ComposerFileMentionsSheet.swift](../ios-app/Pipi/Features/Chat/ComposerFileMentionsSheet.swift)：全高 `NavigationStack` Sheet，进场立即拉取 `session.search_files(query: "", limit: 100)`，输入 150ms 防抖检索；≥2 个顶层目录时自动显示目录筛选胶囊；`36×36` 扩展名图标徽章 + 文件名 + `head` 截断相对父目录 + 截断提示脚注。
  - 新增 [ChatView+ComposerSheets.swift](../ios-app/Pipi/Features/Chat/ChatView+ComposerSheets.swift) 并最小化接线 [ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift) 与 [ChatView+Composer.swift](../ios-app/Pipi/Features/Chat/ChatView+Composer.swift)：`+` Popover 菜单打开独立 Sheet，选定后智能回填并延迟恢复输入框焦点；直接键入 `/` 与 `@` 的内联 `ComposerAutocompleteTray` 逻辑 100% 保留。
  - 同步更新 [ios-design.md](ios-design.md) §2.6 双入口交互规范。

### 2026-12-31 — 修复消息列表 `UICollectionView` 布局死循环崩溃与 `URLSessionWebSocketConnection.sendPing` 双重恢复崩溃

- **Root Causes（来自真机 WYQ 8 份 `.ips` 崩溃日志 + iOS 27 模拟器逐帧探针 `ProbingCell` 精确复现）**：
  1. **消息列表 `UICollectionView` 100 层 `_updateVisibleCellsNow:` 递归崩溃（5/8 份日志：`11:14` / `11:32` / `22:19` / `22:25` / `22:38`）**：
     - **核心根因（模拟器逐帧探针实锤）**：`MessageListView` 为实现底部 Liquid Glass 输入栏折射使用了 `.ignoresSafeArea(.container, edges: .bottom)`，导致进入顶部/底部安全区的 `UICollectionViewCell` 内 `UIHostingConfiguration` 持续收到随滚动位置变化的 `safeAreaInsets`（`0..34pt`），实测单条 Cell 高度在滚动边界被动态撑大/回缩（`46.33→55.33→71.33→80.33pt`、`312↔346pt`、`+34pt` Home Indicator），叠加 `@3x` 亚像素浮点 ULP 漂移（`.666666668` vs `.666666664`）与 `NSCollectionLayoutGroup.vertical(subitems:)` 跨组重排，在单次 `layoutSubviews()` 内陷入 `_didPerformUpdateVisibleCellsPassWithLayoutOffset:` 100 层无限递归断言；
     - **伴随隐患**：原配置启用了 `selfSizingInvalidation = .enabledIncludingConstraints` 与 `contentInsetsReference = .safeArea`；`scrollViewDidScroll` 在 `layoutSubviews` 期间同步写回 `contentOffset.y` 与 `@State`；首帧 `bottomContentInset` 未等待双 `GeometryChange` 就绪可能短时跳峰；部分 Cell 含无界 `RoundedRectangle`、`ContentUnavailableView`、`EmptyView` 及入列写 `@State`。
  2. **`URLSessionWebSocketConnection.sendPing()` 双重 `CheckedContinuation.resume` 崩溃（3/8 份日志：`08:27` / `16:55` / `18:17`）**：
     - 断网/取消与 Pong 竞态时 `CFNetwork` 可能二次回调 `pongReceiveHandler`，导致 `CheckedContinuation.resume(throwing:)` 触发 `SIGTRAP`。
- **Completed**:
  - [ChatTranscriptCollectionView.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptCollectionView.swift) & [ChatTranscriptCellViews.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptCellViews.swift)：新增专用 `ChatTranscriptCell`（覆写 `safeAreaInsets = .zero`、关闭 `insetsLayoutMarginsFromSafeArea`、`preferredLayoutAttributesFitting` 锁定宽度并向上整点取整 `max(1, ceil(height))`），同时在全部 6 类 `UIHostingConfiguration` 内加 `.ignoresSafeArea()` 双重阻断安全区透传（实测 197 轮滚动扫描高度震荡次数从 14 次降至 **0 次**、自测量调用减少 30%）；改用 `NSCollectionLayoutGroup.horizontal(repeatingSubitem:count:1)` 严格单列单组并防 0 宽负内边距；切换 `selfSizingInvalidation = .disabled` 与 `contentInsetsReference = .none`，追踪 `isInsideLayoutSubviews` 并异步派发 `onLayoutBoundsReady`。
  - [ChatCollectionCoordinator.swift](../ios-app/Pipi/Features/Chat/ChatCollectionCoordinator.swift)、[ChatCollectionCoordinator+Scrolling.swift](../ios-app/Pipi/Features/Chat/ChatCollectionCoordinator+Scrolling.swift) & [MessageListView.swift](../ios-app/Pipi/Features/Chat/MessageListView.swift)：`reconfigureItems` 应用前严格与当前/目标快照求交集防越界崩溃；`scrollToItem` 改用 `collectionView` 实际 `numberOfItems` 守卫；`teardown` 清理 `delegate`/`onLayoutBoundsReady`；`scrollViewDidScroll` 在 `isInsideLayoutSubviews` 短路且 `publishNearBottomIfNeeded` 异步派发；`bottomContentInset` 需双测量均 `> 1` 才生效防首帧跳峰。
  - `ChatMarkdownView.swift`、`ThinkingBlockView.swift`、`ToolCallStepRow.swift` 与 `ChatHistoryHeaderView.swift`：引用竖条改为 `.overlay(alignment: .leading)`，抽离 `CodeBlockCopyButton` 使 `CodeBlockView` 主体零 `@State`、点击复制零重算高亮，横向 `ScrollView` 锁定纵向 `.fixedSize`，替换 `ContentUnavailableView` 并消除所有 `0pt` `EmptyView` Cell。
  - [NetworkPrimitives.swift](../ios-app/Sources/PipiNetwork/NetworkPrimitives.swift)：`URLSessionWebSocketConnection.sendPing()` 使用 `OSAllocatedUnfairLock` 保证 `CheckedContinuation` 严格至多恢复一次。
- **Verification**:
  - `./scripts/verify.sh base`、`swiftlint lint --config .swiftlint.yml`、`swift test --package-path ios-app` 与真机 **WYQ** Debug 签名构建及安装全绿。

### 2026-12-31 — 对话页右上角「更多」菜单、重命名当前会话（`session.rename`）与移除顶部 Diff 横条

- **Completed**:
  - **协议单一事实源与跨语言黄金向量（`protocol/`）**：
    - 更新 [PROTOCOL.md](../protocol/PROTOCOL.md) §3.2、[envelope.schema.json](../protocol/schemas/envelope.schema.json) 与 [protocol_frames.json](../protocol/test-vectors/protocol_frames.json)：新增 `session.rename` 指令（34 个内层消息类型）与 `"session_rename"` 黄金向量，双端 Schema 枚举与往返校验 100% 对齐。
  - **Go 宿主机守护进程（`daemon/`）**：
    - 更新 [types.go](../daemon/internal/protocol/types.go)、[protocol_test.go](../daemon/internal/protocol/protocol_test.go)、[provider.go](../daemon/internal/agent/provider.go)、[title.go](../daemon/internal/agent/title.go)、[pi_rpc.go](../daemon/internal/agent/pi_rpc.go)、[pi_bridge.go](../daemon/internal/agent/pi_bridge.go)、[hub.go](../daemon/internal/hub/hub.go) 与 [hub_test.go](../daemon/internal/hub/hub_test.go)：新增 `SessionTitleUpdater` 接口、`NormalizeExplicitSessionTitle`（单行空白折叠 + 120 runes 上限）及 `handleSessionRename`，同时支持活跃会话（同步活跃句柄防后续事件回冲 + 持久化 SQLite）与历史 SQLite 会话，返回 `ack` 并广播 `session.updated`；顺手让 `handleSessionOpenDiffReview` 亦支持历史非随手聊会话查询工作区 Diff。
  - **iOS Core SPM（`ios-app/Sources/`）**：
    - 更新 [ProtocolConstants.swift](../ios-app/Sources/PipiProtocol/ProtocolConstants.swift)、新增 [SessionRenamePayload.swift](../ios-app/Sources/PipiProtocol/SessionRenamePayload.swift) 与 [WorkspaceCoordinatorError.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinatorError.swift)、更新 [WorkspaceCoordinator+Pagination.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator+Pagination.swift)、[PipiProtocolTests.swift](../ios-app/Tests/PipiProtocolTests/PipiProtocolTests.swift) 与新增 [SessionRenameCoordinatorTests.swift](../ios-app/Tests/PipiRuntimeTests/SessionRenameCoordinatorTests.swift)：实现 `renameSession(_:title:)`，同步更新内存快照与离线 `SessionCacheStore`，并将旧版宿主机 `unsupported message type` 映射为友好中文升级提示。
  - **iOS 对话页 UI（`ios-app/Pipi/`）与文档**：
    - 删除 `ios-app/Pipi/Features/Chat/GitStatusBar.swift` 并从 [ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift) `topBannersSection` 彻底移除顶部 Diff 横条（仅在存在待审计划时保留悬浮横幅）。
    - 新增 [ChatMoreMenu.swift](../ios-app/Pipi/Features/Chat/ChatMoreMenu.swift) 并接入 [ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift) 与 [AppStore+Workspace.swift](../ios-app/Pipi/App/AppStore+Workspace.swift)：右上角 `ToolbarItemGroup(placement: .topBarTrailing)` 新增系统原生液态玻璃 `···` 更多菜单（非随手聊项目展示「查看 Diff」/「查看 Diff（N）」，所有会话展示「重命名会话」触发原生 `.alert` 输入框）；顶栏主标题优先展示当前会话标题并在副标题保留项目名与主机归属。
    - 同步更新 [ios-design.md](ios-design.md) §2.6 与 §3.2。
- **Verification**:
  - `./scripts/verify.sh base`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
  - `./scripts/verify.sh go`（Go `1.27.5`）：`relay/` 与 `daemon/` 全部包 `go vet`、`go test -race ./...`（含 `TestHubSessionRenameActiveAndHistorical`）与 `golangci-lint`（`0 issues`）全绿。
  - `swiftlint lint --config .swiftlint.yml`：120 个文件 **0 error / 0 新增 warning**（仅保留旧基线 1 条 `RelayWSTransport+Lifecycle.swift` 复杂度 warning）。
  - `swift test --package-path ios-app`：**73/73** 全绿（含新增 `SessionRenameCoordinatorTests` 2 项测试）。
  - iOS Simulator `xcodebuild`：**`BUILD SUCCEEDED`**（Swift 6 严格并发 0 新增警告）。

### 2026-12-31 — 会话列表标题自动派生、历史回填与误导性「暂无消息」清理

- **Completed**:
  - **Go 守护进程（`daemon/`）**：
    - 新增 [title.go](../daemon/internal/agent/title.go) 与 [title_test.go](../daemon/internal/agent/title_test.go)：提供 `IsDefaultSessionTitle`、`DeriveTitleFromPrompt`（单行清洗、去代码围栏与首行命令前缀、UTF-8 48 runes 安全截断）与 `ExtractTitleFromSessionFile`（`session_info.name` > 首条 `user`/`bashExecution`）。
    - 更新 [pi_rpc.go](../daemon/internal/agent/pi_rpc.go)、[pi_bridge.go](../daemon/internal/agent/pi_bridge.go)、[start.go](../daemon/cmd/pipid/start.go) 与 [agent_test.go](../daemon/internal/agent/agent_test.go)：新建/注册无标题会话不再硬编码写成 `projectName`，且重连与状态更新严禁以空/项目名覆写已有有效标题。
    - 更新 [store.go](../daemon/internal/store/store.go)、[hub.go](../daemon/internal/hub/hub.go) 与 [hub_test.go](../daemon/internal/hub/hub_test.go)：`UpsertSession` 保护非空标题不被空串覆盖；收到首条 `user_message` 时自动派生标题并实时广播 `session.updated`；新增 `FindFirstUserMessageText` 与 `UpdateSessionTitle`，在 `listSessionSummaries` 中对存量 `title == project_name` 历史记录惰性回填一次并写回 SQLite（优先查 `session_events`，无事件时查沙箱校验后的 `session_file`）。
  - **终端扩展（`pi-extension/`）**：
    - 更新 [types.ts](../pi-extension/src/types.ts)、[history-sync.ts](../pi-extension/src/history-sync.ts)、[index.ts](../pi-extension/src/index.ts) 与 [bridge-client.test.ts](../pi-extension/test/bridge-client.test.ts)：新增 `deriveTitleFromPrompt` 与 `extractSessionTitle`，移除 `bridge.register` 中 `path.basename(cwd)` 写死逻辑，并在首条用户输入与终端 `/name` 变更时经 `updateSessionMetadata({ title })` 实时同步。
  - **iOS 客户端（`ios-app/`）**：
    - 更新 [ChatStreamModels.swift](../ios-app/Sources/PipiRuntime/ChatStreamModels.swift)、[SessionKey.swift](../ios-app/Sources/PipiRuntime/SessionKey.swift)、[ProjectSessionGroupCard.swift](../ios-app/Pipi/Features/Home/ProjectSessionGroupCard.swift) 与 [WorkspaceGroupingAndFileSystemTests.swift](../ios-app/Tests/PipiRuntimeTests/WorkspaceGroupingAndFileSystemTests.swift)：统一按 `显式/派生标题 > 内存流首条用户提问（兼容旧版宿主机） > 空会话「新会话」/「随手聊会话」` 解析，不再重复显示项目名；对 `latestSeq > 0` 但尚未点进加载的会话隐藏误导性 `暂无消息` 副标题行。
- **Verification**:
  - `./scripts/verify.sh base`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
  - `./scripts/verify.sh go`（Go `1.27.5`）：`relay/` 与 `daemon/` 全部包 `go vet`、`go test -race ./...` 与 `golangci-lint`（`0 issues`）全绿。
  - `./scripts/verify.sh ts`：`pi-extension` `tsc --noEmit`、`npm run build` 与 `node --test` **32/32** 全通过。
  - `swiftlint`（117 文件 0 error / 0 新增 warning）、`swift test --package-path ios-app`（**71/71** 全绿）与 iOS Simulator `xcodebuild`（`BUILD SUCCEEDED`）全部通过。

### 2026-12-31 — 会话消息列表（`MessageListView`）迁移至 `UICollectionView` + `UIHostingConfiguration` 块级真复用

- **Completed**:
  - **`PipiRuntime` 纯 Swift 扁平投影、增量 Diff 与滚动度量层**：
    - 新增 [ChatTranscriptProjection.swift](../ios-app/Sources/PipiRuntime/ChatTranscriptProjection.swift) 与 [ChatTranscriptProjector.swift](../ios-app/Sources/PipiRuntime/ChatTranscriptProjector.swift)：将 `SessionStreamState` 确定性投影为块级 `ChatTranscriptItem`（含 `Set<String>` 唯一性护栏、同助手内 `12pt` / 跨消息 `16pt` 间距层级、外置 `ChatTranscriptExpansionState` 及 `ChatScrollMetrics`）；流式更新时通过 `ChatTranscriptAssistantMeta` 延迟查询与增量 `planUpdate` 实现尾部单块 `O(1)` `reconfigureItems`；提供 `resolvePaginationAnchor` 同时覆盖常规前置（`preserveMinY`）与跨页同段合并（`preserveMaxY`）。
    - 新增 [ChatTranscriptProjectionTests.swift](../ios-app/Tests/PipiRuntimeTests/ChatTranscriptProjectionTests.swift)（7 项 `Swift Testing` 单测覆盖全量投影、双 Spinner 去重、33ms 流式 `O(1)` 单块 Diff、工具 `1→2` 步展开延续、正常/跨页合并锚点解析与滚动几何阈值）。
  - **iOS `Chat/` 原子 Cell 解耦与 `UICollectionView` 桥接**：
    - 更新 [ChatSessionViewModel.swift](../ios-app/Pipi/Features/Chat/ChatSessionViewModel.swift)、`ThinkingBlockView.swift`、`ToolCallViews.swift`、新增 `ToolCallStepRow.swift`、更新 `ChatMarkdownView.swift` 与 `MessageRowView.swift`：将思考块、工具组/单步及超长输出「显示全部」展开态提升至会话级 ViewModel，消除 Cell 滑出复用丢状态或串号；拆出 `ChatMarkdownBlockView`、`ChatUserBubbleCellView`、`ChatSystemErrorCellView`、`AssistantCopyActionBar` 与按需查询上下文菜单。
    - 新增 [ChatTranscriptCollectionView.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptCollectionView.swift)、[ChatTranscriptCellViews.swift](../ios-app/Pipi/Features/Chat/ChatTranscriptCellViews.swift)、[ChatCollectionCoordinator.swift](../ios-app/Pipi/Features/Chat/ChatCollectionCoordinator.swift) 与 [ChatCollectionCoordinator+Scrolling.swift](../ios-app/Pipi/Features/Chat/ChatCollectionCoordinator+Scrolling.swift)，重构 [MessageListView.swift](../ios-app/Pipi/Features/Chat/MessageListView.swift) 并接入 [ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift)：彻底移除 `ScrollViewReader + LazyVStack`，采用 `UICollectionViewCompositionalLayout`（自适应 `680pt` 居中阅读列）、6 类同构 `CellRegistration`（`UIHostingConfiguration` `.margins(.all, 0)`）、通过安全区/穿透高度差精确注入 `contentInset.bottom` 与滚动条边距（保持 iOS 26 Liquid Glass 输入栏折射且零遮挡）、未满屏自动补拉（180ms 防抖、最多 3 页，兼容未升级事件压缩的旧版 `pipid`）、两阶段 `layoutIfNeeded()` 跨页 `0.0pt` 锚点补偿及上滑手势保护。
  - **文档**：同步更新 [ios-design.md](ios-design.md) §2.6 与 §3.2。
- **Verification**:
  - `./scripts/verify.sh base`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
  - `swiftlint lint --config .swiftlint.yml`：117 个文件 **0 error / 0 新增 warning**（仅保留旧基线 1 条 `RelayWSTransport+Lifecycle.swift` 复杂度 warning）。
  - `swift test --package-path ios-app`：**70 项 Swift Testing 全通过**（含新增 8 项 `ChatTranscriptProjectionTests` / `ChatScrollMetricsTests`）。
  - `xcodebuild` Simulator 与真机 **WYQ**（iPhone 16 Plus，`00008140-0016798C2682801C`）Debug 签名构建与安装全部成功（Swift 6 严格并发 0 新增警告）。

### 2026-12-31 — 会话页全链路审计与三阶段优化（`CHAT-01` 终端输入/历史同步与 RPC 回合修正、`CHAT-02` 贴顶布局与子页保活、`CHAT-03` 微批零闪回放与流式 `O(1)` 管线）

- **Completed**:
  - **`CHAT-01`（电脑端双向输入同步、已有会话历史回填与 RPC 多步回合修正）**：
    - [history-sync.ts](../pi-extension/src/history-sync.ts)（新建）、[types.ts](../pi-extension/src/types.ts)、[bridge-client.ts](../pi-extension/src/bridge-client.ts) 与 [index.ts](../pi-extension/src/index.ts)：实时同步终端普通提问、运行中插话与 `!shell` 快捷命令（含输出与退出状态），通过 `pendingRemoteMessages` 防回声队列消除手机指令双气泡；首次连接且 `latestSeq === 0` 时从 `sessionFile`（或 `getBranch()`/`getEntries()`）幂等回填尾部历史（最多 60 条消息 / 100 条事件，重连不重复）。
    - [pi_rpc.go](../daemon/internal/agent/pi_rpc.go)：引入 `inAgentRun` 状态，避免多步工具循环内部的 `turn_start`/`turn_end` 引发 `running ↔ idle` 闪切（同时兼容仅发 `turn_start`/`turn_end` 的旧测试桩）。
    - 新增单测：[bridge-client.test.ts](../pi-extension/test/bridge-client.test.ts) 与 [agent_test.go](../daemon/internal/agent/agent_test.go)（`TestPiRPCMultiStepAgentRunStaysRunning`）。
  - **`CHAT-02`（贴顶布局、弹窗/键盘防错位与子页不断流）**：
    - [AppStore.swift](../ios-app/Pipi/App/AppStore.swift)、[DeepLinkRouter.swift](../ios-app/Pipi/App/DeepLinkRouter.swift) 与 [HomeView.swift](../ios-app/Pipi/Features/Home/HomeView.swift)：`NavigationPath` 升级为类型安全 `[AppRoute]` 路由栈；`WorkspaceCoordinator.attachSession` 已挂载且无缺口时直接复用。
    - [ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift)、[ChatChromeViews.swift](../ios-app/Pipi/Features/Chat/ChatChromeViews.swift)（拆分新建）与 [ComposerBar.swift](../ios-app/Pipi/Features/Chat/ComposerBar.swift)：根容器改为顶部对齐 `VStack`，将 `ChatScrollToBottomButton` 彻底移出 `safeAreaInset` 改为 `overlay` 消除 46pt 视口弹簧震荡；发送及弹半屏 `UIRequestSheet` 前释放焦点；Push `PlanReview`/`DiffReview` 子页时保留订阅不断流；补充 `.navigationTitle` 与顶部横幅平滑过渡。
    - [MessageListView.swift](../ios-app/Pipi/Features/Chat/MessageListView.swift)：`.defaultScrollAnchor(.top)` + 零间距顶底锚点、内容未满一屏时禁滚底并在键盘/弹窗收起后自动贴顶归位、`.onScrollPhaseChange` 手势保护防抢滚动条。
  - **`CHAT-03`（微批零闪回放、会话级 `@Observable` 隔离与 `O(1)` 流式渲染）**：
    - [WorkspaceCoordinator.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator.swift) & [WorkspaceCoordinator+Events.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator+Events.swift)：快照集合稳定排序 + 16ms 流式微批合帧发布（进场回放 50 条历史一步渲染）。
    - [AppStore+Workspace.swift](../ios-app/Pipi/App/AppStore+Workspace.swift) & [ChatSessionViewModel.swift](../ios-app/Pipi/Features/Chat/ChatSessionViewModel.swift)（新建）：纯 `streamsByKey` 流式更新时首页分组缓存 500ms 节流；`ChatView` 改为订阅会话级弱引用切片 `ChatSessionViewModel`（按值相等门控）。
    - [ChatMarkdownModels.swift](../ios-app/Sources/PipiMarkdown/ChatMarkdownModels.swift)、[PlanMarkdownModels.swift](../ios-app/Sources/PipiMarkdown/PlanMarkdownModels.swift) & [ChatMarkdownParser.swift](../ios-app/Sources/PipiMarkdown/ChatMarkdownParser.swift)：后台预解析 `Foundation.AttributedString`（彻底移出 `View.body`）、增量分块解析 `parseIncremental`（复用前序已闭合块与语法高亮 Token，含 `prevTailBlockCount` 精确边界与半截围栏预判）与语义类型 Block ID。
    - [SessionStreamReducer.swift](../ios-app/Sources/PipiRuntime/SessionStreamReducer.swift)、[ChatStreamModels+Mutations.swift](../ios-app/Sources/PipiRuntime/ChatStreamModels+Mutations.swift)、`ToolCallViews.swift`、`ChatMarkdownView.swift`、`MessageRowView.swift` & [UIRequestSheet.swift](../ios-app/Pipi/Features/Chat/UIRequestSheet.swift)：消除 `turn_start` 空气泡、统一 `tool_<firstId>` 身份与 `ToolRunCardView`（1→2 步不断开折叠态）、8,000 字符工具输出首尾折叠（复制保留全文）、修复横向 `ScrollView` 内 `maxWidth: .infinity`、`CodeBlockView` 高亮缓存、`MessageRowView: Equatable`（`nonisolated static func ==`）与重复 Spinner 收敛。
    - 新增单测：[ChatMarkdownTests.swift](../ios-app/Tests/PipiMarkdownTests/ChatMarkdownTests.swift) 与 [DeltaCoalescerAndReducerTests.swift](../ios-app/Tests/PipiRuntimeTests/DeltaCoalescerAndReducerTests.swift)。
  - **已结束会话历史工具调用旋转卡死修复**：
    - [ChatStreamModels.swift](../ios-app/Sources/PipiRuntime/ChatStreamModels.swift)、[ChatStreamModels+Mutations.swift](../ios-app/Sources/PipiRuntime/ChatStreamModels+Mutations.swift)、[SessionStreamReducer.swift](../ios-app/Sources/PipiRuntime/SessionStreamReducer.swift)、[SessionStreamReducer+Pagination.swift](../ios-app/Sources/PipiRuntime/SessionStreamReducer+Pagination.swift) 与 [WorkspaceCoordinator+Events.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator+Events.swift)：新增 `deferredToolsById` 缓存跨分页拆分的 `tool_output`/`tool_end`，在上滑加载更早页时精确回填真实状态、耗时与预览；在 `finalizeStreaming()`、跨页合入已完结助手轮次及切换后续 `thinking`/`text` 块时自动收口孤儿 `.running` 工具，并在 `summary.state` 已终态（`.idle`/`.closed`/`.error`）且 `latestSeq > 0 && lastAppliedSeq == latestSeq` 追平时兜底收口遗留流式态。
    - [history-sync.ts](../pi-extension/src/history-sync.ts)：历史回填尾部切片若存在缺失 `toolResult` 的旧 `toolCall`，补充兜底 `tool_end` 事件，防止历史记录源头产生孤儿工具。
    - 新增单测：[DeltaCoalescerAndReducerTests.swift](../ios-app/Tests/PipiRuntimeTests/DeltaCoalescerAndReducerTests.swift)（`crossPageSplitToolReconciliationAndOrphanFinalization`）。
  - **重复用户气泡修复 + 历史事件合并压缩与批量回放升级**：
    - [index.ts](../pi-extension/src/index.ts)、[history-sync.ts](../pi-extension/src/history-sync.ts) 与 [bridge-client.test.ts](../pi-extension/test/bridge-client.test.ts)：引入 `handledBeforeAgentStartUser` 与 `lastMessageStartUser` 精确配对状态，彻底修复手机发消息时 `before_agent_start` 提前消费防回声队列导致 `message_start` 重复补发第二条用户气泡（以及终端慢钩子 >150ms 触发双气泡）的问题；同步将旧会话历史回填上限适度提升至 `100 条消息 / 200 条事件`。
    - [PROTOCOL.md](../protocol/PROTOCOL.md)、[compaction.go](../daemon/internal/store/compaction.go)（新建）、[compaction_test.go](../daemon/internal/store/compaction_test.go)（新建）、[hub.go](../daemon/internal/hub/hub.go) 与 [hub_test.go](../daemon/internal/hub/hub_test.go)：实现 `ListCompactedSessionEventsBefore`，在查询历史时实时合并同 `turnId` 连续 `text_delta`/`thinking_delta` 与同 `toolCallId` 连续 `tool_output` 并保留原始最小 `earliestSeq`；将 `session.attach(lastSeq: 0)` 改为单帧打包的 `session.events_page`（最多 1000 条压缩事件 / 10000 原始行 / 1.5MB 字节熔断，彻底规避 `pipi-relay` 256 队列丢帧）；`session.get_events` 向上翻页默认提升至 500 条压缩事件并受 1.5MB 字节熔断保护。
    - [SessionStreamReducer+Pagination.swift](../ios-app/Sources/PipiRuntime/SessionStreamReducer+Pagination.swift)、[WorkspaceCoordinator+Events.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator+Events.swift)、[WorkspaceCoordinator+Pagination.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator+Pagination.swift)、[AppStore+Workspace.swift](../ios-app/Pipi/App/AppStore+Workspace.swift) 与 [BatchedHistoryReplayTests.swift](../ios-app/Tests/PipiRuntimeTests/BatchedHistoryReplayTests.swift)（新建）：适配首次批量 `session.events_page`（保留压缩后的精确 `earliestSeq` 与运行中会话流式状态、避免无谓递增 `prependGeneration`），向上翻页默认 `limit` 调至 `500`。
- **Verification**:
  - `./scripts/verify.sh base`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
  - `pi-extension`：`npm run typecheck && npm run build` 0 错误；排除 `~/.local/bin` 后 `node --test pi-extension/dist/test/*.test.js` **31/31** 全通过；已同步 `dist/src/{index,history-sync,bridge-client,ui-bridge,types}.{js,d.ts}` 至本机 `/Users/wyq/.pi/agent/npm/node_modules/pi-pipi/dist/src/`（SHA-256 核对一致，保留其 `package.json` 为 `0.2.3`）。
  - `./scripts/verify.sh go`（Go `1.27.5`）：`relay/` 与 `daemon/` 全部包 `go vet`、`go test -race ./...` 与 `golangci-lint`（`0 issues`）全绿；已重新编译安装 `/Users/wyq/.local/bin/pipid`（`v0.2.3-local`）并重启本机 `com.pipi.pipid` 服务。
  - `./scripts/verify.sh ios`：`swiftlint` 109 文件 **0 error / 0 新增 warning**（仅保留旧基线 1 条 `RelayWSTransport+Lifecycle.swift` 复杂度 warning）、**62 项 Swift Testing 全通过**（`7+28+5+8+9+5`）、iOS Simulator **`BUILD SUCCEEDED`**。
  - 真机 **WYQ**（iPhone 16 Plus，`00008140-0016798C2682801C`）Debug 包编译签名并安装完成（`com.wyq.pipi`）。
- **Next Session Notes**:
  - 重启终端 `pi` 以加载同步后的 `pi-pipi` 扩展，随后在真机上验收终端输入/`!shell` 同步、少消息贴顶/弹窗稳定及长流式零闪动体验。

### 2026-12-30 — 修复移动端权限审核弹窗重复弹出问题（`PiUIBridge` 结构化同屏校验 + 光标校验自动确认，`pi-pipi` `0.2.4`）

- **Completed**:
  - **`pi-extension/src/ui-bridge.ts`**：
    - 用结构化语义比对 `isSameSelectionStep` 替换原有整屏文本相等比对（`afterSig === proj.screenSignature`），忽略 `▶` 光标位移与预备确认提示行变化，同时对模式切换（如 `(r)` 跳转 `input`）或问题文案变化（连续同选项向导）仍准确判定为新步骤。
    - 重构 `wrapCustom` 自动确认状态机：`hotkey` 模式下仅在校验电脑端光标 `▶` 已落到目标选项后补发 `\r`（若组件严格要求双击热键则有限补发一次目标热键）；若光标未移动则绝不盲发 `\r`（消除误确认默认允许项风险），先安全重按热键再按带光标校验的方向键兜底。
    - 加固 `list` 模式：发送方向键前实时重读当前光标位置以防终端侧光标漂移，并在光标已命中目标项时支持单次二次确认收敛。
  - **`pi-extension/test/ui-bridge.test.ts`**：新增 3 组共 7 个边界用例，覆盖光标移动 + 预备提示热键弹窗、默认项预备提示、严格双击热键、忽略热键防误确认安全护栏、先选中再进多步 `input`、同选项连续独立提问防误自动确认、以及 `list` 光标漂移与二段确认。
  - **版本准备**：[package.json](../pi-extension/package.json)、[package-lock.json](../pi-extension/package-lock.json) 与 [daemon-manager.ts](../pi-extension/src/daemon-manager.ts)（`FALLBACK_PACKAGE_VERSION`）同步升至 `0.2.4`，并重新编译 `pi-extension/dist/`。
- **Verification**:
  - `./scripts/verify.sh base`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
  - `./scripts/verify.sh go`：`relay/` 与 `daemon/` `go vet`、`go test -race ./...` 与 `golangci-lint`（`0 issues`）通过。
  - `pi-extension`：`npm run typecheck` 0 错误、`npm run build` 成功、排除 `~/.local/bin` 环境变量后 `node --test pi-extension/dist/test/*.test.js` **30/30** 全部通过（含 `ui-bridge.test.js` 6/6）。
  - `./scripts/verify.sh ios`：`swiftlint` 106 文件 0 error / 0 新增 warning、`swift test` 全通过、iOS Simulator `xcodebuild` **`BUILD SUCCEEDED`**。
- **Next Session Notes**:
  - 发布 `pi-pipi@0.2.4` 时建议同步推送 `v0.2.4` git tag，触发 `.github/workflows/release.yml` 一起构建发布 `pipid` `v0.2.4` Release 与 npm 包。

### 2026-12-30 — 会话页消息区全面重构（交错时间线、完整 GFM 表格与语法高亮、初载防闪烁与翻页保位）

- **Completed**:
  - **`PipiMarkdown`（`ios-app/Sources/PipiMarkdown/`）**：
    - 新增 [ChatMarkdownModels.swift](../ios-app/Sources/PipiMarkdown/ChatMarkdownModels.swift)、[ChatMarkdownParser.swift](../ios-app/Sources/PipiMarkdown/ChatMarkdownParser.swift) 与零依赖词法着色器 [CodeSyntaxHighlighter.swift](../ios-app/Sources/PipiMarkdown/CodeSyntaxHighlighter.swift)，在后台预解析标题、列表/任务框、引用、分割线、横向可滑 GFM 表格与 Swift/Go/TS/JS/Python/JSON/Bash 语义高亮 Token（>20,000 字符安全回退 `.plain`）。
  - **`PipiRuntime`（`ios-app/Sources/PipiRuntime/`）**：
    - [Package.swift](../ios-app/Package.swift)：`PipiRuntime` 新增对同仓 `PipiMarkdown` 的单向依赖。
    - [DeltaCoalescer.swift](../ios-app/Sources/PipiRuntime/DeltaCoalescer.swift)：`thinking_delta ↔ text_delta` 交替时主动刷出缓冲屏障，保序不串块。
    - [ChatStreamModels.swift](../ios-app/Sources/PipiRuntime/ChatStreamModels.swift) & [ChatStreamModels+Mutations.swift](../ios-app/Sources/PipiRuntime/ChatStreamModels+Mutations.swift)：助手消息升级为有序 `blocks` + 预聚合 `renderEntries`（连续 2+ 工具聚合成 `.toolGroup`，单工具保持 `.singleTool`），提供 `firstAnchorId` 与 `copyableResponseText`。
    - [SessionStreamReducer.swift](../ios-app/Sources/PipiRuntime/SessionStreamReducer.swift)、[SessionStreamReducer+Pagination.swift](../ios-app/Sources/PipiRuntime/SessionStreamReducer+Pagination.swift)：支持交错事件归约、跨页同 turn 助手 `blocks` 边界合并并推进 `prependGeneration`；[WorkspaceCoordinator.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator.swift) & [WorkspaceCoordinator+Events.swift](../ios-app/Sources/PipiRuntime/WorkspaceCoordinator+Events.swift) 维护 `isInitialSyncing`（按空会话 `ack`、首事件抵达、离线与 600ms 兜底精确收口）。
  - **iOS Chat UI（`ios-app/Pipi/`）**：
    - [PipiColor.swift](../ios-app/Pipi/DesignSystem/PipiColor.swift)：新增基于 Apple 系统动态色的 `syntax*` 语义色 Token。
    - 拆分并重塑 `ThinkingBlockView.swift`（无框固定标题收起行 + 左竖线展开引文）、`ToolCallViews.swift`（语义工具图标 + 单卡/连续步骤组 + 失败红框高亮 + 展开复制与自动换行）、`ChatMarkdownView.swift`（完整 GFM + 横滑表格 + 语法高亮代码块）、`MessageRowView.swift`（交错渲染 + 已完成助手回复底部克制复制条，保持用户气泡既有精简规范）、[MessageListView.swift](../ios-app/Pipi/Features/Chat/MessageListView.swift)（初载轻加载态 + 原生 `ContentUnavailableView` 空态 + `prependGeneration` 锚点保位）、[ChatView.swift](../ios-app/Pipi/Features/Chat/ChatView.swift) 与 [AppStore+Preview.swift](../ios-app/Pipi/App/AppStore+Preview.swift)。
- **Verification**:
  - `./scripts/verify.sh base` 通过（密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接）。
  - `swiftlint lint --config .swiftlint.yml` 106 文件 **0 error / 0 新增 warning**（仅保留旧基线 1 条 `RelayWSTransport+Lifecycle.swift` 复杂度 warning）。
  - `cd ios-app && swift test` **58 项 Swift Testing 全通过**（`7+25+5+8+8+5`，新增 5 项覆盖 GFM 表格/高亮、交错时间线与工具聚合、跨页保位、初载态收口）。
  - `xcodebuild -project ios-app/Pipi.xcodeproj -scheme Pipi -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build` **`BUILD SUCCEEDED`（Swift 6 严格并发 0 警告）**。
  - 真机 WYQ（iPhone 16 Plus，`00008140-0016798C2682801C`）Debug 包编译签名并安装完成（`com.wyq.pipi`）。

### 2026-12-29 — 首页与主机专属会话列表原生 `List` 重构、系统动画与防闪动优化

- **Completed**:
  - **原生分组列表与行级虚拟化（`ios-app/Pipi/Features/Home/`）**：
    - `WorkspaceSessionFeedView.swift`：由 `ScrollView` + `LazyVStack` + 非懒加载内层 `VStack` 重构为系统原生 `List(.insetGrouped)`；每个项目分组对应独立可折叠 `Section`，所有待处理项与会话行直接作为 `List` 一元顶层行，支持真正行级虚拟化、原生按压反馈、自动分割线对齐与 `.contentMargins(.bottom, ...)` 避让悬浮 `+` 按钮。
    - `ProjectSessionGroupCard.swift` & `HomeWorkspaceComponents.swift`：拆分为 `ProjectSessionSectionHeader`、`WorkspaceSessionRow`、`WorkspaceHostTag` 与一元 `PendingActionListRow`，清理未使用的 `SessionRowCard`；`HostFilterChips` 增加 `.scrollClipDisabled()` 贴合分组边距并支持平滑选中切换。
  - **系统动画与零闪动状态流（`ios-app/Pipi/App/` & `HomeView.swift` / `HostSessionsView.swift`）**：
    - `WorkspaceSessionFeedView.swift`：按 `FeedAnimationKey`（待处理项、分组与会话顺序/状态/徽标/草稿、离线提示、折叠状态）统一接入 `PipiMotion.standard(reduceMotion:)` 列表动画，同时隔离高频流式摘要文本的文字变形闪动，且跳过首帧出现动画。
    - `AppStore.swift`、`AppStore+Workspace.swift`、`AppStore+Transport.swift`：新增 `HostRuntimeStatus.isConnecting` / `isConfirmedOffline` 与 `hasConnectingHosts`；`bootstrap()` 原子加载已配对主机、本地会话缓存与初始 `.connecting` 状态后再解锁首页展示；`workspace` 变更时通过 `refreshWorkspaceFeedCache` 仅在列表投影真正变化时写回缓存属性，隔离 `streamsByKey` 高频流式合帧对首页/主机页的无谓重绘。
    - `HomeView.swift` & `HostSessionsView.swift`：冷启动等待 `isBootstrapped` 消除扫码空态闪现；区分「连接中」与「已确认离线」消除回前台闪现离线横幅；空态改为原生 `ContentUnavailableView`；首页下拉刷新统一复用 `refreshHostsOnPull()`（同时支持离线重连探测与在线快照刷新）。
- **Verification**:
  - `./scripts/verify.sh base` 与 `./scripts/verify.sh ios`（SwiftLint 97 文件 0 error / 0 新增 warning、53 项 Swift Testing 全通过、iOS Simulator `BUILD SUCCEEDED`）全绿。
  - 真机 WYQ（iPhone 16 Plus，`00008140-0016798C2682801C`）Debug 包编译签名并安装完成。

### 2026-12-29 — 主机专属会话页、SQLite 历史会话（含无缝续聊）与首页项目列表复用

- **Completed**:
  - **协议单一事实源与黄金向量（`protocol/`）**：
    - `protocol/PROTOCOL.md`：更新 §3.2 `session.list` / `session.attach` / `session.prompt`（返回全部活跃 + 最近 100 条 SQLite 历史会话；支持挂载历史会话回放；对 `resumable: true` 的历史会话发送 `session.prompt` 透明唤醒续聊），§3.3 A `SessionSummary` 新增可选 `resumable`（默认 `false`，省略序列化），§5 `bridge.register` 新增可选 `sessionFile`。
    - `protocol/test-vectors/protocol_frames.json`：新增 `session_snapshot_with_history` 黄金向量，同步覆盖 Go 与 Swift 双向编解码。
  - **Go 守护进程（`daemon/`）**：
    - `internal/protocol/types.go` & `protocol_test.go`：`SessionSummary` 新增 `Resumable bool`。
    - `internal/store/store.go` & `store_test.go`：`sessions` 表新增 `is_scratchpad` 与 `session_file`（含幂等 `ensureSessionColumns()` 升级旧库）；`UpsertSession` 保留已有非空 `session_file` 与 `is_scratchpad`；新增 `ListRecentSessions(ctx, limit)`。
    - `internal/agent/sandbox.go`、`provider.go`、`pi_rpc.go`、`pi_bridge.go`：新增 `DefaultPiSessionsDir()` 与 `ValidateResumeSessionFile()`（`EvalSymlinks`、`!IsSensitivePath`、常规 `.jsonl` 文件、受限目录白名单）；支持 `TrustedResumeFile`、`InitialSeq` 与 `SessionFileProvider`，`pi_rpc` 从 `get_state` 采集 `sessionFile`，`pi_bridge` 从 `bridge.register` 采集 `sessionFile`。
    - `internal/hub/hub.go` & `hub_test.go`：`session.list` 合并活跃内存会话与 SQLite 最近 100 条历史（统一归一化为 `closed` 并计算 `resumable`）；`session.attach` 兼容 SQLite 历史回放；`session.prompt` 支持对 `resumable` 历史会话透明恢复原 `sessionId` 并延续 `latest_seq`（并发防重入），对不可恢复历史返回 `PI_START_FAILED`（避免误删条目）。
  - **TypeScript 扩展（`pi-extension/`）**：`src/types.ts`、`src/bridge-client.ts`、`src/index.ts` 上报可选 `sessionFile`，补齐 `test/bridge-client.test.ts` 断言。
  - **iOS Core SPM（`ios-app/Sources/`）**：
    - `PipiProtocol`：`SessionSummary` 新增 `resumable: Bool` 并通过 `session_snapshot_with_history` 黄金向量校验。
    - `PipiStorage`：新增 `SessionCacheStore.swift`（Swift 6 `actor`，`isExcludedFromBackup = true`，每台主机保留全部活跃 + 最近 100 条历史，解绑自动清除）与单测。
    - `PipiRuntime`：`sortedSessions` / `groupedSessions` 默认包含历史会话；新增 `pendingActions(for:)`；`WorkspaceCoordinator` 集成缓存冷启动恢复、同步更新与解绑清理，且收到 `.closed` 时保持 `attachedSessionKey`。
  - **iOS App UI（`ios-app/Pipi/`）**：
    - 新增 `HostConnectionDetailsSheet.swift`、`WorkspaceSessionFeedView.swift`、`HostSessionsView.swift`；`AppRoute` 新增 `.hostSessions(String)`。
    - `HostsManageView` 整行点击进入 `HostSessionsView`，移除行内 `info.circle` 与多机「会话」按钮；`HostSessionsView` 复用 `WorkspaceSessionFeedView` 展示当前主机待处理条与按项目分组的活跃+历史会话，右上角原生 `info.circle` 弹出主机连接详情 Sheet，支持下拉重连/刷新与锁定当前主机的 `+` 新建。
    - `HomeView` 复用 `WorkspaceSessionFeedView`（保留多机筛选与离线缓存提示）；`ProjectSessionGroupCard` 用静音空心圆环区分历史会话；`CreateSessionSheet` 新增 `lockedHostId`；`ChatView` 支持可续聊历史直接发送唤醒、无恢复上下文旧历史在线展示只读底栏与「新建会话」按钮、离线仍可进入编辑草稿。
  - **文档**：同步更新 `docs/ios-design.md` §2.6。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" && make verify` **100% 全绿**（`ALL APPLICABLE GATES PASSED`）：
    - `[base]`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接通过。
    - `[go]`：`relay` 与 `daemon` 全部包 `-race` 与 `golangci-lint`（`0 issues`）通过。
    - `[ts]`：`pi-extension` `tsc --noEmit` 0 错误、`node --test` **27/27** 通过。
    - `[ios]`：`swiftlint` 97 文件 **0 error、1 条旧基线 warning（0 新增 warning）**、`swift test` **53 项 Swift Testing 全通过**（`7+23+5+8+5+5`）、Simulator `BUILD SUCCEEDED`。

### 2026-12-29 — iOS 界面精简（UI-01 至 UI-06）

- UI-01：更新动态按钮样式和设计规范。make verify 通过。
- UI-02：首页唯一加号，保留主机、目录和随手聊。make verify 通过。
- UI-03：消息时间与发送方式移入菜单，精简工具卡片。make verify 通过。
- UI-04：双键、长按插话和停止确认，新增交互单元测试。make verify 通过。
- UI-05：审阅标题与 Git 栏精简。make verify 通过。
- UI-06：主机详情收纳诊断参数，全局提示精简。make verify 通过。
- 首页与主机管理页精简：
  - 首页移除标题下方冗余的「N/M 台主机在线」栏与常驻红色 `OfflineBanner` 横幅，右上角主机图标改为有在线主机绿点、全离线灰点，空态卡片按需展示离线主机提示与「查看主机」入口；右下角加号改为 `45×45` 液态玻璃圆形图标。
  - 主机管理页移除单组「已配对主机（N）」标题与行内「重试」按钮，新增列表 `.refreshable` 下拉刷新（仅重连未在线主机，已在线主机保持 E2EE 连接并顺带刷新会话快照）。

- 自动验证通过 `make verify`、`make verify-ios`、`make verify-go`、`make verify-secrets`。Swift Testing 共 51 项通过。网络模块保留一条已有的复杂度警告。
- 真机 WYQ（iPhone 16 Plus，iOS 27.3）已安装并核对 Debug 版 0.1.0（1）。尚未验证真机触感、VoiceOver 和在线端到端收发。
- 模拟器采用 `--ui-demo-workspace` 示例数据。SE 验证停止弹窗取消后保留草稿，iPhone 17 检查深色首页及主机详情入口。输入区改用实际安全区留白。大字号下滑出取消未触发停止，离线发送失败保留草稿。单条排队消息转插话留待独立规划。
- 验证环境使用 Homebrew Go，PATH 排除 ~/.local/bin，避免本机 pipid 干扰模拟下载测试。

### 2026-12-28 — `pi-pipi` 托管 `pipid` 版本锁定、热重载与零配置开箱体验彻底修复

- **Completed**:
  - **Go 守护进程（`daemon/`）**：
    - [service.go](../daemon/cmd/pipid/service.go)：新增 `parseLaunchdPlistBinaryPath`（基于 `encoding/xml`）与 `parseSystemdUnitBinaryPath`（支持带引号/转义 `ExecStart`），修复 `pipid service status --json` 在服务已安装时返回真实 plist/unit 中配置的 `binaryPath`（而非调用方自身 `execPath`），使扩展能精准发现历史服务路径漂移。
    - [config.go](../daemon/internal/config/config.go) & [start.go](../daemon/cmd/pipid/start.go)：`DefaultConfig` 优先通过 `exec.LookPath("pi")` / `exec.LookPath("plannotator")` 探测真实可执行路径；`pipid start` 新增 `resolvePiBinary` 在配置路径失效时自动回退 `PATH` 中的 `pi`，确保 Homebrew/npm/nvm 环境下零配置配对后可直接远程新建会话。
    - [main_test.go](../daemon/cmd/pipid/main_test.go)：新增 `TestParseServiceBinaryPaths`、`TestServiceStatusReadsConfiguredBinaryPath`、`TestResolvePiBinaryFallback`。
  - **TypeScript 扩展（`pi-extension/`）**：
    - [daemon-manager.ts](../pi-extension/src/daemon-manager.ts)：
      - `PIPI_PACKAGE_VERSION` 改为运行期从 `package.json` 单一事实源读取；新增 `parsePipidVersion`、`hasRequiredSubcommands`（校验 `service`/`config`）与带 `(mtimeMs, size)` 缓存的 `probeBinary`。
      - `resolveBinary()` 改为**托管优先 + 版本锁定 + 并发去重（`inFlightResolve`）**：除显式 `PIPI_DAEMON_BIN` 外，优先校验并自动同步 `~/.local/share/pipi/bin/pipid` 至扩展对应版本；升级完成后自动热重载已安装 `launchd`/`systemd` 服务或重启运行中的 detached 进程（未安装且未运行时不打扰）；托管版已最新时自动巡检并迁移指向旧路径的系统服务；离线/下载失败时仅回退至通过能力探针的兼容本地版本，彻底杜绝旧版 `~/.local/bin/pipid` 引发 `unknown subcommand "service"`。
    - [commands.ts](../pi-extension/src/commands.ts)、[menu.ts](../pi-extension/src/menu.ts)、[index.ts](../pi-extension/src/index.ts)、[README.md](../pi-extension/README.md)：`/pipi status` 纳入统一按需就绪流程、展示 `Version` 与服务 `Binary` 路径，并在全新安装未配对时输出友好初始化引导而非 `[FAIL] config`。
    - [daemon-manager.test.ts](../pi-extension/test/daemon-manager.test.ts)、[commands.test.ts](../pi-extension/test/commands.test.ts)、[menu.test.ts](../pi-extension/test/menu.test.ts)、[plannotator-bridge.test.ts](../pi-extension/test/plannotator-bridge.test.ts)：补齐版本锁定、旧版拦截、热重载、路径漂移自愈、并发去重、离线回退与未配对状态引导等单元测试（共 27 项）。
- **Verification**:
  - 本机实测（保留旧版 `/Users/wyq/.local/bin/pipid` `f75ed06-dirty` 现场）：执行 `/pipi status` 自动下载校验 `pipid v0.2.2` 至 `~/.local/share/pipi/bin/pipid`、热重启后台进程并正常输出 `Pipi Status: healthy`。
  - 全仓 `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` **100% 全绿**（`[base]` 通过、`relay` & `daemon` `-race` + `golangci-lint` `0 issues`、`pi-extension` `27/27` PASS、`ios-app` SwiftLint / Swift Testing / Simulator `Build Succeeded`）。
- **Next Session Notes**:
  - 下次发布 `pi-pipi`（如打 tag `v0.2.3`）后，所有通过 `pi install npm:pi-pipi` / `pi update` 安装的用户都将自动享受托管版版本锁定、无缝热升级与零配置开箱体验。

### 2026-12-27 — `@plannotator/pi-extension` 原生事件总线直连与双源审阅发现（`M3-02` 增量强化）

- **Completed**:
  - **协议（`protocol/PROTOCOL.md` §5）**：补充本机回环 Bridge 帧 `bridge.plannotator_opened` 与 `bridge.plannotator_closed`，明确允许 `PIPI_BRIDGE_DISABLED=1` 的 `pi --mode rpc` 轻量连接仅收发审阅事件与心跳。
  - **Go 双源 Plannotator 探测、防 SSRF 探活与自愈监听器（`daemon/internal/plannotator/`）**：
    - 新增 [detect.go](../daemon/internal/plannotator/detect.go)：统一探测 `@plannotator/pi-extension`（支持 `PI_CODING_AGENT_DIR`、npm/extensions/`settings.json` 及版本读取）与独立 `plannotator` CLI，`Summary()` 明确指明具体命中源（`pi-extension`、`cli` 或双源同时命中）。
    - 升级 [watcher.go](../daemon/internal/plannotator/watcher.go) & [types.go](../daemon/internal/plannotator/types.go)：兼容 RFC 6761 `*.localhost` 子域名（仅提取端口并强制重写为 `http://127.0.0.1:<port>`）；拆分 `cliActive` / `bridgeActive` 双源视图互不踩踏；新增 `RegisterBridgeReview`（仅接管 `plan-review`/`annotate`/`annotate-last`，静默忽略 `code-review`，注册前探活 `127.0.0.1:/api/plan` 校验 `X-Plannotator-Server` 或 `serverSession` 并提取真实标题/项目）、`UnregisterBridgeReview`、`ScheduleOwnerDisconnect`（10 秒断连宽限自动清理僵尸审阅且重连换主不误删）与 `EvictReview`。
    - 升级 [client.go](../daemon/internal/plannotator/client.go)：遇本地 `syscall.ECONNREFUSED` 即时触发 `OnDeadReview` 摘除僵尸审阅并返回 `ErrReviewNotFound`；补充 Markdown H1 标题兜底。
  - **Go Bridge / RPC / Hub / CLI 接线（`daemon/`）**：
    - `agent/pi_rpc.go` 注入 `PIPI_RPC_SESSION_ID=<sessionID>`；`agent/pi_bridge.go` 为每条 WS 连接分配独立 `ownerID`，支持已注册终端连接与轻量 RPC 连接上报 `bridge.plannotator_opened/closed`；`hub/hub.go` 新增 `ValidateSessionID` 防止伪造绑定；`cmd/pipid/start.go` 仅在 CLI 存在时启动轮询，仅有 Pi 扩展时零子进程轮询开销；`cmd/pipid/doctor.go` 输出明确标注命中源的 `[PASS] plannotator` 与 `plannotatorSources`。
  - **TypeScript `pi-extension`（`pi-extension/`）**：
    - 新增 [plannotator-bridge.ts](../pi-extension/src/plannotator-bridge.ts)：监听 `pi.events`（`plannotator:session-opened` / `closed`），缓存活跃审阅并在 `pipid` 重启重连后幂等补同步；在 `PIPI_BRIDGE_DISABLED=1` + `PIPI_RPC_SESSION_ID` 下启用按需懒连接的 `LightweightPlannotatorBridgeClient`（零重复会话注册，审阅归零自动断开）。
    - 更新 [commands.ts](../pi-extension/src/commands.ts)：`/pipi status` 新增常驻 `Plannotator: [PASS] ...` 摘要行，明确展示命中来源。
- **Verification**:
  - 新增 `daemon/internal/plannotator/bridge_detect_test.go`、`daemon/internal/hub/bridge_plannotator_test.go`、`daemon/cmd/pipid/doctor_plannotator_test.go`、`pi-extension/test/plannotator-bridge.test.ts`。
  - 全仓 `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` **100% 全绿**（`relay` & `daemon` `-race` + `golangci-lint` `0 issues`、`pi-extension` **19/19** 测试通过、`ios-app` SwiftLint 0 新增警告 / 49 项测试通过 / Simulator `BUILD SUCCEEDED`）。
  - 本机已重新安装 `/Users/wyq/.local/bin/pipid`、重启 `com.pipi.pipid` 服务并同步本地 `pi-pipi` 构建产物；实测 `pipid doctor` 全部 **8/8 `[PASS]`**（`plannotator: pi-extension (@plannotator/pi-extension v0.29.54 ...; cli not installed)`）。

### 2026-12-27 — 首页项目分组、Scratchpad 模式与远程目录浏览（`M3-02`）

- **Completed**:
  - **协议单一事实源与跨语言黄金向量（`protocol/`）**：
    - `protocol/schemas/envelope.schema.json`：新增 `fs.list_dir` 消息类型（总计 33 个顶层消息类型）。
    - `protocol/PROTOCOL.md`：更新 §3.2、§3.3 A 及新增 §4.5，明确 `fs.list_dir` 请求/响应（`FsListDirResponse`：200 条上限、跳过隐藏目录与越界/敏感符号链接、`canGoUp` 白名单约束）以及 `session.create.scratchpad` / `SessionSummary.isScratchpad` 向后兼容可选字段。
    - `protocol/test-vectors/protocol_frames.json`：新增 `session_create_scratchpad`、`fs_list_dir`、`ack_fs_list_dir` 黄金向量，同步覆盖 Go 与 Swift 双向编解码校验。
  - **Go 守护进程（`daemon/`）**：
    - `internal/protocol/types.go` & `protocol_test.go`：新增 `TypeFsListDir`、`FsListDirPayload`、`DirEntry`、`FsListDirResponse`、`SessionCreatePayload.Scratchpad`、`SessionSummary.IsScratchpad`，并通过新增黄金向量校验。
    - `internal/agent/provider.go` & `pi_rpc.go`：为 `SessionSpec` 增加 `Scratchpad`、为 `PiRPCOptions` 增加 `ScratchpadRoot`；`scratchpad: true` 时在独立缓存目录（`<UserCacheDir>/pipi/scratchpad/<sessionId>`，远离 `~/.config/pipi` 敏感目录）创建 `0700` 工作目录并经 `EvalSymlinks` 与 `IsSensitivePath` 校验，`projectName = "Scratchpad"`；补齐 `TestPiRPCProviderScratchpadSession`。
    - `internal/hub/fs_list.go`（新建）、`hub.go` & `fs_list_test.go`：实现 `fs.list_dir`（严格 `ValidateAllowedDir` 防穿越/软链逃逸/敏感目录、`.git` 探测、`canGoUp` 父目录白名单校验、不区分大小写排序与 200 条截断），`handleSessionCreate` 对 Scratchpad 会话跳过 Git 状态探测；新增 3 项 Hub 单测覆盖安全过滤、200 条截断与 Scratchpad 跳过 Git 探测。
  - **iOS Core SPM（`ios-app/Sources/`）**：
    - `PipiProtocol`：更新 `InnerMessageType` 至 33 类；新增 `FileSystemPayloads.swift`（`FsListDirPayload`、`DirEntry`、`FsListDirResponse`）；为 `SessionCreatePayload.scratchpad` 与 `SessionSummary.isScratchpad` 实现默认 `false` 且仅在 `true` 时编码的向后兼容 `Codable`；同步更新 `PipiProtocolTests`（提取 `verifyAckPayload` 消除复杂度警告）。
    - `PipiRuntime`：新增 `WorkspaceGrouping.swift`（`ProjectSessionGroup`、`groupedSessions` 按 `(hostId, normalizedCwd)` 或统一 `"scratchpad"` 分组、`isPath(_:withinAllowedRoots:)` 路径段前缀白名单）、`WorkspaceCoordinator+FileSystem.swift`（`listDirectory` 复用握手等待与瞬断重试），更新 `createSession` 支持白名单子目录与 Scratchpad，并在 `WorkspaceCoordinator+DiffReview.swift` 保留 `isScratchpad`；新增 `WorkspaceGroupingAndFileSystemTests.swift`。
  - **iOS App UI（`ios-app/Pipi/`，对齐 [docs/ios-design.md](ios-design.md) 与[交互原型 v3](pipi-ios-design-prototype.html)）**：
    - `AppStore+Workspace.swift` & `AppStore+Preview.swift`（拆分预览工厂消除文件长度警告）：新增 `visibleSessionGroups`、`createSession(..., scratchpad:)` 与 `listDirectory`，预览数据增加同项目多会话与 Scratchpad 示例。
    - `ProjectSessionGroupCard.swift`（新建）& `HomeView.swift`：首页改为可折叠项目分组卡片（Scratchpad 用 `sparkles` 图标与「随手聊」分组、项目组展示目录与计数胶囊，多机显示主机标签，组头右侧 `+` 一键带预设新建同项目/随手聊会话）。
    - `RemoteDirectoryBrowserSection.swift`（新建）& `CreateSessionSheet.swift`：顶部新增 `项目目录 / 随手聊` 分段切换；`项目目录` 支持从 `allowed_roots` 逐层钻取远程子目录（`Git` 徽标、返回上级、空态、错误重试、200 条截断提示）；`随手聊` 展示无项目隔离说明并免选目录创建。
    - `ChatView.swift`：Scratchpad 会话顶栏标题展示「随手聊」（或自定义标题）并在副标题标注 `Scratchpad`。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify`（基础、Go、TS 全绿）+ 修复新增 SwiftLint 警告及 `AppStore+Preview.swift` 缺失 `import PipiNetwork` 后复跑 `./scripts/verify.sh ios` 100% 全绿：
    - `[base]`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
    - `[go]`：`relay/` 与 `daemon/` 全部包 `go vet`、`go test -race ./...` 与 `golangci-lint`（`0 issues`）全绿。
    - `[ts]`：`pi-extension/` `tsc --noEmit` 0 错误、`node --test` **16/16** 通过。
    - `[ios]`：`swiftlint` 91 文件 **0 error、3 条旧基线 warning（本次改动 0 新增 warning）**、`swift test` **49 项 Swift Testing 全部通过**（`6+20+5+8+5+5`）、`xcodebuild`（iOS Simulator 26.0+ / Swift 6 严格并发）**`BUILD SUCCEEDED`**。
- **Next Session Notes**:
  - `M3-02` 已闭环；后续可在真机实测首页项目分组、远程子目录浏览与 Scratchpad 会话体验。

### 2026-12-26 — 统一 `pi-pipi` 扩展分发 + Compact Binary Pairing QR v2（`M3-01`）

- **Completed**:
  - **协议单一事实源与跨语言黄金向量（`protocol/`）**：
    - 更新 [PROTOCOL.md](../protocol/PROTOCOL.md) §2.1 / §6.4，定义 Compact Pairing Link v2（`pipi://p/<base64url>` 二进制格式、位标志与向后兼容要求），保持 `pipi-relay` 零改动。
    - 在 `protocol/test-vectors/protocol_frames.json` 新增 `compactPairingLink` 黄金向量（120B → 169 字符，较旧版 432 字符缩短 61%）。
  - **Go 守护进程（`daemon/`）**：
    - `config.go` 将 `DefaultRelayURL` 设为 `https://relay.pipi.896745231.xyz`。
    - `agent/sandbox.go` 新增 `IsSensitivePath` 敏感目录黑名单（`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config/pipi`, `~/.kube`），在 `EvalSymlinks` 后强制拦截，即使 `$HOME` 位于 `allowed_roots` 内。
    - 新增 `internal/protocol/compact_qr.go`（`EncodeCompactPairingLink` / `DecodeCompactPairingLink`）并通过 `protocol_frames.json` 与负向用例单测。
    - 更新 `cmd/pipid/pair.go`：切换 Compact v2 编码、实现 `renderCompactTerminalQR`（`qrcode.Low` + 1 模块高对比 ANSI 黑字白底半块渲染 → ~51×26），并支持 `--relay` 别名与 `--json-events` JSONL 流。
    - 新增 `cmd/pipid/service.go`（`install|uninstall|restart|status --json` 管理 macOS `launchd` / Linux `systemd --user`）与 `cmd/pipid/config_cmd.go`（`show|allow|set-relay --json` 原子 `0600` 更新）；`doctor.go` 与 `devices.go` 均补齐 `--json` 输出。
  - **iOS 端（`ios-app/`）**：
    - 新增 `Sources/PipiProtocol/CompactPairingCodec.swift`（Swift 6 `Sendable` 逐字节镜像 Go 实现），`DeepLink.swift` 支持 `pipi://p/...` 并向后兼容 `pipi://pair?data=...` 与裸 JSON。
    - `PipiProtocolTests.swift` 通过 `compactPairingLink` 黄金向量双向精确校验与负向边界测试；更新 `HomeView.swift` 与 `QRScannerView.swift` 引导文案提示 `/pipi pair` 与 `pipi://p/...`。
  - **统一 Pi 扩展 `pi-pipi`（`pi-extension/`）**：
    - `package.json` 升级为 `pi-pipi` `0.2.0`（`"keywords": ["pi-package", ...]`、`"pi": { "extensions": ["./dist/src/index.js"] }`，零运行时依赖）。
    - 新增 `daemon-manager.ts`（二进制解析优先级 + GitHub Releases 自动下载与 SHA-256 校验、未配对静默跳过）、`pair-overlay.ts`（Pi TUI `ctx.ui.custom` Overlay、窄终端自动降级链接模式、倒计时、`c` 复制、`Esc`/`q` 取消）与 `commands.ts`（`/pipi pair|status|devices|service|allow|start|stop|help`，首次配对成功后弹窗确认是否启用 `launchd`/`systemd` 自启）。
    - 新增 `test/daemon-manager.test.ts` 与 `test/commands.test.ts` 覆盖 SHA-256 校验与命令路由/配对 Overlay 全链路。
  - **发布流水线与文档**：
    - 新增 `.github/workflows/release.yml`（tag `v*` 自动构建 `darwin/arm64`、`linux/amd64`、`linux/arm64` 静态产物 + `SHA256SUMS` 并发布 npm `pi-pipi`）。
    - 同步更新 `docs/TASKS.md`（登记 `M3-01` / `M3-02`）、`README.md`、`pi-extension/README.md`、`deploy/README.md`。
- **Verification**:
  - 见本次提交末尾全仓 `make verify` 输出。
- **Next Session Notes**:
  - 可直接执行 `git tag v0.2.0` 触发 Release 流水线发布预编译 `pipid` 与 `pi-pipi`；后续推进 **`M3-02`**（首页项目分组、Scratchpad 模式与远程目录浏览）。

### 2026-12-25 — 轻量 Git 状态条与原生 Diff Review（`M2-04`）

- **Completed**:
  - **协议单一事实源与跨语言黄金向量（`protocol/`）**：
    - 更新 [PROTOCOL.md](../protocol/PROTOCOL.md) §3.2、§3.3 A 及新增 §4.4，明确 `session.open_diff_review`（`target`: `working_tree` / `staged` / `unstaged`）、向后兼容的 `SessionSummary.gitStatus`（`GitStatusSummary`）及经 `ack.data` 返回的 `DiffReviewSnapshot`（含文件/行数/总字节截断约定与行级评论回传原则），保持 `envelope.schema.json` 32 个顶层消息类型不变。
    - 在 `protocol/test-vectors/protocol_frames.json` 新增 `session_open_diff_review` 与 `ack_diff_review` 黄金向量，同步覆盖 Go 与 Swift 双向编解码校验。
  - **Go 协议模型、只读 Git Diff 检查器与 Hub 接线（`daemon/`）**：
    - `daemon/internal/protocol/types.go` & `protocol_test.go`：新增 `GitStatusSummary`、`DiffLine`、`DiffHunk`、`DiffFile`、`DiffReviewSnapshot` 及枚举常量，`SessionSummary` 新增 `GitStatus *GitStatusSummary`（`omitempty`）。
    - `daemon/internal/plannotator/git_diff.go` & `git_diff_test.go`：实现 `GitDiffInspector`（强制 `--no-optional-locks`、`LC_ALL=C`、`-c diff.external=`、`--no-ext-diff`、`--no-textconv`、`--no-color` 与 5s 超时；兼容非 Git 目录与 unborn `HEAD` 空仓库；`git status --porcelain=v1 -z -uall` 精确统计暂存/未暂存/未跟踪与重命名；未跟踪文件经 `os.Lstat` 拦截符号链接越界读取并做 8KB NUL 二进制嗅探；`ParseUnifiedDiff` 强制 `100` 文件 / 单文件 `600` 行 / 总 `1 MiB` 上限与非 `nil` 空切片），覆盖纯函数解析与真实 `git init` 仓库全场景单测。
    - `daemon/internal/hub/hub.go` & `hub_test.go`：接入 `session.open_diff_review` 返回 `[ack(DiffReviewSnapshot), session.updated]` 并记录审计日志；在 `session.create`/`RegisterExternalSession`/`session.attach` 同步获取 `GitStatus`；在 `turn_end`（及 2s 节流 `tool_end`）触发受 `closing` 保护的单飞异步刷新并在状态变化时广播 `session.updated`；新增 `TestHubGitStatusSyncAndOpenDiffReview`。
  - **iOS Core SPM（`PipiProtocol` & `PipiRuntime`）**：
    - `PipiProtocol/DiffReviewPayloads.swift` & `Payloads.swift`：补齐 `GitStatusSummary`（含 `Hashable`）、`DiffReviewTarget`、`SessionOpenDiffReviewPayload`、`DiffFileStatus`、`DiffLineKind`、`DiffLine`、`DiffHunk`、`DiffFile`、`DiffReviewSnapshot` 与可选 `SessionSummary.gitStatus`，通过 `PipiProtocolTests` 黄金向量往返校验。
    - `PipiRuntime/DiffReviewModels.swift` & `WorkspaceCoordinator+DiffReview.swift`：新增 `DiffLineAnchor`、`DiffLineComment`、`DiffFeedbackFormatter`、`fetchDiffReview`（复用握手等待并在成功后回写 `gitStatus`）与 `submitDiffReviewComments`（按会话状态走 `prompt`/`steer`/`follow_up` 发送结构化反馈且不破坏 `DraftStore` 现有输入框草稿）；新增 `DiffReviewCoordinatorTests` 覆盖解码回写、建连等待、空内容拦截与草稿保护。
  - **iOS UI（严格对齐 [docs/ios-design.md](ios-design.md) 与[交互原型 v3](pipi-ios-design-prototype.html)）**：
    - `AppStore.swift`、`AppStore+DiffReview.swift`、`AppStore+Workspace.swift` & `HomeView.swift`：新增 `AppRoute.diffReview(DiffReviewRoute)` 路由与封装（拆分 `AppStore+DiffReview.swift` 保持文件精简低于 500 行），预览样例注入 `GitStatusSummary`。
    - `Features/Chat/GitStatusBar.swift` & `ChatView.swift`：对话页在 `isGitRepo == true` 时于待审横幅下方显示单行紧凑 Git 状态条（分支、改动文件数、`+add -del` 语义色、有改动用轻量 Liquid Glass 强调、无改动用静音底色），一键直达 Diff 审阅。
    - `Features/PlanReview/`（`DiffReviewViewModel.swift`、`DiffFileCardView.swift`、`DiffReviewSheets.swift`、`DiffReviewView.swift`）：纯原生零 WebView Diff 审阅页——支持 `工作区全部 / 已暂存 / 未暂存` 分段切换、多文件筛选芯片、可折叠文件卡片（`M`/`A`/`D`/`R`/`?` 徽标、二进制/截断提示、跟随设置页 `wrapCodeLines` 的横滑/换行排版）、轻点任意行弹出评论框、`3pt` 琥珀竖条与内联气泡、提交总评 Sheet（运行态支持 `立即插话 / 排队追问`）与底部 `GlassEffectContainer` 双操作栏（「提交评论 (N)」+「审阅通过」）。
- **Verification**:
  - `[base]`：`./scripts/check-secrets.sh`、`4` 份协议 JSON 与 `15` 份 Markdown 链接全部通过。
  - `[go]`：`relay/`（5 包）与 `daemon/`（11 包，含真实 `pipi-relay` E2E、`PiBridge` 重启幂等与 `GitDiffInspector` 真实仓库）`go vet`、`go test -race ./...` 与 `golangci-lint` 全部 **`0 issues`** 通过。
  - `[ts]`：`pi-extension/` `npm ci --offline`、`tsc --noEmit` 0 错误、`node --test` **7/7** 通过。
  - `[ios]`：`swiftlint` 83 文件 **0 error、3 条旧基线 warning（本次改动 0 新增 warning）**、`swift test` **44 项 Swift Testing 全部通过**、`xcodebuild`（iOS Simulator 26.0+ / Swift 6 严格并发）**`BUILD SUCCEEDED`**。
- **Next Session Notes**:
  - M0–M2 全部原子任务已实现并通过全仓自动化门禁，可在真机上体验完整的「审 Plan → 写代码 → 审 Diff」移动闭环。

### 2026-12-25 — 轻量交互体验补齐：`Plan-Only` 安全模式 + `follow_up` 排队追问 + 当前会话向上分页（`M2-03`）

- **Completed**:
  - **协议单一事实源（`protocol/`）**：
    - 更新 [PROTOCOL.md](../protocol/PROTOCOL.md) §3.2 / §3.3 A / §3.3 B，明确 `session.get_events(beforeSeq, limit)` 分页语义（默认 `50`、上限 `200`、按 `seq ASC` 返回）、`session.events_page` 完整载荷（含 `replyTo`、`events`、`hasMore`、`earliestSeq`）及 `SessionEventPayload` 可选 `ts`。
    - 在 `protocol/test-vectors/protocol_frames.json` 新增 `session_get_events` 与 `session_events_page` 黄金向量，同步对齐 Go 与 Swift 编解码单测。
  - **Go 守护进程（`daemon/`）**：
    - `daemon/internal/protocol/types.go`：新增 `SessionEventsPagePayload` 与 `SessionEventPayload.TS`。
    - `daemon/internal/store/store.go`：新增 `GetSessionByID` 与 `ListSessionEventsBefore`（`DESC LIMIT limit+1` 取窗后反转 `seq ASC` 并返回 `hasMore`）。
    - `daemon/internal/agent/provider.go` & `pi_rpc.go`：新增 `ErrInvalidSessionMode` 并严格校验 `normal`/`plan_only`；`plan_only` 下向 `pi --mode rpc` 注入经实测验证的只读工具参数（`--tools +grep,+find,+ls --exclude-tools bash,powershell,edit,write --append-system-prompt ...`）与 `PIPI_SESSION_MODE=plan_only` 环境变量。
    - `daemon/internal/hub/hub.go`：接入 `session.get_events` → `session.events_page`（含内存与 SQLite 会话校验、空切片不序列化为 `null`）；修复 `session.attach(lastSeq: 0)` 为回放最新 `defaultAttachReplayLimit` 条事件（附带原始 `ts`），打通长会话向上分页。
    - 补充 `store_test.go`、`agent_test.go`、`hub_test.go` 单测覆盖分页、`plan_only` 参数/环境、`follow_up` 写入与 `attach(0)` 尾窗回放。
  - **iOS Core SPM 与 UI（`ios-app/`，对照 [docs/ios-design.md](ios-design.md) 与[交互原型 v3](pipi-ios-design-prototype.html)）**：
    - `PipiProtocol` & `PipiStorage`：补齐 `SessionEventsPagePayload` 与 `SessionEventPayload.timestampMs`；新增 `RunningSendMode`（`.steer` / `.followUp`）并向后兼容扩展 `AppPreferences`（`defaultPlanOnly = true`、`runningSendMode = .steer`）。
    - `PipiRuntime`：在 `SessionStreamState` 跟踪 `earliestLoadedSeq`/`hasMoreHistory`/`isLoadingHistory`/`historyError`；新增 `SessionStreamReducer+Pagination.swift` 实现 `prependHistoryPage`（支持跨页边界未闭合 assistant 消息合并并保留既有首条消息 `id` 稳定锚点）；新增 `WorkspaceCoordinator+Pagination.swift` 实现 `sendMessage(..., runningDelivery:)` 与 `loadOlderEvents`（并发防重入 + `await` 后重读最新流状态）；`createSession` 透传 `mode`。
    - `SettingsView`：第 2 分组「审批与交互习惯」新增「新建任务默认 Plan-Only」开关与「运行中默认发送（`steer`/`follow_up`）」选择器。
    - `CreateSessionSheet` & `HomeWorkspaceComponents`：新建任务支持切换 `Plan-Only` 安全模式（默认跟随设置页），首页会话卡片显示绿色 `Plan-Only` 徽标。
    - `ChatView`、`ComposerBar` & `MessageListView`（拆出 `ChatHistoryHeaderView`）：顶栏副标题展示 `Plan-Only`；运行态输入胶囊上方提供「立即插话 / 排队追问」一键切换胶囊（琥珀 / 主题蓝区分 placeholder、按钮文案与用户消息角标）；消息列表顶部提供「加载更早消息 / 加载态 / 重试」与近顶自动拉取，前置历史时按既有首条 `id` 恢复滚动锚点避免跳动。
    - 新增 `M2InteractionAndPaginationTests.swift` 覆盖 `plan_only` 创建、`follow_up`/`steer` 分发与草稿保护、跨页合并与 `loadOlderEvents` 多页/错误恢复。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` **100% 全绿**：
    - `[base]`：密钥扫描、4 份协议 JSON 与 15 份 Markdown 链接全部通过。
    - `[go]`：`relay/` 与 `daemon/` 全部包 `go vet`、`go test -race ./...` 与 `golangci-lint`（`2.16.0`）全部 **`0 issues`** 全绿。
    - `[ts]`：`pi-extension/` `tsc --noEmit` 0 错误、`node --test` 7/7 通过。
    - `[ios]`：`swiftlint` 73 文件 **0 error、3 条旧基线 warning（本次改动 0 新增 warning）**、`swift test` **42 项 Swift Testing 全部通过**、`xcodebuild`（iOS Simulator 26.0+）`BUILD SUCCEEDED`。
- **Next Session Notes**:
  - 认领 **`M2-04`**：实现轻量 Git 状态条与原生 Diff Review（对话页改动文件数/增删行摘要 + 原生 Diff 列表与行级评论），补齐「审 Plan → 写代码 → 审 Diff」闭环。

### 2026-12-25 — 终端双模式无缝接管：`PiBridgeProvider` + TS `pi-extension` + iOS「终端同步」徽标（`M2-02`）

- **Completed**:
  - **宿主机本机回环 Bridge（`daemon/`）**：
    - `daemon/internal/config/config.go`：新增 `LoadOrGenerateBridgeSecret`，首次启动原子写入 `0600` 256-bit 随机 `~/.config/pipi/bridge.secret` 并强校验权限（拒绝 `0644`），同步注册进 `RedactingHandler` 防止日志泄露。
    - `daemon/internal/store/store.go`：新增 `GetSessionByClientKey` 支持跨 `pipid` 重启按 `client_session_key` 恢复原 `session_id` 与 `latest_seq`；同步加固 `UpsertSession` 保证 `latest_seq` 单调不回退。
    - `daemon/internal/agent/pi_bridge.go`：实现 `PiBridgeProvider`（严格校验仅允许 `127.0.0.1`/`localhost`/`::1` 回环监听、常量时间比对 `X-Pipi-Bridge-Secret`、支持 `bridge.register`/`bridge.event`/`bridge.unregister` 与下行 `bridge.command`，过滤非阻塞 UI 通知、支持异常断连宽限期无缝重绑与按 `clientSessionKey` 幂等复用 `sessionId` 且不产生重复项）。
    - `daemon/internal/hub/hub.go` & `daemon/cmd/pipid/start.go`：新增 `Hub.RegisterExternalSession` 挂载终端桥接会话并在 `host.status` 声明 `pi-bridge`，在 `pipid start` 接入生命周期启动与优雅停机；补充 `pi_bridge_test.go` 与 `hub_test.go`（`TestHubBridgeSessionTakeoverAndRestartIdempotency`）单测与重启幂等集成测试。
  - **极简 TypeScript Pi 扩展（`pi-extension/`）**：
    - 实现零运行时依赖的 `LoopbackWebSocket`（纯 Node 内置 `http`/`crypto` RFC 6455，强制仅允许回环地址并携带 `X-Pipi-Bridge-Secret`）、`PipiBridgeClient`（`pipid` 离线时零报错零延迟、`500ms -> 4s` 指数退避确保 5 秒内自动接管、自动读取 `~/.config/pipi/config.toml` 与 `bridge.secret`、`sha256(sessionFilePath)` 生成稳定 `clientSessionKey`）与 Pi 生命周期钩子 `src/index.ts`（含 `PIPI_BRIDGE_DISABLED=1` 防与 `PiRPCProvider` 重复注册）。
    - 新增通用 `PiUIBridge`（`src/ui-bridge.ts`）：零插件硬编码拦截全部 4 类标准阻塞弹窗（`confirm`/`select`/`input`/`editor`，支持 `AbortSignal` 终端/手机先答先赢）及 Pi 官方 `ctx.ui.custom(..., { blocked })` 自定义阻塞组件（通用支持 `pi-tui` 输入光标态、热键列表、编号列表、光标列表与确认页，支持多步状态机自动续推）；同步在 `PiBridgeProvider` 与 `Hub` 补齐 `uiRequestResolved` 终端同步关闭与 `session.list`/`session.attach` 活跃弹窗补发，并优化 iOS `UIRequestSheet` 多行命令详情与长选项换行。
    - 配套 `package.json`、`package-lock.json`（匹配 CI `npm ci`）、`tsconfig.json`、`README.md` 与 `test/bridge-client.test.ts` + `test/ui-bridge.test.ts`（共 7 项测试覆盖离线静默、后启动/重启幂等接管、双向指令、HTTP 401 恢复与全部通用 UI 桥接形态）。
  - **iOS「终端同步」徽标核对与测试（`ios-app/`）**：
    - 对照 [交互原型 v3](pipi-ios-design-prototype.html) 核对 `HomeWorkspaceComponents.swift` 中的 `SessionRowCard`（`终端同步` 徽标补充 `.fixedSize()` 防止长项目名挤压）、更新 `HomeView.swift` 空态引导与 `AppStore+Workspace.swift` 预览样例（将 `api-gateway` 设为 `pi-bridge` / `.terminal` 对齐原型），并在 `WorkspaceCoordinatorTests.swift` 新增 `terminalBridgeSessionAppearsAndDeduplicatesOnReconnect` 回归测试。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` **100% 全绿**：
    - `[base]`：密钥扫描通过、4 份协议 JSON 与 15 份 Markdown 链接校验通过。
    - `[go]`：`relay/` 与 `daemon/` 全部包 `go vet` 与 `go test -race ./...` 全绿。
    - `[ts]`：`pi-extension/` `tsc --noEmit` 0 错误、`node --test` 4/4 通过。
    - `[ios]`：`swiftlint` 0 error（新增代码 0 warning）、`swift test` 39 项 Swift Testing 全通过、`xcodebuild`（iOS Simulator 26.0+）`BUILD SUCCEEDED`。
- **Next Session Notes**:
  - 认领 **`M2-03`**：补齐 `Plan-Only` 安全模式、`follow_up` 排队追问前端切换以及基于 SQLite `session_events` 的 `session.get_events(beforeSeq, limit)` 当前会话向上分页。

### 2026-12-25 — 跨平台交叉编译、常驻保活模板与设备吊销打磨（`M2-01`）

- **Completed**:
  - **跨平台单文件构建（`Makefile`）**：
    - 新增 `build`、`build-pipid`、`build-relay`、`build-all`、`install-pipid`、`clean` 目标，统一使用 `CGO_ENABLED=0`、`-trimpath` 与 `-ldflags="-s -w -X main.Version=$(VERSION)"` 注入版本号。
    - `make build-all` 一键产出 `darwin/arm64`、`linux/amd64`、`linux/arm64` 共 6 个静态单文件二进制及 `dist/SHA256SUMS`。
  - **开箱即用常驻保活模板（`deploy/`）**：
    - `deploy/launchd/com.wyq.pipid.plist` & `deploy/launchd/install-macos.sh`：macOS 用户级 LaunchAgent 模板与一键安装/更新/卸载/`--dry-run` 脚本（含 `RunAtLoad`/`KeepAlive`/`ThrottleInterval=5`/`Umask=63`、自动注入去重 `PATH` 与 `plutil -lint` 校验）。
    - `deploy/systemd/pipid.service`：Linux `systemd --user` 常驻模板（`%h` 展开、`Restart=always`、`UMask=0077`、`NoNewPrivileges=true`），配合 `loginctl enable-linger` 实现宿主机重启免登录自动在线。
    - `deploy/systemd/pipi-relay.service` & `deploy/README.md`：同步沉淀 VPS 中继系统级 `systemd` 模板与跨平台构建/保活/吊销运维手册。
  - **设备吊销链路打磨（`relay/` & `daemon/`）**：
    - `relay/internal/hub/hub.go`：`DisconnectDevice` 改为通过单 writer `revokeCh` 先向在线设备写出 `UNAUTHORIZED` 控制帧再以 `StatusPolicyViolation` 断开连接（零竞态），并同步向在线宿主机推送 `UNAUTHORIZED`（携带 `deviceId`）触发 `Runner` 毫秒级内存驱逐。
    - `daemon/cmd/pipid/devices.go`：`pipid devices revoke` 升级为幂等可补同步（此前 `--offline` 或中继临时不可达导致仅本地吊销时，网络恢复后重跑同一命令自动补同步至 `pipi-relay` 并写 `device_revoke_sync` 审计日志），并新增 `--all` 一键吊销全部活跃设备。
    - 同步完善 `relay/internal/hub/hub_test.go`、`relay/cmd/pipi-relay/main_test.go` 与 `daemon/cmd/pipid/main_test.go`（新增 `TestDevicesRevokeIdempotentResyncAndAll`）。
- **Verification**:
  - `make build-all` 产出 6 个单文件二进制（`darwin/arm64` Mach-O、`linux/amd64` & `linux/arm64` 静态 ELF）及 `dist/SHA256SUMS`，版本注入校验通过。
  - 本机实测 `make install-pipid && ./deploy/launchd/install-macos.sh`，清理历史手动进程后经 `launchctl kickstart -k gui/501/com.wyq.pipid` 验证重启自动拉起并稳定连上公网 `pipi-relay`，`pipid doctor` 全部 8 项检查 `[PASS]`。
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` 100% 全绿（secrets / 协议 / 文档链接 / Go `-race` + `golangci-lint` 0 issues / SwiftLint / 38 项 Swift Testing / iOS Simulator `Build Succeeded`）。
- **Next Session Notes**:
  - 认领 **`M2-02`**：实现终端双模式无缝接管（`daemon/internal/agent/pi_bridge.go`、`pi-extension/` TypeScript 扩展与 `ios-app/Pipi/Features/Home/` 终端同步徽标），遵守 `127.0.0.1` + `0600` `bridge.secret` 与 `clientSessionKey` 幂等复用约束。

### 2026-12-25 — `M1-10` 真机 WYQ APNs 推送审批闭环验收与两处真机竞态修复

- **Completed**:
  - **真机签名与本地 `pipid` 同步**：为真机 **WYQ（iPhone 16 Plus, `00008140-0016798C2682801C`）** 成功构建并安装带 `aps-environment = development` 的 `com.wyq.pipi` Debug 包；以当前源码（Go `1.27.5`）重编更新 `/Users/wyq/.local/bin/pipid` 并启动连接公网 `pipi-relay`。
  - **修复点击通知崩溃（`PipiAppDelegate.swift`）**：解析真机崩溃日志 `Pipi-2026-12-25-144642.ips`，定位根因为 `nonisolated func userNotificationCenter(_:didReceive:) async` 生成的 ObjC thunk 在后台协作线程池调用系统 `completionHandler()`，触发 UIKit 状态恢复主线程断言 `SIGABRT`。改为原生同步 `withCompletionHandler` 委托签名并确保 `APNsBridge` 投递与 `completionHandler()` 严格在主线程执行。
  - **修复冷启动/切前台点击推送误报“主机离线”（`WorkspaceCoordinator+Review.swift` / `+Events.swift` / `PlanReviewView.swift`）**：`fetchReview` 在传输层处于 `.connecting`/`.reconnecting` 握手窗口时自动等待握手就绪（上限 8 秒，遇 `hostOffline`/`unauthorized` 快速失败）并在窗口期瞬断时自动重试一次；同时 `PlanReviewView` 监听 `isHostOnline` 上线后自动补拉。新增 2 项 `ReviewCoordinatorTests` 回归测试。
- **Verification**:
  - `make verify` 100% 全绿（含 `swiftlint` 新增/改动 0 警告、38 项 `Swift Testing` 全通过、iOS Simulator `Build Succeeded`）。
  - 真机 **WYQ** 端到端实测通过：本地拉起 `plannotator annotate --gate --json --require-approval` → `pipid` 自动发现并经公网 `pipi-relay` 下发脱敏 APNs → 手机点击通知直达 `PlanReviewView` 拉取 1150B 加密 Markdown → 点击批准执行 → 本地 Plannotator 收到 `{"decision":"approved"}` 正常退出。
- **Next Session Notes**:
  - M1 全部 10 个原子任务已达成闭环，可直接进入 **`M2-01`**（跨平台交叉编译、macOS `launchd` / Linux `systemd --user` 常驻保活模板与设备吊销打磨）。

### 2026-12-25 — 纯原生 `PlanReviewView`、`PipiMarkdown`、APNs 推送注册与 `DeepLinkRouter`（`M1-10`）

- **Completed**:
  - **`PipiMarkdown` Local SPM 模块（同步接入 `ios-app/Package.swift` 与 `Pipi.xcodeproj/project.xcproj`）**：
    - 通过 SPM 引入 `swiftlang/swift-markdown`（锁定解析 `0.9.0`），严格仅在 `PipiMarkdown` 内部 `import Markdown`，对外仅暴露不可变 `Sendable` 模型（`PlanDocument`、`PlanBlock`、`PlanBlockKind`、`PlanListItem`、`PlanQuestion`、`PlanQuestionOption`）。
    - 实现确定性 FNV-1a 64-bit `blockId` 生成器（重复内容自动追加序号后缀，保证 `REVIEW_STALE` 刷新后未修改段落的 `blockId` 稳定保留批注）与 `:::question` 单/多选卡片预解析（支持 `Recommended`/`推荐` 徽标、默认选中、副标题说明，自动忽略围栏代码块内的伪指令，空/畸形输入零崩溃容错）。
    - 新增 `PipiMarkdownTests`（5 项 Swift Testing 全通过）。
  - **审阅 RPC 与 APNs 注册底层能力**：
    - `PipiRuntime/WorkspaceCoordinator+Review.swift` & `WorkspaceCoordinator+Events.swift`：新增 `fetchReview`/`approveReview`/`denyReview`，接入 `.reviewDetail` `replyTo` 关联解析与 `plannotator.closed` 的 `lastClosedReview` 事件广播；新增 `ReviewCoordinatorTests`（2 项测试）。
    - `PipiNetwork/PushClient.swift`：实现 `POST /v1/push/register`（携带 `Authorization: Bearer <relayDeviceToken>` 与 `PushRegisterRequest`）；新增 `PushClientTests`（2 项测试）。
    - `PipiStorage/AppPreferences.swift`：向后兼容新增 3 类推送偏好开关（`notifyPlanReview`、`notifyUIRequest`、`notifyTaskDone`）。
  - **纯原生 `PlanReviewView`（`ios-app/Pipi/Features/PlanReview/`）**：
    - `PlanReviewView`、`PlanReviewViewModel`、`PlanBlockView`、`QuestionCardView`、`PlanReviewSheets`：严格对齐 [docs/ios-design.md](ios-design.md) §2.6 与[交互原型 v3](pipi-ios-design-prototype.html)，支持关联会话审批与独立跨 Agent 审批（`sessionId == nil`）、轻点段落/列表/代码块添加/编辑/删除 Comment、3pt 琥珀竖条与内联批注气泡、`:::question` 原生单/多选卡片、底部 `GlassEffectContainer` 双操作栏、Settings「批准执行二次确认」开关（可附 `note`）、`REVIEW_STALE` 保留未提交批注自动刷新，以及提交成功/收到 `plannotator.closed` 触觉反馈自动返回。
    - 彻底移除 `PendingReviewPreviewSheet.swift`，并将 `Home` 顶部待审快捷栏与 `Chat` 顶部待审横幅均改为直达 `AppRoute.planReview`。
  - **APNs 推送与 `DeepLinkRouter`**：
    - 配置 `ios-app/Config/Pipi.entitlements`（`aps-environment = development`）、新增 `PipiAppDelegate`（`UNUserNotificationCenterDelegate` + `APNsBridge` 冷启动令牌与通知点击缓冲，遵守 `ADR-05` 不提供锁屏免解锁盲审 Action）与 `AppStore+Push.swift`（获取 `deviceToken` 后向全部已配对主机对应 `pipi-relay` 上报 `/v1/push/register`），联动 `SettingsView` 第 3 分组展示实时 APNs 状态、`Sandbox`/`Production` 环境与「重新注册」按钮。
    - 新增 `DeepLinkRouter`，完整打通冷/热启动的 `pipi://review/{hostId}/{reviewId}` 与 `pipi://session/{hostId}/{sessionId}` 路由，命中离线主机时弹出含上次在线时间的离线提示并支持一键重试或跳转主机管理。
- **Verification**:
  - `./scripts/verify.sh base`（密钥扫描、4 个协议 JSON、15 个 Markdown 链接）100% 通过。
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && ./scripts/verify.sh go`（`relay/` & `daemon/` `go vet` / `-race`）100% 通过。
  - `./scripts/verify.sh ios`：`swiftlint` 69 个 Swift 文件 **0 error**（本次新增/修改代码 **0 warning**）、`swift test` **9 套件 36 项 `Swift Testing` 全部通过**、`xcodebuild`（iOS Simulator 26.0+ / Swift 6 严格并发）`BUILD SUCCEEDED`。
- **Deviations & Escalations**:
  - 真机 **WYQ（iPhone 16 Plus, `00008140-0016798C2682801C`）** `xcodebuild -allowProvisioningUpdates` 编译受阻于本地 Xcode Apple ID 登录态失效：`Unable to log in with account 'wyqpadding@gmail.com'`，导致无法自动为 `com.wyq.pipi` 签发包含 `Push Notifications` (`aps-environment`) 能力的 Provisioning Profile（现有通配符 Profile `iOS Team Provisioning Profile: *` 不含推送能力）。
- **Next Session Notes**:
  - 请在 Xcode → Settings → Accounts 重新登录 Apple ID `wyqpadding@gmail.com`，随后执行真机编译安装至 WYQ，并在 5G 网络下完成「手机派活审批」与「独立跨 Agent 审批」两条 APNs 锁屏 → Face ID → `PlanReviewView` 闭环验收，即可将 `M1-10` 标记为 `[x]` 并进入 `M2-01`。

### 2026-12-25 — `Home` 会话/待审工作台、极简流式 `Chat`、`UIRequestSheet` 与 `DraftStore`（`M1-09`）

- **Completed**:
  - **`PipiStorage/DraftStore`**：新增按 `(hostId, sessionId)` 隔离的 `DraftStore` `actor`（默认 300ms 防抖合盘、`saveNow`/`flushAll` 立即落盘、`FileDraftPersistence` 原子写盘并标记 `isExcludedFromBackup = true`、`InMemoryDraftPersistence` 供测试与预览）；同步接入 `PipiApp` 前后台切换刷盘与 `SettingsView` 离线草稿计数/体积/清空确认。
  - **`PipiRuntime` Local SPM 模块（同步接入 `Package.swift` 与 `Pipi.xcodeproj/project.xcproj`）**：
    - `SessionKey.swift` / `ChatStreamModels.swift`：定义跨主机 `(hostId, sessionId)` 唯一键、`HostCapabilities`、`PendingReviewItem`（独立与关联审批）、`PendingUIRequestItem`（含本地超时检测）、`WorkspaceSessionItem`、预解析围栏代码块 `ChatContentSegment`（避免 SwiftUI `body` 做解析）与 `SessionStreamState`。
    - `DeltaCoalescer.swift`：后台 `actor` 按 33ms 合并连续序号的 `text_delta`/`thinking_delta`，遇到非增量结构事件或跳号/换 turn 先刷出缓冲再按单一 `AsyncStream` 严格 FIFO 投递，杜绝丢字与乱序。
    - `SessionStreamReducer.swift`：确定性纯函数状态机，严格按 `lastAppliedSeq` 去重、识别缺口并触发 `session.attach(lastSeq:)` 补帧、支持 `SNAPSHOT_REQUIRED` 对齐 `earliestSeq - 1`。
    - `WorkspaceCoordinator.swift` / `+Events.swift`：收到 `host.status` 后自动请求 `session.list` 并对齐 `session.snapshot`；跟踪 `session.create` / `prompt` / `steer` / `abort` / `ui_response` 的 `ack.replyTo` 与错误透传；发送失败保留并落盘草稿、发送成功清理草稿；切换或退出会话自动 `session.detach` 并取消跟踪；`RelayWSTransport+Lifecycle` 同步收紧仅对已跟踪会话按连续序号推进 `activeSessions`。
  - **完整 `Home` 工作台与 `Chat` 流式对话 UI（严格对齐 [docs/ios-design.md](ios-design.md) 与[交互原型 v3](pipi-ios-design-prototype.html)）**：
    - `Features/Home/`：`HomeView`、`HomeWorkspaceComponents`（`OfflineBanner`、`PendingReviewsBar` 跨主机聚合独立/关联审批与阻塞弹窗、`HostFilterChips` 单机隐藏/多机浮现且仅筛选会话、`SessionRowCard`）、`PendingReviewPreviewSheet`（M1-09 审阅元数据过渡浮窗）与 `CreateSessionSheet`（在线多机切换 + `allowed_roots` 目录选择 + 失败内联提示）；`HostsManageView` 补充多机「看会话」跳转筛选。
    - `Features/Chat/`：`ChatView`、`MessageListView`（用户右对齐气泡、Agent 左对齐通栏、`ToolCallCard` 联动设置页默认折叠态、`CodeBlockView` 联动设置页自动换行与复制、`onScrollGeometryChange` 向上阅读不抢滚动条 + 悬浮 Liquid Glass「回到底部」圆钮）、`ComposerBar`（悬浮 Liquid Glass 输入胶囊、空闲 `prompt` / 运行中 `steer`、离线与草稿提示）与 `UIRequestSheet`（完整支持 `confirm`/`select`/`input`、显式取消、稍后处理与实时倒计时超时保护）。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` **100% 全绿**：基础密钥/Schema/黄金向量/Markdown 链接校验通过，Go `relay`/`daemon` `-race` 全绿，`swiftlint` 53 个 Swift 文件 0 错误（3 条旧基线警告，本次新增代码 0 警告），`swift test` 6 套件 27 项 `Swift Testing` 全绿（新增 `DraftStore`、`DeltaCoalescer`/`SessionStreamReducer`、`WorkspaceCoordinator` 与 `RelayWSTransport` 防越界单测），iOS Simulator 编译 `Build Succeeded`（0 警告）。
  - 真机 **WYQ（iPhone 16 Plus）** `Debug` 编译、签名、安装并拉起 `com.wyq.pipi` 成功。
- **Next Session Notes**:
  - 认领 **`M1-10`**：新增 `PipiMarkdown`（按 `ADR-09` & `ios-design.md §3.4` 封装 `swiftlang/swift-markdown` 隔离解析块级 AST 与 `:::question`）、落地纯原生 `PlanReviewView`（替换 `PendingReviewPreviewSheet` 入口，支持段落 Comment 批注、`review.fetch`/`approve`/`deny`、`REVIEW_STALE` 自动刷新与批准二次确认开关）、开通 APNs 注册上报并联动 `SettingsView` 与 `DeepLinkRouter`，最后完成 5G 真机两条审阅闭环验收。

### 2026-12-24 — `M1-09` 开工交接

- 任务待实现。已在 [M1-09 任务定义](TASKS.md#m1-09-home-会话待审工作台与极简高性能流式对话页含双向-ui-弹窗与草稿暂存) 补齐运行时模块、App 导航、设置和测试接线。沿用现有 Go 服务端与 v1 Payload。
- **先跑通单机派活**：从 `AppStore+Transport.swift` 接入 `host.status`，收到后拉取 `session.list`，按主机应用 `session.snapshot` 和增量更新。新建任务从当前在线主机的 `allowedRoots` 选择目录，按 `ack.replyTo` 确认创建结果并进入 Chat。覆盖主机离线、目录不可选和创建失败。
- **接入流式对话与重连**：复用 `RemoteTransport`，按 `(hostId, sessionId)` 隔离会话和已应用的序号。用 33ms 合帧更新尾部消息，验证重复事件、缺口与重连补帧；退出或切换会话时验证订阅状态。覆盖 `prompt` / `steer` / `abort`、工具折叠和向上阅读时保持滚动位置。
- **完善工作台与草稿**：主机筛选仅作用于会话列表；顶部跨主机汇总 `plannotator.opened` / `closed` 与阻塞交互。支持 `confirm` / `select` / `input` 的回复、取消、超时，并确保回到原主机和请求。草稿按主机和会话隔离，300ms 防抖保存，覆盖发送失败保留、返回与后台保存、重启恢复、Settings 清空。
- **本地基线**：`a67aee1` 上运行 `make verify` 通过。18 项 Swift Testing 通过，iOS 模拟器构建成功，SwiftLint 有 4 条基线警告、0 条严重错误。工具链为 Go 1.27.5、Xcode 27.3、Swift 6.4.4、SwiftLint 0.52.3。已确认 iPhone 17 Pro Max（iOS 26.5）模拟器可用且已启动。
- **联调准备**：PATH 上的 `pipid` 构建元数据为 `810db01` 且含本地修改，本机未发现运行中的 `pipid`。已从 `a67aee1` 构建临时联调副本并验证 CLI 可运行。联调使用该源码版本或更新版本，确认冷启动收到 `host.status` 后再拉取会话快照。本次未启动服务或连接真机。

### 2026-12-24 — 修复 iOS 冷启动跨端握手（`M1-07` / `M1-08` 回归）
- 宿主机收到通过 E2EE 认证及防重放校验的 `host.hello` 后，先为该设备持久化推进发送 `epoch`，再回复 `host.status`；落盘失败不回状态。宿主机按加密顺序将帧入队。协议仅补充握手行为，不改变帧结构、密钥或重放窗口。
- 真实 `pipi-relay` Go E2E 先复现旧代际回包被拒；修复后只重启模拟手机、保留宿主机连接即可收到 `host.status`，并确认宿主机新代际已落盘。保留宿主机重启、防重放和恢复通信回归。
- 验证：目标 E2E `go test -race -count=3`、`make verify`、`git diff --check` 均通过。未重部署或做真机复测；实际环境需更新 `pipid`。

### 2026-12-24 — iOS 代码审核回归（`M1-08`）
- 延续已有修复：WebSocket 首次 Pong 后才推进连接 epoch；Ping 超时主动关闭连接；鉴权失败停退避、可手动重试；并发发送保序且旧连接的队列不跨连接复用；HostStore 读改写串行。
- 补齐前台重连、扫码失败重试与确认页顺序、HTTPS 中继校验、逐主机启动容错及拒帧诊断。配对展示输入来源和完整主机公钥；解绑提示仅删除本地数据，宿主机授权需另行吊销。4 MiB 默认帧上限与中继和 daemon 一致。
- 验证：`make verify` 通过（18 项 Swift 测试与 iOS Simulator 无签名构建）；新增握手鉴权失败 / 手动重试 / 100 帧并发保序、中继 URL 拒绝及 HostStore 并发更新覆盖。
- 未验证真机扫码、前后台切换及真实中继鉴权；未加依赖后台持续运行的定时断开。`aps-environment` 随 `M1-10`，端侧授权吊销随 `M2-01`。冷启动跨端问题已由上方握手回归条目收尾。

### 2026-12-24 — 首页标题与配对空态布局（`M1-08`）

- 恢复原生 `Pipi` 大标题，上移首次配对内容，并将说明卡片到扫码按钮的间距从 24 pt 增至 36 pt。
- `make verify` 通过。iPhone Duo（iOS 27.2）外屏截图确认标题与配对布局，内屏未复测。

### 2026-12-24 — iPhone Duo 首页工具栏安全区（`M1-08`）

- 移除首页「设置」按钮的 `.ignoresSafeArea()`，由原生工具栏适配镜头与状态栏的位置。
- `make verify` 通过。iPhone Duo（iOS 27.2）外屏确认两个入口均避开镜头，可以打开对应页面并返回首页。内屏及开合切换尚未验证。

### 2026-12-23 — 主机管理空态扫码入口修复（`M1-08`）

- 归档 Gemini 的[五页交互原型 v3](pipi-ios-design-prototype.html)，供后续页面开发参考。
- 将「扫码配对」改为同组的原生列表按钮，图标与文字整体居中对齐空态说明，分隔线两侧等距，整行可点击。右上角扫码入口复用同一浮窗。
- `make verify` 通过，15 项 Swift 测试和模拟器构建全绿。带本地签名的 Debug 构建在 iOS 26.5 模拟器上首启未出现 Keychain 提示，深浅色下的两个入口均能打开并关闭扫码浮窗。

### 2026-12-23 — iOS 26+ Swift 6 Foundation, E2EE CryptoKit Engine, RelayWSTransport, Pairing UI & CI Stage-2 (`M1-08`)
- **Completed**:
  - **Local SPM + Xcode 27 JSON 双层工程骨架**：
    - 创建 `ios-app/Package.swift`（`swift-tools-version: 6.2`, `.iOS(.v26), .macOS(.v26)`, Swift 6 + `ExistentialAny` + `MemberImportVisibility`），实现严格单向无环 4 模块：`PipiProtocol` ← `PipiCrypto` / `PipiStorage` ← `PipiNetwork`。
    - 创建 Xcode 27 原生 JSON 工程 `ios-app/Pipi.xcodeproj/project.xcproj`（经 `xcprojformatter` 规范化，含 `package-product-members` 链接全部 4 个本地 SPM 产物与 Synchronized Folder `Pipi/`）+ 共享 Scheme `Pipi.xcscheme` + `ios-app/Config/Info.plist`（注册 `pipi://` URL Scheme、相机与 Face ID 权限说明）与 `ios-app/Config/Pipi.entitlements`，`PRODUCT_BUNDLE_IDENTIFIER = com.wyq.pipi`，`IPHONEOS_DEPLOYMENT_TARGET = 26.0`，`SWIFT_STRICT_CONCURRENCY = complete`（不引入 Tuist）。
  - **`PipiProtocol` & `PipiProtocolTests`**：
    - 实现 `JSONValue`（严格区分 Bool/Int/Double/Null）、全部 32 个 `InnerMessageType`、17 个 `PipiErrorCode`（含中文恢复提示）、`OuterE2EEEnvelope`、`RelayControlErrorFrame`、`InnerEnvelope`、全部会话/审阅/APNs Payload、RFC 4648 无 padding `Base64URL` 与 `PipiDeepLink` 解析器。
    - `Swift Testing` 直接加载 `protocol/schemas/envelope.schema.json` 与 `protocol/test-vectors/protocol_frames.json` 校验 32 枚举 100% 对齐与全量往返编解码。
  - **`PipiCrypto` & `PipiCryptoTests`**：
    - 基于 Apple `CryptoKit` 实现 X25519、`pairCode` SHA-256 / 常量时间 HMAC-SHA256 `proof`、单次 `Extract` + 双向 `Expand` HKDF-SHA256（`KeyC2H`/`KeyH2C`）、AES-256-GCM + AAD + 12B 大端序 Nonce、`ReplayWindow` 与 Swift 6 `actor` `E2EESession`（建连先落盘 `send_epoch += 1` Fail-Closed、重启从非零 `recv_epoch` 恢复置 `lastCounter = UInt64.max`、写盘返回后二次防重入校验、脱敏日志 `[REDACTED]`）。
    - 100% 跑通 `protocol/test-vectors/e2ee_v1.json` 全部配对派生、双向正向确定性加密/解密与 5 类负向安全向量。
  - **`PipiStorage` & `PipiStorageTests`**：
    - 协议化 `SecureStore` / `HostStore` / `PreferencesStore`；生产 `KeychainSecureStore` 强制 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 且 `kSecAttrSynchronizable = false`（不进 iCloud）；同步提供 `InMemorySecureStore` 供 macOS 宿主零弹窗确定性单测。
  - **`PipiNetwork` & `PipiNetworkTests`**：
    - 实现 `PairClient`（`POST /v1/pair/claim` + 本地 ECDH/HKDF 派生落盘）、`RelayDiagnosticsClient`（`GET /healthz` 测 RTT）与 `RelayWSTransport` `actor`（`URLSessionWebSocketTask`、连接代数防竞态、20s Ping/60s 超时、1s→30s 指数退避+Jitter、建连自动 `advanceSendEpoch` + 发 `host.hello` + 按 `lastSeq` 补发 `session.attach`、解析 `HOST_OFFLINE.lastSeenAt`/`UNAUTHORIZED`/`REPLAY_DETECTED` 自动恢复）。
  - **iOS 26+ SwiftUI App 壳（`ios-app/Pipi/`）**：
    - `DesignSystem/`：`Assets.xcassets` 11 组 Light/Dark 自适应色彩 Token + `PipiColor`/`PipiTypography`/`PipiSpacing`/`PipiRadius`/`PipiMotion` + `PipiGlass`（原生 `.glassEffect` & `GlassEffectContainer`，支持 `accessibilityReduceTransparency` 实底回退）。
    - `App/`：`PipiApp`（外观联动 + `.onOpenURL` DeepLink）与 `@Observable @MainActor AppStore`（多机长连接编排、配对/重命名/解绑、脱敏诊断缓冲）。
    - `Features/Home/`、`Features/Hosts/`、`Features/Settings/`：冷启动首页空态两步扫码引导 + 右上角 `GlassEffectContainer` 融合双入口、独立 `HostsManageView`（在线/离线诊断与 `lastSeenAt`、`epoch` 展示、重试、左滑重命名/解绑）、`QRScannerView`（原生 `VisionKit` `DataScannerViewController` + 底部「粘贴配对链接 / JSON」手动兜底）+ `PairConfirmSheet`、独立 `SettingsView`（6 大极简分组：外观 `跟随系统/浅色/深色`、审批防误触、APNs 隐私边界、安全与 Keychain 隔离态、iOS Doctor `/healthz` 自检、极简三行「关于」与 3 个原生 Sheet）。
  - **CI 阶段二同步落地**：
    - `.github/workflows/ci.yml`：`verify-ios` 切换为 `runs-on: xcode-27`，增加 Xcode `>= 27.2` 与 `swiftlint` 工具链校验。
    - `scripts/verify.sh`：重构 `verify_ios()`（增加非 macOS 保护、CI 强制 `swiftlint`、解除 `Package.swift` 与 `Pipi.xcodeproj` 互斥并同时执行 `swift test` 与 `xcodebuild -project ios-app/Pipi.xcodeproj -scheme Pipi -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`）。
- **Verification**:
  - `./scripts/verify.sh base`（密钥扫描、4 个协议 JSON、15 个 Markdown 链接）100% 通过。
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && ./scripts/verify.sh go`（`relay/` & `daemon/` `go vet` / `-race` / `golangci-lint`）100% 通过。
  - `./scripts/verify.sh ios`：`swiftlint` 36 文件 **0 violations (0 error, 0 warning)**、`swift test` 4 个套件 15 项 `Swift Testing` 用例全绿、`xcodebuild build`（iOS Simulator 26.0+ / Swift 6 严格并发）`Build Succeeded`。
- **Next Session Notes**:
  - 认领 **`M1-09`**：在 `ios-app/Package.swift` 新增 `PipiRuntime` 模块（33ms `DeltaCoalescer` actor + 会话流状态机 `SessionStreamReducer`）与 `PipiStorage/DraftStore`（300ms 防抖离线草稿持久化），落地完整 `Home` 工作台（跨主机聚合待审快捷栏含独立审批、单机极简/多机筛选活跃会话列表、白名单目录新建任务 Sheet）以及极简流式 `Chat` 页面与阻塞型 `session.ui_request` 原生弹窗。

### 2026-12-23 — iOS 5-Page Flat Information Architecture Finalization (`Home` + Independent `Hosts` & `Settings`)
- **Completed**:
  - 经交互原型评审与用户定稿，同步升级 [docs/ios-design.md](ios-design.md)、[docs/prd.md](prd.md) 与 [docs/TASKS.md](TASKS.md) 中的 iOS 端信息架构与目录规划：
    1. **2 层扁平工作台首页（`Home`）**：冷启动直达「会话与待审工作台」，置顶跨主机聚合「待审批与交互快捷栏」与按最近活跃倒排的会话列表；单机自动隐藏筛选芯片与主机副标签，多机自动浮现主机筛选芯片与按需离线诊断轻条；0 台主机空态直接在首页展示两步扫码引导。
    2. **首页右上角 `GlassEffectContainer` 融合双入口**：左侧进入纯粹的独立 `Hosts` 主机管理页（在线/离线诊断、`epoch` 状态、扫码配对、重命名/解绑），右侧进入独立的 `Settings` 应用设置页。
    3. **独立 `Settings` 6 大极简分组**：外观与阅读（`跟随系统 / 浅色 / 深色`、代码换行、触觉反馈）、审批与交互习惯（批准防误触确认、工具卡默认态、M2 默认模式）、APNs 通知与隐私边界、安全与本地数据（设备名、Keychain 硬件隔离态、可选 Face ID 锁、`DraftStore` 离线草稿管理）、连接与诊断（iOS Doctor `/healthz` 自检与脱敏日志）、关于（极简三行：`Pipi | <版本号> (<构建号>)`、`问题反馈与建议`、`隐私政策`，点击展示原生 Sheet）。
    4. 同步将 `Features/Sessions/` 演进为 `Features/Home/` 并更新 `M1-08`、`M1-09`、`M2-02`、`M2-03` 目录边界。
    5. 同步校准 iOS 第三方库策略（`ADR-09`、[docs/ios-design.md](ios-design.md) §3.4、`AGENTS.md`）：从「零依赖」升级为「**Apple 原生优先、成熟严选 SPM、Swift 6 零警告、模块内 Adapter 隔离**」（加密与网络坚持原生，`PipiMarkdown` 等复杂解析推荐封装 `swiftlang/swift-markdown`）。
- **Next Session Notes**:
  - 下一步正式认领 **`M1-08`**（按最新定稿的 [docs/ios-design.md](ios-design.md) 落地 `ios-app/`），并在建好 `ios-app/Package.swift` + `ios-app/Pipi.xcodeproj/project.xcproj` 后**同步落地 CI 阶段二（P1 + P2）**（`runs-on: xcode-27`、Xcode `>= 27.2` 校验、CI 强制 SwiftLint、以及重构 `scripts/verify.sh` 解除互斥分支并补齐 `xcodebuild build` 门禁）。

### 2026-12-23 — GitHub Actions CI Stage-1 Hardening (P0: Pre-flight iOS Gate, Concurrency & Timeouts)
- **Completed**:
  - 优化 `.github/workflows/ci.yml`：
    1. 将 `ios-app/` 存在性检测前移至 `verify-base`（`ubuntu-latest`），`ios-app/` 初始化前直接跳过 `verify-ios`，避免无谓排队占用 macOS Runner 导致容量不足被取消（如 CI #10）。
    2. 在 `verify-base` 叠加 PR 路径过滤（仅触及 `ios-app/`、`protocol/`、`.swiftlint.yml`、`scripts/verify.sh`、`.github/workflows/ci.yml` 时在 PR 中触发 `verify-ios`，diff 异常自动 fail-open；`push` 到 `main` 全量触发）。
    3. 补充顶层 `concurrency`（仅 PR 自动取消旧排队任务，`main` 不取消）与各 Job `timeout-minutes` 保护。
- **Next Session Notes**:
  - 下一步正式认领 **`M1-08`**（严格按 [docs/ios-design.md](ios-design.md) 落地 `ios-app/`），并在建好 `ios-app/Package.swift` + `ios-app/Pipi.xcodeproj/project.xcproj` 后**同步落地 CI 阶段二（P1 + P2）**：
    1. 将 `verify-ios` 的 `runs-on` 切换为 `xcode-27`，增加显式 `xcodebuild -version`（`>= 27.2`）校验与 `swiftlint` 安装确认；
    2. 重构 `scripts/verify.sh` 的 `verify_ios()`：增加非 macOS 宿主保护、CI 下未装 `swiftlint` 强制失败（沿用 `.swiftlint.yml` 仅 `error` 阻断）、解除 `Package.swift` 与 `Pipi.xcodeproj` 互斥分支并补齐 `xcodebuild -project ios-app/Pipi.xcodeproj -scheme Pipi -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build` 门禁。

### 2026-12-22 — iOS 26+ Design System, Architecture & Coding Standards Freeze (`docs/ios-design.md`)
- **Completed**:
  - 经与用户对齐，正式沉淀并冻结 [docs/ios-design.md](ios-design.md)，作为 `M1-08` ~ `M2-04` 的 iOS 统一设计与研发规范：
    1. **视觉风格**：对标 iOS ChatGPT / Antigravity / DeepSeek 的极简原生 AI 体验；默认跟随系统深浅色（支持手动切换）+ 中性单色画布 + 主题色与语义色；**原生 Liquid Glass 优先**（仅用于悬浮交互层，阅读正文层保持纯净语义底色）。
    2. **最低版本与工程构建（经用户确认更新 `ADR-09`）**：最低部署目标调整为 **iOS 26.0+**；采用 **Local SPM (`ios-app/Package.swift`) + Xcode 27 JSON 工程 (`Pipi.xcodeproj/project.xcproj`) + Synchronized Folder (`Pipi/`)**，**不引入 Tuist**，兼顾 `make verify-ios` 无模拟器秒跑 `swift test` 与 AI 零冲突维护工程文件。
    3. **代码与测试规范**：明确 6 个纯 Swift SPM 模块单向依赖边界、Swift 6 严格并发、`@Observable`/`actor` 分层、SwiftUI 性能红线、Keychain `AfterFirstUnlockThisDeviceOnly`、OSLog 隐私脱敏与 `Swift Testing` 黄金向量验收门禁。
  - 同步更新 `AGENTS.md`、`README.md`、`docs/architecture.md`（`ADR-09` & §5.1）与 `docs/TASKS.md`（`M1-08`~`M1-10` 契约与目录映射）索引引用；尚未初始化 `ios-app/` 代码。
- **Next Session Notes**:
  - 下一步正式认领 **`M1-08`**（严格按 [docs/ios-design.md](ios-design.md) 落地 `ios-app/`）。

### 2026-12-22 — `pipid start` E2EE Runner Wiring, Real `pipi-relay` E2E Suite & VPS Deployment (`M1-07`)
- **Completed**:
  - `daemon/internal/transport/relay_client.go`：为 `RelayWSConn` 补充 `SendRawFrame` 与 `Ping`（支撑 20s/60s 协议层心跳）。
  - `daemon/internal/hub/hub.go` & `daemon/internal/hub/runner.go`：
    - 新增 `Hub.ClearOnlineDevices()` 与宿主机出站 E2EE 运行循环 `Runner`；
    - 实现出站 WSS 20s/60s Ping/Pong 保活、1s→30s 指数退避重连、每次建连/重启先落盘 `send_epoch += 1`（`ADR-03`）、SQLite 热加载新配对/重新配对设备并即时拦截已吊销设备、处理中继 `DEVICE_OFFLINE`/`UNAUTHORIZED` 控制帧以及重放拒绝回传 `REPLAY_DETECTED`。
  - `daemon/cmd/pipid/start.go` & `daemon/cmd/pipid/main.go`：完整接线 `pipid start`（`--config` / `--relay-url` / `--log-level`），串联 `config`、`store`、`transport`、`push.Trigger`、`power.SleepGuard`、`PiRPCProvider`、`plannotator.Watcher`/`Adapter`、`hub.Hub`、`hub.Runner` 与信号优雅停机。
  - `daemon/internal/hub/e2e_integration_test.go` & `daemon/cmd/pipid/main_test.go`：
    - 现场编译并拉起真实 `pipi-relay` 进程，跑通完整 M1 服务端闭环：`/healthz` → E2EE 配对握手 → `host.hello` → `session.create` / `session.prompt` / 流式事件 / `extension_ui_request`/`response`（含非阻塞过滤）→ 关联会话审阅（`plan`→`/api/deny` + `/api/approve`）→ 独立跨 Agent 审阅（`sessionId=nil`, `annotate`→`/api/feedback` + `/api/approve`）→ 宿主机重启后持久化 `epoch` 递增与 `REPLAY_DETECTED` 恢复；
    - 通过传输线外层密文帧、`pipi-relay` 全量日志与 `relay.db` 磁盘原始字节三层核查，100% 验证中继零明文与零敏感 Token 泄露。
  - 交叉编译产出静态单文件（`CGO_ENABLED=0`）并部署 `pipi-relay`（`linux/amd64`）至公网 VPS：
    - 专用非登录系统用户 `pipirelay` + `systemd` 沙箱加固（`NoNewPrivileges=true`、`ProtectSystem=strict`、`0600` `config.toml` & Apple `.p8`）；
    - 在现有 Nginx 环境中独立挂载 443 TLS 反向代理与 WebSocket `/v1/ws` 长连接升级，并经 Certbot 自动签发 Let's Encrypt 证书与续期任务。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` 100% 全绿（`0 issues`）；无缓存 `-race -count=1 -cover`：`hub` `69.7%`、`cmd/pipid` `47.9%`、`transport` `55.6%`。
  - 公网实测 `GET /healthz` 返回 `HTTP 200`（`ok: true`, `apnsEnabled: true`），`GET /v1/ws` 无 Token 正确透传返回 `HTTP 401 UNAUTHORIZED`。
- **Next Session Notes**:
  - M1 服务端底座已 100% 就绪！下一任务认领 **`M1-08`**（建议切到 **Gemini 4 Neon High** 或 **Carbon High**）：初始化 Swift 6 Xcode 工程 `ios-app/`（`com.wyq.pipi`, iOS 17.0+），实现 `CryptoKit` E2EE + Keychain 持久化 `epoch`（跑通 `e2ee_v1.json` & `protocol_frames.json`）、`RelayWSTransport` 与扫码配对。

### 2026-12-22 — Plannotator Watcher, Anti-SSRF Native Adapter, Scrubbed Push & Session Hub (`M1-06`)
- **Completed**:
  - `daemon/internal/plannotator/`（`types.go`, `watcher.go`, `client.go`, `plannotator_test.go`）：
    - 实现自适应轮询监听器 `Watcher`（活跃会话或待审实例 `1s` / 空闲 `5s` + `NotifyBusy` 立即唤醒），按 `pn-<pid>-<port>` 稳定派生缺失的 `reviewId`，维护并发安全白名单并广播 `plannotator.opened`/`closed`；
    - 支持**关联会话审批（`sessionId != nil`）与独立跨 Agent 审批（`sessionId == nil`）**双模式；
    - 落地双层防 SSRF 策略：`ValidateLoopbackURL` 仅允许本机回环 HTTP 并统一重写为 `http://127.0.0.1:<port>`，传输层 `DialContext` 限制仅拨号 loopback IP 且强制禁用一切 HTTP 重定向（含自定义 `HTTPClient` 注入场景）；
    - `Adapter` 实现 `FetchPlan`（`GET /api/plan` 并缓存 `mode`/`serverSession`/`planRevision`）、`Approve`（`POST /api/approve`）与 `Deny`（按 `mode` 自动路由 `plan`→`POST /api/deny`、`annotate`→`POST /api/feedback`，附结构化段落批注与 `:::question` 回答），并将上游 `HTTP 409` 映射为 `ErrReviewStale`（`REVIEW_STALE`）。
  - `daemon/internal/push/`（`trigger.go`, `trigger_test.go`）：
    - 实现 `HTTPRelaySender`（`POST /v1/push/notify`）与 `Trigger`，接入 SQLite `push_dedup` 持久化去重、滑动窗口限频、控制字符清洗与 64 字符标签截断；支持 `plannotator_opened`（含 `sessionId=nil` 独立审批）、离线 `ui_request` 与长任务完成/异常提醒。
  - `daemon/internal/hub/`（`hub.go`, `hub_test.go`）：
    - 实现宿主机业务编排中枢 `Hub`，串联 `agent.Provider`、`plannotator.Watcher`/`Adapter`、`push.Trigger`、`power.SleepGuard` 与 SQLite `store.Store`，处理全部 M1 内层控制指令与错误码映射，且在活跃独立审批期间自动持有防休眠断言并记录 `audit_logs`。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` 100% 全绿（`0 issues`）；`CGO_ENABLED=0`（`darwin/arm64` & `linux/amd64`）编译通过；`-race` 语句覆盖率：`plannotator` `69.1%`、`push` `70.9%`、`hub` `46.8%`。
- **Next Session Notes**:
  - 认领 **`M1-07`**：交叉编译并部署 `pipi-relay` 至公网 VPS（Caddy 443 TLS + `.p8`），将 `Hub` / `Watcher` / `PiRPCProvider` / `E2EE` 接入 `pipid start` 运行循环，并编写完整 Go 端到端集成测试（经真实 `pipi-relay` 跑通配对、发任务、`extension_ui_request`、关联+独立 `review.fetch`/`deny`/`approve` 闭环并核查中继零明文）。

### 2026-12-22 — Product Strategy Alignment & Scope Tightening (Post Pi Roam Release)
- **Completed**:
  - 针对 Pi 官方推出 Pi Roam（Web/PWA 多人协作 Agentic OS + Radius）及社区第三方通用遥控 App，经与用户确认完成全套产品与路线图文档对齐（`README.md`、`AGENTS.md`、`docs/prd.md`、`docs/architecture.md`、`docs/roadmap.md`、`docs/TASKS.md`、`protocol/PROTOCOL.md`、`docs/PROGRESS.md`）：
    1. **升维 `M1-06` ~ `M1-10`（零架构破坏）**：明确支持**独立（Standalone）跨 Agent Plannotator 审批**（`sessionId == null`，已有 `daemon/internal/protocol` 与 `relay/internal/push` 原生兼容），电脑终端原生 `pi`、Claude Code、OpenCode 触发的本机 Plannotator 均可直接推送手机端纯原生 `PlanReviewView` 批注放行。
    2. **精简 M2 为 4 个高价值任务（取消冗余 M3）**：将原 `M3-01`（跨平台构建与 `launchd`/`systemd` 常驻保活）提前为 `M2-01`；保留 `M2-02`（终端 `pi` 无缝接管）、`M2-03`（`Plan-Only` + `follow_up` + 当前会话向上分页）、`M2-04`（轻量 Git 状态条与原生 Diff Review）。
    3. **明确裁剪低性价比外围项**：移出 JSONL 历史树索引、手机端 Worktree 管理、自研 `SFSpeechRecognizer` 听写（改用系统键盘听写）、顶栏重型控制胶囊、mDNS/Tailscale 多通道热切换、iOS Live Activities 灵动岛；图片附件 `attachments` 归为协议按需预留项。
- **Verification**:
  - 运行 `make verify` 验证全仓库文档链接、Schema、黄金向量与 Go `-race` 测试全绿。
- **Next Session Notes**:
  - 认领 **`M1-06`**：实现 `daemon/internal/plannotator/`、`daemon/internal/push/`、`daemon/internal/hub/`，重点落地自适应轮询、独立审批（`sessionId=nil`）与关联会话双模式、严格 `127.0.0.1` 防 SSRF、按 `mode` 自动路由 `/api/deny` vs `/api/feedback`、`409` → `REVIEW_STALE` 及脱敏 APNs 推送联动。

### 2026-12-21 — `agent.Provider`, `PiRPCProvider` Base & On-Demand Sleep Guard (`M1-05`)
- **Completed**:
  - `daemon/internal/agent/provider.go` & `sandbox.go`：定义面向未来 ACP 演进的 `Provider` / `SessionHandle` 抽象与标准错误；实现 `ValidateAllowedDir` / `ValidateAllowedPath`，经 `filepath.EvalSymlinks` 规范化并按路径段严格校验 `allowed_roots`，阻断 `..` 穿越、兄弟前缀欺骗与软链逃逸。
  - `daemon/internal/agent/jsonl.go`：基于 `bufio.Reader.ReadBytes('\n')` 实现 16MB 安全上限（底层单行字节预算 + 长度双保险防无换行流 OOM）的严格 ASCII LF 分帧器，100% 通过 `protocol/test-vectors/jsonl_framing.json`（含 `U+2028`/`U+2029`、CRLF、空行、256KB 单行及 >16MB 拒绝）。
  - `daemon/internal/agent/pi_rpc.go`：实现 `PiRPCProvider` 基础版，强制注入 `PLANNOTATOR_BROWSER=none` / `PLANNOTATOR_ORIGIN=pi`、启动后探测 `get_state` 同步模型/上下文窗口、严格按 `docs/spike-findings.md` 过滤非阻塞 `extension_ui_request`（`setStatus`/`setWidget`/`notify`）仅放行阻塞交互弹窗（`confirm`/`select`/`input`/`editor`）、支持 `prompt`/`steer`/`follow_up`/`abort`/`RespondUI`，并以独立进程组 `Setpgid` 执行 `SIGINT -> 3s -> SIGKILL` 回收。
  - `daemon/internal/power/`：实现并发安全的按需防休眠控制器 `SleepGuard`（活跃计数 > 0 立即获取、归零后等待宽限期自动释放），macOS 绑定 `caffeinate -i -w <pid>`（含实机冒烟测试），Linux 等平台编译为无副作用 no-op。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` 100% 全绿；`CGO_ENABLED=0`（`darwin/arm64` & `linux/amd64`）编译通过；`-race` 覆盖率：`agent` `69.6%`、`power` `83.1%`。
- **Next Session Notes**:
  - 认领 **`M1-06`**：在 `daemon/internal/plannotator/`、`daemon/internal/push/`、`daemon/internal/hub/` 实现 Plannotator 自适应轮询监听（活跃 1s / 空闲 5s，按 `pn-<pid>-<port>` 稳定派生 `reviewId`）、严格 `127.0.0.1` + 活跃白名单防 SSRF 的原生 JSON 适配器（按 `docs/spike-findings.md` 区分 `plan`→`/api/deny` 与 `annotate`→`/api/feedback`，缓存 `serverSession`/`planRevision` 并映射 `409` → `REVIEW_STALE`）以及脱敏 APNs 推送触发与会话 Hub 联动。

### 2026-12-21 — `pipid` Config, SQLite Persistence & `pair`/`devices`/`doctor` CLI (`M1-04`)
- **Completed**:
  - `daemon/internal/config/`：实现 `~/.config/pipi/config.toml` 自动初始化与加载、X25519 静态密钥对落盘（`host.key`）、`relay.token` 原子写入，强制校验配置文件/密钥/令牌文件权限 `0600`（拒绝 `0644` 等过宽权限），并实现 `RedactingHandler`（`slog.Handler`）自动脱敏敏感字段名与运行时 `Token`/`pairCode`。
  - `daemon/internal/store/`：引入纯 Go SQLite（`modernc.org/sqlite`，`CGO_ENABLED=0`，`0600` + WAL），建齐 `paired_devices`（含持久化 `send_epoch`/`recv_epoch`）、`sessions`、`session_events`、`push_dedup`、`audit_logs` 5 张表，完整实现 `M1-02` 的 `crypto.EpochStore` 接口并通过真实 E2EE 会话与吊销 Fail-Closed 联调验证。
  - `daemon/internal/transport/`：实现对接 `pipi-relay` 的 HTTP 客户端（`/healthz`、`/v1/pair/create|poll|confirm`、`/v1/devices/revoke`）与出站 WSS 客户端（`DialWS` / `SendEnvelope` / `ReadRawFrame`）。
  - `daemon/cmd/pipid/`：实现 `pipid pair`（生成 `pairCode` 与 `pipi://pair?data=...` 终端二维码、长轮询校验 `HMAC-SHA256` `proof`、ECDH+HKDF 派生会话密钥并落盘）、`pipid devices list/revoke`（本地吊销 + 同步中继吊销 + 审计日志）与 `pipid doctor`（配置/密钥/DB `0600`、`allowed_roots`、`pi`/`plannotator` 二进制与中继 `/healthz` 全链路自检）。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` 100% 全绿；`CGO_ENABLED=0` 本机及 `linux/amd64` 交叉编译通过。
- **Next Session Notes**:
  - 认领 **`M1-05`**：在 `daemon/internal/agent/` 与 `daemon/internal/power/` 实现 `agent.Provider` / `SessionHandle` 抽象、`PiRPCProvider` 基础版（`bufio.Reader.ReadBytes('\n')` 16MB 上限，跑通 `protocol/test-vectors/jsonl_framing.json`、`allowed_roots` + `EvalSymlinks` 防穿越、`PLANNOTATOR_BROWSER=none` / `PLANNOTATOR_ORIGIN=pi`、按 `docs/spike-findings.md` 白名单拦截阻塞型 `extension_ui_request`）及 macOS `caffeinate -i -w` 按需防休眠。

### 2026-12-21 — `pipi-relay` Pairing, WSS Blind Routing & Centralized APNs Gateway (`M1-03`)
- **Completed**:
  - 在 `relay/` 引入 `github.com/coder/websocket`、`github.com/pelletier/go-toml/v2` 与纯 Go `modernc.org/sqlite`，保持 `CGO_ENABLED=0` 跨平台单文件构建（已实测 `darwin/arm64` 与 `linux/amd64` 交叉编译通过）。
  - `relay/internal/store/`：实现 SQLite 持久化层（`0700` 数据目录、`0600` DB 文件、WAL 模式），仅存 `relayHostToken`/`relayDeviceToken` 的 SHA-256 哈希；采用 `(host_id, device_id)` 联合主键支持单台 iPhone 同时纳管多台宿主机，并维护宿主机 `last_seen_at` 与 APNs 注册记录。
  - `relay/internal/pair/`：实现 `/v1/pair/create`、`/v1/pair/poll`、`/v1/pair/claim`、`/v1/pair/confirm` 一次性零知识配对撮合（默认 5 分钟 TTL、单次消费、连续 3 次 `pairCodeHash` 错或宿主机 `proof` 拒绝立即销毁槽位，永不接触明文 `pairCode`）。
  - `relay/internal/hub/`：实现 `GET /v1/ws` E2EE 密文盲路由中心（外层 `v/kind/from/to/epoch/counter` 严格校验与身份防伪造绑定、零知识原样转发 `ciphertext`、目标宿主机离线返回 `HOST_OFFLINE` + `lastSeenAt`、20s/60s Ping/Pong 保活及设备吊销主动踢线）。
  - `relay/internal/push/`：实现集中 Apple APNs 推送网关（`POST /v1/push/register` & `POST /v1/push/notify`）：强制 `.p8` 文件权限 `0600`、标准库 ECDSA P-256 签发 ES256 JWT 并缓存 45 分钟、按 `apnsEnv` 经 HTTP/2 路由至 Sandbox/Production、收到 HTTP `410` 自动清理失效 Token、强制 `DisallowUnknownFields` 与脱敏白名单校验（拒绝正文/控制字符偷渡）、内置去重与滑动窗口限频，且 `BuildAPNsPayload` 与 `protocol/test-vectors/protocol_frames.json` 的 `apnsPayload` 黄金向量 100% 一致。
  - `relay/cmd/pipi-relay/`：实现 `docs/setup-relay.md` 对齐的 `config.toml` 解析、`GET /healthz`、`POST /v1/devices/revoke` 与信号优雅停机，并补齐全模块 `-race` 单测与日志脱敏零泄露断言。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH" && make verify` 100% 全绿（含密钥扫描、协议 Schema/黄金向量/Markdown 链接校验、`relay/` 与 `daemon/` 全量 `go vet` & `go test -race ./...`），`CGO_ENABLED=0` 本机及 `linux/amd64` 交叉编译通过。
- **Next Session Notes**:
  - 认领 **`M1-04`**：在 `daemon/internal/config/`、`daemon/internal/store/`、`daemon/internal/transport/` 与 `daemon/cmd/pipid/` 实现纯 Go SQLite 持久化（接入 `M1-02` 的 `crypto.EpochStore`）、`pipid pair`（对接 `POST /v1/pair/create`、`GET /v1/pair/poll`、`POST /v1/pair/confirm`）、`pipid devices list/revoke`（对接 `POST /v1/devices/revoke`）与 `pipid doctor`。

### 2026-12-21 — E2EE Crypto Engine & Persistent Epoch Anti-Replay (`M1-02`)
- **Completed**:
  - 在 `daemon/internal/crypto/` 基于 Go 1.27 标准库（零第三方依赖）实现完整 v1 E2EE 密码学套件：
    - `keys.go`：X25519 密钥生成/编解码、256-bit `pairCode` 生成与 `SHA-256` 摘要、`HMAC-SHA256` 常量时间配对证明校验（`PAIR_CODE_INVALID`）、ECDH + 单次 `hkdf.Extract` / 双向 `hkdf.Expand` 派生 `KeyC2H`/`KeyH2C`，并为 `KeyPair` 与 `SessionKeys` 实现 `[REDACTED]` 日志脱敏及 `Zero()` 内存清零。
    - `aead.go`：12B Nonce（`uint32_be(epoch) || uint64_be(counter)`）、零额外拼接分配 AAD（`pipi:v1:<kind>:<from>:<to>`）以及无状态 `SealFrame`/`OpenFrame`（统一映射 `E2EE_DECRYPT_FAILED`）。
    - `session.go` & `errors.go`：并发安全的对端 `Session` 与 `EpochStore` 接口（预初始化双向 `cipher.AEAD`）。强制先 `AdvanceSendEpoch`（`send_epoch += 1` 落盘成功后重置 `counter = 1`，防 `uint32`/`uint64` 回绕并含密钥轮换阈值告警）；接收端遵循「路由绑定 → 无副作用字典序重放预检（`REPLAY_DETECTED`） → AES-GCM 认证 → 跨代际落盘 `recv_epoch` 并推进游标」，且从磁盘恢复非零 `recv_epoch` 时将 `lastCounter` 置为 `MaxUint64` 以彻底阻断宿主机重启后的同代际重放。
  - 编写 `daemon/internal/crypto/crypto_test.go`：100% 跑通 `protocol/test-vectors/e2ee_v1.json` 全部配对派生、正向确定性加解密与 5 类负向安全向量，并覆盖宿主机崩溃重启恢复、伪造高 `epoch` 防游标污染、存储写失败闭锁（Fail-Closed）、并发 `-race` 及基准测试。
- **Verification**:
  - `GOROOT= PATH=/opt/homebrew/bin:... make verify` 100% 全绿；`CGO_ENABLED=0 go build ./...` 与 `go test -race -cover ./...` 通过（`daemon/internal/crypto` 覆盖率 `92.1%`）。
- **Next Session Notes**:
  - 认领 **`M1-03`**：在 `relay/` 实现一次性配对撮合（5 分钟 TTL、3 次失败销毁）、`/v1/ws` 密文盲路由（离线返回 `HOST_OFFLINE` + `lastSeenAt`）以及集中 `.p8` ES256 JWT APNs 推送网关（45 分钟缓存、脱敏白名单强校验、HTTP `410` 自动清理）。`M1-04` 在 `daemon/internal/store/` 接入 SQLite 时可直接实现 `crypto.EpochStore` 接口。

### 2026-12-21 — Go 1.27 Skeleton & Protocol Models (`M1-01`)
- **Completed**:
  - 初始化 `relay/go.mod` 与 `relay/cmd/pipi-relay/`（`go 1.27`，零外部依赖，含 CLI 参数解析单测）。
  - 初始化 `daemon/go.mod`、`daemon/cmd/pipid/`（子命令路由骨架与单测）及 `daemon/internal/protocol/`（完整 v1 外层 E2EE 信封、AAD 生成、配对载荷、内层信封、全部业务/原生审阅/APNs 结构体及严格校验）。
  - 编写 `daemon/internal/protocol/protocol_test.go`：直接加载 `protocol/schemas/envelope.schema.json` 与 `protocol/test-vectors/protocol_frames.json`，验证 Go 枚举与 Schema 100% 一致以及全量帧双向 round-trip + 负向边界校验。
- **Verification**:
  - `unset GOROOT && export PATH="/opt/homebrew/bin:$PATH"` 下 `CGO_ENABLED=0 go build ./...`（`relay/` & `daemon/`）通过，`make verify`（含 `go vet` & `go test -race ./...`）100% 全绿。
- **Next Session Notes**:
  - 认领 **`M1-02`**（建议切到 **Gemini 4 Neon High** 或 **Carbon High**）：在 `daemon/internal/crypto/` 使用 Go 1.27 标准库实现 X25519 + HKDF-SHA256 + AES-256-GCM 与持久化 `(epoch, counter)` 防重放，跑通 `protocol/test-vectors/e2ee_v1.json` 全量正负向用例。

### 2026-12-21 — M0 Toolchain Upgrade & Technical Spike (`M0-02`, `M0-03`)
- **Completed**:
  - 升级 Homebrew Go 至 **`go1.27.5 darwin/arm64`**（`/opt/homebrew/bin/go`，提示 PATH 中 `~/.gvm/gos/go1.25.0/bin` 阴影需优先使用新版）。
  - 实测 Pi CLI `1.10.0` (`--mode rpc`) 与 Plannotator `0.29.24`（含 `@plannotator/pi-extension/server/serverPlan.ts` 源码核查），产出 [docs/spike-findings.md](spike-findings.md) 并回写校准 `protocol/PROTOCOL.md`：
    1. Pi RPC 启动期会发送非阻塞 `extension_ui_request`（`setStatus` / `setWidget` / `notify`），`M1-05` 必须按 `method` 白名单仅拦截阻塞交互类弹窗。
    2. Plannotator `plan` 模式拒绝走 `POST /api/deny`，`annotate` 模式走 `POST /api/feedback`（`/api/deny` 返回 404）；同时均通过 `serverSession` / `planRevision` 做 HTTP `409` 防错投保护，已新增错误码 `REVIEW_STALE`。
    3. `plannotator sessions --json` 不一定自带 `reviewId`，`M1-06` 需按 `pn-<pid>-<port>` 稳定派生。
- **Verification**:
  - `make verify` 全绿。
- **Next Session Notes**:
  - M0 全部完成，可直接认领 **`M1-01`** 开始初始化 Go 1.27 `relay/` 与 `daemon/` 工程骨架及共享协议模型。

### 2026-12-21 — Product & Architecture Refinement (`M0-01`)
- **Completed**:
  - 二次审查产品需求与技术风险，完成 4 项关键优化并同步更新全套文档与协议向量：
    1. **ADR-04 升级为纯原生 `PlanReviewView`**：移除 `WKURLSchemeHandler`、HTTP/SSE 隧道（`tunnel.*`）与 `mobile-inject.css`，改用 `review.fetch` / `review.detail` / `review.approve` / `review.deny` 对接 `pipid` 本地 Plannotator JSON 适配器，聚焦原生看 Plan + 段落 Comment + `:::question` 卡片 + 审批；`Diff Review` 移至 `M2-06`。
    2. **ADR-05 精简安全锁屏通知**：移除高危的锁屏免解锁盲审 Approve 与 `/v1/relay/rpc` 短连接接口，点击通知经 Face ID 直达原生审阅页。
    3. **ADR-03 加固重启防重放**：明确持久化 `epoch` 自增规则与接收端 `(epoch, counter)` 严格字典序校验，并补充 `e2ee_v1.json` 跨重启降级 `epoch` 负向向量。
    4. **重塑 M0–M3 垂直切片开发过程**：前置 `M0-03` 实测探针、将 APNs 融入 M1 闭环以尽早达成 Dogfooding、将终端接管（`M2-01`）从 Phase 4 大幅前移、补充离线诊断与输入草稿暂存需求。
- **Verification**:
  - `make verify` 全绿（校验 `envelope.schema.json`、`protocol_frames.json`、`e2ee_v1.json` 与全部 Markdown 链接）。
- **Next Session Notes**:
  - 执行 `M0-02`（本机 Go `1.25.0` 升级至 `1.27+`）与 `M0-03`（实测本机 `pi --mode rpc` 与 `plannotator 0.29.24` 接口并产出 `docs/spike-findings.md`），随后即可无缝启动 `M1-01`。

### 2026-12-20 — Phase 0 Freeze & Cross-Agent Harness (`P0-DOCS`, `P0-HARNESS`)
- **Completed**:
  - 建立零配置 E2EE 中继架构与跨 Agent 治理底座（`AGENTS.md`、黄金向量、`Makefile`、`scripts/verify.sh`、CI）。
  - `protocol/test-vectors/e2ee_v1.json` 初始密文帧已通过 Go 与本机 Apple `CryptoKit` 字节级交叉验算。

---

## 4. Deviations & Escalations

> 如后续任何 Agent 发现已冻结 ADR（`ADR-01`~`ADR-09`）或 `PROTOCOL.md` 存在实际技术障碍，请在此登记问题与备选方案，**严禁私自篡改架构**，待人类决策后再行变更。

- （当前无未决偏差）
