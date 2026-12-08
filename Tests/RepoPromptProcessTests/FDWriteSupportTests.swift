import Darwin
import Foundation
@testable import RepoPromptProcess
import XCTest

final class FDWriteSupportTests: XCTestCase {
    func testZeroByteBrokenPipeDoesNotInvokeFirstPositiveWriteCallback() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        let readFD = fds[0]
        let writeFD = fds[1]
        defer { close(writeFD) }
        XCTAssertTrue(FDWriteSupport.configureNoSigPipe(fd: writeFD))
        // Close read end before any bytes are written -> immediate zero-byte EPIPE.
        close(readFD)

        var callbackCount = 0
        XCTAssertThrowsError(
            try FDWriteSupport.writeAll(Data("hello\n".utf8), to: writeFD) {
                callbackCount += 1
            }
        ) { error in
            guard case FDWriteError.brokenPipe = error else {
                return XCTFail("Expected brokenPipe, got \(error)")
            }
        }
        XCTAssertEqual(callbackCount, 0, "Zero-byte EPIPE must not fire onFirstPositiveWrite")
    }

    func testPartialWriteBeforeBrokenPipeInvokesFirstPositiveWriteCallbackOnce() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        let readFD = fds[0]
        let writeFD = fds[1]
        defer { close(writeFD) }
        XCTAssertTrue(FDWriteSupport.configureNoSigPipe(fd: writeFD))

        // First 64 KiB chunk fills the kernel pipe buffer and returns > 0 immediately, firing
        // onFirstPositiveWrite once. When the reader consumes 1 byte and closes readFD, the
        // subsequent chunk fails with EPIPE.
        let payload = Data(repeating: 0x41, count: 256 * 1024)
        let reader = DispatchQueue(label: "fd-write-partial-test")
        reader.async {
            var byte: UInt8 = 0
            _ = Darwin.read(readFD, &byte, 1)
            close(readFD)
        }

        var callbackCount = 0
        XCTAssertThrowsError(
            try FDWriteSupport.writeAll(payload, to: writeFD) {
                callbackCount += 1
            }
        ) { error in
            guard case FDWriteError.brokenPipe = error else {
                return XCTFail("Expected brokenPipe after partial write, got \(error)")
            }
        }
        XCTAssertEqual(callbackCount, 1, "Partial write before EPIPE must fire onFirstPositiveWrite exactly once")
    }
}
