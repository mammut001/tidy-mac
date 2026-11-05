import Foundation
import Testing
@testable import TidyMac

@Suite("保留、稍后与忽略的时间语义")
struct DecisionTimingTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeFile(
        id: UUID = UUID(),
        name: String = "invoice.pdf",
        firstSeenAt: Date,
        version: FileVersion
    ) -> FileRecord {
        FileRecord(
            id: id,
            grantID: UUID(),
            relativePath: name,
            displayName: name,
            version: version,
            contentTypeIdentifier: "com.adobe.pdf",
            byteCount: version.size,
            firstSeenAt: firstSeenAt,
            lastSeenAt: firstSeenAt,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
    }

    private func makeVersion(seed: UInt64 = 1) -> FileVersion {
        FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed),
            size: 100,
            modifiedAt: start,
            statusChangedAt: start
        )
    }

    // MARK: keep

    @Test("这次保留抑制当前版本 7 天，到期后重新评估")
    func keepSuppressesForSevenDays() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let version = makeVersion()
        let file = makeFile(firstSeenAt: start, version: version)
        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )

        #expect(composer.suppression(for: file, decisions: [decision]) == .keep)

        // 第 6 天仍被抑制。
        clock.advance(by: 6 * 86_400)
        #expect(composer.suppression(for: file, decisions: [decision]) == .keep)

        // 第 8 天到期，重新进入待检查队列。
        clock.advance(by: 2 * 86_400)
        #expect(composer.suppression(for: file, decisions: [decision]) == nil)
    }

    @Test("keep 只作用于原版本，文件改变后失效")
    func keepDoesNotSurviveVersionChange() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let version = makeVersion()
        let file = makeFile(firstSeenAt: start, version: version)
        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )

        var changed = version
        changed.size = 200
        changed.modifiedAt = start.addingTimeInterval(60)
        var changedFile = file
        changedFile.version = changed

        #expect(composer.suppression(for: changedFile, decisions: [decision]) == nil)
    }

    // MARK: snooze

    @Test("稍后提醒到期后回到待检查队列")
    func snoozeExpiresBackIntoQueue() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let version = makeVersion()
        let file = makeFile(firstSeenAt: start, version: version)
        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .snooze,
            expiresAt: start.addingTimeInterval(86_400),
            createdAt: start
        )

        #expect(composer.suppression(for: file, decisions: [decision]) == .snooze)
        clock.advance(by: 86_400 + 1)
        #expect(composer.suppression(for: file, decisions: [decision]) == nil)
    }

    // MARK: ignore

    @Test("始终忽略绑定文件身份，同名替换文件不继承")
    func ignoreIsBoundToIdentity() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let version = makeVersion(seed: 42)
        let fileID = UUID()
        let file = makeFile(id: fileID, firstSeenAt: start, version: version)

        let decision = UserDecision(
            fileID: fileID,
            fileVersion: version,
            kind: .ignore,
            expiresAt: nil,
            createdAt: start
        )

        // 同身份、不同版本：忽略仍然有效（ignore 绑定身份）。
        var newer = version
        newer.size = 999
        newer.modifiedAt = start.addingTimeInterval(100)
        var newerFile = file
        newerFile.version = newer
        #expect(composer.suppression(for: newerFile, decisions: [decision]) == .ignore)

        // 同名但身份不同：不继承。
        let replacement = makeVersion(seed: 43)
        var replacedFile = file
        replacedFile.version = replacement
        #expect(composer.suppression(for: replacedFile, decisions: [decision]) == nil)
    }

    // MARK: 缓冲期

    @Test("新文件 7 天缓冲期从 firstSeenAt 起算")
    func newFileBufferStartsAtFirstSeen() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let file = makeFile(firstSeenAt: start, version: makeVersion())

        #expect(!composer.isBeyondBuffer(file))
        clock.advance(by: 6 * 86_400)
        #expect(!composer.isBeyondBuffer(file))
        clock.advance(by: 2 * 86_400)
        #expect(composer.isBeyondBuffer(file))
    }

    // MARK: 合成

    @Test("建议必须匹配当前文件版本，失效建议不出现在列表中")
    func staleSuggestionIsHidden() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let grantID = UUID()
        let version = makeVersion()

        var file = makeFile(firstSeenAt: start, version: version)
        file.grantID = grantID

        let staleSuggestion = Suggestion(
            fileID: file.id,
            fileVersion: makeVersion(seed: 9),
            kind: .archive(categoryID: "receipts"),
            source: .rule,
            rationale: "旧建议",
            createdAt: start
        )

        let items = composer.compose(
            files: [file],
            suggestions: [staleSuggestion],
            decisions: [],
            grantID: grantID
        )
        #expect(items.isEmpty)
    }

    @Test("合成结果初始零选中，且按分组排序")
    func composedItemsAreUnselected() {
        let clock = MutableDateProvider(start)
        let composer = ReviewComposer(clock: clock)
        let grantID = UUID()
        let version = makeVersion()

        var reviewFile = makeFile(id: UUID(), name: "unknown.bin", firstSeenAt: start, version: version)
        reviewFile.grantID = grantID
        var archiveFile = makeFile(id: UUID(), name: "receipt.pdf", firstSeenAt: start, version: version)
        archiveFile.grantID = grantID

        let suggestions = [
            Suggestion(
                fileID: archiveFile.id,
                fileVersion: version,
                kind: .archive(categoryID: "receipts"),
                source: .rule,
                rationale: "规则",
                createdAt: start
            ),
            Suggestion(
                fileID: reviewFile.id,
                fileVersion: version,
                kind: .needsReview,
                source: .rule,
                rationale: "用途不明确",
                createdAt: start
            ),
        ]

        let items = composer.compose(
            files: [archiveFile, reviewFile],
            suggestions: suggestions,
            decisions: [],
            grantID: grantID
        )

        #expect(items.count == 2)
        #expect(items.allSatisfy { !$0.isSelected })
        // needsReview 排在 archive 之前。
        #expect(items.first?.suggestion.kind == .needsReview)
    }
}
