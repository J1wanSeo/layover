import AppKit
import Foundation
import ServiceManagement
import UniformTypeIdentifiers

/// Two ways to connect:
/// - `.chrome`: runs the bundled `myvpn` binary (userspace WireGuard + SOCKS5)
///   and tracks its state from its output. Only the VPN Chrome window uses it.
/// - `.system`: starts/stops a tunnel of the official WireGuard app with
///   `scutil --nc`, so the whole Mac uses it. A system-wide tunnel needs a
///   Network Extension, which only a signed app (WireGuard's) can provide.
@MainActor
final class TunnelController: ObservableObject {
    static let shared = TunnelController()

    enum Mode: String, CaseIterable {
        case chrome, system

        var label: String {
            switch self {
            case .chrome: return "Chrome만"
            case .system: return "Mac 전체"
            }
        }
    }

    /// A tunnel configured in the WireGuard app, as `scutil --nc list` reports it.
    struct SystemTunnel: Equatable {
        let id: String
        let name: String
        let status: String // Connected, Connecting, Disconnected, Disconnecting, ...

        var isUp: Bool { status != "Disconnected" && status != "Invalid" }
    }

    nonisolated static let wireGuardBundleID = "com.wireguard.macos"

    enum State: Equatable {
        case disconnected
        case connecting(String)
        case connected(String, exit: String?)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .connecting, .connected: return true
            default: return false
            }
        }

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        var symbol: String {
            switch self {
            case .disconnected: return "airplane.arrival"
            case .connecting: return "airplane.departure"
            case .connected: return "airplane.circle.fill"
            case .failed: return "exclamationmark.triangle"
            }
        }

        var title: String {
            switch self {
            case .disconnected: return "연결 안 됨"
            case .connecting(let name): return "\(name) 연결 중…"
            case .connected(let name, _): return "\(name) 연결됨"
            case .failed: return "연결 실패"
            }
        }

        var detail: String? {
            switch self {
            case .connected(_, let exit): return exit ?? "출구 IP 확인 중…"
            case .failed(let message): return message
            default: return nil
            }
        }
    }

    @Published private(set) var state: State = .disconnected
    @Published private(set) var configs: [String] = []
    @Published var selectedName: String {
        didSet {
            UserDefaults.standard.set(selectedName, forKey: Self.selectedKey)
            if mode == .chrome, state.isActive, oldValue != selectedName {
                connect()
            }
        }
    }

    @Published var mode: Mode {
        didSet {
            guard oldValue != mode else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
            // Same key may be in both places; never leave the other mode running.
            disconnect()
            systemTunnels = []
            if mode == .system {
                pollSystem()
            }
        }
    }

    @Published private(set) var systemTunnels: [SystemTunnel] = []
    @Published var selectedTunnel: String {
        didSet {
            UserDefaults.standard.set(selectedTunnel, forKey: Self.selectedTunnelKey)
            if mode == .system, state.isActive, oldValue != selectedTunnel, !selectedTunnel.isEmpty {
                connect()
            }
        }
    }

    var wireGuardInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.wireGuardBundleID) != nil
    }

    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                launchAtLogin = SMAppService.mainApp.status == .enabled
                showError("자동 실행 설정 실패", error.localizedDescription)
            }
        }
    }

    let configDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/myvpn", isDirectory: true)

    private static let selectedKey = "selectedConfig"
    private static let selectedTunnelKey = "selectedSystemTunnel"
    private static let modeKey = "mode"
    private var process: Process?
    private var stdinPipe: Pipe?
    private var lastError = ""
    private var dirWatcher: DispatchSourceFileSystemObject?

    // System mode bookkeeping.
    private var pollTimer: Timer?
    private var polling = false
    private var startedTunnelIDs: Set<String> = []
    private var startingSince: Date?
    private var sawConnecting = false
    private var settleUntil = Date.distantPast // scutil lags a moment after start/stop

    private var binary: URL {
        Bundle.main.url(forAuxiliaryExecutable: "myvpn")
            ?? URL(fileURLWithPath: "myvpn")
    }

    private init() {
        selectedName = UserDefaults.standard.string(forKey: Self.selectedKey) ?? ""
        selectedTunnel = UserDefaults.standard.string(forKey: Self.selectedTunnelKey) ?? ""
        mode = Mode(rawValue: UserDefaults.standard.string(forKey: Self.modeKey) ?? "") ?? .chrome
        ensureConfigDir()
        reloadConfigs()
        watchConfigDir()
        // Follows the WireGuard app's state, including changes made in that app.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in TunnelController.shared.pollSystem() }
        }
        pollSystem()
    }

    var canConnect: Bool {
        switch mode {
        case .chrome: return !selectedName.isEmpty
        case .system: return systemTunnels.contains { $0.name == selectedTunnel }
        }
    }

    // MARK: - Tunnel

    func connect() {
        switch mode {
        case .chrome: connectChrome()
        case .system: connectSystem()
        }
    }

    /// Stops whatever is running, in either mode.
    func disconnect() {
        stopProcess()
        for t in systemTunnels where t.isUp {
            Self.scutil(["--nc", "stop", t.id])
        }
        startedTunnelIDs = []
        startingSince = nil
        settleUntil = Date().addingTimeInterval(2)
        state = .disconnected
    }

    /// On quit: stop only what Layover itself started.
    func shutdown() {
        stopProcess()
        for id in startedTunnelIDs {
            Self.scutil(["--nc", "stop", id])
        }
        startedTunnelIDs = []
    }

    private func connectChrome() {
        guard !selectedName.isEmpty else { return }
        stopProcess()

        let name = selectedName
        let p = Process()
        p.executableURL = binary
        p.arguments = ["up", "-watch-stdin", name]

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr

        lastError = ""
        readLines(from: stdout) { [weak self, weak p] line in
            guard let self, let p, self.process === p else { return }
            self.handleOutput(line, name: name)
        }
        readLines(from: stderr) { [weak self, weak p] line in
            guard let self, let p, self.process === p else { return }
            self.lastError = line
        }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                guard let self, self.process === proc else { return }
                self.process = nil
                self.stdinPipe = nil
                if proc.terminationReason == .exit, proc.terminationStatus != 0 {
                    self.state = .failed(Self.cleanError(self.lastError))
                } else {
                    self.state = .disconnected
                }
            }
        }

        do {
            try p.run()
        } catch {
            state = .failed("실행 실패: \(error.localizedDescription)")
            return
        }
        process = p
        stdinPipe = stdin
        state = .connecting(name)
    }

    private func stopProcess() {
        guard let p = process else { return }
        process = nil
        stdinPipe = nil
        if p.isRunning {
            p.terminate()
        }
    }

    private func handleOutput(_ line: String, name: String) {
        if line.hasPrefix("tunnel ") {
            state = .connected(name, exit: nil)
        } else if line.hasPrefix("exit IP check failed") {
            state = .connected(name, exit: "출구 IP 확인 실패 (연결은 유지됨)")
        } else if line.hasPrefix("exit IP: ") {
            state = .connected(name, exit: String(line.dropFirst("exit IP: ".count)))
        }
    }

    /// Calls onLine on the main thread for each output line, in order.
    private nonisolated func readLines(from pipe: Pipe, _ onLine: @escaping @MainActor (String) -> Void) {
        let buffer = LineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in buffer.append(chunk) {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onLine(line) }
                }
            }
        }
    }

    private static func cleanError(_ s: String) -> String {
        let msg = s.hasPrefix("myvpn: ") ? String(s.dropFirst(7)) : s
        if msg.hasPrefix("no handshake from server") {
            return "서버 응답 없음 — 설정 파일이 재발급/만료됐거나 이 네트워크가 UDP를 막고 있어요"
        }
        return msg.isEmpty ? "터널이 예기치 않게 종료됨" : msg
    }

    // MARK: - System mode (WireGuard app)

    private func connectSystem() {
        guard let target = systemTunnels.first(where: { $0.name == selectedTunnel }) else { return }
        stopProcess()
        // The WireGuard app runs one tunnel at a time.
        for t in systemTunnels where t.id != target.id && t.isUp {
            Self.scutil(["--nc", "stop", t.id])
        }
        let result = Self.scutil(["--nc", "start", target.id])
        guard result.status == 0 else {
            state = .failed("WireGuard 앱 터널을 시작하지 못했어요: \(result.output)")
            return
        }
        startedTunnelIDs.insert(target.id)
        startingSince = Date()
        sawConnecting = false
        state = .connecting(target.name)
        pollSystem()
    }

    func pollSystem() {
        guard mode == .system, !polling else { return }
        polling = true
        Task.detached {
            let list = Self.listSystemTunnels()
            await MainActor.run {
                let c = TunnelController.shared
                c.polling = false
                if c.mode == .system {
                    c.applySystem(list)
                }
            }
        }
    }

    private func applySystem(_ list: [SystemTunnel]) {
        if systemTunnels != list {
            systemTunnels = list
        }
        if !list.contains(where: { $0.name == selectedTunnel }), let first = list.first {
            selectedTunnel = first.name
        }
        guard Date() >= settleUntil else { return }

        if let up = list.first(where: { $0.status == "Connected" }) {
            startingSince = nil
            let detail = "Mac 전체 · WireGuard 앱"
            if state != .connected(up.name, exit: detail) {
                state = .connected(up.name, exit: detail)
            }
            return
        }
        if let busy = list.first(where: { $0.isUp }) {
            sawConnecting = true
            if busy.status != "Disconnecting", state != .connecting(busy.name) {
                state = .connecting(busy.name)
            }
            return
        }

        // Nothing is up.
        if case .connecting = state, let since = startingSince {
            if !sawConnecting, Date().timeIntervalSince(since) < 5 {
                return // scutil can lag right after start
            }
            startingSince = nil
            state = .failed("WireGuard 앱 터널이 연결되지 않았어요. WireGuard 앱의 로그를 확인하세요.")
            return
        }
        if case .failed = state { return }
        if state != .disconnected {
            state = .disconnected
        }
    }

    /// Parses lines like:
    /// * (Connected)  1B3C…  VPN (com.wireguard.macos) "home"  [VPN:com.wireguard.macos]
    nonisolated static func listSystemTunnels() -> [SystemTunnel] {
        let out = scutil(["--nc", "list"]).output
        let re = try! NSRegularExpression(
            pattern: #"^\*?\s*\((\w+)\)\s+([0-9A-Fa-f-]{36})\s+.*?"(.*)"\s+\[VPN:([^\]]+)\]"#)
        return out.split(separator: "\n").compactMap { raw in
            let line = String(raw)
            let ns = line as NSString
            guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  ns.substring(with: m.range(at: 4)).hasPrefix(wireGuardBundleID) else { return nil }
            return SystemTunnel(id: ns.substring(with: m.range(at: 2)),
                                name: ns.substring(with: m.range(at: 3)),
                                status: ns.substring(with: m.range(at: 1)))
        }
    }

    @discardableResult
    nonisolated static func scutil(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func openWireGuard() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.wireGuardBundleID) else {
            NSWorkspace.shared.open(URL(string: "macappstore://apps.apple.com/app/id1451685025")!)
            return
        }
        NSWorkspace.shared.open(app)
    }

    /// The WireGuard app has no import API, so show the file and explain.
    func addToWireGuard() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "WireGuard 앱에 터널 추가"
        alert.informativeText = """
        WireGuard 앱에서 “파일에서 터널 가져오기”를 누르고 설정 파일을 고르세요. \
        처음 한 번은 macOS가 VPN 구성 추가를 허용할지 물어봐요.

        Layover의 설정 폴더(\(configDir.path))를 Finder로 열어 둘게요. \
        파일 선택 창에서 ⌘⇧G를 누르고 이 경로를 붙여넣어도 돼요.

        같은 설정 파일을 “Chrome만” 모드와 WireGuard 앱에서 동시에 켜면 \
        서로 연결을 빼앗아 둘 다 끊겨요. Layover는 모드를 바꿀 때 다른 쪽을 꺼요.
        """
        alert.addButton(withTitle: "WireGuard 열기")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(configDir.path, forType: .string)
        let selected = configDir.appendingPathComponent("\(selectedName).conf")
        if FileManager.default.fileExists(atPath: selected.path) {
            NSWorkspace.shared.activateFileViewerSelecting([selected])
        } else {
            NSWorkspace.shared.open(configDir)
        }
        openWireGuard()
    }

    // MARK: - Chrome

    func openChrome() {
        let p = Process()
        p.executableURL = binary
        p.arguments = ["chrome"]
        let stderr = Pipe()
        p.standardError = stderr
        p.terminationHandler = { proc in
            guard proc.terminationStatus != 0 else { return }
            let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            Task { @MainActor in
                TunnelController.shared.showError("Chrome 실행 실패", Self.cleanError(err.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        do {
            try p.run()
        } catch {
            showError("Chrome 실행 실패", error.localizedDescription)
        }
    }

    // MARK: - Configs

    func reloadConfigs() {
        let files = (try? FileManager.default.contentsOfDirectory(at: configDir, includingPropertiesForKeys: nil)) ?? []
        configs = files
            .filter { $0.pathExtension == "conf" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
        if !configs.contains(selectedName) {
            selectedName = configs.first ?? ""
        }
    }

    func revealConfigDir() {
        NSWorkspace.shared.open(configDir)
    }

    func importConfig() {
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.title = "WireGuard 설정 파일 선택"
        panel.allowedContentTypes = [UTType(filenameExtension: "conf") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let src = panel.url else { return }

        if let err = runCheck(src.path) {
            showError("올바른 WireGuard 설정이 아니에요", err)
            return
        }

        guard let name = askName(default: Self.sanitize(src.deletingPathExtension().lastPathComponent)) else { return }
        let dst = configDir.appendingPathComponent("\(name).conf")

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: dst.path) {
                guard confirm("‘\(name)’ 이미 있음", "덮어쓸까요?", ok: "덮어쓰기") else { return }
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: src, to: dst)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        } catch {
            showError("설정 파일 복사 실패", error.localizedDescription)
            return
        }

        reloadConfigs()
        if !state.isActive {
            selectedName = name
        }

        if confirm("원본 파일 삭제",
                   "원본(\(src.lastPathComponent))에 개인키가 들어 있어요. 휴지통으로 옮길까요?",
                   ok: "휴지통으로 이동") {
            try? FileManager.default.trashItem(at: src, resultingItemURL: nil)
        }
    }

    private func runCheck(_ path: String) -> String? {
        let p = Process()
        p.executableURL = binary
        p.arguments = ["check", path]
        let stderr = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = stderr
        do {
            try p.run()
        } catch {
            return error.localizedDescription
        }
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus != 0 else { return nil }
        return Self.cleanError(String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func sanitize(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(s.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private func ensureConfigDir() {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    private func watchConfigDir() {
        let fd = open(configDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.reloadConfigs() }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        dirWatcher = src
    }

    // MARK: - Dialogs

    func showError(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func confirm(_ title: String, _ message: String, ok: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func askName(default suggested: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "위치 이름"
        alert.informativeText = "메뉴에 표시할 이름 (영문, 숫자, -, _)"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = suggested
        alert.accessoryView = field
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = Self.sanitize(field.stringValue)
        if name.isEmpty {
            showError("이름이 비어 있어요", "영문, 숫자, -, _ 로 이름을 지어주세요.")
            return nil
        }
        return name
    }
}

/// Splits a byte stream into lines. Only touched from one FileHandle's
/// readabilityHandler, which never runs concurrently with itself.
private final class LineBuffer: @unchecked Sendable {
    private var data = Data()

    func append(_ chunk: Data) -> [String] {
        data.append(chunk)
        var lines: [String] = []
        while let nl = data.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: data[data.startIndex..<nl], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            data.removeSubrange(data.startIndex...nl)
            if !line.isEmpty {
                lines.append(line)
            }
        }
        return lines
    }
}
