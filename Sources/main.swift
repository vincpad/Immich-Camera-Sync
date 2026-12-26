// ImmichCameraSync — menu-bar app that uploads JPGs to Immich when a camera
// (e.g. Canon EOS R10) is plugged in over USB.

import Cocoa
import ImageCaptureCore
import ServiceManagement
import UserNotifications

// MARK: - Paths

let fm = FileManager.default
let supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("ImmichCameraSync", isDirectory: true)
let configURL = supportDir.appendingPathComponent("config.json")
let stateURL = supportDir.appendingPathComponent("uploaded.json")
let rawStateURL = supportDir.appendingPathComponent("raws-copied.json")
let tmpDir = fm.temporaryDirectory.appendingPathComponent("ImmichCameraSync", isDirectory: true)
let logURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ImmichCameraSync.log")

// MARK: - Logging

func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    print(line, terminator: "")
    guard let data = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(data); try? h.close()
    } else {
        try? data.write(to: logURL)
    }
}

// MARK: - Config & state

struct Config: Codable {
    var serverURL: String
    var apiKey: String
    /// Only cameras whose name contains this text are synced (avoids uploading from an iPhone). Empty = any camera.
    var cameraNameFilter: String
    var extensions: [String]
    /// RAW files are copied (not uploaded) into this folder, in one subfolder per day. Empty = disabled.
    var rawFolder: String
    var rawExtensions: [String]

    static let defaultRawFolder = "~/Pictures/EOS R10 RAWs"
    var rawFolderURL: URL? {
        let p = rawFolder.trimmingCharacters(in: .whitespaces)
        return p.isEmpty ? nil : URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
    }

    init(serverURL: String, apiKey: String, cameraNameFilter: String = "EOS", extensions: [String] = ["jpg", "jpeg"]) {
        self.serverURL = serverURL; self.apiKey = apiKey
        self.cameraNameFilter = cameraNameFilter; self.extensions = extensions
        self.rawFolder = Config.defaultRawFolder; self.rawExtensions = ["cr3", "cr2"]
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        serverURL = try c.decode(String.self, forKey: .serverURL)
        apiKey = try c.decode(String.self, forKey: .apiKey)
        cameraNameFilter = try c.decodeIfPresent(String.self, forKey: .cameraNameFilter) ?? "EOS"
        extensions = try c.decodeIfPresent([String].self, forKey: .extensions) ?? ["jpg", "jpeg"]
        rawFolder = try c.decodeIfPresent(String.self, forKey: .rawFolder) ?? Config.defaultRawFolder
        rawExtensions = try c.decodeIfPresent([String].self, forKey: .rawExtensions) ?? ["cr3", "cr2"]
    }

    static func load() -> Config? {
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }

    func save() throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: configURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }
}

func loadUploaded(_ url: URL = stateURL) -> Set<String> {
    guard let data = try? Data(contentsOf: url),
          let arr = try? JSONDecoder().decode([String].self, from: data) else { return [] }
    return Set(arr)
}

func saveUploaded(_ set: Set<String>, _ url: URL = stateURL) {
    if let data = try? JSONEncoder().encode(set.sorted()) { try? data.write(to: url, options: .atomic) }
}

// MARK: - Immich API

struct ImmichError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ImmichClient {
    let base: URL
    let apiKey: String

    init?(_ config: Config) {
        var s = config.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/api") { s.removeLast(4) }
        guard !s.isEmpty, !config.apiKey.isEmpty, let url = URL(string: s + "/api") else { return nil }
        base = url; apiKey = config.apiKey
    }

    private func check(_ data: Data, _ response: URLResponse) throws -> Int {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw ImmichError(message: "HTTP \(code): \(body.prefix(300))")
        }
        return code
    }

    /// Returns the user's email — used to verify URL + API key.
    func whoAmI() async throws -> String {
        var req = URLRequest(url: base.appendingPathComponent("users/me"))
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        _ = try check(data, resp)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["email"] as? String) ?? "unknown user"
    }

    /// Uploads a file. Returns "created" or "duplicate".
    func upload(fileURL: URL, filename: String, deviceAssetId: String, created: Date, modified: Date) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        let iso = ISO8601DateFormatter()
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("deviceAssetId", deviceAssetId)
        field("deviceId", "ImmichCameraSync-\(Host.current().localizedName ?? "mac")")
        field("fileCreatedAt", iso.string(from: created))
        field("fileModifiedAt", iso.string(from: modified))
        field("filename", filename)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"assetData\"; filename=\"\(filename)\"\r\nContent-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: fileURL))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: base.appendingPathComponent("assets"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await URLSession.shared.upload(for: req, from: body)
        let code = try check(data, resp)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["status"] as? String) ?? (code == 201 ? "created" : "duplicate")
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    var statusItem: NSStatusItem!
    let browser = ICDeviceBrowser()
    var config: Config? = Config.load()
    var uploaded = loadUploaded()
    var copiedRaws = loadUploaded(rawStateURL)
    var cameras: [ICCameraDevice] = []
    var queue: [ICCameraFile] = []
    var queuedKeys = Set<String>()
    /// Per-camera watchdog: polls catalog progress and retries the session if it stalls.
    var watchdogs: [ObjectIdentifier: Timer] = [:]
    var catalogDone = Set<ObjectIdentifier>()
    /// Retries a batch that had failures (e.g. internet outage) while the camera stays connected.
    var retryTimer: Timer?
    var retryDelay: TimeInterval = 30
    var isWorking = false
    var statusText = "Waiting for camera…" { didSet { rebuildMenu() } }

    enum Phase: Equatable { case waiting, reading, uploading(Int, Int), done, error }
    var phase: Phase = .waiting { didSet { if phase != oldValue { updateIcon() } } }
    var animTimer: Timer?
    var animFrame = 0

    func setStatus(_ text: String, _ newPhase: Phase) {
        phase = newPhase
        statusText = text
    }

    /// Menu-bar icon per phase:
    ///  waiting   → camera outline
    ///  reading   → pulsing viewfinder
    ///  uploading → pulsing upload arrow + "3/18" counter
    ///  done      → check mark
    ///  error     → warning triangle
    func updateIcon() {
        guard let button = statusItem?.button else { return }
        let animated: [String]
        var title = ""
        switch phase {
        case .waiting: animated = ["camera"]
        case .reading: animated = ["camera.viewfinder", "camera"]
        case .uploading(let n, let total): animated = ["arrow.up.circle", "arrow.up.circle.fill"]; title = " \(n)/\(total)"
        case .done: animated = ["checkmark.circle.fill"]
        case .error: animated = ["exclamationmark.triangle.fill"]
        }
        func show(_ name: String) {
            let img = NSImage(systemSymbolName: name, accessibilityDescription: "Immich Camera Sync")
            img?.isTemplate = true
            button.image = img
        }
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        statusItem.length = title.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength
        animTimer?.invalidate(); animTimer = nil
        animFrame = 0
        show(animated[0])
        if animated.count > 1 {
            animTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.animFrame += 1
                    show(animated[self.animFrame % animated.count])
                }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        log("Started")
        installEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        rebuildMenu()

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        // Launch at login (first run only; user can toggle in the menu afterwards).
        if !UserDefaults.standard.bool(forKey: "didSetupLoginItem") {
            try? SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "didSetupLoginItem")
        }

        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()

        // Show settings after launch finishes, so the modal window doesn't block startup.
        if config == nil { DispatchQueue.main.async { self.showSettings() } }
    }

    /// Menu-bar-only apps have no main menu, so ⌘V/⌘C/⌘X/⌘A don't work in text fields.
    /// A hidden Edit menu provides those shortcuts.
    func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: Menu

    func rebuildMenu() {
        let menu = NSMenu()
        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if !cameras.isEmpty {
            let names = cameras.compactMap { $0.name }.joined(separator: ", ")
            let c = NSMenuItem(title: "Connected: \(names)", action: nil, keyEquivalent: "")
            c.isEnabled = false
            menu.addItem(c)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Sync Now", action: #selector(syncNow), keyEquivalent: "s").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        if config?.rawFolderURL != nil {
            menu.addItem(withTitle: "Open RAW Folder", action: #selector(openRawFolder), keyEquivalent: "r").target = self
        }
        menu.addItem(withTitle: "Open Log", action: #selector(openLog), keyEquivalent: "l").target = self
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc func openRawFolder() {
        guard let url = config?.rawFolderURL else { return }
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc func openLog() { NSWorkspace.shared.open(logURL) }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { log("Login item error: \(error.localizedDescription)") }
        rebuildMenu()
    }

    @objc func syncNow() {
        for cam in cameras {
            if catalogDone.contains(ObjectIdentifier(cam)) { enqueueAll(from: cam) }
            else { openSession(cam, attempt: 1) }
        }
    }

    @objc func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Immich Camera Sync"
        alert.informativeText = "Server URL (e.g. https://photos.example.com) and an API key from Immich → Account Settings → API Keys."
        let url = NSTextField(string: config?.serverURL ?? "")
        url.placeholderString = "https://immich.example.com"
        let key = NSSecureTextField(string: config?.apiKey ?? "")
        key.placeholderString = "API key"
        let filter = NSTextField(string: config?.cameraNameFilter ?? "EOS")
        filter.placeholderString = "Camera name contains (empty = any)"
        let stack = NSStackView(views: [
            NSTextField(labelWithString: "Server URL"), url,
            NSTextField(labelWithString: "API key"), key,
            NSTextField(labelWithString: "Only cameras whose name contains"), filter,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: 150)
        for f in [url, key, filter] { f.widthAnchor.constraint(equalToConstant: 340).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = url
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var newConfig = config ?? Config(serverURL: "", apiKey: "")
        newConfig.serverURL = url.stringValue
        newConfig.apiKey = key.stringValue
        newConfig.cameraNameFilter = filter.stringValue
        guard let client = ImmichClient(newConfig) else {
            showMessage("Invalid settings", "Please enter a server URL and an API key."); return
        }
        Task { @MainActor in
            do {
                let email = try await client.whoAmI()
                try newConfig.save()
                self.config = newConfig
                log("Settings saved, connected as \(email)")
                self.showMessage("Connected", "Logged in to Immich as \(email).")
                self.syncNow()
            } catch {
                self.showMessage("Could not connect", error.localizedDescription)
            }
        }
    }

    func showMessage(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }

    func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: Device browser

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        MainActor.assumeIsolated {
            guard let cam = device as? ICCameraDevice else { return }
            let name = cam.name ?? "camera"
            let filter = config?.cameraNameFilter ?? "EOS"
            guard filter.isEmpty || name.localizedCaseInsensitiveContains(filter) else {
                log("Ignoring camera '\(name)' (does not match filter '\(filter)')"); return
            }
            log("Camera connected: \(name)")
            // Drop any stale entry for the same physical camera (e.g. missed disconnect).
            for old in cameras where old !== cam && old.serialNumberString != nil && old.serialNumberString == cam.serialNumberString {
                cameraGone(old)
            }
            cameras.append(cam)
            cam.delegate = self
            setStatus("Reading \(name)…", .reading)
            openSession(cam, attempt: 1)
        }
    }

    func openSession(_ cam: ICCameraDevice, attempt: Int) {
        let id = ObjectIdentifier(cam)
        watchdogs[id]?.invalidate()
        catalogDone.remove(id)
        log("Opening session (attempt \(attempt)) on \(cam.name ?? "camera"), hasOpenSession=\(cam.hasOpenSession)")
        if cam.hasOpenSession { cam.requestCloseSession() }
        cam.requestOpenSession()

        let started = Date()
        var lastCount = -1, stableTicks = 0
        watchdogs[id] = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self, weak cam] timer in
            MainActor.assumeIsolated {
                guard let self, let cam, self.cameras.contains(where: { $0 === cam }) else { timer.invalidate(); return }
                if self.catalogDone.contains(id) { timer.invalidate(); return }
                let pct = cam.contentCatalogPercentCompleted
                let count = cam.mediaFiles?.count ?? 0
                stableTicks = (count == lastCount && count > 0) ? stableTicks + 1 : 0
                lastCount = count
                if !self.isWorking { self.setStatus("Reading \(cam.name ?? "camera")… \(pct)% (\(count) files)", .reading) }

                if pct >= 100 || stableTicks >= 5 {
                    log("Catalog considered complete via watchdog: \(pct)%, \(count) files")
                    self.catalogReady(cam)
                } else if Date().timeIntervalSince(started) > 25 && count == 0 {
                    timer.invalidate()
                    if attempt < 4 {
                        log("Camera not responding (session open: \(cam.hasOpenSession), \(pct)%) — retrying")
                        self.openSession(cam, attempt: attempt + 1)
                    } else {
                        log("Giving up on \(cam.name ?? "camera") after \(attempt) attempts")
                        self.setStatus("Camera not responding — unplug, turn off/on and replug", .error)
                    }
                }
            }
        }
    }

    func catalogReady(_ cam: ICCameraDevice) {
        let id = ObjectIdentifier(cam)
        catalogDone.insert(id)
        watchdogs[id]?.invalidate(); watchdogs[id] = nil
        enqueueAll(from: cam)
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        MainActor.assumeIsolated { cameraGone(device) }
    }

    func cameraGone(_ device: ICDevice) {
        guard cameras.contains(where: { $0 === device }) else { return }
        log("Camera disconnected: \(device.name ?? "camera")")
        let id = ObjectIdentifier(device)
        watchdogs[id]?.invalidate(); watchdogs[id] = nil
        catalogDone.remove(id)
        if device.hasOpenSession { device.requestCloseSession() }
        device.delegate = nil
        cameras.removeAll { $0 === device }
        let dropped = queue.filter { $0.device === device }
        for f in dropped { queuedKeys.remove(key(for: f)) }
        queue.removeAll { $0.device === device }
        if !dropped.isEmpty {
            log("\(dropped.count) photo(s) not uploaded yet — they will be sent next time the camera is connected")
            notify("Camera disconnected", "\(dropped.count) photo(s) still to upload — they will be sent next time you plug in the camera.")
        }
        retryTimer?.invalidate(); retryTimer = nil
        if !isWorking { setStatus("Waiting for camera…", .waiting) } else { rebuildMenu() }
    }

    // MARK: Camera delegate

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        MainActor.assumeIsolated {
            log("Catalog ready: \(device.mediaFiles?.count ?? 0) files on \(device.name ?? "camera")")
            catalogReady(device)
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        // Photos taken while connected — only after the initial catalog is complete.
        MainActor.assumeIsolated {
            guard catalogDone.contains(ObjectIdentifier(camera)) else { return }
            enqueue(items.compactMap { $0 as? ICCameraFile })
        }
    }

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        MainActor.assumeIsolated {
            if let error { log("Open session failed: \(error.localizedDescription)") }
            else { log("Session opened on \(device.name ?? "camera")") }
        }
    }
    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        MainActor.assumeIsolated { log("Session closed on \(device.name ?? "camera")\(error.map { ": \($0.localizedDescription)" } ?? "")") }
    }
    nonisolated func didRemove(_ device: ICDevice) { MainActor.assumeIsolated { cameraGone(device) } }
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}

    // MARK: Queue

    func key(for file: ICCameraFile) -> String {
        let cam = file.device?.serialNumberString ?? file.device?.name ?? "camera"
        let date = Int((file.creationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970)
        return "\(cam)-\(file.name ?? "?")-\(file.fileSize)-\(date)"
    }

    func enqueueAll(from cam: ICCameraDevice) {
        enqueue((cam.mediaFiles ?? []).compactMap { $0 as? ICCameraFile })
    }

    func enqueue(_ files: [ICCameraFile]) {
        let exts = Set((config?.extensions ?? ["jpg", "jpeg"]).map { $0.lowercased() })
        let rawExts = config?.rawFolderURL == nil ? [] : Set((config?.rawExtensions ?? []).map { $0.lowercased() })
        var jpgs: [ICCameraFile] = [], raws: [ICCameraFile] = []
        for f in files {
            guard let name = f.name else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            let k = key(for: f)
            guard !queuedKeys.contains(k) else { continue }
            if exts.contains(ext), !uploaded.contains(k) { jpgs.append(f) }
            else if rawExts.contains(ext), !copiedRaws.contains(k) { raws.append(f) }
            else { continue }
            queuedKeys.insert(k)
        }
        // JPG uploads go first, RAW copies after.
        let firstRaw = queue.firstIndex { isRaw($0) } ?? queue.endIndex
        queue.insert(contentsOf: jpgs, at: firstRaw)
        queue.append(contentsOf: raws)
        if !jpgs.isEmpty || !raws.isEmpty { log("Queued \(jpgs.count) new JPG(s), \(raws.count) new RAW(s)") }
        if queue.isEmpty && !isWorking { setStatus("Up to date (\(uploaded.count) uploaded total)", cameras.isEmpty ? .waiting : .done) }
        pump()
    }

    func isRaw(_ file: ICCameraFile) -> Bool {
        let ext = ((file.name ?? "") as NSString).pathExtension.lowercased()
        return (config?.rawExtensions ?? []).map { $0.lowercased() }.contains(ext)
    }

    /// Copies a RAW file into <rawFolder>/<yyyy-MM-dd>/, without overwriting a different file of the same name.
    func copyRaw(_ file: ICCameraFile, to root: URL) async throws -> URL {
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let dayDir = root.appendingPathComponent(df.string(from: file.creationDate ?? Date()), isDirectory: true)
        try fm.createDirectory(at: dayDir, withIntermediateDirectories: true)
        let name = file.name ?? "photo.CR3"
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var target = name, n = 1
        while fm.fileExists(atPath: dayDir.appendingPathComponent(target).path) {
            let existing = dayDir.appendingPathComponent(target)
            let size = (try? fm.attributesOfItem(atPath: existing.path)[.size] as? Int64) ?? -1
            if size == file.fileSize { return existing }   // already copied earlier
            target = "\(base)_\(n).\(ext)"; n += 1          // camera file counter wrapped around
        }
        return try await download(file, to: dayDir, as: target)
    }

    func pump() {
        guard !isWorking, !queue.isEmpty else { return }
        guard let config, let client = ImmichClient(config) else {
            setStatus("Not configured — open Settings", .error); return
        }
        isWorking = true
        Task { @MainActor in
            var created = 0, duplicates = 0, failed = 0, done = 0, rawsCopied = 0
            while !queue.isEmpty {
                let file = queue.removeFirst()
                let k = key(for: file)
                let name = file.name ?? "photo.jpg"
                if isRaw(file), let rawRoot = config.rawFolderURL {
                    setStatus("Copying RAW \(done + 1) of \(done + queue.count + 1)…", .uploading(done + 1, done + queue.count + 1))
                    do {
                        let dest = try await copyRaw(file, to: rawRoot)
                        copiedRaws.insert(k)
                        saveUploaded(copiedRaws, rawStateURL)
                        rawsCopied += 1
                        log("RAW copied: \(name) → \(dest.path)")
                    } catch {
                        failed += 1
                        log("FAILED RAW \(name): \(error.localizedDescription)")
                    }
                    queuedKeys.remove(k)
                    done += 1
                    continue
                }
                setStatus("Uploading \(done + 1) of \(done + queue.count + 1)…", .uploading(done + 1, done + queue.count + 1))
                do {
                    let local = try await download(file)
                    defer { try? fm.removeItem(at: local) }
                    // Once the photo is copied off the camera, keep retrying the upload even if the camera is unplugged.
                    var status = ""
                    let delays: [UInt64] = [5, 15, 45]
                    for attempt in 0...delays.count {
                        do {
                            status = try await client.upload(
                                fileURL: local, filename: name, deviceAssetId: k,
                                created: file.creationDate ?? Date(), modified: file.modificationDate ?? file.creationDate ?? Date())
                            break
                        } catch {
                            guard attempt < delays.count else { throw error }
                            log("Upload of \(name) failed (\(error.localizedDescription)) — retrying in \(delays[attempt])s")
                            setStatus("Network problem — retrying \(name) in \(delays[attempt])s…", .uploading(done + 1, done + queue.count + 1))
                            try? await Task.sleep(nanoseconds: delays[attempt] * 1_000_000_000)
                        }
                    }
                    if status == "duplicate" { duplicates += 1 } else { created += 1 }
                    uploaded.insert(k)
                    saveUploaded(uploaded)
                    log("\(status): \(name)")
                } catch {
                    failed += 1
                    log("FAILED \(name): \(error.localizedDescription)")
                }
                queuedKeys.remove(k)
                done += 1
            }
            isWorking = false
            let summary = "\(created) uploaded" + (rawsCopied > 0 ? ", \(rawsCopied) RAW copied" : "") + (duplicates > 0 ? ", \(duplicates) already in Immich" : "") + (failed > 0 ? ", \(failed) failed" : "")
            log("Batch finished: \(summary)")
            if failed > 0 && !cameras.isEmpty {
                // Try the whole batch again later, backing off up to 10 minutes.
                let delay = retryDelay
                retryDelay = min(retryDelay * 2, 600)
                log("Will retry \(failed) failed photo(s) in \(Int(delay))s")
                setStatus("Last sync: \(summary) — retrying in \(Int(delay))s", .error)
                retryTimer?.invalidate()
                retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        log("Retrying failed uploads")
                        for cam in self.cameras where self.catalogDone.contains(ObjectIdentifier(cam)) { self.enqueueAll(from: cam) }
                    }
                }
            } else if failed > 0 {
                setStatus("Last sync: \(summary) — reconnect the camera to retry", .error)
            } else {
                retryDelay = 30
                setStatus("Up to date (\(uploaded.count) uploaded total)", cameras.isEmpty ? .waiting : .done)
            }
            if created + rawsCopied + failed > 0 { notify(failed > 0 ? "Immich sync finished with errors" : "Immich sync complete", summary) }
            pump() // pick up anything added meanwhile
        }
    }

    func download(_ file: ICCameraFile, to dir: URL = tmpDir, as filename: String? = nil) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            var opts: [ICDownloadOption: Any] = [.downloadsDirectoryURL: dir, .overwrite: filename == nil]
            if let filename { opts[.saveAsFilename] = filename }
            file.requestDownload(options: opts) { filename, error in
                if let error { cont.resume(throwing: error); return }
                guard let filename else { cont.resume(throwing: ImmichError(message: "Download returned no file")); return }
                cont.resume(returning: filename.hasPrefix("/") ? URL(fileURLWithPath: filename) : dir.appendingPathComponent(filename))
            }
        }
    }
}

// MARK: - Entry point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
