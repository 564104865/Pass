import Foundation
import Darwin

enum ProcessRunner {
    static func run(_ path: String, _ args: [String], cwd: String? = nil,
                    timeout: TimeInterval = 30) -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        if let cwd, !cwd.isEmpty { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipes = [Pipe(), Pipe()]
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        defer { for pipe in pipes { try? pipe.fileHandleForReading.close() } }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return (-1, "", error.localizedDescription) }

        // Drain both pipes fairly, retaining only the first 8 MiB per stream.
        // A background descendant can inherit a pipe, so never wait for EOF alone.
        let deadline = DispatchTime.now() + timeout
        var descriptors = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor,
                                             events: Int16(POLLIN), revents: 0) }
        var buffer = [UInt8](repeating: 0, count: 65536)
        var output = [Data(), Data()]
        var readError = false
        var drainDeadline: DispatchTime?
        while true {
            if !process.isRunning && drainDeadline == nil { drainDeadline = .now() + 0.25 }
            if let end = drainDeadline, DispatchTime.now() >= end { break }
            if drainDeadline == nil && DispatchTime.now() >= deadline {
                if process.isRunning { process.terminate() }
                if done.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = done.wait(timeout: .now() + 1)
                }
                return (-2, "", "timeout after \(timeout)s")
            }
            let ready = poll(&descriptors, 2, drainDeadline == nil ? 20 : 0)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 { readError = true }
            if ready <= 0 && drainDeadline != nil { break }
            if ready <= 0 { continue }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                let count = Darwin.read(descriptors[i].fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 {
                    if count < 0 { readError = true }
                    descriptors[i].fd = -1
                    continue
                }
                let room = 8 * 1024 * 1024 - output[i].count
                output[i].append(contentsOf: buffer.prefix(min(count, room)))
            }
        }
        let err = String(decoding: output[1], as: UTF8.self)
        return (process.terminationStatus, String(decoding: output[0], as: UTF8.self),
                readError ? err + "\nOutput capture incomplete" : err)
    }
}
