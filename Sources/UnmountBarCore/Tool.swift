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
        do { try p.run() } catch { return (-1, "\(error)") }
        // Read to the end while it runs (a full pipe would stop it), then
        // collect its status; off the main thread, which never waits.
        return await withCheckedContinuation { (continuation: CheckedContinuation<(status: Int32, output: String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                if let stdin, let input {
                    stdin.fileHandleForWriting.write(input)
                    try? stdin.fileHandleForWriting.close()
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                continuation.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
