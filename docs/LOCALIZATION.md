# 本地化规矩

Tidy Mac 支持六种界面语言：**简体中文（源语言）、English、Français、日本語、한국어、हिन्दी**。
界面语言跟随 macOS（系统设置 › 通用 › 语言与地区，也可以为 Tidy Mac 单独选择语言）。

这些规矩由测试强制执行（`TidyMacTests/Localization/LocalizationHarnessTests.swift`），跟普通测试一起跑；
不满足就测试失败，不靠写代码的人或模型「记得」。

## 规矩

1. **所有给人看的文字都进字符串目录** `TidyMac/Resources/Localizable.xcstrings`，键就是中文原文。
   - SwiftUI 接收字面量的地方（`Text("…")`、`Button("…")`、`Label("…", systemImage:)`、`.help("…")`…）自动进目录。
   - 其余要得到 `String` 的地方一律用 `String(localized: "…")`，插值写在里面：`String(localized: "已发现 \(count) 个文件")`。
     整数直接插（→ `%lld`），字符串直接插（→ `%@`）；日期、小数先格式化成字符串。
   - 短而有歧义的词加 `comment:`，告诉译者它出现在哪。
2. **不要拼句子。** 不同语言语序不同，「已」+ 动词 + 数量这种拼法翻不出来。每种情况写一整句。真正的列表用 `.formatted(.list(type: .and))`。
3. **数据不是界面文字，不翻译，但必须标出来：** 磁盘上的文件夹名（`FileKind.directoryName` 等）、文件名匹配关键词、模型提示词、持久化键、只进日志的文字。
   同一行写 `// l10n:data`，或者用单独一行 `// l10n:data-begin` … `// l10n:data-end` 包住一段。多行字符串和原始字符串里有中文时必须标。
4. **每一条都要有 en、fr、ja、ko、hi 的译文**，状态为 translated；占位符的种类和个数与中文一致；
   en、fr、hi 里只含一个 `%lld` 的句子要给出 `one`／`other` 单复数变体；en、fr、ko、hi 的译文里不能残留汉字。
5. **不留死条目：** 源码不再使用的条目（stale）要从目录删掉。
6. **日期、数字按用户的地区格式化**（`Locale.autoupdatingCurrent`），不要写死 `zh_Hans_CN`。

## 流程

```bash
# 改完界面文字后：编译、把新文字同步进目录、报告每种语言缺几条
scripts/l10n-sync.sh            # 加 --prune 删掉 stale 条目

# 不编译，快速列出还没进目录的中文字面量（规则与测试相同）
python3 scripts/l10n_tool.py lint

# 导出某语言缺的条目（带源码位置做上下文），翻译后写回
python3 scripts/l10n_tool.py export fr build/l10n/fr-todo.json
python3 scripts/l10n_tool.py apply fr build/l10n/fr.json   # key → "译文" 或 {"one": "…", "other": "…"}

# 每种语言渲染一遍界面快照、跑一遍布局尺寸测试（长语言撑破菜单栏面板会失败）
scripts/l10n-snapshots.sh       # 产物在 build/L10n-Previews/<lang>/
```

普通测试固定用简体中文跑：scheme 把 `-AppleLanguages (zh-Hans)` 作为启动参数传给测试宿主
（xcodebuild 跑 macOS 单元测试时不理会 scheme 的 language 和 `-testLanguage`），断言写中文原文即可。
`scripts/l10n-snapshots.sh` 为每种语言临时复制一份 scheme、改掉这个参数。

## 语言怎么选

- 应用开发语言（`CFBundleDevelopmentRegion`）是 **en**：系统语言不在六种之内时回落到英文。
- 因此中文也必须有自己的字符串表：目录里每条都带显式的 `zh-Hans` 条目（`scripts/l10n-sync.sh` 自动补），
  否则中文用户查表落空、回落到英文。harness 有测试守着。
- 带数字的句子：只要别的语言有单复数变体，中文条目也写成变体（只有 other），否则中文界面会回落成英文。工具自动处理，harness 有目录规则和运行时检查。
- 设置 › 通用 › 界面语言：跟随系统或单独指定，写入应用自己的 `AppleLanguages`，重新启动生效。
- 从只有中文的旧版升级的用户：第一次启动时自动固定为中文（只做一次，之后可以在设置里改）。

## 磁盘上的文件夹名

分类文件夹名是数据，不随界面语言变（见 `TidyMac/Domain/FolderNaming.swift`）：
授权目录时按当时的界面语言定下，记在授权里；目录里已有某种语言的分类文件夹就沿用那种；
旧版本的授权一律是中文。换界面语言不会改名、也不会另起一套文件夹。

## 已知限制

- 整理建议的理由（`Suggestion.rationale`）在生成时写入记录：换语言后，已有建议的理由仍是旧语言，重新扫描后更新。
- 文件名、路径是用户数据，原样显示。

## 翻译风格

- 简洁、像系统自带应用；按钮用动词。English 用 sentence case；Français 用 vous；日本語用です・ます体；한국어用 -요/-습니다 体；हिन्दी 用常见的口语化书面语，技术词可保留英文（PDF、Finder）。
- 文件夹名：界面上显示翻译后的类别名；括号注明磁盘上的真实目录名的地方保持原样。
- 「Tidy Mac」「Finder」「Sparkle」等专有名词不翻译。
- **区分「整理」与「清理」**：
  - 「整理」（按规则移动、不删除）→ ja：`整理`；ko：`정리`；en：`Sort`；fr：`Ranger`。
  - 「清理」（移到废纸篓或直接删除）→ ja：`クリーンアップ`／`削除`（不用 `整理`）；ko：`청소`／`비우기`／`지우기`（不用 `정리`）；en：`Clean Up`；fr：`Nettoyer`。
  - 说删除／清理的条目（键里含「清理」「清掉」「清干净」「不能清」「没清」，且不含「整理」）由 `LocalizationHarnessTests` 自动检查，
    不得混回 `整理`／`정리`。模拟器页的「清掉缓存和日志」用 `비우기`，「清掉已下载的系统资源」用 `삭제`。

## 词汇表

同一个界面概念只用一种说法；`TidyMacTests/Localization/glossary.json` 里的条目由 harness 逐条检查（中文原文含左边的词时，
译文必须含右边对应的词），下面的补充条目由专门的测试守着。

| 中文 | en | fr | ja | ko | hi |
| --- | --- | --- | --- | --- | --- |
| 整理（移动） | Sort | Ranger | 整理 | 정리 | व्यवस्थित करें |
| 清理（删除） | Clean Up | Nettoyer | クリーンアップ | 청소 | सफ़ाई |
| 整理窗口 | sorting window | fenêtre de tri | 整理ウインドウ | 정리 창 | व्यवस्थित करने वाली विंडो |
| 归档类别 | Archive category | Catégorie de classement | 振り分け先 | 보관 카테고리 | संग्रह श्रेणी |
| 概览 | Overview | Aperçu | 概要 | 개요 | सारांश |
| 关闭（按钮） | Close | Fermer | 閉じる | 닫기 | बंद करें |
| 已关闭（状态） | Off | Désactivé | オフ | 꺼짐 | बंद |
| 运行（设置分区） | Background activity | Fonctionnement | 動作 | 작동 | संचालन |

几条固定的写法：

- 「关闭」是关闭窗口／弹层的按钮，「已关闭」是功能没开的状态，两者不能撞词（日语、印地语最容易混）。
- 说「放回原处」的法语译文必须讲清放回哪里（`à leur place` / `en place`），不能只写 `les remettre`。
- 「直接删除」的不可撤销说明在五种语言里都要保留；永久删除按钮的英、法、印地语要写明「永久」。
- 说明「不能选」的行要真的写出「不能选」，不能只说「可能正在使用」。
- 菜单栏大标题的数字标签不点名下载目录（用户可以选别的目录整理）。
