import AppKit
import WebKit

// MARK: Claude Plan — Doop's agent on the person's own Claude Code

// Doop's page runs its agent on a local Claude Code when it finds itself inside Doop's desktop shell. DoopBox plays
// that shell: it injects the same markers and answers the same `claude_*` commands, mirroring
// desktop/src-tauri/src/claude.rs in Doop's repo (keep the two in step when Doop updates). Claude Code runs with its
// own login; DoopBox never reads Claude credentials.

enum LocalClaude {
  /// Injected before any page script runs, like the official shell's initialization script. `__DOOP_DESKTOP__` turns
  /// on Doop's desktop UI (the canvas tab strip too). Its value isn't an official shell version, so version-gated
  /// extras (the inset traffic lights) stay off — DoopBox keeps the native title bar.
  static let bridgeScript = """
  (() => {
    window.__DOOP_DESKTOP__ = 'DoopBox \(Config.appVersion)';
    window.__DOOP_DESKTOP_PLATFORM__ = 'macos';
    window.__DOOP_CLAUDE_CLI__ = true;
    window.__DOOP_CLAUDE_INSTALL__ = true;
    window.__DOOP_CLAUDE_CHOOSE__ = true;
    const listeners = new Map();
    window.__doopboxEmit = (name, payload) =>
      (listeners.get(name) || []).forEach((cb) => { try { cb({ payload }) } catch (e) {} });
    // Tauri rejects with the message itself, which is what the page shows.
    const invoke = (command, args) => window.webkit.messageHandlers.doopbox
      .postMessage({ command, args: args || {} })
      .catch((e) => Promise.reject((e && e.message) || String(e)));
    window.__TAURI__ = {
      core: { invoke },
      event: {
        listen: (name, cb) => {
          listeners.set(name, [...(listeners.get(name) || []), cb]);
          return Promise.resolve(() => listeners.set(name, (listeners.get(name) || []).filter((x) => x !== cb)));
        },
      },
      opener: { openUrl: (url) => invoke('open_url', { url }) },
      // The page takes ⌘W for its canvas tabs; off a canvas it closes the window through this.
      window: { getCurrentWindow: () => ({ close: () => invoke('close_window') }) },
    };
  })();
  """

  /// The oldest Claude Code the runner drives: 2.1 speaks `auth status` and `-p` stream-json with the flags `run` passes.
  static let minVersion = [2, 1, 0]

  struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
  }

  static var directory: String {
    let dir = Config.path("claude")
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
  }

  // MARK: Finding Claude Code

  /// What the person's terminal sees: the `claude` its `command -v` names and the PATH it runs under. A Finder-launched
  /// app has a bare PATH, which misses the install people use and the `node` an npm install needs.
  struct ShellView { var claude: String?; var path: String? }

  private static let shellLock = NSLock()
  private static var cachedShell: ShellView?

  /// Asked once and kept (an interactive shell start runs the person's rc files); `fresh` — the Refresh button — asks again.
  static func shellView(fresh: Bool = false) -> ShellView {
    shellLock.lock(); defer { shellLock.unlock() }
    if fresh || cachedShell == nil { cachedShell = probeShell() }
    return cachedShell!
  }

  /// Runs `$SHELL -l -i -c probe` into a file (not a pipe: a start-up file that leaves a background process holding
  /// stdout would keep the read open) and reads the answer after a marker, since rc files print what they like.
  private static func probeShell() -> ShellView {
    guard let shell = ProcessInfo.processInfo.environment["SHELL"], shell.hasPrefix("/"),
          FileManager.default.isExecutableFile(atPath: shell) else { return ShellView() }
    let file = NSTemporaryDirectory() + "doopbox-shell-\(UUID().uuidString).txt"
    guard FileManager.default.createFile(atPath: file, contents: nil, attributes: [.posixPermissions: 0o600]),
          let out = FileHandle(forWritingAtPath: file) else { return ShellView() }
    defer { try? FileManager.default.removeItem(atPath: file) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: shell)
    p.arguments = ["-l", "-i", "-c",
                   "printf '\\n__DOOP_SHELL_BEGIN__\\n'; command -v claude; printf '\\n__DOOP_SHELL_PATH__%s\\n' \"$PATH\""]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return ShellView() }
    let deadline = Date().addingTimeInterval(5)
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.025) }
    if p.isRunning { p.terminate(); return ShellView() }
    try? out.close()
    guard let text = try? String(contentsOfFile: file, encoding: .utf8),
          let answer = text.components(separatedBy: "__DOOP_SHELL_BEGIN__").last else { return ShellView() }
    var view = ShellView()
    for line in answer.components(separatedBy: "\n") {
      if line.hasPrefix("__DOOP_SHELL_PATH__") {
        let path = String(line.dropFirst("__DOOP_SHELL_PATH__".count))
        view.path = path.isEmpty ? nil : path
      } else if view.claude == nil && view.path == nil {
        view.claude = commandTarget(line.trimmingCharacters(in: .whitespaces))
      }
    }
    return view
  }

  /// `command -v` prints a path, `alias claude=…`, or a bare name for a function. Only an absolute path, or an alias
  /// whose command is one, names a file to run; the alias's arguments are dropped.
  static func commandTarget(_ line: String) -> String? {
    var target = line
    if line.hasPrefix("alias "), let eq = line.firstIndex(of: "=") {
      guard let text = firstWord(String(line[line.index(after: eq)...])), let word = firstWord(text) else { return nil }
      target = word
    }
    let home = NSHomeDirectory()
    if target.hasPrefix("~/") { target = home + target.dropFirst(1) }
    if target.hasPrefix("$HOME/") { target = home + target.dropFirst(5) }
    return target.hasPrefix("/") ? target : nil
  }

  /// The first word of `text` as a POSIX shell reads it; nil for no word or an unterminated quote.
  private static func firstWord(_ text: String) -> String? {
    var word = ""
    var chars = text.drop { $0 == " " || $0 == "\t" }.makeIterator()
    while let c = chars.next() {
      switch c {
      case " ", "\t": return word.isEmpty ? nil : word
      case "'":
        while true { guard let n = chars.next() else { return nil }; if n == "'" { break }; word.append(n) }
      case "\"":
        while true {
          guard let n = chars.next() else { return nil }
          if n == "\"" { break }
          if n == "\\" {
            guard let e = chars.next() else { return nil }
            if "\"\\$`".contains(e) { word.append(e) } else { word += "\\\(e)" }
          } else { word.append(n) }
        }
      case "\\": guard let n = chars.next() else { return nil }; word.append(n)
      default: word.append(c)
      }
    }
    return word.isEmpty ? nil : word
  }

  struct Claude {
    let path: String
    let version: [Int]?
    let source: String  // chosen · shell · found
    let envPath: String?
    let chosenMissing: String?
  }

  static func supported(_ v: [Int]?) -> Bool { v.map { $0.lexicographicallyPrecedes(minVersion) == false } ?? false }
  static func versionText(_ v: [Int]) -> String { v.map(String.init).joined(separator: ".") }

  /// "2.1.281 (Claude Code)" → [2, 1, 281].
  static func versionOf(_ path: String, envPath: String?) -> [Int]? {
    var first: String?
    guard let ok = try? collect(command(path, ["--version"], envPath: envPath), timeout: 10, onLine: { line in
      if first == nil { first = line }
    }), ok, let word = first?.split(separator: " ").first else { return nil }
    let parts = word.split(separator: ".").compactMap { Int($0) }
    return parts.count == 3 ? parts : nil
  }

  /// The one picked in Settings, else the one the login shell runs (when new enough), else the newest install found.
  /// Probed every time, so an update made in place a moment ago counts.
  static func resolve(fresh: Bool = false) throws -> Claude {
    let shell = shellView(fresh: fresh)
    let fm = FileManager.default
    var chosenMissing: String?
    if let chosen = chosenCLI {
      if fm.isExecutableFile(atPath: chosen) {
        return Claude(path: chosen, version: versionOf(chosen, envPath: shell.path), source: "chosen",
                      envPath: shell.path, chosenMissing: nil)
      }
      chosenMissing = chosen
    }
    if let path = shell.claude, fm.isExecutableFile(atPath: path) {
      let version = versionOf(path, envPath: shell.path)
      if supported(version) {
        return Claude(path: path, version: version, source: "shell", envPath: shell.path, chosenMissing: chosenMissing)
      }
    }
    // Every place an install lands: the native installer, `claude migrate-installer`'s npm-local copy, both PATHs, Homebrew.
    let home = NSHomeDirectory()
    var candidates = [home + "/.local/bin/claude", home + "/.claude/local/claude"]
    for path in [shell.path, ProcessInfo.processInfo.environment["PATH"]].compactMap({ $0 }) {
      candidates += path.split(separator: ":").map { $0 + "/claude" }
    }
    candidates += ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    var seen = Set<String>()
    let found = candidates.filter {
      fm.isExecutableFile(atPath: $0) && seen.insert(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path).inserted
    }.map { ($0, versionOf($0, envPath: shell.path)) }
    guard let first = found.first else { throw Failure("Claude CLI not found. Install Claude Code, then refresh.") }
    let newest = found.filter { $0.1 != nil }.max { $0.1!.lexicographicallyPrecedes($1.1!) } ?? first
    return Claude(path: newest.0, version: newest.1, source: "found", envPath: shell.path, chosenMissing: chosenMissing)
  }

  /// A resolve that refuses a Claude Code below the floor; the page has already said what to do about it.
  static func supportedClaude() throws -> Claude {
    let claude = try resolve()
    guard supported(claude.version) else {
      let found = claude.version.map(versionText) ?? "an unknown version"
      throw Failure("Claude Code \(found) at \(claude.path) is older than the \(versionText(minVersion)) Doop needs. Run `claude update`, then Refresh.")
    }
    return claude
  }

  // MARK: Running it

  /// Stdin-less, API-key-free, under the login shell's PATH when known: every Claude Code process DoopBox starts.
  /// An explicit subscription mode must not accidentally spend an inherited API key.
  static func command(_ path: String, _ args: [String], envPath: String?, in dir: String? = nil) -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let dir = dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
    var env = ProcessInfo.processInfo.environment
    for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN",
                "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CONFIG_DIR", "CLAUDECODE"] {
      env.removeValue(forKey: key)
    }
    if let envPath = envPath { env["PATH"] = envPath }
    p.environment = env
    p.standardInput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    return p
  }

  /// A run in flight, so `claude_stop` (and quitting) can end it.
  final class Run {
    private let lock = NSLock()
    private var process: Process?
    private(set) var cancelled = false
    func attach(_ p: Process) { lock.lock(); process = p; let stop = cancelled; lock.unlock(); if stop { p.terminate() } }
    func cancel() { lock.lock(); cancelled = true; let p = process; lock.unlock(); if p?.isRunning == true { p?.terminate() } }
  }

  static let maxLine = 2_000_000

  /// Starts `p`, hands each stdout line to `onLine` and returns whether it exited 0. Stops it on cancel, timeout or a
  /// line over 2 MB. Blocks; call off the main thread.
  @discardableResult
  static func collect(_ p: Process, timeout: TimeInterval, run: Run? = nil, input: Data? = nil,
                      onLine: (String) -> Void) throws -> Bool {
    let out = Pipe()
    p.standardOutput = out
    let stdin = input.map { _ in Pipe() }
    if let stdin = stdin { p.standardInput = stdin }
    try p.run()
    run?.attach(p)
    var timedOut = false
    let timer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    defer { timer.cancel() }
    if let stdin = stdin, let input = input {
      stdin.fileHandleForWriting.write(input)
      try? stdin.fileHandleForWriting.close()
    }
    var buffer = Data()
    var tooLong = false
    let reader = out.fileHandleForReading
    while true {
      let chunk = reader.availableData
      if chunk.isEmpty { break }
      buffer.append(chunk)
      while let nl = buffer.firstIndex(of: 0x0A) {
        var line = buffer[buffer.startIndex..<nl]
        if line.last == 0x0D { line = line.dropLast() }
        onLine(String(decoding: line, as: UTF8.self))
        buffer = Data(buffer[(nl + 1)...])
      }
      if buffer.count > maxLine { tooLong = true; p.terminate(); break }
    }
    if !buffer.isEmpty && !tooLong { onLine(String(decoding: buffer, as: UTF8.self)) }
    p.waitUntilExit()
    if tooLong { throw Failure("Claude output exceeded the 2 MB line limit. The run was stopped; retry with a smaller tool result.") }
    if timedOut || run?.cancelled == true { throw Failure("Claude run stopped or timed out. Retry when ready.") }
    return p.terminationStatus == 0
  }

  // MARK: Saved choices (same files as the official shell keeps in its data folder)

  /// Doop account ids that agreed to run on this Mac's Claude Code.
  static var connections: Set<String> {
    get {
      guard let data = FileManager.default.contents(atPath: directory + "/connections.json"),
            let ids = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
      return Set(ids)
    }
    set {
      let data = try? JSONSerialization.data(withJSONObject: Array(newValue).sorted())
      FileManager.default.createFile(atPath: directory + "/connections.json", contents: data)
    }
  }

  /// The Claude Code picked in Settings; an unreadable file counts as no pick.
  static var chosenCLI: String? {
    get {
      guard let data = FileManager.default.contents(atPath: directory + "/cli.json"),
            let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
      return saved["path"] as? String
    }
    set {
      let file = directory + "/cli.json"
      guard let path = newValue else { try? FileManager.default.removeItem(atPath: file); return }
      // Written beside the file, then moved over it, so a crash mid-write keeps the previous pick.
      let staged = file + ".tmp"
      FileManager.default.createFile(atPath: staged, contents: try? JSONSerialization.data(withJSONObject: ["path": path]))
      _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: file), withItemAt: URL(fileURLWithPath: staged))
    }
  }

  // MARK: Commands

  static func status(userId: String, fresh: Bool) -> [String: Any] {
    let enabled = connections.contains(userId)
    guard let claude = try? resolve(fresh: fresh) else { return ["installed": false, "connected": false, "enabled": enabled] }
    var output = ""
    let ok = (try? collect(command(claude.path, ["auth", "status"], envPath: claude.envPath, in: directory), timeout: 20) { line in
      if output.count < 32_000 { output += line }
    }) ?? false
    let auth = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any]
    // Below the floor, or so old that `auth status` answers with usage text rather than JSON: nothing can work.
    let outdated = !supported(claude.version) || auth == nil
    return [
      "installed": true,
      "connected": !outdated && ok && auth?["loggedIn"] as? Bool == true,
      "enabled": enabled,
      "email": auth?["email"] ?? NSNull(),
      "plan": auth?["subscriptionType"] ?? NSNull(),
      "authMethod": auth?["authMethod"] ?? NSNull(),
      "outdated": outdated,
      "cliPath": claude.path,
      "minVersion": versionText(minVersion),
      "cliVersion": claude.version.map(versionText) ?? NSNull(),
      "cliSource": claude.source,
      "chosenMissing": claude.chosenMissing ?? NSNull(),
    ]
  }

  static func connect(userId: String, enabled: Bool) throws {
    guard !userId.isEmpty, userId.count <= 256 else { throw Failure("Invalid account") }
    var users = connections
    if enabled && !users.contains(userId) {
      let accepted = DispatchQueue.main.sync {
        alert("Use local Claude for Doop?",
              "DoopBox will run your installed Claude CLI on this Mac for this Doop account's canvas tasks, using your Claude login and usage limits. Only Doop canvas tools are enabled. Tasks run while DoopBox is open.",
              buttons: ["OK", "Cancel"]) == .alertFirstButtonReturn
      }
      guard accepted else { throw Failure("Connection cancelled") }
      users.insert(userId)
    } else if !enabled {
      users.remove(userId)
    }
    connections = users
  }

  /// The path comes from the file panel, never from the page: it is the program DoopBox will execute.
  static func chooseCLI() throws -> Bool {
    let current = (try? resolve())?.path
    let picked: String? = DispatchQueue.main.sync {
      let panel = NSOpenPanel()
      panel.title = "Choose Claude Code"
      panel.canChooseDirectories = false
      if let current = current { panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent() }
      return panel.runModal() == .OK ? panel.url?.path : nil
    }
    guard let path = picked else { return false }
    guard let version = versionOf(path, envPath: shellView().path) else {
      throw Failure("\(path) did not answer as Claude Code. Choose the claude executable.")
    }
    guard supported(version) else {
      throw Failure("Claude Code \(versionText(version)) at \(path) is older than the \(versionText(minVersion)) Doop needs. Run `claude update`, or choose another.")
    }
    chosenCLI = path
    return true
  }

  private static let installing = NSLock()

  static func install() throws {
    guard installing.try() else { throw Failure("Claude Code installation is already running.") }
    defer { installing.unlock() }
    if (try? resolve(fresh: true)) != nil { return }
    let accepted = DispatchQueue.main.sync {
      alert("Install Claude Code?",
            "Download and run Anthropic's official installer on this Mac? Claude Code installs for your user account and manages its own updates.",
            buttons: ["OK", "Cancel"]) == .alertFirstButtonReturn
    }
    guard accepted else { throw Failure("Installation cancelled.") }
    // Download fully before executing; the URL and script never come from the page.
    let script = """
    set -eu
    installer=$(mktemp)
    trap 'rm -f "$installer"' EXIT
    curl --proto '=https' --proto-redir '=https' --fail --show-error --silent --location --connect-timeout 20 --max-time 120 https://claude.ai/install.sh -o "$installer"
    bash "$installer"
    """
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", script]
    p.currentDirectoryURL = URL(fileURLWithPath: directory)
    p.standardInput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard let ok = try? collect(p, timeout: 600, onLine: { _ in }) else {
      throw Failure("Installation did not finish in time. Refresh to check, or use the installation guide.")
    }
    guard ok else { throw Failure("Installation failed. Check your internet connection or use the installation guide.") }
    let claude = try resolve(fresh: true)
    guard try collect(command(claude.path, ["--version"], envPath: claude.envPath), timeout: 20, onLine: { _ in }) else {
      throw Failure("Claude Code was installed but could not start. See the installation guide.")
    }
  }

  static func login() throws {
    let claude = try supportedClaude()
    let ok = try collect(command(claude.path, ["auth", "login"], envPath: claude.envPath, in: directory), timeout: 180) { _ in }
    guard ok else { throw Failure("Sign-in did not complete. Run claude auth login in your terminal, then Refresh.") }
  }

  private static let activeLock = NSLock()
  private static var active: Run?

  static func stop() {
    activeLock.lock(); let run = active; activeLock.unlock()
    run?.cancel()
  }

  /// Runs one Doop Agent task: Claude Code with only Doop's canvas tools (the per-task MCP endpoint), streaming
  /// readable text through `progress`. Returns {success, text}.
  static func run(userId: String, job: [String: Any], progress: @escaping (String) -> Void) throws -> [String: Any] {
    guard connections.contains(userId) else { throw Failure("Connect Claude on this device first") }
    guard let id = job["id"] as? String, id.count == 36, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
      throw Failure("Invalid run id")
    }
    let current = Run()
    activeLock.lock()
    guard active == nil else { activeLock.unlock(); throw Failure("Claude is already running a task") }
    active = current
    activeLock.unlock()
    defer { activeLock.lock(); active = nil; activeLock.unlock() }

    guard let token = job["token"] as? String, token.count == 64, token.allSatisfy(\.isHexDigit) else {
      throw Failure("Invalid run token")
    }
    guard let model = job["model"] as? String, validModel(model) else { throw Failure("Invalid model") }
    let effort = job["effort"] as? String
    if let effort = effort, !["low", "medium", "high", "xhigh", "max"].contains(effort) { throw Failure("Invalid effort") }
    guard let prompt = job["prompt"] as? String else { throw Failure("Missing prompt") }
    guard let system = job["system"] as? String else { throw Failure("Missing system") }
    guard prompt.utf8.count + system.utf8.count <= 1_000_000 else { throw Failure("Task is too large") }
    let turns = min(max((job["maxTurns"] as? Int) ?? 24, 1), 40)

    let dir = directory + "/" + id
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let mcp = ["mcpServers": ["doop": [
      "type": "http",
      "url": Config.doopURL.absoluteString + "/local-agent/mcp/" + id,
      "headers": ["Authorization": "Bearer " + token],
    ]]]
    let configPath = dir + "/mcp.json", systemPath = dir + "/system.txt"
    FileManager.default.createFile(atPath: configPath, contents: try JSONSerialization.data(withJSONObject: mcp),
                                   attributes: [.posixPermissions: 0o600])
    FileManager.default.createFile(atPath: systemPath, contents: Data(system.utf8), attributes: [.posixPermissions: 0o600])

    let claude = try supportedClaude()
    var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                "--setting-sources", "", "--strict-mcp-config", "--tools", "", "--allowedTools", "mcp__doop__*",
                "--permission-mode", "dontAsk", "--disable-slash-commands", "--max-turns", String(turns),
                "--settings", "{\"disableAllHooks\":true}", "--mcp-config", configPath, "--system-prompt-file", systemPath]
    if model != "default" { args += ["--model", model] }
    if let effort = effort { args += ["--effort", effort] }

    var final: [String: Any]?
    let ok = try collect(command(claude.path, args, envPath: claude.envPath, in: dir), timeout: 30 * 60, run: current,
                         input: Data(prompt.utf8)) { line in
      guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return }
      if event["type"] as? String == "result" {
        final = ["success": (event["is_error"] as? Bool) == false && event["subtype"] as? String == "success",
                 "text": event["result"] as? String ?? "Claude did not complete the task. Check your login and usage limits, then retry."]
      }
      // Only human-readable text goes to the page; MCP headers and tool payloads stay out.
      if let ev = event["event"] as? [String: Any], let delta = ev["delta"] as? [String: Any], let text = delta["text"] as? String {
        progress(String(text.prefix(2000)))
      }
    }
    guard var result = final else { throw Failure("Claude exited without a result. Check your CLI login and version, then retry.") }
    if !ok { result["success"] = false }
    return result
  }

  /// An alias the CLI resolves to its newest model, or a pinned claude-* id. It becomes one argv element, so the
  /// shape rule is the whole guard (no leading "-", nothing but lowercase, digits, "." and "-").
  static func validModel(_ model: String) -> Bool {
    if ["default", "fable", "opus", "sonnet", "haiku"].contains(model) { return true }
    guard model.hasPrefix("claude-") else { return false }
    let rest = model.dropFirst("claude-".count)
    guard (1...99).contains(rest.count), let first = rest.first, first.isASCII, first.isLetter || first.isNumber else {
      return false
    }
    return rest.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "-") }
  }
}

/// Answers the page's `__TAURI__.core.invoke` calls. Only Doop's own top-level page may ask: designs render in
/// sub-frames and must not reach the bridge.
final class LocalClaudeBridge: NSObject, WKScriptMessageHandlerWithReply {
  weak var web: WKWebView?

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                             replyHandler: @escaping (Any?, String?) -> Void) {
    let origin = message.frameInfo.securityOrigin
    guard message.frameInfo.isMainFrame, origin.host == "localhost", String(origin.port) == Config.port,
          let body = message.body as? [String: Any], let command = body["command"] as? String else {
      replyHandler(nil, "Not allowed"); return
    }
    let args = body["args"] as? [String: Any] ?? [:]
    let userId = args["userId"] as? String ?? ""
    DispatchQueue.global().async {
      let result: Result<Any, Error> = Result {
        switch command {
        case "claude_status": return LocalClaude.status(userId: userId, fresh: args["fresh"] as? Bool ?? false)
        case "claude_connect": try LocalClaude.connect(userId: userId, enabled: args["enabled"] as? Bool ?? false)
        case "claude_choose_cli": return try LocalClaude.chooseCLI()
        case "claude_reset_cli": LocalClaude.chosenCLI = nil
        case "claude_install": try LocalClaude.install()
        case "claude_login": try LocalClaude.login()
        case "claude_stop": LocalClaude.stop()
        case "claude_run":
          let job = args["job"] as? [String: Any] ?? [:]
          let jobId = job["id"] as? String ?? ""
          return try LocalClaude.run(userId: userId, job: job) { text in self.emit("claude-progress", ["id": jobId, "text": text]) }
        case "open_url":
          // The system browser takes web links only.
          guard let url = (args["url"] as? String).flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme) else {
            throw LocalClaude.Failure("Only web links open in the browser")
          }
          DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        case "close_window":
          // Same as the red button: hides the window (AppDelegate.windowShouldClose).
          DispatchQueue.main.async { self.web?.window?.performClose(nil) }
        default: throw LocalClaude.Failure("Unknown command: \(command)")
        }
        return NSNull()
      }
      DispatchQueue.main.async {
        switch result {
        case .success(let value): replyHandler(value, nil)
        case .failure(let error): replyHandler(nil, String(describing: error))
        }
      }
    }
  }

  private func emit(_ name: String, _ payload: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: [name, payload]),
          let args = String(data: data, encoding: .utf8) else { return }
    DispatchQueue.main.async { self.web?.evaluateJavaScript("window.__doopboxEmit(...\(args))") }
  }
}
