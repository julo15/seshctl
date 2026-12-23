import Foundation

/// Launch arguments of a running process, as `ps` prints them (no quoting).
public enum ProcessLaunchArgs {
    /// The process's arguments, without the binary name. Nil when the
    /// process is gone or has none.
    public static func read(pid: Int) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", "\(pid)", "-o", "args="]
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Strip binary name (first component)
        let components = trimmed.split(separator: " ", maxSplits: 1)
        guard components.count > 1 else { return nil }
        let args = String(components[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        return args.isEmpty ? nil : args
    }
}
