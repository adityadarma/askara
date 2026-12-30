import AppKit
import WebKit
import AskaraCore

/// A single tab. `webView` is nil while the tab sleeps: only the URL, title, zoom, and
/// `interactionState` (back/forward history + scroll position) are kept.
@MainActor
final class Tab: NSObject {
    let id = UUID()
    /// Window that owns the tab (for the extension API).
    weak var owner: BrowserWindowController?
    var url: URL?
    /// URL shown in the address bar. Only updated once the page has loaded, so
    /// redirect hops (tracking links, SSO logins, etc.) stay hidden.
    var displayURL: URL?
    /// New tab (⌘T): the search engine's page loads, but the address bar stays empty and ready
    /// for typing, like Chrome's new tab page. Ends once the tab goes to another page.
    var hidesHomeAddress = false
    /// First page the new tab committed (after redirects); the address stays hidden only on it.
    var homeLandingURL: URL?
    /// New tab: put the cursor back in the address bar once the page has rendered, since pages
    /// like Google focus their own search box while loading and take the keyboard away.
    var refocusAddressAfterLoad = false
    var title: String
    var zoom: Double = 1
    /// Host whose page the zoom was last set for, so a new site starts at its own zoom.
    var zoomHost: String?
    var lastActive = Date()
    /// Shown at least once. Background tabs (⌘+click) start false so Memory Saver evicts them
    /// before tabs the user actually switched between.
    var wasViewed = false
    var interactionState: Any?
    /// The main frame is a PDF document (WebKit's built-in viewer). Set from the navigation response.
    var isPDFDocument = false
    /// Device Mode (Develop menu): emulated screen size and user agent. nil = off.
    var device: DevicePreset?
    var deviceLandscape = false
    /// Develop > User Agent. nil = Askara's default. Device Mode presets take precedence while on.
    var userAgentOverride: String?
    /// Develop > Disable Caches: HTTP caches are emptied before every page load in this tab.
    var disablesCaches = false
    /// User agent the page should get: the device's, else the override, else WebKit's default (nil).
    var effectiveUserAgent: String? {
        if let agent = device?.userAgent, !agent.isEmpty { return agent }
        return userAgentOverride
    }
    /// Forced `prefers-color-scheme` (Develop > Appearance). nil = follow the system.
    var colorScheme: NSAppearance.Name?
    /// Pinned: icon-only at the start of the tab strip, never put to sleep.
    var isPinned = false
    /// Keep Tab Awake (tab menu): Memory Saver never puts this tab to sleep, pinned or not.
    var keepsAwake = false
    /// Muted: page audio silenced. Kept while the tab sleeps and reapplied when it wakes.
    var isMuted = false
    /// RAM freed the last time this tab was put to sleep (Memory Saver). 0 = unknown.
    var freedBytes: UInt64 = 0
    /// Dozing: still loaded, but media is suspended and the back/forward cache freed. Undone on activation.
    var isDozing = false
    /// JPEG of the page taken as it went to sleep, shown while it reloads so the tab doesn't open blank.
    /// Kept compressed (~100-300 KB) instead of as a bitmap (several MB).
    var sleepSnapshot: Data?
    /// HTTPS-Only Mode: the original http:// URL while its https:// upgrade is loading.
    var httpFallbackURL: URL?
    /// Reader mode: the page this Reader view was made from. nil = the tab shows a normal page.
    var readerOriginalURL: URL?
    /// Set just before the Reader HTML loads, so that load isn't mistaken for leaving Reader.
    var readerPending = false
    /// Popup tab opened by a page's script: the first web address it loads is checked against the block list.
    var popupOpenerHost: String?
    /// One safe retry for transient WebKit network-process failures. POST/form loads are excluded.
    var retriableNavigationURL: URL?
    var transientRetryCount = 0
    /// Frames on this page with unsubmitted form input (reported by FormGuard).
    var dirtyFrames: Set<String> = []
    /// Frame of each page notification still on screen, to fire its `click` event.
    var pageNotificationFrames: [String: WKFrameInfo] = [:]
    var pictureInPictureEligible = false
    var isPictureInPicture = false
    var pictureInPictureFrame: WKFrameInfo?
    /// PiP availability is reported independently by every frame; aggregate it at tab level.
    var pictureInPictureFrames: [String: (eligible: Bool, active: Bool, frame: WKFrameInfo)] = [:]
    var hasUnsavedInput: Bool { !dirtyFrames.isEmpty }
    /// Paused from the toolbar media control: stays listed there so it can be resumed.
    var mediaPausedByAskara = false
    /// Watches `_isPlayingAudio` so the media control updates as soon as sound starts or stops.
    var audioObserver: KeyValueObserver?
    /// Shown in the toolbar media control: playing sound, in a call, or paused from that control.
    var hasMedia: Bool {
        guard let webView else { return false }
        return webView.askaraIsPlayingAudio || webView.askaraIsCapturingMedia || mediaPausedByAskara
    }
    /// The page has committed at least once since the web view was created. Until then the
    /// security icon stays grey: the connection hasn't been established, so nothing to vouch for.
    var hasCommittedPage = false
    /// Live WebKit page, or nil while the tab sleeps.
    var webView: WKWebView? {
        didSet {
            if webView == nil {
                hasCommittedPage = false
                isDozing = false
                mediaPausedByAskara = false
                audioObserver = nil
                observations.removeAll()
                dirtyFrames.removeAll()
                pictureInPictureFrames.removeAll()
                pictureInPictureEligible = false
                isPictureInPicture = false
                pictureInPictureFrame = nil
            }
        }
    }
    var observations: [NSKeyValueObservation] = []

    init(url: URL?, title: String? = nil) {
        self.url = url
        self.displayURL = url
        self.title = title ?? url?.host ?? String(localized: "New Tab")
        super.init()
    }

    var isPlayingAudio: Bool { webView?.askaraIsPlayingAudio == true || webView?.askaraIsCapturingMedia == true }
}

@available(macOS 15.4, *)
extension Tab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { owner }
    func indexInWindow(for context: WKWebExtensionContext) -> Int { owner?.index(of: self) ?? NSNotFound }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { webView }
    func title(for context: WKWebExtensionContext) -> String? { title }
    func url(for context: WKWebExtensionContext) -> URL? { webView?.url ?? url }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !(webView?.isLoading ?? false) }
    func isSelected(for context: WKWebExtensionContext) -> Bool { owner?.isActive(self) ?? false }
    func isPlayingAudio(for context: WKWebExtensionContext) -> Bool { isPlayingAudio }
    func isPinned(for context: WKWebExtensionContext) -> Bool { isPinned }
    func isMuted(for context: WKWebExtensionContext) -> Bool { isMuted }
    func zoomFactor(for context: WKWebExtensionContext) -> Double { zoom }
    func size(for context: WKWebExtensionContext) -> CGSize { webView?.bounds.size ?? .zero }

    func setPinned(_ pinned: Bool, for context: WKWebExtensionContext,
                   completionHandler: @escaping ((any Error)?) -> Void) {
        owner?.setPinned(pinned, tab: self)
        completionHandler(nil)
    }

    func setMuted(_ muted: Bool, for context: WKWebExtensionContext,
                  completionHandler: @escaping ((any Error)?) -> Void) {
        owner?.setMuted(muted, tab: self)
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        owner?.activate(tab: self)
        completionHandler(nil)
    }

    func setSelected(_ selected: Bool, for context: WKWebExtensionContext,
                     completionHandler: @escaping ((any Error)?) -> Void) {
        if selected { owner?.activate(tab: self) }
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext,
                 completionHandler: @escaping ((any Error)?) -> Void) {
        owner?.load(url, in: self)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext,
                completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin { webView?.reloadFromOrigin() } else { webView?.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        webView?.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        webView?.goForward()
        completionHandler(nil)
    }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext,
                       completionHandler: @escaping ((any Error)?) -> Void) {
        zoom = zoomFactor
        webView?.pageZoom = zoomFactor
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        owner?.close(tab: self)
        completionHandler(nil)
    }
}

/// Address bar: the first click selects the whole URL (like Safari/Chrome), so it can be
/// retyped right away. Later clicks while editing place the cursor as usual.
final class AddressField: NSTextField {
    /// Set when the field has just become first responder. AppKit makes the field editable inside
    /// becomeFirstResponder, *before* mouseDown runs, so checking `currentEditor()` in mouseDown
    /// can't tell a focusing click from a click while already editing.
    private var justFocused = false

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            justFocused = true
            DispatchQueue.main.async { [weak self] in
                self?.justFocused = false
                self?.showStartIfAllSelected()
            }
        }
        return accepted
    }

    /// Select-all leaves the caret at the end, so a long URL scrolls to its tail. Scroll back to the
    /// start (host and path) while keeping the selection, like Safari and Chrome.
    func showStartIfAllSelected() {
        guard let editor = currentEditor() as? NSTextView,
              editor.selectedRange.location == 0,
              editor.selectedRange.length == (editor.string as NSString).length else { return }
        editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    /// Builds the "Paste and Go / Paste and Search" item for the right-click menu (nil = clipboard empty).
    var pasteAndGoItem: (() -> NSMenuItem?)?

    /// Right-click while not editing.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        if let menu { addPasteAndGo(to: menu) }
        return menu
    }

    /// Right-click while editing: the menu comes from the field editor, whose delegate is this field.
    @objc func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        addPasteAndGo(to: menu)
        return menu
    }

    /// The address is a single line. Pasted multi-line text (⌘V, drag, services) would otherwise keep its
    /// newlines and balloon the field editor over the toolbar. Collapse newlines to single spaces.
    @objc func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange,
                        replacementString: String?) -> Bool {
        guard let text = replacementString, text.contains(where: \.isNewline) else { return true }
        // Re-enters this method with a newline-free string, which passes the guard above.
        textView.insertText(Self.singleLine(text), replacementRange: range)
        return false
    }

    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Backstop for edits that bypass `shouldChangeTextIn`: rich-text paste and drops
    /// can arrive with `replacementString == nil`, so newlines get in unseen.
    func collapseNewlines() {
        guard let editor = currentEditor() as? NSTextView else {
            if stringValue.contains(where: \.isNewline) { stringValue = Self.singleLine(stringValue) }
            return
        }
        guard editor.string.contains(where: \.isNewline) else { return }
        let length = (editor.string as NSString).length
        let fromEnd = length - NSMaxRange(editor.selectedRange)
        let single = Self.singleLine(editor.string)
        editor.string = single
        editor.setSelectedRange(NSRange(location: max(0, (single as NSString).length - fromEnd), length: 0))
    }

    private func addPasteAndGo(to menu: NSMenu) {
        guard let item = pasteAndGoItem?(), !menu.items.contains(where: { $0.action == item.action }) else { return }
        // Right below Paste, like Safari and Chrome.
        let index = menu.items.firstIndex { $0.action == #selector(NSText.paste(_:)) }.map { $0 + 1 } ?? 0
        menu.insertItem(item, at: index)
    }

    /// ⇧⌘V while editing the address: Paste and Go. Only here, so web pages still get ⇧⌘V.
    var onPasteAndGo: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if currentEditor() != nil, mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "v",
           let onPasteAndGo {
            onPasteAndGo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let selectAll = justFocused
        justFocused = false
        // super tracks the click/drag until the mouse button is released.
        super.mouseDown(with: event)
        // A drag that selected part of the text is respected.
        guard selectAll, let editor = currentEditor(), editor.selectedRange.length == 0 else { return }
        editor.selectAll(nil)
        showStartIfAllSelected()
    }
}

final class AddressBarView: NSView {
    /// True while the suggestion list is attached below: bottom corners square off and the bottom
    /// border disappears so bar and list look like one shape.
    var isJoined = false { didSet { if isJoined != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        let bottom: CGFloat = isJoined ? 0 : 8
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath.rect(bounds, topRadius: 8, bottomRadius: bottom).fill()
        NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
        let border = NSBezierPath.rect(bounds.insetBy(dx: 0.5, dy: 0.5), topRadius: 7.5,
                                       bottomRadius: isJoined ? 0 : 7.5)
        border.lineWidth = 1
        border.stroke()
        if isJoined {
            NSColor.controlBackgroundColor.setFill()
            NSRect(x: 1, y: 0, width: bounds.width - 2, height: 1).fill()
        }
    }
}

/// Forwards JS messages without a retain cycle (WKUserContentController holds handlers strongly).
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: BrowserWindowController?
    init(_ target: BrowserWindowController) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            // A tab dragged to another window keeps its web view; messages go to the window it's in now.
            let target = (message.webView as? AskaraWebView)?.browser ?? self.target
            switch message.name {
            case FormGuard.handlerName:
                guard let body = message.body as? [String: Any], let frame = body["frame"] as? String else { return }
                target?.formStateChanged(in: message.webView, frame: frame, dirty: (body["dirty"] as? Bool) ?? false)
            case ContextMenuProbe.handlerName:
                guard let web = message.webView as? AskaraWebView, let body = message.body as? [String: Any] else { return }
                func url(_ key: String) -> URL? {
                    guard let text = body[key] as? String, !text.isEmpty else { return nil }
                    return URL(string: text)
                }
                web.contextTarget = ContextTarget(link: url("link"), image: url("image"),
                                                  selection: body["selection"] as? String ?? "",
                                                  selectionTail: body["tail"] as? String ?? "",
                                                  isMainFrame: message.frameInfo.isMainFrame)
            case LinkHoverProbe.handlerName:
                guard let body = message.body as? [String: Any] else { return }
                target?.linkHovered(in: message.webView, address: body["url"] as? String ?? "")
            case PictureInPictureScript.handlerName:
                guard let body = message.body as? [String: Any], let frameID = body["frame"] as? String else { return }
                target?.pictureInPictureState(in: message.webView, frameID: frameID, frame: message.frameInfo,
                                              eligible: body["eligible"] as? Bool ?? false,
                                              active: body["active"] as? Bool ?? false)
            default:
                let body = message.body as? [String: Any]
                let reason = (body?["reason"] as? String).flatMap(Passkey.Failure.init(rawValue:)) ?? .other
                target?.passkeyFailed(in: message.webView, reason: reason)
            }
        }
    }
}

@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate,
                                     WKUIDelegate, NSSearchFieldDelegate, NSTextFieldDelegate,
                                     NSMenuItemValidation, TabStripDelegate {
    let isPrivate: Bool
    /// The profile whose logins, history, and bookmarks this window uses.
    let profile: ProfileData
    /// When this window was last focused; the most recent one is the profile's "current" window.
    private(set) var lastFocused = Date()

    private let dataStore: WKWebsiteDataStore
    /// Private windows: the engine's in-memory storage for this window, ended when it closes.
    private let privateSessionID = UUID()
    private var tabs: [Tab] = []
    private var activeIndex = -1
    private var passkeyWarnedHosts: Set<String> = []
    /// Private windows: hosts allowed to show notifications until the window closes.
    private var sessionNotificationHosts: Set<String> = []
    private var focusAddressBarOnActivate = false
    private let services: BrowserServices
    private var blinkPermissionAlerts: [UInt64: NSAlert] = [:]

    // UI
    private let tabStrip = TabStripView()
    private let toolbar = FillView()
    private let addressField = AddressField()
    private let addressBar = AddressBarView()
    /// Kept while the share menu is open.
    private var sharePicker: NSSharingServicePicker?
    /// Created on first keystroke in the address bar.
    private lazy var suggestions: AddressSuggestionsController = {
        let controller = AddressSuggestionsController()
        controller.onChoose = { [weak self] in self?.chooseSuggestion($0) }
        controller.onVisibilityChange = { [weak self] in self?.addressBar.isJoined = $0 }
        return controller
    }()
    /// What the user actually typed, restored when arrowing back past the first suggestion.
    private var typedAddress = ""
    /// The user is typing in the address bar: the security icon and its separator step aside.
    private var addressIsBeingTyped = false {
        didSet { if addressIsBeingTyped != oldValue { updateToolbar() } }
    }
    /// Debounces ranking so rapid typing does not rescan thousands of history entries per keypress.
    private var suggestionTask: Task<Void, Never>?
    /// Tab that last opened a background tab, and that background tab. Used to keep ⌘+click order.
    private weak var lastBackgroundOpener: Tab?
    private weak var lastBackgroundTab: Tab?
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let reloadButton = NSButton()
    private let homeButton = NSButton()
    private let bookmarkButton = NSButton()
    private let shareButton = NSButton()
    /// Magnifier with the page zoom ("125%"), shown in the address bar while the zoom isn't 100%.
    private let zoomButton = NSButton()
    private let privacyButton = NSButton()
    private let privacySeparator = NSBox()
    /// Address field start: after the privacy button, or at the edge while the button is hidden.
    private var addressLeadingWithPrivacy: NSLayoutConstraint?
    private var addressLeadingAtEdge: NSLayoutConstraint?
    private let pictureInPictureButton = NSButton()
    private let pinnedExtensionStack = NSStackView()
    private let extensionsButton = FirstClickButton()
    private let downloadsButton = DownloadsToolbarButton()
    private var downloadsPopover: NSPopover?
    /// Media playing in any tab of any window: pause, mute, or Picture in Picture from here.
    private let mediaButton = FirstClickButton()
    private var privacyPopover: NSPopover?
    /// Certificate prompts waiting for the user's answer, per host.
    private var pendingCertificateChallenges: [String: [(SecTrust, @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)]] = [:]
    /// Profile avatar at the right end of the toolbar, like Chrome.
    private let profileButton = FirstClickButton()
    private let moreButton = FirstClickButton()
    private let bookmarkBar = BookmarkBarView()
    private let findBar = NSStackView()
    private let findField = NSSearchField()
    private let findStatus = NSTextField(labelWithString: "")
    private let contentView = NSView()
    private let toast = ToastView()
    private let linkStatus = LinkStatusView()
    private let loadingBar = LoadingBar()
    /// Last view of a tab woken from sleep, covering the page until it has reloaded.
    private let sleepSnapshotView = SnapshotOverlayView()
    private var sleepSnapshotTimeout: DispatchWorkItem?
    private var activeTab: Tab? { tabs.indices.contains(activeIndex) ? tabs[activeIndex] : nil }
    /// Loaded web view of the active tab (screenshot).
    var activeWebViewForCapture: WKWebView? { activeTab?.webView }

    init(profile: ProfileData, isPrivate: Bool, services suppliedServices: BrowserServices? = nil) {
        self.profile = profile
        self.isPrivate = isPrivate
        self.services = suppliedServices ?? .shared
        // Private window: cookies/cache live in memory only and vanish when the window closes.
        dataStore = isPrivate ? .nonPersistent() : profile.dataStore

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier("askara.browser.window")
        window.minSize = NSSize(width: 480, height: 320)
        // Tabs sit in the titlebar area, like Chrome. An empty toolbar makes the titlebar as tall as
        // the tab strip so the red/yellow/green buttons line up with the tabs.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "AskaraTitlebar")
        window.toolbarStyle = .unifiedCompact
        window.center()
        if isPrivate { window.appearance = NSAppearance(named: .darkAqua) }
        super.init(window: window)
        window.delegate = self
        let root = BrowserRootView()
        root.tabStrip = tabStrip
        window.contentView = root
        buildUI()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(bookmarksChanged),
                           name: .askaraBookmarksChanged, object: profile)
        center.addObserver(self, selector: #selector(profilesChanged),
                           name: .askaraProfilesChanged, object: nil)
        center.addObserver(self, selector: #selector(downloadEvent(_:)),
                           name: .askaraDownloadEvent, object: nil)
        center.addObserver(self, selector: #selector(downloadsChanged),
                           name: .askaraDownloadsChanged, object: nil)
        center.addObserver(self, selector: #selector(refreshExtensionButtons),
                           name: .askaraExtensionsChanged, object: profile)
        center.addObserver(self, selector: #selector(preferencesChanged),
                           name: .askaraPreferencesChanged, object: nil)
        // Device Mode keeps the emulated screen centered and fitted when the window resizes.
        contentView.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(contentViewResized(_:)),
                           name: NSView.frameDidChangeNotification, object: contentView)
        refreshExtensionButtons()
        updateDownloadsButton()
        updateMediaButton()
        if #available(macOS 15.4, *) { extensionController?.didOpenWindow(self) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - UI

    private func buildUI() {
        guard let root = window?.contentView else { return }

        func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.contentTintColor = .secondaryLabelColor
            button.target = self
            button.action = action
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        }
        configure(backButton, symbol: "arrow.left", label: String(localized: "Back (⌘[)"), action: #selector(backAction(_:)))
        configure(forwardButton, symbol: "arrow.right", label: String(localized: "Forward (⌘])"), action: #selector(forwardAction(_:)))
        configure(reloadButton, symbol: "arrow.clockwise", label: String(localized: "Reload (⌘R)"), action: #selector(reloadAction(_:)))
        configure(homeButton, symbol: "house.fill", label: String(localized: "Home"), action: #selector(homeAction(_:)))
        configure(bookmarkButton, symbol: "star", label: String(localized: "Add bookmark (⌘D)"),
                  action: #selector(toggleBookmarkAction(_:)))
        configure(shareButton, symbol: "square.and.arrow.up", label: String(localized: "Share…"),
                  action: #selector(sharePageAction(_:)))
        configure(privacyButton, symbol: "shield.lefthalf.filled", label: String(localized: "Privacy Dashboard"),
                  action: #selector(showPrivacyDashboard(_:)))
        configure(pictureInPictureButton, symbol: "pip", label: String(localized: "Picture in Picture"),
                  action: #selector(togglePictureInPicture(_:)))
        configure(moreButton, symbol: "ellipsis.vertical", label: String(localized: "Main menu"),
                  action: #selector(showMoreMenu(_:)))
        // `ellipsis.vertical` exists in some SDKs but renders blank on older macOS versions.
        moreButton.image = nil
        moreButton.title = "⋮"
        moreButton.imagePosition = .noImage
        moreButton.font = .systemFont(ofSize: 22, weight: .semibold)
        moreButton.contentTintColor = .labelColor
        configure(extensionsButton, symbol: "puzzlepiece.extension", label: String(localized: "Extensions"),
                  action: #selector(showExtensionsMenu(_:)))
        configure(mediaButton, symbol: "waveform", label: String(localized: "Media"),
                  action: #selector(showMediaMenu(_:)))
        mediaButton.isHidden = true
        configure(downloadsButton, symbol: "arrow.down.circle", label: String(localized: "Downloads (⌥⌘L)"),
                  action: #selector(showDownloads(_:)))
        [
            (backButton, "askara.navigation.back"),
            (forwardButton, "askara.navigation.forward"),
            (reloadButton, "askara.navigation.reload"),
            (homeButton, "askara.navigation.home"),
            (bookmarkButton, "askara.bookmark.toggle"),
            (shareButton, "askara.share"),
            (privacyButton, "askara.privacy"),
            (pictureInPictureButton, "askara.picture-in-picture"),
            (extensionsButton, "askara.extensions"),
            (downloadsButton, "askara.downloads"),
            (mediaButton, "askara.media"),
            (moreButton, "askara.menu"),
        ].forEach { $0.0.setAccessibilityIdentifier($0.1) }

        tabStrip.delegate = self
        tabStrip.isPrivate = isPrivate

        addressField.placeholderString = isPrivate ? String(localized: "Private: search or enter address") : String(localized: "Search or enter address")
        addressField.setAccessibilityLabel(String(localized: "Address bar"))
        addressField.setAccessibilityIdentifier("askara.address")
        addressField.target = self
        addressField.action = #selector(addressSubmitted(_:))
        addressField.delegate = self
        addressField.isBezeled = false
        addressField.drawsBackground = false
        addressField.focusRingType = .none
        addressField.controlSize = .large
        addressField.font = .systemFont(ofSize: 14)
        addressField.cell?.sendsActionOnEndEditing = false
        addressField.onPasteAndGo = { [weak self] in self?.pasteAndGoAction(nil) }
        addressField.pasteAndGoItem = { [weak self] in
            guard let self, let title = self.pasteAndGoTitle() else { return nil }
            let item = NSMenuItem(title: title, action: #selector(self.pasteAndGoAction(_:)), keyEquivalent: "")
            item.target = self
            return item
        }
        addressField.lineBreakMode = .byTruncatingTail
        addressField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        addressBar.translatesAutoresizingMaskIntoConstraints = false
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addressBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        privacyButton.translatesAutoresizingMaskIntoConstraints = false
        privacySeparator.boxType = .separator
        privacySeparator.translatesAutoresizingMaskIntoConstraints = false
        zoomButton.isBordered = false
        zoomButton.imagePosition = .imageLeading
        zoomButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        zoomButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomButton.contentTintColor = .secondaryLabelColor
        zoomButton.target = self
        zoomButton.action = #selector(showZoomMenu(_:))
        zoomButton.heightAnchor.constraint(equalToConstant: 28).isActive = true
        zoomButton.setAccessibilityIdentifier("askara.zoom")
        zoomButton.isHidden = true
        let addressActions = NSStackView(views: [zoomButton, pictureInPictureButton, shareButton, bookmarkButton])
        addressActions.orientation = .horizontal
        addressActions.spacing = 2
        addressActions.translatesAutoresizingMaskIntoConstraints = false
        addressBar.addSubview(privacyButton)
        addressBar.addSubview(privacySeparator)
        addressBar.addSubview(addressField)
        addressBar.addSubview(addressActions)
        pictureInPictureButton.isHidden = true
        shareButton.isHidden = true
        let withPrivacy = addressField.leadingAnchor.constraint(equalTo: privacySeparator.trailingAnchor, constant: 7)
        let atEdge = addressField.leadingAnchor.constraint(equalTo: addressBar.leadingAnchor, constant: 10)
        addressLeadingWithPrivacy = withPrivacy
        addressLeadingAtEdge = atEdge
        atEdge.isActive = false
        NSLayoutConstraint.activate([
            withPrivacy,
            addressBar.heightAnchor.constraint(equalToConstant: 30),
            addressBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            privacyButton.leadingAnchor.constraint(equalTo: addressBar.leadingAnchor, constant: 3),
            privacyButton.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            privacySeparator.leadingAnchor.constraint(equalTo: privacyButton.trailingAnchor, constant: -2),
            privacySeparator.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            privacySeparator.widthAnchor.constraint(equalToConstant: 1),
            privacySeparator.heightAnchor.constraint(equalToConstant: 18),
            addressField.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            addressField.trailingAnchor.constraint(equalTo: addressActions.leadingAnchor, constant: -2),
            addressActions.trailingAnchor.constraint(equalTo: addressBar.trailingAnchor, constant: -3),
            addressActions.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
        ])

        configureProfileButton()
        pinnedExtensionStack.orientation = .horizontal
        pinnedExtensionStack.spacing = 2
        // Fixed height so rebuilding pinned buttons (badge updates during loads) can't shift the toolbar.
        pinnedExtensionStack.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.heightAnchor.constraint(equalToConstant: 24).isActive = true
        separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
        let toolbarStack = NSStackView(views: [backButton, forwardButton, reloadButton, homeButton,
                                               addressBar, pinnedExtensionStack, extensionsButton, mediaButton, downloadsButton, separator,
                                               profileButton, moreButton])
        toolbarStack.orientation = .horizontal
        toolbarStack.spacing = 6
        toolbarStack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 6, right: 10)
        // Pin row height (30pt address bar + 5/6 insets); otherwise only low-priority hugging holds it
        // and the web view below can make it jitter while pages load.
        toolbarStack.heightAnchor.constraint(equalToConstant: 41).isActive = true

        // Find-in-page bar (⌘F), hidden by default.
        findField.placeholderString = String(localized: "Find in page")
        findField.setAccessibilityLabel(String(localized: "Find in page"))
        findField.sendsWholeSearchString = false
        findField.target = self
        findField.action = #selector(findFieldChanged(_:))
        findField.delegate = self
        let prev = NSButton()
        configure(prev, symbol: "chevron.up", label: String(localized: "Previous match (⇧⌘G)"), action: #selector(findPreviousAction(_:)))
        let next = NSButton()
        configure(next, symbol: "chevron.down", label: String(localized: "Next match (⌘G)"), action: #selector(findNextAction(_:)))
        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(hideFindBar(_:)))
        done.bezelStyle = .rounded
        findStatus.textColor = .secondaryLabelColor
        findField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        [findField, prev, next, findStatus, NSView(), done].forEach(findBar.addArrangedSubview)
        findBar.orientation = .horizontal
        findBar.spacing = 6
        findBar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 6, right: 10)
        findBar.isHidden = true

        // Toolbar + find bar in one block, colored the same as the active tab.
        toolbar.color = isPrivate ? AskaraColors.privateToolbar : AskaraColors.toolbar
        toolbar.zoomsOnDoubleClick = true
        bookmarkBar.delegate = self
        bookmarkBar.heightAnchor.constraint(equalToConstant: BookmarkBarView.height).isActive = true
        bookmarkBar.reload()
        updateBookmarkBarVisibility()
        let toolbarContent = NSStackView(views: [toolbarStack, bookmarkBar, findBar])
        toolbarContent.orientation = .vertical
        toolbarContent.spacing = 0
        for v in [toolbarStack, bookmarkBar, findBar] { v.widthAnchor.constraint(equalTo: toolbarContent.widthAnchor).isActive = true }

        for v in [tabStrip, toolbar, contentView, loadingBar, toast, linkStatus] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        toolbarContent.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(toolbarContent)

        NSLayoutConstraint.activate([
            tabStrip.topAnchor.constraint(equalTo: root.topAnchor),
            tabStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabStrip.heightAnchor.constraint(equalToConstant: TabStripView.height),

            toolbar.topAnchor.constraint(equalTo: tabStrip.bottomAnchor),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbarContent.topAnchor.constraint(equalTo: toolbar.topAnchor),
            toolbarContent.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            toolbarContent.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            toolbarContent.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: -1),

            contentView.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            contentView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            // Progress line sits on the toolbar's bottom edge, above the page.
            loadingBar.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            loadingBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            loadingBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            loadingBar.heightAnchor.constraint(equalToConstant: 2),

            toast.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            toast.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            toast.widthAnchor.constraint(lessThanOrEqualToConstant: 520),

            // Flush with the bottom-left corner of the page, like Chrome's link preview.
            linkStatus.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            linkStatus.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            linkStatus.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, multiplier: 0.6),
        ])
        contentView.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
    }

    func refreshTabStrip() {
        let items = tabs.map {
            TabStripItem(title: $0.title, isSleeping: $0.webView == nil, isPlayingAudio: $0.isPlayingAudio,
                         isLoading: $0.webView?.isLoading ?? false,
                         favicon: FaviconStore.shared.icon(for: $0.webView?.url ?? $0.url),
                         isPinned: $0.isPinned, isMuted: $0.isMuted)
        }
        tabStrip.update(items: items, activeIndex: activeIndex)
    }

    private func refreshTabStrip(forHost rawHost: String?) {
        guard let host = rawHost?.lowercased(), tabs.contains(where: {
            ($0.webView?.url ?? $0.url)?.host?.lowercased() == host
        }) else { return }
        refreshTabStrip()
    }

    /// Settings changed (e.g. Memory Saver exceptions): redraw tab tooltips/state.
    @objc private func preferencesChanged() {
        refreshTabStrip()
        updateBookmarkBarVisibility()
        updateHandoff()
        updateSpotifyOrder()
    }

    func reloadMediaAdBlockingTabs() {
        for tab in tabs {
            guard let web = tab.webView, let host = web.url?.host?.lowercased() else { continue }
            if host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "spotify.com"
                || host.hasSuffix(".spotify.com") {
                web.reload()
            }
        }
    }

    func applyYouTubeAdRules(_ rules: YouTubeAdRuleSet) {
        let source = YouTubeAdBlocker.source(rules: rules)
        for tab in tabs {
            guard let web = tab.webView else { continue }
            let controller = web.configuration.userContentController
            let scripts = Array(controller.userScripts)
            guard let stale = scripts.first(where: {
                $0.source.contains(YouTubeAdBlocker.marker) && $0.source != source
            }) else { continue }
            controller.removeAllUserScripts()
            for script in scripts where script !== stale { controller.addUserScript(script) }
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false))
            let host = web.url?.host?.lowercased() ?? ""
            if host == "youtube.com" || host.hasSuffix(".youtube.com") { web.reload() }
        }
    }

    /// Applies the Spotify "keep order" setting to open Spotify tabs, and to tabs opened later.
    private func updateSpotifyOrder() {
        let keepsOrder = services.preferences.spotifyKeepsOrder
        for tab in tabs {
            guard let web = tab.webView else { continue }
            let controller = web.configuration.userContentController
            // `userScripts` is a live WebKit array: copy it before `removeAllUserScripts()` empties it.
            let scripts = Array(controller.userScripts)
            let current = SpotifyEnhancer.userScript(keepsOrder: keepsOrder)
            if let stale = scripts.first(where: { $0.source.contains("__askaraSpotify = {") && $0.source != current.source }) {
                let kept = scripts.filter { $0 !== stale }
                controller.removeAllUserScripts()
                for script in kept { controller.addUserScript(script) }
                controller.addUserScript(current)
            }
            if SpotifyEnhancer.isSpotify(web.url) {
                web.evaluateJavaScript(SpotifyEnhancer.updateScript(keepsOrder: keepsOrder), in: nil, in: .defaultClient) { _ in }
            }
        }
    }

    /// Handoff: offers the active page to the user's other Apple devices. Never from private windows, and
    /// only when the setting is on. The address has tracking parameters removed like a copied one.
    private func updateHandoff() {
        guard let window else { return }
        guard !isPrivate, services.preferences.handoffEnabled, let url = shareablePageURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            window.userActivity?.invalidate()
            window.userActivity = nil
            return
        }
        if let current = window.userActivity, current.webpageURL == url {
            current.title = activeTab?.title
            return
        }
        window.userActivity?.invalidate()
        let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.webpageURL = url
        activity.title = activeTab?.title
        activity.isEligibleForHandoff = true
        window.userActivity = activity
    }

    /// Shown only when turned on and there's something on it. Private windows never show it
    /// (bookmarks still work from the menu).
    private func updateBookmarkBarVisibility() {
        bookmarkBar.isHidden = isPrivate || !services.preferences.showsBookmarksBar || profile.bookmarks.bar.isEmpty
    }

    /// View > Show/Hide Bookmarks Bar (⇧⌘B). Applies to all windows.
    @objc func toggleBookmarksBarAction(_ sender: Any?) {
        services.updatePreferences { $0.showsBookmarksBar.toggle() }
        // The bar only appears when it has something on it; say why nothing changed otherwise.
        guard services.preferences.showsBookmarksBar else {
            return showToast(String(localized: "Bookmarks bar hidden"), duration: 1.5)
        }
        if isPrivate {
            showToast(String(localized: "Private windows don't show the bookmarks bar"), duration: 2.5)
        } else if profile.bookmarks.bar.isEmpty {
            showToast(String(localized: "Bookmarks bar is on. It appears once you bookmark a page (⌘D)."), duration: 3)
        } else {
            showToast(String(localized: "Bookmarks bar shown"), duration: 1.5)
        }
    }

    private func updateToolbar() {
        let tab = activeTab
        let web = tab?.webView
        backButton.isEnabled = web?.canGoBack ?? false
        forwardButton.isEnabled = web?.canGoForward ?? false
        if addressField.currentEditor() == nil {
            addressField.stringValue = addressText(for: tab)
        }
        // Title is still set for the Window menu, Mission Control, and VoiceOver, even though hidden.
        let title = tab?.title ?? "Askara"
        // Profile name in the title only once there is more than one profile (Window menu, Mission Control).
        let named = services.profileList.profiles.count > 1 ? "\(title) – \(profile.profile.name)" : title
        window?.title = isPrivate ? String(localized: "\(named) (Private)") : named
        let loading = web?.isLoading == true
        reloadButton.image = NSImage(systemSymbolName: loading ? "xmark" : "arrow.clockwise",
                                     accessibilityDescription: loading ? String(localized: "Stop") : String(localized: "Reload"))?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        let scheme = (web?.url ?? tab?.url)?.scheme?.lowercased()
        let isWeb = scheme == "https" || scheme == "http"
        // Typed address still loading: the final scheme (after redirects or an https upgrade) isn't
        // known yet, so the icon is grey and disabled until commit.
        let connecting = isWeb && loading && tab?.hasCommittedPage == false
        let privacyLabel = connecting ? String(localized: "Connecting…")
            : scheme == "https" ? String(localized: "Secure connection and privacy controls")
            : scheme == "http" ? String(localized: "Not secure and privacy controls")
            : String(localized: "Privacy Dashboard")
        privacyButton.image = NSImage(systemSymbolName: scheme == "http" && !connecting ? "exclamationmark.triangle.fill" : "shield.fill",
                                      accessibilityDescription: privacyLabel)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        privacyButton.contentTintColor = connecting ? .tertiaryLabelColor
            : scheme == "https" ? .systemGreen
            : scheme == "http" ? .systemRed : .secondaryLabelColor
        privacyButton.toolTip = privacyLabel
        privacyButton.setAccessibilityLabel(privacyLabel)
        privacyButton.isEnabled = isWeb && !connecting
        if connecting { privacyPopover?.close() }
        // A fresh tab on the home page has an empty address bar: nothing to describe yet, so the
        // security icon stays hidden until a page address is shown. It also stays hidden (with its
        // separator) during the first load, and appears once the page has committed.
        // While the user types an address only the input shows, like Chrome's omnibox.
        let showsPrivacy = !addressText(for: tab).isEmpty && !connecting && !addressIsBeingTyped
        privacyButton.isHidden = !showsPrivacy
        privacySeparator.isHidden = !showsPrivacy
        addressLeadingWithPrivacy?.isActive = showsPrivacy
        addressLeadingAtEdge?.isActive = !showsPrivacy
        updateZoomIndicator()
        pictureInPictureButton.isEnabled = tab?.pictureInPictureEligible == true
        pictureInPictureButton.isHidden = tab?.pictureInPictureEligible != true
        pictureInPictureButton.contentTintColor = tab?.isPictureInPicture == true ? .controlAccentColor : .secondaryLabelColor
        updateBookmarkButton()
        // Only pages that can be shared (web addresses) get the button, like the privacy icon.
        shareButton.isHidden = !["http", "https"].contains(shareablePageURL?.scheme?.lowercased() ?? "")
            || addressText(for: tab).isEmpty
        updateHandoff()
    }

    private func updateBookmarkButton() {
        let url = activeTab?.url
        let saved = url.map(profile.bookmarks.contains) ?? false
        let label = saved ? String(localized: "Remove bookmark (⌘D)") : String(localized: "Add bookmark (⌘D)")
        bookmarkButton.image = NSImage(systemSymbolName: saved ? "star.fill" : "star", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        bookmarkButton.contentTintColor = saved ? .systemYellow : .secondaryLabelColor
        bookmarkButton.toolTip = label
        bookmarkButton.setAccessibilityLabel(label)
        bookmarkButton.isEnabled = url != nil
    }

    func showToast(_ text: String, duration: TimeInterval? = 3) { toast.show(text, duration: duration) }

    /// Link under the cursor in a page of this window; empty address = cursor left the link.
    fileprivate func linkHovered(in web: WKWebView?, address: String) {
        guard let web, let tab = tabs.first(where: { $0.webView === web }), isVisible(tab) else { return }
        if address.isEmpty { linkStatus.hide() } else { linkStatus.show(address) }
    }

    @objc private func bookmarksChanged() {
        updateBookmarkButton()
        bookmarkBar.reload()
        updateBookmarkBarVisibility()
    }

    // MARK: - Profile button

    private func configureProfileButton() {
        profileButton.isBordered = false
        profileButton.imagePosition = .imageOnly
        profileButton.target = self
        profileButton.action = #selector(profileButtonClicked(_:))
        profileButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        profileButton.heightAnchor.constraint(equalToConstant: 28).isActive = true
        updateProfileButton()
    }

    private func updateProfileButton() {
        let current = profile.profile
        profileButton.image = ProfileColors.avatar(for: current, size: 20)
        // Private windows show the profile too, but dimmed: they don't use its logins.
        profileButton.alphaValue = isPrivate ? 0.6 : 1
        let label = isPrivate ? String(localized: "Profile: \(current.name) (private window)")
                              : String(localized: "Profile: \(current.name)")
        profileButton.toolTip = label
        profileButton.setAccessibilityLabel(label)
    }

    @objc private func showMoreMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.minimumWidth = 260
        let app = NSApp.delegate as? AppDelegate
        func add(_ title: String, _ symbol: String, _ action: Selector,
                 target: AnyObject? = nil, key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target ?? self
            item.image = menuIcon(symbol)
            menu.addItem(item)
        }
        add(String(localized: "New Tab"), "plus.square", #selector(newTabAction(_:)), key: "t")
        add(String(localized: "New Window"), "macwindow", #selector(AppDelegate.newWindowAction(_:)), target: app, key: "n")
        add(String(localized: "New Private Window"), "eye.slash", #selector(AppDelegate.newPrivateWindowAction(_:)), target: app)
        menu.addItem(.separator())
        add(String(localized: "History"), "clock.arrow.circlepath", #selector(AppDelegate.showHistoryAction(_:)), target: app)
        add(String(localized: "Bookmarks"), "star", #selector(AppDelegate.showBookmarksAction(_:)), target: app)
        add(String(localized: "Downloads"), "arrow.down.circle", #selector(AppDelegate.showDownloadsAction(_:)), target: app)
        menu.addItem(.separator())
        add(services.preferences.showsBookmarksBar ? String(localized: "Hide Bookmarks Bar") : String(localized: "Show Bookmarks Bar"),
            "bookmark", #selector(toggleBookmarksBarAction(_:)))
        menu.addItem(.separator())
        add(String(localized: "Find…"), "magnifyingglass", #selector(showFindBar(_:)), key: "f")
        add(String(localized: "Zoom In"), "plus.magnifyingglass", #selector(zoomInAction(_:)), key: "+")
        add(String(localized: "Zoom Out"), "minus.magnifyingglass", #selector(zoomOutAction(_:)), key: "-")
        add(String(localized: "Actual Size"), "1.magnifyingglass", #selector(zoomResetAction(_:)), key: "0")
        add(String(localized: "Print…"), "printer", #selector(printPageAction(_:)), key: "p")
        add(String(localized: "Save Page as PDF…"), "doc.richtext", #selector(savePageAsPDFAction(_:)))
        add(String(localized: "Take Full-Page Screenshot"), "camera.viewfinder", #selector(fullPageScreenshotAction(_:)))
        add(String(localized: "Share…"), "square.and.arrow.up", #selector(sharePageAction(_:)))
        add(activeTab?.readerOriginalURL != nil ? String(localized: "Hide Reader") : String(localized: "Show Reader"),
            "doc.plaintext", #selector(toggleReaderAction(_:)), key: "R")
        menu.addItem(.separator())
        add(String(localized: "Task Manager"), "gauge.with.dots.needle.67percent", #selector(AppDelegate.showTaskManagerAction(_:)), target: app)
        add(String(localized: "Settings…"), "gearshape", #selector(AppDelegate.showSettingsAction(_:)), target: app, key: ",")
        showToolbarMenu(menu, below: sender)
    }

    private func menuIcon(_ symbol: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    }

    private func showToolbarMenu(_ menu: NSMenu, below sender: NSButton) {
        let width = max(menu.minimumWidth, menu.size.width)
        menu.popUp(positioning: nil,
                   at: NSPoint(x: sender.bounds.maxX - width, y: sender.bounds.maxY + 6),
                   in: sender)
    }

    @objc private func profilesChanged() {
        // This window's profile was deleted: it's being closed.
        guard services.profileList.profile(profile.id) != nil else { return }
        updateProfileButton()
        updateToolbar()
    }

    @objc private func profileButtonClicked(_ sender: NSButton) {
        guard let delegate = NSApp.delegate as? AppDelegate else { return }
        let menu = NSMenu()
        menu.minimumWidth = 240
        ProfileMenu.fill(menu, current: profile.id, target: delegate)
        // Actions act on the profile in use, which is this window's (it's key when clicked).
        showToolbarMenu(menu, below: sender)
    }

    @objc private func downloadEvent(_ note: Notification) {
        guard services.keyBrowserWindow === self, let text = note.userInfo?["text"] as? String else { return }
        showToast(text, duration: 4)
    }

    @objc private func downloadsChanged() { updateDownloadsButton() }

    private func updateDownloadsButton() {
        let running = services.downloads.running
        downloadsButton.isHidden = services.downloads.items.isEmpty
        let active = !running.isEmpty
        let label = active ? (services.downloads.summary ?? String(localized: "Downloads"))
            : String(localized: "Downloads (⌥⌘L)")
        // While running, the progress ring replaces the symbol's own circle.
        downloadsButton.image = NSImage(systemSymbolName: active ? "arrow.down" : "arrow.down.circle",
                                        accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: active ? 10 : 14, weight: active ? .bold : .medium))
        downloadsButton.progress = services.downloads.toolbarProgress
        downloadsButton.contentTintColor = active ? .controlAccentColor : .secondaryLabelColor
        downloadsButton.toolTip = label
        downloadsButton.setAccessibilityLabel(label)
    }

    @objc private func showDownloads(_ sender: NSButton) {
        if downloadsPopover?.isShown == true {
            downloadsPopover?.close()
            return
        }
        let controller = DownloadsPopoverController(manager: services.downloads) {
            DownloadsWindowController.shared.show()
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        downloadsPopover = popover
    }

    // MARK: - TabStripDelegate

    func tabStrip(_ strip: TabStripView, didSelect index: Int) { activate(index: index) }
    func tabStrip(_ strip: TabStripView, didClose index: Int) { closeTab(at: index) }
    func tabStripNewTab(_ strip: TabStripView) { openBlankTab() }
    func tabStripSearchTabs(_ strip: TabStripView) {
        TabSearchPopover.show(services: services, profile: profile, isPrivate: isPrivate, relativeTo: strip)
    }

    func tabStrip(_ strip: TabStripView, tooltipFor index: Int) -> String {
        guard tabs.indices.contains(index) else { return "" }
        let tab = tabs[index]
        // Only this tab's RAM usage.
        guard tab.webView != nil else {
            return tab.freedBytes > 0 ? String(localized: "Sleeping: freed about \(ProcessMemory.format(tab.freedBytes))")
                                      : String(localized: "RAM: 0 MB (sleeping)")
        }
        var lines: [String] = []
        if let pid = tab.webView?.askaraProcessID, let bytes = ProcessMemory.footprint(pid: pid) {
            lines.append(String(localized: "RAM: \(ProcessMemory.format(bytes))"))
        }
        if tab.isPinned {
            lines.append(String(localized: "Pinned: never sleeps"))
        } else if keepsAwake(tab) {
            lines.append(String(localized: "Memory Saver exception: never sleeps"))
        }
        return lines.joined(separator: "\n")
    }

    func tabStrip(_ strip: TabStripView, menuFor index: Int) -> NSMenu? {
        guard tabs.indices.contains(index) else { return nil }
        return tabMenu(for: tabs[index])
    }

    func tabStrip(_ strip: TabStripView, toggleMuteAt index: Int) {
        guard tabs.indices.contains(index) else { return }
        setMuted(!tabs[index].isMuted, tab: tabs[index])
    }

    // MARK: - Dragging tabs

    func tabStrip(_ strip: TabStripView, moveTabFrom from: Int, to: Int) {
        guard tabs.indices.contains(from), tabs.indices.contains(to), from != to else { return }
        var order = tabs
        order.insert(order.remove(at: from), at: to)
        reorder(order)
        tabsChanged()
    }

    func tabStrip(_ strip: TabStripView, dragIDForTabAt index: Int) -> String? {
        // Private windows each have their own temporary data store, so their tabs stay put.
        guard tabs.indices.contains(index), !isPrivate else { return nil }
        return tabs[index].id.uuidString
    }

    /// The window currently holding a dragged tab.
    private func draggedTab(_ id: String) -> (window: BrowserWindowController, tab: Tab)? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        for window in services.windows {
            if let tab = window.tabs.first(where: { $0.id == uuid }) { return (window, tab) }
        }
        return nil
    }

    func tabStrip(_ strip: TabStripView, canAcceptTab id: String) -> Bool {
        // Only between windows of the same profile: the page keeps that profile's logins.
        guard let source = draggedTab(id)?.window else { return false }
        return !isPrivate && !source.isPrivate && source.profile === profile
    }

    func tabStrip(_ strip: TabStripView, acceptTab id: String, at index: Int) -> Bool {
        guard tabStrip(strip, canAcceptTab: id), let (source, tab) = draggedTab(id),
              let oldIndex = source.tabs.firstIndex(where: { $0 === tab }) else { return false }
        if source === self {
            // Dropped back on its own strip.
            let target = index > oldIndex ? index - 1 : index
            tabStrip(strip, moveTabFrom: oldIndex, to: clampedIndex(target, pinned: tab.isPinned, excluding: tab))
            return true
        }
        source.removeTabForMove(tab)
        adopt(tab, at: index, from: source, oldIndex: oldIndex)
        return true
    }

    func tabStrip(_ strip: TabStripView, openFiles urls: [URL], at index: Int) {
        for (offset, url) in urls.enumerated() {
            // The last file ends up active, like opening several files at once.
            insertTab(url: url, at: index + offset, activate: offset == urls.count - 1)
        }
    }

    func tabStrip(_ strip: TabStripView, detachTab id: String, to screenPoint: NSPoint) {
        guard !isPrivate, let (source, tab) = draggedTab(id),
              let oldIndex = source.tabs.firstIndex(where: { $0 === tab }) else { return }
        let topLeft = NSPoint(x: screenPoint.x - 60, y: screenPoint.y + 20)
        if source.tabs.count == 1 {
            // The window's only tab: just move the window there.
            source.window?.setFrameTopLeftPoint(topLeft)
            return
        }
        let target = services.makeWindow(profile: profile)
        if let window = target.window, let source = source.window {
            window.setContentSize(source.contentLayoutRect.size)
            window.setFrameTopLeftPoint(topLeft)
        }
        source.removeTabForMove(tab)
        target.adopt(tab, at: 0, from: source, oldIndex: oldIndex)
    }

    /// Position among pinned tabs for a pinned tab, after them otherwise.
    private func clampedIndex(_ index: Int, pinned: Bool, excluding tab: Tab? = nil) -> Int {
        let others = tabs.filter { $0 !== tab }
        let pinnedCount = others.filter(\.isPinned).count
        return pinned ? min(max(0, index), pinnedCount) : min(max(pinnedCount, index), others.count)
    }

    /// Takes a tab out of this window without closing its page (it's moving to another window).
    fileprivate func removeTabForMove(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        let partner = splitPartner(of: tab)
        let splitEnded = endSplit(containing: tab)
        tab.webView?.removeFromSuperview()
        tabs.remove(at: index)
        if tabs.isEmpty {
            activeIndex = -1
            window?.close()
            return
        }
        settleAfterRemoving(index: index, partner: partner, splitEnded: splitEnded)
        sessionChanged()
    }

    /// Takes over a tab (with its live page, history, and scroll position) from another window.
    fileprivate func adopt(_ tab: Tab, at index: Int, from source: BrowserWindowController, oldIndex: Int) {
        tab.owner = self
        // Re-point delegates and observers at this window.
        if let web = tab.webView {
            attach(web, to: tab)
        }
        let position = clampedIndex(index, pinned: tab.isPinned)
        tabs.insert(tab, at: position)
        if position <= activeIndex { activeIndex += 1 }
        if #available(macOS 15.4, *) { extensionController?.didMoveTab(tab, from: oldIndex, in: source) }
        activate(index: position)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        sessionChanged()
    }

    // MARK: - Tab lifecycle

    /// New tab from ⌘T / the + button: shows the search engine's page (or the home page), with an
    /// empty, focused address bar so the user can type right away.
    func openBlankTab() {
        let home = services.homeURL
        focusAddressBarOnActivate = true
        if let web = spareNewTab.take(for: home) {
            // Page already loaded off-screen: it has run its autofocus scripts, so the address bar
            // keeps the keyboard from the start. Its first commit is already past, so mark it here.
            let tab = insertTab(url: web.url ?? home, at: tabs.count, activate: true, webView: web)
            tab.hidesHomeAddress = true
            tab.homeLandingURL = web.url
            tab.hasCommittedPage = true
            if let title = web.title, !title.isEmpty { tab.title = title }
            refreshTabStrip()
            updateToolbar()
            // The spare's commit/finish callbacks went to SpareNewTab, so do what they'd have done.
            applySiteCSS(to: web, url: web.url)
            applySiteJavaScript(to: web, url: web.url)
            if !isPrivate, let url = web.url { profile.recordVisit(url: url, title: web.title) }
            loadFavicon(for: web)
        } else {
            newTab(url: home)
            activeTab?.hidesHomeAddress = true
            activeTab?.refocusAddressAfterLoad = true
        }
        addressField.stringValue = ""
        if let tab = activeTab { keepAddressFocusOnNewTab(tab, since: Date()) }
        // Get the next one ready once this tab has settled, so it doesn't compete for the network.
        spareNewTab.prepare(url: home, after: 2)
    }

    /// Pages like Google focus their own search box some time after loading (sometimes seconds later
    /// on a slow connection), which takes the keyboard from the address bar. For the first seconds of
    /// a new tab, give the keyboard back unless the user clicked into the page.
    private func keepAddressFocusOnNewTab(_ tab: Tab, since start: Date, attempt: Int = 0) {
        let delays: [Double] = [0.2, 0.5, 1, 2, 3, 5, 8]
        guard attempt < delays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self, weak tab] in
            MainActor.assumeIsolated {
                guard let self, let tab, tab.hidesHomeAddress else { return }
                self.reclaimAddressFocus(tab, since: start)
                self.keepAddressFocusOnNewTab(tab, since: start, attempt: attempt + 1)
            }
        }
    }

    private func reclaimAddressFocus(_ tab: Tab, since start: Date) {
        guard tab === activeTab, window?.isKeyWindow == true, addressField.currentEditor() == nil,
              let web = tab.webView, let responder = window?.firstResponder as? NSView,
              responder.isDescendant(of: web) else { return }
        // A click since the tab opened means the user chose the page.
        let sinceClick = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        guard sinceClick > Date().timeIntervalSince(start) else { return }
        focusAddressBarKeepingText()
    }

    /// Puts the cursor in the address bar. Text typed there before the page took the focus stays,
    /// with the cursor after it, so the user keeps typing where they left off.
    private func focusAddressBarKeepingText() {
        guard !addressField.stringValue.isEmpty else { return focusAddressBar(nil) }
        window?.makeFirstResponder(addressField)
        if let editor = addressField.currentEditor() {
            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        }
    }

    /// One off-screen new-tab page per window (see `SpareNewTab`).
    private lazy var spareNewTab = SpareNewTab { [unowned self] in
        AskaraWebView(frame: contentView.bounds, configuration: makeConfiguration())
    }

    /// Memory pressure: the spare page is the first thing to go.
    func discardSpareNewTab() { spareNewTab.discard() }

    /// The new tab's page has rendered: empty, focused address bar, unless the user already typed
    /// there or clicked into the page.
    private func refocusAddressBarIfNeeded(_ tab: Tab) {
        guard tab.refocusAddressAfterLoad, tab === activeTab, window?.isKeyWindow == true else { return }
        tab.refocusAddressAfterLoad = false
        guard tab.hidesHomeAddress else { return }
        let editing = addressField.currentEditor() != nil
        if editing, !addressField.stringValue.isEmpty { return } // already typing: leave it alone
        // The page's own autofocus lands on a subview of the web view, not on the web view itself.
        let responder = window?.firstResponder as? NSView
        let inPage = tab.webView.map { responder?.isDescendant(of: $0) ?? false } ?? false
        if !editing, !inPage, window?.firstResponder !== window { return } // focus moved elsewhere on purpose
        focusAddressBarKeepingText()
    }

    /// Address bar text for a tab. Empty on a new tab's start page.
    private func addressText(for tab: Tab?) -> String {
        guard let tab else { return "" }
        if tab.hidesHomeAddress {
            if tab.homeLandingURL == nil || tab.displayURL == tab.homeLandingURL { return "" }
            // Moved on to another page (link, search, pushState): show addresses from now on.
            tab.hidesHomeAddress = false
        }
        return AddressParser.displayString(for: tab.displayURL)
    }

    /// `activate: false` opens the tab in the background. By default it stays asleep (using no RAM);
    /// `loadInBackground: true` starts loading the page right away (⌘+click), like Chrome.
    func newTab(url: URL?, activate: Bool = true, loadInBackground: Bool = false) {
        if activate || tabs.isEmpty {
            insertTab(url: url, at: tabs.count, activate: true)
        } else {
            // Repeated ⌘+click from the same tab: each new tab goes right after the previous one,
            // so they stay in click order instead of stacking in reverse next to the opener.
            var index = activeIndex + 1
            if let opener = lastBackgroundOpener, opener === activeTab,
               let last = lastBackgroundTab,
               let lastIndex = tabs.firstIndex(where: { $0 === last }), lastIndex >= activeIndex {
                index = lastIndex + 1
            }
            let tab = insertTab(url: url, at: index, activate: false)
            lastBackgroundOpener = activeTab
            lastBackgroundTab = tab
            if loadInBackground {
                wake(tab)
                refreshTabStrip()
            } else {
                showToast(String(localized: "Opened in background tab (sleeping until clicked)"), duration: 2)
            }
        }
    }

    /// The only path for adding tabs, so extensions are always notified.
    @discardableResult
    func insertTab(url: URL?, at index: Int, activate: Bool, webView: WKWebView? = nil) -> Tab {
        // nil = empty tab (e.g. ⌘T, or an extension opening a tab without an address).
        let tab = Tab(url: url)
        tab.owner = self
        if let webView { attach(webView, to: tab) }
        // New tabs never go between pinned tabs.
        let firstUnpinned = tabs.firstIndex { !$0.isPinned } ?? tabs.count
        let position = min(max(firstUnpinned, index), tabs.count)
        tabs.insert(tab, at: position)
        if position <= activeIndex { activeIndex += 1 }
        if #available(macOS 15.4, *) { extensionController?.didOpenTab(tab) }
        if activate || activeIndex < 0 {
            self.activate(index: position)
        } else {
            refreshTabStrip()
        }
        sessionChanged()
        return tab
    }

    // MARK: - Tab access for extensions

    /// Extension controller, for normal windows only. Private windows are invisible to extensions.
    @available(macOS 15.4, *)
    var extensionController: WKWebExtensionController? {
        isPrivate ? nil : profile.extensions.controller
    }

    var allTabs: [Tab] { tabs }

    /// A normal window with one tab still on the home page it opened with (no navigation yet).
    func isUntouchedNewTab(home: URL) -> Bool {
        guard !isPrivate, tabs.count == 1, let tab = tabs.first, let web = tab.webView else { return false }
        return web.backForwardList.backList.isEmpty && tab.url?.host == home.host
    }
    /// WebKit pages only (process metrics and sharing are WebKit-specific).
    var loadedWebViews: [WKWebView] { tabs.compactMap(\.webView) }
    /// Awake tabs of any engine, for the loaded-tab budget.
    var loadedTabCount: Int { tabs.lazy.filter { $0.webView != nil }.count }
    var currentTab: Tab? { activeTab }
    func index(of tab: Tab) -> Int { tabs.firstIndex { $0 === tab } ?? NSNotFound }
    func isActive(_ tab: Tab) -> Bool { activeTab === tab }

    func activate(tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        activate(index: index)
        showWindow(nil)
    }

    func close(tab: Tab) {
        if let index = tabs.firstIndex(where: { $0 === tab }) { closeTab(at: index) }
    }

    /// Loads a URL in a given tab. A sleeping tab just gets its URL replaced and loads when opened.
    func load(_ url: URL, in tab: Tab) {
        if tab === activeTab { return load(url) }
        tab.hidesHomeAddress = false
        tab.url = url
        tab.displayURL = url
        tab.interactionState = nil
        tab.hasCommittedPage = false
        tab.sleepSnapshot = nil // shows a different page now
        tab.webView?.load(URLRequest(url: url))
    }

    private enum TabChange { case title, URL, loading, pinned, muted }

    /// Tells extensions a tab property changed. No-op before macOS 15.4.
    private func tabChanged(_ tab: Tab, _ change: TabChange) {
        guard #available(macOS 15.4, *), let controller = extensionController else { return }
        let properties: WKWebExtension.TabChangedProperties
        switch change {
        case .title: properties = .title
        case .URL: properties = .URL
        case .loading: properties = .loading
        case .pinned: properties = .pinned
        case .muted: properties = .muted
        }
        controller.didChangeTabProperties(properties, for: tab)
    }

    /// Loads a URL in the active tab (or a new tab if there is none).
    func load(_ url: URL) {
        guard let tab = activeTab else { return newTab(url: url) }
        tab.hidesHomeAddress = false
        tab.url = url
        // The typed address stays visible until the final page (after redirects) is done.
        tab.displayURL = url
        tab.interactionState = nil
        tab.hasCommittedPage = false
        hideSleepSnapshot(animated: false)
        let webView = tab.webView ?? wake(tab, loadURL: false)
        webView.load(URLRequest(url: url))
        window?.makeFirstResponder(webView)
    }

    func restore(_ saved: SessionState.SavedWindow, reservedLoadedSlots: Int = 0, deferFullScreen: Bool = false) {
        if let frame = saved.frame, let window {
            let rect = NSRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
            let visible = NSScreen.screens.contains { $0.visibleFrame.intersects(rect) }
            if visible { window.setFrame(rect, display: false) }
        }
        tabs = saved.tabs.map { saved in
            let tab = Tab(url: saved.url, title: saved.title)
            tab.owner = self
            tab.isPinned = saved.isPinned ?? false
            tab.keepsAwake = saved.keepsAwake ?? false
            tab.isMuted = saved.isMuted ?? false
            tab.interactionState = saved.interactionData
            return tab
        }
        if #available(macOS 15.4, *) { tabs.forEach { extensionController?.didOpenTab($0) } }
        let active = tabs.indices.contains(saved.activeIndex) ? tabs[saved.activeIndex] : nil
        normalizeTabOrder()
        activate(index: active.flatMap { a in tabs.firstIndex { $0 === a } } ?? 0)
        // Respect the configured loaded-tab limit at startup. Extra pinned tabs retain their state
        // and wake on first click instead of creating an unbounded WebContent process load storm.
        let globallyLoaded = services.windows.reduce(into: 0) { $0 += $1.loadedTabCount }
        let preload = Self.restoredPinnedTabsToPreload(tabs, active: active,
                                                        maxLoadedTabs: services.preferences.maxLoadedTabs,
                                                        loadedTabCount: globallyLoaded,
                                                        reservedLoadedSlots: reservedLoadedSlots)
        for tab in preload { wake(tab) }
        if !preload.isEmpty { refreshTabStrip() }
        // With several windows, the caller enters full screen one window at a time.
        if saved.isFullScreen == true {
            pendingFullScreen = true
            if !deferFullScreen { enterPendingFullScreen {} }
        }
    }

    /// A restored window that was full screen when saved, until it has entered full screen. Counts as
    /// full screen when saving, because the transition is asynchronous and `styleMask` lags behind.
    private(set) var pendingFullScreen = false

    /// Enters full screen if this restored window was in it, then calls `completion`. macOS ignores a
    /// full-screen request made while another window is mid-transition, so callers run these in sequence.
    func enterPendingFullScreen(completion: @escaping @MainActor () -> Void) {
        guard pendingFullScreen, let window, !window.styleMask.contains(.fullScreen) else {
            pendingFullScreen = false
            completion()
            return
        }
        var observers: [NSObjectProtocol] = []
        var finished = false
        let finish: @MainActor () -> Void = { [weak self] in
            guard !finished else { return }
            finished = true
            observers.forEach(NotificationCenter.default.removeObserver)
            self?.pendingFullScreen = false
            completion()
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { finish() }
        })
        // A failed transition posts no notification, so don't block the remaining windows forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish() }
        window.toggleFullScreen(nil)
    }

    func restoreTab(_ saved: SessionState.SavedTab) {
        if tabs.isEmpty {
            restore(.init(tabs: [saved], activeIndex: 0))
            return
        }
        let tab = insertTab(url: saved.url, at: tabs.count, activate: false)
        tab.title = saved.title
        tab.isPinned = saved.isPinned ?? false
        tab.keepsAwake = saved.keepsAwake ?? false
        tab.isMuted = saved.isMuted ?? false
        tab.interactionState = saved.interactionData
        normalizeTabOrder()
        activate(tab: tab)
        sessionChanged()
    }

    static func restoredPinnedTabsToPreload(_ tabs: [Tab], active: Tab?, maxLoadedTabs: Int,
                                            loadedTabCount: Int, reservedLoadedSlots: Int = 0) -> [Tab] {
        // 0 = no limit for the running app, but startup still uses the largest setting as a cap so a
        // session with many pinned tabs doesn't start them all at once.
        let range = BrowserPreferences.maxLoadedTabRange
        let limit = maxLoadedTabs <= 0 ? range.upperBound : min(maxLoadedTabs, range.upperBound)
        let available = max(0, limit - loadedTabCount - max(0, reservedLoadedSlots))
        return Array(tabs.lazy.filter { $0.isPinned && $0 !== active && $0.webView == nil }.prefix(available))
    }

    func savedState() -> SessionState.SavedWindow {
        var saved: [SessionState.SavedTab] = []
        var active = 0
        for (index, tab) in tabs.enumerated() {
            // Temporary extension pages (e.g. passkey confirmation) are not restored.
            guard let url = tab.webView?.url ?? tab.url, !ExtensionSupport.isExtensionScheme(url.scheme) else { continue }
            if index == activeIndex { active = saved.count }
            // A live tab's state must be read from its WebView; a sleeping tab already has it cached.
            let interactionData = (tab.webView?.interactionState ?? tab.interactionState) as? Data
            saved.append(.init(url: url, title: tab.title, isPinned: tab.isPinned, isMuted: tab.isMuted,
                               keepsAwake: tab.keepsAwake, interactionData: interactionData))
        }
        let frame = window?.frame
        let savedFrame = frame.map { SessionState.SavedFrame(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
        return .init(tabs: saved, activeIndex: active, frame: savedFrame,
                     isFullScreen: pendingFullScreen || window?.styleMask.contains(.fullScreen) == true)
    }

    private func sessionChanged(immediate: Bool = true) {
        guard !isPrivate else { return }
        // Structural changes are crash-recovery checkpoints. Navigation metadata is debounced to
        // avoid repeatedly copying every WKWebView interactionState and atomically rewriting JSON.
        if immediate { profile.checkpointSession() } else { profile.scheduleSessionSave() }
        services.sync.localDataChanged()
    }

    private func activate(index: Int) {
        guard tabs.indices.contains(index) else { return }
        if index != activeIndex { hideFindBar(nil) }
        let previous = activeTab
        if let previous, previous !== tabs[index], shouldPauseWhenLeaving(previous) {
            setMediaPaused(true, tab: previous, pauseAllMediaPlayback: false)
        }
        previous?.lastActive = Date()
        hideSleepSnapshot(animated: false)

        activeIndex = index
        let tab = tabs[index]
        tab.lastActive = Date()
        tab.wasViewed = true
        let wasAsleep = tab.webView == nil
        let webView = tab.webView ?? wake(tab)
        rouse(tab)
        if previous !== tab {
            if #available(macOS 15.4, *) { extensionController?.didActivateTab(tab, previousActiveTab: previous) }
            // Remember which tab is open, so a force quit or crash reopens this one (debounced).
            sessionChanged(immediate: false)
        }
        refreshExtensionButtons()

        // Swaps in this tab's page (and its Split View partner), removing pages no longer shown.
        // Fade only for a plain switch between two live pages. Waking a tab shows its snapshot instead,
        // and Split View panes are laid out side by side.
        let fade = previous != nil && previous !== tab && !wasAsleep && shownSplit == nil
            && window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        showVisibleTabs(animated: fade)
        // The snapshot is only useful while the page reloads; once the tab is in use it's stale.
        if wasAsleep, let snapshot = tab.sleepSnapshot { showSleepSnapshot(snapshot) }
        tab.sleepSnapshot = nil
        // Fill the address bar before focusing: while editing, updateToolbar won't overwrite it,
        // so the previous tab's URL could linger.
        addressField.abortEditing()
        addressIsBeingTyped = false
        // abortEditing doesn't send end-editing, so close the suggestions and drop the half-typed
        // query here, or the list for the previous tab stays open (or reappears) over this one.
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestions.hide()
        typedAddress = ""
        addressField.stringValue = addressText(for: tab)
        if focusAddressBarOnActivate {
            focusAddressBarOnActivate = false
            focusAddressBar(nil)
        } else {
            window?.makeFirstResponder(tab.url == nil ? addressField : webView)
        }

        resyncPictureInPicture(of: tab)
        linkStatus.hide()
        refreshTabStrip()
        updateToolbar()
        loadingBar.update(loading: webView.isLoading, progress: webView.estimatedProgress, animated: false)
        // Tab count and memory limits are enforced across all windows right away.
        services.enforceHibernation()
    }

    /// Instagram continues Reels playback after its tab is hidden, unlike the expected feed behavior.
    private func shouldPauseWhenLeaving(_ tab: Tab) -> Bool {
        guard !tab.isPictureInPicture,
              let host = (tab.webView?.url ?? tab.url)?.host?.lowercased() else { return false }
        return host == "instagram.com" || host.hasSuffix(".instagram.com")
    }

    /// Creates a page for a new or sleeping tab and restores its history and scroll position.
    @discardableResult
    private func wake(_ tab: Tab, loadURL: Bool = true) -> WKWebView {
        let configuration = extensionWebViewConfiguration(for: tab.url) ?? makeConfiguration()
        let webView = AskaraWebView(frame: contentView.bounds, configuration: configuration)
        attach(webView, to: tab)
        guard loadURL else { return webView }
        if let state = tab.interactionState {
            webView.interactionState = state
            tab.interactionState = nil
        } else if let url = tab.url {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    private func attach(_ webView: WKWebView, to tab: Tab) {
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.pageZoom = tab.zoom
        // Inspectable from Web Inspector (Develop menu) and from Safari > Develop.
        webView.isInspectable = true
        (webView as? AskaraWebView)?.browser = self
        tab.webView = webView
        // A tab woken from sleep keeps its Device Mode, User Agent, Appearance, and mute settings.
        webView.customUserAgent = tab.effectiveUserAgent
        webView.appearance = tab.colorScheme.flatMap(NSAppearance.init(named:))
        if tab.isMuted { webView.askaraSetMuted(true) }

        tab.observations = [
            webView.observe(\.title) { [weak self, weak tab] web, _ in
                MainActor.assumeIsolated {
                    guard let self, let tab, let title = web.title, !title.isEmpty,
                          tab.title != title else { return }
                    tab.title = title
                    if !self.isPrivate, let url = web.url { self.profile.updateHistoryTitle(title, for: url) }
                    self.tabChanged(tab, .title)
                    self.refreshTabStrip()
                    self.updateToolbar()
                }
            },
            webView.observe(\.url) { [weak self, weak tab] web, _ in
                MainActor.assumeIsolated {
                    guard let tab, let url = web.url else { return }
                    let previousURL = tab.url
                    tab.url = url
                    self?.tabChanged(tab, .URL)
                    // During navigation the URL can jump due to redirects: don't show it.
                    // The address bar updates in didCommit (final page starts showing). Without navigation
                    // (e.g. SPA via pushState), show it immediately.
                    if !web.isLoading {
                        if let previousURL, Self.isDifferentPage(previousURL, url) {
                            self?.pictureInPictureNavigationDidChange(in: tab)
                        }
                        tab.displayURL = url
                        self?.updateToolbar()
                        // SPA navigation (pushState) never reaches didFinish: save it here so a
                        // force quit reopens the page actually shown (debounced).
                        self?.sessionChanged(immediate: false)
                    }
                }
            },
            webView.observe(\.isLoading) { [weak self, weak tab] web, _ in
                MainActor.assumeIsolated {
                    // Navigation failed before commit: revert to the URL of the page being shown.
                    if !web.isLoading, let tab, let url = web.url { tab.displayURL = url }
                    if let tab { self?.tabChanged(tab, .loading) }
                    // estimatedProgress hits 1.0 before isLoading becomes false, so the bar can only
                    // be hidden from here.
                    if let self, let tab, tab === self.activeTab {
                        self.loadingBar.update(loading: web.isLoading, progress: web.estimatedProgress)
                    }
                    self?.updateToolbar()
                    self?.refreshTabStrip()
                }
            },
            webView.observe(\.estimatedProgress) { [weak self, weak tab] web, _ in
                MainActor.assumeIsolated {
                    guard let self, let tab, tab === self.activeTab else { return }
                    self.loadingBar.update(loading: web.isLoading, progress: web.estimatedProgress)
                }
            },
            webView.observe(\.canGoBack) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateToolbar() }
            },
            webView.observe(\.canGoForward) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateToolbar() }
            },
            webView.observe(\.cameraCaptureState) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.mediaChanged() }
            },
            webView.observe(\.microphoneCaptureState) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.mediaChanged() }
            },
        ]
        tab.audioObserver = webView.askaraObservePlayingAudio { [weak self, weak tab] in
            // Sound again (from the page or the control): no longer "paused by Askara".
            if let tab, tab.webView?.askaraIsPlayingAudio == true { tab.mediaPausedByAskara = false }
            self?.mediaChanged()
        }
    }

    /// Extension pages only load with their extension's configuration. Nil for normal pages,
    /// private windows, and systems without extension support (before macOS 15.4).
    private func extensionWebViewConfiguration(for url: URL?) -> WKWebViewConfiguration? {
        guard #available(macOS 15.4, *), extensionController != nil else { return nil }
        return profile.extensions.webViewConfiguration(for: url)
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.applicationNameForUserAgent = UserAgent.applicationName
        // No video/audio autoplay: saves RAM, CPU, and battery.
        config.mediaTypesRequiringUserActionForPlayback = .all
        // Popups only from user clicks.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = true
        // Web apps like code-server copy from script (document.execCommand, clipboard.writeText).
        // WebKit blocks that unless this private preference is on. Reading is gated per site by
        // PagePermissionsScript.
        if config.preferences.responds(to: Selector(("_setJavaScriptCanAccessClipboard:"))) {
            config.preferences.setValue(true, forKey: "javaScriptCanAccessClipboard")
        }
        // Clipboard reads and notifications: per-site dialog (see PagePermissions.swift).
        config.userContentController.addScriptMessageHandler(
            PageMessageHandler(self), contentWorld: .page, name: PagePermissionsScript.handlerName)
        config.userContentController.addUserScript(WKUserScript(
            source: PagePermissionsScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // macOS WKWebView disables PiP by default (no public API), which greys out both the video
        // context menu item and `requestPictureInPicture()`. Same private-preference pattern as DevTools.
        if config.preferences.responds(to: Selector(("_setAllowsPictureInPictureMediaPlayback:"))) {
            config.preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        // Extensions (e.g. Bitwarden) inject their scripts via this controller. Not for private windows.
        if #available(macOS 15.4, *), let extensionController { config.webExtensionController = extensionController }
        if let list = services.ruleList { config.userContentController.add(list) }
        // Detect form input in all frames (including iframes) so tabs with input aren't put to sleep.
        config.userContentController.add(WeakScriptHandler(self), name: FormGuard.handlerName)
        config.userContentController.addUserScript(WKUserScript(
            source: FormGuard.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // Link/image/text under the cursor for the context menu.
        config.userContentController.add(WeakScriptHandler(self), name: ContextMenuProbe.handlerName)
        config.userContentController.addUserScript(WKUserScript(
            source: ContextMenuProbe.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // Address of the hovered link, shown in the bottom-left corner.
        config.userContentController.add(WeakScriptHandler(self), name: LinkHoverProbe.handlerName)
        config.userContentController.addUserScript(WKUserScript(
            source: LinkHoverProbe.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.add(WeakScriptHandler(self), name: PictureInPictureScript.handlerName)
        config.userContentController.addUserScript(WKUserScript(
            source: PictureInPictureScript.source, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        // YouTube video ads are removed from the player data before YouTube's scripts run.
        // Exits immediately on other sites.
        config.userContentController.addUserScript(WKUserScript(
            source: YouTubeAdBlocker.source(rules: services.youTubeAdRules),
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // Spotify web player: mute/skip ads and optionally keep songs in order. Exits on other sites.
        config.userContentController.addUserScript(
            SpotifyEnhancer.userScript(keepsOrder: services.preferences.spotifyKeepsOrder))
        // Tree view for JSON responses, isolated from the page's own scripts.
        config.userContentController.addUserScript(JSONViewer.userScript)
        // "Inspect Element" in the context menu.
        DevTools.enable(on: config)
        if !Passkey.isAvailable {
            // Without the entitlement, WebKit always rejects passkeys. Detect it so we can explain.
            config.userContentController.add(WeakScriptHandler(self), name: "askaraPasskey")
            config.userContentController.addUserScript(WKUserScript(
                source: Passkey.detectionScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        return config
    }

    func applyRuleList(_ list: WKContentRuleList) {
        for tab in tabs {
            guard let controller = tab.webView?.configuration.userContentController else { continue }
            controller.removeAllContentRuleLists()
            controller.add(list)
        }
    }

    // MARK: - Hibernation

    /// Snapshots for the global policy. Shared process memory is counted only once.
    func hibernationSnapshots(seenProcesses: inout Set<pid_t>) -> [TabSnapshot] {
        tabs.enumerated().map { index, tab in
            var bytes: UInt64 = 0
            if let pid = tab.webView?.askaraProcessID, seenProcesses.insert(pid).inserted {
                bytes = ProcessMemory.footprint(pid: pid) ?? 0
            }
            // A muted tab's sound doesn't matter to the user, but a call (camera/mic) still does.
            let audible = tab.isMuted ? (tab.webView?.askaraIsCapturingMedia ?? false) : tab.isPlayingAudio
            return TabSnapshot(id: tab.id, lastActive: tab.lastActive, isLoaded: tab.webView != nil,
                               isActive: isVisible(tab), memoryBytes: bytes,
                               isPlayingAudio: audible, hasUnsavedInput: tab.hasUnsavedInput,
                               keepAwake: keepsAwake(tab), wasViewed: tab.wasViewed,
                               idleTimeout: ((tab.webView?.url ?? tab.url)?.host).flatMap {
                                   services.preferences.sleepTimeout(host: $0)
                               })
        }
    }

    /// Pinned tabs and Memory Saver exception sites never sleep.
    private func keepsAwake(_ tab: Tab) -> Bool {
        if tab.isPinned || tab.keepsAwake || tab.isPictureInPicture { return true }
        guard let host = (tab.webView?.url ?? tab.url)?.host else { return false }
        return services.preferences.keepsAwake(host: host)
    }

    /// `force`: the user asked (Sleep Background Tabs), so exceptions and pinned tabs aren't spared.
    /// `reasons`: why each tab sleeps, for the log.
    func hibernate(tabIDs: Set<UUID>, force: Bool = false, reasons: [UUID: HibernationReason] = [:]) {
        var changed = false
        for tab in tabs
        where !isVisible(tab) && tabIDs.contains(tab.id) && !tab.hasUnsavedInput && !tab.isPictureInPicture
            && (force || !keepsAwake(tab))
            && tab.webView != nil {
            tab.freedBytes = services.exclusiveFootprint(of: tab.webView)
            let reason = force ? "manual" : (reasons[tab.id]?.rawValue ?? "collapsed")
            Log.notice("Askara: tab slept (\(reason), idle \(Int(Date().timeIntervalSince(tab.lastActive)))s, "
                       + "\(ProcessMemory.format(tab.freedBytes))): \(tab.webView?.url?.host ?? tab.url?.host ?? "?")")
            services.recordFreed(tab.freedBytes)
            // Dozing tabs already took one; otherwise grab it now (WebKit finishes it after the drop).
            if tab.sleepSnapshot == nil { captureSleepSnapshot(of: tab) }
            dropWebView(of: tab)
            changed = true
        }
        if changed { refreshTabStrip() }
    }

    /// "Sleep Background Tabs" menu: every tab except the active one (and pinned tabs) in this window.
    @objc func hibernateNowAction(_ sender: Any?) {
        let before = tabs.filter { $0.webView != nil }.count
        hibernate(tabIDs: Set(tabs.filter { !$0.isPinned && !$0.keepsAwake }.map(\.id)), force: true)
        let slept = before - tabs.filter { $0.webView != nil }.count
        showToast(slept > 0 ? String(localized: "\(slept) tabs put to sleep") : String(localized: "No active background tabs"), duration: 2)
    }

    /// Light first step before sleep: the page stays loaded (no reload, JavaScript state kept), but
    /// media is suspended and cached back/forward pages are freed. A snapshot is taken now, while the
    /// page is intact, for when the tab sleeps fully later.
    func doze(tabIDs: Set<UUID>) {
        var dozed: [Tab] = []
        for tab in tabs
        where !isVisible(tab) && tabIDs.contains(tab.id) && !tab.isDozing {
            guard let web = tab.webView else { continue }
            tab.isDozing = true
            web.setAllMediaPlaybackSuspended(true)
            web.askaraClearBackForwardCache()
            captureSleepSnapshot(of: tab)
            dozed.append(tab)
            Log.notice("Askara: tab dozing (idle \(Int(Date().timeIntervalSince(tab.lastActive)))s): "
                        + "\(web.url?.host ?? "?")")
        }
        if !dozed.isEmpty { trimMemoryCache(measuring: dozed) }
    }

    private var lastCacheTrim = Date.distantPast

    /// Empties WebKit's in-memory resource cache (decoded images, scripts) for this window's data store.
    /// Pages that need a resource again fetch it from the disk cache or network, so nothing reloads.
    /// At most once every 2 minutes. Logs how much the dozing tabs' processes shrank, to judge the gain.
    private func trimMemoryCache(measuring dozed: [Tab]) {
        guard Date().timeIntervalSince(lastCacheTrim) > 120 else { return }
        lastCacheTrim = Date()
        let pids = Set(dozed.compactMap { $0.webView?.askaraProcessID })
        let before = pids.reduce(UInt64(0)) { $0 + (ProcessMemory.footprint(pid: $1) ?? 0) }
        let store = dataStore
        Task { @MainActor in
            await store.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
            let after = pids.reduce(UInt64(0)) { $0 + (ProcessMemory.footprint(pid: $1) ?? 0) }
            Log.notice("Askara: memory cache emptied (\(pids.count) dozing tab processes: "
                       + "\(ProcessMemory.format(before)) -> \(ProcessMemory.format(after)))")
        }
    }

    /// Undoes `doze` when the tab is shown again.
    private func rouse(_ tab: Tab) {
        guard tab.isDozing, let web = tab.webView else { return }
        tab.isDozing = false
        web.setAllMediaPlaybackSuspended(false)
    }

    /// Stores a compressed snapshot of the tab's current view. Skipped in Device Mode, where the page
    /// isn't laid out like the window.
    private func captureSleepSnapshot(of tab: Tab) {
        guard tab.device == nil else { return }
        guard let web = tab.webView, web.bounds.width > 0, web.bounds.height > 0 else { return }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        web.takeSnapshot(with: config) { [weak tab] image, _ in
            MainActor.assumeIsolated {
                // Shown again in the meantime: the snapshot would already be stale.
                guard let tab, tab.isDozing || tab.webView == nil, let image else { return }
                self.storeSleepSnapshot(image, on: tab)
            }
        }
    }

    private func storeSleepSnapshot(_ image: NSImage, on tab: Tab) {
        guard let tiff = image.tiffRepresentation,
              let jpeg = NSBitmapImageRep(data: tiff)?
                .representation(using: .jpeg, properties: [.compressionFactor: 0.5]) else { return }
        tab.sleepSnapshot = jpeg
    }

    private func showSleepSnapshot(_ data: Data) {
        guard let image = NSImage(data: data) else { return }
        sleepSnapshotView.image = image
        sleepSnapshotView.alphaValue = 1
        sleepSnapshotView.frame = activeTab.map(paneRect(for:)) ?? contentView.bounds
        sleepSnapshotView.autoresizingMask = shownSplit == nil ? [.width, .height] : []
        contentView.addSubview(sleepSnapshotView, positioned: .above, relativeTo: nil)
        // Never cover the page for long if loading stalls.
        sleepSnapshotTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideSleepSnapshot(animated: true) }
        sleepSnapshotTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func hideSleepSnapshot(animated: Bool) {
        sleepSnapshotTimeout?.cancel()
        sleepSnapshotTimeout = nil
        guard sleepSnapshotView.superview != nil else { return }
        guard animated else {
            sleepSnapshotView.removeFromSuperview()
            sleepSnapshotView.image = nil
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            sleepSnapshotView.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // A newer snapshot may have been shown during the fade.
                guard let self, self.sleepSnapshotView.alphaValue == 0 else { return }
                self.sleepSnapshotView.removeFromSuperview()
                self.sleepSnapshotView.image = nil
            }
        })
    }

    /// The active tab's page has rendered (or failed): reveal it.
    private func pageSettled(_ webView: WKWebView) {
        if webView === activeTab?.webView { hideSleepSnapshot(animated: true) }
        tabs.first(where: { $0.webView === webView })?.readerPending = false
    }

    private func dropWebView(of tab: Tab) {
        guard let webView = tab.webView else { return }
        if let url = webView.url { tab.url = url }
        // Keep back/forward history and scroll position so the tab feels intact when woken.
        if let web = tab.webView { tab.interactionState = web.interactionState }
        tab.readerOriginalURL = nil
        tab.readerPending = false
        tab.webView = nil
        DevTools.close(for: webView)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        services.mediaStateChanged()
    }

    private func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        let tab = tabs[index]
        if !isPrivate, let saved = savedTab(tab) {
            profile.recentlyClosed.push(.tab(id: UUID(), closedAt: Date(), tab: saved))
        }
        let partner = splitPartner(of: tab)
        let splitEnded = endSplit(containing: tab)
        dropWebView(of: tab)
        tabs.remove(at: index)
        if #available(macOS 15.4, *) { extensionController?.didCloseTab(tab, windowIsClosing: tabs.isEmpty) }
        if tabs.isEmpty {
            activeIndex = -1
            window?.close()
            return
        }
        settleAfterRemoving(index: index, partner: partner, splitEnded: splitEnded)
        sessionChanged()
    }

    /// The other tab of the Split View pair, if `tab` is in it.
    private func splitPartner(of tab: Tab) -> Tab? {
        guard let pair = splitPair else { return nil }
        if pair.left === tab { return pair.right }
        if pair.right === tab { return pair.left }
        return nil
    }

    /// After a tab left `tabs`: fixes the active index. Closing the active side of Split View
    /// selects the other side, which then fills the window.
    private func settleAfterRemoving(index: Int, partner: Tab?, splitEnded: Bool) {
        if index < activeIndex {
            activeIndex -= 1
            refreshTabStrip()
        } else if index == activeIndex {
            activeIndex = -1 // old tab is already detached; don't touch it again
            let next = partner.flatMap { p in tabs.firstIndex { $0 === p } } ?? min(index, tabs.count - 1)
            activate(index: next)
            return
        } else {
            refreshTabStrip()
        }
        if splitEnded { showVisibleTabs() }
    }

    private func savedTab(_ tab: Tab) -> SessionState.SavedTab? {
        guard let url = tab.webView?.url ?? tab.url, !ExtensionSupport.isExtensionScheme(url.scheme) else { return nil }
        let interactionData = (tab.webView?.interactionState ?? tab.interactionState) as? Data
        return .init(url: url, title: tab.title, isPinned: tab.isPinned, isMuted: tab.isMuted,
                     keepsAwake: tab.keepsAwake, interactionData: interactionData)
    }

    // MARK: - Tab order, pinning, muting

    /// Replaces the tab order, keeping the active tab and telling extensions about moves.
    private func reorder(_ newOrder: [Tab]) {
        guard newOrder.map(ObjectIdentifier.init) != tabs.map(ObjectIdentifier.init) else { return }
        let active = activeTab
        let old = tabs
        tabs = newOrder
        if let active, let index = tabs.firstIndex(where: { $0 === active }) { activeIndex = index }
        guard #available(macOS 15.4, *), let controller = extensionController else { return }
        for (newIndex, tab) in tabs.enumerated() {
            if let oldIndex = old.firstIndex(where: { $0 === tab }), oldIndex != newIndex {
                controller.didMoveTab(tab, from: oldIndex, in: self)
            }
        }
    }

    /// Pinned tabs first, otherwise in the same order.
    private func normalizeTabOrder() {
        reorder(tabs.filter(\.isPinned) + tabs.filter { !$0.isPinned })
    }

    /// The tab a menu item acts on: the right-clicked tab, or the active tab (main menu).
    private func targetTab(_ sender: Any?) -> Tab? {
        ((sender as? NSMenuItem)?.representedObject as? Tab).flatMap { t in tabs.contains { $0 === t } ? t : nil }
            ?? activeTab
    }

    private func tabsChanged() {
        refreshTabStrip()
        sessionChanged()
    }

    func setPinned(_ pinned: Bool, tab: Tab) {
        guard tab.isPinned != pinned, tabs.contains(where: { $0 === tab }) else { return }
        var order = tabs.filter { $0 !== tab }
        let pinnedCount = order.filter(\.isPinned).count
        tab.isPinned = pinned
        // Pinning puts the tab at the end of the pinned tabs; unpinning puts it right after them.
        order.insert(tab, at: pinnedCount)
        reorder(order)
        normalizeTabOrder()
        tabChanged(tab, .pinned)
        tabsChanged()
        // A pinned tab never sleeps, so load it now.
        if pinned, tab.webView == nil { wake(tab); refreshTabStrip() }
    }

    func setMuted(_ muted: Bool, tab: Tab) {
        guard tab.isMuted != muted else { return }
        tab.isMuted = muted
        tab.webView?.askaraSetMuted(muted)
        tabChanged(tab, .muted)
        refreshTabStrip()
        sessionChanged()
    }

    @objc func togglePinTabAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        setPinned(!tab.isPinned, tab: tab)
    }

    @objc func toggleKeepTabAwakeAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        tab.keepsAwake.toggle()
        // A tab that never sleeps should be loaded, like a pinned one.
        if tab.keepsAwake, tab.webView == nil { wake(tab) }
        refreshTabStrip()
        sessionChanged()
    }

    @objc func toggleMuteTabAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        setMuted(!tab.isMuted, tab: tab)
    }

    @objc func duplicateTabAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        duplicate(tab, activate: true)
    }

    /// Clones navigation history without creating another WebContent process until the tab is selected.
    @objc func duplicateTabInBackgroundAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        duplicate(tab, activate: false)
    }

    private func duplicate(_ tab: Tab, activate: Bool) {
        guard let url = tab.webView?.url ?? tab.url,
              let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        // WebKit restores the copied navigation list and scroll position when this tab wakes.
        // The WebView itself stays independent, so page JavaScript and forms are never shared.
        let interactionData = (tab.webView?.interactionState ?? tab.interactionState) as? Data
        let copy = insertTab(url: url, at: index + 1, activate: false)
        copy.title = tab.title
        copy.zoom = tab.zoom
        copy.interactionState = interactionData.map { Data($0) }
        copy.device = tab.device
        copy.deviceLandscape = tab.deviceLandscape
        copy.userAgentOverride = tab.userAgentOverride
        copy.disablesCaches = tab.disablesCaches
        copy.colorScheme = tab.colorScheme
        copy.isMuted = tab.isMuted
        copy.isPinned = tab.isPinned
        copy.keepsAwake = tab.keepsAwake
        normalizeTabOrder()
        if activate { self.activate(tab: copy) } else { refreshTabStrip() }
        sessionChanged()
    }

    @objc func reloadTabAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        if let web = tab.webView { web.reload() } else { activate(tab: tab) }
    }

    @objc func closeTargetTabAction(_ sender: Any?) {
        guard let tab = targetTab(sender) else { return }
        close(tab: tab)
    }

    /// Closes every other tab except pinned ones (they're meant to stay).
    @objc func closeOtherTabsAction(_ sender: Any?) {
        guard let keep = targetTab(sender) else { return }
        activate(tab: keep)
        for tab in tabs.reversed() where tab !== keep && !tab.isPinned { close(tab: tab) }
    }

    // MARK: - Tab menu

    private func menuItem(_ title: String, _ action: Selector, _ object: Any?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = object
        return item
    }

    private func tabMenu(for tab: Tab) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(menuItem(String(localized: "Reload"), #selector(reloadTabAction(_:)), tab))
        menu.addItem(menuItem(String(localized: "Duplicate Tab"), #selector(duplicateTabAction(_:)), tab))
        menu.addItem(menuItem(String(localized: "Duplicate Tab in Background"),
                              #selector(duplicateTabInBackgroundAction(_:)), tab))
        if !isPrivate, tabs.count > 1 {
            menu.addItem(menuItem(String(localized: "Move Tab to New Window"), #selector(moveTabToNewWindowAction(_:)), tab))
        }
        if splitPartner(of: tab) != nil {
            menu.addItem(menuItem(String(localized: "Close Split View"), #selector(closeSplitViewAction(_:)), tab))
        } else if tab !== activeTab {
            menu.addItem(menuItem(String(localized: "Open in Split View"), #selector(openInSplitViewAction(_:)), tab))
        }
        menu.addItem(menuItem(tab.isPinned ? String(localized: "Unpin Tab") : String(localized: "Pin Tab"),
                              #selector(togglePinTabAction(_:)), tab))
        let awake = menuItem(String(localized: "Keep Tab Awake"), #selector(toggleKeepTabAwakeAction(_:)), tab)
        awake.state = tab.keepsAwake || tab.isPinned ? .on : .off
        awake.isEnabled = !tab.isPinned
        menu.addItem(awake)
        menu.addItem(menuItem(tab.isMuted ? String(localized: "Unmute Tab") : String(localized: "Mute Tab"),
                              #selector(toggleMuteTabAction(_:)), tab))
        menu.addItem(.separator())
        menu.addItem(menuItem(String(localized: "Close Tab"), #selector(closeTargetTabAction(_:)), tab))
        menu.addItem(menuItem(String(localized: "Close Other Tabs"), #selector(closeOtherTabsAction(_:)), tab))
        menu.addItem(menuItem(String(localized: "Close Tabs to the Right"), #selector(closeTabsToRightAction(_:)), tab))
        menu.addItem(menuItem(String(localized: "Close Duplicate Tabs"), #selector(closeDuplicateTabsAction(_:)), tab))
        return menu
    }

    // MARK: - Memory Saver

    /// View > Keep This Site Awake: the active site's tabs never sleep (Memory Saver exception).
    @objc func toggleKeepAwakeAction(_ sender: Any?) {
        guard let host = activeSiteHost else { return }
        let site = SiteSettings.key(for: host)
        let awake = services.preferences.keepsAwake(host: host)
        services.updatePreferences { prefs in
            if awake {
                // Also covers an exception saved for a parent domain.
                SiteSettings.candidates(for: host).forEach { prefs.removeKeepAwakeSite($0) }
            } else {
                prefs.addKeepAwakeSite(site)
            }
        }
        showToast(awake ? String(localized: "\(site) can sleep again") : String(localized: "\(site) will stay awake"),
                  duration: 2)
    }

    /// View > Sleep This Site: tag 0 = the Settings timeout, otherwise minutes for the active site.
    @objc func siteSleepAction(_ sender: NSMenuItem) {
        guard let host = activeSiteHost else { return NSSound.beep() }
        let minutes = sender.tag
        var site: String?
        services.updatePreferences { prefs in
            // Clears a rule saved for a parent domain too, so "Default" really means default.
            if minutes == 0 { SiteSettings.candidates(for: host).forEach { prefs.setSiteSleep($0, minutes: nil) } }
            site = prefs.setSiteSleep(host, minutes: minutes)
        }
        guard let site else { return NSSound.beep() }
        showToast(minutes == 0 ? String(localized: "\(site) uses the Memory Saver setting")
                               : String(localized: "\(site) sleeps after \(minutes) min in the background"), duration: 2)
    }

    // MARK: - Actions: tabs & navigation

    @objc func newTabAction(_ sender: Any?) { openBlankTab() }
    @objc func closeTabAction(_ sender: Any?) { closeTab(at: activeIndex) }
    @objc func backAction(_ sender: Any?) { activeTab?.webView?.goBack() }
    @objc func forwardAction(_ sender: Any?) { activeTab?.webView?.goForward() }
    @objc private func homeAction(_ sender: Any?) { load(services.homeURL) }

    /// Data for the Tab menu: open tabs only.
    var tabMenuEntries: [(title: String, isActive: Bool, isSleeping: Bool)] {
        tabs.enumerated().map { ($1.title, $0 == activeIndex, $1.webView == nil) }
    }

    @objc func selectTabFromMenu(_ sender: NSMenuItem) { activate(index: sender.tag) }

    /// ⌘1–⌘8 select the nth tab, ⌘9 selects the last tab.
    @objc func selectTabNumberAction(_ sender: NSMenuItem) {
        guard !tabs.isEmpty else { return }
        activate(index: sender.tag >= 9 ? tabs.count - 1 : min(sender.tag - 1, tabs.count - 1))
    }

    @objc func reloadAction(_ sender: Any?) {
        guard let web = activeTab?.webView else { return }
        if web.isLoading { web.stopLoading() } else { web.reload() }
    }

    @objc func nextTabAction(_ sender: Any?) {
        guard !tabs.isEmpty else { return }
        activate(index: (activeIndex + 1) % tabs.count)
    }

    @objc func previousTabAction(_ sender: Any?) {
        guard !tabs.isEmpty else { return }
        activate(index: (activeIndex - 1 + tabs.count) % tabs.count)
    }

    /// Order of the ⌃Tab cycle in progress (most recently used first). Kept while Control is held,
    /// so pressing Tab again walks further back instead of bouncing between two tabs.
    private var recentTabCycle: [Tab]?
    private var recentTabPosition = 0
    private var controlKeyMonitor: Any?

    /// ⌃Tab / ⌃⇧Tab: recently used tabs, like the app switcher. Tag 1 = backwards.
    @objc func recentTabAction(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        if recentTabCycle == nil {
            let active = activeTab
            recentTabCycle = tabs.sorted { a, b in
                if a === active { return true }
                if b === active { return false }
                return a.lastActive > b.lastActive
            }
            recentTabPosition = 0
            watchControlRelease()
        }
        guard let cycle = recentTabCycle?.filter({ tab in tabs.contains { $0 === tab } }), cycle.count > 1 else {
            recentTabCycle = nil
            return
        }
        recentTabCycle = cycle
        let step = (sender as? NSMenuItem)?.tag == 1 ? -1 : 1
        recentTabPosition = (recentTabPosition + step + cycle.count) % cycle.count
        activate(tab: cycle[recentTabPosition])
        // A menu shortcut without Control held (e.g. from the menu bar): one step only.
        if !NSEvent.modifierFlags.contains(.control) { endRecentTabCycle() }
    }

    private func watchControlRelease() {
        guard controlKeyMonitor == nil else { return }
        controlKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                if !event.modifierFlags.contains(.control) { self?.endRecentTabCycle() }
            }
            return event
        }
    }

    private func endRecentTabCycle() {
        recentTabCycle = nil
        if let monitor = controlKeyMonitor { NSEvent.removeMonitor(monitor) }
        controlKeyMonitor = nil
    }

    /// Tab > Move Tab to New Window: the live page (history, scroll, logins) moves along.
    @objc func moveTabToNewWindowAction(_ sender: Any?) {
        guard !isPrivate, tabs.count > 1, let tab = targetTab(sender),
              let oldIndex = tabs.firstIndex(where: { $0 === tab }) else { return NSSound.beep() }
        let target = services.makeWindow(profile: profile)
        if let newWindow = target.window, let source = self.window {
            newWindow.setContentSize(source.contentLayoutRect.size)
            newWindow.setFrameTopLeftPoint(NSPoint(x: source.frame.minX + 30, y: source.frame.maxY - 30))
        }
        removeTabForMove(tab)
        target.adopt(tab, at: 0, from: self, oldIndex: oldIndex)
    }

    /// ⌘K: search tabs, menu commands, bookmarks, and history from one field.
    @objc func showCommandPaletteAction(_ sender: Any?) {
        CommandPalette.toggle(for: self, services: services)
    }

    @objc func focusAddressBar(_ sender: Any?) {
        window?.makeFirstResponder(addressField)
        addressField.currentEditor()?.selectAll(nil)
        addressField.showStartIfAllSelected()
    }

    @objc private func addressSubmitted(_ sender: NSTextField) {
        suggestionTask?.cancel()
        suggestionTask = nil
        if let chosen = suggestions.isVisible ? suggestions.selected : nil { return chooseSuggestion(chosen) }
        suggestions.hide()
        guard let url = AddressParser.url(from: sender.stringValue,
                                          searchTemplate: services.searchEngine.searchTemplate) else { return }
        load(url)
    }

    private func chooseSuggestion(_ suggestion: AddressSuggestion) {
        suggestions.hide()
        addressField.stringValue = suggestion.kind == .search
            ? suggestion.title : AddressParser.displayString(for: suggestion.url)
        load(suggestion.url)
    }

    private func scheduleSuggestions() {
        suggestionTask?.cancel()
        // Deleting text must not bring the completion straight back.
        // Backspace on the selected completion leaves the typed text unchanged, hence <=.
        let isDeleting = addressField.stringValue.count <= typedAddress.count
        typedAddress = addressField.stringValue
        let query = typedAddress
        // Keep the old rows on screen until the new ones arrive (no hide/show flicker), but never
        // let Enter choose a row computed for the previous query.
        suggestions.clearSelection()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            suggestionTask = nil
            suggestions.hide()
            return
        }
        // Snapshot value types once. The nonisolated worker runs away from AppKit's main thread,
        // while remaining part of this Task so cancellation propagates into ranking.
        let history = profile.history.entries
        let bookmarks = profile.bookmarks.bookmarks
        let engine = services.searchEngine
        let searchSubtitle = String(localized: "Search with \(engine.name)")
        suggestionTask = Task { @MainActor [weak self] in
            guard let found = await Self.rankSuggestions(query: query, history: history, bookmarks: bookmarks),
                  !Task.isCancelled, let self, self.addressField.stringValue == query else { return }
            self.suggestionTask = nil
            let rows = AddressSuggester.withSearchRow(found, query: query, engine: engine, subtitle: searchSubtitle)
            self.suggestions.show(rows, below: self.addressBar)
            if !isDeleting { self.applyInlineCompletion(typed: query, top: found.first) }
        }
    }

    /// Fills the rest of the top suggestion's address after the caret, selected so the next
    /// keystroke replaces it and Enter accepts it.
    private func applyInlineCompletion(typed: String, top: AddressSuggestion?) {
        guard let editor = addressField.currentEditor() as? NSTextView,
              editor.selectedRange.location == (typed as NSString).length,
              editor.selectedRange.length == 0,
              let completed = AddressSuggester.inlineCompletion(for: typed, topSuggestion: top) else { return }
        let typedLength = (typed as NSString).length
        addressField.stringValue = completed
        editor.setSelectedRange(NSRange(location: typedLength, length: (completed as NSString).length - typedLength))
    }

    nonisolated private static func rankSuggestions(query: String, history: [HistoryEntry],
                                                    bookmarks: [Bookmark]) async -> [AddressSuggestion]? {
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        guard !Task.isCancelled else { return nil }
        let found = AddressSuggester.suggestions(for: query, history: history, bookmarks: bookmarks,
                                                 isCancelled: { Task.isCancelled })
        return Task.isCancelled ? nil : found
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === addressField else { return }
        addressField.collapseNewlines()
        addressIsBeingTyped = true
        scheduleSuggestions()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === addressField else { return }
        addressIsBeingTyped = false
        suggestionTask?.cancel()
        suggestionTask = nil
        // Let a click on a suggestion row land before the panel disappears.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.addressField.currentEditor() == nil else { return }
            self.suggestions.hide()
        }
    }

    /// ⌘D / star: adds the page and shows a popover to rename or pick a folder, like Chrome.
    /// Already bookmarked: the popover opens for editing (Remove is there).
    @objc func toggleBookmarkAction(_ sender: Any?) {
        guard let tab = activeTab, let url = tab.webView?.url ?? tab.url else { return }
        let existing = profile.bookmarks.node(for: url)
        let id = existing?.id ?? profile.editBookmarks { $0.add(url: url, title: tab.title)?.id }
        guard let id else { return }
        if window?.isVisible == true, !bookmarkButton.isHiddenOrHasHiddenAncestor {
            BookmarkPopover.show(profile: profile, id: id, relativeTo: bookmarkButton)
        } else {
            showToast(String(localized: "Bookmark added: \(tab.title)"), duration: 2)
        }
    }

    @objc func openInSafariAction(_ sender: Any?) {
        guard let url = activeTab?.url,
              let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
        else { return }
        NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Actions: context menu

    @objc func openLinkInNewTab(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        newTab(url: url)
    }

    @objc func openLinkInBackgroundTab(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        newTab(url: url, activate: false)
    }

    @objc func openLinkInPrivateWindow(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        services.makeWindow(profile: profile, isPrivate: true).newTab(url: url)
    }

    @objc func searchSelection(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, let url = services.searchEngine.searchURL(for: text) else { return }
        newTab(url: url)
    }

    @objc func copyPageAddress(_ sender: Any?) {
        guard let url = shareablePageURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        showToast(String(localized: "Address copied"), duration: 1.5)
    }

    @objc func copyContextValue(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    /// Address to share for the active page: tracking parameters removed when that setting is on.
    private var shareablePageURL: URL? {
        guard let url = activeTab?.displayURL ?? activeTab?.url else { return nil }
        return services.preferences.stripsTrackingParameters ? URLCleaner.clean(url) : url
    }

    /// File > Share…: AirDrop, Messages, Mail, Notes, and other share extensions.
    @objc func sharePageAction(_ sender: Any?) {
        guard let url = shareablePageURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let picker = NSSharingServicePicker(items: [url])
        sharePicker = picker
        // Opens under the Share button; from the menu bar or the main menu, which have no button of their
        // own, it still opens there (or under the main menu button while the address bar is empty).
        let anchor: NSView = shareButton.isHiddenOrHasHiddenAncestor ? moreButton : shareButton
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    /// View > Show Reader (⇧⌘R): the article text without menus, ads, and sidebars. Shown in the same tab;
    /// Back or Hide Reader returns to the page.
    @objc func toggleReaderAction(_ sender: Any?) {
        guard let tab = activeTab, let web = tab.webView else { return }
        if let original = tab.readerOriginalURL {
            tab.readerOriginalURL = nil
            web.load(URLRequest(url: original))
            return
        }
        guard let url = web.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        web.evaluateJavaScript(ReaderMode.extractionScript, in: nil, in: .defaultClient) { [weak self, weak web, weak tab] result in
            MainActor.assumeIsolated {
                guard let self, let web, let tab, tab.webView === web, web.url == url else { return }
                guard case .success(let payload) = result, let article = ReaderArticle(payload: payload),
                      article.isReadable else {
                    return self.showToast(String(localized: "Reader isn't available for this page"), duration: 2.5)
                }
                let html = ReaderDocument.html(for: article,
                                               minutesLabel: String(localized: "\(article.readingMinutes) min read"))
                tab.readerOriginalURL = url
                tab.readerPending = true
                // The original address stays as the base, so the address bar and Hide Reader still point at it.
                web.loadHTMLString(html, baseURL: url)
            }
        }
    }

    /// ⌃⇧⌘C: `[Title](URL)`, for notes and chats.
    @objc func copyMarkdownLinkAction(_ sender: Any?) {
        guard let url = shareablePageURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(LinkFormat.markdown(title: activeTab?.title ?? "", url: url), forType: .string)
        showToast(String(localized: "Markdown link copied"), duration: 1.5)
    }

    /// Right-click on selected text: a link that scrolls to and highlights the selection.
    @objc func copyLinkToHighlight(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        showToast(String(localized: "Link to highlight copied"), duration: 1.5)
    }

    /// Link to the selection on the active page, or nil when the page isn't a web page.
    func highlightLink(selection: String, tail: String?) -> URL? {
        guard let page = activeTab?.webView?.url, ["http", "https"].contains(page.scheme ?? "") else { return nil }
        let base = services.preferences.stripsTrackingParameters ? URLCleaner.clean(page) : page
        return TextFragment.url(for: base, selection: selection, tail: tail)
    }

    // MARK: - Actions: Paste and Go

    /// Clipboard text as a single line, or nil if there's nothing usable.
    private var clipboardAddressText: String? {
        guard let raw = NSPasteboard.general.string(forType: .string) else { return nil }
        let text = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty || text.count > 2048 ? nil : text
    }

    /// "Paste and Go" for an address, "Paste and Search" for other text; nil if the clipboard is empty.
    func pasteAndGoTitle() -> String? {
        guard let text = clipboardAddressText else { return nil }
        let template = services.searchEngine.searchTemplate
        let isSearch = AddressParser.url(from: text, searchTemplate: template)
            == AddressParser.searchURL(for: text, template: template)
        return isSearch ? String(localized: "Paste and Search") : String(localized: "Paste and Go")
    }

    /// ⇧⌘V in the address bar / right-click menu: replaces the address with the clipboard and opens it.
    @objc func pasteAndGoAction(_ sender: Any?) {
        guard let text = clipboardAddressText,
              let url = AddressParser.url(from: text, searchTemplate: services.searchEngine.searchTemplate) else {
            return NSSound.beep()
        }
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestions.hide()
        addressField.stringValue = text
        load(url)
    }

    // MARK: - Actions: closing tabs in bulk

    /// Closes the tabs after the given one (pinned tabs always come first, so none are affected).
    @objc func closeTabsToRightAction(_ sender: Any?) {
        guard let keep = targetTab(sender), let index = tabs.firstIndex(where: { $0 === keep }) else { return }
        let closing = tabs[(index + 1)...].filter { !$0.isPinned }
        guard !closing.isEmpty else { return }
        if let active = activeTab, closing.contains(where: { $0 === active }) { activate(tab: keep) }
        closing.reversed().forEach { close(tab: $0) }
    }

    /// Closes tabs showing a page that's already open in another tab. The active tab and pinned tabs stay.
    @objc func closeDuplicateTabsAction(_ sender: Any?) {
        let duplicates = duplicateTabs
        guard !duplicates.isEmpty else { return }
        duplicates.reversed().forEach { close(tab: $0) }
        showToast(duplicates.count == 1 ? String(localized: "Closed 1 duplicate tab")
                                        : String(localized: "Closed \(duplicates.count) duplicate tabs"), duration: 2)
    }

    private var duplicateTabs: [Tab] {
        let urls = tabs.map { $0.webView?.url ?? $0.url }
        return TabCleanup.duplicateIndices(urls: urls, preferring: activeIndex >= 0 ? activeIndex : nil)
            .map { tabs[$0] }.filter { !$0.isPinned }
    }

    private func hasTabsToRight(of tab: Tab?) -> Bool {
        guard let tab, let index = tabs.firstIndex(where: { $0 === tab }) else { return false }
        return tabs[(index + 1)...].contains { !$0.isPinned }
    }

    // MARK: - Actions: Develop

    @objc func showWebInspectorAction(_ sender: Any?) { openDevTools(.inspector) }
    @objc func showConsoleAction(_ sender: Any?) { openDevTools(.console) }
    @objc func showResourcesAction(_ sender: Any?) { openDevTools(.resources) }
    @objc func selectElementAction(_ sender: Any?) { openDevTools(.elementSelection) }

    private func openDevTools(_ panel: DevTools.Panel) {
        guard let web = activeTab?.webView else { return }
        if !DevTools.open(panel, for: web) {
            showToast(String(localized: "Web Inspector isn't available on this macOS version. Use Safari > Develop > Askara."), duration: 5)
        }
    }

    @objc func viewSourceAction(_ sender: Any?) {
        guard let tab = activeTab, let url = tab.webView?.url, ["http", "https"].contains(url.scheme ?? "") else { return }
        tab.webView?.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, _ in
            guard let self, let html = result as? String else { return }
            SourceWindow.show(html: html, url: url, relativeTo: self.window)
        }
    }

    @objc func reloadIgnoringCacheAction(_ sender: Any?) { activeTab?.webView?.reloadFromOrigin() }

    @objc private func showPrivacyDashboard(_ sender: NSButton) {
        guard let host = activeSiteHost else { return NSSound.beep() }
        let secure = (activeTab?.webView?.url ?? activeTab?.url)?.scheme?.lowercased() == "https"
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: 220)
        popover.contentViewController = PrivacyDashboardController(profile: profile, host: host, secure: secure)
        privacyPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }

    func pictureInPictureState(in webView: WKWebView?, frameID: String, frame: WKFrameInfo,
                               eligible: Bool, active: Bool) {
        guard let webView, let tab = tabs.first(where: { $0.webView === webView }) else { return }
        if eligible || active {
            tab.pictureInPictureFrames[frameID] = (eligible, active, frame)
        } else {
            tab.pictureInPictureFrames.removeValue(forKey: frameID)
        }
        let wasActive = tab.isPictureInPicture
        let states = tab.pictureInPictureFrames.values.map { (eligible: $0.eligible, active: $0.active) }
        let aggregate = Self.aggregatePictureInPictureStates(states)
        let activeFrame = tab.pictureInPictureFrames.values.first { $0.active }
        let candidateFrame = activeFrame ?? tab.pictureInPictureFrames.values.first { $0.eligible }
        tab.pictureInPictureEligible = aggregate.eligible
        tab.isPictureInPicture = aggregate.active
        tab.pictureInPictureFrame = candidateFrame?.frame
        if tab.isPictureInPicture, !wasActive { PictureInPictureMover.shared.pictureInPictureDidStart() }
        // PiP ended while the page was kept hidden for it: release the view now.
        if !tab.isPictureInPicture, webView.isHidden, !isVisible(tab) { webView.removeFromSuperview() }
        if tab === activeTab {
            pictureInPictureButton.isEnabled = tab.pictureInPictureEligible
            pictureInPictureButton.isHidden = !tab.pictureInPictureEligible
            pictureInPictureButton.contentTintColor = tab.isPictureInPicture ? .controlAccentColor : .secondaryLabelColor
        }
    }

    private static func isDifferentPage(_ lhs: URL, _ rhs: URL) -> Bool {
        var left = URLComponents(url: lhs, resolvingAgainstBaseURL: false)
        var right = URLComponents(url: rhs, resolvingAgainstBaseURL: false)
        left?.fragment = nil
        right?.fragment = nil
        return left?.url != right?.url
    }

    private func pictureInPictureNavigationDidChange(in tab: Tab) {
        guard let web = tab.webView else { return }
        let states = tab.pictureInPictureFrames
        let frames: [WKFrameInfo?] = [nil] + states.values.map(\.frame).filter { !$0.isMainFrame }
        for (frameID, state) in states {
            pictureInPictureState(in: web, frameID: frameID, frame: state.frame,
                                  eligible: state.eligible, active: false)
        }
        Task { @MainActor [weak web] in
            for frame in frames {
                _ = try? await web?.callAsyncJavaScript(
                    "await window.__askaraPiPNavigationDidChange?.(); return null;", arguments: [:],
                    in: frame, contentWorld: .page)
            }
        }
    }

    static func aggregatePictureInPictureStates(
        _ states: [(eligible: Bool, active: Bool)]
    ) -> (eligible: Bool, active: Bool) {
        (states.contains { $0.eligible || $0.active }, states.contains { $0.active })
    }

    @objc func togglePictureInPicture(_ sender: Any?) {
        guard let tab = activeTab else { return NSSound.beep() }
        togglePictureInPicture(of: tab)
    }

    /// Also used by the media control for tabs in the background or in other windows.
    func togglePictureInPicture(of tab: Tab) {
        guard let web = tab.webView, tab.pictureInPictureEligible else { return NSSound.beep() }
        Task { @MainActor [weak self, weak web] in
            guard let self, let web else { return }
            do {
                let result = try await web.callAsyncJavaScript("return await window.__askaraTogglePiP();", arguments: [:],
                                                               in: tab.pictureInPictureFrame, contentWorld: .page)
                if (result as? Bool) != true { self.showToast(String(localized: "Picture in Picture isn't available for this video"), duration: 3) }
            } catch {
                self.showToast(String(localized: "Picture in Picture isn't available for this video"), duration: 3)
            }
        }
    }

    // MARK: - Media control

    /// Sound, camera, or microphone changed in one of this window's tabs.
    private func mediaChanged() {
        refreshTabStrip()
        services.mediaStateChanged()
    }

    /// Toolbar media button: shown in every window while any tab (in any window) has media.
    func updateMediaButton() {
        let media = services.mediaTabs
        mediaButton.isHidden = media.isEmpty
        let playing = media.contains { $0.webView?.askaraIsPlayingAudio == true && !$0.isMuted }
        let label = String(localized: "Media")
        mediaButton.image = NSImage(systemSymbolName: playing ? "waveform" : "play.circle", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        mediaButton.contentTintColor = playing ? .controlAccentColor : .secondaryLabelColor
    }

    @objc private func showMediaMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.minimumWidth = 280
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String, _ action: Selector, _ tab: Tab?, indent: Bool = true) {
            let item = menuItem(title, action, tab)
            item.image = menuIcon(symbol)
            item.indentationLevel = indent ? 1 : 0
            menu.addItem(item)
        }
        let media = services.mediaTabs
        for (index, tab) in media.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            let web = tab.webView
            let header = menuItem(tab.title, #selector(showMediaTabAction(_:)), tab)
            header.image = FaviconStore.shared.icon(for: web?.url ?? tab.url).map { icon in
                let small = icon.copy() as? NSImage ?? icon
                small.size = NSSize(width: 16, height: 16)
                return small
            } ?? menuIcon("globe")
            header.toolTip = (web?.url ?? tab.url)?.host
            menu.addItem(header)
            let playing = web?.askaraIsPlayingAudio == true
            // A call (camera/mic) without sound has nothing to pause.
            if playing || tab.mediaPausedByAskara {
                add(playing ? String(localized: "Pause") : String(localized: "Play"),
                    playing ? "pause.fill" : "play.fill", #selector(toggleMediaPlaybackAction(_:)), tab)
            }
            add(tab.isMuted ? String(localized: "Unmute Tab") : String(localized: "Mute Tab"),
                tab.isMuted ? "speaker.wave.2" : "speaker.slash", #selector(toggleMediaMuteAction(_:)), tab)
            if tab.pictureInPictureEligible {
                add(tab.isPictureInPicture ? String(localized: "Exit Picture in Picture") : String(localized: "Picture in Picture"),
                    "pip", #selector(toggleMediaPictureInPictureAction(_:)), tab)
            }
        }
        if media.filter({ $0.webView?.askaraIsPlayingAudio == true }).count > 1 {
            menu.addItem(.separator())
            add(String(localized: "Pause All Media"), "pause.circle", #selector(pauseAllMediaAction(_:)), nil, indent: false)
        }
        guard !media.isEmpty else { return NSSound.beep() }
        showToolbarMenu(menu, below: sender)
    }

    /// The media control's tab, which may live in another window. Ignores tabs that were closed since.
    private func mediaTab(_ sender: Any?) -> Tab? {
        guard let tab = (sender as? NSMenuItem)?.representedObject as? Tab,
              tab.owner?.allTabs.contains(where: { $0 === tab }) == true else { return nil }
        return tab
    }

    @objc func showMediaTabAction(_ sender: Any?) {
        guard let tab = mediaTab(sender), let owner = tab.owner else { return }
        owner.activate(tab: tab)
        owner.window?.makeKeyAndOrderFront(nil)
    }

    @objc func toggleMediaPlaybackAction(_ sender: Any?) {
        guard let tab = mediaTab(sender) else { return }
        setMediaPaused(tab.webView?.askaraIsPlayingAudio == true, tab: tab)
    }

    @objc func toggleMediaMuteAction(_ sender: Any?) {
        guard let tab = mediaTab(sender) else { return }
        tab.owner?.setMuted(!tab.isMuted, tab: tab)
        services.mediaStateChanged()
    }

    @objc func toggleMediaPictureInPictureAction(_ sender: Any?) {
        guard let tab = mediaTab(sender) else { return }
        tab.owner?.togglePictureInPicture(of: tab)
    }

    /// Tab › Pause All Media and the media control: pauses every tab in every window.
    @objc func pauseAllMediaAction(_ sender: Any?) {
        let playing = services.mediaTabs.filter { $0.webView?.askaraIsPlayingAudio == true }
        guard !playing.isEmpty else { return NSSound.beep() }
        playing.forEach { setMediaPaused(true, tab: $0) }
    }

    /// Pauses with a real pause (the page's own controls update), so the user can also resume from
    /// the page. The script marks what it paused so Play resumes the same media; frames with a known
    /// video are included. The native fallback is only used for explicit media controls because it
    /// cannot distinguish a video currently owned by the system PiP window.
    private func setMediaPaused(_ paused: Bool, tab: Tab, pauseAllMediaPlayback: Bool = true) {
        guard let web = tab.webView else { return }
        let frames: [WKFrameInfo?] = [nil] + tab.pictureInPictureFrames.values.map(\.frame).filter { !$0.isMainFrame }
        Task { @MainActor [weak self, weak web, weak tab] in
            guard let web, let tab else { return }
            var handled = false
            for frame in frames {
                let result = try? await web.callAsyncJavaScript(
                    "return window.__askaraMedia ? window.__askaraMedia(action) : false;",
                    arguments: ["action": paused ? "pause" : "play"], in: frame, contentWorld: .page)
                if (result as? Bool) == true { handled = true }
            }
            if paused {
                if pauseAllMediaPlayback { await web.pauseAllMediaPlayback() }
                tab.mediaPausedByAskara = true
            } else {
                tab.mediaPausedByAskara = false
                if !handled { self?.showToast(String(localized: "This page's media can only be resumed from the page"), duration: 3) }
            }
            self?.services.mediaStateChanged()
        }
    }

    /// Host of the active page, for per-site settings. nil on non-web pages.
    var activeSiteHost: String? {
        guard let url = activeTab?.webView?.url ?? activeTab?.url, ["http", "https"].contains(url.scheme ?? ""),
              let host = url.host, !host.isEmpty else { return nil }
        return host
    }

    /// Blocks or allows JavaScript on the current site (and its subdomains). Saved, like Chrome's site settings.
    @objc func toggleSiteJavaScriptAction(_ sender: Any?) {
        guard let host = activeSiteHost else { return }
        let block = !services.siteSettings.isJavaScriptBlocked(host: host)
        services.setJavaScriptBlocked(block, host: host)
        let site = SiteSettings.key(for: host)
        showToast(block ? String(localized: "JavaScript blocked on \(site)") : String(localized: "JavaScript allowed on \(site)"),
                  duration: 3)
        // The setting applies on the next navigation: reload every open tab of this site.
        services.windows.forEach { $0.reloadTabs(relatedTo: host) }
    }

    func reloadTabs(relatedTo host: String) {
        for tab in tabs {
            guard let webView = tab.webView, let tabHost = webView.url?.host,
                  SiteSettings.isRelated(tabHost, host) else { continue }
            webView.reload()
        }
    }

    // MARK: - Actions: custom site code

    @objc func editSiteCodeAction(_ sender: Any?) {
        guard let host = activeSiteHost else { return }
        SiteCodeWindowController.show(host: host, relativeTo: window) { host, code, reload in
            let services = BrowserServices.shared
            services.setCustomization(code, host: host)
            services.windows.forEach { $0.siteCodeChanged(host: host, reload: reload) }
            services.keyBrowserWindow?.showToast(code.isEmpty ? String(localized: "Custom code removed for \(host)")
                                                              : String(localized: "Custom code saved for \(host)"),
                                                 duration: 2)
        }
    }

    /// CSS updates live; JavaScript only runs again on reload (re-running it could double its effects).
    func siteCodeChanged(host: String, reload: Bool) {
        for tab in tabs {
            guard let webView = tab.webView, let tabHost = webView.url?.host,
                  SiteSettings.isRelated(tabHost, host) else { continue }
            if reload { webView.reload() } else { applySiteCSS(to: webView, url: webView.url) }
        }
    }

    private func siteCustomizations(for url: URL?) -> [SiteCustomization]? {
        guard let url, ["http", "https"].contains(url.scheme ?? ""), let host = url.host else { return nil }
        return services.siteSettings.customizations(matching: host)
    }

    private func applySiteCSS(to webView: WKWebView, url: URL?) {
        guard let list = siteCustomizations(for: url) else { return }
        let css = list.map(\.css).joined(separator: "\n")
        // Removing also covers CSS deleted in the editor while the page is open.
        webView.evaluateJavaScript(SiteCodeScript.css(css) ?? SiteCodeScript.removeCSS)
    }

    private func applySiteJavaScript(to webView: WKWebView, url: URL?) {
        guard let list = siteCustomizations(for: url) else { return }
        for code in list.map(\.javaScript) where !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            webView.evaluateJavaScript(SiteCodeScript.javaScript(code)) { [weak self, weak webView] _, error in
                // Syntax errors land here; runtime errors are logged to the page console.
                guard let self, let error, let webView, webView === self.activeTab?.webView else { return }
                let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                    ?? error.localizedDescription
                self.showToast(String(localized: "Custom JavaScript error: \(message)"), duration: 5)
            }
        }
    }

    // MARK: - Actions: device mode & appearance

    /// Menu item tag: 0 = off, n = DevicePreset.all[n - 1].
    @objc func deviceModeAction(_ sender: NSMenuItem) {
        guard let tab = activeTab else { return }
        let presets = DevicePreset.all
        let device = presets.indices.contains(sender.tag - 1) ? presets[sender.tag - 1] : nil
        setDevice(device, for: tab)
    }

    private func setDevice(_ device: DevicePreset?, for tab: Tab) {
        guard device != tab.device else { return }
        let before = tab.effectiveUserAgent
        tab.device = device
        layoutWebView(of: tab)
        applyUserAgent(of: tab, previous: before)
        showToast(device.map { String(localized: "Device Mode: \($0.name)") } ?? String(localized: "Device Mode off"),
                  duration: 2)
    }

    /// Servers pick mobile/desktop pages from the user agent, so a changed agent fetches the page again.
    private func applyUserAgent(of tab: Tab, previous: String?) {
        let agent = tab.effectiveUserAgent
        tab.webView?.customUserAgent = agent
        if agent != previous { tab.webView?.reload() }
    }

    /// Develop > Device Mode > Custom Size…: any viewport, keeping the current user agent.
    @objc func customDeviceSizeAction(_ sender: Any?) {
        guard let window, let tab = activeTab else { return }
        let current: (width: Int, height: Int) = tab.device.map { $0.size(landscape: false) }
            ?? (width: Int(contentView.bounds.width), height: Int(contentView.bounds.height))
        let width = NSTextField(string: String(current.width))
        let height = NSTextField(string: String(current.height))
        for (field, label) in [(width, String(localized: "Width")), (height, String(localized: "Height"))] {
            field.placeholderString = label
            field.setAccessibilityLabel(label)
            field.alignment = .right
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 80).isActive = true
        }
        let times = NSTextField(labelWithString: "×")
        let unit = NSTextField(labelWithString: String(localized: "CSS pixels"))
        unit.textColor = .secondaryLabelColor
        let row = NSStackView(views: [width, times, height, unit])
        row.spacing = 6
        row.frame = NSRect(x: 0, y: 0, width: 280, height: 24)

        let alert = NSAlert()
        alert.messageText = String(localized: "Custom Viewport Size")
        alert.informativeText = String(localized: "Each side must be between \(DevicePreset.customRange.lowerBound) and \(DevicePreset.customRange.upperBound) pixels. The user agent doesn't change.")
        alert.accessoryView = row
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = width
        alert.beginSheetModal(for: window) { [weak self, weak tab] response in
            guard let self, let tab, response == .alertFirstButtonReturn else { return }
            guard let device = DevicePreset.custom(width: width.integerValue, height: height.integerValue) else {
                return self.showToast(String(localized: "Viewport size must be between \(DevicePreset.customRange.lowerBound) and \(DevicePreset.customRange.upperBound) pixels."),
                                      duration: 4)
            }
            tab.deviceLandscape = false
            self.setDevice(device, for: tab)
        }
    }

    // MARK: - Actions: user agent & caches

    /// Menu item tag: 0 = default, n = UserAgentPreset.all[n - 1].
    @objc func userAgentAction(_ sender: NSMenuItem) {
        let presets = UserAgentPreset.all
        setUserAgentOverride(presets.indices.contains(sender.tag - 1) ? presets[sender.tag - 1].userAgent : nil)
    }

    @objc func customUserAgentAction(_ sender: Any?) {
        guard let window, let tab = activeTab else { return }
        let field = NSTextField(string: tab.userAgentOverride ?? "")
        field.placeholderString = "Mozilla/5.0 …"
        field.setAccessibilityLabel(String(localized: "User agent"))
        field.frame = NSRect(x: 0, y: 0, width: 420, height: 24)
        field.lineBreakMode = .byTruncatingTail
        let alert = NSAlert()
        alert.messageText = String(localized: "Custom User Agent")
        alert.informativeText = String(localized: "Used by this tab until you change it. Leave empty to use the default.")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.setUserAgentOverride(UserAgentPreset.sanitized(field.stringValue))
        }
    }

    private func setUserAgentOverride(_ agent: String?) {
        guard let tab = activeTab, agent != tab.userAgentOverride else { return }
        let before = tab.effectiveUserAgent
        tab.userAgentOverride = agent
        applyUserAgent(of: tab, previous: before)
        if tab.device.map({ !$0.userAgent.isEmpty }) == true {
            showToast(String(localized: "User agent saved. Device Mode's user agent is used until you turn it off."), duration: 4)
        } else {
            let name = agent.flatMap { a in UserAgentPreset.all.first { $0.userAgent == a }?.name }
            showToast(agent == nil ? String(localized: "User agent: default")
                                   : String(localized: "User agent: \(name ?? String(localized: "custom"))"), duration: 2)
        }
    }

    /// Like Safari's Develop > Disable Caches, for this tab: HTTP caches are emptied before every
    /// page load, so pages and their resources always come from the server.
    @objc func toggleDisableCachesAction(_ sender: Any?) {
        guard let tab = activeTab else { return }
        tab.disablesCaches.toggle()
        showToast(tab.disablesCaches ? String(localized: "Caches disabled for this tab")
                                     : String(localized: "Caches enabled"), duration: 2)
        if tab.disablesCaches, let web = tab.webView {
            DeveloperCache.empty(web.configuration.websiteDataStore) { [weak web] in web?.reloadFromOrigin() }
        }
    }

    @objc func rotateDeviceAction(_ sender: Any?) {
        guard let tab = activeTab, tab.device != nil else { return }
        tab.deviceLandscape.toggle()
        layoutWebView(of: tab)
    }

    /// Menu item tag: 0 = system, 1 = light, 2 = dark. Changes `prefers-color-scheme` live, no reload needed.
    @objc func colorSchemeAction(_ sender: NSMenuItem) {
        guard let tab = activeTab else { return }
        let schemes: [NSAppearance.Name?] = [nil, .aqua, .darkAqua]
        tab.colorScheme = schemes.indices.contains(sender.tag) ? schemes[sender.tag] : nil
        tab.webView?.appearance = tab.colorScheme.flatMap(NSAppearance.init(named:))
    }

    /// Full size normally. In Device Mode: the device's size, centered, scaled down to fit the window.
    /// `pageZoom` is scaled by the same factor, so the page still lays out at the device's CSS width.
    /// In Split View, each page fills its own side instead of the whole content area.
    private func layoutWebView(of tab: Tab) {
        guard let web = tab.webView, web.superview === contentView else { return }
        let pane = paneRect(for: tab)
        guard let device = tab.device else {
            // Split View panes are laid out on every resize instead (contentViewResized).
            web.autoresizingMask = shownSplit == nil ? [.width, .height] : []
            web.frame = pane
            web.pageZoom = tab.zoom
            contentView.layer?.backgroundColor = nil
            return
        }
        let size = device.size(landscape: tab.deviceLandscape)
        let width = CGFloat(size.width), height = CGFloat(size.height)
        let available = pane.insetBy(dx: 16, dy: 16)
        let scale = max(0.25, min(1, available.width / width, available.height / height))
        let frameSize = NSSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        web.autoresizingMask = []
        web.frame = NSRect(x: (pane.minX + (pane.width - frameSize.width) / 2).rounded(),
                           y: (pane.minY + (pane.height - frameSize.height) / 2).rounded(),
                           width: frameSize.width, height: frameSize.height)
        web.pageZoom = scale * tab.zoom
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
    }

    @objc private func contentViewResized(_ note: Notification) {
        if shownSplit != nil { return layoutVisibleTabs() }
        guard let tab = activeTab, tab.device != nil else { return }
        layoutWebView(of: tab)
    }

    // MARK: - Split View

    /// Two tabs side by side. The pair stays together while you visit other tabs, and comes back
    /// when you select either of them. The side you click becomes the active tab (address bar,
    /// shortcuts, find).
    private var splitPair: (left: Tab, right: Tab)?
    /// Share of the width for the left page.
    private var splitRatio: CGFloat = 0.5
    private lazy var splitDivider: SplitDividerView = {
        let divider = SplitDividerView()
        divider.onDrag = { [weak self] x in
            guard let self else { return }
            let width = max(1, self.contentView.bounds.width - 1)
            self.splitRatio = min(0.8, max(0.2, x / width))
            self.layoutVisibleTabs()
        }
        divider.onDoubleClick = { [weak self] in
            self?.splitRatio = 0.5
            self?.layoutVisibleTabs()
        }
        return divider
    }()
    /// Accent line over the page that the toolbar currently controls.
    private let splitFocusBar: NSView = {
        let bar = NSView()
        bar.wantsLayer = true
        return bar
    }()

    /// The pair, while one of its tabs is the active tab (otherwise only the active tab is shown).
    private var shownSplit: (left: Tab, right: Tab)? {
        guard let pair = splitPair, let active = activeTab, pair.left === active || pair.right === active else { return nil }
        return pair
    }

    private func visibleTabs() -> [Tab] {
        if let pair = shownSplit { return [pair.left, pair.right] }
        return activeTab.map { [$0] } ?? []
    }

    /// Shown on screen: never dozes or sleeps, and reloads right away if its page process ends.
    private func isVisible(_ tab: Tab) -> Bool { visibleTabs().contains { $0 === tab } }

    private func paneRect(for tab: Tab) -> NSRect {
        let bounds = contentView.bounds
        guard let pair = shownSplit else { return bounds }
        let leftWidth = ((bounds.width - 1) * splitRatio).rounded()
        if tab === pair.left { return NSRect(x: 0, y: 0, width: leftWidth, height: bounds.height) }
        return NSRect(x: leftWidth + 1, y: 0, width: max(0, bounds.width - leftWidth - 1), height: bounds.height)
    }

    /// Puts the visible tabs' pages in the content area (waking a sleeping partner) and removes the rest.
    /// `animated`: the new page fades in over the old one instead of replacing it instantly.
    private func showVisibleTabs(animated: Bool = false) {
        let visible = visibleTabs()
        for tab in visible where tab !== activeTab {
            if tab.webView == nil { wake(tab) }
            rouse(tab)
            tab.wasViewed = true
            tab.lastActive = Date()
        }
        let pages = visible.compactMap(\.webView)
        // A docked inspector is a sibling of its page. Pages leaving the screen take their inspector
        // with them (closed cleanly), otherwise the loop below would strip only the inspector's view
        // and leave the page short with an empty gap when the tab returns.
        for tab in tabs where !isVisible(tab) && !tab.isPictureInPicture {
            if let web = tab.webView, web.superview === contentView { DevTools.close(for: web) }
        }
        let keptPanels = pages.compactMap { DevTools.panel(for: $0) }
        var leaving: [WKWebView] = []
        for case let web as WKWebView in contentView.subviews {
            if keptPanels.contains(where: { $0 === web }) {
                continue
            } else if pages.contains(where: { $0 === web }) {
                web.isHidden = false
                web.alphaValue = 1
            } else if tabs.first(where: { $0.webView === web })?.isPictureInPicture == true {
                // Detaching a web view from its window turns the system PiP video black. Keep it
                // in the hierarchy, hidden, until PiP ends.
                web.isHidden = true
            } else if animated, !web.isHidden {
                leaving.append(web)
            } else {
                web.removeFromSuperview()
            }
        }
        tabTransitionID &+= 1
        if let top = leaving.last {
            // New page above the old one, so the fade-in reveals it gradually.
            for web in pages { contentView.addSubview(web, positioned: .above, relativeTo: top) }
        } else {
            for web in pages where web.superview !== contentView {
                contentView.addSubview(web, positioned: .below, relativeTo: nil)
            }
        }
        // A page hidden for PiP in another window arrives still hidden when its tab moves here.
        pages.forEach { $0.isHidden = false }
        layoutVisibleTabs()
        guard !leaving.isEmpty else { return }
        for web in pages { web.alphaValue = 0 }
        let transition = tabTransitionID
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            for web in pages { web.animator().alphaValue = 1 }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // A newer switch took over and removes these itself.
                guard let self, self.tabTransitionID == transition else { return }
                for web in leaving where !pages.contains(where: { $0 === web }) {
                    if self.tabs.first(where: { $0.webView === web })?.isPictureInPicture == true {
                        web.isHidden = true
                    } else {
                        web.removeFromSuperview()
                    }
                }
            }
        })
    }

    /// Bumped on every page swap, so a finished fade knows whether it is still the latest one.
    private var tabTransitionID = 0

    /// Asks every known frame of the tab to report its PiP state again. Pages in the background can
    /// miss events (animation frames are suspended), so the toolbar is refreshed from the page itself.
    private func resyncPictureInPicture(of tab: Tab) {
        guard let web = tab.webView else { return }
        let frames: [WKFrameInfo?] = [nil] + tab.pictureInPictureFrames.values.map(\.frame).filter { !$0.isMainFrame }
        Task { @MainActor [weak web] in
            for frame in frames {
                _ = try? await web?.callAsyncJavaScript("window.__askaraReportPiP?.(); return null;", arguments: [:],
                                                        in: frame, contentWorld: .page)
            }
        }
    }

    private func layoutVisibleTabs() {
        visibleTabs().forEach(layoutWebView(of:))
        guard let pair = shownSplit, let active = activeTab else {
            splitDivider.removeFromSuperview()
            splitFocusBar.removeFromSuperview()
            return
        }
        let left = paneRect(for: pair.left)
        splitDivider.frame = NSRect(x: (left.maxX + 0.5 - SplitDividerView.hitWidth / 2).rounded(.down), y: 0,
                                    width: SplitDividerView.hitWidth, height: contentView.bounds.height)
        let pane = paneRect(for: active)
        // contentView is flipped = false: the top edge is maxY.
        splitFocusBar.frame = NSRect(x: pane.minX, y: pane.maxY - 2, width: pane.width, height: 2)
        splitFocusBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        for view in [splitDivider, splitFocusBar] where view.superview !== contentView {
            contentView.addSubview(view, positioned: .above, relativeTo: nil)
        }
        splitDivider.needsDisplay = true
        window?.invalidateCursorRects(for: splitDivider)
    }

    /// WebKit may route clicks to internal subviews, so `AskaraWebView.mouseDown` alone isn't
    /// guaranteed to see them. This watches clicks in this window and finds the page under them.
    private var splitClickMonitor: Any?

    private func watchSplitClicks() {
        guard splitClickMonitor == nil else { return }
        splitClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.shownSplit != nil,
                      let hit = self.window?.contentView?.hitTest(event.locationInWindow) else { return }
                var view: NSView? = hit
                while let current = view, !(current is WKWebView) { view = current.superview }
                if let web = view as? WKWebView { self.webViewWasClicked(web) }
            }
            return event
        }
    }

    private func stopWatchingSplitClicks() {
        if let monitor = splitClickMonitor { NSEvent.removeMonitor(monitor) }
        splitClickMonitor = nil
    }

    /// Clicking the other page of Split View makes it the active tab.
    func webViewWasClicked(_ webView: WKWebView) {
        guard shownSplit != nil, webView !== activeTab?.webView,
              let tab = tabs.first(where: { $0.webView === webView }) else { return }
        activate(tab: tab)
    }

    /// The tab is closing or moving to another window: the other page goes back to full width.
    /// Returns true when a split was ended, so the caller can redo the layout once tabs are settled.
    @discardableResult
    private func endSplit(containing tab: Tab) -> Bool {
        guard let pair = splitPair, pair.left === tab || pair.right === tab else { return false }
        splitPair = nil
        stopWatchingSplitClicks()
        return true
    }

    private func openSplit(with partner: Tab) {
        guard let active = activeTab, partner !== active, tabs.contains(where: { $0 === partner }) else { return }
        splitPair = (active, partner)
        watchSplitClicks()
        showVisibleTabs()
        updateToolbar()
        showToast(String(localized: "Split View: click a page to control it from the toolbar"), duration: 3)
    }

    /// View › Split View: pairs the active tab with the most recently used other tab (or a new tab).
    /// Again: back to a single page.
    @objc func toggleSplitViewAction(_ sender: Any?) {
        if shownSplit != nil { return closeSplitViewAction(sender) }
        guard let active = activeTab else { return }
        let partner = tabs.filter { $0 !== active }.max { $0.lastActive < $1.lastActive }
            ?? insertTab(url: services.homeURL, at: activeIndex + 1, activate: false)
        openSplit(with: partner)
    }

    /// Tab menu › Open in Split View: this tab next to the active one.
    @objc func openInSplitViewAction(_ sender: Any?) {
        guard let tab = targetTab(sender), tab !== activeTab else { return NSSound.beep() }
        openSplit(with: tab)
    }

    @objc func closeSplitViewAction(_ sender: Any?) {
        guard splitPair != nil else { return }
        splitPair = nil
        stopWatchingSplitClicks()
        showVisibleTabs()
        if let web = activeTab?.webView { window?.makeFirstResponder(web) }
    }

    @objc func swapSplitSidesAction(_ sender: Any?) {
        guard let pair = shownSplit else { return }
        splitPair = (pair.right, pair.left)
        layoutVisibleTabs()
    }

    // MARK: - Actions: zoom & print

    @objc func zoomInAction(_ sender: Any?) { setZoom(ZoomLevels.zoomIn(from: activeTab?.zoom ?? 1)) }
    @objc func zoomOutAction(_ sender: Any?) { setZoom(ZoomLevels.zoomOut(from: activeTab?.zoom ?? 1)) }
    @objc func zoomResetAction(_ sender: Any?) { setZoom(1) }

    private func setZoom(_ zoom: Double) {
        guard let tab = activeTab else { return }
        apply(zoom: zoom, to: tab)
        // Remembered for the site and applied to its other open tabs, like Chrome. Private windows
        // don't save it, so they leave no trace of visited sites.
        if let host = activeSiteHost {
            if isPrivate {
                applySiteZoom(zoom, host: host, privateOnly: true)
            } else {
                services.setZoom(zoom, host: host)
            }
        }
        showToast(String(localized: "Zoom \(ZoomLevels.label(zoom))"), duration: 1.5)
    }

    /// Address-bar zoom indicator: visible only while the active page isn't at 100%.
    private func updateZoomIndicator() {
        let zoom = activeTab?.zoom ?? 1
        zoomButton.isHidden = abs(zoom - 1) < 0.001
        let label = ZoomLevels.label(zoom)
        zoomButton.title = label
        zoomButton.toolTip = String(localized: "Zoom \(label). Click to change.")
        zoomButton.setAccessibilityLabel(String(localized: "Zoom \(label)"))
    }

    @objc private func showZoomMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.minimumWidth = 200
        for (title, symbol, action, key) in [
            (String(localized: "Zoom In"), "plus.magnifyingglass", #selector(zoomInAction(_:)), "+"),
            (String(localized: "Zoom Out"), "minus.magnifyingglass", #selector(zoomOutAction(_:)), "-"),
            (String(localized: "Actual Size"), "1.magnifyingglass", #selector(zoomResetAction(_:)), "0"),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.image = menuIcon(symbol)
            menu.addItem(item)
        }
        showToolbarMenu(menu, below: sender)
    }

    private func apply(zoom: Double, to tab: Tab) {
        guard abs(tab.zoom - zoom) > 0.0001 else { return }
        defer { if tab === activeTab { updateZoomIndicator() } }
        tab.zoom = zoom
        // Device Mode combines zoom with its fit-to-window scale.
        if tab.device != nil, tab === activeTab { layoutWebView(of: tab) } else { tab.webView?.pageZoom = zoom }
    }

    /// Zoom changed for a site: tabs in this window showing that exact site follow.
    func applySiteZoom(_ zoom: Double, host: String, privateOnly: Bool = false) {
        guard !privateOnly || isPrivate else { return }
        let key = SiteSettings.key(for: host)
        for tab in tabs {
            guard let tabHost = (tab.webView?.url ?? tab.url)?.host, SiteSettings.key(for: tabHost) == key else { continue }
            apply(zoom: zoom, to: tab)
        }
    }

    /// Zoom for a page that just committed: the site's saved zoom, or 100%. Private windows keep
    /// each tab's own zoom within the same site.
    private func siteZoom(for url: URL, tab: Tab) -> Double? {
        guard ["http", "https"].contains(url.scheme ?? ""), let host = url.host else { return nil }
        if isPrivate {
            let previousHost = tab.zoomHost
            return previousHost.map { SiteSettings.key(for: $0) == SiteSettings.key(for: host) } == true ? nil : 1
        }
        return services.siteSettings.zoom(host: host) ?? 1
    }

    @objc func printPageAction(_ sender: Any?) {
        guard let web = activeTab?.webView, let window else { return }
        let operation = web.printOperation(with: NSPrintInfo.shared)
        operation.view?.frame = web.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // MARK: - Find in page

    @objc func showFindBar(_ sender: Any?) {
        findBar.isHidden = false
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    @objc func hideFindBar(_ sender: Any?) {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        findStatus.stringValue = ""
        if let web = activeTab?.webView {
            web.evaluateJavaScript("window.getSelection().removeAllRanges()")
            window?.makeFirstResponder(web)
        }
    }

    @objc func findNextAction(_ sender: Any?) { find(backwards: false) }
    @objc func findPreviousAction(_ sender: Any?) { find(backwards: true) }
    @objc private func findFieldChanged(_ sender: Any?) { find(backwards: false) }

    private func find(backwards: Bool) {
        let query = findField.stringValue
        guard let web = activeTab?.webView, !query.isEmpty else {
            findStatus.stringValue = ""
            return
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.caseSensitive = false
        config.wraps = true
        web.find(query, configuration: config) { [weak self] result in
            self?.findStatus.stringValue = result.matchFound ? "" : String(localized: "Not found")
        }
    }

    /// Enter/Shift+Enter and Esc in the find bar; Esc in the address bar restores the URL.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === findField {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                hideFindBar(nil)
                return true
            default:
                return false
            }
        }
        if control === addressField, suggestions.isVisible {
            let delta: Int? = switch selector {
            case #selector(NSResponder.moveDown(_:)): 1
            case #selector(NSResponder.moveUp(_:)): -1
            default: nil
            }
            if let delta {
                let chosen = suggestions.moveSelection(by: delta)
                addressField.stringValue = chosen.map { $0.kind == .search ? $0.title : $0.url.absoluteString }
                    ?? typedAddress
                textView.moveToEndOfDocument(nil)
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                // First Esc closes the list and restores what was typed; the second restores the URL.
                suggestions.hide()
                addressField.stringValue = typedAddress
                return true
            }
        }
        if control === addressField, selector == #selector(NSResponder.cancelOperation(_:)) {
            addressField.stringValue = addressText(for: activeTab)
            if let web = activeTab?.webView { window?.makeFirstResponder(web) }
            return true
        }
        return false
    }

    // MARK: - Form input

    func formStateChanged(in webView: WKWebView?, frame: String, dirty: Bool) {
        guard let webView, let tab = tabs.first(where: { $0.webView === webView }) else { return }
        if dirty { tab.dirtyFrames.insert(frame) } else { tab.dirtyFrames.remove(frame) }
    }

    // MARK: - Passkey

    /// Called from the detection script when a page fails to use a passkey (NotAllowedError).
    func passkeyFailed(in webView: WKWebView?, reason: Passkey.Failure) {
        Log.notice("passkey: failure reported, reason=\(reason.rawValue)")
        guard let webView, let window else { return Log.notice("passkey: dropped, no web view or window") }
        guard webView === activeTab?.webView else { return Log.notice("passkey: dropped, not the active tab") }
        guard window.attachedSheet == nil else { return Log.notice("passkey: dropped, another sheet is open") }
        let host = webView.url?.host ?? ""
        // Once per site and reason per window, to avoid nagging.
        guard passkeyWarnedHosts.insert("\(host)|\(reason.rawValue)").inserted else {
            return Log.notice("passkey: dropped, already warned for this site")
        }

        let site = host.isEmpty ? String(localized: "this site") : host
        var hasExtension = false
        if #available(macOS 15.4, *) { hasExtension = !isPrivate && !profile.extensions.loaded.isEmpty }
        let alert = NSAlert()
        switch reason {
        case .securityKey:
            alert.messageText = String(localized: "Security keys can't be used in Askara")
            alert.informativeText = String(localized: "\(site) asked for a physical security key (USB or NFC). Only macOS can talk to those, and it only allows that for browsers with a special entitlement from Apple (requires a paid Apple Developer account). Password manager extensions like Bitwarden can't replace a physical key.\n\nOpen \(site) in Safari to register or use the key. Keep another sign-in method (such as an authenticator app or backup codes) for Askara.")
        case .frame where hasExtension:
            alert.messageText = String(localized: "Bitwarden rejected this passkey request")
            alert.informativeText = String(localized: "The request came from a frame embedded in the page (for example a pop-up dialog) instead of the page itself. Bitwarden refuses passkey requests from embedded frames for security reasons, so this isn't an Askara setting.\n\nTry the same action from the site's main page, or open \(site) in Safari.")
        case .frame, .other:
            if hasExtension {
                // The extension is active, so we only get here when the request fell back to macOS.
                alert.messageText = String(localized: "Passkey wasn't handled by your extension")
                alert.informativeText = String(localized: "Askara uses your password manager extension (e.g. Bitwarden) for passkeys, because macOS blocks them for this app. This request reached macOS instead, which always rejects it.\n\nUnlock Bitwarden, turn on \"Ask to save and use passkeys\" in its settings, then reload the page and try again. You can also sign in to \(site) through Safari.")
            } else {
                alert.messageText = String(localized: "Passkeys can't be used in Askara yet")
                alert.informativeText = String(localized: "macOS only lets third-party browsers use passkeys and security keys if the app is signed with a special entitlement from Apple (requires a paid Apple Developer account). Askara can use passkeys through a password manager extension instead: enable Bitwarden in the Extensions menu (not available in private windows), then reload the page.\n\nOtherwise, sign in to \(site) through Safari, or use a password.")
            }
        }
        alert.addButton(withTitle: String(localized: "Open in Safari"))
        alert.addButton(withTitle: String(localized: "Close"))
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.openInSafariAction(nil) }
        }
    }

    // MARK: - Menu validation

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // Some actions need the WKWebView API; basic navigation uses the tab wrapper.
        let web = activeTab?.webView
        let content = activeTab?.webView
        switch item.action {
        case #selector(backAction(_:)): return content?.canGoBack ?? false
        case #selector(forwardAction(_:)): return content?.canGoForward ?? false
        case #selector(reloadAction(_:)): return content != nil
        case #selector(toggleBookmarksBarAction(_:)):
            item.title = services.preferences.showsBookmarksBar ? String(localized: "Hide Bookmarks Bar")
                                                                : String(localized: "Show Bookmarks Bar")
            return !isPrivate
        case #selector(fullPageScreenshotAction(_:)), #selector(visibleScreenshotAction(_:)):
            return activeTab?.webView?.url != nil
        case #selector(toggleReaderAction(_:)):
            let inReader = activeTab?.readerOriginalURL != nil
            item.title = inReader ? String(localized: "Hide Reader") : String(localized: "Show Reader")
            return inReader || ["http", "https"].contains(content?.url?.scheme ?? "")
        case #selector(sharePageAction(_:)):
            return ["http", "https"].contains(shareablePageURL?.scheme?.lowercased() ?? "")
        case #selector(savePageAsPDFAction(_:)):
            return activeTab?.isPDFDocument == true || ["http", "https"].contains(content?.url?.scheme ?? "")
        case #selector(toggleBookmarkAction(_:)):
            guard let url = activeTab?.url else { return false }
            item.title = profile.bookmarks.contains(url) ? String(localized: "Remove Bookmark") : String(localized: "Add Bookmark")
            return true
        case #selector(printPageAction(_:)), #selector(showFindBar(_:)), #selector(hideFindBar(_:)):
            return content != nil
        case #selector(findNextAction(_:)), #selector(findPreviousAction(_:)):
            return content != nil && !findField.stringValue.isEmpty
        case #selector(viewSourceAction(_:)):
            return ["http", "https"].contains(content?.url?.scheme ?? "")
        case
             #selector(showWebInspectorAction(_:)), #selector(showConsoleAction(_:)),
             #selector(showResourcesAction(_:)), #selector(selectElementAction(_:)),
             #selector(reloadIgnoringCacheAction(_:)):
            if item.action == #selector(reloadIgnoringCacheAction(_:)) { return web != nil }
            return content != nil
        case #selector(togglePictureInPicture(_:)):
            return activeTab?.pictureInPictureEligible == true
        case #selector(toggleSiteJavaScriptAction(_:)):
            guard let host = activeSiteHost else {
                item.title = String(localized: "Block JavaScript on This Site")
                return false
            }
            let site = SiteSettings.key(for: host)
            item.title = services.siteSettings.isJavaScriptBlocked(host: host)
                ? String(localized: "Allow JavaScript on \(site)") : String(localized: "Block JavaScript on \(site)")
            return true
        case #selector(editSiteCodeAction(_:)):
            return activeSiteHost != nil
        case #selector(deviceModeAction(_:)):
            let presets = DevicePreset.all
            // A custom size isn't a preset: neither "Off" nor any preset is checked.
            let current = activeTab?.device.map { d in presets.firstIndex(of: d).map { $0 + 1 } ?? -1 } ?? 0
            item.state = item.tag == current ? .on : .off
            return web != nil
        case #selector(customDeviceSizeAction(_:)):
            item.state = activeTab?.device?.isCustom == true ? .on : .off
            return web != nil
        case #selector(userAgentAction(_:)):
            let presets = UserAgentPreset.all
            let override = activeTab?.userAgentOverride
            let current = override.map { a in presets.firstIndex { $0.userAgent == a }.map { $0 + 1 } ?? -1 } ?? 0
            item.state = item.tag == current ? .on : .off
            return web != nil
        case #selector(customUserAgentAction(_:)):
            let override = activeTab?.userAgentOverride
            item.state = override != nil && !UserAgentPreset.all.contains { $0.userAgent == override } ? .on : .off
            return web != nil
        case #selector(toggleDisableCachesAction(_:)):
            item.state = activeTab?.disablesCaches == true ? .on : .off
            return web != nil
        case #selector(copyAsCurlAction(_:)), #selector(showPageQRCodeAction(_:)):
            return DeveloperPage.isWeb(web?.url)
        case #selector(clearSiteDataAction(_:)):
            return web != nil && activeSiteHost != nil
        case #selector(openPageWithAction(_:)):
            return activeTab?.url != nil
        case #selector(rotateDeviceAction(_:)):
            item.state = activeTab?.deviceLandscape == true ? .on : .off
            return activeTab?.device != nil
        case #selector(colorSchemeAction(_:)):
            let schemes: [NSAppearance.Name?] = [nil, .aqua, .darkAqua]
            item.state = schemes.indices.contains(item.tag) && schemes[item.tag] == activeTab?.colorScheme ? .on : .off
            return web != nil
        case #selector(copyPageAddress(_:)), #selector(copyMarkdownLinkAction(_:)):
            return activeTab?.url != nil
        case #selector(pasteAndGoAction(_:)):
            // Only from the address bar: in a page, ⇧⌘V must never navigate away from a form.
            guard let title = pasteAndGoTitle() else { return false }
            item.title = title
            return true
        case #selector(closeTabsToRightAction(_:)):
            return hasTabsToRight(of: targetTab(item))
        case #selector(closeDuplicateTabsAction(_:)):
            return !duplicateTabs.isEmpty
        case #selector(copyContextValue(_:)):
            return item.representedObject is String
        case #selector(openInSafariAction(_:)):
            return activeTab?.url != nil
        case #selector(selectTabNumberAction(_:)):
            // ⌘n does nothing if the nth tab doesn't exist (⌘9 = last tab).
            return item.tag == 9 ? !tabs.isEmpty : item.tag <= tabs.count
        case #selector(zoomInAction(_:)), #selector(zoomOutAction(_:)):
            return content != nil
        case #selector(zoomResetAction(_:)):
            return abs((activeTab?.zoom ?? 1) - 1) > 0.001
        case #selector(togglePinTabAction(_:)):
            let tab = targetTab(item)
            item.title = tab?.isPinned == true ? String(localized: "Unpin Tab") : String(localized: "Pin Tab")
            return tab != nil
        case #selector(toggleKeepTabAwakeAction(_:)):
            let tab = targetTab(item)
            item.state = tab?.keepsAwake == true || tab?.isPinned == true ? .on : .off
            return tab != nil && tab?.isPinned != true
        case #selector(toggleMuteTabAction(_:)):
            let tab = targetTab(item)
            item.title = tab?.isMuted == true ? String(localized: "Unmute Tab") : String(localized: "Mute Tab")
            return tab != nil
        case #selector(toggleKeepAwakeAction(_:)):
            guard let host = activeSiteHost else { return false }
            item.state = services.preferences.keepsAwake(host: host) ? .on : .off
            return true
        case #selector(toggleSplitViewAction(_:)):
            item.state = shownSplit != nil ? .on : .off
            return activeTab != nil
        case #selector(swapSplitSidesAction(_:)):
            return shownSplit != nil
        case #selector(pauseAllMediaAction(_:)):
            return services.mediaTabs.contains { $0.webView?.askaraIsPlayingAudio == true }
        case #selector(moveTabToNewWindowAction(_:)):
            return !isPrivate && tabs.count > 1
        case #selector(recentTabAction(_:)):
            return tabs.count > 1
        case #selector(siteSleepAction(_:)):
            guard let host = activeSiteHost else { return false }
            let minutes = services.preferences.sleepTimeout(host: host).map { Int($0 / 60) } ?? 0
            item.state = item.tag == minutes ? .on : .off
            // A keep-awake exception wins, so a timeout would have no effect.
            return !services.preferences.keepsAwake(host: host)
        default:
            return true
        }
    }

    // MARK: - WKNavigationDelegate

    /// The `preferences` variant lets JavaScript be switched per navigation, for per-site blocking.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        // Disable Caches: empty HTTP caches before each page load, so its resources are refetched too.
        if action.targetFrame?.isMainFrame ?? true, tabs.first(where: { $0.webView === webView })?.disablesCaches == true {
            DeveloperCache.empty(webView.configuration.websiteDataStore) { [weak self, weak webView] in
                guard let self, let webView else { return decisionHandler(.cancel, preferences) }
                self.decideNavigation(webView, action: action, preferences: preferences, decisionHandler: decisionHandler)
            }
            return
        }
        decideNavigation(webView, action: action, preferences: preferences, decisionHandler: decisionHandler)
    }

    private func decideNavigation(_ webView: WKWebView, action: WKNavigationAction, preferences: WKWebpagePreferences,
                                  decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if action.targetFrame?.isMainFrame ?? true,
           let tab = tabs.first(where: { $0.webView === webView }) {
            let candidate = action.request.httpMethod?.uppercased() == "GET" ? action.request.url : nil
            if candidate != tab.retriableNavigationURL {
                tab.retriableNavigationURL = candidate
                tab.transientRetryCount = 0
            }
        }
        // A script-opened popup often starts at about:blank and navigates to its ad afterwards.
        if action.targetFrame?.isMainFrame ?? true,
           let tab = tabs.first(where: { $0.webView === webView }), let opener = tab.popupOpenerHost,
           let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            tab.popupOpenerHost = nil
            if let host = url.host, isBlockedPopup(host: host, openerHost: opener) {
                decisionHandler(.cancel, preferences)
                showToast(String(localized: "Blocked a popup from \(host)"), duration: 3)
                if let index = tabs.firstIndex(where: { $0 === tab }) {
                    Task { @MainActor in self.closeTab(at: index) }
                }
                return
            }
        }
        // The Reader page is built by Askara from the page it replaces: load it unchanged.
        if action.targetFrame?.isMainFrame ?? true, tabs.first(where: { $0.webView === webView })?.readerPending == true {
            decisionHandler(.allow, preferences)
            return
        }
        // Tracking parameters (utm_*, fbclid, ...) are removed before the page loads. Only plain GET page
        // loads, and never back/forward (that would rewrite history entries).
        if services.preferences.stripsTrackingParameters, action.targetFrame?.isMainFrame ?? true,
           action.navigationType != .backForward, action.request.httpMethod?.uppercased() ?? "GET" == "GET",
           let url = action.request.url, case let cleaned = URLCleaner.clean(url), cleaned != url {
            decisionHandler(.cancel, preferences)
            webView.load(URLRequest(url: cleaned))
            return
        }
        // HTTPS-Only Mode: load the https:// version instead; the http:// URL is kept for the fallback prompt.
        if action.targetFrame?.isMainFrame ?? true, let url = action.request.url, let secure = httpsUpgrade(for: url),
           let tab = tabs.first(where: { $0.webView === webView }) {
            decisionHandler(.cancel, preferences)
            // The https:// page redirected back to http:// on the same site: the site has no working
            // HTTPS. Upgrading again would loop, so ask instead.
            if let pending = tab.httpFallbackURL, pending.host?.lowercased() == url.host?.lowercased() {
                tab.httpFallbackURL = nil
                let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "The site redirected its secure page back to HTTP."),
                ])
                offerInsecureFallback(url, error: error, in: tab)
                return
            }
            tab.httpFallbackURL = url
            webView.load(URLRequest(url: secure))
            return
        }
        let policy = navigationPolicy(for: action, in: webView)
        // Preferences only take effect for main-frame navigations; iframes follow their page.
        if policy == .allow, action.targetFrame?.isMainFrame ?? true,
           let host = action.request.url?.host, !host.isEmpty {
            preferences.allowsContentJavaScript = !services.siteSettings.isJavaScriptBlocked(host: host)
        }
        decisionHandler(policy, preferences)
    }

    private func navigationPolicy(for action: WKNavigationAction, in webView: WKWebView) -> WKNavigationActionPolicy {
        if action.shouldPerformDownload { return .download }

        guard let url = action.request.url else { return .allow }
        let scheme = url.scheme?.lowercased() ?? ""
        let isUserClick = action.navigationType == .linkActivated

        // ⌘+click: open in a background tab that starts loading immediately.
        if isUserClick, action.modifierFlags.contains(.command), ["http", "https"].contains(scheme) {
            newTab(url: url, activate: false, loadInBackground: true)
            return .cancel
        }

        // magnet: links download with the bundled engine, after the user confirms. Links to .torrent
        // files are caught in the response handler instead, where the MIME type is known.
        if services.downloads.supportsTorrents, TorrentLink.isMagnet(url) {
            if action.targetFrame?.isMainFrame ?? true || isUserClick { offerTorrent(url) }
            closeEmptyTab(of: webView)
            return .cancel
        }

        // mailto:, tel:, zoommtg:, etc. go to the matching app, only when clicked by the user.
        let webSchemes: Set<String> = ["http", "https", "about", "file", "blob", "data", "javascript"]
        // Internal extension pages (settings, popups opened in a tab) still load in Askara.
        if !webSchemes.contains(scheme), !isExtensionPage(url) {
            if isUserClick { NSWorkspace.shared.open(url) }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if response.isForMainFrame, services.downloads.supportsTorrents, let url = response.response.url,
           TorrentLink.isTorrentFile(url, mimeType: response.response.mimeType) {
            decisionHandler(.cancel)
            offerTorrent(url)
            closeEmptyTab(of: webView)
            return
        }
        // Attachments count in any frame: sites such as Google Docs export through a hidden iframe or a popup.
        if (response.isForMainFrame && !response.canShowMIMEType) || disposition.hasPrefix("attachment") {
            decisionHandler(.download)
            if response.isForMainFrame { closeEmptyTab(of: webView) }
            return
        }
        if response.isForMainFrame, let tab = tabs.first(where: { $0.webView === webView }) {
            tab.isPDFDocument = response.response.mimeType?.lowercased() == "application/pdf"
        }
        decisionHandler(.allow)
    }

    /// A link that opens in a new tab and turns out to be a torrent leaves that tab empty: close it.
    /// Tabs that already show a page, or are the window's only tab, stay.
    private func closeEmptyTab(of webView: WKWebView) {
        guard tabs.count > 1, let tab = tabs.first(where: { $0.webView === webView }),
              !tab.hasCommittedPage, webView.backForwardList.backList.isEmpty else { return }
        Task { @MainActor [weak self, weak tab] in
            guard let self, let tab, let index = self.tabs.firstIndex(where: { $0 === tab }) else { return }
            self.closeTab(at: index)
        }
    }

    /// Asks before starting a torrent: peers see the user's IP address while it downloads.
    private func offerTorrent(_ url: URL) {
        // One prompt at a time: a page that keeps navigating to magnet: links must not stack dialogs.
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Download this torrent?")
        alert.informativeText = String(localized: "Askara downloads torrents by connecting to other peers, who can see your IP address. Only download files you have the right to share.")
        alert.addButton(withTitle: String(localized: "Download"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.services.downloads.startTorrent(url, usesDHT: self.services.preferences.torrentUsesDHT)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        services.downloads.track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        services.downloads.track(download)
    }

    /// The final page starts showing: all server redirects are done, so this URL is the one
    /// displayed. The address bar always matches the visible content.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let tab = tabs.first(where: { $0.webView === webView }), let url = webView.url else { return }
        tab.url = url
        tab.displayURL = url
        tab.hasCommittedPage = true
        if tab === activeTab { linkStatus.hide() }
        if let zoom = siteZoom(for: url, tab: tab) { apply(zoom: zoom, to: tab) }
        tab.zoomHost = url.host
        if tab.hidesHomeAddress, tab.homeLandingURL == nil { tab.homeLandingURL = url }
        tab.httpFallbackURL = nil
        // The Reader load itself is expected; any other commit means the tab left Reader.
        if tab.readerPending { tab.readerPending = false } else { tab.readerOriginalURL = nil }
        // New page: the old page's form input and frame-level media state are gone.
        tab.dirtyFrames.removeAll()
        tab.pictureInPictureFrames.removeAll()
        tab.pictureInPictureEligible = false
        tab.isPictureInPicture = false
        tab.pictureInPictureFrame = nil
        if tab.mediaPausedByAskara {
            tab.mediaPausedByAskara = false
            services.mediaStateChanged()
        }
        if tab === activeTab { updateToolbar() }
        // As early as possible so the page doesn't flash without the custom CSS.
        applySiteCSS(to: webView, url: webView.url)
        applySiteJavaScript(to: webView, url: webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Again once loaded: at commit time the document can still be too empty to take the CSS.
        applySiteCSS(to: webView, url: webView.url)
        pageSettled(webView)
        if let tab = tabs.first(where: { $0.webView === webView }), tab.refocusAddressAfterLoad {
            // After the page's own autofocus scripts have run.
            DispatchQueue.main.async { [weak self, weak tab] in
                MainActor.assumeIsolated { if let tab { self?.refocusAddressBarIfNeeded(tab) } }
            }
        }
        if let tab = tabs.first(where: { $0.webView === webView }) {
            tab.transientRetryCount = 0
        }
        if !isPrivate, let url = webView.url, tabs.first(where: { $0.webView === webView })?.readerOriginalURL == nil {
            profile.recordVisit(url: url, title: webView.title)
        }
        sessionChanged(immediate: false)
        loadFavicon(for: webView)
    }

    /// Fetch the page's icon list, then download the best match (once per site per app session).
    private func loadFavicon(for webView: WKWebView) {
        guard let pageURL = webView.url, ["http", "https"].contains(pageURL.scheme ?? "") else { return }
        webView.evaluateJavaScript(FaviconStore.script) { [weak self] result, _ in
            guard let self else { return }
            let candidates = result as? [[String: Any]] ?? []
            FaviconStore.shared.update(pageURL: pageURL, candidates: candidates, persist: !self.isPrivate) {
                BrowserServices.shared.windows.forEach { $0.refreshTabStrip(forHost: pageURL.host) }
            }
        }
    }

    /// If the page process crashes or is killed by the system, treat the tab as sleeping.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let index = tabs.firstIndex(where: { $0.webView === webView }) else { return }
        // Killed by macOS (usually out of memory) or crashed: the page has to load again.
        Log.notice("Askara: page process ended, tab will reload: \(webView.url?.host ?? "?")")
        CrashReporter.shared.record("WebContent process ended")
        if isVisible(tabs[index]) {
            // After the process dies, `reload()` does nothing when the web view has lost its URL,
            // leaving a blank page. Load the tab's last known URL instead.
            if webView.url == nil, let url = tabs[index].url {
                webView.load(URLRequest(url: url))
            } else {
                webView.reload()
            }
        } else {
            dropWebView(of: tabs[index])
            refreshTabStrip()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pageSettled(webView)
        showLoadError(error, in: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        pageSettled(webView)
        if let tab = tabs.first(where: { $0.webView === webView }), let insecure = tab.httpFallbackURL {
            tab.httpFallbackURL = nil
            let nsError = error as NSError
            // Cancelled (user stopped, or a new navigation started): no prompt.
            guard !(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) else { return }
            return offerInsecureFallback(insecure, error: nsError, in: tab)
        }
        if retryTransientNavigation(error, in: webView) { return }
        showLoadError(error, in: webView)
    }

    /// WebKit's network process can transiently stall behind a system network filter. Retry one
    /// idempotent top-level GET; never repeat POST/form submissions or persistent failures.
    private func retryTransientNavigation(_ error: Error, in webView: WKWebView) -> Bool {
        let nsError = error as NSError
        let retryable = nsError.domain == NSURLErrorDomain
            && [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost].contains(nsError.code)
        guard retryable, let tab = tabs.first(where: { $0.webView === webView }),
              tab.transientRetryCount == 0, let url = tab.retriableNavigationURL else { return false }
        tab.transientRetryCount = 1
        let host = url.host ?? "?"
        Log.notice("Askara: retrying transient WebKit navigation failure (\(nsError.code)): \(host)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak tab, weak webView] in
            guard let tab, let webView, tab.webView === webView,
                  tab.retriableNavigationURL == url else { return }
            webView.load(URLRequest(url: url))
        }
        return true
    }

    // MARK: - HTTPS-Only Mode

    /// https:// URL to load instead, when HTTPS-Only Mode is on and the user hasn't allowed HTTP for the site.
    private func httpsUpgrade(for url: URL) -> URL? {
        guard services.preferences.httpsOnly, let host = url.host,
              !services.httpAllowedHosts.contains(SitePermissions.key(for: host)) else { return nil }
        return HTTPSUpgrade.upgradedURL(for: url)
    }

    /// Like Chrome's "Connection is not secure" interstitial, as a sheet: go back, or continue over HTTP.
    private func offerInsecureFallback(_ url: URL, error: NSError, in tab: Tab) {
        guard let window, let host = url.host else { return }
        if tab !== activeTab { activate(tab: tab) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "\(host) doesn't support a secure connection")
        alert.informativeText = String(localized: "HTTPS-Only Mode is on. Over HTTP, anyone on the network can see or change what you send and receive on this site, including passwords.")
            + "\n\n" + error.localizedDescription
        alert.addButton(withTitle: String(localized: "Go Back"))
        alert.addButton(withTitle: String(localized: "Continue to HTTP Site"))
        alert.beginSheetModal(for: window) { [weak self, weak tab] response in
            guard let self, let tab else { return }
            if response == .alertSecondButtonReturn {
                // Allowed until Askara quits, like Chrome.
                self.services.httpAllowedHosts.insert(SitePermissions.key(for: host))
                self.load(url, in: tab)
            } else if tab.webView?.canGoBack == true {
                tab.webView?.goBack()
            } else {
                tab.displayURL = tab.webView?.url ?? tab.displayURL
                self.updateToolbar()
            }
        }
    }

    // MARK: - Local development certificates

    /// A self-signed or mkcert certificate on a local development host can be accepted after a
    /// warning. Public hosts always get WebKit's normal validation; there's no way to bypass it.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              LocalDevelopmentHost.isLocal(space.host) else { return completionHandler(.performDefaultHandling, nil) }
        if SecTrustEvaluateWithError(trust, nil) { return completionHandler(.performDefaultHandling, nil) }
        let host = space.host.lowercased()
        if services.certificateExceptionHosts.contains(host) {
            return completionHandler(.useCredential, URLCredential(trust: trust))
        }
        // Several requests to the same host can fail at once: ask once, answer them all.
        if pendingCertificateChallenges[host] != nil {
            pendingCertificateChallenges[host]?.append((trust, completionHandler))
            return
        }
        pendingCertificateChallenges[host] = [(trust, completionHandler)]
        guard let window, let tab = tabs.first(where: { $0.webView === webView }) else {
            return resolveCertificateChallenges(host: host, accept: false)
        }
        if tab !== activeTab { activate(tab: tab) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "\(host) has an untrusted certificate")
        alert.informativeText = String(localized: "This is a local development address, so the certificate is probably self-signed or made by a tool like mkcert. Only continue if this is your own server. Askara will trust it until you quit.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Trust and Continue"))
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.resolveCertificateChallenges(host: host, accept: response == .alertSecondButtonReturn)
        }
    }

    private func resolveCertificateChallenges(host: String, accept: Bool) {
        if accept { services.certificateExceptionHosts.insert(host) }
        for (trust, handler) in pendingCertificateChallenges.removeValue(forKey: host) ?? [] {
            if accept { handler(.useCredential, URLCredential(trust: trust)) } else { handler(.cancelAuthenticationChallenge, nil) }
        }
    }

    private func showLoadError(_ error: Error, in webView: WKWebView) {
        let nsError = error as NSError
        // Not a real error: navigation was cancelled, or the page turned into a download.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        guard webView === activeTab?.webView else { return }
        showToast(String(localized: "Failed to load: \(nsError.localizedDescription)"), duration: 5)
    }

    // MARK: - WKUIDelegate

    /// target=_blank and window.open: the popup WebView becomes a new tab. A WebView built with
    /// WebKit's `configuration` keeps `window.opener`, so OAuth/payment logins still work.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Only WebKit pages reach this delegate, so the popup is always a WebKit page.
        let openerHost = webView.url?.host ?? ""
        // Ad popups (play-button tricks): refuse the tab when its address is on the block list.
        if let host = navigationAction.request.url?.host,
           isBlockedPopup(host: host, openerHost: openerHost) {
            showToast(String(localized: "Blocked a popup from \(host)"), duration: 3)
            return nil
        }
        let popup = AskaraWebView(frame: contentView.bounds, configuration: configuration)
        let tab = insertTab(url: navigationAction.request.url, at: activeIndex + 1, activate: true, webView: popup)
        tab.popupOpenerHost = openerHost
        return popup
    }

    /// A popup is blocked when its host is on the block list, unless ad blocking is off for the opening site.
    private func isBlockedPopup(host: String, openerHost: String) -> Bool {
        guard !host.isEmpty, !services.siteSettings.isAdBlockDisabled(host: openerHost) else { return false }
        return services.blockListUpdater.isBlocked(host: host)
    }

    /// window.close() from the page.
    func webViewDidClose(_ webView: WKWebView) {
        if let index = tabs.firstIndex(where: { $0.webView === webView }) { closeTab(at: index) }
    }

    private func pageAlert(_ frame: WKFrameInfo, message: String) -> NSAlert {
        let alert = NSAlert()
        let host = frame.securityOrigin.host
        alert.messageText = host.isEmpty ? String(localized: "This page says") : String(localized: "\(host) says")
        alert.informativeText = message
        return alert
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        guard let window else { return completionHandler() }
        let alert = pageAlert(frame, message: message)
        alert.addButton(withTitle: String(localized: "OK"))
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard let window else { return completionHandler(false) }
        let alert = pageAlert(frame, message: message)
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        guard let window else { return completionHandler(nil) }
        let alert = pageAlert(frame, message: prompt)
        let input = NSTextField(string: defaultText ?? "")
        input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        input.setAccessibilityLabel(prompt)
        alert.accessoryView = input
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { response in
            completionHandler(response == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    // MARK: - Permissions (camera, microphone, location)

    /// Camera/microphone. Remembered per site like Chrome; macOS also asks once for Askara itself.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let kinds: [PermissionKind] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        default: [.camera, .microphone]
        }
        guard let tab = tabs.first(where: { $0.webView === webView }) else { return decisionHandler(.deny) }
        decidePermission(kinds, host: origin.host, for: tab) { decisionHandler($0 ? .grant : .deny) }
    }

    /// Location, via WebKit's private delegate call (the public API has no geolocation prompt on macOS).
    /// Without it WebKit denies location, so implementing it only adds a choice for the user.
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard let tab = tabs.first(where: { $0.webView === webView }) else { return decisionHandler(.deny) }
        decidePermission([.location], host: origin.host, for: tab) { decisionHandler($0 ? .grant : .deny) }
    }

    /// Uses the saved choice, or asks. Private windows ask every time and don't remember "Always".
    private func decidePermission(_ kinds: [PermissionKind], host: String, for tab: Tab,
                                  completion: @escaping @MainActor (Bool) -> Void) {
        guard !host.isEmpty else { return completion(false) }
        guard tab === activeTab, tab.webView != nil else { return completion(false) }
        if !isPrivate, let saved = profile.permissions.decision(for: kinds, host: host) {
            return completion(saved == .allow)
        }
        guard let window else { return completion(false) }

        let what: String
        if kinds == [.location] {
            what = String(localized: "\(host) wants to know your location")
        } else if kinds.count == 2 {
            what = String(localized: "\(host) wants to use your camera and microphone")
        } else if kinds == [.camera] {
            what = String(localized: "\(host) wants to use your camera")
        } else if kinds == [.clipboard] {
            what = String(localized: "\(host) wants to read your clipboard")
        } else if kinds == [.notifications] {
            what = String(localized: "\(host) wants to show notifications")
        } else {
            what = String(localized: "\(host) wants to use your microphone")
        }
        let alert = NSAlert()
        alert.messageText = what
        alert.informativeText = isPrivate
            ? String(localized: "In a private window this choice isn't remembered.")
            : String(localized: "You can change this later in Settings > Site Permissions.")
        alert.addButton(withTitle: String(localized: "Allow"))
        alert.addButton(withTitle: String(localized: "Don't Allow"))
        if !isPrivate {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Remember for this site")
            alert.suppressionButton?.state = .on
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else {
                return completion(false)
            }
            let allowed = response == .alertFirstButtonReturn
            if let self, tab === self.activeTab, tab.webView != nil,
               !self.isPrivate, alert.suppressionButton?.state == .on {
                kinds.forEach { self.profile.setPermission(allowed ? .allow : .block, for: $0, host: host) }
            }
            completion(allowed)
        }
    }

    /// Clipboard reads and notifications from `PagePermissionsScript`. The permission is for the frame's own host.
    func handlePageMessage(_ message: WKScriptMessage, reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let webView = message.webView, let tab = tabs.first(where: { $0.webView === webView }),
              let body = message.body as? [String: Any], let kind = body["kind"] as? String else {
            return reply(nil, "Askara: invalid message")
        }
        let host = message.frameInfo.securityOrigin.host
        switch kind {
        case "clipboard":
            decidePermission([.clipboard], host: host, for: tab) { allowed in
                guard allowed else { return reply(["allowed": false], nil) }
                let board = NSPasteboard.general
                reply(["allowed": true, "text": board.string(forType: .string) ?? "",
                       "html": board.string(forType: .html) ?? ""], nil)
            }
        case "notificationPermission":
            reply(notificationState(host: host), nil)
        case "notificationRequest":
            decidePermission([.notifications], host: host, for: tab) { [weak self] allowed in
                if allowed, let self, self.isPrivate { self.sessionNotificationHosts.insert(SitePermissions.key(for: host)) }
                reply(self?.notificationState(host: host) ?? "default", nil)
            }
        case "notificationShow":
            guard notificationState(host: host) == "granted", let id = body["id"] as? String,
                  PageNotification.isValid(id: id), tab.pageNotificationFrames.count < PageNotification.maxLivePerTab
            else { return reply(false, nil) }
            tab.pageNotificationFrames[id] = message.frameInfo
            PageNotification.post(title: body["title"] as? String ?? "", body: body["body"] as? String ?? "",
                                  host: host, silent: body["silent"] as? Bool ?? false, tab: tab.id, id: id)
            reply(true, nil)
        case "notificationClose":
            if let id = body["id"] as? String, PageNotification.isValid(id: id) {
                tab.pageNotificationFrames[id] = nil
                PageNotification.remove(tab: tab.id, id: id)
            }
            reply(nil, nil)
        default:
            reply(nil, "Askara: unknown message")
        }
    }

    /// "granted", "denied" or "default" (not decided), as `Notification.permission` reports it.
    /// Private windows remember a grant only until the window closes.
    private func notificationState(host: String) -> String {
        let key = SitePermissions.key(for: host)
        if isPrivate { return sessionNotificationHosts.contains(key) ? "granted" : "default" }
        switch profile.permissions.choice(.notifications, host: host) {
        case .allow: return "granted"
        case .block: return "denied"
        case nil: return "default"
        }
    }

    /// The user clicked a page's system notification: show its tab and fire `click` in the page.
    func pageNotificationClicked(tab: Tab, id: String) {
        activate(tab: tab)
        guard PageNotification.isValid(id: id), let web = tab.webView,
              let frame = tab.pageNotificationFrames.removeValue(forKey: id) else { return }
        web.evaluateJavaScript("window.__askaraNotificationEvent('\(id)', 'click')", in: frame, in: .page,
                               completionHandler: nil)
    }

    /// <input type="file">
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        guard let window else { return completionHandler(nil) }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    /// Internal extension page (settings, popup opened in a tab). Always false before macOS 15.4.
    private func isExtensionPage(_ url: URL) -> Bool {
        guard #available(macOS 15.4, *) else { return false }
        return profile.loadedExtensions?.isExtensionURL(url) ?? false
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        activeTab?.lastActive = Date()
        lastFocused = Date()
        visibleTabs().compactMap(\.webView).forEach(DevTools.recoverIfBlank(for:))
        tabs.filter { isVisible($0) || $0.isPictureInPicture }.forEach(resyncPictureInPicture(of:))
        if !isPrivate { services.profileUsed(profile) }
        if #available(macOS 15.4, *) { extensionController?.didFocusWindow(self) }
        // First ⌘T in this window should already be instant. No-op if a spare for this URL exists.
        spareNewTab.prepare(url: services.homeURL, after: 3)
    }

    // In full screen macOS moves the titlebar (with the empty toolbar that sizes it) into its own
    // opaque strip at the top, which covers the tab strip. Hiding the toolbar there leaves only the
    // thin titlebar that slides in when the pointer reaches the top, like Safari. Restored before
    // leaving full screen so the red/yellow/green buttons line up with the tabs again.
    func windowWillEnterFullScreen(_ notification: Notification) {
        suggestions.hide()
        window?.toolbar?.isVisible = false
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        window?.toolbar?.isVisible = true
    }

    func windowDidResignKey(_ notification: Notification) { suggestions.hide() }
    func windowWillStartLiveResize(_ notification: Notification) { suggestions.hide() }
    func windowWillMove(_ notification: Notification) { suggestions.hide() }

    func windowWillClose(_ notification: Notification) {
        stopWatchingSplitClicks()
        endRecentTabCycle()
        spareNewTab.discard()
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestions.hide()
        contentView.postsFrameChangedNotifications = false
        NotificationCenter.default.removeObserver(self)
        services.windowWillClose(self)
        let closing = tabs
        // Popup tabs can retain script access to their opener. Close children/newest tabs first.
        tabs.reversed().forEach(dropWebView(of:))
        tabs.removeAll()
        if #available(macOS 15.4, *), let controller = extensionController {
            closing.forEach { controller.didCloseTab($0, windowIsClosing: true) }
            controller.didCloseWindow(self)
        }
    }

    // MARK: - Extension buttons

    private var pinnedExtensionButtons: [String: NSButton] = [:]
    private var extensionPopover: NSPopover?

    /// Chrome-style puzzle button represents all extensions without crowding the toolbar.
    @objc func refreshExtensionButtons() {
        pinnedExtensionStack.arrangedSubviews.forEach { view in
            pinnedExtensionStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        pinnedExtensionButtons.removeAll()
        // Safari extensions need macOS 15.4. Older systems get no extension UI.
        extensionsButton.isHidden = isPrivate || !ExtensionSupport.isAvailable
        guard !isPrivate, #available(macOS 15.4, *) else { return }
        let manager = profile.extensions
        for (index, entry) in manager.loaded.enumerated() where manager.isPinned(entry.item) {
            let action = entry.context.action(for: activeTab)
            let label = action?.label.isEmpty == false ? action!.label : entry.item.name
            let button = FirstClickButton()
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.image = action?.icon(for: NSSize(width: 18, height: 18))
                ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: label)
            button.tag = index
            button.target = self
            button.action = #selector(extensionButtonClicked(_:))
            let badge = action?.badgeText ?? ""
            button.toolTip = badge.isEmpty ? label : "\(label) (\(badge))"
            button.setAccessibilityLabel(button.toolTip)
            button.isEnabled = action?.isEnabled ?? true
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            if !badge.isEmpty { addExtensionBadge(badge, to: button) }
            pinnedExtensionStack.addArrangedSubview(button)
            pinnedExtensionButtons[entry.item.bundleID] = button
        }
        let count = profile.loadedExtensions?.loaded.count ?? 0
        extensionsButton.toolTip = count == 0 ? String(localized: "Extensions")
            : String(localized: "Extensions (\(count) active)")
    }

    @available(macOS 15.4, *)
    private func addExtensionBadge(_ text: String, to button: NSButton) {
        let badge = NSTextField(labelWithString: text)
        badge.font = .boldSystemFont(ofSize: 8)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.systemRed.cgColor
        badge.layer?.cornerRadius = 5
        badge.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            badge.bottomAnchor.constraint(equalTo: button.bottomAnchor),
            badge.heightAnchor.constraint(equalToConstant: 11),
            badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 11),
        ])
    }

    @available(macOS 15.4, *)
    @objc private func extensionButtonClicked(_ sender: NSButton) {
        let loaded = profile.loadedExtensions?.loaded ?? []
        guard loaded.indices.contains(sender.tag) else { return }
        // WebKit handles the click: opens the popup (via the presentActionPopup delegate) or sends the onClicked event.
        // Don't touch action.popupWebView before this: WebKit only presents a popup whose page finishes
        // loading after performAction, so an early (preloaded) page never gets shown.
        loaded[sender.tag].context.performAction(for: activeTab)
    }

    @available(macOS 15.4, *)
    @objc private func extensionMenuItemClicked(_ sender: NSMenuItem) {
        let loaded = profile.loadedExtensions?.loaded ?? []
        guard loaded.indices.contains(sender.tag) else { return }
        loaded[sender.tag].context.performAction(for: activeTab)
    }

    @available(macOS 15.4, *)
    @objc private func extensionMenuButtonClicked(_ sender: NSButton) {
        sender.enclosingMenuItem?.menu?.cancelTracking()
        let loaded = profile.loadedExtensions?.loaded ?? []
        guard loaded.indices.contains(sender.tag) else { return }
        loaded[sender.tag].context.performAction(for: activeTab)
    }

    @available(macOS 15.4, *)
    @objc private func togglePinnedExtension(_ sender: NSMenuItem) {
        let loaded = profile.loadedExtensions?.loaded ?? []
        guard loaded.indices.contains(sender.tag) else { return }
        let item = loaded[sender.tag].item
        profile.extensions.setPinned(!profile.extensions.isPinned(item), item: item)
    }

    @available(macOS 15.4, *)
    @objc private func togglePinnedExtensionButton(_ sender: NSButton) {
        sender.enclosingMenuItem?.menu?.cancelTracking()
        let loaded = profile.loadedExtensions?.loaded ?? []
        guard loaded.indices.contains(sender.tag) else { return }
        let item = loaded[sender.tag].item
        profile.extensions.setPinned(!profile.extensions.isPinned(item), item: item)
    }

    @objc private func showExtensionsMenu(_ sender: NSButton) {
        if #available(macOS 15.4, *) { presentExtensionsMenu(sender) }
    }

    @available(macOS 15.4, *)
    private func presentExtensionsMenu(_ sender: NSButton) {
        let manager = profile.extensions
        let menu = NSMenu()
        menu.minimumWidth = 260
        let header = NSMenuItem(title: String(localized: "Extensions"), action: nil, keyEquivalent: "")
        header.image = menuIcon("puzzlepiece.extension")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        for (index, entry) in manager.loaded.enumerated() {
            let row = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 38))
            let open = NSButton(title: entry.item.name, target: self,
                                action: #selector(extensionMenuButtonClicked(_:)))
            open.tag = index
            open.image = entry.context.action(for: activeTab)?.icon(for: NSSize(width: 18, height: 18))
            open.imagePosition = .imageLeading
            open.alignment = .left
            open.isBordered = false
            open.font = .systemFont(ofSize: 14)
            open.lineBreakMode = .byTruncatingTail
            open.translatesAutoresizingMaskIntoConstraints = false

            let pinned = manager.isPinned(entry.item)
            let pin = NSButton(image: menuIcon(pinned ? "pin.fill" : "pin") ?? NSImage(),
                               target: self, action: #selector(togglePinnedExtensionButton(_:)))
            pin.tag = index
            pin.isBordered = false
            pin.imagePosition = .imageOnly
            pin.contentTintColor = pinned ? .labelColor : .secondaryLabelColor
            pin.toolTip = pinned ? String(localized: "Unpin from Toolbar") : String(localized: "Pin to Toolbar")
            pin.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(open)
            row.addSubview(pin)
            NSLayoutConstraint.activate([
                open.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
                open.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                open.trailingAnchor.constraint(equalTo: pin.leadingAnchor, constant: -6),
                pin.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8),
                pin.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                pin.widthAnchor.constraint(equalToConstant: 26),
                pin.heightAnchor.constraint(equalToConstant: 26),
            ])
            let item = NSMenuItem()
            item.view = row
            menu.addItem(item)
        }
        if manager.loaded.isEmpty {
            let empty = NSMenuItem(title: String(localized: "No enabled extensions"), action: nil,
                                   keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        menu.addItem(.separator())
        let manage = NSMenuItem(title: String(localized: "Manage Extensions"),
                                action: #selector(showExtensionSettings(_:)), keyEquivalent: "")
        manage.target = self
        manage.image = menuIcon("gearshape")
        menu.addItem(manage)
        showToolbarMenu(menu, below: sender)
    }

    @objc private func showExtensionSettings(_ sender: Any?) {
        services.settingsWindow.showExtensions()
    }

    private var popoverAppearanceObservation: NSKeyValueObservation?

    /// WebKit forces the popover to light (Aqua) when the popup page declares no `color-scheme`,
    /// which Bitwarden doesn't, even though its own CSS is dark. That leaves a white arrow under
    /// the toolbar button. Keep the popover on the window's appearance instead (nil = inherit).
    private func followWindowAppearance(_ popover: NSPopover) {
        popover.appearance = nil
        popoverAppearanceObservation = popover.observe(\.appearance, options: [.new]) { popover, _ in
            MainActor.assumeIsolated {
                if popover.appearance != nil { popover.appearance = nil }
            }
        }
    }

    /// Shows the extension popup below its button. WebKit has already prepared the NSPopover.
    @available(macOS 15.4, *)
    func presentExtensionPopup(_ action: WKWebExtension.Action) -> Bool {
        guard let popover = action.popupPopover else { return false }
        let bundleID = profile.loadedExtensions?.loaded.first { $0.context === action.webExtensionContext }?.item.bundleID
        let anchor: NSView = bundleID.flatMap { pinnedExtensionButtons[$0] } ?? extensionsButton
        showWindow(nil)
        extensionPopover?.close()
        popover.behavior = .transient
        followWindowAppearance(popover)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        extensionPopover = popover
        return true
    }
}

// MARK: - Window as WKWebExtensionWindow

@available(macOS 15.4, *)
extension BrowserWindowController: WKWebExtensionWindow {
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { tabs }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { activeTab }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window else { return .normal }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        if window.isMiniaturized { return .minimized }
        return window.isZoomed ? .maximized : .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { isPrivate }

    func frame(for context: WKWebExtensionContext) -> CGRect { window?.frame ?? .null }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect { window?.screen?.frame ?? .null }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        showWindow(nil)
        NSApp.activate()
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        window?.performClose(nil)
        completionHandler(nil)
    }
}
