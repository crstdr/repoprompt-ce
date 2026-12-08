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

        // First 64 KiB chunk fits in the kernel pipe buffer and returns > 0 synchronously,
        // firing onFirstPositiveWrite once. Closing readFD synchronously inside that callback
        // guarantees the subsequent chunk fails deterministically with EPIPE.
        let payload = Data(repeating: 0x41, count: 256 * 1024)
        var callbackCount = 0
        var readClosed = false
        defer {
            if !readClosed { close(readFD) }
        }
        XCTAssertThrowsError(
            try FDWriteSupport.writeAll(payload, to: writeFD) {
                callbackCount += 1
                if !readClosed {
                    close(readFD)
                    readClosed = true
                }
            }
        ) { error in
            guard case FDWriteError.brokenPipe = error else {
                return XCTFail("Expected brokenPipe after partial write, got \(error)")
            }
        }
        XCTAssertEqual(callbackCount, 1, "Partial write before EPIPE must fire onFirstPositiveWrite exactly once")
    }
}
