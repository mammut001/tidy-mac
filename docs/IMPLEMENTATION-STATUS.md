# 实施状态

最后更新：2026-12-23（本次变更见下方「2026-12-23 夜间迭代」「2026-12-23 个人文件夹只授权一次」和「2026-12-22 迭代（feat/iterate-1218 续）」；之前的记录保留作历史）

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
| 自动整理＋安全箱（M6 之后新增） | 完成；**默认关闭，需明确开启** | 按扩展名归位、敏感文件进「安全箱」、到点重检、预览与确认；2026-11-23 起补齐了此前缺失的文档与安全设计，见下 |

## 构建与测试

```sh
# 构建（本地 ad-hoc 签名，沙盒生效）
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
  -destination 'platform=macOS' build

# 测试（不沙盒化）
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
```

最近一次结果（2026-12-23，`feat/iterate-1218` 全量隔离回归）：

```text
** TEST SUCCEEDED **
✔ 1214 个测试全部通过（分三份依次运行：44 + 573 + 597）
```

一键检查：`bash scripts/verify.sh`（先核对工程文件与磁盘一致，再跑全量测试）。

测试宿主就是应用本体，现在由 `RuntimeEnvironment.isIsolated` 自动隔离（见下），跑测试不会碰真实状态与真实目录。要额外保险，可在命令前加 `TEST_RUNNER_TIDYMAC_STATE_DIR=<临时目录>`。

2026-11-05 的旧结果（107 个测试、M1 性能 0.087 秒）已过时：测试在那之后增加到 210 个；而 0.087 秒是把稳定性等待设为 0 测得的，不代表当时的真实扫描耗时（当时每个文件固定等待 350ms）。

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

## 2026-12-23 夜间迭代（feat/iterate-1218，未合并、未发布）

- **一步清理**：概览新增「清理建议项…」，把开发者空间、项目构建产物、临时文件和下载目录的建议项一次移到废纸篓。先列清单让用户确认，可以停止；动手前重新核对，已不是建议项的不动；记录写不进去时如实写「清理已中断」；切换页面不丢进度和结果。
- **不再误删**：不清 Android Studio 的 caches（本地历史在里面）；Go 构建缓存里有 fuzz 语料时只给命令；还有别的会话接着的 Codex 会话不能单独删（`.jsonl.zst` 压缩存档读不了，不在保护范围）；Python 虚拟环境的 src/ 里有 git 仓库时不建议、不能直接删；临时文件按「修改时间」和「来到这里的时间」中较晚的算新旧。
- **敏感文件**：减少误判（签到表、工程签证、第 2 周的 W2、第四季度的 T4、密码子等）；只是提到密码、又不确定是不是密码表的（如 `Netflix password.txt`）留在原地；`.zip`/`.rar` 旁边有分卷时不拆散。
- **工作树脚本**：处理复制过的仓库、相对路径登记（worktree.useRelativePaths）、自定义 SSH 命令、改动互相抵消的分支。
- **流程**：正在移动文件时不能退出；取消检查后 30 分钟内不自己重来（取消后才到点的文件照样整理）；「重新授权」遇到系统拒绝时说明去哪里打开；类别文件夹被删后也能恢复到原处；登录项和通知开关跟随系统状态。
- **占用**：查重和读会话逐行释放内存；量空间时不拉取云端文件；目录变化合并扫描；自动整理预览移到后台计算。
- **没有验证**：个人文件夹授权、登录时启动、一步清理在真实沙盒里的行为，需要人工点一遍。

## 2026-12-23 个人文件夹只授权一次

用户要求：不要每次都弹授权，能不能直接拿 `~` 的权限。沙盒应用第一次必须由用户在系统窗口里亲手选，之后不再重复。

- **选择整理目录改成应用自己的窗口**（`Features/Access/OrganizeFolderPicker.swift`）：没授权过 `~` 时先请用户授权一次，或「只选一个文件夹…」；授权后直接列出「下载」「桌面」「文稿」和 `~` 顶层其他文件夹。默认不选中；选中后显示完整路径和会不会直接移动文件的说明。列候选时只读顶层名字和属性，不进入候选文件夹。
- **仍是单独的授权记录**：在 `~` 的访问会话里给整理目录建它自己的书签，扫描、执行、恢复的代码不变。`~` 外面、符号链接、隐藏文件夹、包、`~/Library`、`~/Applications`、`~/Public` 不走这条路，用「其他文件夹…」。
- **授权过期先自动恢复**（`AppModel.recoverGrantFromHome`）：卷和 inode 都确认是同一个文件夹才恢复。路径没变时保留自动整理的同意，并先换算设备号，「始终忽略」「不自动整理」继续有效；改名或移动过的要重新询问自动整理。用户移除过的授权不会自动恢复；恢复进行中点移除，会等它结束再移除。
- **设置里可以授权和移除个人文件夹**；移除时连以前逐个位置的书签一起删。单独选过的整理目录不受影响。
- 临时文件夹（`/tmp`、系统临时文件夹）不在 `~` 里，仍各授权一次。

没有在真实沙盒里验证：授权 `~` 后为子文件夹建书签、重启后仍可用、改名后恢复，以及 macOS 会不会另外询问「下载」「桌面」「文稿」的访问。以上只用临时目录和假的访问层测过。

## 2026-12-22 迭代（feat/iterate-1218 续）

接着 12-18 那一轮，把当时「未合并」和「推迟」里的条目做完，再对合并后的代码做了几轮只读审查，查实的问题都修了。全量 **981 个测试、82 个套件通过**。

- **清理更安全**：
  - 删除前逐项现查，量完大小再查一次；只删掉一部分时照实记录。
  - 按进程的程序路径、参数和工作目录判断依赖文件夹是否在用，只读参数，不读环境变量；Homebrew 和系统自带的 Python 也认得。
  - 太大而没查完的文件夹可以手动选，但说明没有查完。
- **能清的更多**：
  - 开发工具：NuGet、Dart、Android Studio、CoreML、没人用的 Playwright 浏览器、更新程序残留、Android 快速启动快照。
  - 模拟器：系统资源、壁纸数据、已删除设备的日志。
  - AI 工具：Claude Cowork 镜像、cursor-agent 旧版本、Antigravity 构建数据、Codex 附件。
- **工作树清理脚本**：保住 `git status` 看不出来的内容；不用 `--force`；移除前重新核对；分支带旧值删除；子模块和指纹认出的工作树分别处理。
- **清理记录**：移到废纸篓的记录最多留 5000 条，直接删除的留 500 条，不再被一次大批量清理挤掉；移到废纸篓时攒批写，直接删除时每项立刻写。
- **整理目录的授权**：外接盘重新挂载、文件夹改名、同一路径换了文件夹都认得出；授权失效可以重新授权；没查过或没查成时不再说「没有需要处理」。
- **自动整理**：锁定的文件、不支持安全移动的磁盘会说清原因，不反复重试；保留文件名的原始写法；全部失败时记录立刻可见。
- **更新**：检查失败看得见；正在整理或清理时不安装；退出被取消后仍会再装。
- **发版脚本**：新增 `scripts/publish-release.sh`（默认只预演）、符号文件存档、公钥核对、安装包来源核对，断在半路可以接着发。

**仍未验证**：真实磁盘上的 Rust 精简和大批量缓存删除；重置模拟器壁纸数据和系统资源（只用测试数据跑过）；真实外接盘重新挂载；摘要通知的实际点击；本机模型推理；macOS 26 真机。

**待定**：重复的模拟器即使里面有用户数据也会列为建议项（不会自动勾选），要不要改由使用者决定。

**没做**：Orca 自己那份 Codex 会话（约 3.8 GB）还没有列进「AI 会话」；它和 `~/.codex` 里的会话编号大量重复，要先给编号加来源区分。硬链接的 `node_modules` 大小会偏大。

## 2026-12-18 迭代（feat/iterate-1218）

本轮在分支 `feat/iterate-1218` 上合并了下列修复；最后一次完整测试记录为 749 个（本节写作时未重跑）。分支尚未并入 main，也未发版。

**已合并（按主题，括号内为发现项 id）**

- 取消与并发：清理取消不再只是界面效果（`cleanup-cancellation-is-cosmetic`）；磁盘遍历统一限制最多 3 路并行（`unbounded-concurrentperform-disk-walks`）；临时文件与下载目录扫描支持取消（`temp-and-downloads-scans-still-uncancell`）；AI 会话扫描响应外层任务取消（`agent-session-scan-ignores-task-cancella`）；归档目录读取移出主线程（`main-actor-archive-walks-after-every-sca`）；同一批目录不再重复遍历两三次（`same-trees-walked-two-to-three-times-per`）；后台扫描和删除保持 utility 优先级（`detached-value-defeats-utility-priority`、`permanent-delete-runs-at-user-initiated-`）。
- 不再误报「没有需要处理」：下载目录清理页（`downloads-cleanup-false-clean-and-silent`）、菜单栏面板（`menubar-false-clean-when-grant-invalid-o`）、整理窗口（`review-window-false-clean-empty-state`）在授权失效或扫描失败时不再显示干净；临时文件与构建产物结果写出没动的项目数（`temp-and-artifact-results-hide-skipped-c`）；开发者空间结果行不再误显示绿勾、跳过原因不再张冠李戴（`dev-cleanup-result-green-check-wrong-rea`）；开发者空间文案如实说明可以直接删除、不能恢复（`dev-page-says-trash-only-but-offers-perm`）；概览不再重复计算工作树里的构建产物（`overview-worktrees-double-counts-artifac`）。
- 不删正在用或可能有价值的东西：含普通 git 仓库的临时文件行不预选、只能移到废纸篓（`temp-cleanup-deletes-git-clones-with-unp`）；工作树正在使用或一天内改动过不移除（`worktree-cleanup-removes-in-use-worktree`）；原件和副本同时入选时只移动原件（`downloads-cleanup-duplicate-keeper-also-`）；项目构建产物按项目活跃度与依赖清单判断建议项（`project-artifacts-active-project-venv-pr`）；DerivedData 用深层修改时间和构建进程判断是否在用（`derived-data-in-use-signal-shallow-mtime`）。
- 工作树整理脚本：不再删除 main 等主分支（`worktree-script-deletes-main-branch`）；删除前记录分支末端、便于找回（`worktree-removal-leaves-no-restore-bread`）；「已推送」必须在从 origin 更新成功后确认（`worktree-pushed-check-trusts-stale-remot`）；识别并清理「空壳」登记，包括家目录之外的（`worktree-hollowed-registration-stuck`、`worktree-hollow-shells-outside-home-neve`）。
- 新增或调整的清理项：Codex 的 Chromium 缓存不再整个受保护（`codex-chromium-cache-hidden-by-protected`）；模拟器照片和视频单独成一块（`simulator-photo-library-17gb-in-system-b`）；Claude iOS 模拟器构建缓存（`claude-ios-sim-build-caches-3gb`）；编译器模块缓存（`clang-module-cache-in-user-cache-dir`）；Cursor 代理 CLI 聊天记录（`cursor-agent-chats-4gb-not-in-ai-session`）；Codex 会话提示改为前往应用内「AI 会话」页（`dev-codex-sessions-sends-user-to-kanjo`）。
- 其他：清理模拟器缓存时删除失败不再当成功（`simulator-clear-swallows-delete-failures`）；清理记录逐项即时写入，清理进行中拦下退出（`cleanup-logs-written-only-after-whole-ba`）。
- 测试：补全清理核对的分支覆盖（`cleanup-verify-untested-destructive-bran`）；分类并发与超时测试改为确定性闸门（`classification-tests-wallclock-windows-a`）；执行器记账失败测试改为确定性（`executor-logging-failure-test-vacuous`）。

**未合并（本轮没有拿到可信的完整测试结果）**

- `worktree-regenerable-pattern-too-broad`、`make-release-preflight-and-postchecks`、`sim-poster-store-unclassified`、`worktree-regenerable-pattern-swallows-re`：四项的完整测试都没有跑完（没有通过的计数，不等于测试失败）。原因是从 `~/Documents` 下的工作树运行时，`LocalizationHarnessTests` 的源码扫描测试卡在读取文件上（疑似文件夹访问授权弹窗无人应答），且共享构建锁被另一个卡住的测试进程长期占用。其中最后一项的局部测试（`WorktreeTests` 8 项）通过，完整运行里另有 3 项失败（归档混合类别、字幕自动跟进、取消后 3 秒内启动）且未核对是否与本改动无关。四项都需要从 `~/Documents` 之外的副本重跑完整测试后再决定是否合并。

**推迟（未处理，留待下一轮）**

`worktree-remove-deletes-ignored-files-si`、`worktree-ignored-secrets-deleted`、`publish-release-script`、`update-install-busy-check-incomplete`、`pkg-caches-nuget-pnpm-store-pub`、`claude-electron-cache-symlink-miss`、`temp-in-use-check-only-looks-two-levels-`、`worktree-row-identity-detached`、`scheduled-check-background-priority-leak`、`directoryscanner-stability-tests-weak-an`、`content-analysis-routing-tests-wallclock`、`restore-promise-overstated`、`cleanup-rows-unlabeled-controls`、`archive-button-disabled-without-reason`、`update-silent-noop-outside-applications`、`ci-xcode-26-vs-release-xcode-27-gap`、`android-avd-snapshot-ram`、`updater-leftovers-bundlemigration-google`、`cursor-agent-old-versions`、`worktree-prune-removes-unselected-regist`、`codex-session-extras-visualizations`、`squash-merge-offline-patchid-fallback`、`codex-worktree-leftover-shell-folders`、`cleanup-log-wiped-on-unreadable-file`、`help-window-stale-trial-notice-and-missi`、`mixed-category-batch-accounting-untested`、`pause-event-test-is-vacuous`、`mid-run-interrupt-tests-depend-on-fixed-`、`agent-session-parse-cache-lost-on-cancel`、`overview-downloads-row-says-clean-when-u`、`cleanup-result-and-undo-log-vanish-when-`、`move-toast-ignores-reduce-motion-and-is-`、`staged-update-installs-after-auto-instal`、`release-dsym-not-archived`、`e5rt-bundle-cache-3-9gb-missing`、`worktree-cleanup-ignores-live-agent-in-w`、`remove-grant-no-confirmation-and-hides-h`、`trae-cn-updater-zips-960mb`、`permanent-delete-partial-failure-unaccou`、`ko-ja-collapse-cleanup-and-sort-into-one`、`ci-never-builds-shipping-config-or-check`、`update-config-invariants-untested`、`antigravity-scratch-deriveddata-invisibl`、`permanent-delete-partial-failure-misrepo`、`overview-worktree-numbers-ignore-recent-`、`build-local-trial-keeps-live-update-key`、`appcast-generation-hardcoded-minos-and-n`、`release-signing-key-vs-embedded-public-k`、`simulator-mobileasset-14gb-uncategorised`、`claude-desktop-own-data-4gb-invisible`、`antigravity-brain-per-session-left-after`、`menubar-open-hashes-downloads-userinitia`、`temp-trash-relists-whole-root-per-item`、`corsimulator-logs-orphan-folders`、`simulator-cache-clear-reports-success-wh`、`codex-thread-history-db-copy-unlisted`、`waituntilidle-silent-timeout-and-fixed-s`、`language-relaunch-button-ignores-busy-wo`、`manual-archive-trash-confirm-unbounded-a`、`ci-and-release-build-hygiene-no-timeout-`、`temp-git-search-depth-gap-allows-permane`、`apple-events-prompt-understates-terminal`、`help-window-has-no-cleanup-section`、`update-failures-invisible-and-staged-sta`、`claude-cowork-vm-bundle-6-8gb`、`disk-walk-bound-is-per-scanner-not-machi`、`android-studio-ide-caches-not-cataloged`、`worktree-relative-gitdir-registrations-d`、`remaining-wallclock-and-unbounded-test-w`、`cleanup-logs-capped-at-five-visible-no-f`、`repeated-row-buttons-no-item-context-voi`、`terminal-run-rescan-is-one-shot-not-on-c`、`sparkle-verify-before-extraction-and-sta`、`playwright-orphan-browser-revisions`、`review-toolbar-and-select-commands-act-o`、`downloads-cleanup-badge-overstates-freea`、`build-local-overwrites-shipped-install`、`state-file-from-newer-version-silently-d`、`worktree-prune-missing-detached-head-los`、`dev-cache-delete-skips-recheck-of-age-an`、`worktrees-outside-home-listed-as-0-bytes`、`repository-discovery-walk-uncancellable-`、`disk-walk-bound-not-proven-for-three-sca`、`first-run-copy-still-says-test-folder`、`fixed-width-label-columns-wrap-in-fr-hi`、`gitignore-misses-claude-worktrees`、`orca-codex-runtime-home-sessions-3-8gb`。

## 2026-12-18 Codex 的 Chromium 缓存不再整个受保护

- 实测 `~/Library/Caches/Codex` 里只有 Chromium 配置文件夹 `Default` 和 `codex-browser-app`（Cache、Code Cache 等，没有可执行文件），真正的数据在 `Application Support/Codex`。原来整个文件夹受保护，约 2.2 GB 可再生缓存列不出来。
- 目录表改为两项 `codex.electronCache.default`／`codex.electronCache.browserApp`（沿用 `electronCaches` 布局，只认缓存子目录和 `Partitions/*` 下的缓存；Local Storage、IndexedDB 等存储类不列），Codex 运行时不能选，满一小时才算建议项。`Caches/Codex` 里其他东西、`Application Support/Codex` 都不在目录表里，不会被列出。移除了原先的受保护项 `codex.browser` 及其两条文案。

## 2026-12-15 批量归档支持混合类别、积压文件也要等到达延迟、并发改动验收

- **一批归档可以混合类别**。原来一批只能落在一个类别上，混合时提示「请用底部「归档类别」统一选择，或分批归档」；现在每项自己带类别（`OperationItem.categoryID`，旧状态文件没有该字段时回落到计划上的类别），确认弹窗照旧逐条列出每个文件的目标路径。执行器、记账、启动核对与「文件去向」提示都按条目自己的类别算。自动整理仍按类别分批，行为不变。
- **首次授权时积压文件里「还在被拷贝」的那一份不再被搬走**。原来扫描器只对「最近刚改动过」或「与上次扫描相比变了」的文件做两次观察：授权时已存在的文件没有上次记录、修改时间又很旧，第一次扫描看不出它还在变大。扫描器现在对**新发现的文件**（索引里还没有）也做一次稳定性观察，并把逐个等待改成**统一等一次再复核**（N 个文件不再等 N 次）。积压文件照旧在开启自动整理后立刻归位，只是仍在写入的那一份留到下次扫描。
- **整理的同时文件被改动的并发场景已验收**。新增测试：第一项完成的那一刻改动第二项，第二项执行前复核发现版本变化 → 跳过、记账、内容不动，其余照常完成。
- 侧栏与菜单栏面板的版式修复见提交 `85cc2d7`（已随 0.3.1 发布）。

## 2026-12-09 清理默认零选中、永久删除留记录、文档与工程一致性

- **清理各页默认不再预勾选**（下载目录、开发者空间、模拟器、项目构建产物、临时文件）。规则只算"建议项"，底部新增「全选建议项」一键按规则勾上；模拟器的测试副本也不再默认包含。产品规则本来就写着"默认零选中"，之前清理页违反了它。
- **永久删除留记录**：项目构建产物和临时文件现在与开发者空间一样写清理记录（各自一份，最多 500 条），记录里标出哪些是直接删除、不可恢复；三个页面底部都显示最近 5 条。
- **项目构建产物新增「移到废纸篓」**：原来只有直接删除。现在确认弹窗先给「移到废纸篓」，再给「直接删除」；开发者空间和临时文件的弹窗也把废纸篓排到前面。
- **工程文件一致性检查**：`scripts/check-project.py` 在 `build-local.sh` 与 `scripts/verify.sh` 里先跑。上一个提交漏了 9 个源文件没进工程文件（干净克隆编译不过），已补上。
- **文档修正**：README 原写"应用不会删除文件"，与三条永久删除路径不符，已改。TRY-IT 补了「清理」一节（八个页面各自动什么、能不能反悔、默认不勾选、清理记录在哪），并修正自动更新的描述（每 6 小时检查、空闲时自动安装）。
- **新增 `scripts/verify.sh`**（工程检查 + 全量测试）与 `.github/workflows/verify.yml`。仓库目前没有远程，推上去之后工作流才会运行。
- 全量测试 452 个通过。

## 2026-12-02 开发者空间：一键在终端里运行官方命令

- 模拟器设备、测试设备副本旁边新增「在终端中运行…」：先在 Tidy Mac 里确认（说明会删什么、不会删什么、删后不能从废纸篓恢复），再通过 Apple Events 让「终端」运行 `xcrun simctl …`；回到 Tidy Mac 时自动重新检查。
- 只运行目录表里写死的命令（`TerminalLauncher.allowedCommands`），任何别的字符串、哪怕在官方命令后面拼接也拒绝；拿不到终端控制权时退回「复制命令 + 打开终端」。
- 权限只对「终端」：`com.apple.security.temporary-exception.apple-events = [com.apple.Terminal]`；系统授权弹窗的说明文字有六种语言（`*.lproj/InfoPlist.strings`）。测试锁定这些，仍在沙盒、仍无网络权限。
- Codex 会话改为「打开 Kanjo」按钮（`com.lanshuagent.kanjo`），由 Kanjo 先记用量再清理。
- 全量 **406 个测试通过**；签名后的发布包预演确认 entitlements 正确。

## 2026-12-02 清理（第三阶段：其他 App 的缓存）

- 新增目录表项：App 自动更新已下载的安装包（Electron「*-updater」、Squirrel「*.ShipIt」，一天以上才默认勾选；ShipIt 文件夹名就是 App 的 bundle ID，对应 App 运行时不能选）、Chrome／Firefox 的磁盘缓存子目录（不碰配置文件，浏览器运行时不能选）、SwiftPM 缓存。
- 新增受保护项：`~/Library/Caches/Codex`（当时的判断；2026-12-18 实测只有 Chromium 缓存，已改为只列缓存子目录）。
- 目录表重叠测试改为按布局判断「这条规则会不会选中受保护的位置」，并有自检测试证明它能发现问题。
- 这台 Mac 上可腾出：App 更新下载约 3.7 GB，加上浏览器缓存。全量 **400 个测试通过**。

## 2026-12-02 迭代：开发者空间提速与运行中 App 保护；版本 0.3.0（未发布）

- 扫描提速：可清理项并行计算大小并先显示，实测这台 Mac 从约 60 秒到 4.4 秒；模拟器（173 GB、61 万个文件）等只给建议的目录在后台补算（约 35 秒），界面先显示「计算中…」；重新扫描会作废上一轮的补算结果。
- 运行中 App 保护补全：Antigravity（`com.google.antigravity`）、Codex 桌面版（`com.openai.codex`）运行时不清理它们的缓存；目录表新增规则「有桌面 App 的工具必须声明 App」，测试强制。
- 菜单栏面板的清理提示：打开面板时（距上次检查超过 30 分钟、未暂停、不忙时）在后台检查下载目录，有理由充分的可清理文件就显示一行「可清理 N 个文件 · 大小」，点开清理窗口。测试覆盖节流、暂停和面板 520 pt 高度上限。
- main 版本号改为 **0.3.0（4）**，包含多语言、Word／Pages 分析、清理两阶段、自动更新；**尚未发布**。全量 **398 个测试通过**。

## 2026-12-02 清理（第二阶段：开发者空间）

分支 `feat/dev-cleanup`。清理窗口顶部切换「下载目录 / 开发者空间」。

- **目录表**（`Domain/DevCleanup.swift`）是唯一来源：可清理（DerivedData 每个项目、旧的设备支持文件、Xcode 缓存、npm／Yarn／pnpm／pip／Homebrew／CocoaPods／Go 缓存、uv、Claude 桌面版缓存、Codex 日志、Antigravity 缓存）；只给建议（模拟器设备、测试设备副本附官方 `xcrun simctl` 命令，Codex 会话交给 Kanjo）；受保护（Hugging Face 模型、Playwright 浏览器、Xcode 归档）。测试保证可清理与受保护的位置互不包含。
- **借用 Kanjo 的 AI 清理规则**（`token-usage/cli/kanjo/disk.py`，MIT，同一作者）：缓存随时可删、会话要先由 Kanjo 记下用量、记忆永远不删、只移到废纸篓、对应工具在用时不动。实现用 Swift 重写以适配沙盒；会话与 worktree 需要 Kanjo 的用量账本与 git，留给 Kanjo。
- **沙盒**：每个位置（~/Library、~/.npm、~/.cache、~/.codex、~/.gemini）单独授权，选择框只接受那个位置本身；用真实主目录（沙盒里 `homeDirectoryForCurrentUser` 指向容器）。
- **执行**：移动前按目录表重新推一遍位置（被换成符号链接、成了最新版本、对应 App 刚打开的都跳过），只移到废纸篓（可「放回原处」），记录写在应用数据目录（最多 500 条）。
- 默认勾选：一周没动的 DerivedData、30 天没动的旧设备支持文件、一小时内没动的包管理器缓存；uv 只列出；正在运行的 App 的缓存不能选。
- 测试：`DevCacheScannerTests`（11）、`DevCleanupFlowTests`（5，假主目录与假废纸篓）、快照与最小尺寸。全量 **392 个测试通过**；中文、英文、法文快照通过。
- 在这台 Mac 上可腾出的大头：iOS DeviceSupport 37 GB、DerivedData 3.4 GB、Claude 缓存 1.3 GB；模拟器 161 GB 与测试设备 74 GB 需要运行界面里给出的命令。

## 2026-12-02 自动更新：后台下载、空闲时安装

- 默认开启「自动下载并安装更新」，每 6 小时检查一次（`SUAutomaticallyUpdate`、`SUScheduledCheckInterval = 21600`）。
- Sparkle 下载好后默认要等应用退出才装，菜单栏应用几乎不退出；现在由 `UpdateController` 接手：
  空闲（没有扫描、移动文件、清理检查，也没有打开的窗口，见 `UpdateInstallPolicy`）时立即安装并重新打开，否则每分钟再看。
- 重新打开后菜单栏面板顶部显示「已自动更新到 X」；设置 › 通用 › 更新可关掉自动安装，回到「只提醒」。
- 应用本体仍无网络权限，下载与安装走 Sparkle 的 XPC 服务；新增测试锁住 Info.plist 配置、安装时机与 entitlements。全量 **374 个测试通过**。
- 已合并进 main，**未发布**。从 0.2.x 升级到这个版本仍需在提示里点一次「更新」（旧版是只提醒模式），之后就是自动的。

## 2026-12-02 清理（第一阶段：下载目录）

分支 `feat/cleanup`（基于 `feat/i18n`）。菜单栏「清理…」、菜单「整理 › 清理…」（⌘4）打开清理窗口。思路参考 Mole（tw93/Mole，GPL-3.0）的 `mo installer` 与安全规则，代码全部自写。

- **候选**（只看授权目录顶层的普通文件）：内容逐字节相同的副本、安装包（dmg／pkg／mpkg／iso／xip，及装着 App 的 zip）、已解压的压缩包、中断的下载残余、空文件、又大又久的文件；文件名或内容像证件／私钥／财务材料的单独一组。
- **规矩**（`Domain/Cleanup.swift` 开头，每条有测试）：只移到废纸篓（经执行器复核身份与版本、记入记录、可恢复）；重复只看内容（大小 → SHA-256，确认后再比一次，「保留的那份」不在或变了就不删）；用户保留／稍后提醒／忽略过的不列；10 分钟内改动过的不列；还在下载的中间文件和 aria2 正在写的数据文件任何规则都不碰；敏感文件永不默认勾选、只在本机判断；「又大又久」只列不勾。
- **安装包认 App** 按词严格匹配：App 名之后只能结束或接版本号／平台词。快照里用真实 /Applications 发现旧的前缀匹配会把「Xcode-Helper-2.1.dmg」当成 Xcode 的安装包并默认勾选，已改正并加测试。
- **zip 读取**改为只读文件尾部目录、不整份复制（清理会检查几 GB 的压缩包）；zip64 视为无法检查。
- **多语言修正**：带数字的句子在英文有单复数变体时，中文条目也必须是变体，否则中文界面会回落成英文（74 条受影响）。`l10n_tool.py` 自动修正，harness 新增目录规则与运行时检查。
- 测试：`CleanupScannerTests`（规则逐条）、`CleanupFlowTests`（扫描 → 核对 → 执行器 → 记录；扫描后被改、保留的那份消失都不删；用假废纸篓，不碰真实废纸篓）、快照与最小尺寸布局。全量 **370 个测试通过**；六种语言快照通过。

## 2026-12-02 本地 AI 分析支持 Word 与 Pages

- 内容分析新增 Word（.doc／.docx）、RTF、OpenDocument（.odt）与 Pages 文稿；之前只有 txt、md、文字型 PDF。
- Word／RTF／ODT 用 macOS 自带的文档读取器；Pages（单文件格式）自己解：zip → `Index/Document.iwa`（snappy 分块）→ protobuf 里的正文存储（TSWP.StorageArchive 2001）。只读文字，不渲染、不执行；文件大小与解压后大小都有上限（防压缩炸弹）。
- 提取器版本升到 2，旧的分析缓存失效、按新规则重算。
- 测试 `RichDocumentTextTests`：Pages 样本由测试按格式自行拼出（stored 与 deflate 两种 zip、snappy 回溯复制、损坏与超大拒绝）；装了 Pages 时再用其自带模板验证真实文件；Word／RTF／ODT／Pages 经真实提取器端到端。全量 **347 个测试通过**。
- 这台 Mac 上 Apple 本机模型状态为 `modelNotReady`（模型未下载完）：就绪前打开「本地内容分析」只会显示模型未就绪。

## 2026-12-02 多语言

分支 `feat/i18n`。界面支持简体中文、English、Français、日本語、한국어、हिन्दी；规矩见 `docs/LOCALIZATION.md`，由测试强制。

- **字符串目录** `TidyMac/Resources/Localizable.xcstrings`：604 条，五种译文齐全（单复数、占位符、术语都过检）。约 370 处界面文字改为 `String(localized:)`，拼接的句子改写成整句。
- **本地化 harness**（`TidyMacTests/Localization/`）：源码扫描（给人看的中文必须进目录、数据要标 `l10n:data`）、译文完整性、占位符一致、en/fr/hi 单复数、残留汉字、术语表、无 stale 条目、六种语言都编进应用包、系统按偏好选中正确语言（不支持的语言回落英文）、测试宿主确实以中文运行。
- **布局 harness**：`scripts/l10n-snapshots.sh` 六种语言各跑一遍快照与尺寸测试；测量改为「按窗口最小尺寸求大小」，并有自检测试保证它能发现撑破。法语因此暴露的两处撑宽（记录窗口筛选条、整理窗口按钮行）改为 `ViewThatFits` 自适应。
- **分类文件夹名**按授权时的界面语言固定（`FolderNaming`），旧授权保持中文，已有文件夹沿用其语言；不会因换语言分裂成两套目录。
- **界面语言设置**：设置 › 通用 › 界面语言，可跟随系统或单独指定，带「立即重新启动」；从旧版升级的用户首次启动自动固定为中文。
- 工具：`scripts/l10n-sync.sh`（编译 + xcstringstool 同步 + 报告）、`scripts/l10n_tool.py`（lint / export / check / apply）。`CLAUDE.md`、`AGENTS.md` 写明规矩。

验证：全量 **341 个测试、37 个套件通过**（中文）；六种语言快照与布局测试全部通过，预览在 `build/L10n-Previews/<lang>/`。

## 2026-12-02 分层与动效

分支 `feat/layers-and-motion`（基于已合并更新与去向功能的 main）。行为不变，只调整代码分层并加入统一动效。

**分层**（AppModel 2,567 → 约 2,180 行，只做编排与状态）：

- `Services/Operations/PlanBuilder.swift`：选择 → 归档／废纸篓／文件夹计划的校验与组装（纯函数）。`AppModel.PlanError` 保留为 `PlanBuilder.Failure` 的别名，界面与测试不用改。
- `Services/Classification/FiledFileIndex.swift`：分类目录枚举、敏感文件探针、「用户自己放的」判断、媒体主干名（只读）。
- `App/State/`：`AutoSortPreview`（含由决策汇总的纯初始化）、`SettingsStore`、`ClassifierStatus`。
- `App/DevTools/`：只在 `DEV_TOOLS` 下编译的探针与验收驱动，和产品代码分开。

**动效**（`TidyUI.swift` 的 `TidyMotion`；打开「减少动态效果」时一律退化为短淡入淡出，测试与离屏渲染直接给最终状态）：

- 菜单栏：未授权／扫描中／概览切换时滑入；可检查数量、扫描进度数字滚动；整理完托盘图标轻跳，扫描或整理中呼吸；「下一个」换文件时横向推入；最近整理新行从上方推入；更新提醒滑入。
- 文件去向：四段按时间顺序依次展开；目录树连接线按分支顺序逐条画出；展开／增删文件夹与文件、接下来列表增减都有过渡；「再演示一次」图标轻跳。
- 整理窗口：处理掉的行滑走、其余补位；执行结果页先播一遍「飞去哪」动画，再依次列出明细，标题图标按成功／部分／失败变化。
- 设置：切换分区内容淡入；侧栏计数数字滚动。提示横幅（整理、记录、设置三处）滑入滑出。

验证：全量 **321 个测试、34 个套件通过**；新增 `LayeredServicesTests`（7）与结果页快照。快照在 `build/Motion-Previews/`（临时目录样本，不是真实文件）。

## 2026-12-02 原生 UI 统一与布局优化

本次仅优化 SwiftUI 表现层与窗口尺寸，保留原有业务与安全门禁。改动保留在现有 `feat/updates-and-whereabouts` 分支的工作区，未提交、未推送、未发布。

- 新增 `TidyMac/Features/TidyUI.swift`：自适应蓝绿色强调色、系统底色、统一图标块与卡片、标题、标签、侧栏选中态和悬停反馈；支持浅色、深色与减少动态效果设置。
- 菜单栏：品牌头部、突出主要入口、自动整理独立卡片、近期去向行；头部和底部固定，中间内容滚动。真实 SwiftUI 布局测量在未授权、首次选择、立即整理、已有记录等状态均为 **360 × 468 pt**，低于 520 pt 上限。
- 整理窗口：分类侧栏、项目数量和大小概览、系统文件图标、更清晰的文件行和右侧详情卡片；废纸篓入口仍只生成计划并请求确认。最小窗口为 960 × 600 pt，默认为 1,000 × 680 pt。
- 设置：通用、偏好规则、数据与隐私改为侧栏导航；最小内容尺寸 760 × 600 pt，默认 800 × 660 pt，允许缩放；配置说明和确认逻辑完整保留。
- 记录与去向：统一标题和卡片、改善行距与恢复按钮；长目录名标签中间截断、悬停查看全文。
- 新增 `UIAppearanceTests`：浅色/深色、最小尺寸、长文件名和可选隔离样本渲染。相关 UI 与菜单栏尺寸复测 **9 个测试通过**；最终全量 **313 个测试、33 个套件通过**。

验证记录：`build/UI-FINAL-TEST.log`、`build/UI-FOCUSED-TEST.log`、`build/UI-BUILD.log`、`build/UI-PREVIEW-BUILD.json`。`build/UI-Previews/` 的 PNG 均来自内存模型和临时「示例下载」目录，不是用户真实文件；样本目录在测试后删除。图像通过离屏 NSHostingView 渲染，没有操作真实应用窗口；真实菜单栏弹出、VoiceOver 和 macOS 26 真机兼容仍需试用确认。

### 独立试用包

打开 `build/Tidy Mac UI Preview.app`，或解压 `build/Tidy-Mac-UI-Preview.zip`。这是独立应用标识 `com.example.TidyMac.uipreview` 的本机预览包，首次需要另行选择整理目录；建议先选择测试目录。现有 `build/Tidy Mac.app` 未覆盖。预览应用未由开发过程启动，未注册登录项或请求通知。

本包为 ad-hoc 签名、未公证，沙盒已验证；应用本体无网络 entitlement。禁用开发探针及应用内更新，避免把本地 UI 预览当作正式发布版本。不要运行 `build/TestDerivedData` 中的未签名测试宿主。

## 2026-11-25 体验与可用性优化

- **合入剩余 `fix/r4-*` 修复分支：**将 `fix/r4-scan`、`fix/r4-intent`、`fix/r4-autosort`、`fix/r4-analysis` 合并入 `fix/round3`（并修复 `UserIntentTests` 中 2 处缺少 `categoryOverrides` 的测试夹具）。
- **扩展名覆盖补齐：**在 `FileKindClassifier` 与 `RuleBasedSuggester` 中补齐 `.aar`、`.yaa`、`.xip`、`.cpgz`、`.lz4`、`.txz`（压缩包）、`.iso`/`.apk`/`.appimage`（软件）、`.avif`/`.dng`/`.icns` 等（图片）、`.m4b`/`.caf` 等（音视频）以及常见代码/配置文档后缀；`.ts` 仍刻意保持为 `.unsorted`。
- **修复偏好规则与自动整理分类脱节：**设置页「偏好规则」与整理窗口分类选择器补充 `FileKind` 自动整理分类（文档／软件／图片／音视频／压缩包／安全箱），修复 `RuleBasedSuggester` 只认旧手动类别 ID 以及 `AppModel.regenerateRulesOnly` 修改偏好后未作废旧 `.rule` 建议的 bug；增删改偏好规则后同步刷新 `autoSortPreview`。
- **菜单栏状态可见性与「立即整理」：**新增 `MenuBarIconState`（未选目录／需重新授权／待核对／已暂停／整理中／自动中／仅手动）驱动菜单栏图标与面板头部徽标；新增 `AppModel.sortNowSkippingDelay()` 与菜单栏「立即整理 N 项」按钮（先扫一次做稳定性检查，再跳过等待时间归位，仍受所有安全边界约束；面板实测尺寸 360 × 315 pt / 360 × 391 pt）。
- **整理窗口支持手动整理顶层文件夹：**新增独立「文件夹」分类，支持查看子项预览、提示网页配套 `_files` 文件夹风险，以及手动勾选移入「文件夹/」或移到废纸篓；严格限制 `origin == .manual`，不自动搬动文件夹，支持 `OperationExecutor`、`RestoreService` 与 `ReconciliationService` 完整闭环，且 `OperationItem`/`OperationRecord` 兼容解码不含 `isDirectory` 的旧状态 JSON。

- **菜单栏与各窗口好用性打磨：**
  - 菜单栏：未选目录时禁用「暂停」与「自动整理」开关；首次选择卡片出现时不重复展示关闭的开关；等待时间新增「30 分钟」档位；「最近整理」每行可点击在 Finder 中直接定位；底部增加「退出」按钮；`MenuBarPanelLayoutTests` 覆盖未授权、首次选择卡片、含立即整理按钮与多条记录四种状态，高度全部 `<= 391 pt`（上限 `520 pt`）。
  - 整理窗口：工具栏新增排序菜单（默认分组／大小降序／发现时间降序／名称升序）；列表行内直接展示自动整理预计时间与状态；过滤系统 `dyn.*` 动态 UTI 为可读扩展名描述；预览区支持一键「记住：.ext 总是归入某类」（同条件规则原地更新去重）；「稍后提醒」支持选 1／7／30 天；操作栏显示选中文件总大小；首次扫描成功后自动清除瞬态「已授权」提示。
  - 整理记录：新增筛选条（全部／自动整理／手动操作／废纸篓／可恢复）、按类别／文件夹显示图标与标签；修复废纸篓条目「显示」只打开下载根目录的问题（改用废纸篓书签定位并明确提示已清空情况）。
  - 设置窗口：优化窗口尺寸与底部横幅位置，「目录」分组新增「在 Finder 中显示」，「偏好规则」支持回车直接添加；同步更新内置帮助与 `docs/TRY-IT.md`，并通过 `SnapshotTests` 人工检查全部界面截图。

## 2026-11-23 全量评估与修复

M6 之后新增的「自动整理」「安全箱」「菜单栏极简界面」三次提交没有同步到文档，安全设计也还停留在「先确认再执行」。一次全量代码评估发现了下列问题；**每一项都先在隔离环境（临时目录、临时状态文件，不碰真实文件）里复现，修复后重测。**

| 问题 | 修复前（实测） | 修复后（实测） |
| --- | --- | --- |
| 同名文件被整理走后再下载，新文件继承旧记录的「已归档」标记，整理窗口与自动整理都看不到它 | 必现；真实 Downloads 里已有 1 个卡住的文件 | 作为新记录出现；自动整理时目标同名加「 (2)」后缀，不覆盖 |
| 安全箱按子串匹配，`t4`、`w2`、`i20`、`coe`、`visa`、`.key` 等误伤普通文件 | 22/22 个普通文件名被移入安全箱 | 0/22；真正敏感的文件仍全部命中；`.key` 不自动移动 |
| 时间以毫秒存 JSON，往返后与磁盘 mtime 不相等 | 2.35% 不相等；模拟重启后 40 个文件中 2 个无法恢复，而界面显示 40/40 可恢复 | 0/100000；重启后 40/40 恢复成功；旧文件仍可读取并在下次写入时升级 |
| 扫描对每个文件固定等待 350ms | 12 个旧文件 4.25 秒；外推 1,000 个文件约 6 分钟 | 12 个旧文件约 0 秒；刚改动的文件仍做两次观察 |
| 每次扫描追加建议且从不清理 | 200 文件扫 25 次：1.9 MB、5000 条；单次落盘 44ms | 恒定 156 KB、200 条；单次落盘 2ms |
| 「已落定」只看 mtime，刚拷进来的旧文件立刻被移走 | 刚发现、mtime 30 天前 → 立即移动 | 也要等「到达」后的等待时间；授权时已存在的积压文件除外 |
| 设置里的等待时间从未生效（`AutoSorter` 读的是另一份默认值） | — | 来自设置，可选 10 分钟／1 小时／6 小时／24 小时，默认 1 小时 |
| 没有任何东西在「到点」时重新检查 | 文件过了点也静静躺着，直到下一次碰巧的扫描 | 每分钟检查＋系统后台调度；扫描期间到来的事件不再丢弃 |

同一轮里一并修掉的（读代码发现、已用测试固定行为）：

- **同意与默认值。**`autoSortEnabled` 默认值改为关闭；旧设置缺字段时不再被解码成「开启」。新增 `autoSortDecided`：授权目录后询问一次，选择之前不移动任何文件；开启前先预览「现在会移动什么」。目录选择器、整理窗口、使用说明里仍承诺「每次确认」的文案已更正。
- **自动整理的计划标记为 `origin: .autoSort`**（数据与历史界面都能区分「你点了确认」和「按长期设置自动执行」）。ROADMAP 的「`confirmed` 代表用户确认」约束对自动整理不成立，见 ROADMAP §9。
- 换目录后重启回到旧目录（取了第一个授权）；重新授权同一目录会孤立所有记录与忽略决策；「清除建议缓存」会删除「始终忽略」。
- 自动整理绕过存储故障检查、不占用执行状态（可与手动整理交错）；扫描期间发生文件移动时，过期的目录快照会覆盖较新的状态。
- 你把文件从分类文件夹拿回顶层、或在记录里恢复它，会被自动整理又搬走：现在记为「始终忽略」，可撤销。
- FSEvents 监视整棵目录树，深层子目录的写入也触发重扫：现在只响应顶层条目的变化。
- 状态文件无法读取时静默从空白开始：现在先备份并在启动后提示。三处 `Dictionary(uniqueKeysWithValues:)` 遇重复键会崩溃，已改为容错写法。
- 约 1,950 行开发探针编进了发布目标，其安全守卫是「路径名含 test」（`latest` 也会通过）：现在只在 `DEV_TOOLS`（Debug）里编译，守卫改为必须在临时目录内；试用包构建脚本默认不含，`--dev` 才包含。
- 删除死代码：`UserDecision.isExpired`（恒返回 false）、未使用的 `SettingsStore`。
- 「安全箱」的文案如实说明：它只是单独的文件夹，没有加密或额外访问限制。

**测试隔离。**测试宿主就是应用本体，原来启动时会读取真实状态文件、授权真实目录，并按默认设置自动整理真实的 Downloads；12 处测试授权还会把测试路径写进真实的授权审计日志。现在宿主自动隔离（内存仓储、内存设置、手动监视器、不写审计），并有测试断言隔离生效。

**测试辅助函数。**旧写法「先等 `isScanning` 变 true 再变 false」依赖扫描要花几百毫秒；扫描变快后会白等满 10 秒超时（也暴露出 `MenuBarPanelLayoutTests` 本来就在空等 10 秒）。改用模型的 `waitUntilIdle()`。全套耗时从约 63 秒降到约 23 秒。

### 第二轮优化（同日）

- **真实 FSEvents 端到端验证发现并修复了一个真 bug。**监视器送来的是 `/private/var/...` 的绝对路径，而 `URL.resolvingSymlinksInPath()` 会把 `/private/var` 缩短成 `/var`，前缀对不上，路径转换整个失效（M5 只在沙盒容器路径下测过）。`~/Downloads` 不受影响，但 `/var`、`/tmp`、`/etc` 下的目录会中招，且「只响应顶层变化」的过滤器依赖正确的相对路径。已改用 `realpath` 并容忍 `/private` 前缀；`--autosort-demo` 探针（真实 FSEvents）现在全部通过。
- **大目录与长期使用：**整理列表合成与自动整理的决策查找由 O(n²) 改为按文件分组（两万个文件 58ms）；恢复候选每个授权只解析一次书签（300 条记录由 300 次降为 1 次）；历史列表按 ID 建索引；已完全成功且超过 30 天的计划、以及已不在原位的文件的建议会被清理，状态文件不再随使用时间无限变大。25 轮反复出现同名文件的测试里，100 份内容一份不丢、不被覆盖。
- **界面：**把各界面渲染成图片逐张检查（`SnapshotTests`，设置 `TIDYMAC_SNAPSHOT_DIR` 才输出）。修了「超过 1 小时 后」多余空格、设置页把自动整理放第一、整理窗口里每个文件直接写明「将在几点自动整理」或「为什么不会」（原来的「仍在缓冲期内」是 7 天的旧概念，与现在的等待时间矛盾）、「0 秒钟后」改为「刚刚」。
- **独立代码审查（7 条，全部处理）：**恢复后的忽略决策要在重扫之前落盘；崩溃后对账必须核对身份并查找后缀候选，不能把目标位置上原来的另一个文件认成结果；移除授权清掉所有授权，重启不再回到旧目录；变大过的文件即使修改时间很旧也要再观察；私钥名的 `.key` 进安全箱；被丢弃的扫描不覆盖摘要；自己移动文件的事件抑制窗口缩短到 10 秒。
- 警告：生产构建 5 → 0 处代码警告（余下为工具链提示）。

仍存在的局限：首次授权时的「积压」文件不等到达延迟（2026-12-15 起扫描器对新发现的文件也做稳定性观察，正在被拷贝的那一份不会被搬走，见上方新条目）。

### 仍未验证（本次没有做的）

- **无人使用时的真实表现。**`NSBackgroundActivityScheduler` 与 App Nap 的实际行为、Mac 睡眠后唤醒补扫，都没有在真机上长时间观察；Mac 睡眠或应用未运行时任何进程内机制都无法整理，只能事后补上。
- 登录项注册、通知投递、macOS 26 真机、签名与公证（与之前相同）。
- 系统模型仍是 `modelNotReady`（2026-11-23 用独立小程序复查，结论不变），内容分析的真实推理与分类质量仍未验证。「智能」整理目前完全是规则（扩展名＋文件名关键词），与 AI 无关。
- 没有验证「正在被另一个程序写入的文件」之外的并发场景（例如整理的同时用 Finder 改同一个文件）。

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
4. **批量归档已支持混合类别**（2026-12-15 起）。确认弹窗逐条列出每个文件的目标路径；自动整理仍按类别分批。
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
