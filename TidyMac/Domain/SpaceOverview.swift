import Foundation

// 清理窗口的「概览」：磁盘一共多大、用了多少、空间都在哪，以及现在能腾出多少。
//
// 规矩：
// 1. 概览只读：只列举和计算大小，从不移动任何东西。真正清理要到各自的页里勾选确认。
// 2. 别的 App 的数据（~/Library/Containers 等）由系统保护，读它会弹窗问你，所以不进去量，
//    记作「未测量」，算进「系统、App 和其他」。
// 3. 不跟随符号链接，不重复计算（~/Library 拆成它的子文件夹，自己不再算一份）。
// 4. 数字只算现在能选的：正在用的（最近改过、对应 App 在运行、开着的模拟器、锁定的工作树、
//    正在进行的会话、里面有工作树的临时目录）单独记作「正在使用，暂时不能清」，不算可腾出。
// 5. 移到废纸篓不腾出空间：按 Tidy Mac 自己的清理记录估计还有多少在废纸篓里，单独一行；
//    废纸篓本身不进去量。磁盘快满时，确认框提醒「直接删除」才会马上腾出空间。
// 6. 「最大的几项」只用各页已经查过的数据，不再读磁盘；点「去处理」才打开那一页、勾上那一项
//    （默认零选中不变：那是你自己点的），删除前那一页照样让你确认。
// 7. 不给卡住的电脑添乱：检查在 .utility 优先级跑；定时检查在 .background 跑，
//    系统负载高时推迟到下一分钟再看；空间分布最多同时量 3 个文件夹。

/// 启动磁盘的容量。
struct DiskCapacity: Codable, Sendable, Equatable {
    let total: Int64
    /// 现在就空着的。
    let available: Int64
    /// 系统需要时会自动腾出来的（例如 iCloud 已上传的本地副本、快照）。不一定有。
    let purgeable: Int64

    var used: Int64 { max(0, total - available) }

    /// 可用不到这个比例算「快满了」。
    static let lowFraction = 0.10
    /// 可用不到这么多也算「快满了」（大磁盘上 10% 也有几十 GB，小磁盘上 30 GB 很要紧）。
    static let lowBytes: Int64 = 30_000_000_000

    /// 磁盘快满了（规则 5）：这时移到废纸篓腾不出空间，要提醒直接删除才会马上腾出。
    var isLow: Bool {
        total > 0 && (available < Self.lowBytes || Double(available) / Double(total) < Self.lowFraction)
    }

    /// 读取启动磁盘的容量。沙盒里也能读。
    static func current(volume: URL = URL(fileURLWithPath: "/")) -> DiskCapacity? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? volume.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return nil }
        let available = Int64(values.volumeAvailableCapacity ?? 0)
        let important = values.volumeAvailableCapacityForImportantUsage ?? available
        return DiskCapacity(total: Int64(total), available: available, purgeable: max(0, important - available))
    }
}

/// 个人文件夹里的一项（「Documents」「Library/Developer」「.npm」）。
struct SpaceItem: Codable, Sendable, Identifiable, Equatable {
    /// 相对个人文件夹的路径，也是唯一 ID。
    var id: String { homeRelativePath }
    let homeRelativePath: String
    let size: Int64
}

/// 空间分布：个人文件夹里各个大文件夹各占多少。
struct SpaceBreakdown: Codable, Sendable, Equatable {
    var items: [SpaceItem]
    /// 没有进去量的位置：系统保护的和没权限读的（规则 2）。
    var unmeasured: [String]
    var measuredAt: Date

    static let empty = SpaceBreakdown(items: [], unmeasured: [], measuredAt: .distantPast)

    var measuredTotal: Int64 { items.reduce(0) { $0 + $1.size } }

    /// 系统保护、本来就不进去量的位置（`~/Library/` 下的子目录、废纸篓等，规则 2）。
    /// 「文件与文件夹」权限面板里没有 `~/Library/*` 的开关，提示里只点名顶层个人文件夹。
    static func isProtectedLocation(_ homeRelativePath: String) -> Bool {
        if homeRelativePath.hasPrefix("Library/") { return true }
        let name = (homeRelativePath as NSString).lastPathComponent
        return SpaceAnalyzer.unmeasuredHomeChildren.contains(name)
    }

    /// 没权限读、所以没有数字的位置（相对个人文件夹的路径，按名字排序）。
    /// 「系统、应用程序和其他 App 的数据」会把它们的体积算进去，所以要单独说一句，不能让人以为里面没东西。
    var unreadableFolders: [String] { Self.unreadableFolders(in: unmeasured) }

    static func unreadableFolders(in unmeasured: [String]) -> [String] {
        unmeasured.filter { !isProtectedLocation($0) }.sorted()
    }

    /// 从大到小，只留够大的（小的合成一项「其他」由界面处理）。
    func largest(_ count: Int, atLeast minimum: Int64) -> [SpaceItem] {
        Array(items.filter { $0.size >= minimum }.sorted { $0.size > $1.size }.prefix(count))
    }
}

/// 概览上的一个数字来源：哪一页、多少、默认是否算作「可以放心腾出」。
struct ReclaimableSummary: Sendable, Equatable {
    /// 理由充分、算建议项的：放心清理就能腾出。
    var safe: Int64 = 0
    /// 列出来了但要你自己判断的（不算建议项、或对应 App 正在运行）。
    var review: Int64 = 0
    /// 只给建议、要用官方命令处理的（模拟器设备等）。
    var advisory: Int64 = 0
    /// 正在用、现在选不了的（规则 4）：不算可腾出。
    var inUse: Int64 = 0

    /// 现在能腾出的（不含正在用的）。
    var total: Int64 { safe + review + advisory }

    static func + (lhs: ReclaimableSummary, rhs: ReclaimableSummary) -> ReclaimableSummary {
        ReclaimableSummary(safe: lhs.safe + rhs.safe, review: lhs.review + rhs.review,
                           advisory: lhs.advisory + rhs.advisory, inUse: lhs.inUse + rhs.inUse)
    }

    /// 项目构建产物：建议项放心腾出；最近构建过的选不了，算正在用。
    static func artifacts(_ items: [ProjectArtifact]) -> ReclaimableSummary {
        var summary = ReclaimableSummary()
        for item in items {
            // 选不了的（正在编译的 Rust target、三天内构建过的其他产物）算正在用。
            if !item.isSelectable { summary.inUse += item.size }
            else if item.isPreselected { summary.safe += item.size }
            else { summary.review += item.size }
        }
        return summary
    }

    /// 临时文件：还在改的、里面有工作树的选不了，算正在用。
    static func temp(_ items: [TempItem]) -> ReclaimableSummary {
        var summary = ReclaimableSummary()
        for item in items {
            if !item.isSelectable { summary.inUse += item.size }
            else if item.isPreselected { summary.safe += item.size }
            else { summary.review += item.size }
        }
        return summary
    }

    /// 模拟器：开着的设备、正在跑测试的副本算正在用；测试副本放心删，其余设备要你看一眼。
    /// 标了「保留」的设备不会整台删，只算它能清掉的缓存和日志。
    static func simulators(devices: [SimulatorDevice], clones: SimulatorTestClones,
                           kept: Set<String> = []) -> ReclaimableSummary {
        var summary = ReclaimableSummary()
        for device in devices {
            if device.isBooted { summary.inUse += device.size }
            else if kept.contains(device.udid) { summary.review += device.breakdown.cachesAndLogs }
            else { summary.review += device.size }
        }
        if clones.anyBooted { summary.inUse += clones.size } else { summary.safe += clones.size }
        return summary
    }

    /// Git 工作树：「最多」能腾出多少，不是一定能清掉：真正删之前 git 会在终端里逐个核对，没合并、有改动、没推送的会跳过。
    /// 锁定的、一天内改动过的选不了，算正在用；文件夹已经不在的、只剩空壳的没有东西可腾，不算。
    /// `artifacts`：「项目构建产物」页已经列出的 node_modules、target 等，不再算进它所在的工作树（概览把两页加在一起）。
    static func worktrees(_ worktrees: [Worktree], artifacts: [ProjectArtifact] = [], now: Date = Date()) -> ReclaimableSummary {
        let sizes = Worktree.sizesExcludingArtifacts(worktrees, artifacts: artifacts)
        var summary = ReclaimableSummary()
        for worktree in worktrees where !worktree.isMissing && !worktree.isHollow && !worktree.isOutsideHome {
            let size = sizes[worktree.id] ?? worktree.size
            if worktree.isLocked || worktree.isRecent(now: now) { summary.inUse += size } else { summary.review += size }
        }
        return summary
    }

    /// AI 会话：一律要你确认；正在进行或被别的会话接着继续的选不了。
    static func sessions(_ sessions: [AgentSession]) -> ReclaimableSummary {
        var summary = ReclaimableSummary()
        for session in sessions {
            if session.isUnselectable { summary.inUse += session.size } else { summary.review += session.size }
        }
        return summary
    }
}

/// 一条废纸篓估算输入（供清理日志、下载目录记录和 AI 会话记录共用）。
struct TrashEstimateItem: Sendable, Equatable {
    let at: Date
    let size: Int64
    let trashPath: String
    /// 即使废纸篓里的位置还在，大小本身也只是估计（例如含文件夹的会话记录或无明细的旧记录）。
    var isEstimate: Bool = false
}

/// 移到了废纸篓、还没清空的（规则 5）：按 Tidy Mac 自己的清理记录估计。
struct TrashEstimate: Sendable, Equatable {
    var size: Int64 = 0
    var count = 0
    /// 有的记录核对不了（沙盒里看不到废纸篓里有没有），或本身只记了总量：数字只是估计。
    var isEstimate = false

    static let empty = TrashEstimate()
    /// 核对不了的记录只算这么久以内的（系统可能设了 30 天自动清空废纸篓）。
    static let unverifiableWindow: TimeInterval = 30 * 86_400

    /// `probe` 看废纸篓里的位置还在不在：true 在、false 不在了（清空或放回原处）、nil 看不了。
    static func make(entries: [DevCleanupLogEntry], now: Date, probe: (String) -> Bool?) -> TrashEstimate {
        let items = entries.filter { !$0.isPermanent }.map {
            TrashEstimateItem(at: $0.at, size: $0.size, trashPath: $0.trashPath)
        }
        return make(items: items, now: now, probe: probe)
    }

    static func make(items: [TrashEstimateItem], now: Date, probe: (String) -> Bool?) -> TrashEstimate {
        var result = TrashEstimate()
        var seen: Set<String> = []
        // 同一废纸篓路径可能在不同时间被复用（旧文件已被清空）：先按时间从新到旧排序再按路径去重，
        // 确保最新记录参与统计与 30 天核对窗口判断。
        for item in items.sorted(by: { $0.at > $1.at }) where !item.trashPath.isEmpty && seen.insert(item.trashPath).inserted {
            switch probe(item.trashPath) {
            case true?:
                result.size += item.size
                result.count += 1
                if item.isEstimate { result.isEstimate = true }
            case false?:
                continue
            case nil:
                guard now.timeIntervalSince(item.at) <= unverifiableWindow else { continue }
                result.size += item.size
                result.count += 1
                result.isEstimate = true
            }
        }
        return result
    }

    /// 路径是否落在启动磁盘的用户废纸篓（`~/.Trash`）里。
    static func isUnderTrash(_ path: String, trash: URL) -> Bool {
        guard !path.isEmpty else { return false }
        let normalizedTrash = trash.standardizedFileURL.path
        let prefix = normalizedTrash.hasSuffix("/") ? normalizedTrash : normalizedTrash + "/"
        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        return normalizedPath.hasPrefix(prefix)
    }

    /// 下载目录清理记录 → 废纸篓估算输入。
    /// 跳过文件夹（`versionBefore.size` 不是内容大小）、已恢复的记录，以及不在启动磁盘 `~/.Trash` 里的路径（例如外接盘）。
    static func items(from records: [OperationRecord], homeTrash: URL) -> [TrashEstimateItem] {
        let restoredIDs = Set(records.compactMap { record in
            record.action == .restoreFromTrash && record.status == .succeeded ? record.restoresRecordID : nil
        })
        return records.compactMap { record in
            guard record.status == .succeeded,
                  record.action == .trash,
                  !record.isDirectory,
                  !restoredIDs.contains(record.id),
                  let trashPath = record.resultingTrashPath,
                  isUnderTrash(trashPath, trash: homeTrash) else { return nil }
            return TrashEstimateItem(at: record.recordedAt, size: record.versionBefore.size, trashPath: trashPath)
        }
    }

    /// AI 会话清理记录 → 废纸篓估算输入。
    /// 仅含文件时用 `itemsToRestore` 的 `version.size`；含文件夹或缺少 `trashedItems` 时，
    /// 只对一个代表路径计一次 `entry.size` 并标成估计，避免多路径重复累计。
    static func items(from sessionLogs: [AgentSessionLogEntry]) -> [TrashEstimateItem] {
        var result: [TrashEstimateItem] = []
        for entry in sessionLogs {
            let restored = Set(entry.restoredPaths ?? [])
            if let trashed = entry.trashedItems, !trashed.isEmpty {
                let remaining = trashed.filter { !restored.contains($0.originalPath) }
                guard !remaining.isEmpty else { continue }
                if trashed.contains(where: \.isDirectory) {
                    if let representative = (entry.itemsToRestore.first ?? remaining.first)?.trashPath,
                       !representative.isEmpty {
                        result.append(TrashEstimateItem(
                            at: entry.at, size: entry.size, trashPath: representative, isEstimate: true
                        ))
                    }
                } else {
                    let restorable = entry.itemsToRestore
                    if !restorable.isEmpty {
                        for item in restorable where !item.trashPath.isEmpty {
                            result.append(TrashEstimateItem(
                                at: entry.at, size: item.version.size, trashPath: item.trashPath
                            ))
                        }
                    } else if let representative = remaining.first(where: { !$0.trashPath.isEmpty })?.trashPath {
                        result.append(TrashEstimateItem(
                            at: entry.at, size: entry.size, trashPath: representative, isEstimate: true
                        ))
                    }
                }
            } else if let representative = entry.trashPaths.first(where: { !$0.isEmpty }) {
                result.append(TrashEstimateItem(
                    at: entry.at, size: entry.size, trashPath: representative, isEstimate: true
                ))
            }
        }
        return result
    }

    /// 真看一眼：lstat 那个位置。不存在 → false；没权限等别的错误 → nil。
    static func probeTrashPath(_ path: String) -> Bool? {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        return errno == ENOENT || errno == ENOTDIR ? false : nil
    }
}

/// 系统忙不忙（规则 7）：一分钟平均负载和 CPU 个数比。
enum SystemLoad {
    /// 负载达到 CPU 个数的这个比例算忙（编译时常常远超 CPU 个数）。
    static let busyRatio = 0.75

    static func isBusy(loadAverage: Double?, cpuCount: Int) -> Bool {
        guard let loadAverage else { return false }
        return loadAverage >= Double(max(cpuCount, 1)) * busyRatio
    }

    /// 一分钟平均负载；读不到时为 nil。
    static func oneMinuteAverage() -> Double? {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) >= 1 ? loads[0] : nil
    }

    static func isBusyNow() -> Bool {
        isBusy(loadAverage: oneMinuteAverage(), cpuCount: ProcessInfo.processInfo.activeProcessorCount)
    }
}

extension DevCleanupReport {
    /// 开发者空间的可腾出空间。只算可清理项和「只给建议」项；受保护的永远不算。
    var reclaimable: ReclaimableSummary {
        var summary = ReclaimableSummary()
        for candidate in candidates {
            if candidate.blockedBy != nil { summary.inUse += candidate.size }
            else if candidate.isPreselected { summary.safe += candidate.size }
            else { summary.review += candidate.size }
        }
        // 不算大小的（模拟器设备，见 DevCleanup.swift 规则 10）不算进来。
        for notice in notices where !notice.isProtected && notice.measuresSize {
            summary.advisory += notice.size ?? 0
        }
        return summary
    }

    /// 某一组现在能清理的大小（对应 App 在运行、选不了的不算，规则 4）。
    func size(of group: DevCandidate.Group) -> Int64 {
        candidates.filter { $0.group == group && $0.blockedBy == nil }.reduce(0) { $0 + $1.size }
    }

    /// 某一组正在用、选不了的大小。
    func inUseSize(of group: DevCandidate.Group) -> Int64 {
        candidates.filter { $0.group == group && $0.blockedBy != nil }.reduce(0) { $0 + $1.size }
    }
}

extension CleanupReport {
    var reclaimable: ReclaimableSummary {
        let safeIDs = preselectedIDs
        let safe = totalSize(of: safeIDs)
        let all = totalSize(of: Set(candidates.map(\.id)))
        return ReclaimableSummary(safe: safe, review: all - safe, advisory: 0)
    }
}

/// 定时检查的频率。
enum CleanupCheckSchedule: String, CaseIterable, Codable, Sendable, Identifiable {
    case off, daily, weekly

    var id: String { rawValue }

    var interval: TimeInterval? {
        switch self {
        case .off: nil
        case .daily: 86_400
        case .weekly: 7 * 86_400
        }
    }

    /// 上次检查在 `last`，现在 `now` 是否该检查了。
    func isDue(last: Date, now: Date) -> Bool {
        guard let interval else { return false }
        return now.timeIntervalSince(last) >= interval
    }
}
