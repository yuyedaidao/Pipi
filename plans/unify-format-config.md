# 统一 Swift 格式化配置

## Context

在 Xcode 里触发格式化后，`ios-app/Pipi/Features/Home/HomeView.swift` 缩进变成了 2 空格。排查发现本机存在多套互相竞争的 Swift 格式化配置和命令：

| 来源 | 位置 | 是否被 Xcode 自动读取 | 当前缩进 |
| --- | --- | --- | --- |
| Xcode 内置 swift-format（`Editor > Structure > Format File with 'swift-format'`，默认 ⌃⇧I） | 项目根 `.swift-format`（当前不存在） | 会；缺失时退回 swift-format 默认值 | **默认 2** |
| SwiftFormat for Xcode 扩展（菜单 `Editor > SwiftFormat > Format File`，当前绑定 ⌃⇧F） | `~/Library/Group Containers/com.charcoaldesign.SwiftFormat/Library/Preferences/com.charcoaldesign.SwiftFormat.plist`（应用内设置） | 否，沙箱导致读不到项目 `.swiftformat` | 4，但 `infer-options = true` 会从文件现状推断 |
| 项目 `.swiftlint.yml` | 仓库根 | 只用于 lint，与格式化无关 | 未启用缩进规则 |
| 项目 `.editorconfig` | 仓库根 | 编辑器缩进用（非 Xcode 内置格式化） | 之前 Swift 被设为 2（已改 4） |
| XCFormat（已卸载的扩展）残留 | `~/Library/Group Containers/J2XWB65W94.group.com.sugarmo.XCFormat/Configs/` | 否 | 4 |
| 个人草稿配置 | `~/Documents/.swiftformat`、`~/Documents/wyq.swiftformat` | 否 | 4 |

结论：缩进变 2 的直接原因是 **Xcode 内置 swift-format 在没有 `.swift-format` 文件时用默认 `indentation.spaces = 2`**（若走的是 SwiftFormat 扩展，则可能被 `infer-options` 带偏）。本机同时装了 SwiftFormat 扩展和 XCFormat 残留，且快捷键/菜单重复，容易误触。

目标：收敛为**一份** Swift 格式化配置，由 Xcode 原生读取；删除其余格式化配置与扩展。

## Approach

采用 **Xcode 内置 swift-format + 项目内 `.swift-format`** 作为唯一格式化标准（推荐）：

- Xcode 16+ 原生支持，直接读取项目根 `.swift-format`，无需额外扩展，也不需要把配置手动导入本机 App。
- 现有代码（排除被改成 2 空格的 `HomeView.swift`）在 `indentation=4, lineLength=120` 下只有约 12 处 swift-format 警告，迁移成本低。
- 配置文件放进 `ios-app/`（与 `Pipi.xcodeproj`、`Package.swift` 同级），确保 Xcode 项目根能直接发现；只有这一份 Swift 格式配置。

保留：
- `.swiftlint.yml`：这是 lint 规则配置，不是格式化配置，继续保留。
- `.editorconfig`：仍服务 Go/Makefile/TS/JSON/Markdown 等非 Swift 文件；删除其中的 `[*.swift]` 段，Swift 缩进完全交给 `.swift-format`。

不引入新的格式化工具，不改 CI/`scripts/verify.sh`（当前 CI 本来也只跑 SwiftLint）。

## Files to modify

项目内：
- 新增 `ios-app/.swift-format` — Swift 唯一格式化配置（`version: 1`、`indentation.spaces: 4`、`lineLength: 120`）
- `.editorconfig` — 删除 `[*.swift]` 段（避免第二处 Swift 缩进配置）
- `ios-app/Pipi/Features/Home/HomeView.swift` — 用统一配置重新格式化，恢复 4 空格（保留未提交的业务改动）
- 其余 Swift 文件按 swift-format 首次格式化产生的少量修正（约 12 处，可单独确认）

本机清理（删除额外配置/应用）：
- 卸载 `SwiftFormat for Xcode.app`（或在 Xcode 设置中禁用其扩展），删除其全局偏好：
  `~/Library/Group Containers/com.charcoaldesign.SwiftFormat/`
- 删除 XCFormat 残留：
  `~/Library/Group Containers/J2XWB65W94.group.com.sugarmo.XCFormat/`
- 删除未被任何工具自动读取的个人草稿：
  `~/Documents/.swiftformat`、`~/Documents/wyq.swiftformat`
- 清理 `~/Library/Developer/Xcode/UserData/KeyBindings/Default.idekeybindings` 中 SwiftFormat / XCFormat 的过期命令条目，以及 `com.apple.dt.Xcode` 里 `NSUserKeyEquivalents` 的过期 `"Format Active File" = "^$f"`（避免和内置格式化快捷键混淆）
- 保留 `~/.swiftlint.yml` 不存在的现状；如需全局 SwiftLint 配置也不新建，项目级已足够

## Reuse

- Xcode 自带 `xcrun swift-format`（6.4.4），不新增依赖。
- 现有 `.swiftlint.yml` 继续使用，不改规则。
- 现有 `.editorconfig` 保留多语言段，只移除 Swift 段。

## Steps

- [x] 新建 `ios-app/.swift-format`：
  ```json
  {
    "version": 1,
    "indentation": { "spaces": 4 },
    "lineLength": 120
  }
  ```
- [x] 从 `.editorconfig` 删除 `[*.swift]` 段（保留 Go/TS/JSON/Markdown 等段）。
- [x] 清理本机其它格式化来源：卸载/禁用 SwiftFormat for Xcode 扩展并删除其 Group Container 配置；删除 XCFormat 残留 Group Container；删除 `~/Documents/.swiftformat`、`~/Documents/wyq.swiftformat`；清理 Xcode 过期快捷键条目。
- [x] 用统一配置格式化 `ios-app`：
  `xcrun swift-format format --in-place --configuration ios-app/.swift-format -r ios-app/Pipi`
  确认 `HomeView.swift` 恢复 4 空格，业务改动未丢失；确认其余文件仅有少量格式修正。
- [x] 重启/刷新 Xcode，确认 `Editor > Structure > Format File with 'swift-format'` 对已有文件保持 4 空格，且 `Editor > SwiftFormat` 菜单已消失（只剩一套格式化入口）。
- [x] 如需固定快捷键，在 Xcode Key Bindings 中把 ⌃⇧F/⌃⇧I 之一绑定到内置 `Format File with 'swift-format'`，不再使用扩展命令。

## Verification

1. `xcrun swift-format lint --configuration ios-app/.swift-format -r ios-app/Pipi` 无新增警告（预期 0 或仅保留未改业务的既有规则）。
2. `git diff` 确认 `HomeView.swift` 缩进为 4 空格、业务改动完整，其余文件只有格式化相关改动。
3. Xcode 中打开任意 Swift 文件执行一次内置格式化，确认缩进保持 4、菜单只剩 `Format File with 'swift-format'`。
4. `make verify`（SwiftLint 等既有门禁）通过。
5. 复查 `find ~ -maxdepth 3` / Group Containers 下已无其它 Swift 格式化配置文件。

## 未纳入

- 不修改 `scripts/verify.sh` 或 CI 增加 swift-format 检查（本次只统一配置来源）。
- 不处理 Go 的 `.golangci.yml` 和其它语言格式配置。
