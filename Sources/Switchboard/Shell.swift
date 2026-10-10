import Foundation

struct CommandResult {
    var status: Int32
    var output: String
    var ok: Bool { status == 0 }
}

enum Shell {
    /// Runs an executable by absolute path and returns its output, giving up after `timeout`.
    @discardableResult
    static func run(_ executable: String, _ args: [String], timeout: TimeInterval = 10) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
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

    /// Single-quotes a string for POSIX shells (also valid in fish).
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }
}
