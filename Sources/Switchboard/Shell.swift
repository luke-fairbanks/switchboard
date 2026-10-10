import Foundation

struct CommandResult {
    var status: Int32
    var output: String
    var ok: Bool { status == 0 }
}

enum Shell {
    /// PATH as the user's login shell sees it, so tmux, claude and codex resolve the same way
    /// they do in Terminal even when the app starts from Finder. Starts from the fast
    /// non-interactive login PATH; `refineInBackground()` adds anything set in ~/.zshrc.
    static var path: String {
        pathLock.lock(); defer { pathLock.unlock() }
        if let resolved = resolvedPath { return resolved }
        let fast = resolvePath(interactive: false)
        resolvedPath = fast
        return fast
    }
    private static var resolvedPath: String?
    private static let pathLock = NSLock()

    static func refineInBackground() {
        DispatchQueue.global(qos: .utility).async {
            let full = resolvePath(interactive: true)
            let current = path
            var seen = Set<String>()
            let merged = (full.split(separator: ":") + current.split(separator: ":"))
                .map(String.init).filter { seen.insert($0).inserted }.joined(separator: ":")
            pathLock.lock(); resolvedPath = merged; pathLock.unlock()
        }
    }

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        // Never let tmux think the app itself is running inside a pane.
        env.removeValue(forKey: "TMUX")
        env.removeValue(forKey: "TMUX_PANE")
        return env
    }

    @discardableResult
    static func run(_ executable: String, _ args: [String], timeout: TimeInterval = 10, mergeStderr: Bool = false) -> CommandResult {
        let url: URL
        var arguments = args
        if executable.hasPrefix("/") {
            url = URL(fileURLWithPath: executable)
        } else {
            url = URL(fileURLWithPath: "/usr/bin/env")
            arguments = [executable] + args
        }
        return runRaw(url, arguments, environment: environment, timeout: timeout, mergeStderr: mergeStderr)
    }

    static func which(_ name: String) -> String? {
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Single-quotes a string for POSIX shells (also valid in fish).
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func loginShell() -> String {
        if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell {
            let s = String(cString: sh)
            if !s.isEmpty { return s }
        }
        return "/bin/zsh"
    }

    private static func runRaw(_ url: URL, _ args: [String], environment: [String: String]?, timeout: TimeInterval, mergeStderr: Bool) -> CommandResult {
        let process = Process()
        process.executableURL = url
        process.arguments = args
        if let environment { process.environment = environment }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = mergeStderr ? out : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return CommandResult(status: -1, output: error.localizedDescription)
        }

        let box = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            box.data = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return CommandResult(status: -2, output: "")
        }
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus, output: String(decoding: box.data, as: UTF8.self))
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }

    private static func resolvePath(interactive: Bool) -> String {
        let home = NSHomeDirectory()
        var parts: [String] = []
        let marker = "__SWITCHBOARD__"
        let result = runRaw(URL(fileURLWithPath: loginShell()),
                            [interactive ? "-ilc" : "-lc", "printf '\(marker)%s\(marker)' \"$PATH\""],
                            environment: nil, timeout: interactive ? 8 : 3, mergeStderr: false)
        if let start = result.output.range(of: marker),
           let end = result.output.range(of: marker, range: start.upperBound..<result.output.endIndex) {
            parts = result.output[start.upperBound..<end.lowerBound].split(separator: ":").map(String.init)
        }
        let fallbacks = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.bun/bin",
                         "\(home)/.cargo/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return (parts + fallbacks).filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }
}
