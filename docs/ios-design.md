# Pipi iOS 客户端设计、架构与代码规范（iOS 26+）

> 本文档是 **`ios-app/`（`com.wyq.pipi`）** 在 **`M1-08` ~ `M2-04`** 阶段的单一设计与工程规范源。所有 iOS 视觉样式、工程构建、模块分层、Swift 6 并发写法、SwiftUI 性能与测试验收均以本文档为准，同时须严格遵守 [AGENTS.md](../AGENTS.md)、[architecture.md](architecture.md) 与 [PROTOCOL.md](../protocol/PROTOCOL.md)。

---

## 1. 目标环境与工程定位

| 维度 | 基准约定 | 说明 |
| :--- | :--- | :--- |
| **Bundle ID** | `com.wyq.pipi` | 对齐 Apple APNs 与 DeepLink (`pipi://`) |
| **最低系统版本** | **iOS 26.0+** | 原生拥抱 **Liquid Glass** 与最新 SwiftUI 能力，无旧版系统兼容包袱 |
| **工具链与语言** | **Xcode 27.2+（本机 27.3） / Swift 6** | 强制开启 `SWIFT_STRICT_CONCURRENCY = complete` |
| **工程文件格式** | **Xcode 27 JSON (`project.xcproj`)** | 取代传统 `project.pbxproj`，配合 Synchronized Folders，对 Git Diff 与 AI Agent 极度友好 |
| **构建体系** | **Local SPM (`Package.swift`) + 薄 App 壳** | **不引入 Tuist / CocoaPods**；原生优先、成熟严选 SPM 依赖（见 §3.4 & `ADR-09`） |
| **产品形态** | **薄聊天壳 + 厚审阅页** | 聚焦收锁屏提醒、毫秒级原生看 Plan + 段落 Comment + 审批、轻量派活与看进度 |

---

## 2. 视觉设计风格与 Design System

### 2.1 设计美学原则（对标 ChatGPT / Antigravity / DeepSeek iOS）
1. **画布极致克制**：拒绝厚重卡片边框与桌面 IDE 式信息堆砌。对话流与 Plan 审阅正文采用大面积纯净 Edge-to-Edge 画布，让正文排版、代码块与批注气泡成为绝对视觉中心。
2. **Liquid Glass 分层红线（只用于悬浮交互层，绝不用于内容阅读层）**：
   - **必须使用原生 Liquid Glass**：顶部悬浮导航控件、底部悬浮输入胶囊（Composer Pill）、悬浮「待审阅」横幅、Plan 审阅页底部悬浮审批操作栏（`GlassEffectContainer`）、回到底部悬浮圆钮、轻浮层状态胶囊。
   - **禁止使用玻璃材质**：对话消息区、代码块、Plan 审阅正文段落、列表内容区一律使用纯净语义底色，确保长文阅读与深色模式下的极致对比度。
3. **单手拇指热区优先**：高频动作（发指令 / 插话中止 / 点段落加批注 / 退回修改 / 批准执行）全部收敛在拇指自然可达的底部悬浮区或正文直接点按交互中。

### 2.2 色彩 Token 体系（`PipiColor`，系统动态语义色优先）
默认 **跟随系统深浅色**，设置页支持手动切换，面向用户的外观选项文案统一为 **`跟随系统 / 浅色 / 深色`**（不使用“OLED 深色”等技术术语）。全部背景、表面、文字、分隔线与状态色**优先采用 Apple iOS 系统动态语义色**（自动适配浅/深色、Sheet 升阶 Elevated 层次与高对比度无障碍模式），仅在 `Assets.xcassets` 保留全局主题点缀色 `AccentColor`：

| Token | 系统语义色映射 | 用途 |
| :--- | :--- | :--- |
| `bgCanvas` | `Color(uiColor: .systemBackground)` | 主画布（Chat、Plan 审阅正文） |
| `bgGroupedCanvas` | `Color(uiColor: .systemGroupedBackground)` | 分组页底层背景 |
| `bgSurface` | `Color(uiColor: .secondarySystemBackground)` | 卡片、用户消息气泡、代码块底色 |
| `bgGroupedSurface` | `Color(uiColor: .secondarySystemGroupedBackground)` | 分组内容卡片面 |
| `bgElevated` | `Color(uiColor: .tertiarySystemBackground)` | 弹出浮层、可折叠工具卡、减透明度实底 |
| `borderSubtle` | `Color(uiColor: .separator)` | 自适应极细分隔线与代码块轻描边 |
| `textPrimary` | `Color.primary` | 主正文与标题 |
| `textSecondary` | `Color.secondary` | 时间戳、主机诊断信息、思考摘要、次级标签 |
| `accent`（主题色） | `Color.accentColor`（`Assets.xcassets/AccentColor`：Light `#2563EB` / Dark `#5B8CFF`） | 主操作按钮、发送键、选中态、当前焦点 |
| `semanticPending` | `Color.orange` | **Plan 待审批**、阻塞 UI 弹窗、段落批注高亮条 |
| `semanticSuccess` | `Color.green` | 主机在线呼吸点、批准执行、工具执行成功 |
| `semanticDanger` | `Color.red` | 停止确认中的破坏性操作、退回警告、错误/离线告警 |

> **铁律**：
> 1. 业务 View **严禁硬编码 `Color(red:...)` 或十六进制色值**，统一引用 `DesignSystem/PipiColor.swift` 静态 Token。
> 2. **`List`、`NavigationStack` 与 `.sheet` 禁止通过 `.scrollContentBackground(.hidden)`、`.listRowBackground(...)` 或手动覆盖背景来破坏系统原生的分层与 Sheet 升阶背景**；原生 `Toggle` 等控件保持系统默认色彩。

### 2.3 排版、间距与圆角规范（`PipiTypography` / `PipiSpacing`）
- **动态字号（Dynamic Type）**：全量基于语义字体阶梯，确保系统字号放大不截断、不重叠：
  - 正文阅读（Chat / Plan）：`.body` + `lineSpacing(5)`，段落间距 `12pt`；宽屏/横屏下正文阅读容器最大宽度 `680pt`。
  - 标题层级：`H1` `.title2.bold()`、`H2` `.title3.semibold()`、`H3` `.headline`。
  - 代码 / 路径 / 命令 / Diff：`.system(.callout, design: .monospaced)`；围栏代码块正文用 `.system(.footnote, design: .monospaced)` + 流畅横向滚动 + 右上角语言标签与一键复制按钮。
- **网格与同心圆角（Concentric Corners）**：
  - 间距 4pt 步进：`xs(4) / sm(8) / md(12) / lg(16) / xl(24)`。
  - 悬浮输入栏 / 审批操作栏使用 `.capsule` 或 `.rect(cornerRadius: 24, style: .continuous)`；卡片 `16pt`；代码块 `12pt`；微徽标 `8pt`。

### 2.4 原生 Liquid Glass 与系统控件优先规范（`DesignSystem/PipiGlass.swift`）
基于 **iOS 26.0+** 原生 API，遵循 **「系统原生控件优先、绝不双重叠加玻璃」** 原则：
- **导航栏与 Toolbar 红线**：顶部导航栏与工具栏按钮**一律直接使用系统原生 `ToolbarItem` / `ToolbarItemGroup` + 标准 `Button`**（例如首页右上角将「主机管理」与「设置」放入同一个 `ToolbarItemGroup(placement: .topBarTrailing)`，iOS 26 自动渲染单层融合 Liquid Glass 胶囊）。**严禁在 `.toolbar` 内手动嵌套 `.glassEffect` 或 `GlassEffectContainer`**，否则会产生双重玻璃背景。
- **标准系统控件优先**：内容区按钮统一使用 `.buttonStyle(.bordered / .borderedProminent)` + `.controlSize(...)`；悬浮于内容之上的独立按钮优先使用原生 `.buttonStyle(.glass / .glassProminent)`；空态使用 `ContentUnavailableView`；键值对行使用 `LabeledContent`。
- **自定义悬浮容器**：仅在脱离系统导航栏的自定义悬浮复合容器（如底部输入胶囊、悬浮「待审阅」横幅、Plan 审阅页底部「退回修改 + 批准执行」双操作栏）使用 `.glassEffect(.regular.interactive(), in: shape)` 或 `GlassEffectContainer(spacing:)`。
- **无障碍兼容**：统一检查 `@Environment(\.accessibilityReduceTransparency)`，开启减透明度时自动回退为高对比度 `bgElevated` + `borderSubtle` 描边。

### 2.5 动效与触觉反馈规范
- **统一动效曲线**：交互展开、折叠、悬浮条进出统一使用 `.spring(response: 0.32, dampingFraction: 0.86)`；当 `@Environment(\.accessibilityReduceMotion)` 为 `true` 时退化为 `.easeInOut(duration: 0.15)` 淡入淡出。
- **触觉反馈（`sensoryFeedback`）**：
  - 配对成功 / 审批批准成功 → `.success`
  - 添加段落批注 / 选中 `:::question` 选项 / 切换模式 → `.selection`
  - 中止任务 / 退回修改 / 错误提示 → `.warning` / `.error`

### 2.6 五大核心页面布局与交互规格（2 层扁平导航）

> **导航层级约定**：采用对标 Antigravity / ChatGPT 的 **2 层扁平架构**——冷启动直接进入 **`Home`（会话与待审工作台）**，1 步直达 `Chat` 或 `PlanReviewView`；低频的设备运维（`Hosts`）与全局偏好（`Settings`）彻底解耦为两个独立二级页，从首页右上角系统原生 **`ToolbarItemGroup(placement: .topBarTrailing)`**（iOS 26 自动融合为单层液态玻璃双按钮）一键进入。

| 页面 | 视觉布局规范 | 关键交互与性能要求 |
| :--- | :--- | :--- |
| **1. 工作台首页（`Home`）** | 大标题 `Pipi` + 右上角系统原生 **`ToolbarItemGroup`** 双按钮（左：主机管理图标叠极简状态点，有在线主机为绿、全离线为灰；右：独立设置图标，由系统自动提供单层 Liquid Glass）；复用 `WorkspaceSessionFeedView`（原生 `List(.insetGrouped)` 行级虚拟化）：**置顶「待审批与交互快捷栏」**（局部琥珀色提示，**始终跨主机聚合**，显式标注「独立审批」`sessionId == nil`、关联会话 Plan 或阻塞型 UI 弹窗）；下方按项目/随手聊分组的可折叠 `Section`（同一分组内统一按最近活跃时间倒排混合展示活跃与历史会话，历史会话用静音空心圆环标识，M2 叠加 `终端同步` 徽标）；右下角唯一 `45×45` 液态玻璃圆形加号 | **单机极简、多机自适应聚合 + 离线摘要缓存 + 平滑系统动画**：仅配对 1 台主机时自动隐藏筛选芯片与每行主机副标签；≥ 2 台主机时浮现主机筛选芯片（`全部 / 各主机`）与轻量主机标签；冷启动等待 `isBootstrapped` 并区分「连接中 / 已确认离线」，消除空态与离线横幅闪烁；离线时借助 `SessionCacheStore` 展示上次同步会话摘要与轻量离线提示条，仍支持点进 `ChatView` 预先编辑草稿；**0 台主机空态**直接在首页呈现两步扫码引导（`pipid pair` → 扫码）；「新建任务」Sheet 在多机时支持顶部切换在线主机并联动刷新 `allowed_roots`（M2 叠加 `Plan-Only` 开关） |
| **2. 极简流式对话页（`Chat`）** | 从 `Home` 1 步直达、返回回 `Home`。消息列表采用 **100% 纯 UIKit `UICollectionView`**（8 类同构纯 UIKit `CellRegistration` 复用池：`UserBubble`、`Prose`、`CodeBlock`、`Table`、`Thinking`、`ToolRun`、`CopyBar`、`Chrome`，零 `UIHostingConfiguration`、零 SwiftUI 宿主、全部继承 `ChatTranscriptBaseCell` 统一阻断安全区透传与整点取整；底部穿透悬浮玻璃输入栏产生原生折射，横屏/iPad 自动居中 `680pt` 阅读列）。**用户消息**右对齐 `bgSurface` 圆角气泡；**Agent 回复**无气泡左对齐通栏排版；思考过程与工具调用默认单行可折叠微胶囊；顶栏优先展示当前会话标题并在副标题保留项目名与所属主机，右上角系统原生液态玻璃 **`···` 更多菜单**集成「查看 Diff（有改动时轻显文件数）」与「重命名会话」；顶部仅在存在待审计划时浮现「待审阅」横幅；底部悬浮**双行一体化液态玻璃输入卡片**（对标 Antigravity：上行多行输入框，下行左侧 `+` Popover 菜单收纳斜杠命令与引用文件独立全高 Sheet、复合 `[模型 · 思考档位 ▾]` 芯片点开统一半屏 Sheet，右侧**始终单圆钮**动态切换发送/停止） | 后台 `actor` 33ms 节流合帧 + `ChatTranscriptProjector` 连续正文合并分组（`≤4,000` 字 / `≤20` 块软上限）与增量 `reconfigureItems`（流式 `O(1)` 仅重配尾部单块）；正文、用户气泡、代码块、思考展开正文、工具输出与错误条均支持原地长按原生字符级蓝点划选与扩展编辑菜单（「复制整条回复 / 选择全文」），表格支持长按「复制表格」，消息底部操作条亦可一键打开单 `UITextView` 全文「选择文本」Sheet（支持跨表格/代码块自由划选及「排版 / 原文」切换）；折叠/展开态外置至 `ChatSessionViewModel` 跨 Cell 复用持久保留；向上翻页两阶段亚像素锚点补偿（`0.0pt` 原位续接）；用户一旦上滑浏览历史**绝不抢滚动条**并浮现「回到底部」玻璃小圆钮；**`/` 与 `@` 双入口设计**：输入框直接键入 `/` 或 `@` 仍触发挂载于消息列表 `overlay(alignment: .bottom)` 的轻量 `ComposerAutocompleteTray`（零影响 `safeAreaInset` 与滚动锚点），从 `+` 菜单进入则弹出仿 Antigravity 的独立全高 Sheet（`ComposerSlashCommandsSheet` / `ComposerFileMentionsSheet`），配备常驻底部拇指区的 Liquid Glass 搜索胶囊与横向筛选胶囊；空闲发 `prompt` / 运行中空框停止、输入文字切为轻点 `follow_up` 长按松手 `steer`；离线自动落盘草稿；阻塞型 `session.ui_request` 弹出全高（`.large`）原生 Sheet；语音复用系统键盘听写 |
| **3. 纯原生计划审阅页（`PlanReviewView`）** | 从 `Home` 待审栏、Chat 横幅或锁屏 DeepLink 1 步直达。原生导航栏（返回、标题、独立/会话来源与批注计数、刷新）+ 纯原生分块 Markdown 正文（标题/段落/列表/代码块）+ **`:::question` 原生单/多选卡片**（标出 `Recommended`）+ 底部常驻 `GlassEffectContainer` 双操作栏（「退回修改 (N)」与「批准执行」） | **零 WebView，目标打开耗时 <50ms**；轻点任意段落弹出原生批注输入框，已批注段落左侧显示 `3pt` 琥珀竖条与内联批注气泡（支持编辑/删除）；点击「批准执行」遵循设置页防误触二次确认开关（可附备注 `note`）；独立审批与关联会话审批体验一致；`REVIEW_STALE` 保留本地未提交批注并自动刷新；完成或收到 `plannotator.closed` 触发 `.success` 触觉并自动返回；M2 扩展原生 Diff Review |
| **4. 主机管理与主机专属会话页（`Hosts` / `HostSessionsView`）** | 从首页右上角系统原生双按钮左侧进入；顶部导航返回工作台 + 居中标题 `主机管理` + 右上角系统原生 `ToolbarItem` 扫码按钮；单组列表直接展示各主机名称、状态和离线时的上次在线时间（无冗余分组标题、行内详情或会话按钮），整行点击进入 **`HostSessionsView`**；`HostSessionsView` 复用 `WorkspaceSessionFeedView` 展示该主机待处理项与按项目分组的全部会话（活跃 + 历史），右上角原生 `info.circle` 按钮弹出 `HostConnectionDetailsSheet` 查看连接状态与诊断参数 | 专注设备运维与单机工作台，**不混放全局应用设置**；主机列表与主机专属会话页均支持下拉刷新（未在线主机触发立即重连探测，在线主机刷新会话快照）；主机专属会话页在线时右下角 `+` 锁定当前主机新建会话；离线时仍可浏览上次同步的缓存会话并点进 `ChatView` 写离线草稿；列表左滑重命名/本机解绑及相机扫码配对 |
| **5. 应用设置（`Settings`，独立二级页）** | 从首页右上角融合按钮右侧进入；标准原生分组列表，收敛为 **6 大极简分组**：<br>1. **外观与阅读**：外观模式（`跟随系统 / 浅色 / 深色`）、代码块自动换行、触觉反馈开关；<br>2. **审批与交互习惯**：「批准执行」防误触二次确认、工具卡片默认状态（M2 叠加默认 `Plan-Only` 与代码审阅反馈默认发送方式）；<br>3. **通知与锁屏提醒（APNs）**：推送授权与重新同步、脱敏隐私边界说明、3 类事件提醒偏好；<br>4. **安全、设备与本地数据**：本机设备名（可改）与 `deviceId` 短指纹、可选 Face ID 应用锁、`DraftStore` 离线草稿计数与清空；<br>5. **连接与诊断**：一键中继连通性自检（iOS Doctor 测 `/healthz` RTT）、导出脱敏 `OSLog` 诊断日志；<br>6. **关于**：极简三行等高列表——左侧 `Pipi` / 右侧 `<版本号> (<构建号>) ›`、`问题反馈与建议 ›`、`隐私政策 ›`（不加多余副标题与底部重复注脚） | 全部设置项与全局页面实时联动；点击「关于」三行分别打开原生 Sheet：关于详情（展示完整版本号、构建号、Bundle ID、`Protocol v1` 与加密套件，支持复制环境信息）、问题反馈（GitHub Issues 与脱敏模板复制）、隐私政策（零知识 E2EE、脱敏推送、Keychain 隔离与零第三方埋点承诺） |

---

## 3. 基础工程架构与目录规划

### 3.1 双层架构：Local SPM (`PipiCore`) + Xcode 27 `project.xcproj`
为同时满足 **3 秒无模拟器跑完核心单测（`make verify-ios`）** 与 **AI Agent 零冲突维护 Xcode 工程**，采用苹果官方推荐的双层解耦结构，**不引入 Tuist**：

1. **纯 Swift 逻辑全部沉入 `ios-app/Package.swift`**：
   - `swift-tools-version: 6.0`，平台声明 `.iOS(.v26), .macOS(.v26)`，让 macOS 宿主无需启动 iOS Simulator 即可在 `make verify` 中直接运行全套 `Swift Testing` 单测（含跨语言黄金向量验证）。
   - 编译期强制模块单向依赖，彻底禁止下层模块 `import SwiftUI` 或 `import UIKit`。
2. **薄 Xcode App 工程 `ios-app/Pipi.xcodeproj`**：
   - 采用 **Xcode 27 JSON 格式（`project.xcproj`）** + **Synchronized Folder (`Pipi/`)**，新增/移动 `.swift` 文件零手动改工程文件。
   - 仅依赖本地 Swift Package `ios-app/`，负责 SwiftUI 视图、Camera 扫码、APNs `AppDelegate`、DeepLink、Entitlements 与 `com.wyq.pipi` 签名打包。

### 3.2 目录拓扑与单向依赖边界

```text
ios-app/
├── Package.swift                     # Local SPM（Swift 6, .iOS(.v26), .macOS(.v26)）
├── Sources/
│   ├── PipiProtocol/                 # 零依赖：外层/内层信封、业务模型、17 个标准错误码、DeepLink 解析器
│   ├── PipiCrypto/                   # 依赖 PipiProtocol + CryptoKit：X25519 + HKDF-SHA256 + AES-GCM + (epoch, counter) 引擎
│   ├── PipiStorage/                  # 依赖 PipiProtocol：Keychain 协议与实现、EpochStore、HostStore、DraftStore
│   ├── PipiNetwork/                  # 依赖 PipiProtocol + PipiCrypto + PipiStorage：RemoteTransport、RelayWSTransport、PairClient、PushClient
│   ├── PipiMarkdown/                 # Plan Markdown 分块解析器（推荐内部封装 swiftlang/swift-markdown，对外仅暴露 Sendable 模型、稳定 blockId 与 :::question）
│   └── PipiRuntime/                  # 依赖上述模块：DeltaCoalescer (33ms actor)、SessionStreamReducer、HostCoordinator
├── Tests/
│   ├── PipiProtocolTests/            # 加载 protocol/test-vectors/protocol_frames.json 全量编解码断言
│   ├── PipiCryptoTests/              # 加载 protocol/test-vectors/e2ee_v1.json 全正负向 + 重启防重放断言
│   ├── PipiNetworkTests/             # Mock WS：心跳 20s/60s、退避重连、HOST_OFFLINE、lastSeq 补帧、send_epoch 自增
│   ├── PipiMarkdownTests/            # 标题/列表/代码块/:::question/畸形输入/blockId 稳定性测试
│   └── PipiRuntimeTests/             # 33ms 合帧顺序压测、DraftStore 离线防抖、DeepLink 路由队列测试
├── Pipi.xcodeproj/
│   └── project.xcproj                # Xcode 27 JSON 工程格式（薄 App Target + Synchronized Folder）
└── Pipi/                             # Xcode Synchronized Folder（仅 UI 与 iOS 系统集成）
    ├── App/                          # PipiApp.swift, AppDelegate (APNs), AppStore, DeepLinkRouter
    ├── DesignSystem/                 # PipiColor, PipiTypography, PipiSpacing, PipiGlass, 原子组件
    ├── Features/
    │   ├── Home/                     # HomeView, WorkspaceSessionFeedView, ProjectSessionSectionHeader, WorkspaceSessionRow, PendingActionListRow, HostFilterChips, CreateSessionSheet
    │   ├── Chat/                     # ChatView, ChatMoreMenu, MessageListView, ChatTranscriptCollectionView, ChatCollectionCoordinator, ChatTranscriptBaseCell, ChatTranscriptCellViews, 8 Pure UIKit Cells, ComposerBar, UIRequestSheet
    │   ├── PlanReview/               # PlanReviewView, PlanBlockView, QuestionCardView, CommentSheet, ApprovalDock
    │   ├── Hosts/                    # HostsManageView, HostSessionsView, HostConnectionDetailsSheet, HostRowView, QRScannerView, PairConfirmSheet
    │   └── Settings/                 # SettingsView（6 大分组）, AboutSheet, FeedbackSheet, PrivacySheet
    └── Resources/                    # Assets.xcassets, Info.plist, Pipi.entitlements
```

**依赖方向铁律（单向无环）**：
`PipiProtocol` ← `PipiCrypto` / `PipiStorage` ← `PipiNetwork` ← `PipiRuntime` ← `Pipi (UI Features)`。
`PipiMarkdown` 保持零外部依赖，可由 `PipiRuntime` 与 `PlanReview` / `Chat` 复用。

### 3.3 状态管理与关键子系统契约
1. **UI 状态（`@Observable` + `@MainActor`）**：
   - 统一采用 Swift Observation 框架，**严禁混用 `ObservableObject` / `@Published` / `Combine`**。
   - 根状态 `AppStore` 通过 `.environment(appStore)` 注入；页面级 `ViewModel` 为 `@Observable @MainActor final class`，通过依赖注入接收协议接口（而非直接创建 `URLSession` 或 `Keychain`）。
2. **`E2EESession`（`actor`，`PipiCrypto`）**：
   - 严格串行化每对 `(deviceId, hostId)` 的加解密。
   - **建连/重启强制落盘 `send_epoch += 1`**：调用 `EpochStore.advanceSendEpoch(hostId:)` 持久化成功后方可将内存 `counter` 置 `1` 发帧（落盘失败则 Fail-Closed 拒绝加密）；接收端严格校验 `(epoch > lastRecvEpoch) || (epoch == lastRecvEpoch && counter > lastRecvCounter)`，跨代际落盘 `recv_epoch`，重启恢复非零 `recv_epoch` 时将 `lastRecvCounter` 置为 `UInt64.max` 彻底封死同代际重放。
3. **`RelayWSTransport`（`actor`，`PipiNetwork`）**：
   - 实现 `RemoteTransport` 协议，封装 `URLSessionWebSocketTask`。
   - 遵循 `PROTOCOL.md`：每 `20s` Ping/Pong、连续 `60s` 超时判离、`1s → 30s` 指数退避 + Jitter 重连、断线重连后对活跃会话自动带 `lastSeq` 发送 `session.attach` 补帧；中继返回 `HOST_OFFLINE` 时提取 `lastSeenAt` 更新主机诊断态。
4. **`DeltaCoalescer`（`actor`，`PipiRuntime`）**：
   - 后台聚合高频 `text_delta` / `thinking_delta`，固定 **33ms（~30fps）** 节拍批量输出给 `@MainActor` 更新当前尾部消息块，严禁单 token 触发一次 SwiftUI 布局重算。
5. **`DraftStore`（`actor`，`PipiStorage`）**：
   - 按 `(hostId, sessionId)` 对输入草稿做 `300ms` 防抖落盘（存于 `Application Support/Pipi/drafts/` 并标记 `isExcludedFromBackup = true`），弱网/离线/杀进程重开零丢失。
6. **`DeepLinkRouter`（`@MainActor`，`Pipi/App`）**：
   - 统一消费冷启动与热后台 APNs / 相机扫码拉起的 `pipi://review/{hostId}/{reviewId}`、`pipi://session/{hostId}/{sessionId}`、`pipi://pair?data=...`。
   - 冷启动时先缓存 `pendingRoute`，待 Keychain 主机加载完成并建立/复用对应主机连接后自动跳转；若目标主机离线，展示含最后在线时间与「重试」按钮的明确提示页。

### 3.4 第三方库准入与隔离规范（Dependency Policy）
采取 **「Apple 原生优先、成熟严选、模块内隔离」** 策略，避免教条式重复造轮子，同时守住 Swift 6 并发与代码管理质量：
1. **原生优先，短板选成熟库**：
   - **坚持 Apple 原生**：E2EE 密码学（`CryptoKit`）、WSS/HTTP 网络（`URLSessionWebSocketTask`，确保与 Loon/Surge 等系统代理零冲突）、状态管理（`@Observable`）、扫码（`VisionKit` `DataScannerViewController`）、日志（`OSLog`）、测试（`Swift Testing`）。
   - **优先选用成熟第三方库**：原生存在明显短板的领域（如 `M1-10` 复杂 GFM Markdown 解析首选 **`swiftlang/swift-markdown`**；按需引入纯 Swift 代码/Diff 语法高亮或轻量 Keychain 封装）。
2. **仅通过 SPM 引入并锁版本**：严禁引入 CocoaPods、Carthage 或 Tuist；优先选择维护活跃、无臃肿传递依赖、具备规范 Privacy Manifest 的库。
3. **Swift 6 严格并发硬门槛**：必须在 `SWIFT_STRICT_CONCURRENCY = complete` 下零警告编译，禁止引入会将 `@preconcurrency` 或并发告警扩散到业务层的老旧库。
4. **模块内隔离（Adapter 边界）**：第三方库仅允许在对应 Local SPM 模块内部 `import`（例如 `swift-markdown` 仅限 `PipiMarkdown` 内部），对外一律暴露 Pipi 自己的不可变 `Sendable` 模型，绝不向上层 SwiftUI View 泄漏第三方类型，确保随时可替换。

---

## 4. Swift 6 与 SwiftUI 代码规范

### 4.1 Swift 6 严格并发铁律
1. **零警告编译**：`SWIFT_STRICT_CONCURRENCY = complete`，不允许用降级语言模式掩盖并发告警。
2. **显式 `Sendable`**：跨隔离域传递的模型、事件、错误类型必须为不可变值类型（`struct` / `enum`）并显式遵循 `Sendable`。
3. **禁用逃逸后门**：默认禁止 `@unchecked Sendable` 与 `nonisolated(unsafe)`；仅当桥接 Apple 旧 Objective-C Delegate（如 `AVCaptureMetadataOutputObjectsDelegate`）确无替代时，须限制在最小私有类内并附单行安全注释。
4. **结构化并发生命周期**：
   - View 内异步订阅统一使用 `.task` / `.task(id:)`，离场自动取消；严禁在 View `init` 中启动 `Task.detached`。
   - 长驻后台任务（心跳、读循环）须支持显式 `cancel()` 并优雅处理 `CancellationError`。

### 4.2 SwiftUI 性能与现代化写法规范
1. **组件粒度与文件阈值**：严格通过 [.swiftlint.yml](../.swiftlint.yml)（`file_length` 警告 500 / 错误 900；`type_body_length` 350 / 600；`function_body_length` 80 / 150），单个 View 文件建议控制在 250–300 行以内，子视图优先拆为独立 `struct`。
2. **`body` 纯净原则**：禁止在 `body` 中执行 Markdown 解析、正则匹配、排序过滤、`DateFormatter` 构造或密码学操作；所有派生数据在 `ViewModel` / 后台 `actor` 预计算缓存。
3. **稳定 Identity**：`ForEach` 严禁使用 `\.self` 或数组下标索引；消息流与 Plan 分块必须使用稳定 `id`（`messageId` / `blockId`），已完成消息块缓存渲染结果。
4. **现代 API 约定**：
   - 导航统一 `NavigationStack` + 类型安全 `NavigationPath`（禁 `NavigationView`）。
   - 样式统一 `.foregroundStyle(...)`（禁 `.foregroundColor`）、`.clipShape(.rect(cornerRadius:style:))`（禁 `.cornerRadius`）、`.onChange(of:) { old, new in }` 两参写法、`.sensoryFeedback(...)`。
   - **禁止使用 `AnyView`**（一律使用 `@ViewBuilder` 或泛型）。

### 4.3 安全、隐私与错误处理规范
1. **Keychain 保护级别（强制）**：`devicePrivKey`、`key_c2h`、`key_h2c`、`relayDeviceToken`、持久化 `send_epoch` / `recv_epoch` 必须写入 Keychain 且属性严格设为 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`（不进 iCloud 备份，严禁存 `UserDefaults` 或明文文件）。
2. **脱敏日志（`OSLog`）**：统一使用 `os.Logger(subsystem: "com.wyq.pipi", category: ...)`，严禁 `print()`；严禁记录私钥、对称密钥、Token、`pairCode`、`deviceToken`、用户 Prompt 或 Plan 正文（必要调试字段须标记 `privacy: .private`）。
3. **强类型错误映射**：`PipiError` 必须完整覆盖 [PROTOCOL.md §7](../protocol/PROTOCOL.md#7-标准错误码errorcode) 全部 17 个标准错误码，并在 UI 层提供清晰可恢复动作（`HOST_OFFLINE` 展示离线时长与重试、`REVIEW_STALE` 自动刷新、`UNAUTHORIZED` 引导重新配对）。
4. **静态检查零警告**：`swiftlint lint --config .swiftlint.yml` 必须 0 error（业务代码要求 0 `force_cast` / 0 `force_try` / 0 `force_unwrapping`）。

---

## 5. 测试策略与标准研发流程（DoD）

### 5.1 分层测试规范（统一使用 `Swift Testing`）
全部单元测试使用现代 `import Testing`（`@Suite` / `@Test` / `#expect` / `#require` / 参数化 `@Test(arguments:)`），不新增旧式 `XCTestCase`：
1. **跨语言黄金向量测试（阻断门禁）**：
   - `PipiProtocolTests`：直接读取仓库 `protocol/test-vectors/protocol_frames.json`，校验二维码载荷、全部内层消息编解码 round-trip 与 APNs payload 100% 匹配。
   - `PipiCryptoTests`：直接读取 `protocol/test-vectors/e2ee_v1.json`，校验 X25519 + HKDF 派生、双向加解密、AAD 篡改、错方向密钥、重复 `counter`、重启降级 `epoch` 全部正负向用例 100% 通过。
2. **核心引擎与状态机测试**：
   - `PipiNetworkTests`：Mock `WebSocketClient`，验证 20s/60s 心跳、指数退避重连、建连前 `send_epoch += 1` 落盘、`HOST_OFFLINE` 处理、`lastSeq` 补帧。
   - `PipiMarkdownTests`：验证标题、嵌套列表、代码块、`:::question` 单多选卡片、空/畸形 Markdown 容错及 `blockId` 确定性。
   - `PipiRuntimeTests`：验证 `DeltaCoalescer` 并发合帧无丢字无乱序、`DraftStore` 持久化与恢复、`DeepLinkRouter` 冷/热启动排队与消费。
3. **UI 预览覆盖（`#Preview` 矩阵）**：
   - 每个主页面与关键复合组件必须提供 `#Preview`（至少覆盖浅色/深色、空态/加载/离线错误态、真实 Plan 含代码块与 `:::question` 样本）。

### 5.2 单个原子任务交付门禁（Definition of Done）
遵循 [AGENTS.md](../AGENTS.md) 每次仅推进 **1 个原子 Task**，完成前必须全数通过：
1. **统一门禁**：`make verify`（含密钥扫描、协议校验、文档链接校验、`swiftlint`、`cd ios-app && swift test`）100% 全绿。
2. **iOS 工程编译**：`xcodebuild -project ios-app/Pipi.xcodeproj -scheme Pipi -destination 'generic/platform=iOS Simulator' build` 零错误零 Swift 6 并发告警。
3. **真机闭环验收（`M1-10`）**：5G 网络 + 常用代理 App 开启状态下，完整跑通「手机派活审批」与「电脑终端独立跨 Agent Plannotator 审批」两条 APNs 锁屏 → Face ID → `PlanReviewView` 批注/放行闭环。

### 5.3 任务落盘边界映射（对齐 [TASKS.md](TASKS.md)）
- **`M1-08`**：初始化 `ios-app/Package.swift` + Xcode 27 `Pipi.xcodeproj/project.xcproj` + `DesignSystem`（Token + `PipiGlass`）+ `PipiProtocol` + `PipiCrypto` + `PipiStorage`（Keychain & 持久化 `epoch`）+ `PipiNetwork`（`RelayWSTransport` & 配对）+ `Home` 首次空态与顶栏融合双入口骨架 + 独立 `Hosts` 主机管理与扫码配对 + 独立 `Settings` 基础分组（外观/审批偏好/安全/诊断/关于）。
- **`M1-09`**：`PipiRuntime`（33ms `DeltaCoalescer` + 会话流状态机 + `DraftStore`）+ `Home` 完整工作台（跨主机聚合待审快捷栏、单机极简/多机筛选活跃会话列表、按需离线诊断条与多机联动白名单新建任务）+ `Chat`（极简流式对话 + 工具折叠卡 + 阻塞型 `session.ui_request` 弹窗）。
- **`M1-10`**：`PipiMarkdown`（分块 AST + `:::question`）+ `PlanReviewView`（原生批注气泡 + 底部玻璃审批栏 + 防误触确认 + `REVIEW_STALE` 自动刷新）+ APNs 注册与 Settings APNs 状态联动 + `DeepLinkRouter` 冷热启动闭环 + 5G 真机验收。
- **`M2-02` ~ `M2-04`**：在既有模块分层上增量演进（`Home` 加终端同步徽标、`Settings`/`Chat` 加默认 `Plan-Only` 与 `follow_up` / 向上分页 / Git 状态条、`PlanReview` 扩展原生 Diff Review），不破坏底层架构边界。

## iOS 工作台精简规范

首页使用系统动态背景和项目卡片。唯一的新建按钮为右下角 `45×45` 液态玻璃圆形加号（与对话页回到底部玻璃圆钮风格一致），辅助功能名称为「新建任务」。运行、待处理、异常分别用蓝、橙、红色小圆点。空闲与关闭用灰色，空闲本身不能证明执行成功。主机在线可用绿色。

### 输入区行为

按钮直径 36 pt，独立触控区域至少 44 × 44 pt。发送使用动态主题蓝。输入区按实际高度留出滚动空间。

| 任务状态 | 输入内容 | 右侧操作 |
| --- | --- | --- |
| 空闲 | 空或全为空白 | 禁用灰色箭头 |
| 空闲 | 有内容 | 轻点发送普通消息 |
| 运行中 | 空或全为空白 | 主题蓝停止键 |
| 运行中 | 有内容 | 左侧灰色停止键，右侧主题蓝箭头 |
| 发送或停止请求中 | 任意 | 对应按钮显示进度，阻止重复提交 |

运行时，轻点箭头排队。按住 0.45 秒显示「松开插话」，松手只对本条消息执行插话。滑出按钮松手取消，移到停止键松手也不会触发停止。VoiceOver 提供「立即插话」操作。旧的运行中发送偏好仅用于代码审阅反馈。

停止键弹出「停止当前任务？」。只有选择「停止任务」才发送中止请求。取消后继续执行，两种选择都保留草稿。客户端观察到轮次、会话或连接状态变化时取消确认。现有 `session.abort` 按会话发送，不能保证服务端收到请求时仍是原轮次。

### 信息层级

长按用户消息查看时间及适用的发送方式。投递方式不表示实时队列状态。工具调用按偏好展开，失败时保留摘要。审阅页保留明确的批准、退回操作。连接详情按需展示诊断参数，配对身份核对和解绑后果保持可见。
