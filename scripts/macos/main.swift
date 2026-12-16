import Foundation
import Darwin
import AppKit

final class InputReader {
    private let lock = NSLock()
    private var messages: [[String: Any]] = []
    private var closed = false

    init() {
        DispatchQueue.global(qos: .utility).async { [self] in
            while let line = readLine() {
                guard let data = line.data(using: .utf8),
                      let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                lock.lock()
                messages.append(message)
                lock.unlock()
            }
            lock.lock()
            closed = true
            lock.unlock()
        }
    }

    func drain() -> (messages: [[String: Any]], closed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let result = (messages, closed)
        messages.removeAll()
        return result
    }
}

var interrupted: Int32 = 0
signal(SIGTERM) { _ in interrupted = 1 }
signal(SIGINT) { _ in interrupted = 1 }
signal(SIGPIPE, SIG_IGN)
var bridge: WindowBridge?
var exitCode: Int32 = 0
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
_ = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in }
do {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["CODEX_EMBED_STATE_PATH"], !path.isEmpty else {
        throw BridgeFailure("窗口助手缺少必要参数。")
    }
    let store = try StateStore(path: path)
    if environment["CODEX_EMBED_RECOVER"] == "1" {
        let result: Bool? = try store.withLock(wait: true) {
            try store.restore(marker: nil, owner: nil, restoreWindow)
            return true
        }
        if result == nil { throw BridgeFailure("Codex 窗口正在切换，请稍后重试恢复。") }
    } else {
        guard let marker = environment["CODEX_EMBED_MARKER"], !marker.isEmpty,
              let hostPID = environment["CODEX_EMBED_HOST_PID"].flatMap(Int32.init),
              let host = ProcessIdentity.current(pid: hostPID),
              let owner = ProcessIdentity.current(pid: getpid()) else {
            throw BridgeFailure("窗口助手缺少必要参数。")
        }
        bridge = try WindowBridge(marker: marker, owner: owner, store: store)
        let input = InputReader()
        var visible = true
        var running = true
        while running && interrupted == 0 && host.isAlive {
            let batch = input.drain()
            for message in batch.messages {
                if message["type"] as? String == "stop" { running = false }
                if message["type"] as? String == "visibility", let value = message["visible"] as? Bool { visible = value }
            }
            if !running || batch.closed { break }
            try bridge!.update(visible: visible)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
    }
} catch {
    bridgeEvent("error", String(describing: error))
    exitCode = 1
}
do { try bridge?.stop() } catch {
    bridgeEvent("error", String(describing: error))
    exitCode = 1
}
exit(exitCode)
