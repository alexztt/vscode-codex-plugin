import Foundation
import Darwin

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw BridgeFailure(message) }
}

@main
struct StateTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codex-state-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("state.json").path
        let store = try StateStore(path: path)
        let owner = ProcessIdentity.current(pid: getpid())!
        let deadOwner = ProcessIdentity(pid: owner.pid, startTime: "previous-process")
        let original = WindowFrame(x: -1200, y: -200, width: 800, height: 600)
        let saved = SavedWindow(target: owner, windowID: 42, frame: original, minimized: true,
                                hidden: false, owner: owner, ownerMarker: "first")

        try expect(owner.isAlive, "必须识别当前进程")
        try expect(!deadOwner.isAlive, "PID 相同但启动时间不同不能视为存活所有者")
        let claimed = saved.claimed(marker: "second", owner: deadOwner)
        try expect(claimed.frame == original && claimed.minimized, "交接必须保留原始位置和状态")
        try expect(claimed.owns(marker: "second", owner: deadOwner), "交接必须更新所有者")
        try expect(!claimed.owns(marker: "first", owner: owner), "旧窗口不得继续管理目标")

        let frame = WindowFrame(x: 100, y: 100, width: 900, height: 700)
        try expect(frame.matches(WindowFrame(x: 101, y: 99, width: 901, height: 700)), "允许窗口坐标取整")
        try expect(!frame.matches(WindowFrame(x: 100, y: 100, width: 1000, height: 700)), "尺寸不匹配不能视为已显示")
        try expect(WindowOrder.isAbove(target: 2, host: 1, ordered: [2, 1]), "目标在宿主前方才已显示")
        try expect(!WindowOrder.isAbove(target: 2, host: 1, ordered: [1, 2]), "位于宿主后方不能视为已显示")
        try expect(!WindowOrder.isAbove(target: 2, host: 1, ordered: [2]), "缺少宿主信息不能确认显示")
        try expect(BridgeAction.decide(visible: true, hostActive: true, targetActive: false,
                                      ownsWindow: false, frame: frame) == .follow, "前台 VS Code 可接管")
        try expect(BridgeAction.decide(visible: true, hostActive: false, targetActive: true,
                                      ownsWindow: true, frame: frame) == .follow, "操作 Codex 时保持当前窗口")
        try expect(BridgeAction.decide(visible: true, hostActive: false, targetActive: true,
                                      ownsWindow: false, frame: frame) == .idle, "非所有者不得抢占 Codex")
        try expect(BridgeAction.decide(visible: false, hostActive: true, targetActive: false,
                                      ownsWindow: true, frame: frame) == .hide, "离开标签后隐藏")
        try expect(BridgeAction.decide(visible: true, hostActive: true, targetActive: false,
                                      ownsWindow: true, frame: nil) == .hide, "编辑区不可用时不覆盖其他内容")

        _ = try store.withLock {
            try store.write(saved)
            let actual = try store.read()!
            try expect(actual.frame == original && actual.windowID == 42, "原子保存应保留目标和位置")
            let secondStore = try StateStore(path: path)
            let acquired = try secondStore.withLock { true }
            try expect(acquired == nil, "另一个助手不能同时取得文件锁")
        }
        let reacquired = try store.withLock { true }
        try expect(reacquired == true, "释放后其他助手可继续取得锁")

        var restored = false
        do {
            try store.restore(marker: nil, owner: nil) { _ in restored = true }
            throw BridgeFailure("显式恢复不得干扰存活的所有者")
        } catch let error as BridgeFailure {
            try expect(error.description.contains("另一个 VS Code"), "必须解释所有者冲突")
        }
        try expect(!restored && FileManager.default.fileExists(atPath: path), "恢复冲突必须保留记录")
        try store.restore(marker: "other", owner: deadOwner) { _ in restored = true }
        try expect(!restored, "关闭非当前标签不能恢复目标")

        do {
            try store.restore(marker: "first", owner: owner) { _ in throw BridgeFailure("模拟恢复失败") }
        } catch {}
        try expect(FileManager.default.fileExists(atPath: path), "恢复失败必须保留记录")
        try store.write(claimed)
        try store.restore(marker: "other", owner: owner) { state in
            try expect(state.frame == original, "所有者崩溃后仍保留原始位置")
            restored = true
        }
        try expect(restored && !FileManager.default.fileExists(atPath: path), "崩溃后成功恢复应清除记录")

        try Data("invalid json".utf8).write(to: URL(fileURLWithPath: path))
        do {
            _ = try store.read()
            throw BridgeFailure("损坏状态必须明确报错")
        } catch is DecodingError {}
        try expect(FileManager.default.fileExists(atPath: path), "不能删除损坏的恢复记录")
        print("原生状态测试全部通过")
    }
}
