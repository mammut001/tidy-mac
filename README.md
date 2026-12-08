# Tidy Mac

原生 macOS 菜单栏下载整理助手。当前可本机试用：扫描、规则与人工分类、归档、废纸篓、记录恢复、目录监视及暂停／恢复，以及**可选的自动整理**（默认关闭，开启前先预览）。内容分析已接线，但系统模型尚未就绪，真实推理与分类质量仍未验证。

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
