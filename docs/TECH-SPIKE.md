# M0 技术验证记录

日期：2026-11-05 · 状态：核心项已验证，含一项超出原设计的可行结论

本文件记录 M0 五项技术问题的**实测**结果，不是推断。所有命令与输出都可以复现。

## 1. 开发环境

| 项目 | 实测值 |
| --- | --- |
| Xcode | 27.1（Build 27A9275） |
| macOS SDK | 27.0 |
| Swift | 6.4（swift-driver 1.168.6） |
| 系统 | macOS 27.0（Build 26A428） |
| 架构 | arm64（Apple Silicon） |
| XcodeGen | 2.46.0（仅用于生成工程文件，不是运行时依赖） |

工程配置：Swift 6 语言模式、`SWIFT_STRICT_CONCURRENCY=complete`、最低目标 macOS 26.0、启用 App Sandbox、无第三方运行时依赖。

## 2. 复现方式

```sh
# 构建（本地 ad-hoc 签名，确保沙盒 entitlement 生效）
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
  -destination 'platform=macOS' build

APP=~/Library/Developer/Xcode/DerivedData/TidyMac-*/Build/Products/Debug/TidyMac.app

# 基础技术验证
"$APP/Contents/MacOS/TidyMac" --tech-spike

# 废纸篓跨重启验证（两个独立进程）
"$APP/Contents/MacOS/TidyMac" --tech-spike
"$APP/Contents/MacOS/TidyMac" --tech-spike --phase2

# 废纸篓恢复端到端验证（两个独立进程）
"$APP/Contents/MacOS/TidyMac" --tech-spike --phase3
"$APP/Contents/MacOS/TidyMac" --tech-spike --phase4
```

单元测试（不沙盒化，不能代替上面的实测）：

```sh
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
```

## 3. 五项验证结果

### 3.1 沙盒授权与书签（通过，有边界）

实际输出：

```text
进程沙盒状态：是（home 指向容器 .../Library/Containers/com.example.TidyMac.dev/Data）
[1] 书签往返（容器内目录）
    书签创建：成功，992 字节
    isStale：false
    startAccessingSecurityScopedResource：true
    可读：true
    结果：通过
```

已验证：security-scoped bookmark 可以创建、base64 往返、解析后仍可访问；书签不含过期标记。

**边界**：这一项验证的是**应用容器内**目录。用户通过 `NSOpenPanel` 授予的外部目录（例如真实 Downloads）在重启后的可用性需要在界面上人工授权一次才能验证，本阶段没有自动化。相关代码路径与容器内一致（同样走 `bookmarkData(options: .withSecurityScope)` 与 `startAccessingSecurityScopedResource`），但**未实测**，不写成"已通过"。

### 3.2 沙盒内归档与不覆盖（通过）

```text
[2] 沙盒内归档移动（renameatx_np RENAME_EXCL）
    归档移动：成功
    重名冲突被拒绝：true
    原目标内容未变：true
    结果：通过
```

关键实现选择：使用 `renameatx_np(RENAME_EXCL)` 而不是 `FileManager.moveItem` + `fileExists` 预检查。

原因：`fileExists` 预检查与实际移动之间存在竞态窗口，且大小写不敏感卷上的近似同名冲突不完全由路径字符串比较决定。`RENAME_EXCL` 把"目标已存在则失败"交给内核原子保证。

### 3.3 废纸篓与跨重启访问（通过，超出预期）

原设计假设（见 ROADMAP 第 2 节第 3 条）：需要验证"保存了路径"是否等于"拥有权限"，若受限则只提供 Finder 指引。

实测结果：

```text
[3] 系统废纸篓（沙盒内）
    系统返回位置：/Users/dogecoin/.Trash/junk-....txt
    立即访问：true
    可为废纸篓位置创建书签：true

[5] 跨重启访问废纸篓位置（全新进程）
    直接按路径访问：true
    书签解析成功，isStale：false
    startAccessingSecurityScopedResource：true
    通过书签访问文件：true
    实际读取内容：true
    结果：通过
```

结论：在当前 macOS 27 + App Sandbox + `user-selected.read-write` 配置下，`FileManager.trashItem(at:resultingItemURL:)` 返回的 URL **可以**创建 security-scoped bookmark，且**重启后仍可读取文件内容**。

### 3.4 端到端废纸篓恢复（通过）

用生产代码路径（`OperationExecutor` + `RestoreService` + `FileBackedRepository`）在两个独立进程间验证：

第一阶段（`--phase3`）：真实执行器把文件移到废纸篓，记录位置 + 书签并落盘。

```text
移至废纸篓：succeeded
记录位置：/Users/dogecoin/.Trash/restore-test-....txt
记录书签：824 字节
```

第二阶段（`--phase4`，全新进程）：

```text
可恢复候选：1 项
可用性：available
恢复结果：succeeded
内容一致：true
结果：通过 —— 应用内废纸篓恢复成立
```

因此产品实现了 `OperationAction.restoreFromTrash`，历史记录中废纸篓条目可以尝试应用内恢复。

**这没有改变产品的谨慎表述**：恢复仍是"有条件的"。废纸篓被清空、书签失效、原位置出现同名文件时，恢复都会失败并给出具体原因，界面从不承诺"永久可撤销"。

### 3.5 沙盒边界（通过）

```text
[4] 沙盒边界（未授权目录）
    写入 /tmp：被拒绝（符合沙盒预期）
    读取真实下载目录（未授权）：被拒绝（符合预期）
```

未授权目录确实无法访问。这也意味着界面在预览、Finder 定位时必须持有有效的 security scope，否则这些只读操作也会失败。实现上通过 `AppModel.uiAccess` 持有会话级访问权解决。

## 4. Foundation Models 可用性

SDK 层面确认（读取 `FoundationModels.swiftinterface`）：

- `SystemLanguageModel`、`LanguageModelSession`、`Availability` 基础声明标注 `@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)`。
- `SystemLanguageModel.default`、`availability`、`isAvailable` 同样在 macOS 26.0 可用。
- `LanguageModelSession.respond(to:generating:)` 结构化生成在 macOS 26.0 可用。
- 需要 macOS 27 的接口（`LanguageModelExecutor`、`Usage`、`PrivateCloudComputeLanguageModel` 等）**不使用**，以免在最低部署目标 macOS 26.0 上不可用。

**未验证**：模型在本机的真实可用状态与实际分类质量。本阶段规则模式下不调用模型，因此这一项保持"未运行"。

## 5. 已知限制与未验证项

| 项目 | 状态 | 说明 |
| --- | --- | --- |
| 外部目录（真实 Downloads）书签跨重启 | 未实测 | 需要在界面上人工授权一次；代码路径与容器内一致 |
| 外部目录的废纸篓跨重启恢复 | 未实测 | 上面验证的废纸篓路径在 `/Users/<name>/.Trash`，与授权根无关，理论上一致，但未在真实 Downloads 场景下跑过 |
| Foundation Models 实际可用性 | 未验证 | 本阶段不调用模型 |
| macOS 26 真机兼容 | 未验证 | 只有 macOS 27 设备 |
| 签名与公证 | 未执行 | 当前 ad-hoc 签名，仅本地运行 |
| 1,000 文件扫描耗时 | 未记录 | M1 验收项，见 `IMPLEMENTATION-STATUS.md` |
| 能耗 | 未记录 | M6 验收项 |

## 6. 与原设计不一致之处

1. **新增 `restoreFromTrash` 动作**：原 ROADMAP 假设废纸篓恢复可能不可行、需要退化为 Finder 指引。实测可行，因此实现了完整的应用内恢复路径，同时保留失败时的明确解释。这属于"平台能力比预期好"，不涉及降低安全要求。
2. **`OperationRecord` 增加 `trashBookmark`**：保存废纸篓位置的 security-scoped bookmark，是跨重启恢复的必要条件。
3. **未采用 SwiftData**：ROADMAP 建议 SwiftData，实际使用单文件 JSON + 原子替换。原因见 `IMPLEMENTATION-STATUS.md` 的存储方案说明——核心约束是"每次逐项记账都必须确认已落盘"，单文件 `write → fsync → rename → fsync(dir)` 的语义可以直接验证，且数据量（单目录索引 + 操作历史）远小于需要数据库的规模。仓储接口保持不变，后续可替换。
