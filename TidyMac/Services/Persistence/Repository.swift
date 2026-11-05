import Foundation
import Darwin

// MARK: - 持久化快照

/// 应用持久化的全部业务数据。
///
/// 带 `schemaVersion`，便于后续迁移。所有业务层对象都是值类型，
/// 不跨 actor 传递引用类型实体。
struct RepositorySnapshot: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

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
    func removeDecisions(forFileID fileID: UUID) async throws

    func savePlan(_ plan: OperationPlan) async throws
    func updatePlan(_ plan: OperationPlan) async throws
    func appendRecord(_ record: OperationRecord) async throws
    func updateRecord(_ record: OperationRecord) async throws

    func savePreferenceRule(_ rule: PreferenceRule) async throws
    func deletePreferenceRule(id: UUID) async throws

    /// 清除操作历史（与分析缓存分开调用）。
    func clearOperationHistory() async throws
    /// 清除建议与分析缓存，保留操作历史（找回入口不能一起丢）。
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

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    init(fileURL: URL) {
        self.fileURL = fileURL
        cache = Self.load(from: fileURL)
    }

    /// 默认位置：应用容器内的 Application Support。
    static func defaultFileURL() throws -> URL {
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
        cache = Self.load(from: fileURL)
    }

    private static func load(from url: URL) -> RepositorySnapshot {
        guard let data = try? Data(contentsOf: url) else { return RepositorySnapshot() }
        guard let snapshot = try? JSONDecoder.milliseconds.decode(RepositorySnapshot.self, from: data) else {
            // 损坏的数据不静默覆盖：改名保留一份，让用户还能找回日志。
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("state-corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: url, to: backup)
            return RepositorySnapshot()
        }
        return snapshot
    }

    // MARK: 读取

    func snapshot() async -> RepositorySnapshot {
        lock.withLock { cache }
    }

    // MARK: 写入

    private func mutate(_ body: (inout RepositorySnapshot) throws -> Void) throws {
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
            var byPath = Dictionary(
                uniqueKeysWithValues: snapshot.files
                    .filter { $0.grantID == grantID }
                    .map { ($0.relativePath, $0) }
            )

            for record in discovered {
                if let existing = byPath[record.relativePath] {
                    var merged = existing
                    merged.version = record.version
                    merged.byteCount = record.byteCount
                    merged.contentTypeIdentifier = record.contentTypeIdentifier
                    merged.displayName = record.displayName
                    merged.lastSeenAt = record.lastSeenAt
                    merged.isPresentAtSource = true
                    // firstSeenAt 保留原值，刷新不得覆盖。
                    if merged.isArchived == false {
                        merged.archivedRelativePath = nil
                    }
                    byPath[record.relativePath] = merged
                } else {
                    byPath[record.relativePath] = record
                }
            }

            for id in vanishedFileIDs {
                if let key = byPath.first(where: { $0.value.id == id })?.key,
                   var record = byPath[key] {
                    record.isPresentAtSource = false
                    byPath[key] = record
                }
            }

            let others = snapshot.files.filter { $0.grantID != grantID }
            snapshot.files = others + byPath.values.sorted { $0.relativePath < $1.relativePath }
        }
    }

    func saveSuggestions(_ suggestions: [Suggestion]) async throws {
        guard !suggestions.isEmpty else { return }
        try mutate { snapshot in
            let newIDs = Set(suggestions.map(\.id))
            let affectedFileIDs = Set(suggestions.map(\.fileID))
            // 同文件同版本的旧活动建议标记为 superseded。
            for index in snapshot.suggestions.indices {
                let existing = snapshot.suggestions[index]
                guard affectedFileIDs.contains(existing.fileID),
                      !newIDs.contains(existing.id),
                      existing.status == .active
                else { continue }
                snapshot.suggestions[index].status = .superseded
            }
            snapshot.suggestions.append(contentsOf: suggestions)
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

    func removeDecisions(forFileID fileID: UUID) async throws {
        try mutate { snapshot in
            snapshot.decisions.removeAll { $0.fileID == fileID }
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

    func clearOperationHistory() async throws {
        try mutate { snapshot in
            snapshot.plans.removeAll()
            snapshot.records.removeAll()
        }
    }

    func clearSuggestionCache() async throws {
        try mutate { snapshot in
            snapshot.suggestions.removeAll()
            snapshot.decisions.removeAll()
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

    init(_ snapshot: RepositorySnapshot = RepositorySnapshot()) {
        storage = snapshot
    }

    private func mutate(_ body: (inout RepositorySnapshot) throws -> Void) throws {
        try lock.withLock {
            guard !failWrites else { throw PersistenceError.writeFailed }
            var updated = storage
            try body(&updated)
            storage = updated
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
            var byPath = Dictionary(
                uniqueKeysWithValues: snapshot.files
                    .filter { $0.grantID == grantID }
                    .map { ($0.relativePath, $0) }
            )
            for record in discovered {
                if let existing = byPath[record.relativePath] {
                    var merged = existing
                    merged.version = record.version
                    merged.byteCount = record.byteCount
                    merged.contentTypeIdentifier = record.contentTypeIdentifier
                    merged.displayName = record.displayName
                    merged.lastSeenAt = record.lastSeenAt
                    merged.isPresentAtSource = true
                    byPath[record.relativePath] = merged
                } else {
                    byPath[record.relativePath] = record
                }
            }
            for id in vanishedFileIDs {
                if let key = byPath.first(where: { $0.value.id == id })?.key, var record = byPath[key] {
                    record.isPresentAtSource = false
                    byPath[key] = record
                }
            }
            let others = snapshot.files.filter { $0.grantID != grantID }
            snapshot.files = others + byPath.values.sorted { $0.relativePath < $1.relativePath }
        }
    }

    func saveSuggestions(_ suggestions: [Suggestion]) async throws {
        guard !suggestions.isEmpty else { return }
        try mutate { snapshot in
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

    func removeDecisions(forFileID fileID: UUID) async throws {
        try mutate { $0.decisions.removeAll { $0.fileID == fileID } }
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

    func clearOperationHistory() async throws {
        try mutate { snapshot in
            snapshot.plans.removeAll()
            snapshot.records.removeAll()
        }
    }

    func clearSuggestionCache() async throws {
        try mutate { snapshot in
            snapshot.suggestions.removeAll()
            snapshot.decisions.removeAll()
        }
    }

    func resetAll() async throws {
        try mutate { $0 = RepositorySnapshot() }
    }
}
