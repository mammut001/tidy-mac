# Tidy Mac

在 macOS 菜单栏整理下载文件，找出占空间的项目依赖、AI 对话和 Git 工作树。手动整理前可以预览去向，清理时由你勾选要移除的内容。

**[下载 Mac 版](https://github.com/mammut001/tidy-mac/releases/latest)** · macOS 26 或更高版本 · [完整功能图集](docs/GALLERY.md) · [试用说明](./docs/TRY-IT.md)

![清理概览、下载目录、开发者空间和模拟器导览](docs/images/cleanup-tour.gif)

## 清理 AI 开发留下的文件

| Claude Code 与 Codex 会话 | Git 工作树 |
| --- | --- |
| ![查找、移走和恢复会话](docs/images/ai-sessions.gif) | ![清理已合并工作树，保留未提交改动](docs/images/git-worktrees.gif) |
| 按来源和关键词查找会话，先读提问再决定。移到废纸篓后，可以从清理记录恢复。 | 查看分支、大小和锁定状态。默认由 Git 在终端核对合并状态和本地改动，再移除符合条件的工作树。 |

## 哪些空间可以腾出来？

打开「清理 → 项目构建产物」，查看建议清理、其他可选和暂时保留的容量。展开「清理规则」可以查看各类项目的判断依据。

![在五个示例项目中选中两项，确认后删除 234.9 MB 的构建产物](docs/images/project-cleanup.gif)

上面的演示在隔离的云端 Mac 上录制。Atlas 和 Beacon 的依赖与构建输出共占 234.9 MB。直接删除后，另外三个项目的构建目录和五个项目的 Git 数据均保留。

| 确认前核对选中项 | 扫描后目录被替换时自动跳过 |
| --- | --- |
| ![勾选两项建议清理的目录](docs/images/selected.png) | ![目录已被替换，提示重新检查](docs/images/skipped.png) |

## 整理下载目录

按规则或手动分类，查看归档记录并恢复文件。自动整理默认关闭，开启前可以预览。内容分析依赖系统模型，真实推理与分类质量仍待验证。

![预览图片、确认归档、查看去向并恢复](docs/images/organize-and-restore.gif)

## 开始试用

```sh
bash scripts/build-local.sh
```

打开生成的 `build/Tidy Mac.app`。先选专用测试目录，熟悉流程后再选择 Downloads。手动整理的每次文件移动都需要明确确认；「自动整理」需要你明确开启，开启前会预览会移动什么，之后按设定的等待时间自动归位。整理只移动文件，不删除。

删除类操作都在「清理」窗口里：那里的缓存、临时文件和项目构建产物可以选择「移到废纸篓」（清空之前可以放回原处）或「直接删除」（马上腾出空间，不能恢复）；动过什么、去了哪里都会记进清理记录。

- [试用说明](./docs/TRY-IT.md)
- [M6 验收记录](./docs/M6-EVALUATION.md)
- [实施状态与限制](./docs/IMPLEMENTATION-STATUS.md)
- [本地 AI 接入方案](./docs/M4-FOUNDATION-MODELS.md)

最低目标 macOS 26.0；本机验证环境为 macOS 27、Xcode 27.1。产物为 ad-hoc 签名、启用 App Sandbox 的本机试用包，尚未公证或验证公开分发。

## 开发检查

```sh
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug -destination 'platform=macOS' -derivedDataPath build/TestDerivedData CODE_SIGNING_ALLOWED=NO test
```

**测试宿主就是应用本体。** 测试进程里 `RuntimeEnvironment.isIsolated` 为真：应用一律用内存仓储、内存设置、手动监视器，不读不写真实状态文件、不读真实授权目录，因此跑测试不会碰你的真实 Downloads。需要时可用 `TIDYMAC_ISOLATED=1` 显式要求隔离，或用 `TIDYMAC_STATE_DIR=<目录>` 把状态指到临时目录。

**不要打开 `build/TestDerivedData` 里的应用。** 那是不签名、没有沙盒的测试产物；它用真实的状态路径，等于让一个没有沙盒保护的实例去整理你的真实目录。日常使用只用 `build/Tidy Mac.app`。

`bash scripts/build-local.sh --validation` 可生成独立配置的验证应用，不改变主应用授权和历史。开发探针（`--tech-spike`、`--dev-flow`、`--autosort-demo` 等）只在定义了 `DEV_TOOLS` 的 Debug 构建里存在，试用包默认不含；需要时用 `bash scripts/build-local.sh --dev`，且探针只允许在临时目录里运行。
