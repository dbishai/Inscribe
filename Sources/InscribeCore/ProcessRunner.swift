import Foundation

public struct CommandResult: Sendable, Equatable {
    public var status: Int32
    public var stdout: Data

    public init(status: Int32, stdout: Data = Data()) {
        self.status = status
        self.stdout = stdout
    }
}

public protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String]) throws -> CommandResult
}

/// Runs a program directly (never through a shell) and collects its standard output.
///
/// This blocks the calling thread until the program exits, so call it only from code that
/// runs on its own queue (`DriveScanner`, `WriteCoordinator`), never from the main actor or
/// Swift's cooperative thread pool.
public struct ProcessRunner: CommandRunning {
    public init() {}

    public func run(_ executable: String, _ arguments: [String]) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        // Nothing reads diagnostics, and discarding them means there is only one pipe to
        // drain: no second reader that could be starved, and no way for a chatty child to
        // fill an unread pipe and stall.
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus, stdout: output)
    }
}
