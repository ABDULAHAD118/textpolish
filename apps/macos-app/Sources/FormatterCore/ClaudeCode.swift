import Foundation

/// Runs the user's own installed, signed-in command-line tool for one reply, so usage counts against their plan.
/// Sign-in happens only in that tool. Never read, store or ask for its credentials here.
enum ClaudeCode {
    static let models = ["haiku", "sonnet", "opus"]

    /// Apps opened from Finder do not get the shell's PATH.
    static func find() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // shortcut: standard install locations only, add a path setting if someone installs it elsewhere (nvm).
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// No tools, MCP servers, user settings or saved session: text in, text out.
    static func arguments(model: String, system: String) -> [String] {
        ["-p", "--model", model, "--effort", "low", "--system-prompt", system, "--tools", "", "--restricted",
         "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence", "--output-format", "json"]
    }

    @Sendable static func run(_ arguments: [String], input: String, timeout: Double) async throws -> Data {
        guard let tool = find() else {
            throw AIError("claude_code_missing", "Claude Code is not installed. Install it from claude.com/claude-code, then run in Terminal: claude auth login")
        }
        let job = Job()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try job.run(tool, arguments, input: input, timeout: timeout) })
                }
            }
        } onCancel: {
            job.stop(.cancelled)
        }
    }

    private final class Job: @unchecked Sendable {
        enum Stop { case cancelled, timedOut }
        private let process = Process()
        private let lock = NSLock()
        private var stopped: Stop?

        func stop(_ reason: Stop) {
            lock.withLock {
                if stopped == nil { stopped = reason }
                if process.isRunning { process.terminate() }
            }
        }

        func run(_ tool: URL, _ arguments: [String], input: String, timeout: Double) throws -> Data {
            let stdin = Pipe(), stdout = Pipe()
            process.executableURL = tool
            process.arguments = arguments
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            var env = ProcessInfo.processInfo.environment
            // The tool prefers these over the plan sign-in, which would bill API usage instead.
            env["ANTHROPIC_API_KEY"] = nil
            env["ANTHROPIC_AUTH_TOKEN"] = nil
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            process.environment = env
            // If the tool exits early, the write must fail instead of killing this app with SIGPIPE.
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

            try lock.withLock {
                if stopped != nil { throw AIError("cancelled", "Formatting cancelled.") }
                do { try process.run() } catch {
                    throw AIError("claude_code_failed", "Claude Code could not start. Your draft was not changed.")
                }
            }
            let timer = DispatchWorkItem { [weak self] in self?.stop(.timedOut) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            defer { timer.cancel() }

            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
            let data = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()

            switch lock.withLock({ stopped }) {
            case .cancelled: throw AIError("cancelled", "Formatting cancelled.")
            case .timedOut: throw AIError("timeout", "The AI took too long. Try again, or raise the timeout in Settings.")
            case nil: return data
            }
        }
    }

    static func parse(_ data: Data, model: String) throws -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let text = json["result"] as? String else {
            throw AIError("invalid_response", "Claude Code returned an unexpected response. Your draft was not changed. Try updating it: claude update")
        }
        if json["is_error"] as? Bool == true {
            let status = json["api_error_status"] as? Int
            if status == 401 || text.range(of: #"(?i)authenticat|not logged in|/login"#, options: .regularExpression) != nil {
                throw AIError("auth", "Claude Code is not signed in. Run in Terminal: claude auth login")
            }
            if status == 404 { throw AIError("model_missing", "Claude Code does not offer model \"\(model)\". Pick another in Settings.") }
            if status == 429 { throw AIError("rate_limited", "Your Claude plan limit was reached. \(text.prefix(200))") }
            throw AIError("claude_code_failed", "Claude Code returned an error: \(text.prefix(200))")
        }
        switch json["stop_reason"] as? String {
        case "refusal": throw AIError("refused", "Claude declined this message. Your draft was not changed.")
        case "max_tokens": throw AIError("truncated", "The AI response was cut off. Your draft was not changed.")
        default: return text
        }
    }
}
