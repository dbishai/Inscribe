import CFDPass
import Foundation
import Testing

@testable import InscribeCore

@Suite("Descriptor passing and authopen")
struct AuthopenOpenerTests {
    let dir = TempDir()

    func socketPair() -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (fds[0], fds[1])
    }

    @Test("A descriptor sent over a socket refers to the same file")
    func roundTrip() throws {
        let (a, b) = socketPair()
        defer {
            close(a)
            close(b)
        }
        let url = dir.file("shared", Data("before".utf8))
        let original = open(url.path, O_RDWR)
        #expect(cfdpass_send(a, original) == 0)
        close(original)

        let received = cfdpass_receive(b)
        try #require(received >= 0)
        let message = Data("after!".utf8)
        _ = message.withUnsafeBytes { pwrite(received, $0.baseAddress, 6, 0) }
        close(received)
        #expect(try Data(contentsOf: url) == message)
    }

    @Test("Receiving fails cleanly when the peer closes without sending")
    func peerClosed() {
        let (a, b) = socketPair()
        close(a)
        defer { close(b) }
        #expect(cfdpass_receive(b) == -1)
        #expect(errno == ENOMSG)
    }

    @Test("Receiving fails when the peer sends bytes but no descriptor")
    func noRights() {
        let (a, b) = socketPair()
        defer {
            close(a)
            close(b)
        }
        _ = "x".withCString { write(a, $0, 1) }
        #expect(cfdpass_receive(b) == -1)
        #expect(errno == ENOMSG)
    }

    @Test("Sending on a closed socket fails")
    func sendClosed() {
        let (a, b) = socketPair()
        close(b)
        defer { close(a) }
        signal(SIGPIPE, SIG_IGN)
        #expect(cfdpass_send(a, 0) == -1)
    }

    @Test("Arguments keep the path as one argument and never use a shell")
    func arguments() {
        #expect(
            AuthopenOpener.arguments(path: "/dev/rdisk4", externalAuthorization: true)
                == ["-stdoutpipe", "-extauth", "-o", String(O_RDWR), "/dev/rdisk4"])
        #expect(
            AuthopenOpener.arguments(path: "/dev/rdisk4", externalAuthorization: false)
                == ["-stdoutpipe", "-o", String(O_RDWR), "/dev/rdisk4"])
        let odd = "/tmp/a b; rm -rf ~"
        #expect(AuthopenOpener.arguments(path: odd, externalAuthorization: false).last == odd)
    }

    @Test("The authorization right names the exact device")
    func rightName() {
        #expect(AuthopenOpener.rightName(for: "/dev/rdisk4") == "sys.openfile.readwrite./dev/rdisk4")
    }

    @Test("The system authopen exists and is setuid root")
    func systemAuthopen() throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: AuthopenOpener.systemExecutable)
        #expect(attributes[.ownerAccountID] as? Int == 0)
        let mode = try #require(attributes[.posixPermissions] as? Int)
        #expect(mode & 0o4000 != 0)
    }

    @Test("The real authopen hands back a read/write descriptor for a file the user owns")
    func realAuthopen() throws {
        let url = dir.file("target.bin", Data(repeating: 0, count: 1024))
        let opener = AuthopenOpener(authorization: .delegated)
        let descriptor = try opener.openReadWrite(url.path, prompt: "unused")
        defer { descriptor.close() }

        let payload = Data("written through authopen".utf8)
        let n = payload.withUnsafeBytes { descriptor.write(from: $0.baseAddress!, count: payload.count, at: 0) }
        #expect(n == payload.count)
        descriptor.close()
        #expect(try Data(contentsOf: url).prefix(payload.count) == payload)
    }

    @Test("The real authopen refuses a path that doesn't exist, without hanging")
    func realAuthopenMissing() {
        let opener = AuthopenOpener(authorization: .delegated)
        let path = dir.url.appendingPathComponent("missing").path
        #expect {
            try opener.openReadWrite(path, prompt: "unused")
        } throws: { error in
            guard case .noDescriptor(let status, _) = error as? DeviceOpenError else { return false }
            return status != 0
        }
    }

    @Test("A helper that exits without sending reports its status and message")
    func helperFails() {
        let opener = AuthopenOpener(executable: "/bin/sh", authorization: .delegated)
        #expect(throws: DeviceOpenError.noDescriptor(exitStatus: 7, message: "denied")) {
            // sh receives the authopen arguments; -c runs the first one as a script.
            try AuthopenOpener.receiveDescriptor(
                executable: opener.executable, arguments: ["-c", "echo denied >&2; exit 7"], stdin: nil
            )
        }
    }

    @Test("A helper that can't be launched is reported")
    func helperMissing() {
        let opener = AuthopenOpener(executable: "/nonexistent/authopen", authorization: .delegated)
        #expect {
            try opener.openReadWrite("/dev/null", prompt: "unused")
        } throws: { error in
            if case .launchFailed = error as? DeviceOpenError { return true }
            return false
        }
    }

    @Test("Stdin is delivered to the helper and closed")
    func stdinDelivered() {
        // `cat` copies stdin to stderr and exits when stdin closes; no descriptor is sent.
        #expect(throws: DeviceOpenError.noDescriptor(exitStatus: 0, message: "token")) {
            try AuthopenOpener.receiveDescriptor(
                executable: "/bin/sh", arguments: ["-c", "cat >&2"], stdin: Data("token".utf8)
            )
        }
    }

    @Test("Our socket is not leaked into the helper")
    func noLeakedDescriptors() throws {
        // If the parent's end leaked, `lsof` in the child would list two sockets.
        #expect {
            try AuthopenOpener.receiveDescriptor(
                executable: "/bin/sh",
                arguments: ["-c", "n=$(lsof -p $$ -a -U 2>/dev/null | tail -n +2 | wc -l | tr -d ' '); echo $n >&2"],
                stdin: nil
            )
        } throws: { error in
            guard case .noDescriptor(_, let message) = error as? DeviceOpenError else { return false }
            return message == "1"
        }
    }

    @Test("Every open error has a message")
    func messages() {
        let errors: [DeviceOpenError] = [
            .cancelledByUser, .notAuthorized(status: -60005), .launchFailed("x"),
            .noDescriptor(exitStatus: 1, message: ""), .noDescriptor(exitStatus: 1, message: "busy"),
        ]
        for error in errors { #expect(error.errorDescription?.isEmpty == false) }
    }
}
