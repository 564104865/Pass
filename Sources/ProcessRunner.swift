import Foundation
import Darwin

enum ProcessRunner {
    // Unlinked files avoid pipe backpressure and don't wait for a child
    // inheriting stdout to close it after the parent process has exited.
    private static func capture() throws -> FileHandle {
        var path = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("pass.XXXXXX").path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard unlink(path) == 0 else { throw POSIXError(.EIO) }
        return handle
    }

    private static func read(_ file: FileHandle) throws -> String {
        try file.seek(toOffset: 0)
        let data = try file.read(upToCount: 8 * 1024 * 1024) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func run(_ path: String, _ args: [String], cwd: String? = nil,
                    timeout: TimeInterval = 30) -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        if let cwd, !cwd.isEmpty { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        do {
            let out = try capture(), err = try capture()
            defer { try? out.close(); try? err.close() }
            process.standardOutput = out
            process.standardError = err
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            if done.wait(timeout: .now() + timeout) == .timedOut {
                if process.isRunning { process.terminate() }
                if done.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = done.wait(timeout: .now() + 1)
                }
                return (-2, "", "timeout after \(timeout)s")
            }
            return (process.terminationStatus, try read(out), try read(err))
        } catch {
            return (-1, "", error.localizedDescription)
        }
    }
}
