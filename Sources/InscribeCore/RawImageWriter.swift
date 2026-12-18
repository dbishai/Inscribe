import CryptoKit
import Foundation
import Synchronization

/// A thread-safe cancel switch shared between the UI and the I/O thread.
public final class CancellationFlag: Sendable {
    private let state = Atomic<Bool>(false)
    public init() {}
    public func cancel() { state.store(true, ordering: .relaxed) }
    public var isCancelled: Bool { state.load(ordering: .relaxed) }
}

public enum WritePhase: Sendable, Equatable {
    /// Reading the image to compare it with an expected checksum, before the drive is touched.
    case hashing
    case writing
    case verifying
}

public struct WriteProgress: Sendable, Equatable {
    public var phase: WritePhase
    public var completed: UInt64
    public var total: UInt64

    public init(phase: WritePhase, completed: UInt64, total: UInt64) {
        self.phase = phase
        self.completed = completed
        self.total = total
    }

    public var fraction: Double { total == 0 ? 0 : min(1, Double(completed) / Double(total)) }
}

public enum WriteError: Error, Equatable, Sendable {
    case cancelled
    case invalidBlockSize(UInt64)
    case imageTooLarge(image: UInt64, capacity: UInt64)
    case imageReadFailed(errno: Int32, offset: UInt64)
    case imageChanged(expected: UInt64, actual: UInt64)
    case deviceWriteFailed(errno: Int32, offset: UInt64)
    case deviceWroteNothing(offset: UInt64)
    case deviceReadFailed(errno: Int32, offset: UInt64)
    case deviceEndedEarly(offset: UInt64)
    case verificationFailed
}

/// Copies an image onto a device byte for byte, then optionally reads it back.
///
/// Every write is a whole number of device blocks at a block-aligned offset, as raw
/// devices require; the final block is padded with zeros.
public struct RawImageWriter {
    public static let defaultChunkSize = 4 * 1024 * 1024

    public var chunkSize: Int

    public init(chunkSize: Int = RawImageWriter.defaultChunkSize) {
        self.chunkSize = chunkSize
    }

    /// The number of bytes written for an image of `size`: rounded up to a whole block.
    public static func paddedLength(_ size: UInt64, blockSize: UInt64) -> UInt64 {
        guard blockSize > 0 else { return size }
        let remainder = size % blockSize
        return remainder == 0 ? size : size + (blockSize - remainder)
    }

    /// Writes `imageSize` bytes from `source` to `device`, returning the image's SHA-256.
    @discardableResult
    public func write(
        source: PositionalReading,
        imageSize: UInt64,
        to device: PositionalReadWriting,
        blockSize: UInt64,
        capacity: UInt64,
        verify: Bool,
        cancel: CancellationFlag,
        progress: (WriteProgress) -> Void
    ) throws(WriteError) -> SHA256Digest {
        guard blockSize > 0, blockSize <= 1 << 20, blockSize & (blockSize - 1) == 0 else {
            throw .invalidBlockSize(blockSize)
        }
        let padded = Self.paddedLength(imageSize, blockSize: blockSize)
        guard padded <= capacity else { throw .imageTooLarge(image: imageSize, capacity: capacity) }

        let chunk = max(Int(blockSize), (chunkSize / Int(blockSize)) * Int(blockSize))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: Int(min(blockSize, 4096)))
        defer { buffer.deallocate() }

        var hasher = SHA256()
        var offset: UInt64 = 0
        progress(WriteProgress(phase: .writing, completed: 0, total: imageSize))

        while offset < imageSize {
            if cancel.isCancelled { throw .cancelled }
            let want = Int(min(UInt64(chunk), imageSize - offset))
            let got = try readFully(source, into: buffer, count: want, at: offset)
            guard got == want else { throw .imageChanged(expected: imageSize, actual: offset + UInt64(got)) }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: got))

            let length = Int(Self.paddedLength(UInt64(got), blockSize: blockSize))
            if length > got { (buffer + got).initializeMemory(as: UInt8.self, repeating: 0, count: length - got) }
            try writeFully(device, from: buffer, count: length, at: offset)

            offset += UInt64(got)
            progress(WriteProgress(phase: .writing, completed: offset, total: imageSize))
        }

        // An image that grew while being copied is not the image that was confirmed.
        var probe: UInt8 = 0
        if source.read(into: &probe, count: 1, at: imageSize) > 0 {
            throw .imageChanged(expected: imageSize, actual: imageSize + 1)
        }

        _ = device.synchronize()
        let digest = hasher.finalize()

        if verify {
            try verifyDevice(
                device, imageSize: imageSize, expected: digest, chunk: chunk,
                blockSize: blockSize, buffer: buffer, cancel: cancel, progress: progress)
        }
        return digest
    }

    /// Reads the whole image and returns its SHA-256. Used to check it against an
    /// expected checksum before anything is erased.
    public func digest(
        of source: PositionalReading, imageSize: UInt64, cancel: CancellationFlag,
        progress: (WriteProgress) -> Void
    ) throws(WriteError) -> SHA256Digest {
        let chunk = max(1, chunkSize)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        var offset: UInt64 = 0
        progress(WriteProgress(phase: .hashing, completed: 0, total: imageSize))
        while offset < imageSize {
            if cancel.isCancelled { throw .cancelled }
            let want = Int(min(UInt64(chunk), imageSize - offset))
            let got = try readFully(source, into: buffer, count: want, at: offset)
            guard got == want else { throw .imageChanged(expected: imageSize, actual: offset + UInt64(got)) }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: got))
            offset += UInt64(got)
            progress(WriteProgress(phase: .hashing, completed: offset, total: imageSize))
        }
        return hasher.finalize()
    }

    private func verifyDevice(
        _ device: PositionalReadWriting, imageSize: UInt64, expected: SHA256Digest, chunk: Int,
        blockSize: UInt64, buffer: UnsafeMutableRawPointer, cancel: CancellationFlag,
        progress: (WriteProgress) -> Void
    ) throws(WriteError) {
        var hasher = SHA256()
        var offset: UInt64 = 0
        progress(WriteProgress(phase: .verifying, completed: 0, total: imageSize))
        while offset < imageSize {
            if cancel.isCancelled { throw .cancelled }
            let useful = Int(min(UInt64(chunk), imageSize - offset))
            // Raw devices only read whole blocks.
            let length = Int(Self.paddedLength(UInt64(useful), blockSize: blockSize))
            var done = 0
            while done < length {
                let n = device.read(into: buffer + done, count: length - done, at: offset + UInt64(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw .deviceReadFailed(errno: errno, offset: offset + UInt64(done))
                }
                if n == 0 { throw .deviceEndedEarly(offset: offset + UInt64(done)) }
                done += n
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: useful))
            offset += UInt64(useful)
            progress(WriteProgress(phase: .verifying, completed: offset, total: imageSize))
        }
        guard hasher.finalize() == expected else { throw .verificationFailed }
    }

    private func readFully(
        _ source: PositionalReading, into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64
    ) throws(WriteError) -> Int {
        var done = 0
        while done < count {
            let n = source.read(into: buffer + done, count: count - done, at: offset + UInt64(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw .imageReadFailed(errno: errno, offset: offset + UInt64(done))
            }
            if n == 0 { break }
            done += n
        }
        return done
    }

    private func writeFully(
        _ device: PositionalReadWriting, from buffer: UnsafeRawPointer, count: Int, at offset: UInt64
    ) throws(WriteError) {
        var done = 0
        while done < count {
            let n = device.write(from: buffer + done, count: count - done, at: offset + UInt64(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw .deviceWriteFailed(errno: errno, offset: offset + UInt64(done))
            }
            if n == 0 { throw .deviceWroteNothing(offset: offset + UInt64(done)) }
            done += n
        }
    }
}
