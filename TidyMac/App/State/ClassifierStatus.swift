import Foundation

// MARK: - 分类器状态

enum ClassifierStatus: Equatable, Sendable {
    case disabled
    case unavailable(reason: String)
    case available
}
