import Foundation
import Darwin

struct BridgeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct ProcessIdentity: Codable, Equatable {
    let pid: Int32
    let startTime: String

    static func current(pid: Int32) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessIdentity(pid: pid, startTime: "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)")
    }

    var isAlive: Bool {
        if let current = Self.current(pid: pid) { return current == self }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}

struct WindowFrame: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var isUsable: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width >= 100 && height >= 100
    }

    func matches(_ other: WindowFrame) -> Bool {
        abs(x - other.x) < 2 && abs(y - other.y) < 2 &&
        abs(width - other.width) < 2 && abs(height - other.height) < 2
    }
}

enum WindowOrder {
    static func isAbove(target: UInt32, host: UInt32, ordered: [UInt32]) -> Bool {
        guard let targetIndex = ordered.firstIndex(of: target), let hostIndex = ordered.firstIndex(of: host) else { return false }
        return targetIndex < hostIndex
    }
}

struct SavedWindow: Codable {
    let target: ProcessIdentity
    let windowID: UInt32
    let frame: WindowFrame
    let minimized: Bool
    let hidden: Bool
    var owner: ProcessIdentity
    var ownerMarker: String

    func claimed(marker: String, owner: ProcessIdentity) -> SavedWindow {
        var result = self
        result.owner = owner
        result.ownerMarker = marker
        return result
    }

    func owns(marker: String, owner: ProcessIdentity) -> Bool {
        ownerMarker == marker && self.owner == owner
    }
}

enum BridgeAction {
    case follow, hide, idle

    static func decide(visible: Bool, hostActive: Bool, targetActive: Bool,
                       ownsWindow: Bool, frame: WindowFrame?) -> BridgeAction {
        if visible && (hostActive || (ownsWindow && targetActive)) && frame?.isUsable == true { return .follow }
        return ownsWindow ? .hide : .idle
    }
}

final class StateStore {
    private let url: URL
    private let lockDescriptor: Int32

    init(path: String) throws {
        url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        lockDescriptor = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard lockDescriptor >= 0 else { throw BridgeFailure("无法打开 macOS 窗口恢复锁。") }
    }

    deinit { close(lockDescriptor) }

    func withLock<T>(wait: Bool = false, _ operation: () throws -> T) throws -> T? {
        let deadline = Date().addingTimeInterval(wait ? 3 : 0)
        while flock(lockDescriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw BridgeFailure("无法取得窗口恢复锁。") }
            if Date() >= deadline { return nil }
            usleep(50_000)
        }
        defer { flock(lockDescriptor, LOCK_UN) }
        return try operation()
    }

    func read() throws -> SavedWindow? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(SavedWindow.self, from: Data(contentsOf: url))
    }

    func write(_ state: SavedWindow) throws {
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        guard chmod(url.path, S_IRUSR | S_IWUSR) == 0 else { throw BridgeFailure("无法设置窗口恢复记录的权限。") }
    }

    func restore(marker: String?, owner: ProcessIdentity?, _ operation: (SavedWindow) throws -> Void) throws {
        guard let saved = try read() else { return }
        if let marker = marker, let owner = owner {
            if !saved.owns(marker: marker, owner: owner) && saved.owner.isAlive { return }
        } else if saved.owner.isAlive {
            throw BridgeFailure("Codex 仍由另一个 VS Code 窗口管理，请先关闭其 Codex 标签。")
        }
        try operation(saved)
        try FileManager.default.removeItem(at: url)
    }
}
