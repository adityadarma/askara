import Foundation
import Testing
@testable import AskaraCore

@Suite struct PreferencesTests {
    @Test func decodesOldFileWithDefaults() throws {
        let prefs = try JSONDecoder().decode(BrowserPreferences.self, from: Data(#"{"httpsOnly":true}"#.utf8))
        #expect(prefs.httpsOnly)
        #expect(prefs.searchEngineID == "google")
        #expect(prefs.maxLoadedTabs == 5)
        #expect(prefs.sleepAfterMinutes == 5)
        #expect(prefs.blocksYouTubeAds)
        #expect(prefs.blocksSpotifyAds)
    }

    @Test func mediaAdBlockSettingsRoundTrip() throws {
        var prefs = BrowserPreferences()
        prefs.blocksYouTubeAds = false
        prefs.blocksSpotifyAds = false
        let decoded = try JSONDecoder().decode(BrowserPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(!decoded.blocksYouTubeAds)
        #expect(!decoded.blocksSpotifyAds)
    }

    @Test func syncFolderBookmarkRoundTripsAndOldFilesDefaultToNil() throws {
        var preferences = BrowserPreferences()
        preferences.syncFolderPath = "/tmp/cloud"
        preferences.syncFolderBookmark = Data([1, 2, 3])
        let decoded = try JSONDecoder().decode(BrowserPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(decoded.syncFolderBookmark == Data([1, 2, 3]))

        let old = try JSONDecoder().decode(BrowserPreferences.self, from: Data(#"{"syncFolderPath":"/tmp/cloud"}"#.utf8))
        #expect(old.syncFolderBookmark == nil)
    }

    @Test func homeURLFallsBackToSearchEngine() {
        var prefs = BrowserPreferences()
        prefs.searchEngineID = "duckduckgo"
        #expect(prefs.homeURL.absoluteString == "https://duckduckgo.com")
        prefs.homePage = "example.com"
        // A home page typed without a scheme starts on http://, like the address bar.
        #expect(prefs.homeURL.absoluteString == "http://example.com")
        prefs.searchEngineID = "unknown"
        #expect(prefs.searchEngine.id == "google")
    }

    @Test func zeroTabLimitsMeanNoLimit() {
        var prefs = BrowserPreferences()
        prefs.maxLoadedTabs = 0
        prefs.protectedTabs = 0
        var policy = prefs.hibernationPolicy(memoryBudget: nil)
        #expect(policy.maxLoadedTabs == .max)
        #expect(policy.maxGracedTabs == .max)

        prefs.maxLoadedTabs = 7
        prefs.protectedTabs = 3
        policy = prefs.hibernationPolicy(memoryBudget: nil)
        #expect(policy.maxLoadedTabs == 7)
        #expect(policy.maxGracedTabs == 3)

        // With no tab-count limit, many idle-but-recent background tabs are not evicted for count.
        prefs.maxLoadedTabs = 0
        prefs.sleepAfterMinutes = 0
        let now = Date()
        let tabs = (0..<30).map { i in
            TabSnapshot(id: UUID(), lastActive: now.addingTimeInterval(-Double(i) * 10), isLoaded: true,
                        isActive: i == 0)
        }
        #expect(prefs.hibernationPolicy(memoryBudget: nil).tabsToHibernate(tabs, now: now).isEmpty)
    }

    @Test func searchUsesChosenEngine() {
        let url = SearchEngine.engine(id: "bing").searchURL(for: "a b")
        #expect(url?.absoluteString == "https://www.bing.com/search?q=a%20b")
    }

    @Test func policyFromPreferences() {
        var prefs = BrowserPreferences()
        prefs.sleepAfterMinutes = 0
        prefs.maxLoadedTabs = 100
        let policy = prefs.hibernationPolicy(memoryBudget: nil)
        #expect(policy.idleTimeout == .infinity)
        #expect(policy.maxLoadedTabs == 20)
        #expect(policy.dozeAfter == 60)
        prefs.dozeAfterMinutes = 0
        #expect(prefs.hibernationPolicy(memoryBudget: nil).dozeAfter == .infinity)
        prefs.dozeAfterMinutes = 5
        #expect(prefs.hibernationPolicy(memoryBudget: nil).dozeAfter == 300)
    }

    @Test func lightSleepKeepsPagesLoadedExceptUnderCriticalPressure() {
        var prefs = BrowserPreferences()
        prefs.lightSleep = true
        prefs.maxLoadedTabs = 1
        let policy = prefs.hibernationPolicy(memoryBudget: nil)
        let now = Date()
        let old = TabSnapshot(id: UUID(), lastActive: now.addingTimeInterval(-3600), isLoaded: true, isActive: false)
        let active = TabSnapshot(id: UUID(), lastActive: now, isLoaded: true, isActive: true)
        #expect(policy.decisions([old, active], now: now).isEmpty)
        #expect(policy.decisions([old, active], now: now, pressure: .warning).isEmpty)
        #expect(policy.decisions([old, active], now: now, pressure: .critical).map(\.id) == [old.id])
        #expect(policy.tabsToDoze([old, active], now: now) == [old.id])
    }

    @Test func memoryLimitAndProtectedTabsSettings() throws {
        let gb: UInt64 = 1_073_741_824
        let old = try JSONDecoder().decode(BrowserPreferences.self, from: Data("{}".utf8))
        #expect(old.memoryBudgetPercent == 25)
        #expect(old.protectedTabs == 2)
        var prefs = old
        #expect(prefs.hibernationPolicy(physicalMemory: 8 * gb).memoryBudget == 8 * gb / 100 * 25)
        #expect(prefs.hibernationPolicy(physicalMemory: 8 * gb).maxGracedTabs == 2)
        prefs.memoryBudgetPercent = 0
        #expect(prefs.hibernationPolicy(physicalMemory: 32 * gb).memoryBudget == nil)
        // Small Macs can't turn the limit off or raise it above their ceiling.
        #expect(prefs.hibernationPolicy(physicalMemory: 8 * gb).memoryBudget == 8 * gb / 100 * 25)
        prefs.memoryBudgetPercent = 50
        #expect(prefs.effectiveMemoryBudgetPercent(physicalMemory: 8 * gb) == 25)
        #expect(prefs.effectiveMemoryBudgetPercent(physicalMemory: 16 * gb) == 33)
        #expect(prefs.effectiveMemoryBudgetPercent(physicalMemory: 32 * gb) == 50)
        #expect(BrowserPreferences.availableMemoryBudgetChoices(physicalMemory: 8 * gb) == [12, 25])
        #expect(BrowserPreferences.availableMemoryBudgetChoices(physicalMemory: 32 * gb) == [12, 25, 33, 50, 0])
        prefs.memoryBudgetPercent = 12
        // Never below 512 MB on small Macs.
        #expect(prefs.hibernationPolicy(physicalMemory: 2 * gb).memoryBudget == 512 * 1_048_576)
        prefs.protectedTabs = 99
        #expect(prefs.hibernationPolicy(physicalMemory: 8 * gb).maxGracedTabs == 10)
    }

    @Test func dozeSettingDefaultsForOldFiles() throws {
        let prefs = try JSONDecoder().decode(BrowserPreferences.self, from: Data(#"{"sleepAfterMinutes":15}"#.utf8))
        #expect(prefs.dozeAfterMinutes == 1)
        let saved = try JSONDecoder().decode(BrowserPreferences.self,
                                             from: JSONEncoder().encode({ var p = prefs; p.dozeAfterMinutes = 0; return p }()))
        #expect(saved.dozeAfterMinutes == 0)
    }

    @Test func keepAwakeSites() {
        var prefs = BrowserPreferences()
        #expect(prefs.addKeepAwakeSite("https://www.Mail.Google.com/mail/u/0") == "mail.google.com")
        #expect(prefs.addKeepAwakeSite("mail.google.com") == nil)
        #expect(prefs.addKeepAwakeSite("not a site") == nil)
        #expect(prefs.keepsAwake(host: "mail.google.com"))
        #expect(!prefs.keepsAwake(host: "google.com"))
        prefs.removeKeepAwakeSite("mail.google.com")
        #expect(!prefs.keepsAwake(host: "mail.google.com"))
    }
}

@Suite struct HTTPSUpgradeTests {
    @Test func upgradesPublicHTTP() {
        #expect(HTTPSUpgrade.upgradedURL(for: URL(string: "http://example.com/a?b=1")!)?.absoluteString
                == "https://example.com/a?b=1")
        #expect(HTTPSUpgrade.upgradedURL(for: URL(string: "http://example.com:80/")!)?.absoluteString
                == "https://example.com/")
    }

    @Test func leavesLocalAndHTTPSAlone() {
        for text in ["https://example.com", "http://localhost:3000", "http://192.168.1.1", "http://router.local",
                     "http://printer", "http://[::1]:8080", "http://app.test"] {
            #expect(HTTPSUpgrade.upgradedURL(for: URL(string: text)!) == nil, "\(text)")
        }
    }
}

@Suite struct SitePermissionsTests {
    @Test func rememberAndForget() {
        var p = SitePermissions()
        p.set(.allow, for: .camera, host: "Meet.Google.com")
        #expect(p.choice(.camera, host: "meet.google.com") == .allow)
        #expect(p.choice(.camera, host: "google.com") == nil) // exact host only
        p.set(nil, for: .camera, host: "meet.google.com")
        #expect(p.hosts.isEmpty)
    }

    @Test func clipboardAndNotificationsAreSeparateKinds() {
        var p = SitePermissions()
        p.set(.allow, for: .clipboard, host: "code.example.com")
        p.set(.block, for: .notifications, host: "code.example.com")
        #expect(p.decision(for: [.clipboard], host: "code.example.com") == .allow)
        #expect(p.decision(for: [.notifications], host: "code.example.com") == .block)
        #expect(p.choice(.camera, host: "code.example.com") == nil)
    }

    @Test func combinedDecision() {
        var p = SitePermissions()
        p.set(.allow, for: .camera, host: "a.com")
        #expect(p.decision(for: [.camera], host: "a.com") == .allow)
        #expect(p.decision(for: [.camera, .microphone], host: "a.com") == nil)
        p.set(.block, for: .microphone, host: "a.com")
        #expect(p.decision(for: [.camera, .microphone], host: "a.com") == .block)
    }

    @Test func resetForSiteForgetsEveryPermission() {
        var p = SitePermissions()
        p.set(.allow, for: .camera, host: "Meet.Google.com.")
        p.set(.block, for: .microphone, host: "meet.google.com")
        p.set(.allow, for: .location, host: "meet.google.com")

        p.removeAll(host: "meet.google.com")

        #expect(p.hosts.isEmpty)
        #expect(PermissionKind.allCases.allSatisfy { p.choice($0, host: "meet.google.com") == nil })
    }
}

@Suite struct SessionTabStateTests {
    @Test func pinnedAndMutedRoundTripAndOldFilesLoad() throws {
        let window = SessionState.SavedWindow(
            tabs: [.init(url: URL(string: "https://a.com")!, title: "A", isPinned: true, isMuted: true, keepsAwake: true)],
            activeIndex: 0)
        let decoded = try JSONDecoder().decode(SessionState.SavedWindow.self, from: JSONEncoder().encode(window))
        #expect(decoded.tabs[0].keepsAwake == true)
        #expect(decoded.tabs[0].isPinned == true)
        #expect(decoded.tabs[0].isMuted == true)
        // Older files, and files that still contain group data, load fine.
        let old = #"{"windows":[{"tabs":[{"url":"https://a.com","title":"A","groupID":"8C2D9C4E-0F3B-4E5A-9A57-3C1B2A6F7E10"}],"activeIndex":0,"groups":[]}]}"#
        let state = try JSONDecoder().decode(SessionState.self, from: Data(old.utf8))
        #expect(state.windows[0].tabs[0].isPinned == nil)
    }

    @Test func interactionDataRoundTripsAndOldFilesLoadWithoutIt() throws {
        let blob = Data([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74]) // stand-in for WKWebView's opaque state blob
        let tab = SessionState.SavedTab(url: URL(string: "https://a.com")!, title: "A", interactionData: blob)
        let decoded = try JSONDecoder().decode(SessionState.SavedTab.self, from: JSONEncoder().encode(tab))
        #expect(decoded.interactionData == blob)
        // Sessions saved before this field existed still load, with no interaction data to restore.
        let old = #"{"url":"https://a.com","title":"A"}"#
        let legacy = try JSONDecoder().decode(SessionState.SavedTab.self, from: Data(old.utf8))
        #expect(legacy.interactionData == nil)
    }

}

@Suite struct KeepAwakeHibernationTests {
    @Test func keepAwakeNeverSleepsButCountsTowardLimit() {
        let now = Date()
        let old = now.addingTimeInterval(-3600)
        let pinned = TabSnapshot(id: UUID(), lastActive: old, isLoaded: true, isActive: false, keepAwake: true)
        let active = TabSnapshot(id: UUID(), lastActive: now, isLoaded: true, isActive: true)
        let other = TabSnapshot(id: UUID(), lastActive: now, isLoaded: true, isActive: false)
        let policy = HibernationPolicy(idleTimeout: 60, maxLoadedTabs: 2)
        let result = policy.tabsToHibernate([pinned, active, other], now: now)
        #expect(result == [other.id])
        #expect(policy.tabsToHibernate([pinned, active], now: now, underMemoryPressure: true).isEmpty)
    }
}

@Suite struct TorrentPreferencesTests {
    @Test func dhtIsOnByDefaultAndSurvivesOldFiles() throws {
        #expect(BrowserPreferences().torrentUsesDHT)
        let old = try JSONDecoder().decode(BrowserPreferences.self, from: Data("{}".utf8))
        #expect(old.torrentUsesDHT)
        var prefs = BrowserPreferences()
        prefs.torrentUsesDHT = false
        let decoded = try JSONDecoder().decode(BrowserPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(!decoded.torrentUsesDHT)
    }
}
