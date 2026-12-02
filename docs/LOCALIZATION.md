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

普通测试固定用简体中文跑（scheme 里 `language: zh-Hans`），断言写中文原文即可。

## 翻译风格

- 简洁、像系统自带应用；按钮用动词。English 用 sentence case；Français 用 vous；日本語用です・ます体；한국어用 -요/-습니다 体；हिन्दी 用常见的口语化书面语，技术词可保留英文（PDF、Finder）。
- 文件夹名：界面上显示翻译后的类别名；括号注明磁盘上的真实目录名的地方保持原样。
- 「Tidy Mac」「Finder」「Sparkle」等专有名词不翻译。
