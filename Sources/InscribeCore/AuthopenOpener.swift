import CFDPass
import Foundation
import Security

public enum DeviceOpenError: Error, Equatable, Sendable, LocalizedError {
    case cancelledByUser
    case notAuthorized(status: Int32)
    case launchFailed(String)
    case noDescriptor(exitStatus: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .cancelledByUser: "Writing was canceled."
        case .notAuthorized: "Inscribe wasn’t given permission to write to the drive."
        case .launchFailed(let why): "macOS couldn’t open the drive. \(why)"
        case .noDescriptor(_, let message):
            message.isEmpty ? "macOS couldn’t open the drive." : "macOS couldn’t open the drive: \(message)"
        }
    }
}

/// Opens a device for writing. The production implementation uses `authopen`.
public protocol DeviceOpening: Sendable {
    /// Opens `path` read/write. `prompt` explains to the person why access is needed.
    func openReadWrite(_ path: String, prompt: String) throws -> FileDescriptor
}

/// How `authopen` gets its authorization.
public enum AuthopenAuthorization: Sendable {
    /// Inscribe asks first, so the dialog names Inscribe and shows `prompt`. Production.
    case preauthorize
    /// `authopen` asks by itself, or not at all when the person may already open the path.
    case delegated
}

/// Opens paths with Apple's `/usr/libexec/authopen` and receives the descriptor over a
/// socket (`-stdoutpipe`). Inscribe itself never runs as root and has no helper.
public struct AuthopenOpener: DeviceOpening {
    public static let systemExecutable = "/usr/libexec/authopen"

    public var executable: String
    public var authorization: AuthopenAuthorization

    public init(
        executable: String = AuthopenOpener.systemExecutable, authorization: AuthopenAuthorization = .preauthorize
    ) {
        self.executable = executable
        self.authorization = authorization
    }

    /// The arguments passed to `authopen`. The path is a single argv entry, never parsed by a shell.
    public static func arguments(path: String, externalAuthorization: Bool) -> [String] {
        var args = ["-stdoutpipe"]
        if externalAuthorization { args.append("-extauth") }
        args += ["-o", String(O_RDWR), path]
        return args
    }

    public static func rightName(for path: String) -> String { "sys.openfile.readwrite.\(path)" }

    public func openReadWrite(_ path: String, prompt: String) throws -> FileDescriptor {
        var externalForm: Data?
        var authRef: AuthorizationRef?
        defer { if let authRef { AuthorizationFree(authRef, []) } }

        if authorization == .preauthorize {
            authRef = try Self.authorize(right: Self.rightName(for: path), prompt: prompt)
            var form = AuthorizationExternalForm()
            let status = AuthorizationMakeExternalForm(authRef!, &form)
            guard status == errAuthorizationSuccess else { throw DeviceOpenError.notAuthorized(status: status) }
            externalForm = withUnsafeBytes(of: &form) { Data($0) }
        }
        return try Self.receiveDescriptor(
            executable: executable,
            arguments: Self.arguments(path: path, externalAuthorization: externalForm != nil),
            stdin: externalForm
        )
    }

    /// Runs `executable`, which must send one descriptor over its stdout socket.
    static func receiveDescriptor(executable: String, arguments: [String], stdin: Data?) throws -> FileDescriptor {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw DeviceOpenError.launchFailed(String(cString: strerror(errno)))
        }
        let ours = sockets[0]
        let theirs = sockets[1]
        _ = fcntl(ours, F_SETFD, FD_CLOEXEC)
        defer { close(ours) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle(fileDescriptor: theirs, closeOnDealloc: false)
        let errPipe = Pipe()
        process.standardError = errPipe
        let inPipe = Pipe()
        process.standardInput = inPipe

        do {
            try process.run()
        } catch {
            close(theirs)
            throw DeviceOpenError.launchFailed(error.localizedDescription)
        }
        // Only the child may hold the other end, so a child that exits without sending
        // a descriptor ends our receive with end-of-file instead of hanging.
        close(theirs)

        if let stdin { try? inPipe.fileHandleForWriting.write(contentsOf: stdin) }
        try? inPipe.fileHandleForWriting.close()

        let received = cfdpass_receive(ours)
        let message = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()

        guard received >= 0 else {
            throw DeviceOpenError.noDescriptor(exitStatus: process.terminationStatus, message: message)
        }
        _ = fcntl(received, F_SETFD, FD_CLOEXEC)
        return FileDescriptor(received)
    }

    /// Asks the person for the right to open the device, with Inscribe's name and a
    /// prompt that says which drive will be erased.
    static func authorize(right: String, prompt: String) throws -> AuthorizationRef {
        var ref: AuthorizationRef?
        var status = AuthorizationCreate(nil, nil, [], &ref)
        guard status == errAuthorizationSuccess, let ref else { throw DeviceOpenError.notAuthorized(status: status) }

        status = right.withCString { rightName in
            kAuthorizationEnvironmentPrompt.withCString { promptKey in
                prompt.withCString { promptText in
                    var rightItem = AuthorizationItem(name: rightName, valueLength: 0, value: nil, flags: 0)
                    var promptItem = AuthorizationItem(
                        name: promptKey,
                        valueLength: strlen(promptText),
                        value: UnsafeMutableRawPointer(mutating: promptText),
                        flags: 0
                    )
                    return withUnsafeMutablePointer(to: &rightItem) { rightPointer in
                        withUnsafeMutablePointer(to: &promptItem) { promptPointer in
                            var rights = AuthorizationRights(count: 1, items: rightPointer)
                            var environment = AuthorizationEnvironment(count: 1, items: promptPointer)
                            return AuthorizationCopyRights(
                                ref, &rights, &environment,
                                [.interactionAllowed, .extendRights, .preAuthorize], nil
                            )
                        }
                    }
                }
            }
        }
        guard status == errAuthorizationSuccess else {
            AuthorizationFree(ref, [])
            throw status == errAuthorizationCanceled
                ? DeviceOpenError.cancelledByUser
                : DeviceOpenError.notAuthorized(status: status)
        }
        return ref
    }
}
