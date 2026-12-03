import Foundation
import Observation

/// 「模拟器」的状态。读设备信息要个人文件夹的授权；删除交给终端里的 `xcrun simctl`。
@MainActor
@Observable
final class SimulatorsModel {
    private(set) var devices: [SimulatorDevice] = []
    private(set) var testClones: SimulatorTestClones = .empty
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let scanner: SimulatorScanner

    init(access: any DevRootAccessing, scanner: SimulatorScanner = SimulatorScanner()) {
        self.access = access
        self.scanner = scanner
    }

    var hasAccess: Bool { access.hasHomeAccess }
    var totalSize: Int64 { devices.reduce(0) { $0 + $1.size } + testClones.size }

    /// 默认就能放心删的：两周没用过的设备、残留文件夹、测试副本（没在跑测试时）。
    func preselectedSize(now: Date = Date()) -> Int64 {
        devices.filter { $0.isPreselected(now: now) }.reduce(0) { $0 + $1.size }
            + (testClones.anyBooted ? 0 : testClones.size)
    }

    func scan() async {
        guard !isScanning, let home = access.beginHome() else { return }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let result = await Task.detached(priority: .userInitiated) {
            (scanner.scan(home: home.url), scanner.testClones(home: home.url))
        }.value
        home.end()
        devices = result.0
        testClones = result.1
        scannedAt = Date()
    }
}
