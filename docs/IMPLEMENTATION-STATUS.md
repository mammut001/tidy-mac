# 实施状态

最后更新：2026-11-05

## 总体进度

| 里程碑 | 状态 | 说明 |
| --- | --- | --- |
| M0 工程与技术验证 | 完成（含 2 项未实测，见下） | 见 `TECH-SPIKE.md` |
| M1 只读扫描与索引 | 完成 | 顶层枚举、跳过原因、`firstSeenAt` 稳定、取消、1,000 文件耗时已记录 |
| M2 建议、决策与预览 | 完成 | 规则建议、零选中、类别修改、保留/稍后/忽略、Quick Look 预览 |
| M3 文件操作、日志与恢复 | 完成 | 归档、废纸篓、跨重启恢复、崩溃核对、逐项记账 |
| M4 本地 AI 分类 | 接线完成，真实推理未验证 | 提取、校验、条件提交、取消与回退已实现并测试；本机模型 `modelNotReady`，见 `M4-EVALUATION.md` |
| M5 持续维护与偏好 | 完成（部分未实测） | FSEvents、到期检查、暂停、摘要节流、登录项已实现；见 `M5-EVALUATION.md` |
| M6 本机试用 | 已完成本轮基础验收 | 新用户流程、键盘命令、独立配置重启、固定试用包与说明；外部发布条件见 `M6-EVALUATION.md` |

## 构建与测试

```sh
# 构建（本地 ad-hoc 签名，沙盒生效）
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
  -destination 'platform=macOS' build

# 测试（不沙盒化）
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
```

最近一次结果（2026-11-05）：

```text
** BUILD SUCCEEDED **
✔ Test run with 107 tests in 11 suites passed after 28.617 seconds.
M1 性能：1,000 个文件元数据扫描耗时 0.087 秒
```

M4 真实模型探测（签名沙盒应用）：

```sh
APP=build/RunDerivedData/Build/Products/Debug/TidyMac.app
"$APP/Contents/MacOS/TidyMac" --model-probe
```

```text
[1] 可用性：modelNotReady
    系统模型尚未就绪
[2] 跳过推理：模型不可用。
```

原因已核查：Apple M5 Pro、Apple Intelligence 已开启、`generativeexperiencesd` 在运行，但模型资产目录 `com_apple_MobileAsset_UAF_FM_GenerativeModels` 为空。**模型资源未下载到本机**，不是应用、沙盒或签名问题。详见 `M4-EVALUATION.md`。

沙盒内完整流程验证（真实签名应用，容器内演示目录）：

```sh
APP=~/Library/Developer/Xcode/DerivedData/TidyMac-*/Build/Products/Debug/TidyMac.app
"$APP/Contents/MacOS/TidyMac" --dev-flow ~/Library/Containers/com.example.TidyMac.dev/Data/tmp/DemoFlow
```

```text
[1] 扫描：列出 5 个普通文件，跳过 0 项
[2] 建议：5 条，初始选中 0 条
    invoice_oct.pdf → 需要你判断｜PDF 文档，用途不明确
    assets.zip → 检查是否保留｜压缩包，可能已经解压过
    ExampleApp.dmg → 检查是否保留｜安装介质
    photo.png → 归档到「图片」｜图片文件
[3] 归档：succeeded，源已离开原位，归档位置存在
[4] 记录：1 条 photo.png → 已归档/图片/photo.png
[5] 恢复候选：1 项，恢复 succeeded，文件回到原位
```

同一驱动在**未授权**的真实目录上被沙盒拒绝（`扫描失败：denied`），确认沙盒边界有效。

沙盒技术验证（需真实签名应用）：

```text
[1] 书签往返：通过
[2] 归档与不覆盖：通过
[3] 废纸篓返回位置与书签：通过
[4] 沙盒边界：通过（未授权目录被拒绝）
[5] 跨重启访问废纸篓位置：通过
[6] 废纸篓恢复端到端：通过
```

## 演示路径

### 2026-11-05 实际窗口验证与修复

通过 computer use 实际复现并修复了测试驱动遗漏的 UI 接线：

- 窗口用 `Set<UUID>` 保存勾选状态，原来传给 `makePlan` 的条目却一直是 `isSelected == false`，导致归档与废纸篓计划报“没有选中项”。新增 ID 集合入口，两个按钮共用，并验证被保留或过期的选择不能执行。
- 授权完成后立即扫描；首次打开与再次打开应用会呈现整理窗口。
- 扫描器的同步 IO／稳定性等待移出 MainActor，保留取消与代次检查。
- 增加批量“归档类别”和步骤说明，操作栏拆成两行，确认时显示实际目标路径。
- 修复 `GrantAccess.end()` 后析构又释放一次权限的问题。
- 成功操作与文件索引在同一次日志持久化中更新，归档／清理后不继续显示旧条目；恢复保存实际新版本并重新生成建议。

新增 4 个回归测试，总计 55 个通过；已有流程测试增加了归档后列表更新、恢复后可再次归档的断言。

实际 UI 验证采用独立 bundle ID `com.example.TidyMac.cua`，通过系统目录选择器授权项目下的 `build/CUA-Review-Sample`。真实点击完成：扫描两份文件 → 只勾选“归档演示.txt” → 批量类别选“工作文档” → 显示具体去向 → 归档成功 → 历史记录 → 恢复成功。随后用文件读取确认原始内容一致、未勾选的“保持原位.txt”未改变、归档副本已移回。真实 Downloads 没有执行移动或清理。

为避免不签名的测试覆盖可运行应用的签名，后续使用分离的 DerivedData：

```sh
# 自动测试产物，不用于验证沙盒权限
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/TestDerivedData CODE_SIGNING_ALLOWED=NO test

# 用户运行的 ad-hoc 签名应用
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/RunDerivedData build
```

固定试用路径：`build/Tidy Mac.app`，使用 `bash scripts/build-local.sh` 生成；完整说明见 [本机试用指南](./TRY-IT.md)。

> 注：M4 已在此之后接入（见 `M4-EVALUATION.md`），但本机系统模型为 `modelNotReady`，分类质量未验证；PDF 与文本在没有模型时仍需手动指定类别。

### 手动演示步骤

1. 构建并运行 `TidyMac.app`，菜单栏出现托盘图标。
2. 菜单栏面板 →「选择下载目录」，选中一个**专用测试目录**（不要选真实 Downloads 做写入测试）。
3. 面板显示「有 N 个下载项可以检查」与分组计数。
4. 「查看整理建议」打开整理窗口：左侧分类、中间列表、右侧预览。
5. 勾选若干文件 →「归档所选 N 项」→ 确认对话框 → 执行。
6. 结果页逐项显示成功/跳过/失败。
7. 菜单栏「查看记录」→ 找到刚才的归档 →「显示」定位文件 →「恢复」移回原位。

## 验收矩阵覆盖情况

| 编号 | 测试名 | 状态 |
| --- | --- | --- |
| A01 | 未确认的计划不改变任何文件 | 通过 |
| A02 | 目标已有同名文件时不覆盖 | 通过 |
| A03 | 预览后文件变化 / 同名新文件不继承身份 | 通过 |
| A04 | 路径穿越 / 符号链接 / 归档目录被替换为链接 | 通过 |
| A05 | 下载中、云端占位、目录、包 | 通过（扫描层跳过并给出原因） |
| A06 | 书签失效 / 授权不可用 | 通过 |
| A07 | 部分失败 / 执行中停止 | 通过 |
| A08 | 记账失败停止后续 | 通过 |
| A09 | 执行后未记账、重启核对、不盲目重试 | 通过 |
| A10 | 恢复、重复恢复被阻止 | 通过 |
| A11 | 外部改动 / 原位置重名 / 文件消失 | 通过 |
| A12 | 模型不可用、无效类别、注入 | 通过（可控 fake 覆盖；真实模型不可用） |
| A13 | 取消与过期结果 | 通过（扫描与协调器代次均已覆盖） |
| A14 | 同名新身份、7 天边界、提醒到期 | 通过（时间语义用固定时钟测试） |
| A15 | 事件重复/丢失、自身归档事件 | 通过（FSEvents 真实投递，自有归档变化已识别） |

A01–A11 已全部覆盖，这是开始真实目录写入试用前的门槛。

## 存储方案说明

ROADMAP 建议 SwiftData，实际实现使用**单文件 JSON + 原子替换**（`FileBackedRepository`）。

理由：

- 核心不变量是"每次逐项记账都必须确认已落盘，失败则停止后续文件操作"。`write → fsync → rename → fsync(dir)` 的成功返回可以直接对应"已持久化"，便于用注入失败验证。
- 数据量是一个目录的索引加操作历史，不需要数据库的查询能力。
- 仓储以协议隔离（`Repository`），业务层只传值类型。替换为 SwiftData 时只需换实现。

如果后续数据量增长到单文件 JSON 的读写成为瓶颈（例如数万条历史记录），应在同一 `Repository` 接口下替换，并保持"写成功 = 已落盘"的语义。

## 已知问题

1. **模型分类已接入，但本机模型不可用**。真实可用性是 `modelNotReady`（模型资源未下载），因此分类质量、耗时与 30 份评估集均未验证。见 `M4-EVALUATION.md`。
2. **通知投递与登录项注册未实测**。接线已完成（授权失败会保持开关关闭并说明原因），但未在正式签名构建上验证实际生效。
3. **FSEvents 已在真实沙盒中验证投递**，且能识别应用自身的归档操作（不会形成建议循环）。
4. **批量归档限制为单一批次同一类别**。混合类别会提示先分开。这是有意的保守设计，避免一次确认里出现多个去向难以复核。
5. **恢复不承诺永久可撤销**。废纸篓清空、书签失效、原位置同名都会导致恢复失败，界面给出具体原因。

## 开发过程中发现并修正的问题

记录这些，是因为它们都是"测试通过但实际会出错"的典型：

1. **计划未先落盘导致执行全部失败**。执行器最初用 `updatePlan`，而计划尚未入库；已改为 `savePlan`，并把"持久化失败不改文件"作为前置断言。
2. **`makePlan` 未从条目推导归档类别**。界面传入 `categoryID` 时若选中项本身已带类别，计划会缺少类别而被执行器判为无效、整批跳过。已改为从每个条目的有效类别推导，并要求整批只落在一个类别上。
3. **「始终忽略」把建议标成 dismissed**。条目会从列表消失，用户无法撤销。已改为只存决策，由 `ReviewComposer` 负责抑制，条目保留在列表中并标注"已忽略"。
4. **扫描结束后 security scope 已释放**，导致预览与 Finder 定位在沙盒下失败。已由 `AppModel.uiAccess` 持有会话级访问权。
5. **`renameatx_np` 与 `File.TXT → file.txt`**：最初的测试假设"大小写不同即冲突"，实测这不是冲突（同一文件改名）。已改为构造两个真正不同的文件来验证不覆盖。

## 未验证项

- 真实 Downloads 目录的书签跨重启行为（需要人工授权，未自动化）。
- Foundation Models 在本机的实际可用性与分类质量。
- macOS 26 真机兼容（只有 macOS 27 设备）。
- 签名、公证与外部分发。
- 能耗与长期运行表现。

## 下一步

1. 按 [本机试用指南](./TRY-IT.md) 试用，记录建议是否有用、文件是否容易找回及暂停行为。
2. 系统模型就绪后完成真实推理与样本评估；当前 M4 仅接线与回退已验证。
3. 正式签名与外部分发条件具备时，再验证登录项、通知、全新系统账户及 macOS 26 真机。

本轮完成内容和实际窗口结果见 [M6 验收记录](./M6-EVALUATION.md)。本机试用通过不等于外部发布验收全部通过。
