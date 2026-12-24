import AppKit
import Foundation
import CoreGraphics
import ServiceManagement

private struct RecentDownloadCandidate {
    let file: FileCandidate
    let detectedAt: Date
}

private enum SilentAirDropSettingsError: LocalizedError {
    case launchAtLoginUnavailable
    case launchAtLoginChangeFailed

    var errorDescription: String? {
        switch self {
        case .launchAtLoginUnavailable:
            return "Launch at login is unavailable. Build and run SilentAirDrop as a signed app bundle, then try again."
        case .launchAtLoginChangeFailed:
            return "macOS did not apply the Launch at Login change. Please try again in System Settings."
        }
    }
}

class SilentAirDropApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var isEnabled = true
    private var lastValidApp: NSRunningApplication?
    private let downloadsPath: URL
    private let resolvedDownloadsPath: String
    private var lastFileChangeTime: Date = Date.distantPast
    private var recentDownloadCandidates: [String: RecentDownloadCandidate] = [:]
    private var knownDownloadPaths = Set<String>()
    private var hasInitializedDownloadSnapshot = false
    private var hasStartedMonitoring = false
    private var eventStream: FSEventStreamRef?
    private var fileBehaviorPolicy: FileBehaviorPolicy
    private var settingsWindowController: SettingsWindowController?
    private var finderEvaluationGeneration = 0
    private var ignoredActivation: (pid: pid_t, until: Date)?
    private let appleScriptQueue = DispatchQueue(label: "com.gaptriko.silentairdrop.applescript", qos: .userInitiated)
    private let fileChangeWindow: TimeInterval = 5.0
    private let transferBatchQuietPeriod: TimeInterval = 0.5
    
    // Settings keys
    private let kEnabledKey = "SilentAirDropEnabled"
    private let kHideIconKey = "SilentAirDropHideIcon"
    
    override init() {
        let downloadsURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        downloadsPath = downloadsURL
        resolvedDownloadsPath = downloadsURL.resolvingSymlinksInPath().standardizedFileURL.path
        fileBehaviorPolicy = FileBehaviorPolicy.load()
        super.init()
        
        isEnabled = UserDefaults.standard.object(forKey: kEnabledKey) as? Bool ?? true
        
        setupNotificationObservers()
    }

    deinit {
        tearDownFSEvents()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        
        // Hiding the icon lasts until the next launch, which guarantees a
        // recovery path without requiring Terminal or deleting preferences.
        if UserDefaults.standard.bool(forKey: kHideIconKey) {
            UserDefaults.standard.set(false, forKey: kHideIconKey)
        }
        setupMenuBar()

        let isTrusted = AXIsProcessTrusted()
        let welcomeKey = "WelcomeShownV3"
        if !isTrusted && !UserDefaults.standard.bool(forKey: welcomeKey) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.showWelcomeAlert(welcomeKey: welcomeKey)
                self.startDownloadMonitoringIfNeeded()
                self.promptForAccessibilityIfNeeded()
            }
        } else {
            startDownloadMonitoringIfNeeded()
            if !isTrusted {
                promptForAccessibilityIfNeeded()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        tearDownFSEvents()
    }

    private func startDownloadMonitoringIfNeeded() {
        guard !hasStartedMonitoring else {
            return
        }
        hasStartedMonitoring = true
        initializeDownloadSnapshot()
        setupFSEvents()
        // Close the snapshot-to-stream gap: anything created while the stream
        // was being installed is recovered here and later event callbacks dedupe it.
        rescanDownloadsForNewCandidates(detectedAt: Date())
    }

    private func showWelcomeAlert(welcomeKey: String) {
        let alert = NSAlert()
        alert.messageText = "Welcome to SilentAirDrop! 🚀"
        alert.informativeText = """
        To keep your workflow uninterrupted, SilentAirDrop needs two simple permissions:
        
        1. Access to the Downloads folder (to detect new files).
        2. Accessibility permissions (to prevent Finder from stealing focus).
        
        Click 'Let's Go!' and follow the system prompts.
        """
        alert.addButton(withTitle: "Let's Go!")
        
        if let icon = NSApp.applicationIconImage {
            alert.icon = icon
        }
        
        alert.runModal()
        UserDefaults.standard.set(true, forKey: welcomeKey)
    }

    private func promptForAccessibilityIfNeeded() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
    
    private func setupMenuBar() {
        if UserDefaults.standard.bool(forKey: kHideIconKey) {
            // Icon is hidden. We don't create statusItem.
            return
        }
        
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        }
        
        if let button = statusItem?.button {
            let image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "SilentAirDrop")
            image?.isTemplate = true
            button.image = image
        }
        
        updateMenu()
    }
    
    private func updateMenu() {
        let menu = NSMenu()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.2"
        menu.addItem(NSMenuItem(title: "SilentAirDrop v\(version)", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        
        // Status toggle
        let toggleItem = NSMenuItem(title: isEnabled ? "Status: ENABLED" : "Status: DISABLED", action: #selector(toggleStatus), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        
        statusItem?.menu = menu
        statusItem?.button?.alphaValue = isEnabled ? 1.0 : 0.4
    }
    
    @objc private func toggleStatus() {
        setEnabled(!isEnabled)
    }

    @objc private func showSettings() {
        let generalSettings = currentGeneralSettings()
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                policy: fileBehaviorPolicy,
                generalSettings: generalSettings
            ) { [weak self] policy, settings in
                try self?.apply(policy: policy, generalSettings: settings)
            }
        } else {
            settingsWindowController?.update(policy: fileBehaviorPolicy, generalSettings: generalSettings)
        }
        settingsWindowController?.showWindow(self)
    }

    // This allows showing the icon again when user opens the .app
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        setMenuBarIconVisible(true)
        showSettings()
        return true
    }

    private func currentGeneralSettings() -> GeneralSettings {
        let serviceStatus = SMAppService.mainApp.status
        let launchAtLogin: Bool
        let launchAtLoginRequiresApproval: Bool
        switch serviceStatus {
        case .enabled:
            launchAtLogin = true
            launchAtLoginRequiresApproval = false
        case .requiresApproval:
            launchAtLogin = true
            launchAtLoginRequiresApproval = true
        case .notRegistered, .notFound:
            launchAtLogin = false
            launchAtLoginRequiresApproval = false
        @unknown default:
            launchAtLogin = false
            launchAtLoginRequiresApproval = false
        }

        return GeneralSettings(
            isEnabled: isEnabled,
            launchAtLogin: launchAtLogin,
            launchAtLoginRequiresApproval: launchAtLoginRequiresApproval,
            launchAtLoginAvailability: launchAtLoginAvailability(for: serviceStatus),
            showMenuBarIcon: statusItem != nil
        )
    }

    private func launchAtLoginAvailability(
        for status: SMAppService.Status
    ) -> LaunchAtLoginAvailability {
        let bundleURL = Bundle.main.bundleURL
        let resolvedBundleURL = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let packageType = Bundle.main.object(forInfoDictionaryKey: "CFBundlePackageType") as? String
        let isApplicationBundle = resolvedBundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame
            && packageType == "APPL"
        let isInApplications = isApplicationBundle && isInstalledInApplications(resolvedBundleURL)

        // Keep registered services removable even if this copy was moved or
        // launched from somewhere temporary.
        if status == .enabled || status == .requiresApproval {
            if isInApplications {
                return .available
            }
            return .removableOnly(
                reason: "SilentAirDrop is outside Applications. You can turn Launch at Login off here; move and reopen the app before enabling it again."
            )
        }

        guard isApplicationBundle else {
            return .unavailable(reason: "Build and open SilentAirDrop.app to enable Launch at Login.")
        }

        guard isInApplications else {
            return .unavailable(
                reason: "Move SilentAirDrop.app to your Applications folder, then reopen it to enable Launch at Login."
            )
        }

        switch status {
        case .notRegistered:
            return .available
        case .notFound:
            return .unavailable(
                reason: "macOS could not find a Launch at Login service for this copy of SilentAirDrop."
            )
        case .enabled, .requiresApproval:
            return .available
        @unknown default:
            return .unavailable(
                reason: "Launch at Login is unavailable because macOS returned an unknown service status."
            )
        }
    }

    private func isInstalledInApplications(_ bundleURL: URL) -> Bool {
        let fileManager = FileManager.default
        let applicationDirectories = fileManager.urls(
            for: .applicationDirectory,
            in: [.localDomainMask, .userDomainMask]
        )

        let resolvedBundleURL = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        return applicationDirectories.contains { directoryURL in
            var relationship = FileManager.URLRelationship.other
            do {
                try fileManager.getRelationship(
                    &relationship,
                    ofDirectoryAt: directoryURL.resolvingSymlinksInPath().standardizedFileURL,
                    toItemAt: resolvedBundleURL
                )
                return relationship == .contains
            } catch {
                return false
            }
        }
    }

    private func apply(policy: FileBehaviorPolicy, generalSettings: GeneralSettings) throws {
        let currentSettings = currentGeneralSettings()
        if currentSettings.launchAtLogin != generalSettings.launchAtLogin {
            if generalSettings.launchAtLogin,
               !currentSettings.launchAtLoginAvailability.allowsEnabling {
                throw SilentAirDropSettingsError.launchAtLoginUnavailable
            }
            try setLaunchAtLogin(generalSettings.launchAtLogin)
        }

        policy.save()
        fileBehaviorPolicy = policy
        setEnabled(generalSettings.isEnabled)
        setMenuBarIconVisible(generalSettings.showMenuBarIcon)
    }

    private func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: kEnabledKey)
        updateMenu()
    }

    private func setLaunchAtLogin(_ shouldLaunch: Bool) throws {
        let service = SMAppService.mainApp

        if shouldLaunch {
            switch service.status {
            case .enabled:
                return
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
                return
            case .notRegistered:
                try service.register()
            case .notFound:
                throw SilentAirDropSettingsError.launchAtLoginUnavailable
            @unknown default:
                throw SilentAirDropSettingsError.launchAtLoginUnavailable
            }

            switch service.status {
            case .enabled:
                return
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
                return
            case .notRegistered, .notFound:
                throw SilentAirDropSettingsError.launchAtLoginUnavailable
            @unknown default:
                throw SilentAirDropSettingsError.launchAtLoginUnavailable
            }
        }

        switch service.status {
        case .enabled, .requiresApproval:
            try service.unregister()
        case .notRegistered, .notFound:
            return
        @unknown default:
            return
        }

        switch service.status {
        case .notRegistered, .notFound:
            return
        case .enabled, .requiresApproval:
            throw SilentAirDropSettingsError.launchAtLoginChangeFailed
        @unknown default:
            throw SilentAirDropSettingsError.launchAtLoginChangeFailed
        }
    }

    private func setMenuBarIconVisible(_ visible: Bool) {
        UserDefaults.standard.set(!visible, forKey: kHideIconKey)

        if visible {
            setupMenuBar()
            return
        }

        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func canonicalDownloadURL(for fileName: String) -> URL {
        return URL(fileURLWithPath: resolvedDownloadsPath).appendingPathComponent(fileName)
    }

    private func initializeDownloadSnapshot() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: downloadsPath,
            includingPropertiesForKeys: nil
        ) else {
            return
        }

        knownDownloadPaths = Set(urls.map { canonicalDownloadURL(for: $0.lastPathComponent).path })
        hasInitializedDownloadSnapshot = true
    }

    private func setupFSEvents() {
        let pathString = resolvedDownloadsPath
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        var eventContext = FSEventStreamContext(version: 0, info: context, retain: nil, release: nil, copyDescription: nil)
        let paths = [pathString] as CFArray

        let streamFlags = UInt32(kFSEventStreamCreateFlagFileEvents)
            | UInt32(kFSEventStreamCreateFlagUseCFTypes)
            | UInt32(kFSEventStreamCreateFlagNoDefer)
            | UInt32(kFSEventStreamCreateFlagWatchRoot)

        guard let stream = FSEventStreamCreate(nil, { (_, clientCallBackInfo, numEvents, eventPaths, eventFlags, _) in
            guard let clientCallBackInfo else {
                return
            }

            let watcher = Unmanaged<SilentAirDropApp>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let paths = (cfPaths as NSArray) as? [String] else {
                return
            }

            let eventCount = min(Int(numEvents), paths.count)
            var flags: [FSEventStreamEventFlags] = []
            flags.reserveCapacity(eventCount)
            for index in 0..<eventCount {
                flags.append(eventFlags[index])
            }

            watcher.handleFileSystemEvents(
                paths: Array(paths.prefix(eventCount)),
                flags: flags,
                detectedAt: Date()
            )
        }, &eventContext, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, streamFlags) else {
            print("Failed to create FSEventStream")
            return
        }

        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        guard FSEventStreamStart(stream) else {
            print("Failed to start FSEventStream")
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        eventStream = stream
    }

    private func tearDownFSEvents() {
        guard let eventStream else {
            return
        }

        FSEventStreamStop(eventStream)
        FSEventStreamInvalidate(eventStream)
        FSEventStreamRelease(eventStream)
        self.eventStream = nil
    }

    private func handleFileSystemEvents(
        paths: [String],
        flags: [FSEventStreamEventFlags],
        detectedAt: Date
    ) {
        pruneRecentDownloadCandidates(at: detectedAt)

        let eventCount = min(paths.count, flags.count)
        let relevantChangeFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
        let droppedEventFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
        var needsRescan = false

        for index in 0..<eventCount {
            let eventFlags = flags[index]
            if eventFlags & droppedEventFlags != 0 {
                needsRescan = true
                continue
            }

            let rawURL = URL(fileURLWithPath: paths[index]).standardizedFileURL
            let parentPath = rawURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            guard parentPath == resolvedDownloadsPath else {
                continue
            }

            let url = canonicalDownloadURL(for: rawURL.lastPathComponent)
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if !exists {
                // Rename or coalesced remove+create events can include the old name as well
                // as the final one; treat as removed only when it no longer exists on disk.
                knownDownloadPaths.remove(url.path)
                recentDownloadCandidates.removeValue(forKey: url.path)
                continue
            }

            knownDownloadPaths.insert(url.path)
            guard eventFlags & relevantChangeFlags != 0,
                  !shouldIgnoreDownloadEvent(for: url) else {
                continue
            }

            recordDownloadCandidate(url: url, isDirectory: isDirectory.boolValue, detectedAt: detectedAt)
        }

        if needsRescan {
            rescanDownloadsForNewCandidates(detectedAt: detectedAt)
        }
    }

    private func recordDownloadCandidate(url: URL, isDirectory: Bool, detectedAt: Date) {
        if lastFileChangeTime != .distantPast,
           detectedAt.timeIntervalSince(lastFileChangeTime) > transferBatchQuietPeriod {
            recentDownloadCandidates.removeAll()
        }

        let file = FileCandidate(url: url, isDirectory: isDirectory)
        recentDownloadCandidates[url.path] = RecentDownloadCandidate(file: file, detectedAt: detectedAt)
        lastFileChangeTime = detectedAt
    }

    private func rescanDownloadsForNewCandidates(detectedAt: Date) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: downloadsPath,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else {
            return
        }

        let standardizedURLs = urls.map { canonicalDownloadURL(for: $0.lastPathComponent) }
        let currentPaths = Set(standardizedURLs.map(\.path))
        guard hasInitializedDownloadSnapshot else {
            knownDownloadPaths = currentPaths
            hasInitializedDownloadSnapshot = true
            return
        }

        let newURLs = standardizedURLs.filter { !knownDownloadPaths.contains($0.path) }
        knownDownloadPaths = currentPaths

        for url in newURLs where !shouldIgnoreDownloadEvent(for: url) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                continue
            }
            recordDownloadCandidate(url: url, isDirectory: isDirectory.boolValue, detectedAt: detectedAt)
        }
    }

    private func shouldIgnoreDownloadEvent(for url: URL) -> Bool {
        let fileName = url.lastPathComponent.lowercased()
        if fileName == ".ds_store" || fileName == ".localized" {
            return true
        }

        let temporarySuffixes = [".crdownload", ".download", ".part"]
        return temporarySuffixes.contains(where: fileName.hasSuffix)
    }

    private func pruneRecentDownloadCandidates(at date: Date) {
        recentDownloadCandidates = recentDownloadCandidates.filter {
            date.timeIntervalSince($0.value.detectedAt) < fileChangeWindow
                && FileManager.default.fileExists(atPath: $0.value.file.url.path)
        }
    }

    private func recentFiles(at date: Date) -> [FileCandidate] {
        pruneRecentDownloadCandidates(at: date)
        return recentDownloadCandidates.values.map(\.file)
    }

    private func consumeRecentDownloadCandidates() {
        recentDownloadCandidates.removeAll()
        lastFileChangeTime = .distantPast
    }

    private func setupNotificationObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appDidActivate), name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc func appDidActivate(notification: NSNotification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }

        if app.bundleIdentifier == "com.apple.finder" {
            let now = Date()
            let timeSinceFileChange = now.timeIntervalSince(lastFileChangeTime)
            let idleAtActivation = min(
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
            )

            let files = recentFiles(at: now)
            let fileBehavior = files.isEmpty ? fileBehaviorPolicy.defaultBehavior : fileBehaviorPolicy.behavior(for: files)

            let hasRecentFiles = !files.isEmpty
            let isRecentAirDrop = hasRecentFiles && timeSinceFileChange >= 0 && timeSinceFileChange < 4.0
            let isIdleRecent = hasRecentFiles && timeSinceFileChange >= 0 && timeSinceFileChange < fileChangeWindow && idleAtActivation > 0.4

            if isEnabled && (isRecentAirDrop || isIdleRecent) && fileBehavior == .keepFinderClosed {
                if let lastApp = lastValidApp,
                   !lastApp.isTerminated,
                   let bid = lastApp.bundleIdentifier,
                   bid != "com.apple.finder",
                   bid != Bundle.main.bundleIdentifier {
                    ignoredActivation = (pid: lastApp.processIdentifier, until: now.addingTimeInterval(0.5))
                    let activated: Bool
                    if #available(macOS 14.0, *) {
                        activated = lastApp.activate()
                    } else {
                        activated = lastApp.activate(options: [.activateIgnoringOtherApps])
                    }
                    if !activated {
                        ignoredActivation = nil
                        app.hide()
                    }
                } else {
                    app.hide()
                }
                let generation = finderEvaluationGeneration
                let isAXTrusted = AXIsProcessTrusted()
                var closedAnyViaAX = self.closeDownloadsWindow(finder: app, allowAppleScriptFallback: !isAXTrusted)
                if isAXTrusted {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak app] in
                        guard let self,
                              let finder = app,
                              self.isEnabled,
                              self.finderEvaluationGeneration == generation,
                              !finder.isTerminated else {
                            return
                        }
                        if self.closeDownloadsWindow(finder: finder, allowAppleScriptFallback: false) {
                            closedAnyViaAX = true
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak app] in
                        guard let self,
                              let finder = app,
                              self.isEnabled,
                              self.finderEvaluationGeneration == generation,
                              !finder.isTerminated else {
                            return
                        }
                        _ = self.closeDownloadsWindow(finder: finder, allowAppleScriptFallback: !closedAnyViaAX)
                    }
                }
                consumeRecentDownloadCandidates()
            } else {
                lastValidApp = app
            }
        } else {
            if let ignored = ignoredActivation,
               ignored.pid == app.processIdentifier,
               Date() <= ignored.until {
                ignoredActivation = nil
            } else {
                ignoredActivation = nil
                finderEvaluationGeneration += 1
            }
            lastValidApp = app
        }
    }

    @discardableResult
    private func closeDownloadsWindow(finder: NSRunningApplication, allowAppleScriptFallback: Bool) -> Bool {
        let localizedDownloads = FileManager.default.displayName(atPath: downloadsPath.path)
        var closedAny = false

        if AXIsProcessTrusted() {
            let finderElement = AXUIElementCreateApplication(finder.processIdentifier)
            var windowsValue: AnyObject?
            let windowsStatus = AXUIElementCopyAttributeValue(finderElement, kAXWindowsAttribute as CFString, &windowsValue)

            if windowsStatus == .success, let windows = windowsValue as? [AXUIElement] {
                for window in windows {
                    var titleValue: AnyObject?
                    guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue) == .success else {
                        continue
                    }
                    let title = titleValue as? String ?? ""
                    if title == localizedDownloads || title == "Downloads" || title == "Загрузки" {
                        var closeButtonVal: AnyObject?
                        if AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &closeButtonVal) == .success,
                           let closeButtonVal,
                           CFGetTypeID(closeButtonVal) == AXUIElementGetTypeID() {
                            let closeButton = closeButtonVal as! AXUIElement
                            let res = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
                            if res == .success {
                                closedAny = true
                            }
                        }
                    }
                }
            }
        }

        if !closedAny && allowAppleScriptFallback {
            closeDownloadsWindowViaAppleScript(localizedDownloads: localizedDownloads)
        }

        return closedAny
    }

    private func escapeAppleScriptString(_ value: String) -> String {
        return value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func closeDownloadsWindowViaAppleScript(localizedDownloads: String) {
        let escapedDownloads = escapeAppleScriptString(localizedDownloads)
        let script = """
        tell application "Finder"
            repeat with w in (get every window)
                try
                    set wn to name of w
                    if wn is "\(escapedDownloads)" or wn is "Downloads" or wn is "Загрузки" then
                        close w
                    end if
                end try
            end repeat
        end tell
        """
        appleScriptQueue.async {
            if let appleScript = NSAppleScript(source: script) {
                var error: NSDictionary?
                appleScript.executeAndReturnError(&error)
                if let error {
                    NSLog("SilentAirDrop: AppleScript failed to close Downloads window: %@", error)
                }
            } else {
                NSLog("SilentAirDrop: Failed to create NSAppleScript for closing Downloads window")
            }
        }
    }
}

let app = NSApplication.shared
let delegate = SilentAirDropApp()
app.delegate = delegate
app.run()
