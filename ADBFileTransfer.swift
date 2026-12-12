import AppKit
import Foundation

struct RemoteEntry {
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: String
    let date: String
}

final class ADBRunner {
    private static let candidatePaths: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/opt/local/bin/adb",
            "/usr/bin/adb",
            "\(home)/Library/Android/sdk/platform-tools/adb"
        ]
    }()

    static func resolveADBPath() -> String? {
        let fm = FileManager.default

        if let envADB = ProcessInfo.processInfo.environment["ADB_PATH"],
           fm.isExecutableFile(atPath: envADB) {
            return envADB
        }

        for path in candidatePaths where fm.isExecutableFile(atPath: path) {
            return path
        }

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/adb"
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        // Finder-launched apps don't inherit the user's interactive shell PATH.
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/zsh")
        probe.arguments = ["-lc", "command -v adb"]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = Pipe()
        if (try? probe.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            if probe.terminationStatus == 0,
               let found = String(data: data, encoding: .utf8)?
                   .trimmingCharacters(in: .whitespacesAndNewlines),
               !found.isEmpty,
               fm.isExecutableFile(atPath: found) {
                return found
            }
        }

        return nil
    }

    static func run(_ arguments: [String], completion: @escaping (Int32, String, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let adb = resolveADBPath() else {
                DispatchQueue.main.async {
                    completion(
                        127,
                        "",
                        "adb executable not found. Install Android Platform Tools (e.g. brew install android-platform-tools) or set ADB_PATH."
                    )
                }
                return
            }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: adb)
            task.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            task.standardOutput = stdoutPipe
            task.standardError = stderrPipe

            do {
                try task.run()
            } catch {
                DispatchQueue.main.async {
                    completion(-1, "", error.localizedDescription)
                }
                return
            }

            // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks.
            let group = DispatchGroup()
            var stdoutData = Data()
            var stderrData = Data()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            group.wait()
            task.waitUntilExit()

            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
            let status = task.terminationStatus

            DispatchQueue.main.async {
                completion(status, stdout, stderr)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private var window: NSWindow!
    private var devicePopup: NSPopUpButton!
    private var pathField: NSTextField!
    private var tableView: NSTableView!
    private var statusLabel: NSTextField!
    private var spinner: NSProgressIndicator!

    private var currentPath: String = "/storage/emulated/0"
    private var entries: [RemoteEntry] = []
    private var isBusy: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
        setupWindow()
        refreshDevices()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func setupMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit ADB File Transfer",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    private func setupWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ADB File Transfer"
        window.minSize = NSSize(width: 680, height: 420)
        window.center()

        guard let contentView = window.contentView else { return }

        // Top bar: device selector + refresh + path navigation
        devicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        devicePopup.translatesAutoresizingMaskIntoConstraints = false
        devicePopup.addItem(withTitle: "No device")
        devicePopup.target = self
        devicePopup.action = #selector(deviceChanged)

        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(refreshAll))
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false
        refreshBtn.bezelStyle = .rounded

        let upBtn = NSButton(title: "Up", target: self, action: #selector(goUp))
        upBtn.translatesAutoresizingMaskIntoConstraints = false
        upBtn.bezelStyle = .rounded

        let homeBtn = NSButton(title: "Home", target: self, action: #selector(goHome))
        homeBtn.translatesAutoresizingMaskIntoConstraints = false
        homeBtn.bezelStyle = .rounded

        pathField = NSTextField(string: currentPath)
        pathField.translatesAutoresizingMaskIntoConstraints = false
        pathField.target = self
        pathField.action = #selector(pathEntered)

        let topStack = NSStackView(views: [devicePopup, refreshBtn, upBtn, homeBtn, pathField])
        topStack.translatesAutoresizingMaskIntoConstraints = false
        topStack.orientation = .horizontal
        topStack.spacing = 8

        // Table view
        tableView = NSTableView()
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)

        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "Name"
        nameCol.width = 430
        tableView.addTableColumn(nameCol)

        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        sizeCol.title = "Size"
        sizeCol.width = 120
        tableView.addTableColumn(sizeCol)

        let dateCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("date"))
        dateCol.title = "Modified"
        dateCol.width = 200
        tableView.addTableColumn(dateCol)

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.documentView = tableView

        // Action bar
        let pushBtn = NSButton(title: "Push to Android...", target: self, action: #selector(pushFiles))
        pushBtn.translatesAutoresizingMaskIntoConstraints = false
        pushBtn.bezelStyle = .rounded

        let pullBtn = NSButton(title: "Pull to Mac...", target: self, action: #selector(pullSelected))
        pullBtn.translatesAutoresizingMaskIntoConstraints = false
        pullBtn.bezelStyle = .rounded

        let newFolderBtn = NSButton(title: "New Folder", target: self, action: #selector(createFolder))
        newFolderBtn.translatesAutoresizingMaskIntoConstraints = false
        newFolderBtn.bezelStyle = .rounded

        let deleteBtn = NSButton(title: "Delete", target: self, action: #selector(deleteSelected))
        deleteBtn.translatesAutoresizingMaskIntoConstraints = false
        deleteBtn.bezelStyle = .rounded

        spinner = NSProgressIndicator()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        statusLabel = NSTextField(labelWithString: "Ready")
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor

        let actionStack = NSStackView(views: [pushBtn, pullBtn, newFolderBtn, deleteBtn, spinner, statusLabel])
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionStack.orientation = .horizontal
        actionStack.spacing = 8

        contentView.addSubview(topStack)
        contentView.addSubview(scrollView)
        contentView.addSubview(actionStack)

        NSLayoutConstraint.activate([
            topStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            topStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            topStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            devicePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            pathField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),

            scrollView.topAnchor.constraint(equalTo: topStack.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            scrollView.bottomAnchor.constraint(equalTo: actionStack.topAnchor, constant: -10),

            actionStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            actionStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            actionStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12)
        ])

        window.makeKeyAndOrderFront(nil)
    }

    private func selectedSerial() -> String? {
        guard let title = devicePopup.selectedItem?.title, !title.hasPrefix("No ") else {
            return nil
        }
        return title.components(separatedBy: " ").first
    }

    private func setBusy(_ busy: Bool, status: String? = nil) {
        isBusy = busy
        if let status {
            statusLabel.stringValue = status
        }
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    @objc private func refreshAll() {
        guard !isBusy else { return }
        refreshDevices()
    }

    @objc private func deviceChanged() {
        guard !isBusy else { return }
        if selectedSerial() != nil {
            loadDirectory(currentPath)
        } else {
            entries = []
            tableView.reloadData()
        }
    }

    private func refreshDevices() {
        guard !isBusy else { return }
        setBusy(true, status: "Checking connected devices...")

        ADBRunner.run(["devices", "-l"]) { [weak self] exitCode, stdout, stderr in
            guard let self else { return }
            self.devicePopup.removeAllItems()

            if exitCode != 0 {
                self.devicePopup.addItem(withTitle: "No device")
                self.entries = []
                self.tableView.reloadData()
                self.setBusy(false, status: "adb error: \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                return
            }

            let lines = stdout
                .components(separatedBy: .newlines)
                .dropFirst()
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            var items: [String] = []
            for line in lines {
                let parts = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                guard !parts.isEmpty else { continue }
                let serial = parts[0]
                let state = parts.count >= 2 ? parts[1] : ""
                items.append(state.isEmpty ? serial : "\(serial) (\(state))")
            }

            if items.isEmpty {
                self.devicePopup.addItem(withTitle: "No devices found")
                self.entries = []
                self.tableView.reloadData()
                self.setBusy(false, status: "Connect an Android device with USB Debugging enabled.")
                return
            }

            self.devicePopup.addItems(withTitles: items)
            self.setBusy(false)
            self.loadDirectory(self.currentPath)
        }
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func loadDirectory(_ path: String) {
        guard !isBusy else { return }
        guard let serial = selectedSerial() else {
            setBusy(false, status: "No device selected.")
            return
        }

        let targetPath = path.isEmpty ? "/" : path
        setBusy(true, status: "Listing \(targetPath)...")

        let args = ["-s", serial, "shell", "ls -la \(shellQuote(targetPath))"]
        ADBRunner.run(args) { [weak self] exitCode, stdout, stderr in
            guard let self else { return }
            let trimmedOut = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if exitCode != 0 && trimmedOut.isEmpty {
                self.setBusy(false, status: "Failed to list \(targetPath): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                return
            }

            self.currentPath = targetPath
            self.pathField.stringValue = targetPath
            self.entries = self.parseLsOutput(stdout)
            self.tableView.reloadData()
            self.setBusy(false, status: "\(self.entries.count) items in \(targetPath)")
        }
    }

    private func parseLsOutput(_ output: String) -> [RemoteEntry] {
        var result: [RemoteEntry] = []
        let lines = output.components(separatedBy: .newlines)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("total ") { continue }

            let parts = line.split(maxSplits: 7, omittingEmptySubsequences: true) { $0 == " " || $0 == "\t" }
            guard parts.count >= 8 else { continue }

            let perms = String(parts[0])
            let isDir = perms.hasPrefix("d")
            let isLink = perms.hasPrefix("l")
            let size = isDir ? "-" : String(parts[4])
            let date = "\(parts[5]) \(parts[6])"
            var name = String(parts[7])

            if isLink, let arrowRange = name.range(of: " -> ") {
                name = String(name[..<arrowRange.lowerBound])
            }
            if name == "." || name == ".." { continue }

            result.append(RemoteEntry(name: name, isDirectory: isDir, isSymlink: isLink, size: size, date: date))
        }

        result.sort { lhs, rhs in
            let lhsFolder = lhs.isDirectory || lhs.isSymlink
            let rhsFolder = rhs.isDirectory || rhs.isSymlink
            if lhsFolder != rhsFolder { return lhsFolder }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return result
    }

    private func joinRemote(_ base: String, _ name: String) -> String {
        if base == "/" { return "/\(name)" }
        return base.hasSuffix("/") ? "\(base)\(name)" : "\(base)/\(name)"
    }

    @objc private func pathEntered() {
        guard !isBusy else { return }
        let entered = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        loadDirectory(entered.isEmpty ? "/" : entered)
    }

    @objc private func goHome() {
        guard !isBusy else { return }
        loadDirectory("/storage/emulated/0")
    }

    @objc private func goUp() {
        guard !isBusy else { return }
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        loadDirectory(parent.isEmpty ? "/" : parent)
    }

    @objc private func rowDoubleClicked() {
        guard !isBusy else { return }
        let row = tableView.clickedRow
        guard row >= 0, row < entries.count else { return }
        let entry = entries[row]
        let target = joinRemote(currentPath, entry.name)

        if entry.isDirectory {
            loadDirectory(target)
        } else if entry.isSymlink {
            guard let serial = selectedSerial() else { return }
            setBusy(true, status: "Checking \(entry.name)...")
            ADBRunner.run(["-s", serial, "shell", "test -d \(shellQuote(target))"]) { [weak self] exitCode, _, _ in
                guard let self else { return }
                self.setBusy(false)
                if exitCode == 0 {
                    self.loadDirectory(target)
                } else {
                    self.statusLabel.stringValue = "\(entry.name) is not a directory."
                }
            }
        }
    }

    @objc private func pushFiles() {
        guard !isBusy else { return }
        guard let serial = selectedSerial() else {
            statusLabel.stringValue = "No device selected."
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Push to Android"

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let destDir = currentPath
        pushNext(urls: panel.urls, index: 0, serial: serial, remoteDir: destDir, succeededAny: false)
    }

    private func pushNext(urls: [URL], index: Int, serial: String, remoteDir: String, succeededAny: Bool) {
        if index >= urls.count {
            setBusy(false)
            loadDirectory(remoteDir)
            return
        }

        let url = urls[index]
        setBusy(true, status: "Pushing \(url.lastPathComponent) (\(index + 1)/\(urls.count))...")

        ADBRunner.run(["-s", serial, "push", url.path, remoteDir]) { [weak self] exitCode, _, stderr in
            guard let self else { return }
            if exitCode != 0 {
                self.setBusy(false, status: "Push failed (\(url.lastPathComponent)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                if succeededAny {
                    self.loadDirectory(remoteDir)
                }
                return
            }
            self.pushNext(urls: urls, index: index + 1, serial: serial, remoteDir: remoteDir, succeededAny: true)
        }
    }

    @objc private func pullSelected() {
        guard !isBusy else { return }
        guard let serial = selectedSerial() else {
            statusLabel.stringValue = "No device selected."
            return
        }

        let rows = tableView.selectedRowIndexes
        guard !rows.isEmpty else {
            statusLabel.stringValue = "Select one or more items to pull."
            return
        }

        let selectedEntries = rows.compactMap { $0 < entries.count ? entries[$0] : nil }
        guard !selectedEntries.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Pull Here"

        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        let destDir = destURL.path
        let fm = FileManager.default
        let collisions = selectedEntries.filter {
            fm.fileExists(atPath: (destDir as NSString).appendingPathComponent($0.name))
        }

        var itemsToPull = selectedEntries
        if !collisions.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Existing Files Found"
            alert.informativeText = "\(collisions.count) item(s) already exist in \(destDir). Overwrite them?"
            alert.addButton(withTitle: "Overwrite")
            alert.addButton(withTitle: "Skip Existing")
            alert.addButton(withTitle: "Cancel")

            let resp = alert.runModal()
            if resp == .alertThirdButtonReturn {
                return
            } else if resp == .alertSecondButtonReturn {
                let existingNames = Set(collisions.map(\.name))
                itemsToPull = selectedEntries.filter { !existingNames.contains($0.name) }
                if itemsToPull.isEmpty {
                    statusLabel.stringValue = "All selected items already exist locally."
                    return
                }
            }
        }

        pullNext(items: itemsToPull, index: 0, serial: serial, remoteDir: currentPath, destDir: destDir)
    }

    private func pullNext(items: [RemoteEntry], index: Int, serial: String, remoteDir: String, destDir: String) {
        if index >= items.count {
            setBusy(false, status: "Pulled \(items.count) item(s) to \(destDir)")
            return
        }

        let item = items[index]
        let remoteItemPath = joinRemote(remoteDir, item.name)
        setBusy(true, status: "Pulling \(item.name) (\(index + 1)/\(items.count))...")

        ADBRunner.run(["-s", serial, "pull", remoteItemPath, destDir]) { [weak self] exitCode, _, stderr in
            guard let self else { return }
            if exitCode != 0 {
                self.setBusy(false, status: "Pull failed (\(item.name)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                return
            }
            self.pullNext(items: items, index: index + 1, serial: serial, remoteDir: remoteDir, destDir: destDir)
        }
    }

    @objc private func createFolder() {
        guard !isBusy else { return }
        guard let serial = selectedSerial() else {
            statusLabel.stringValue = "No device selected."
            return
        }

        let alert = NSAlert()
        alert.messageText = "New Folder"
        alert.informativeText = "Enter folder name:"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = input
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let folderName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folderName.isEmpty else { return }

        let target = joinRemote(currentPath, folderName)
        let dirToReload = currentPath
        setBusy(true, status: "Creating \(folderName)...")

        ADBRunner.run(["-s", serial, "shell", "mkdir -p \(shellQuote(target))"]) { [weak self] exitCode, _, stderr in
            guard let self else { return }
            self.setBusy(false)
            if exitCode != 0 {
                self.statusLabel.stringValue = "Create folder failed: \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
                return
            }
            self.loadDirectory(dirToReload)
        }
    }

    @objc private func deleteSelected() {
        guard !isBusy else { return }
        guard let serial = selectedSerial() else {
            statusLabel.stringValue = "No device selected."
            return
        }

        let rows = tableView.selectedRowIndexes
        guard !rows.isEmpty else { return }

        let names = rows.compactMap { $0 < entries.count ? entries[$0].name : nil }
        guard !names.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = "Delete \(names.count) item(s)?"
        alert.informativeText = "This will permanently delete the selected item(s) on the Android device."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let dirToReload = currentPath
        let quotedTargets = names.map { shellQuote(joinRemote(dirToReload, $0)) }.joined(separator: " ")
        setBusy(true, status: "Deleting...")

        ADBRunner.run(["-s", serial, "shell", "rm -rf \(quotedTargets)"]) { [weak self] exitCode, _, stderr in
            guard let self else { return }
            self.setBusy(false)
            if exitCode != 0 {
                self.statusLabel.stringValue = "Delete failed: \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
                return
            }
            self.loadDirectory(dirToReload)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < entries.count, let colId = tableColumn?.identifier else { return nil }
        let entry = entries[row]

        let text: String
        switch colId.rawValue {
        case "name":
            if entry.isDirectory {
                text = "📁 \(entry.name)"
            } else if entry.isSymlink {
                text = "🔗 \(entry.name)"
            } else {
                text = "📄 \(entry.name)"
            }
        case "size":
            text = entry.size
        case "date":
            text = entry.date
        default:
            text = ""
        }

        let cellId = NSUserInterfaceItemIdentifier("Cell_\(colId.rawValue)")
        if let existing = tableView.makeView(withIdentifier: cellId, owner: nil) as? NSTextField {
            existing.stringValue = text
            return existing
        }

        let field = NSTextField(labelWithString: text)
        field.identifier = cellId
        field.lineBreakMode = .byTruncatingTail
        return field
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)
app.run()
