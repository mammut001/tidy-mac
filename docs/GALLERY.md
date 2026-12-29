# Tidy Mac 功能图集

[下载最新版](https://github.com/mammut001/tidy-mac/releases/latest) · [返回首页](../README.md)

使用云端 Mac 上的 v0.3.3 隔离验证版录制。所有项目、会话与下载文件均为测试数据。点击图片可以查看大图。

## 整理下载文件

从菜单栏进入文件列表，预览内容并确认分类。示例中只移动了一张 PNG，恢复后五个文件均与原件一致。

![整理下载文件演示](images/organize-and-restore.gif)

| 菜单栏 | 分类预览 |
| --- | --- |
| ![菜单栏](images/gallery-menu-bar.png) | ![分类预览](images/gallery-category-preview.png) |

| 核对归档目标 | 归档完成 |
| --- | --- |
| ![核对归档目标](images/gallery-archive-confirm.png) | ![归档完成](images/gallery-archive-complete.png) |

| 文件去向 | 整理记录 |
| --- | --- |
| ![文件去向](images/gallery-whereabouts.png) | ![整理记录](images/gallery-history.png) |

| 从记录恢复 | 开启自动整理前的预览 |
| --- | --- |
| ![从记录恢复](images/gallery-undo-complete.png) | ![开启自动整理前的预览](images/gallery-auto-sort-preview.png) |

## 空间概览与清理

点击「重新检查」可刷新上次扫描结果。演示里的中断下载、缓存和模拟器都是示例数据，仅展示扫描结果。临时文件页展示授权入口。

![空间概览与清理演示](images/cleanup-tour.gif)

| 空间分布 | 下载目录 |
| --- | --- |
| ![空间分布](images/gallery-cleanup-overview.png) | ![下载目录](images/gallery-downloads-cleanup.png) |

| 开发者缓存 | 模拟器 |
| --- | --- |
| ![开发者缓存](images/gallery-developer-caches.png) | ![模拟器](images/gallery-simulators.png) |

| 临时文件授权 | 项目构建产物 |
| --- | --- |
| ![临时文件授权](images/gallery-temp-files-locked.png) | ![项目构建产物](images/selected.png) |

## 项目构建产物

两个项目共删除 234.9 MB 的构建产物。扫描后若同一路径换成另一个目录，执行时会跳过。

![项目构建产物演示](images/project-cleanup.gif)

| 确认选择 | 检测到目录替换 |
| --- | --- |
| ![确认选择](images/selected.png) | ![检测到目录替换](images/skipped.png) |

## AI 会话

在三条 Claude Code 和两条 Codex 示例会话里搜索「侧边栏」。将匹配项移到废纸篓，再从清理记录恢复。会话、附件和快照均回到原路径。

![AI 会话演示](images/ai-sessions.gif)

![查看会话中的提问与用量](images/ai-sessions-03-preview.png)

## Git 工作树

三个临时工作树中，Git 移除了已合并且干净的分支和工作树，保留了未提交的改动和锁定项。这里演示的是本地仓库。

![Git 工作树演示](images/git-worktrees.gif)

![对比三个工作树的分支和锁定状态](images/git-worktrees-01-scan.png)

## 偏好与隐私

可设置自动整理的等待时间，并决定是否启用本机内容分析。演示中自动整理和本机 AI 都处于关闭状态。

| 通用设置 | 数据与隐私 |
| --- | --- |
| ![通用设置](images/gallery-settings.png) | ![数据与隐私](images/gallery-privacy.png) |
