import Cocoa
import Combine
import SwiftUI
import ServiceManagement
import Sparkle
import NookSurface
import KeyboardShortcuts

extension Notification.Name {
    static let checkForBurritoUpdates = Notification.Name("CheckForBurritoUpdates")
    static let showBurritoDropZone = Notification.Name("ShowBurritoDropZone")
    static let showBurritoSettings = Notification.Name("ShowBurritoSettings")
}

extension KeyboardShortcuts.Name {
    /// Converts the Finder selection to its high-quality format (PNG, MP4, PDF).
    static let optimizeSelection = Self(
        "optimizeSelection",
        default: .init(.b, modifiers: [.option])
    )
    /// Converts the Finder selection to its web format (WebP, WebM, PDF).
    static let optimizeSelectionForWeb = Self(
        "optimizeSelectionForWeb",
        default: .init(.b, modifiers: [.option, .shift])
    )
    /// Converts the Finder selection to its web format and uploads it to ImageKit.
    static let uploadSelection = Self(
        "uploadSelection",
        default: .init(.b, modifiers: [.option, .control])
    )
}

private typealias BurritoNook = Nook<NotchShelfView, EmptyView, EmptyView>

/// Which displays Burrito puts a shelf on.
enum DisplayScope: String, CaseIterable {
    /// No shelf anywhere: Burrito runs from Raycast and the menu bar.
    case off
    case builtIn
    case external
    case both

    static let storageKey = "notchDisplayScope"

    /// Read from defaults, falling back to every display.
    static var current: DisplayScope {
        DisplayScope(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .both
    }

    var title: String {
        switch self {
        case .off: "Off"
        case .builtIn: "Built-in Display"
        case .external: "External Monitor"
        case .both: "All Displays"
        }
    }

    func includes(displayID: CGDirectDisplayID) -> Bool {
        switch self {
        case .off: false
        case .both: true
        case .builtIn: CGDisplayIsBuiltin(displayID) != 0
        case .external: CGDisplayIsBuiltin(displayID) == 0
        }
    }

    var showsShelf: Bool { self != .off }

    /// This option needs an external monitor to resolve to anything.
    var requiresExternalDisplay: Bool { self == .external }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value
    }

    /// `true` while any non-built-in display is attached.
    static var hasExternalDisplay: Bool {
        NSScreen.screens.contains { screen in
            guard let id = displayID(of: screen) else { return false }
            return CGDisplayIsBuiltin(id) == 0
        }
    }

    /// `true` when the stored choice currently resolves to no display at all - e.g.
    /// "External Monitor" with nothing plugged in.
    static var currentSelectionIsInactive: Bool {
        current.requiresExternalDisplay && !hasExternalDisplay
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Desired chrome presentation for one display. Requests coalesce onto the newest
    /// intent - see ``setIntent(_:on:)``.
    private enum ChromeIntent {
        case expanded
        case compact
    }

    /// NookSurface tags its panel with this accessibility identifier. It's the only
    /// public handle on the window, so it's how we recognize a panel resize that the
    /// package performed behind our back.
    private static let nookPanelIdentifier = "opennook.panel"

    private static let loginMenuItemTag = 7_001
    private static let copyLinksMenuItemTag = 7_002

    /// Let the menu bar settle after wake before replacing the icon.
    private static let statusItemRebuildDelay: TimeInterval = 2

    private var statusItemRebuild: DispatchWorkItem?

    /// ``watchStatusItem()`` samples Burrito's CPU time this often, and treats this share
    /// of one core, held for this many samples in a row while idle, as a stuck icon.
    private static let statusItemWatchInterval: TimeInterval = 10
    private static let stuckIconLoad = 0.05
    private static let stuckIconSamples = 3

    /// Set while the menu-bar icon shows a finished batch's result: `true` done, `false`
    /// failed.
    private var statusFlash: Bool?

    /// The ImageKit folder the running batch uploads to once it's optimized; nil for an
    /// ordinary batch.
    private var pendingUploadFolder: String?
    /// Lotties picked alongside images, uploaded as-is once the images are optimized.
    private var pendingPassthrough: [URL] = []
    /// Share of the current upload sent, shown as the menu-bar progress ring.
    private var uploadProgress: Double?
    /// Kept so the menu can copy them again after the toast is gone.
    private var statusFlashReset: DispatchWorkItem?
    private static let statusFlashDuration: TimeInterval = 3

    /// Backstop cadence for ``sweepOrphanPanels()``.
    private static let orphanSweepInterval: TimeInterval = 3

    /// Slack around the expanded chrome inside which an incoming file drag pre-opens the
    /// notch, so the drop target is on screen before the pointer arrives. Applied to the
    /// real chrome rect rather than describing a box of its own - see
    /// ``dragApproachRegion(on:)``.
    private static let dragApproachMargin = NSEdgeInsets(top: 0, left: 56, bottom: 44, right: 56)

    private let processor = ImageProcessor()
    private let notchInteraction = NotchInteractionModel()
    private var nooks: [CGDirectDisplayID: BurritoNook] = [:]
    private var nookCancellables: [CGDirectDisplayID: Set<AnyCancellable>] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var chromeIntents: [CGDirectDisplayID: ChromeIntent] = [:]
    private var chromeDrivers: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var geometryTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var draggingDisplays = Set<CGDirectDisplayID>()
    private var earlyDragActive = false
    private let dragPasteboard = NSPasteboard(name: .drag)
    private var dragPasteboardChangeCount = 0
    private var earlyFileDragDetected = false
    private var earlyDragMonitors: [Any] = []
    private var dragPollTimer: Timer?
    private let updates = UpdateModel()

    /// Lazy so it can hand `updates` to Sparkle as its delegate - a stored property's
    /// initializer can't reference another one.
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: updates,
        userDriverDelegate: nil
    )

    private lazy var settingsWindow = SettingsWindowController(updates: updates)

    private let toast = StatusToast()

    var statusItem: NSStatusItem!
    var rightClickMenu: NSMenu!

    func applicationDidFinishLaunching(_ notification: Notification) {
        updates.attach(updaterController)
        setupEntryPoints()
        adoptBalancedEngineDefaultIfNeeded()
        setupNotches()
        setupPresentationObservers()
        setupStatusItem()
        watchStatusItem()
        showNotch()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(checkForUpdates),
            name: .checkForBurritoUpdates,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(showSettings),
            name: .showBurritoSettings,
            object: nil
        )

        // Both full system wakes and display-only wakes (36 of the latter in four days
        // on one machine) re-establish the menu bar's remote rendering contexts.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(self, selector: #selector(scheduleStatusItemRebuild), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        endEarlyDragPolling()
        for monitor in earlyDragMonitors { NSEvent.removeMonitor(monitor) }
        earlyDragMonitors.removeAll()
    }

    private func adoptBalancedEngineDefaultIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "didAdoptBalancedEngineDefault") else { return }
        defaults.set("balanced", forKey: "enginePreset")
        defaults.set(true, forKey: "didAdoptBalancedEngineDefault")
    }

    private func setupNotches() {
        syncNooks()
    }

    /// Displays that should currently carry a shelf: attached, and permitted by the
    /// user's ``DisplayScope``.
    private func eligibleDisplayIDs() -> Set<CGDirectDisplayID> {
        guard DisplayScope.current.showsShelf else { return [] }

        let attached = Set(NSScreen.screens.compactMap(displayID(for:)))
        let scoped = attached.filter { DisplayScope.current.includes(displayID: $0) }

        // "External Monitor" with nothing plugged in shows the shelf on what is attached
        // rather than nowhere; the moment a monitor appears, `syncNooks` moves it there.
        // Turning the shelf off is what `.off` is for.
        return scoped.isEmpty ? attached : scoped
    }

    /// Bring `nooks` in line with the eligible displays - the single reconciliation point
    /// for launch, display changes, and the user changing the display setting.
    ///
    /// Only the difference is acted on. Rebuilding every nook on any change is what used
    /// to hang the app: `hide()` defers indefinitely while the pointer is over the chrome
    /// (`.keepVisible` polls until it leaves), so a display change with the pointer on the
    /// notch stalled the rebuild and the notch never came back until relaunch.
    private func syncNooks() {
        let eligible = eligibleDisplayIDs()

        for (displayID, nook) in nooks where !eligible.contains(displayID) {
            retire(nook, on: displayID)
        }

        for displayID in eligible where nooks[displayID] == nil {
            nooks[displayID] = makeNook(for: displayID)
            setIntent(.compact, on: displayID)
        }

        sweepOrphanPanels()
    }

    /// Build the nook for one display.
    ///
    /// Keyed on `displayID`, never on a captured `NSScreen`: AppKit replaces its
    /// `NSScreen` instances on every screen-parameter change and NookSurface compares
    /// screens by object identity, so a captured instance silently stops matching and
    /// makes the package rebuild its window on every expand.
    private func makeNook(for displayID: CGDirectDisplayID) -> BurritoNook {
        let processor = processor
        let interaction = notchInteraction

        // `[.keepVisible]` rather than the default `.all`: `.all` also includes
        // `.hapticFeedback`, which fires a trackpad haptic on every hover transition and
        // buzzes continuously as the pointer crosses the chrome edge.
        let nook = BurritoNook(hoverBehavior: [.keepVisible]) {
            NotchShelfView(
                processor: processor,
                interaction: interaction,
                requestExpansion: { [weak self] in self?.setIntent(.expanded, on: displayID) }
            )
        } compactLeading: {
            EmptyView()
        } compactTrailing: {
            EmptyView()
        }

        // `.notch` rather than `.auto`: `.auto` resolves to the floating pill on any
        // display without a physical notch, which is why an external monitor showed a
        // free-floating rounded panel. `.notch` hangs the eared shape off the bare menu
        // bar instead, so every display reads as a notch.
        nook.presentation = .notch
        nook.screenProvider = { [weak self] in self?.liveScreen(for: displayID) }
        nook.chromeAppearance = NSAppearance(named: .darkAqua)
        nook.backdrop = .vibrancy(.init(
            material: .hudWindow,
            blendingMode: .behindWindow,
            darkenOpacity: 0.52
        ))

        nook.onFileDrop = { [weak self] urls in
            guard let self,
                  !urls.isEmpty,
                  !processor.isBatchRunning,
                  !interaction.isDraggingResults,
                  !self.containsCurrentOutput(urls) else { return false }
            processor.processDroppedURLs(urls, strategy: self.dropStrategyAtPointer())
            return true
        }

        nook.$isDragInFlight
            .removeDuplicates()
            .sink { [weak self] active in self?.setDragTracking(active, on: displayID) }
            .store(in: &nookCancellables[displayID, default: []])

        // Every signal that can change the chrome's rendered size, funnelled into one
        // geometry pass. NookSurface publishes no "window rebuilt" event, so this covers
        // the state-, hover-, and drag-driven paths; `observePanelResizes()` catches the
        // rebuilds that publish nothing at all.
        Publishers.Merge4(
            nook.$state.map { _ in () },
            nook.$isHovering.map { _ in () },
            nook.$isDragInFlight.map { _ in () },
            nook.$isLayoutGraceActive.map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self, weak nook] _ in
            guard let self, let nook else { return }
            self.scheduleChromeGeometry(for: nook, displayID: displayID)
        }
        .store(in: &nookCancellables[displayID, default: []])

        return nook
    }

    private func setupPresentationObservers() {
        notchInteraction.$isChoosingFormat
            .removeDuplicates()
            .sink { [weak self] choosing in
                self?.updateDragPresentation(choosing: choosing)
            }
            .store(in: &cancellables)

        notchInteraction.$isPinned
            .removeDuplicates()
            .sink { [weak self] pinned in
                guard let self else { return }
                // `updateDragPresentation` already drives the collapse on unpin; the
                // separate `collapseAfterUnpin` it used to be paired with issued a
                // second, competing transition for the same event.
                self.updateDragPresentation(pinned: pinned)
                if pinned {
                    self.showNotch(expanded: true, on: self.screen(containing: NSEvent.mouseLocation))
                }
            }
            .store(in: &cancellables)

        processor.$isProcessing
            .removeDuplicates()
            .sink { [weak self] processing in self?.setProcessingPresentation(processing) }
            .store(in: &cancellables)

        observeBatches()
        observeDisplayScope()
        observePanelResizes()
        setupEarlyDragMonitors()
    }

    /// Menu-bar progress while a batch runs, and a notification when one finishes with the
    /// shelf switched off.
    private func observeBatches() {
        // `receive(on:)` hops past `@Published`'s will-set, so the processor's computed
        // state (progress, counts) already reflects the new value when this runs.
        Publishers.CombineLatest(processor.$isBatchRunning, processor.$jobs)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.renderStatusIcon() }
            .store(in: &cancellables)

        processor.$isBatchRunning
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            // One hop further: the processor copies results to the clipboard just after
            // clearing `isBatchRunning`.
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.batchDidFinish() }
            }
            .store(in: &cancellables)
    }

    private func batchDidFinish() {
        if let folder = pendingUploadFolder {
            pendingUploadFolder = nil
            uploadBatchResults(to: folder)
            return
        }
        guard !DisplayScope.current.showsShelf, processor.totalCount > 0 else { return }

        // A toast under the icon rather than a system notification: macOS refuses
        // notifications from ad-hoc-signed apps (UNErrorDomain 1), and Burrito is one.
        let success = processor.failureCount == 0
        flashStatusIcon(success: success)
        if let button = statusItem?.button {
            toast.show(
                success: success,
                title: processor.resultSummary,
                detail: processor.resultsCopied ? "Copied" : processor.resultDetail,
                below: button,
                reveal: processor.outputURLs
            )
        }

        // Nothing will ever show these results, and they would greet the user if the
        // shelf were switched back on later.
        processor.dismissBatchResults()
    }

    private func renderStatusIcon() {
        guard let button = statusItem?.button else { return }
        if processor.isBatchRunning {
            button.image = Self.progressIcon(processor.batchProgress)
        } else if let uploadProgress {
            button.image = Self.progressIcon(uploadProgress)
        } else if let flash = statusFlash {
            button.image = NSImage(
                systemSymbolName: flash ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                accessibilityDescription: flash ? "Done" : "Failed"
            )
        } else {
            button.image = Self.menuBarIcon()
        }
    }

    /// Show a brief done/failed mark in place of the icon.
    private func flashStatusIcon(success: Bool) {
        statusFlashReset?.cancel()
        statusFlash = success
        renderStatusIcon()

        let reset = DispatchWorkItem { [weak self] in
            self?.statusFlash = nil
            self?.renderStatusIcon()
        }
        statusFlashReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusFlashDuration, execute: reset)
    }

    private static func menuBarIcon() -> NSImage? {
        if let icon = NSImage(named: "MenuIcon")?.copy() as? NSImage {
            icon.isTemplate = true
            icon.size = NSSize(width: 18, height: 18)
            return icon
        }
        return NSImage(systemSymbolName: "star.fill", accessibilityDescription: "Burrito")
    }

    /// A template progress ring, so it follows the menu bar's light/dark appearance.
    private static func progressIcon(_ progress: Double) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let ring = rect.insetBy(dx: 2.5, dy: 2.5)

            let track = NSBezierPath(ovalIn: ring)
            track.lineWidth = 2
            NSColor.black.withAlphaComponent(0.25).setStroke()
            track.stroke()

            // A sliver at 0% so a just-started batch still reads as "working".
            let fraction = min(max(progress, 0.06), 1)
            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: NSPoint(x: rect.midX, y: rect.midY),
                radius: ring.width / 2,
                startAngle: 90,
                endAngle: 90 - (360 * fraction),
                clockwise: true
            )
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Ways in that don't need the shelf

    /// Finder Quick Actions (Services) and the global shortcuts.
    private func setupEntryPoints() {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        KeyboardShortcuts.onKeyUp(for: .optimizeSelection) { [weak self] in
            self?.optimizeFinderSelection(strategy: .highQuality)
        }
        KeyboardShortcuts.onKeyUp(for: .optimizeSelectionForWeb) { [weak self] in
            self?.optimizeFinderSelection(strategy: .webOptimized)
        }
        KeyboardShortcuts.onKeyUp(for: .uploadSelection) { [weak self] in
            self?.withFinderSelection { self?.startUpload($0) }
        }
    }

    /// Start a batch from outside the shelf. Results go to the clipboard, like the Raycast
    /// commands.
    @discardableResult
    private func startExternalBatch(_ urls: [URL], strategy: ProcessingStrategy, copyResults: Bool) -> Bool {
        guard !urls.isEmpty,
              !processor.isBatchRunning,
              !notchInteraction.isDraggingResults,
              !containsCurrentOutput(urls) else {
            NSSound.beep()
            return false
        }
        processor.processDroppedURLs(urls, strategy: strategy, copyResultsOnSuccess: copyResults)
        return true
    }

    // Finder → right-click → Quick Actions. Declared under NSServices in Info.plist.
    @objc(optimizeFiles:userData:error:)
    func optimizeFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        startExternalBatch(Self.fileURLs(on: pboard), strategy: .highQuality, copyResults: true)
    }

    @objc(optimizeFilesForWeb:userData:error:)
    func optimizeFilesForWeb(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        startExternalBatch(Self.fileURLs(on: pboard), strategy: .webOptimized, copyResults: true)
    }

    @objc(uploadFiles:userData:error:)
    func uploadFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = Self.fileURLs(on: pboard)
        // Off the service call: the folder prompt is modal, and Finder waits on the call.
        DispatchQueue.main.async { self.startUpload(urls) }
    }

    private static func fileURLs(on pboard: NSPasteboard) -> [URL] {
        (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// The global shortcut: whatever is selected in Finder, the same set the Raycast
    /// commands act on.
    private func optimizeFinderSelection(strategy: ProcessingStrategy) {
        withFinderSelection { self.startExternalBatch($0, strategy: strategy, copyResults: true) }
    }

    private func withFinderSelection(_ body: ([URL]) -> Void) {
        switch Self.finderSelection() {
        case .success(let urls) where !urls.isEmpty:
            body(urls)
        case .success:
            NSSound.beep()
        case .failure(let code):
            NSSound.beep()
            // -1743: the user hasn't allowed Burrito to control Finder. Without this the
            // shortcut would just beep forever with no way to find out why.
            if code == -1743,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private enum FinderSelection { case success([URL]), failure(Int) }

    // MARK: ImageKit

    /// Optimize for the web, then upload the results to ImageKit (``uploadBatchResults``
    /// runs when the batch finishes).
    private func startUpload(_ urls: [URL]) {
        guard uploadProgress == nil else { return NSSound.beep() }
        guard ImageKitKey.exists else {
            showToast(success: false, title: "Add your ImageKit key", detail: nil)
            showSettings()
            return
        }

        var folder = ImageKit.folder
        if ImageKit.asksForFolder {
            guard let chosen = Self.askForUploadFolder(default: folder) else { return }
            folder = chosen
        }
        let passthrough = urls.filter(ImageKit.isPassthrough)
        let toOptimize = urls.filter { !ImageKit.isPassthrough($0) }
        guard !toOptimize.isEmpty else {
            return upload(passthrough: passthrough, to: folder)
        }
        pendingUploadFolder = folder
        pendingPassthrough = passthrough
        if !startExternalBatch(toOptimize, strategy: .webOptimized, copyResults: false) {
            pendingUploadFolder = nil
            pendingPassthrough = []
        }
    }

    private static func askForUploadFolder(default folder: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Upload to ImageKit"
        alert.addButton(withTitle: "Upload")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: folder)
        field.placeholderString = ImageKit.defaultFolder
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let chosen = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return chosen.isEmpty ? ImageKit.defaultFolder : chosen
    }

    private func uploadBatchResults(to folder: String) {
        let optimized = processor.outputURLs
        let failedToOptimize = processor.failureCount
        let optimizeSummary = processor.resultSummary
        if !DisplayScope.current.showsShelf { processor.dismissBatchResults() }
        let passthrough = pendingPassthrough
        pendingPassthrough = []

        guard !optimized.isEmpty || !passthrough.isEmpty else {
            flashStatusIcon(success: false)
            showToast(success: false, title: optimizeSummary, detail: "Nothing to upload")
            return
        }
        upload(
            optimized.map { ($0, nil) } + passthrough.map { ($0, ImageKit.passthroughName(for: $0)) },
            to: folder,
            alreadyFailed: failedToOptimize
        )
    }

    private func upload(passthrough files: [URL], to folder: String) {
        upload(files.map { ($0, ImageKit.passthroughName(for: $0)) }, to: folder, alreadyFailed: 0)
    }

    /// Upload each file under its name (nil keeps the file's own), one at a time, with
    /// the progress ring in the menu bar.
    private func upload(_ uploads: [(file: URL, name: String?)], to folder: String, alreadyFailed: Int) {
        let files = uploads.map(\.file)
        guard let key = ImageKitKey.read() else {
            flashStatusIcon(success: false)
            showToast(success: false, title: "Couldn’t read your ImageKit key", detail: nil, reveal: files)
            return
        }

        uploadProgress = 0
        renderStatusIcon()
        Task {
            var links: [URL] = []
            var firstError: String?
            for (index, item) in uploads.enumerated() {
                do {
                    links.append(try await ImageKit.upload(item.file, named: item.name, to: folder, privateKey: key))
                } catch {
                    firstError = firstError ?? error.localizedDescription
                }
                uploadProgress = Double(index + 1) / Double(uploads.count)
                renderStatusIcon()
            }
            uploadProgress = nil
            finishUpload(links: links, total: uploads.count + alreadyFailed, error: firstError, folder: folder, files: files)
        }
    }

    private func finishUpload(links: [URL], total: Int, error: String?, folder: String, files: [URL]) {
        RecentUploads.add(links)
        let success = links.count == total
        flashStatusIcon(success: success)

        let title: String
        let detail: String?
        if success {
            title = links.count == 1 ? "Uploaded to ImageKit" : "\(links.count) files uploaded"
            detail = links.count == 1 ? links[0].path : folder
        } else {
            title = links.isEmpty ? "Upload failed" : "\(links.count) of \(total) uploaded"
            detail = error
        }
        let copy = links.isEmpty ? nil : StatusToast.Action(title: links.count == 1 ? "Copy link" : "Copy links") {
            Self.copyLinks(links)
        }
        showToast(success: success, title: title, detail: detail, reveal: files, action: copy)
    }

    private static func copyLinks(_ links: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(links.map(\.absoluteString).joined(separator: "\n"), forType: .string)
    }

    @objc private func copyRecentUpload(_ sender: NSMenuItem) {
        guard let links = sender.representedObject as? [URL] else { return }
        Self.copyLinks(links)
        flashStatusIcon(success: true)
    }

    /// Newest first. Each row copies the whole set of links that upload produced.
    private func recentUploadsMenu() -> NSMenu {
        let menu = NSMenu()
        let ago = RelativeDateTimeFormatter()
        ago.unitsStyle = .short
        for upload in RecentUploads.all {
            let first = upload.links[0].lastPathComponent
            let title = upload.links.count == 1 ? first : "\(first) + \(upload.links.count - 1) more"
            let item = NSMenuItem(title: title, action: #selector(copyRecentUpload(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = upload.links
            item.subtitle = ago.localizedString(for: upload.date, relativeTo: Date())
            item.toolTip = upload.links.map(\.absoluteString).joined(separator: "\n")
            menu.addItem(item)
        }
        return menu
    }

    private func showToast(success: Bool, title: String, detail: String?, reveal: [URL] = [], action: StatusToast.Action? = nil) {
        guard let button = statusItem?.button else { return }
        toast.show(success: success, title: title, detail: detail, below: button, reveal: reveal, action: action)
    }

    private static func finderSelection() -> FinderSelection {
        let source = """
        tell application "Finder"
            set paths to {}
            repeat with anItem in (get selection)
                set end of paths to POSIX path of (anItem as alias)
            end repeat
            return paths
        end tell
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error) else {
            return .failure((error?[NSAppleScript.errorNumber] as? Int) ?? 0)
        }
        guard result.numberOfItems > 0 else { return .success([]) }
        let urls = (1...result.numberOfItems).compactMap { index in
            result.atIndex(index)?.stringValue.map { URL(fileURLWithPath: $0) }
        }
        return .success(urls)
    }

    /// Apply the display setting the moment it changes, without a relaunch.
    private func observeDisplayScope() {
        NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .map { _ in DisplayScope.current }
            .removeDuplicates()
            .sink { [weak self] scope in
                guard let self else { return }
                self.syncNooks()
                self.reassertAllChromeGeometry()
            }
            .store(in: &cancellables)
    }

    /// Catch panel resizes that NookSurface performed itself.
    ///
    /// The package sizes a freshly built panel to `screen.width x screen.height / 2` and
    /// never shrinks it - only ``applyChromeGeometry(to:displayID:)`` does. It rebuilds
    /// that panel on screen-parameter changes and on a same-state move to another
    /// screen, neither of which republishes `state`, so nothing else here would notice
    /// and a full-width, half-screen-tall panel would be left sitting above every other
    /// window, swallowing hover and fighting the pointer for cursor ownership.
    ///
    /// Safe against feedback: `applyChromeGeometry` is a no-op when the frame already
    /// matches, so the resize this handler triggers terminates on its own next pass.
    private func observePanelResizes() {
        NotificationCenter.default
            .publisher(for: NSWindow.didResizeNotification)
            .compactMap { $0.object as? NSWindow }
            .filter { $0.accessibilityIdentifier() == Self.nookPanelIdentifier }
            .sink { [weak self] _ in
                // The package creates every panel with a `setFrame`, so this fires the
                // moment an orphan is born - sweep before re-asserting geometry.
                self?.sweepOrphanPanels()
                self?.reassertAllChromeGeometry()
            }
            .store(in: &cancellables)

        // A panel can also be re-shown without being resized - `showWindow()` orders a
        // window front with no frame change - so catch visibility changes as well.
        NotificationCenter.default
            .publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .compactMap { $0.object as? NSWindow }
            .filter { $0.accessibilityIdentifier() == Self.nookPanelIdentifier }
            .sink { [weak self] _ in self?.sweepOrphanPanels() }
            .store(in: &cancellables)

        // Backstop for any path neither notification covers. Walking a handful of
        // windows every few seconds costs nothing measurable.
        Timer.publish(every: Self.orphanSweepInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.sweepOrphanPanels() }
            .store(in: &cancellables)
    }

    /// Close every NookSurface panel that is not the live window of a tracked nook.
    ///
    /// `Nook` has no `deinit`, so a nook dropped while it holds an ordered-in window - or
    /// while an in-flight transition is about to build one - leaks that window for good.
    /// The package builds panels at the full screen width and half its height, so every
    /// orphan is a transparent sheet over the top half of the display, above every other
    /// app, fighting whatever is underneath for the cursor. That was the pointer flicker,
    /// and each orphan also hosts a shelf that can expand - the duplicate Burritos.
    ///
    /// They leaked through a race around display changes and wakes (35 wakes produced 7
    /// orphans in one 2.2 instance), so rather than chase every path that can drop a nook,
    /// this enforces the invariant directly: exactly one panel per tracked nook.
    private func sweepOrphanPanels() {
        var live = Set<ObjectIdentifier>()
        for nook in nooks.values {
            nook.configureWindow { live.insert(ObjectIdentifier($0)) }
        }

        // Only visible ones: an orphan that is already ordered out covers nothing, and
        // closing it again every tick is a window-server transaction for no reason.
        for window in NSApp.windows
        where window.accessibilityIdentifier() == Self.nookPanelIdentifier
            && window.isVisible
            && !live.contains(ObjectIdentifier(window)) {
            window.orderOut(nil)
            window.close()
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        guard let button = statusItem.button else { return }
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.action = #selector(handleMenuClick(_:))
        setupRightClickMenu()
        // Also restores the progress ring if the item is rebuilt mid-batch after a wake.
        renderStatusIcon()
    }

    private func setupRightClickMenu() {
        rightClickMenu = NSMenu()

        let loginItem = NSMenuItem(
            title: "Launch on Login",
            action: #selector(toggleLoginItem(_:)),
            keyEquivalent: ""
        )
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        loginItem.tag = Self.loginMenuItemTag
        rightClickMenu.addItem(loginItem)
        rightClickMenu.addItem(.separator())

        let copyLinksItem = NSMenuItem(title: "Recent Uploads", action: nil, keyEquivalent: "")
        copyLinksItem.tag = Self.copyLinksMenuItemTag
        copyLinksItem.isHidden = true
        rightClickMenu.addItem(copyLinksItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        rightClickMenu.addItem(settingsItem)

        let updateItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updateItem.target = updaterController
        rightClickMenu.addItem(updateItem)
        rightClickMenu.addItem(.separator())

        rightClickMenu.addItem(NSMenuItem(title: "Quit Burrito", action: #selector(quitApp), keyEquivalent: "q"))
    }

    @objc private func handleMenuClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else { return }

        // With the shelf off there is nothing for a left click to open, so both buttons
        // bring up the menu.
        if event.type == .rightMouseUp || !DisplayScope.current.showsShelf {
            // Settings can toggle this too, so read the real state each time.
            rightClickMenu.item(withTag: Self.loginMenuItemTag)?.state =
                SMAppService.mainApp.status == .enabled ? .on : .off
            if let recent = rightClickMenu.item(withTag: Self.copyLinksMenuItemTag) {
                recent.submenu = recentUploadsMenu()
                recent.isHidden = recent.submenu?.items.isEmpty ?? true
            }
            statusItem.menu = rightClickMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            showNotch(expanded: true, on: screen(containing: NSEvent.mouseLocation))
        }
    }

    private func showNotch(expanded: Bool = false, on screen: NSScreen? = nil) {
        let targets: [CGDirectDisplayID]
        if let screen,
           let displayID = displayID(for: screen),
           nooks[displayID] != nil {
            targets = [displayID]
        } else {
            targets = Array(nooks.keys)
        }

        for displayID in targets {
            setIntent(expanded ? .expanded : .compact, on: displayID)
        }
    }

    /// Record the chrome state a display should be in, and make sure a driver is applying it.
    ///
    /// Every open/close request funnels through here and intents coalesce: the newest
    /// one wins and intermediate ones are dropped. Each call site used to spawn its own
    /// detached `Task { await nook.expand() }`; those ran in arbitrary order and each
    /// claimed a fresh transition generation inside NookSurface, cancelling the others,
    /// so which state the notch ended up in came down to scheduling luck. That is what
    /// made opening and closing inconsistent.
    private func setIntent(_ intent: ChromeIntent, on displayID: CGDirectDisplayID) {
        guard nooks[displayID] != nil else { return }
        chromeIntents[displayID] = intent
        guard chromeDrivers[displayID] == nil else { return }

        chromeDrivers[displayID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.chromeDrivers[displayID] = nil }

            while let next = self.chromeIntents[displayID] {
                self.chromeIntents[displayID] = nil
                guard let nook = self.nooks[displayID] else { return }

                // Never hand `expand`/`compact` a nil screen. They treat nil as "you
                // choose", and the package's fallback chain ends at `NSScreen.main` - so a
                // nook whose display has gone away (or whose displayID changed when a
                // monitor was plugged in) would open a *second* shelf on top of whichever
                // display happens to be main. That is the two-Burritos-on-the-external
                // bug: retire the orphan instead.
                guard let screen = self.liveScreen(for: displayID) else {
                    self.retire(nook, on: displayID)
                    return
                }

                switch next {
                case .expanded: await nook.expand(on: screen)
                case .compact: await nook.compact(on: screen)
                }
                // `expand`/`compact` await their own settle, so the animation has
                // finished and the frame can be applied without clipping content.
                self.applyChromeGeometry(to: nook, displayID: displayID)
                self.sweepOrphanPanels()
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first,
              url.scheme?.lowercased() == "burrito",
              url.host?.lowercased() == "convert",
              let format = TargetFormat(rawValue: url.lastPathComponent.lowercased()),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }

        let fileURLs = components.queryItems?
            .filter { $0.name == "file" }
            .compactMap(\.value)
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).standardizedFileURL } ?? []
        guard !fileURLs.isEmpty else { return }

        NotificationCenter.default.post(name: .showBurritoDropZone, object: nil)
        showNotch(expanded: true, on: screen(containing: NSEvent.mouseLocation))
        processor.processDroppedURLs(
            fileURLs,
            strategy: .highQuality,
            forcedTargetFormat: format,
            copyResultsOnSuccess: true
        )
    }

    @objc private func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }

    @objc private func showSettings() {
        settingsWindow.show()
    }

    /// Replace the menu-bar icon with a fresh one after the Mac or its displays wake.
    ///
    /// Wakes re-establish the menu bar's remote rendering contexts, a likely moment for
    /// the icon to fall into the loop described in ``watchStatusItem()``. Debounced,
    /// because a single wake delivers several notifications.
    @objc private func scheduleStatusItemRebuild() {
        statusItemRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuildStatusItem() }
        statusItemRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusItemRebuildDelay, execute: work)
    }

    /// Replace the menu-bar icon whenever it gets stuck in a redraw loop.
    ///
    /// macOS 26 draws menu-bar icons in another process and tells the owning app about
    /// changes through "remote context" notifications. Burrito's icon can fall into a
    /// loop with the window server: each notification makes AppKit rebuild the icon
    /// window's tracking areas and cursor rects and commit, and the commit provokes the
    /// next notification. Caught live after a week of uptime: 16-24% CPU with nothing
    /// running, every frame in that loop. Each pass resets cursor rects from the
    /// background, so the app under the pointer set its I-beam or hand and Burrito's
    /// pass put the arrow back - the pointer flicker, settling on the arrow when the
    /// pointer stopped. Hiding the icon took the CPU to 0 and showing it again restarted
    /// the loop; replacing the status item ended it for good.
    ///
    /// What first trips the loop is unknown - it has started between wakes too - so this
    /// watches for its signature instead: sustained CPU while idle. Idle Burrito sits at
    /// 0%, so the threshold is far above noise and far below the loop.
    private func watchStatusItem() {
        var lastCPU = Self.processCPUTime()
        var hotSamples = 0
        Timer.publish(every: Self.statusItemWatchInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                let cpu = Self.processCPUTime()
                let load = (cpu - lastCPU) / Self.statusItemWatchInterval
                lastCPU = cpu

                // Batches encode on background threads, and an open shelf or Settings
                // window animates - both legitimately use CPU.
                let idle = !processor.isBatchRunning && uploadProgress == nil && !NSApp.isActive
                hotSamples = idle && load > Self.stuckIconLoad ? hotSamples + 1 : 0
                guard hotSamples >= Self.stuckIconSamples else { return }
                hotSamples = 0
                Self.log(String(format: "status item stuck at %.0f%% CPU - rebuilding", load * 100))
                rebuildStatusItem()
            }
            .store(in: &cancellables)
    }

    private static func processCPUTime() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> TimeInterval {
            TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000
        }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// One line per event in ~/Library/Logs/Burrito/burrito.log, so a recurrence leaves
    /// a timestamp to line up against whatever else happened then.
    private static func log(_ message: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Burrito/burrito.log")
        let line = "\(ISO8601DateFormatter().string(from: Date()))  \(message)\n"
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile(); handle.write(data); try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    private func rebuildStatusItem() {
        // Never pull the icon out from under an open menu.
        guard statusItem?.menu == nil else { return }
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        setupStatusItem()
    }

    private var preferredNotchScreen: NSScreen? {
        NSScreen.screens.first { screen in
            guard let left = screen.auxiliaryTopLeftArea,
                  let right = screen.auxiliaryTopRightArea else { return false }
            return right.minX - left.maxX > 20
        } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func setDragTracking(_ active: Bool, on displayID: CGDirectDisplayID) {
        guard !notchInteraction.isDraggingResults else {
            draggingDisplays.remove(displayID)
            updateDragPresentation()
            return
        }
        if active {
            draggingDisplays.insert(displayID)
        } else {
            draggingDisplays.remove(displayID)
        }
        if active, let urls = draggedFileURLs {
            processor.previewMediaType(from: urls)
        }
        updateDragPresentation()
    }

    private func setProcessingPresentation(_ processing: Bool) {
        let active = !draggingDisplays.isEmpty || earlyDragActive
        let stays = processing
            || active
            || notchInteraction.isChoosingFormat
            || notchInteraction.isPinned

        for nook in nooks.values {
            nook.staysExpandedOnHoverExit = stays
        }

        // `isHovering` is read synchronously here. It used to be read inside a detached
        // `Task`, by which point it described a different moment than the decision.
        for (displayID, nook) in nooks {
            if processing {
                setIntent(.expanded, on: displayID)
            } else if !nook.isHovering,
                      !notchInteraction.isChoosingFormat,
                      !notchInteraction.isPinned {
                setIntent(.compact, on: displayID)
            }
        }
    }

    private func dropStrategyAtPointer() -> ProcessingStrategy {
        let pointer = NSEvent.mouseLocation
        let midpoint = screen(containing: pointer)?.frame.midX ?? preferredNotchScreen?.frame.midX ?? 0
        return pointer.x < midpoint ? .highQuality : .webOptimized
    }

    private var draggedFileURLs: [URL]? {
        let urls = dragPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]
        return urls?.isEmpty == false ? urls : nil
    }

    /// Watch for an incoming file drag only while the left button is held.
    ///
    /// This used to be a 20 Hz `Timer` running for the entire lifetime of the app that
    /// hit the drag pasteboard on every tick - an IPC round trip to the pasteboard
    /// server twenty times a second, forever, whether or not anything was being dragged.
    /// Bounding the poll to a mouse-down/up window leaves the app fully idle otherwise.
    private func setupEarlyDragMonitors() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            if event.type == .leftMouseDown {
                self.beginEarlyDragPolling()
            } else {
                self.endEarlyDragPolling()
            }
        }

        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) {
            earlyDragMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            handle(event)
            return event
        }) {
            earlyDragMonitors.append(local)
        }
    }

    private func beginEarlyDragPolling() {
        guard dragPollTimer == nil, DisplayScope.current.showsShelf else { return }
        dragPasteboardChangeCount = dragPasteboard.changeCount
        earlyFileDragDetected = false

        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.pollForEarlyFileDrag()
        }
        RunLoop.main.add(timer, forMode: .common)
        dragPollTimer = timer
    }

    private func endEarlyDragPolling() {
        dragPollTimer?.invalidate()
        dragPollTimer = nil
        earlyFileDragDetected = false
        setEarlyDragActive(false)
    }

    private func pollForEarlyFileDrag() {
        guard !notchInteraction.isDraggingResults else {
            setEarlyDragActive(false)
            return
        }

        // Self-healing stop: a mouse-up consumed by an active drag session never reaches
        // the monitors, so the poll also ends itself once the button comes back up.
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            endEarlyDragPolling()
            return
        }

        let changeCount = dragPasteboard.changeCount
        if changeCount != dragPasteboardChangeCount {
            dragPasteboardChangeCount = changeCount
            earlyFileDragDetected = draggedFileURLs != nil
        }

        let pointer = NSEvent.mouseLocation
        guard earlyFileDragDetected,
              let urls = draggedFileURLs,
              let screen = screen(containing: pointer),
              dragApproachRegion(on: screen).contains(pointer) else {
            setEarlyDragActive(false)
            return
        }

        if !earlyDragActive {
            processor.previewMediaType(from: urls)
            setEarlyDragActive(true)
        }
        notchInteraction.activeStrategy = dropStrategyAtPointer()
    }

    /// Region in which an approaching file drag pre-opens the notch: the expanded chrome
    /// rect plus ``dragApproachMargin``.
    ///
    /// Derived from ``chromeFrame(on:state:style:)`` so the hot zone cannot drift away
    /// from the chrome it is supposed to describe. The hardcoded 680x202 box this
    /// replaces was 174 pt wider than the real 506 pt panel - drags opened the notch
    /// from well outside it - and started 8 pt below the screen top, so a drag held right
    /// under the menu bar missed the zone entirely.
    private func dragApproachRegion(on screen: NSScreen) -> NSRect {
        let style = displayID(for: screen).flatMap { nooks[$0]?.style } ?? .standard
        let chrome = chromeFrame(on: screen, state: .expanded, style: style)
        let margin = Self.dragApproachMargin
        return NSRect(
            x: chrome.minX - margin.left,
            y: chrome.minY - margin.bottom,
            width: chrome.width + margin.left + margin.right,
            height: chrome.height + margin.bottom + margin.top
        )
    }

    private func setEarlyDragActive(_ active: Bool) {
        guard earlyDragActive != active else { return }
        earlyDragActive = active
        updateDragPresentation()
    }

    /// Single owner of "should the chrome be open right now, and should it stay open".
    ///
    /// Both directions are driven from here through ``setIntent(_:on:)``, so an
    /// approaching drag and NookSurface's own drag-destination auto-expand can no longer
    /// disagree. The package snapshots `state` when a drag enters its panel and restores
    /// that snapshot when the drag leaves; if the approach zone had already expanded the
    /// chrome, the snapshot was `.expanded` and the restore did nothing, leaving the
    /// notch open after the drag was gone. Making our intent authoritative removes both
    /// that and the mirror-image case where the package collapsed the chrome while the
    /// pointer was still inside the approach zone.
    private func updateDragPresentation(choosing: Bool? = nil, pinned: Bool? = nil) {
        let active = !draggingDisplays.isEmpty || earlyDragActive
        let choosing = choosing ?? notchInteraction.isChoosingFormat
        let pinned = pinned ?? notchInteraction.isPinned

        // Guarded to avoid a re-entrant publish: this runs inside sinks on
        // `notchInteraction`'s own publishers.
        if notchInteraction.isDropTargeted != active {
            notchInteraction.isDropTargeted = active
        }

        let stays = processor.isProcessing || active || choosing || pinned
        for nook in nooks.values {
            nook.staysExpandedOnHoverExit = stays
        }

        if active {
            for displayID in dragTargetDisplayIDs() {
                setIntent(.expanded, on: displayID)
            }
            return
        }

        if !choosing { processor.clearMediaTypePreview() }
        guard !processor.isProcessing, !choosing, !pinned else { return }

        // A chrome the pointer is resting on stays open; `staysExpandedOnHoverExit` is
        // false by now, so NookSurface collapses it as soon as the pointer leaves.
        for (displayID, nook) in nooks where !nook.isHovering {
            setIntent(.compact, on: displayID)
        }
    }

    /// Displays that should show the drop target: those with a live drag session, or -
    /// for the approach-zone case, which has no session yet - the one under the pointer.
    private func dragTargetDisplayIDs() -> [CGDirectDisplayID] {
        guard draggingDisplays.isEmpty else { return Array(draggingDisplays) }
        guard let screen = screen(containing: NSEvent.mouseLocation),
              let displayID = displayID(for: screen) else { return [] }
        return [displayID]
    }

    /// The eligible display under `point`, or the preferred fallback. Restricted to
    /// eligible displays so a click or drag on an excluded monitor does not try to open a
    /// shelf that the user has switched off there.
    private func screen(containing point: NSPoint) -> NSScreen? {
        let eligible = eligibleDisplayIDs()
        let hit = NSScreen.screens.first { screen in
            screen.frame.contains(point)
                && displayID(for: screen).map(eligible.contains) == true
        }
        return hit ?? NSScreen.screens.first { displayID(for: $0).map(eligible.contains) == true }
    }

    /// The current `NSScreen` for a display, looked up fresh every time - see ``makeNook(for:)``.
    private func liveScreen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { self.displayID(for: $0) == displayID }
    }

    /// The window rect the chrome should occupy for `state` on `screen`.
    ///
    /// The single place notch window geometry is computed. Both the window frame and the
    /// drag approach zone read it, so the panel the user sees and the region that reacts
    /// to a drag are guaranteed to describe the same rectangle.
    private func chromeFrame(on screen: NSScreen, state: NookState, style: NookStyle) -> NSRect {
        let menuHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
        let insets = style.expandedContentInsets
        let width = NotchShelfView.contentSize.width
            + insets.leading + insets.trailing
            + (style.topCornerRadius * 2)

        // Sized for the notch layout on every display, because `presentation` is pinned
        // to `.notch`. On a display with no physical notch `safeAreaInsets.top` is 0, so
        // the compact strip falls back to the menu-bar height - which is exactly the
        // height the package's eared shape occupies there.
        let height: CGFloat
        switch state {
        case .expanded:
            height = NotchShelfView.contentSize.height + insets.top + insets.bottom
        case .compact:
            height = max(screen.safeAreaInsets.top, menuHeight)
        case .hidden:
            height = 0
        }

        return NSRect(
            x: screen.frame.midX - (width / 2),
            y: screen.frame.maxY - height,
            width: width,
            height: height
        )
    }

    /// Grow the panel immediately, shrink it only once the conversion animation has
    /// settled - shrinking mid-collapse clips the animating content.
    ///
    /// Any newer trigger cancels a pending shrink, so flicking the pointer in and out of
    /// the chrome cannot queue a stale resize. This replaces a fixed 450 ms sleep that
    /// matched none of the package's actual timings (250/400/550 ms) and was never
    /// cancelled, so rapid hover queued one `setFrame` per event.
    private func scheduleChromeGeometry(for nook: BurritoNook, displayID: CGDirectDisplayID) {
        geometryTasks[displayID]?.cancel()
        geometryTasks[displayID] = nil

        guard nook.state != .hidden,
              let screen = liveScreen(for: displayID) else { return }

        let target = chromeFrame(on: screen, state: nook.state, style: nook.style)
        let current = currentChromeFrame(of: nook)
        let grows = current.map { target.width > $0.width || target.height > $0.height } ?? true

        guard !grows else {
            applyChromeGeometry(to: nook, displayID: displayID)
            return
        }

        let settle = nook.transitionConfiguration.animationDuration ?? 0.4
        geometryTasks[displayID] = Task { @MainActor [weak self, weak nook] in
            try? await Task.sleep(for: .seconds(settle))
            guard !Task.isCancelled, let self, let nook else { return }
            self.geometryTasks[displayID] = nil
            self.applyChromeGeometry(to: nook, displayID: displayID)
        }
    }

    /// Re-assert the notch window's frame. Idempotent, so it is safe to call from every
    /// trigger - including ``observePanelResizes()``, which this method's own `setFrame`
    /// feeds.
    private func applyChromeGeometry(to nook: BurritoNook, displayID: CGDirectDisplayID) {
        guard nook.state != .hidden,
              let screen = liveScreen(for: displayID) else { return }

        let target = chromeFrame(on: screen, state: nook.state, style: nook.style)
        nook.configureWindow { window in
            guard window.frame != target else { return }
            window.setFrame(target, display: true)
        }
    }

    private func reassertAllChromeGeometry() {
        for (displayID, nook) in nooks {
            applyChromeGeometry(to: nook, displayID: displayID)
        }
    }

    private func currentChromeFrame(of nook: BurritoNook) -> NSRect? {
        var frame: NSRect?
        nook.configureWindow { frame = $0.frame }
        return frame
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value
    }

    /// React to a display being attached or removed.
    ///
    /// Only nooks whose display actually disappeared are retired, and only genuinely new
    /// displays get one; surviving displays keep theirs and NookSurface re-places the
    /// panel itself (caught by ``observePanelResizes()``).
    ///
    /// The previous version tore down and rebuilt every nook, awaiting `hide()` on each
    /// old one *serially*. `hide()` defers indefinitely while the pointer is over the
    /// chrome - `.keepVisible` polls until it leaves - so a display change with the
    /// pointer on the notch hung the rebuild partway and the notch never came back until
    /// relaunch. `Nook` has no `deinit` either, so a discarded nook whose hide got
    /// superseded left its panel ordered on screen with nothing able to close it.
    @objc private func handleScreenParametersChange() {
        // Also covers the fallback above resolving: plugging in a monitor while the scope
        // is "External Monitor" moves the shelf off the built-in and onto it.
        syncNooks()
        setProcessingPresentation(processor.isProcessing)
        reassertAllChromeGeometry()
    }

    /// Drop the nook for a display that no longer exists, closing its panel synchronously
    /// rather than awaiting `hide()` - see ``handleScreenParametersChange()``.
    private func retire(_ nook: BurritoNook, on displayID: CGDirectDisplayID) {
        chromeDrivers[displayID]?.cancel()
        chromeDrivers[displayID] = nil
        chromeIntents[displayID] = nil
        geometryTasks[displayID]?.cancel()
        geometryTasks[displayID] = nil
        nookCancellables[displayID] = nil
        draggingDisplays.remove(displayID)
        nooks[displayID] = nil

        nook.configureWindow { window in
            window.orderOut(nil)
            window.close()
        }
    }

    private func containsCurrentOutput(_ urls: [URL]) -> Bool {
        let outputs = Set(processor.outputURLs.map(\.standardizedFileURL))
        return urls.contains { outputs.contains($0.standardizedFileURL) }
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                sender.state = .off
            } else {
                try SMAppService.mainApp.register()
                sender.state = .on
            }
        } catch {
            NSLog("Failed to toggle Burrito login item: %@", error.localizedDescription)
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

/// A small glass pill that drops from the menu-bar icon when a batch finishes with the
/// shelf off. Doesn't take focus, stays while hovered, and reveals the files on click.
final class StatusToast {
    private static let visibleFor: TimeInterval = 3.5
    /// The pill sits 8 pt inside its panel (room for the glass edge), so a flush panel
    /// already leaves an 8 pt gap under the menu bar.
    private static let gapBelowMenuBar: CGFloat = 0

    /// Long enough to reach for the button.
    private static let visibleWithActionFor: TimeInterval = 6

    /// A button on the toast, such as copying upload links.
    struct Action {
        let title: String
        let perform: () -> Void
    }

    private var panel: NSPanel?
    private var dismissal: DispatchWorkItem?
    private var reveal: [URL] = []

    func show(
        success: Bool,
        title: String,
        detail: String?,
        below button: NSStatusBarButton,
        reveal: [URL],
        action: Action? = nil
    ) {
        close(animated: false)
        guard let anchor = button.window?.frame, let screen = button.window?.screen ?? NSScreen.main else { return }
        self.reveal = reveal

        let view = StatusToastView(
            success: success,
            title: title,
            detail: detail,
            action: action.map { action in
                StatusToast.Action(title: action.title) { [weak self] in
                    action.perform()
                    self?.close(after: 0.8)
                }
            },
            onClick: { [weak self] in self?.revealAndClose() }
        )
        let hosting = ClickThroughHostingView(rootView: view)
        let size = hosting.fittingSize

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]

        // Centred under the icon, kept on screen.
        let visible = screen.visibleFrame
        let x = min(max(anchor.midX - (size.width / 2), visible.minX + 6), visible.maxX - size.width - 6)
        let finalOrigin = NSPoint(x: x.rounded(), y: (anchor.minY - Self.gapBelowMenuBar - size.height).rounded())

        // Subtle: a short fade with a 4 pt drop, nothing that bounces.
        panel.setFrameOrigin(NSPoint(x: finalOrigin.x, y: finalOrigin.y + 4))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(NSRect(origin: finalOrigin, size: size), display: true)
            panel.animator().alphaValue = 1
        }

        self.panel = panel
        scheduleDismissal(after: action == nil ? Self.visibleFor : Self.visibleWithActionFor)
    }

    /// Close shortly, even under the pointer - the pointer is there because it just
    /// pressed the button.
    private func close(after delay: TimeInterval) {
        dismissal?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.close(animated: true) }
        dismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleDismissal(after delay: TimeInterval) {
        dismissal?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.panel else { return }
            // Don't pull it out from under a pointer that is reading it.
            if panel.frame.contains(NSEvent.mouseLocation) {
                self.scheduleDismissal(after: 1)
            } else {
                self.close(animated: true)
            }
        }
        dismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func revealAndClose() {
        let existing = reveal.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(existing) }
        close(animated: true)
    }

    private func close(animated: Bool) {
        dismissal?.cancel()
        dismissal = nil
        guard let panel else { return }
        self.panel = nil
        guard animated else { panel.close(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.close() })
    }
}

/// Takes the first click even though the panel never becomes key - otherwise the click
/// that's meant to reveal the files would only activate the window.
private final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct StatusToastView: View {
    let success: Bool
    let title: String
    let detail: String?
    let action: StatusToast.Action?
    let onClick: () -> Void

    @State private var acted = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(success ? Color.green : Color.orange)

            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                if let detail {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 280, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)

            if let action {
                Button(acted ? "Copied" : action.title) {
                    guard !acted else { return }
                    acted = true
                    action.perform()
                }
                .glassButton()
                .controlSize(.small)
                .padding(.leading, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .modifier(ToastSurface())
        .contentShape(Capsule())
        .onTapGesture(perform: onClick)
        // Room for the glass edge and shadow, so neither is clipped by the panel.
        .padding(8)
    }
}

/// Liquid Glass on macOS 26+, a material capsule before that.
private struct ToastSurface: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        }
    }
}
