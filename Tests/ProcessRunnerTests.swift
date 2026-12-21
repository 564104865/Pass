import XCTest
@testable import Pass

final class ProcessRunnerTests: XCTestCase {
    func testLargeOutputsAndExitStatus() {
        let result = ProcessRunner.run("/bin/sh", ["-c",
            "head -c 1048576 /dev/zero; head -c 1048576 /dev/zero >&2; exit 7"], timeout: 5)
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.out.utf8.count, 1048576)
        XCTAssertEqual(result.err.utf8.count, 1048576)
    }

    func testTimeoutAndLaunchFailure() {
        let start = Date()
        XCTAssertEqual(ProcessRunner.run("/bin/sleep", ["15"], timeout: 0.1).status, -2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(ProcessRunner.run("/missing-pass-test", []).status, -1)
    }
}

extension ProcessRunnerTests {
    func testDrainsBeyondCaptureLimit() {
        let result = ProcessRunner.run("/bin/sh", ["-c", "head -c 10000000 /dev/zero; echo drained >&2"])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.out.utf8.count, 8 * 1024 * 1024)
        XCTAssertEqual(result.err, "drained\n")
    }
}
