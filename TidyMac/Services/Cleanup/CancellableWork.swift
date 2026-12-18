import Foundation

/// 线程安全的「已取消」标志：外层任务取消时置位，磁盘遍历每走一步查一次。
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// 在后台线程跑一段同步的磁盘工作，并且让外层任务的取消真的传进去。
///
/// 裸的 `await Task.detached { … Task.isCancelled … }.value` 不行：分离任务不是外层任务的子任务，
/// 外层取消后里面的 `Task.isCancelled` 永远是 false，遍历会一直走到底。
/// 这里用 `withTaskCancellationHandler` 把取消转给分离任务，并给 `body` 一个线程安全的 `isCancelled`
/// （`DispatchQueue.concurrentPerform` 的工作线程里 `Task.isCancelled` 也读不到，所以不用它）。
/// 取消后 `body` 返回的是不完整的结果：调用者要自己查 `Task.isCancelled`，丢掉它，别当成最终结果。
func runCancellable<T: Sendable>(
    priority: TaskPriority = .utility,
    _ body: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) -> T
) async -> T {
    let flag = CancelFlag()
    let work = Task.detached(priority: priority) {
        body { flag.isSet }
    }
    return await withTaskCancellationHandler {
        await work.value
    } onCancel: {
        flag.set()
        work.cancel()
    }
}

/// 量一个文件夹大小的函数：第二个参数是取消检查，遍历中途要查，取消后尽快返回（返回值此时不能当最终大小）。
typealias FolderSizer = @Sendable (URL, @Sendable () -> Bool) -> Int64
