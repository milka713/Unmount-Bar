import Foundation

/// Runs a command-line tool of the system off the main thread.
public enum Tool {
    /// The tool's exit status and what it printed (standard output and
    /// error together). `input` goes to its standard input and nowhere
    /// else: a secret passed this way never shows in the process list.
    public static func run(_ tool: String, _ arguments: [String], input: Data? = nil) async -> (status: Int32, output: String) {
        let p = Process()
        let output = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = output
        p.standardError = output
        let stdin = input.map { _ in Pipe() }
        p.standardInput = stdin ?? FileHandle.nullDevice
        // Done when it has exited and all it printed is read. The exit is
        // told by the termination handler: `waitUntilExit` off the main
        // thread can miss it and wait forever.
        let done = DispatchGroup()
        done.enter()
        done.enter()
        p.terminationHandler = { _ in done.leave() }
        do { try p.run() } catch { return (-1, "\(error)") }
        return await withCheckedContinuation { (continuation: CheckedContinuation<(status: Int32, output: String), Never>) in
            let printed = Printed()
            // Read to the end while it runs: a full pipe would stop it.
            DispatchQueue.global(qos: .userInitiated).async {
                if let stdin, let input {
                    stdin.fileHandleForWriting.write(input)
                    try? stdin.fileHandleForWriting.close()
                }
                printed.data = output.fileHandleForReading.readDataToEndOfFile()
                done.leave()
            }
            done.notify(queue: .global(qos: .userInitiated)) {
                continuation.resume(returning: (p.terminationStatus, String(decoding: printed.data, as: UTF8.self)))
            }
        }
    }

    /// What the tool printed, handed from the reading queue to the end.
    private final class Printed: @unchecked Sendable {
        var data = Data()
    }
}
