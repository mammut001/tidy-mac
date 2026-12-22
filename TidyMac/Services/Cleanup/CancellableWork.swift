import Foundation

/// 线程安全的「已取消」标志：外层任务取消时置位，磁盘遍历每走一步查一次。
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    private var task: Task<Void, Never>?
    func set() {
        let pending = lock.withLock { () -> Task<Void, Never>? in value = true; return task }
        pending?.cancel()
    }
    /// 登记要跟着取消的分离任务；登记时已经取消了就立刻取消它。
    func attach(_ work: Task<Void, Never>) {
        let alreadySet = lock.withLock { () -> Bool in task = work; return value }
        if alreadySet { work.cancel() }
    }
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
    return await withTaskCancellationHandler {
        // 不 `await work.value`：从主线程等分离任务会把它提级，`priority` 就白设了（见 runDetached）。
        // 让分离任务自己恢复 continuation；取消仍然通过 flag 和 `work.cancel()` 传进去。
        await withCheckedContinuation { continuation in
            let work = Task.detached(priority: priority) {
                continuation.resume(returning: body { flag.isSet })
            }
            flag.attach(work)
        }
    } onCancel: {
        flag.set()
    }
}

/// 在分离任务里按 `priority` 跑一段重 I/O 工作，等它结束。
///
/// 不用 `await Task.detached { }.value`：从高优先级任务（主线程、用户发起）等一个低优先级任务时，
/// 运行时会把被等的任务「提级」，`.utility` 就白设了，磁盘 I/O 档位也跟着升回去。
/// 这里改成让分离任务自己恢复一个 continuation，等待方没有在等任务本身，就不会触发提级。
func runDetached<T: Sendable>(priority: TaskPriority, _ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Task.detached(priority: priority) {
            continuation.resume(returning: body())
        }
    }
}

/// 量一个文件夹大小的函数：第二个参数是取消检查，遍历中途要查，取消后尽快返回（返回值此时不能当最终大小）。
typealias FolderSizer = @Sendable (URL, @Sendable () -> Bool) -> Int64
/// 一次遍历同时量出整个文件夹和里面几个子文件夹（相对路径）的大小。
typealias DeviceSizer = @Sendable (URL, [String], @Sendable () -> Bool) -> (total: Int64, perPrefix: [Int64])


/// 一个扫描同一时间只跑一次，而且「被取消的那次」不会让后来的请求白白返回。
///
/// 页面切换会取消上一页的 `.task`，被取消的扫描要等磁盘遍历收尾才真正结束；
/// 这时新打开的页面调 `scan()`，如果看到「正在扫」就直接返回，而被取消的那次又把结果丢掉，
/// 这一页就一直是空的。所以：正在跑时先等它结束；它是被取消、结果被丢掉的，就轮到自己扫；它正常完成了就不用再扫。
@MainActor
final class ScanGate {
    private var running = false
    private var lastDiscarded = false
    /// 已经开始过的扫描数：`requireFresh` 的调用者据此判断「我请求之后才开始的那次」跑完了没有。
    private var starts = 0
    /// 最近一次正常跑完（没被丢掉）的扫描是第几次。
    private var completed = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// true：拿到了名额，调用者去扫，扫完必须调 `finish`。false：别人已经扫完了，或者自己也被取消了，什么都不用做。
    ///
    /// `requireFresh`：调用者刚改了这次扫描要看的东西（刚授权了一个位置、刚在终端里删过东西）。
    /// 正在跑的那次扫描是在改动之前开始的，看不到新位置、还会列出已经删掉的东西，不能拿它当结果：
    /// 等它结束，再自己扫一次。已经是「我请求之后才开始」的扫描正常跑完了，就不用再扫
    /// （几个这样的请求可以共用同一次扫描）。
    func acquire(requireFresh: Bool = false) async -> Bool {
        // 请求这一刻已经开始的扫描数：只有编号大于它的扫描才是在我的请求之后开始的。
        let floor = starts
        while running {
            await withCheckedContinuation { waiters.append($0) }
            if Task.isCancelled { return false }
            guard !lastDiscarded else { continue }   // 它被取消了，结果不算：接着等或自己扫
            if !requireFresh { return false }        // 正常跑完的那次就是我要的
            // 只认「请求之后才开始、而且已经跑完」的那次，几个人可以共用它；刚开始还没跑完的要接着等，它可能被取消。
            if completed > floor { return false }
        }
        running = true
        starts += 1
        return true
    }

    /// `discarded`：这次被取消、结果没有发布。
    func finish(discarded: Bool) {
        running = false
        lastDiscarded = discarded
        // 同一时间只有一次在跑，所以刚结束的就是第 starts 次。
        if !discarded { completed = starts }
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
