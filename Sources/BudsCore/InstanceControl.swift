import Darwin
import Foundation
import IOBluetooth

/// Shared single-instance lock, Unix control socket, and handoff helpers used by
/// the headless watcher and the pure AppKit UI process.
public enum InstanceControl {
    public static let bundleIdentifier = "build.robin.RedmiBudsBar"

    public static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    public static var lockPath: String {
        cacheDirectory.appendingPathComponent("instance.lock").path
    }

    public static var socketPath: String {
        cacheDirectory.appendingPathComponent("control.sock").path
    }

    /// Matches a Bluetooth device against supported earbud models or previously verified MAC addresses.
    public static func deviceModel(_ device: IOBluetoothDevice, defaults: UserDefaults = .standard) -> EarbudModel? {
        if let model = EarbudModel.matching(device.name ?? "") { return model }
        guard let address = device.addressString else { return nil }
        if address == defaults.string(forKey: "verifiedHuaweiBudsAddress") { return .huaweiFreeBudsSE4ANC }
        if address == defaults.string(forKey: "verifiedBudsAddress") { return .redmiBuds8Pro }
        return nil
    }

    /// Sends a command to a running Watcher or UI over `control.sock` and waits for `"ok\n"`.
    @discardableResult
    public static func sendCommand(_ command: String, path: String = socketPath) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: 500_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let cPath = path.utf8CString
        guard cPath.count <= maxLen else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                cPath.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    memcpy(dst, base, src.count)
                }
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return false }

        let line = command.hasSuffix("\n") ? command : command + "\n"
        let bytes = Array(line.utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == bytes.count else { return false }

        var ack = [UInt8](repeating: 0, count: 16)
        let n = read(fd, &ack, ack.count)
        guard n >= 2 else { return false }
        return String(decoding: ack[0..<n], as: UTF8.self).hasPrefix("ok")
    }

    /// Spawns a sibling executable in the same `Contents/MacOS/` directory (e.g. `RedmiBudsBarUI` or `RedmiBudsBarWatcher`).
    @discardableResult
    public static func spawnSibling(_ name: String, arguments: [String] = []) -> Bool {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return false }
        let target = dir.appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: target.path) else { return false }
        let process = Process()
        process.executableURL = target
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}

/// Holds an exclusive `flock` on `instance.lock` for the lifetime of the active process.
public final class InstanceLock {
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    /// Acquires the exclusive lock, optionally waiting briefly during a Watcher <-> UI handoff.
    public static func acquire(waitMilliseconds: Int = 0) -> InstanceLock? {
        try? FileManager.default.createDirectory(at: InstanceControl.cacheDirectory, withIntermediateDirectories: true)
        let path = InstanceControl.lockPath
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }

        let attempts = max(1, waitMilliseconds / 20)
        for attempt in 0..<attempts {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return InstanceLock(fd: fd)
            }
            if attempt + 1 < attempts {
                usleep(20_000)
            }
        }
        close(fd)
        return nil
    }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}

/// Non-blocking Unix domain socket listener receiving reopen/CLI commands (`show`, `enable-login`)
/// from the tiny C launcher without polling or timers.
public final class ControlSocketServer {
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private let socketPath: String

    public init?(path: String = InstanceControl.socketPath, onCommand: @escaping (String) -> Void) {
        self.socketPath = path
        try? FileManager.default.createDirectory(at: InstanceControl.cacheDirectory, withIntermediateDirectories: true)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let cPath = path.utf8CString
        guard cPath.count <= maxLen else {
            close(fd)
            return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                cPath.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    memcpy(dst, base, src.count)
                }
            }
        }

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            return nil
        }

        listenFD = fd
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        readSource.setEventHandler { [weak self] in
            guard let self, self.listenFD >= 0 else { return }
            while true {
                let client = accept(self.listenFD, nil, nil)
                if client < 0 { break }
                // Accepted sockets inherit O_NONBLOCK on macOS; switch to blocking with a short
                // timeout so a slightly delayed write from the launcher never hits EWOULDBLOCK.
                let flags = fcntl(client, F_GETFL)
                if flags >= 0 { _ = fcntl(client, F_SETFL, flags & ~O_NONBLOCK) }
                var tv = timeval(tv_sec: 0, tv_usec: 250_000)
                _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var data = [UInt8]()
                var buf = [UInt8](repeating: 0, count: 256)
                while data.count < 256 {
                    let count = read(client, &buf, min(buf.count, 256 - data.count))
                    if count <= 0 { break }
                    data.append(contentsOf: buf[0..<count])
                    if data.contains(10) { break } // newline-terminated command
                }
                let message = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !message.isEmpty {
                    let ack: [UInt8] = [0x6f, 0x6b, 0x0a] // "ok\n"
                    _ = ack.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                    close(client)
                    onCommand(message)
                } else {
                    close(client)
                }
            }
        }
        readSource.setCancelHandler { [fd] in
            close(fd)
        }
        readSource.resume()
        source = readSource
    }

    public func closeSocket() {
        if let source {
            source.cancel()
            self.source = nil
            listenFD = -1
        } else if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(socketPath)
    }

    deinit {
        closeSocket()
    }
}
