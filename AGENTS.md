# Tidy Mac — 写代码的规矩

- 界面文字必须本地化：见 `docs/LOCALIZATION.md`。新增或修改任何给人看的文字后运行 `scripts/l10n-sync.sh`，补齐 en/fr/ja/ko/hi 译文，`LocalizationHarnessTests` 必须通过。
- 不是给人看的中文（磁盘目录名、匹配关键词、模型提示词）标 `// l10n:data`。
- 测试只在隔离环境里跑（`RuntimeEnvironment.isIsolated`），不要碰真实的下载目录；不要启动 `build/TestDerivedData` 里的测试宿主。
- 发布用 `scripts/make-release.sh <版本> <build>`，产物上传到 mammut001/tidy-mac 的 release。
