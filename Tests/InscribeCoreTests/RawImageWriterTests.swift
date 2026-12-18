import CryptoKit
import Foundation
import Testing

@testable import InscribeCore

@Suite("Raw image writer")
struct RawImageWriterTests {
    /// Small chunks so multi-chunk paths run on small fixtures.
    let writer = RawImageWriter(chunkSize: 4096)

    @discardableResult
    func write(
        _ image: Data, device: MemoryDevice, blockSize: UInt64 = 512, capacity: UInt64? = nil,
        verify: Bool = true, cancel: CancellationFlag = CancellationFlag(), source: MemorySource? = nil,
        progress: ((WriteProgress) -> Void)? = nil
    ) throws(WriteError) -> SHA256Digest {
        try writer.write(
            source: source ?? MemorySource(image), imageSize: UInt64(image.count), to: device,
            blockSize: blockSize, capacity: capacity ?? UInt64(device.storage.count),
            verify: verify, cancel: cancel, progress: progress ?? { _ in }
        )
    }

    @Test(
        "Padded length rounds up to whole blocks",
        arguments: [
            (0, 512, 0), (1, 512, 512), (511, 512, 512), (512, 512, 512), (513, 512, 1024),
            (4095, 4096, 4096), (4097, 4096, 8192), (10, 0, 10),
        ] as [(UInt64, UInt64, UInt64)])
    func padded(_ size: UInt64, _ block: UInt64, _ expected: UInt64) {
        #expect(RawImageWriter.paddedLength(size, blockSize: block) == expected)
    }

    @Test(
        "Writes exactly the image, pads the last block with zeros, leaves the rest alone",
        arguments: [
            1, 100, 511, 512, 513, 4095, 4096, 4097, 8192, 12_345, 65_536,
        ])
    func exactBytes(_ size: Int) throws {
        let image = patternData(size)
        let device = MemoryDevice(capacity: 128 * 1024)
        let digest = try write(image, device: device)

        #expect(device.bytes(0..<size) == image)
        let padded = Int(RawImageWriter.paddedLength(UInt64(size), blockSize: 512))
        #expect(device.bytes(size..<padded) == Data(count: padded - size))
        #expect(device.bytes(padded..<padded + 512) == Data(repeating: 0xEE, count: 512))
        #expect(digest == SHA256.hash(data: image))
    }

    @Test("Every write is block-aligned and a whole number of blocks", arguments: [512, 4096] as [UInt64])
    func alignment(_ block: UInt64) throws {
        let image = patternData(50_001)
        let device = MemoryDevice(capacity: 128 * 1024)
        try write(image, device: device, blockSize: block)
        #expect(!device.writes.isEmpty)
        for w in device.writes {
            #expect(w.offset % block == 0)
            #expect(UInt64(w.count) % block == 0)
        }
    }

    @Test("Verification reads whole blocks only")
    func verifyReadsBlocks() throws {
        let device = MemoryDevice(capacity: 64 * 1024)
        try write(patternData(10_001), device: device, blockSize: 4096)
        #expect(!device.reads.isEmpty)
        for r in device.reads {
            #expect(r.offset % 4096 == 0)
            #expect(r.count % 4096 == 0)
        }
    }

    @Test("Chunk size is rounded to whole blocks", arguments: [1, 1000, 5000, 4096 * 3 + 1])
    func oddChunk(_ chunk: Int) throws {
        let w = RawImageWriter(chunkSize: chunk)
        let image = patternData(30_000)
        let device = MemoryDevice(capacity: 64 * 1024)
        try w.write(
            source: MemorySource(image), imageSize: UInt64(image.count), to: device,
            blockSize: 4096, capacity: 64 * 1024, verify: true, cancel: CancellationFlag()
        ) { _ in }
        #expect(device.bytes(0..<30_000) == image)
        for write in device.writes { #expect(write.offset % 4096 == 0 && write.count % 4096 == 0) }
    }

    @Test("Short writes are continued")
    func shortWrites() throws {
        let image = patternData(20_000)
        let device = MemoryDevice(capacity: 32 * 1024)
        device.maxWritePerCall = 512
        try write(image, device: device)
        #expect(device.bytes(0..<20_000) == image)
    }

    @Test("Short reads from the image and the device are continued")
    func shortReads() throws {
        let image = patternData(20_000)
        let source = MemorySource(image)
        source.maxReadPerCall = 333
        let device = MemoryDevice(capacity: 32 * 1024)
        device.maxReadPerCall = 512
        try write(image, device: device, source: source)
        #expect(device.bytes(0..<20_000) == image)
    }

    @Test("Interrupted system calls are retried")
    func eintr() throws {
        let image = patternData(10_000)
        let source = MemorySource(image)
        source.interruptNextRead = true
        let device = MemoryDevice(capacity: 16 * 1024)
        device.interruptNextWrite = true
        device.interruptNextRead = true
        try write(image, device: device, source: source)
        #expect(device.bytes(0..<10_000) == image)
    }

    @Test("Refuses an image larger than the device before writing anything")
    func tooLarge() {
        let device = MemoryDevice(capacity: 4096)
        #expect(throws: WriteError.imageTooLarge(image: 4097, capacity: 4096)) {
            try write(patternData(4097), device: device)
        }
        #expect(device.writes.isEmpty)
    }

    @Test("An image that only fits without padding is refused")
    func paddingOverflow() {
        let device = MemoryDevice(capacity: 8192)
        #expect(throws: WriteError.imageTooLarge(image: 8000, capacity: 8000)) {
            try write(patternData(8000), device: device, blockSize: 4096, capacity: 8000)
        }
    }

    @Test("An image exactly the size of the device fits")
    func exactFit() throws {
        let device = MemoryDevice(capacity: 8192)
        let image = patternData(8192)
        try write(image, device: device)
        #expect(device.bytes(0..<8192) == image)
    }

    @Test("Rejects impossible block sizes", arguments: [0, 3, 1000, 4097, 2 << 20] as [UInt64])
    func badBlockSize(_ block: UInt64) {
        let device = MemoryDevice(capacity: 8192)
        #expect(throws: WriteError.invalidBlockSize(block)) {
            try write(patternData(100), device: device, blockSize: block)
        }
        #expect(device.writes.isEmpty)
    }

    @Test("Device write errors stop the write and report the offset")
    func writeError() {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.failWrite = (8192, EIO)
        #expect(throws: WriteError.deviceWriteFailed(errno: EIO, offset: 8192)) {
            try write(patternData(20_000), device: device)
        }
        #expect(device.writes.allSatisfy { $0.offset < 8192 })
    }

    @Test("A device that accepts nothing is an error, not an endless loop")
    func zeroWrite() {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.zeroWriteAt = 4096
        #expect(throws: WriteError.deviceWroteNothing(offset: 4096)) {
            try write(patternData(20_000), device: device)
        }
    }

    @Test("Image read errors are reported")
    func imageReadError() {
        let source = MemorySource(patternData(20_000))
        source.failAt = (12_288, EIO)
        let device = MemoryDevice(capacity: 32 * 1024)
        #expect(throws: WriteError.imageReadFailed(errno: EIO, offset: 12_288)) {
            try write(patternData(20_000), device: device, source: source)
        }
    }

    @Test("An image that shrinks during the write is detected")
    func imageShrinks() {
        let device = MemoryDevice(capacity: 32 * 1024)
        let source = MemorySource(patternData(10_000))
        #expect(throws: WriteError.imageChanged(expected: 20_000, actual: 10_000)) {
            try writer.write(
                source: source, imageSize: 20_000, to: device, blockSize: 512, capacity: 32 * 1024,
                verify: false, cancel: CancellationFlag()
            ) { _ in }
        }
    }

    @Test("An image that grows during the write is detected")
    func imageGrows() {
        let device = MemoryDevice(capacity: 32 * 1024)
        let image = patternData(10_000)
        let source = MemorySource(image)
        source.growBy = Data([1])
        #expect(throws: WriteError.imageChanged(expected: 10_000, actual: 10_001)) {
            try write(image, device: device, source: source)
        }
    }

    @Test("Verification catches a single flipped byte")
    func corruption() {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.corruptReadAt = 9_999
        #expect(throws: WriteError.verificationFailed) {
            try write(patternData(20_000), device: device)
        }
    }

    @Test("Corruption in the padding doesn't fail verification")
    func corruptionInPadding() throws {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.corruptReadAt = 10_100  // beyond the 10,000-byte image, inside its last block
        try write(patternData(10_000), device: device)
    }

    @Test("Without verification, nothing is read back")
    func noVerify() throws {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.corruptReadAt = 0
        try write(patternData(20_000), device: device, verify: false)
        #expect(device.reads.isEmpty)
    }

    @Test("Device read errors during verification are reported")
    func verifyReadError() {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.failRead = (4096, EIO)
        #expect(throws: WriteError.deviceReadFailed(errno: EIO, offset: 4096)) {
            try write(patternData(20_000), device: device)
        }
    }

    @Test("A device that ends early during verification is reported")
    func verifyEOF() {
        let device = MemoryDevice(capacity: 32 * 1024)
        device.endReadAt = 8192
        #expect(throws: WriteError.deviceEndedEarly(offset: 8192)) {
            try write(patternData(20_000), device: device)
        }
    }

    @Test("Flushes the device after writing")
    func sync() throws {
        let device = MemoryDevice(capacity: 32 * 1024)
        try write(patternData(1000), device: device)
        #expect(device.syncCount == 1)
    }

    @Test("Cancelling before starting writes nothing")
    func cancelBefore() {
        let flag = CancellationFlag()
        flag.cancel()
        let device = MemoryDevice(capacity: 32 * 1024)
        #expect(throws: WriteError.cancelled) { try write(patternData(20_000), device: device, cancel: flag) }
        #expect(device.writes.isEmpty)
    }

    @Test("Cancelling mid-write stops at the next chunk")
    func cancelDuring() {
        let flag = CancellationFlag()
        let device = MemoryDevice(capacity: 64 * 1024)
        device.onWrite = { offset in if offset >= 8192 { flag.cancel() } }
        #expect(throws: WriteError.cancelled) { try write(patternData(40_000), device: device, cancel: flag) }
        #expect(device.writes.count == 3)
    }

    @Test("Cancelling during verification stops verifying")
    func cancelVerify() {
        let flag = CancellationFlag()
        let device = MemoryDevice(capacity: 64 * 1024)
        #expect(throws: WriteError.cancelled) {
            try write(patternData(40_000), device: device, cancel: flag) { p in
                if p.phase == .verifying, p.completed >= 8192 { flag.cancel() }
            }
        }
        #expect(device.reads.count < 10)
    }

    @Test("Progress is monotonic, starts at zero and ends at the image size, for both phases")
    func progress() throws {
        var events: [WriteProgress] = []
        let device = MemoryDevice(capacity: 64 * 1024)
        try write(patternData(30_000), device: device) { events.append($0) }

        for phase in [WritePhase.writing, .verifying] {
            let values = events.filter { $0.phase == phase }
            #expect(values.first?.completed == 0)
            #expect(values.last?.completed == 30_000)
            #expect(values.allSatisfy { $0.total == 30_000 })
            #expect(zip(values, values.dropFirst()).allSatisfy { $0.completed <= $1.completed })
        }
        let firstVerify = try #require(events.firstIndex { $0.phase == .verifying })
        #expect(events[..<firstVerify].allSatisfy { $0.phase == .writing })
    }

    @Test("Progress fraction is clamped and safe for zero totals")
    func fraction() {
        #expect(WriteProgress(phase: .writing, completed: 0, total: 0).fraction == 0)
        #expect(WriteProgress(phase: .writing, completed: 50, total: 100).fraction == 0.5)
        #expect(WriteProgress(phase: .writing, completed: 150, total: 100).fraction == 1)
    }

    @Test("Writes a multi-megabyte image through a real file descriptor with the default chunk size")
    func realFile() throws {
        let dir = TempDir()
        let image = patternData(9 * 1024 * 1024 + 123)
        let imageURL = dir.file("big.img", image)
        let deviceURL = dir.file("device", Data(count: 16 * 1024 * 1024))
        let source = FileDescriptor(open(imageURL.path, O_RDONLY))
        let device = FileDescriptor(open(deviceURL.path, O_RDWR))
        let digest = try RawImageWriter().write(
            source: source, imageSize: UInt64(image.count), to: device, blockSize: 4096,
            capacity: 16 * 1024 * 1024, verify: true, cancel: CancellationFlag()
        ) { _ in }
        source.close()
        device.close()
        let written = try Data(contentsOf: deviceURL)
        #expect(written.prefix(image.count) == image)
        #expect(digest == SHA256.hash(data: image))
    }

    @Test("FileDescriptor closes once and reports it")
    func descriptorClose() {
        let fd = FileDescriptor(open("/dev/null", O_RDONLY))
        #expect(!fd.closed)
        fd.close()
        fd.close()
        #expect(fd.closed)
    }

    @Test("CancellationFlag is shared across threads")
    func flag() async {
        let flag = CancellationFlag()
        #expect(!flag.isCancelled)
        await Task.detached { flag.cancel() }.value
        #expect(flag.isCancelled)
    }
}
