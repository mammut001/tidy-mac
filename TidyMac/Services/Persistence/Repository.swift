import Foundation
import Darwin

// MARK: - 持久化快照

/// 应用持久化的全部业务数据。
///
/// 带 `schemaVersion`，便于后续迁移。所有业务层对象都是值类型，
/// 不跨 actor 传递引用类型实体。
struct RepositorySnapshot: Codable, Sendable, Equatable {
    /// 版本 2：时间无损保存（直接存 Date 的浮点值）。
    /// 版本 1：时间存成「毫秒」，往返后约 2.4% 的纳秒精度 mtime 不再与磁盘相等，
    /// 导致重启后部分归档文件被误判为「已变化」而无法恢复。读取时仍兼容版本 1。
    ///
    /// 规则：持久化类型新增必填字段或发生不兼容变更时必须提高 `currentSchemaVersion`；
    /// 仅新增可选字段时也建议同步评估兼容性（旧版遇更高版本号会只读打开、不改写文件）。
    static let currentSchemaVersion = 2

    var schemaVersion: Int = RepositorySnapshot.currentSchemaVersion
    var grants: [DirectoryGrant] = []
    var files: [FileRecord] = []
    var suggestions: [Suggestion] = []
    var decisions: [UserDecision] = []
    var plans: [OperationPlan] = []
    var records: [OperationRecord] = []
    var preferenceRules: [PreferenceRule] = []

    var isEmpty: Bool {
        grants.isEmpty && files.isEmpty && suggestions.isEmpty && decisions.isEmpty
            && plans.isEmpty && records.isEmpty && preferenceRules.isEmpty
    }

    /// 操作日志与文件索引在同一持久化提交中更新，避免归档后仍显示旧建议。
    mutating func appendOperationRecord(_ record: OperationRecord) {
        records.append(record)
        guard record.status == .succeeded,
              let index = files.firstIndex(where: {
                  $0.id == record.fileID && $0.grantID == record.grantID
                      && $0.version.identity == record.versionBefore.identity
              }) else { return }

        switch record.action {
        case .archive:
            files[index].isPresentAtSource = false
            files[index].archivedRelativePath = record.resultingRelativePath
        case .trash:
            files[index].isPresentAtSource = false
            files[index].archivedRelativePath = nil
        case .restore, .restoreFromTrash:
            files[index].isPresentAtSource = true
            files[index].archivedRelativePath = nil
            if let version = record.versionAfter {
                files[index].version = version
                files[index].byteCount = version.size
            }
        }
    }
}

// MARK: - 仓储接口

/// 仓储接口。
///
/// 所有写方法必须"成功返回 = 已经持久化"。执行器依赖这一点：
/// 计划落盘失败时不得触碰文件，逐项记账失败时必须停止后续操作。
protocol Repository: Sendable {
    func snapshot() async -> RepositorySnapshot

    func upsertGrant(_ grant: DirectoryGrant) async throws
    func removeGrant(id: UUID) async throws

    /// 应用一次扫描结果：新增或更新文件记录，保留 `firstSeenAt`。
    func applyScanResult(
        grantID: UUID,
        discovered: [FileRecord],
        vanishedFileIDs: [UUID]
    ) async throws

    func saveSuggestions(_ suggestions: [Suggestion]) async throws
    func updateSuggestionStatus(ids: [UUID], status: SuggestionStatus) async throws

    /// 条件提交模型增强建议。
    ///
    /// 必须在单次事务内完成全部检查，不能"先检查、await、再无条件保存"。
    /// 返回 false 表示条件已失效，调用方应丢弃结果。
    func saveEnhancedSuggestion(
        _ suggestion: Suggestion,
        expectedBaseSuggestionID: UUID,
        expectedFileVersion: FileVersion
    ) async throws -> Bool

    func saveDecision(_ decision: UserDecision) async throws
    /// 一次写入多条决定：整批只重写一次状态文件。
    ///
    /// 「勾选可见项」后一次忽略上千个文件时，逐条 `saveDecision` 会把整份状态编码并 fsync 上千次，
    /// 界面还要每条刷新一次列表。
    func saveDecisions(_ decisions: [UserDecision]) async throws
    func removeDecisions(forFileID fileID: UUID) async throws
    /// 只删一条决定（例如恢复失败时撤回刚记下的「始终忽略」），不碰同一文件的其他决定。
    func removeDecision(id: UUID) async throws
    /// 撤销「始终忽略」：这条索引记录上的，以及跟着同一文件身份记下的（改名、拿回、恢复后记的）。
    func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws
    /// 按类型撤销决定：这条索引记录上的，以及跟着同一文件身份记下的（改名、拿回、恢复后记的）。
    func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws

    func savePlan(_ plan: OperationPlan) async throws
    func updatePlan(_ plan: OperationPlan) async throws
    func appendRecord(_ record: OperationRecord) async throws
    /// 追加一条记录并同时更新计划，在**一次**写入里完成。
    ///
    /// 执行器每完成一项都要记一条记录、并把计划里的这一项改成最终状态。以前这是两次
    /// 独立写入，每次都要把整份状态（所有文件、建议、决策、包含全部条目的运行中计划、
    /// 全部记录）重新编码并 fsync：一千个文件就是三千次整文件重写。合成一次后，
    /// 每项只需两次写入，而且「记录已写、计划还是执行中」这种中间态不会再落盘。
    func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws
    func updateRecord(_ record: OperationRecord) async throws

    func savePreferenceRule(_ rule: PreferenceRule) async throws
    func deletePreferenceRule(id: UUID) async throws

    /// 卷重新挂载后设备号变了：把某个授权下所有记录里的旧设备号换成新的。
    ///
    /// 必须是一次事务：换一半就扫描，会让另一部分的记录被当成「另一个文件」。
    /// 可以重复执行（第二次找不到旧设备号就什么都不改）。返回是否真的改了什么。
    func remapDeviceID(grantID: UUID, from oldDeviceID: UInt64, to newDeviceID: UInt64) async throws -> Bool

    /// 清除操作历史（与分析缓存分开调用）。
    func clearOperationHistory() async throws
    /// 清除建议与分析缓存。保留操作历史（找回入口不能一起丢），
    /// 也保留用户的保留／稍后／忽略选择：那是用户的意图，不是缓存。
    func clearSuggestionCache() async throws
    /// 重置全部业务数据。
    func resetAll() async throws
}

// MARK: - 原子写入

enum AtomicFileWriter {
    /// 写临时文件 → fsync → rename → fsync 目录。
    ///
    /// 只有 rename 成功才替换目标文件，避免进程中断留下半个 JSON。
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let temporaryURL = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
        )

        let fd = temporaryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        do {
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var written = 0
                while written < buffer.count {
                    let result = Darwin.write(fd, base.advanced(by: written), buffer.count - written)
                    if result < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += result
                }
            }
            guard fsync(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            close(fd)
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        close(fd)

        let renamed = temporaryURL.withUnsafeFileSystemRepresentation { from -> Bool in
            guard let from else { return false }
            return url.withUnsafeFileSystemRepresentation { to -> Bool in
                guard let to else { return false }
                return rename(from, to) == 0
            }
        }
        guard renamed else {
            let code = errno
            try? FileManager.default.removeItem(at: temporaryURL)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }

        // 目录 fsync，确保 rename 本身也落盘。
        let dirFD = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY)
        }
        if dirFD >= 0 {
            _ = fsync(dirFD)
            close(dirFD)
        }
    }
}

// MARK: - 文件仓储

/// 基于单个 JSON 快照文件的仓储。
///
/// 数据集规模是"一个下载目录的索引 + 操作历史"，远小于需要用数据库的体量；
/// 单文件原子替换让"逐项记账，写入失败即停止"的语义可以直接验证。
final class FileBackedRepository: Repository, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private var cache: RepositorySnapshot

    /// 启动时读取状态遇到问题（文件损坏或来自更新版本）的说明。nil 表示一切正常。
    /// 界面据此提示用户，而不是悄悄从空白状态重新开始。
    let loadNotice: String?

    /// 状态文件存在但读不出来、又没能备份：这时任何写入都会用空白状态覆盖掉它，
    /// 旧的整理记录就再也找不回来了。只读运行，写入一律拒绝，由界面提示用户。
    let isReadOnly: Bool

    /// 版本 2 起使用 Date 的默认编码（浮点秒数，Swift 以可无损往返的最短形式输出）。
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(fileURL: URL) {
        self.fileURL = fileURL
        let loaded = Self.load(from: fileURL)
        cache = loaded.snapshot
        loadNotice = loaded.notice
        isReadOnly = loaded.readOnly
    }

    /// 默认位置：应用容器内的 Application Support。
    static func defaultFileURL() throws -> URL {
        // 开发验证可用 TIDYMAC_STATE_DIR 把状态指到临时目录，避免碰真实状态。
        if let override = ProcessInfo.processInfo.environment["TIDYMAC_STATE_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("state.json", isDirectory: false)
        }
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return directory
            .appendingPathComponent("TidyMac", isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
    }

    init() throws {
        self.fileURL = try Self.defaultFileURL()
        let loaded = Self.load(from: fileURL)
        cache = loaded.snapshot
        loadNotice = loaded.notice
        isReadOnly = loaded.readOnly
    }

    private static func load(from url: URL) -> (snapshot: RepositorySnapshot, notice: String?, readOnly: Bool) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // 没有状态文件：第一次运行，正常从空白开始。
            if !FileManager.default.fileExists(atPath: url.path) { return (RepositorySnapshot(), nil, false) }
            // 文件在，却读不了（权限、磁盘错误）：不能当成「没有记录」继续写，否则会覆盖它。
            return (
                RepositorySnapshot(),
                String(localized: "整理记录文件暂时无法读取，为避免覆盖旧记录，这次只能查看、不能整理。你的文件没有被改动。请重启应用再试。"),
                true
            )
        }

        // 先只读版本号，决定用哪种时间格式解码。没有版本号的当作版本 1。
        struct Header: Decodable { var schemaVersion: Int? }
        let version = (try? JSONDecoder().decode(Header.self, from: data))?.schemaVersion ?? 1
        let decoder = JSONDecoder()
        if version <= 1 { decoder.dateDecodingStrategy = .millisecondsSince1970 }

        // 状态文件由更新版本写入：只读运行，绝不降级版本号或静默丢掉新版字段。
        if version > RepositorySnapshot.currentSchemaVersion {
            let snapshot = (try? decoder.decode(RepositorySnapshot.self, from: data)) ?? RepositorySnapshot()
            return (
                snapshot,
                String(localized: "整理记录文件由更新版本的 Tidy Mac 写入。为避免丢失新版本的数据，这次只能查看、不能整理，请先更新应用。你的文件没有被改动。"),
                true
            )
        }

        if var snapshot = try? decoder.decode(RepositorySnapshot.self, from: data) {
            // 内存中升级到当前版本，下一次写入就是新格式。
            snapshot.schemaVersion = RepositorySnapshot.currentSchemaVersion
            RepositoryRules.compact(&snapshot, now: Date())
            return (snapshot, nil, false)
        }

        // 无法读取的数据不静默覆盖：先备份，并明确告诉用户，而不是悄悄从空白状态重新开始
        // （那会让整理记录和找回入口无声无息地消失）。
        // 文件名带随机后缀：同一秒内两次启动不会因为重名而备份失败。
        let stamp = Int(Date().timeIntervalSince1970)
        let backupName = "state-unreadable-\(stamp)-\(UUID().uuidString.prefix(8)).json"
        let backup = url.deletingLastPathComponent().appendingPathComponent(backupName)
        let copied = (try? FileManager.default.copyItem(at: url, to: backup)) != nil
        guard copied else {
            // 备份失败时继续写就会把唯一的一份旧记录覆盖掉：只读运行。
            return (
                RepositorySnapshot(),
                String(localized: "整理记录文件无法读取，也没能备份。为避免覆盖旧记录，这次只能查看、不能整理。你的文件没有被改动。"),
                true
            )
        }
        let notice = String(localized: "整理记录文件无法读取，已另存为 \(backupName)，现在从空白状态开始。你的文件没有被改动，旧记录可从备份找回。")
        return (RepositorySnapshot(), notice, false)
    }

    // MARK: 读取

    func snapshot() async -> RepositorySnapshot {
        lock.withLock { cache }
    }

    // MARK: 写入

    private func mutate(_ body: (inout RepositorySnapshot) throws -> Void) throws {
        guard !isReadOnly else { throw PersistenceError.writeFailed }
        try lock.withLock {
            var updated = cache
            try body(&updated)
            let data = try encoder.encode(updated)
            try AtomicFileWriter.write(data, to: fileURL)
            cache = updated
        }
    }

    func upsertGrant(_ grant: DirectoryGrant) async throws {
        try mutate { snapshot in
            if let index = snapshot.grants.firstIndex(where: { $0.id == grant.id }) {
                snapshot.grants[index] = grant
            } else {
                snapshot.grants.append(grant)
            }
        }
    }

    func removeGrant(id: UUID) async throws {
        try mutate { snapshot in
            snapshot.grants.removeAll { $0.id == id }
        }
    }

    func applyScanResult(
        grantID: UUID,
        discovered: [FileRecord],
        vanishedFileIDs: [UUID]
    ) async throws {
        try mutate { snapshot in
            RepositoryRules.applyScan(
                grantID: grantID,
                discovered: discovered,
                vanishedFileIDs: vanishedFileIDs,
                in: &snapshot
            )
        }
    }

    func saveSuggestions(_ suggestions: [Suggestion]) async throws {
        guard !suggestions.isEmpty else { return }
        try mutate { snapshot in
            RepositoryRules.applySuggestions(suggestions, in: &snapshot)
        }
    }

    func updateSuggestionStatus(ids: [UUID], status: SuggestionStatus) async throws {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        try mutate { snapshot in
            for index in snapshot.suggestions.indices where idSet.contains(snapshot.suggestions[index].id) {
                snapshot.suggestions[index].status = status
            }
        }
    }

    func saveEnhancedSuggestion(
        _ suggestion: Suggestion,
        expectedBaseSuggestionID: UUID,
        expectedFileVersion: FileVersion
    ) async throws -> Bool {
        var accepted = false
        try mutate { snapshot in
            accepted = RepositoryRules.applyEnhancedSuggestion(
                suggestion,
                expectedBaseSuggestionID: expectedBaseSuggestionID,
                expectedFileVersion: expectedFileVersion,
                in: &snapshot
            )
        }
        return accepted
    }

    func saveDecision(_ decision: UserDecision) async throws {
        try mutate { snapshot in
            // 同一文件身份上的同类型决策只保留最新一条。
            snapshot.decisions.removeAll {
                $0.fileID == decision.fileID && $0.kind == decision.kind
            }
            snapshot.decisions.append(decision)
        }
    }

    func saveDecisions(_ decisions: [UserDecision]) async throws {
        guard !decisions.isEmpty else { return }
        try mutate { snapshot in
            for decision in decisions {
                snapshot.decisions.removeAll {
                    $0.fileID == decision.fileID && $0.kind == decision.kind
                }
                snapshot.decisions.append(decision)
            }
        }
    }

    func removeDecisions(forFileID fileID: UUID) async throws {
        try mutate { snapshot in
            snapshot.decisions.removeAll { $0.fileID == fileID }
        }
    }

    func removeDecision(id: UUID) async throws {
        try mutate { snapshot in
            snapshot.decisions.removeAll { $0.id == id }
        }
    }

    func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws {
        try await removeDecisions(kind: .ignore, fileID: fileID, identity: identity)
    }

    func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws {
        try mutate { snapshot in
            snapshot.decisions.removeAll {
                $0.kind == kind && ($0.fileID == fileID || $0.fileVersion.identity == identity)
            }
        }
    }

    func savePlan(_ plan: OperationPlan) async throws {
        try mutate { snapshot in
            if let index = snapshot.plans.firstIndex(where: { $0.id == plan.id }) {
                snapshot.plans[index] = plan
            } else {
                snapshot.plans.append(plan)
            }
        }
    }

    func updatePlan(_ plan: OperationPlan) async throws {
        try mutate { snapshot in
            guard let index = snapshot.plans.firstIndex(where: { $0.id == plan.id }) else {
                throw PersistenceError.planNotFound
            }
            snapshot.plans[index] = plan
        }
    }

    func appendRecord(_ record: OperationRecord) async throws {
        try mutate { snapshot in
            snapshot.appendOperationRecord(record)
        }
    }

    func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws {
        try mutate { snapshot in
            guard let index = snapshot.plans.firstIndex(where: { $0.id == plan.id }) else {
                throw PersistenceError.planNotFound
            }
            snapshot.appendOperationRecord(record)
            snapshot.plans[index] = plan
        }
    }

    func updateRecord(_ record: OperationRecord) async throws {
        try mutate { snapshot in
            guard let index = snapshot.records.firstIndex(where: { $0.id == record.id }) else {
                throw PersistenceError.recordNotFound
            }
            snapshot.records[index] = record
        }
    }

    func savePreferenceRule(_ rule: PreferenceRule) async throws {
        try mutate { snapshot in
            if let index = snapshot.preferenceRules.firstIndex(where: { $0.id == rule.id }) {
                snapshot.preferenceRules[index] = rule
            } else {
                snapshot.preferenceRules.append(rule)
            }
        }
    }

    func deletePreferenceRule(id: UUID) async throws {
        try mutate { snapshot in
            snapshot.preferenceRules.removeAll { $0.id == id }
        }
    }

    func remapDeviceID(grantID: UUID, from oldDeviceID: UInt64, to newDeviceID: UInt64) async throws -> Bool {
        var changed = false
        try mutate { snapshot in
            changed = RepositoryRules.remapDeviceID(
                grantID: grantID,
                from: oldDeviceID,
                to: newDeviceID,
                in: &snapshot
            )
        }
        return changed
    }

    func clearOperationHistory() async throws {
        try mutate { snapshot in
            snapshot.plans.removeAll()
            snapshot.records.removeAll()
        }
    }

    func clearSuggestionCache() async throws {
        try mutate { snapshot in
            // 只清建议。保留／稍后／忽略是用户的意图，不是缓存；
            // 之前一并删除，会让用户「始终忽略」的文件在下一次自动整理时被移走。
            snapshot.suggestions.removeAll()
        }
    }

    func resetAll() async throws {
        try mutate { snapshot in
            snapshot = RepositorySnapshot()
        }
    }
}

enum PersistenceError: Error, Equatable {
    case planNotFound
    case recordNotFound
    case writeFailed
}

// MARK: - 共用事务规则

/// 两个仓储实现共用的条件提交规则。
///
/// 抽成一处是为了保证 FileBackedRepository 与 InMemoryRepository 行为一致：
/// 否则测试通过的规则可能在真实仓储里不同。
enum RepositoryRules {
    /// 合并一次扫描结果。两个仓储实现共用，避免行为分叉。
    ///
    /// 关键语义：**同一路径但文件身份不同，是另一个文件**（例如整理走 `invoice.pdf` 之后
    /// 又下载了一份同名文件），新记录不能继承旧记录的 ID、首次发现时间和「已归档」标记。
    /// 之前继承了「已归档」标记，导致这份新文件既不出现在整理窗口、也不会被自动整理。
    /// 身份相同则是同一个文件：它回到了原位（比如被用户从分类目录拿了回来），不再算已归档。
    static func applyScan(
        grantID: UUID,
        discovered: [FileRecord],
        vanishedFileIDs: [UUID],
        in snapshot: inout RepositorySnapshot
    ) {
        // 不用 Dictionary(uniqueKeysWithValues:)：状态里万一出现同路径的重复记录，那会直接崩溃。
        var byPath: [String: FileRecord] = [:]
        for file in snapshot.files where file.grantID == grantID {
            byPath[file.relativePath] = file
        }

        var replacedIDs: Set<UUID> = []
        for record in discovered {
            if let existing = byPath[record.relativePath],
               existing.version.identity == record.version.identity {
                var merged = existing
                merged.version = record.version
                merged.byteCount = record.byteCount
                merged.contentTypeIdentifier = record.contentTypeIdentifier
                merged.displayName = record.displayName
                merged.lastSeenAt = record.lastSeenAt
                merged.isPresentAtSource = true
                // firstSeenAt 保留原值，刷新不得覆盖。
                merged.archivedRelativePath = nil
                byPath[record.relativePath] = merged
            } else {
                if let existing = byPath[record.relativePath] {
                    replacedIDs.insert(existing.id)
                }
                byPath[record.relativePath] = record
            }
        }

        let vanished = Set(vanishedFileIDs)
        if !vanished.isEmpty {
            for (key, record) in byPath where vanished.contains(record.id) {
                var gone = record
                gone.isPresentAtSource = false
                byPath[key] = gone
            }
        }

        let others = snapshot.files.filter { $0.grantID != grantID }
        snapshot.files = others + byPath.values.sorted { $0.relativePath < $1.relativePath }

        if !replacedIDs.isEmpty {
            snapshot.suggestions.removeAll { replacedIDs.contains($0.fileID) }
        }
        // 已经不在原位的文件（被整理走、被删除）留着建议没有任何用途：界面只展示在原位且未归档的文件。
        // 不清的话，每个出现过的文件都会永久留下一条，状态文件随文件总数线性增长。
        let present = Set(snapshot.files.lazy.filter { $0.isPresentAtSource && !$0.isArchived }.map(\.id))
        snapshot.suggestions.removeAll { !present.contains($0.fileID) }
        compact(&snapshot, now: Date())
    }

    /// 卷重新挂载后设备号变了：把这个授权下所有记录里的旧设备号换成新的。
    ///
    /// `FileIdentity` 的格式与所有比较都不变：只是把存下来的 `st_dev` 换成新值，inode 不动。
    /// 覆盖根身份、文件记录、建议、决策、未完成计划的条目、操作记录（版本前后）。
    /// 可以重复执行：第二次找不到旧设备号就什么都不改，返回 false。
    ///
    /// 决策没有 `grantID`：先按它指向的文件记录判断归属；找不到文件记录的（例如文件已被
    /// 同名新下载替换、索引里没有那条了）才按旧设备号认，而且必须先确认没有别的授权也在用
    /// 这个旧设备号（两块盘互换设备号时，那个号码已经属于另一块盘了）。
    @discardableResult
    static func remapDeviceID(
        grantID: UUID,
        from oldDeviceID: UInt64,
        to newDeviceID: UInt64,
        in snapshot: inout RepositorySnapshot
    ) -> Bool {
        guard oldDeviceID != newDeviceID else { return false }
        var changed = false

        func remap(_ version: inout FileVersion) {
            guard version.identity.deviceID == oldDeviceID else { return }
            version = version.remappingDeviceID(from: oldDeviceID, to: newDeviceID)
            changed = true
        }

        if let index = snapshot.grants.firstIndex(where: { $0.id == grantID }),
           var root = snapshot.grants[index].rootIdentity,
           root.deviceID == oldDeviceID {
            root = FileIdentity(deviceID: newDeviceID, fileID: root.fileID)
            snapshot.grants[index].rootIdentity = root
            changed = true
        }

        var grantFileIDs: Set<UUID> = []
        for index in snapshot.files.indices where snapshot.files[index].grantID == grantID {
            grantFileIDs.insert(snapshot.files[index].id)
            remap(&snapshot.files[index].version)
        }

        // 建议只有 fileID：按这个授权的文件记录认。
        for index in snapshot.suggestions.indices where grantFileIDs.contains(snapshot.suggestions[index].fileID) {
            var version = snapshot.suggestions[index].fileVersion
            remap(&version)
            if version != snapshot.suggestions[index].fileVersion {
                snapshot.suggestions[index] = snapshot.suggestions[index].replacingFileVersion(version)
            }
        }

        for index in snapshot.plans.indices where snapshot.plans[index].grantID == grantID {
            for itemIndex in snapshot.plans[index].items.indices {
                remap(&snapshot.plans[index].items[itemIndex].expectedVersion)
            }
        }

        for index in snapshot.records.indices where snapshot.records[index].grantID == grantID {
            grantFileIDs.insert(snapshot.records[index].fileID)
            var before = snapshot.records[index].versionBefore
            var after = snapshot.records[index].versionAfter
            remap(&before)
            if var version = after { remap(&version); after = version }
            if before != snapshot.records[index].versionBefore || after != snapshot.records[index].versionAfter {
                snapshot.records[index] = snapshot.records[index].replacingVersions(before: before, after: after)
            }
        }

        // 别的授权是否也在用这个旧设备号（两块盘互换设备号时会出现）。
        let otherGrantUsesOldDevice = snapshot.grants.contains { grant in
            guard grant.id != grantID else { return false }
            if grant.rootIdentity?.deviceID == oldDeviceID { return true }
            if snapshot.files.contains(where: { $0.grantID == grant.id && $0.version.identity.deviceID == oldDeviceID }) {
                return true
            }
            return snapshot.records.contains {
                $0.grantID == grant.id
                    && ($0.versionBefore.identity.deviceID == oldDeviceID
                        || $0.versionAfter?.identity.deviceID == oldDeviceID)
            }
        }

        for index in snapshot.decisions.indices {
            let decision = snapshot.decisions[index]
            let belongsToGrant = grantFileIDs.contains(decision.fileID)
            let ownedOnlyByDevice = !belongsToGrant
                && decision.fileVersion.identity.deviceID == oldDeviceID
                && !otherGrantUsesOldDevice
            guard belongsToGrant || ownedOnlyByDevice else { continue }
            var version = decision.fileVersion
            remap(&version)
            if version != decision.fileVersion {
                snapshot.decisions[index] = UserDecision(
                    id: decision.id,
                    fileID: decision.fileID,
                    fileVersion: version,
                    kind: decision.kind,
                    expiresAt: decision.expiresAt,
                    createdAt: decision.createdAt
                )
            }
        }

        return changed
    }

    /// 清理不再有用的旧数据，让状态文件不随使用时间无限变大。
    ///
    /// 每次变更都要把整个状态文件重写并 fsync；自动整理一年下来会有上万条记录，
    /// 每个被移动的文件至少落盘 3 次，状态文件一大，整理就会越来越慢。
    ///
    /// 只清理「已经收尾、且早已结束」的计划：
    /// - `.completed`：每个条目在 `records` 里都有对应记录，历史查询与恢复入口都读 `records`，不读计划。
    /// - `.completedWithIssues`，但已经没有待核对条目：逐项结果（跳过、失败）都记在 `records` 里，
    ///   启动核对与「需要核对」的提示只看未定条目。以前这类计划一条都不删，
    ///   一个锁定的文件每天就能留下几十条，状态文件无限变大。
    ///
    /// 仍在运行、有待核对条目的计划一律保留。
    static func compact(_ snapshot: inout RepositorySnapshot, now: Date, planRetention: TimeInterval = 30 * 86_400) {
        let cutoff = now.addingTimeInterval(-planRetention)
        snapshot.plans.removeAll { plan in
            guard let finished = plan.finishedAt, finished < cutoff else { return false }
            switch plan.status {
            case .completed:
                return true
            case .completedWithIssues:
                return plan.pendingReconciliationCount == 0
            default:
                return false
            }
        }
    }

    /// 保存新建议：同文件的旧活动建议先作废，再清掉所有已作废的。
    ///
    /// 界面只读取 active 的建议，作废的没有任何用途。以前从不清理，每次扫描给每个文件
    /// 多追加一条（实测 96 个文件对应 1,264 条建议，92% 已作废），而每次落盘都要整文件重写。
    static func applySuggestions(_ suggestions: [Suggestion], in snapshot: inout RepositorySnapshot) {
        guard !suggestions.isEmpty else { return }
        let newIDs = Set(suggestions.map(\.id))
        let affectedFileIDs = Set(suggestions.map(\.fileID))
        for index in snapshot.suggestions.indices {
            let existing = snapshot.suggestions[index]
            guard affectedFileIDs.contains(existing.fileID),
                  !newIDs.contains(existing.id),
                  existing.status == .active
            else { continue }
            snapshot.suggestions[index].status = .superseded
        }
        snapshot.suggestions.append(contentsOf: suggestions)
        snapshot.suggestions.removeAll { $0.status == .superseded }
    }

    /// 条件提交模型增强建议。
    ///
    /// 全部检查在同一次事务中进行，中间没有 await 窗口。
    static func applyEnhancedSuggestion(
        _ suggestion: Suggestion,
        expectedBaseSuggestionID: UUID,
        expectedFileVersion: FileVersion,
        at date: Date = Date(),
        in snapshot: inout RepositorySnapshot
    ) -> Bool {
        guard let baseIndex = snapshot.suggestions.firstIndex(where: { $0.id == expectedBaseSuggestionID })
        else { return false }

        let base = snapshot.suggestions[baseIndex]
        guard base.status == .active, base.kind == .needsReview else { return false }
        guard base.fileID == suggestion.fileID else { return false }

        guard let file = snapshot.files.first(where: { $0.id == suggestion.fileID })
        else { return false }

        guard file.isPresentAtSource, !file.isArchived else { return false }
        guard file.version == expectedFileVersion else { return false }
        guard suggestion.fileVersion == file.version else { return false }
        guard let grant = snapshot.grants.first(where: { $0.id == file.grantID }),
              grant.status == .active
        else { return false }

        // 期间若用户已做出决策（保留/稍后/忽略），人工选择优先。
        let hasActiveDecision = snapshot.decisions.contains { decision in
            guard decision.kind != .noAutoSort else { return false }
            guard decision.fileID == file.id else { return false }
            guard decision.fileVersion.identity == file.version.identity else { return false }
            return decision.isActive(at: date)
        }
        if hasActiveDecision { return false }

        snapshot.suggestions[baseIndex].status = .superseded
        snapshot.suggestions.append(suggestion)
        return true
    }
}

extension JSONDecoder {
    static var milliseconds: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

// MARK: - 测试用内存仓储

/// 内存仓储，可为测试注入写入失败。
final class InMemoryRepository: Repository, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: RepositorySnapshot
    /// 设为 true 时，所有写操作抛错，用于验证"记账失败即停止"。
    var failWrites = false
    /// 剩余允许成功的写操作数。降到 0 之后，所有写操作抛错；nil 表示不按次数限制。
    private var remainingSuccessfulWrites: Int?
    /// 已经成功提交了几次写事务（测试用：确认批量操作只写一次）。
    private(set) var writeCount = 0

    /// 再放行 `count` 次写操作，之后的写操作一律失败，直到调用 `stopFailingWrites()`。
    /// 用来确定性地让"第 N 次写入"失败，不依赖时间。每次调用都会重新计数。
    func failWrites(after count: Int) {
        lock.withLock { remainingSuccessfulWrites = max(0, count) }
    }

    /// 取消所有写入失败设置（全部失败与按次数失败）。
    func stopFailingWrites() {
        lock.withLock {
            failWrites = false
            remainingSuccessfulWrites = nil
        }
    }

    init(_ snapshot: RepositorySnapshot = RepositorySnapshot()) {
        storage = snapshot
    }

    private func mutate(_ body: (inout RepositorySnapshot) throws -> Void) throws {
        try lock.withLock {
            guard !failWrites else { throw PersistenceError.writeFailed }
            if let remaining = remainingSuccessfulWrites {
                guard remaining > 0 else { throw PersistenceError.writeFailed }
            }
            var updated = storage
            try body(&updated)
            storage = updated
            writeCount += 1
            // 只有真正写入成功的操作才消耗额度（例如 updatePlan 找不到计划时不算）。
            if let remaining = remainingSuccessfulWrites { remainingSuccessfulWrites = remaining - 1 }
        }
    }

    func snapshot() async -> RepositorySnapshot {
        lock.withLock { storage }
    }

    func upsertGrant(_ grant: DirectoryGrant) async throws {
        try mutate { snapshot in
            if let index = snapshot.grants.firstIndex(where: { $0.id == grant.id }) {
                snapshot.grants[index] = grant
            } else {
                snapshot.grants.append(grant)
            }
        }
    }

    func removeGrant(id: UUID) async throws {
        try mutate { $0.grants.removeAll { $0.id == id } }
    }

    func applyScanResult(grantID: UUID, discovered: [FileRecord], vanishedFileIDs: [UUID]) async throws {
        try mutate { snapshot in
            RepositoryRules.applyScan(
                grantID: grantID,
                discovered: discovered,
                vanishedFileIDs: vanishedFileIDs,
                in: &snapshot
            )
        }
    }

    func saveSuggestions(_ suggestions: [Suggestion]) async throws {
        guard !suggestions.isEmpty else { return }
        try mutate { snapshot in
            RepositoryRules.applySuggestions(suggestions, in: &snapshot)
        }
    }

    func updateSuggestionStatus(ids: [UUID], status: SuggestionStatus) async throws {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        try mutate { snapshot in
            for index in snapshot.suggestions.indices where idSet.contains(snapshot.suggestions[index].id) {
                snapshot.suggestions[index].status = status
            }
        }
    }

    func saveEnhancedSuggestion(
        _ suggestion: Suggestion,
        expectedBaseSuggestionID: UUID,
        expectedFileVersion: FileVersion
    ) async throws -> Bool {
        var accepted = false
        try mutate { snapshot in
            accepted = RepositoryRules.applyEnhancedSuggestion(
                suggestion,
                expectedBaseSuggestionID: expectedBaseSuggestionID,
                expectedFileVersion: expectedFileVersion,
                in: &snapshot
            )
        }
        return accepted
    }

    func saveDecision(_ decision: UserDecision) async throws {
        try mutate { snapshot in
            snapshot.decisions.removeAll { $0.fileID == decision.fileID && $0.kind == decision.kind }
            snapshot.decisions.append(decision)
        }
    }

    func saveDecisions(_ decisions: [UserDecision]) async throws {
        guard !decisions.isEmpty else { return }
        try mutate { snapshot in
            for decision in decisions {
                snapshot.decisions.removeAll { $0.fileID == decision.fileID && $0.kind == decision.kind }
                snapshot.decisions.append(decision)
            }
        }
    }

    func removeDecisions(forFileID fileID: UUID) async throws {
        try mutate { $0.decisions.removeAll { $0.fileID == fileID } }
    }

    func removeDecision(id: UUID) async throws {
        try mutate { $0.decisions.removeAll { $0.id == id } }
    }

    func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws {
        try await removeDecisions(kind: .ignore, fileID: fileID, identity: identity)
    }

    func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws {
        try mutate { snapshot in
            snapshot.decisions.removeAll {
                $0.kind == kind && ($0.fileID == fileID || $0.fileVersion.identity == identity)
            }
        }
    }

    func savePlan(_ plan: OperationPlan) async throws {
        try mutate { snapshot in
            if let index = snapshot.plans.firstIndex(where: { $0.id == plan.id }) {
                snapshot.plans[index] = plan
            } else {
                snapshot.plans.append(plan)
            }
        }
    }

    func updatePlan(_ plan: OperationPlan) async throws {
        try mutate { snapshot in
            guard let index = snapshot.plans.firstIndex(where: { $0.id == plan.id }) else {
                throw PersistenceError.planNotFound
            }
            snapshot.plans[index] = plan
        }
    }

    func appendRecord(_ record: OperationRecord) async throws {
        try mutate { $0.appendOperationRecord(record) }
    }

    func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws {
        try mutate { snapshot in
            guard let index = snapshot.plans.firstIndex(where: { $0.id == plan.id }) else {
                throw PersistenceError.planNotFound
            }
            snapshot.appendOperationRecord(record)
            snapshot.plans[index] = plan
        }
    }

    func updateRecord(_ record: OperationRecord) async throws {
        try mutate { snapshot in
            guard let index = snapshot.records.firstIndex(where: { $0.id == record.id }) else {
                throw PersistenceError.recordNotFound
            }
            snapshot.records[index] = record
        }
    }

    func savePreferenceRule(_ rule: PreferenceRule) async throws {
        try mutate { snapshot in
            if let index = snapshot.preferenceRules.firstIndex(where: { $0.id == rule.id }) {
                snapshot.preferenceRules[index] = rule
            } else {
                snapshot.preferenceRules.append(rule)
            }
        }
    }

    func deletePreferenceRule(id: UUID) async throws {
        try mutate { $0.preferenceRules.removeAll { $0.id == id } }
    }

    func remapDeviceID(grantID: UUID, from oldDeviceID: UInt64, to newDeviceID: UInt64) async throws -> Bool {
        var changed = false
        try mutate { snapshot in
            changed = RepositoryRules.remapDeviceID(
                grantID: grantID,
                from: oldDeviceID,
                to: newDeviceID,
                in: &snapshot
            )
        }
        return changed
    }

    func clearOperationHistory() async throws {
        try mutate { snapshot in
            snapshot.plans.removeAll()
            snapshot.records.removeAll()
        }
    }

    func clearSuggestionCache() async throws {
        try mutate { snapshot in
            snapshot.suggestions.removeAll()
        }
    }

    func resetAll() async throws {
        try mutate { $0 = RepositorySnapshot() }
    }
}
