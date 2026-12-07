import AppKit
import Darwin

struct InstallFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

func run(_ path: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw InstallFailure("\(path) 退出码 \(process.terminationStatus)") }
}

func waitFor(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    return condition()
}

private struct InstallTransaction: Codable {
    let identifier: String
    let previous: UInt64?
    let wasRunning: Bool
    var replacement: UInt64?
    var committed = false
}

private func inode(_ url: URL) throws -> UInt64? {
    var info = stat()
    if lstat(url.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFDIR else { throw InstallFailure("安装位置不是应用目录") }
        return UInt64(info.st_ino)
    }
    if errno == ENOENT { return nil }
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

func install(_ source: URL, at target: URL) throws {
    let fm = FileManager.default
    guard source.resolvingSymlinksInPath() != target.resolvingSymlinksInPath(),
          target.pathExtension == "app", let sourceBundle = Bundle(url: source),
          let identifier = sourceBundle.bundleIdentifier, sourceBundle.executableURL != nil else {
        throw InstallFailure("应用包或安装位置无效")
    }
    let parent = target.deletingLastPathComponent()
    let fd = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw InstallFailure("无法访问安装目录") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw InstallFailure("另一项安装正在进行") }
    let staging = parent.appendingPathComponent(".\(target.lastPathComponent)-transaction")
    let staged = staging.appendingPathComponent(target.lastPathComponent)
    let journal = staging.appendingPathComponent("transaction.json")
    let installedPath = target.resolvingSymlinksInPath().standardizedFileURL.path
    func running() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == installedPath
        }
    }
    func stop() throws {
        for app in running() { kill(app.processIdentifier, SIGTERM) }
        guard waitFor(5, until: { running().isEmpty }) else { throw InstallFailure("应用未能正常退出") }
    }
    func publish(overwriting: Bool) throws {
        let flags = UInt32(overwriting ? RENAME_SWAP : RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, target.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    func launch() throws -> pid_t {
        try run("/usr/bin/open", ["-g", "-n", target.path])
        guard waitFor(8, until: { running().contains(where: \.isFinishedLaunching) }),
              let pid = running().first(where: \.isFinishedLaunching)?.processIdentifier else {
            throw InstallFailure("应用未能启动")
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1))
        guard running().contains(where: { $0.processIdentifier == pid }) else { throw InstallFailure("应用启动后退出") }
        return pid
    }
    func record(_ state: InstallTransaction) throws {
        try JSONEncoder().encode(state).write(to: journal, options: .atomic)
    }
    func recover(_ state: InstallTransaction) throws {
        guard state.identifier == identifier else { throw InstallFailure("安装事务属于其他应用") }
        let current = try inode(target)
        if let replacement = state.replacement, current == replacement {
            if !state.committed {
                try stop()
                if let previous = state.previous {
                    guard try inode(staged) == previous else { throw InstallFailure("备份不匹配，已保留安装事务") }
                    try publish(overwriting: true)
                } else { try fm.moveItem(at: target, to: staged) }
            }
        } else if current != state.previous { throw InstallFailure("安装位置已经改变，已保留备份") }
        if !state.committed, state.wasRunning, running().isEmpty { _ = try launch() }
        try fm.removeItem(at: staging)
    }
    if try inode(staging) != nil {
        if fm.fileExists(atPath: journal.path) {
            try recover(JSONDecoder().decode(InstallTransaction.self, from: Data(contentsOf: journal)))
        } else {
            guard try fm.contentsOfDirectory(atPath: staging.path).isEmpty else { throw InstallFailure("已有未识别的安装备份") }
            try fm.removeItem(at: staging)
        }
    }
    func cleanLegacyBackups() {
        let prefix = "." + target.lastPathComponent + "-"
        guard let entries = try? fm.contentsOfDirectory(atPath: parent.path) else { return }
        for name in entries where name.hasPrefix(prefix) {
            let suffix = String(name.dropFirst(prefix.count))
            guard UUID(uuidString: suffix)?.uuidString == suffix else { continue }
            let folder = parent.appendingPathComponent(name)
            let backup = folder.appendingPathComponent(target.lastPathComponent)
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700,
                  (try? fm.contentsOfDirectory(atPath: folder.path)) == [target.lastPathComponent],
                  (try? inode(backup)) != nil, Bundle(url: backup)?.bundleIdentifier == identifier,
                  (try? run("/usr/bin/codesign", ["--verify", "--deep", "--strict", backup.path])) != nil else { continue }
            try? fm.removeItem(at: folder)
        }
    }
    let previous = try inode(target)
    if previous != nil, Bundle(url: target)?.bundleIdentifier != identifier { throw InstallFailure("安装位置已被其他项目占用") }
    var state = InstallTransaction(identifier: identifier, previous: previous, wasRunning: !running().isEmpty)
    try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
        try record(state)
        try run("/usr/bin/ditto", [source.path, staged.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
        state.replacement = try inode(staged)
        try record(state)
        try stop()
        try publish(overwriting: previous != nil)
        let pid = try launch()
        state.committed = true
        try record(state)
        try fm.removeItem(at: staging)
        cleanLegacyBackups()
        print("已安装并启动 \(target.path)（PID \(pid)）")
    } catch let failure {
        if fm.fileExists(atPath: staging.path) {
            do { try recover(state) }
            catch { throw InstallFailure("安装事务保存在 \(staging.path)。\(error.localizedDescription)") }
        }
        throw failure
    }
}

do {
    guard CommandLine.arguments.count == 3 else { throw InstallFailure("用法：install_app.swift 源应用 目标应用") }
    let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL }
    try install(urls[0], at: urls[1])
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
