import Foundation

/// Compact tab state for hibernation decisions.
public struct TabSnapshot: Equatable {
    public let id: UUID
    public let lastActive: Date
    public let isLoaded: Bool
    public let isActive: Bool
    /// Page process memory (phys_footprint). 0 if unknown or the process is shared.
    public let memoryBytes: UInt64
    /// Tabs playing audio (music, calls) are not put to sleep unless RAM is critical.
    public let isPlayingAudio: Bool
    /// Has unsubmitted form input. This tab is never put to sleep so the input isn't lost.
    public let hasUnsavedInput: Bool
    /// Pinned tab or a Memory Saver exception site: never put to sleep.
    public let keepAwake: Bool
    /// The user has looked at this tab. Tabs opened in the background (⌘+click) and never shown
    /// have a fresh `lastActive` but nothing the user would miss, so they don't get the grace period
    /// and are the first to go when over a limit.
    public let wasViewed: Bool
    /// Per-site sleep timeout (Settings > Memory Saver). nil = the global `idleTimeout`.
    public let idleTimeout: TimeInterval?

    public init(id: UUID, lastActive: Date, isLoaded: Bool, isActive: Bool,
                memoryBytes: UInt64 = 0, isPlayingAudio: Bool = false, hasUnsavedInput: Bool = false,
                keepAwake: Bool = false, wasViewed: Bool = true, idleTimeout: TimeInterval? = nil) {
        self.idleTimeout = idleTimeout
        self.id = id
        self.lastActive = lastActive
        self.isLoaded = isLoaded
        self.isActive = isActive
        self.memoryBytes = memoryBytes
        self.isPlayingAudio = isPlayingAudio
        self.hasUnsavedInput = hasUnsavedInput
        self.keepAwake = keepAwake
        self.wasViewed = wasViewed
    }
}

/// Memory pressure reported by macOS.
public enum MemoryPressure: String, Sendable {
    case normal, warning, critical
}

/// Why a tab was put to sleep (for logs).
public enum HibernationReason: String, Sendable {
    case idle, tabLimit, memoryBudget, memoryCritical
}

/// Decides which tabs have their WebView discarded to free RAM.
/// Hibernated tabs keep only URL + title; they reload when opened.
public struct HibernationPolicy: Equatable {
    /// Background tabs idle longer than this are hibernated.
    public var idleTimeout: TimeInterval
    /// Maximum number of tabs with a live WebView (including active tabs).
    public var maxLoadedTabs: Int
    /// Total memory limit for all loaded tabs (including active tabs). nil = unlimited.
    public var memoryBudget: UInt64?
    /// Tabs used within this time are spared by the tab-count and memory limits, so switching
    /// away from a tab and straight back doesn't reload it. Ignored when macOS reports memory pressure.
    public var recentGrace: TimeInterval
    /// At most this many background tabs are spared by `recentGrace` (Settings: protected tabs).
    public var maxGracedTabs: Int
    /// Background tabs idle longer than this doze: the page stays loaded (no reload, JavaScript state
    /// kept) but its media is suspended and cached back/forward pages are freed. A lighter first
    /// step before sleeping fully.
    public var dozeAfter: TimeInterval
    /// Light Sleep: background tabs only doze and keep their page loaded, so opening one is instant.
    /// Idle time, tab count and memory limits no longer discard pages. Only critical memory pressure does.
    public var lightSleepOnly: Bool

    public init(idleTimeout: TimeInterval = 5 * 60, maxLoadedTabs: Int = 3, memoryBudget: UInt64? = nil,
                recentGrace: TimeInterval = 0, dozeAfter: TimeInterval = 60, maxGracedTabs: Int = 2,
                lightSleepOnly: Bool = false) {
        self.lightSleepOnly = lightSleepOnly
        self.idleTimeout = idleTimeout
        self.maxGracedTabs = max(0, maxGracedTabs)
        self.maxLoadedTabs = max(1, maxLoadedTabs)
        self.memoryBudget = memoryBudget
        self.recentGrace = max(0, recentGrace)
        self.dozeAfter = max(0, dozeAfter)
    }

    /// Loaded background tabs that should doze. Tabs playing audio or on a call keep running, and
    /// keep-awake tabs (pinned, exception sites) are left alone so e.g. chat notification sounds still play.
    public func tabsToDoze(_ tabs: [TabSnapshot], now: Date = Date()) -> [UUID] {
        // A site set to sleep sooner than the doze delay skips dozing and goes straight to sleep.
        tabs.filter {
            $0.isLoaded && !$0.isActive && !$0.isPlayingAudio && !$0.keepAwake
                && now.timeIntervalSince($0.lastActive) >= min(dozeAfter, $0.idleTimeout ?? .infinity)
        }.map(\.id)
    }

    /// 1/8 of physical RAM, clamped to 512 MB – 1.5 GB.
    public static func defaultMemoryBudget(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> UInt64 {
        let mb: UInt64 = 1_048_576
        return min(max(physicalMemory / 8, 512 * mb), 1_536 * mb)
    }

    /// `percent` of physical RAM for all loaded tabs (Settings), at least 512 MB. 0 = no limit.
    public static func memoryBudget(percent: Int,
                                    physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> UInt64? {
        guard percent > 0 else { return nil }
        let mb: UInt64 = 1_048_576
        return max(physicalMemory / 100 * UInt64(min(percent, 100)), 512 * mb)
    }

    public func tabsToHibernate(_ tabs: [TabSnapshot],
                                now: Date = Date(),
                                underMemoryPressure: Bool = false) -> [UUID] {
        decisions(tabs, now: now, pressure: underMemoryPressure ? .critical : .normal).map(\.id)
    }

    /// Tabs to put to sleep, with the reason, in tab order.
    /// - normal: idle timeout, then tab-count and memory limits (recently used tabs are spared).
    /// - warning: the same limits, but recently used tabs are no longer spared.
    /// - critical: every background tab.
    public func decisions(_ tabs: [TabSnapshot], now: Date = Date(),
                          pressure: MemoryPressure = .normal) -> [(id: UUID, reason: HibernationReason)] {
        // Candidates: loaded background tabs. Active tabs are never touched.
        // Tabs with unsubmitted form input, pinned tabs, and exception sites are never touched,
        // even when RAM is low.
        let allBackground = tabs.filter { $0.isLoaded && !$0.isActive && !$0.hasUnsavedInput && !$0.keepAwake }

        if pressure == .critical {
            return allBackground.map { ($0.id, .memoryCritical) }
        }
        if lightSleepOnly { return [] }
        let background = allBackground.filter { !$0.isPlayingAudio }

        var reasons: [UUID: HibernationReason] = [:]
        for tab in background where now.timeIntervalSince(tab.lastActive) >= (tab.idleTimeout ?? idleTimeout) {
            reasons[tab.id] = .idle
        }

        // Only the few most recently used background tabs get the grace period. Without this cap,
        // opening many tabs in a row kept all of them awake and ignored the limits.
        // Background tabs never viewed don't take a slot, or ⌘+clicking a few links would push
        // the tab the user just left out of the grace period.
        let graced = Set(background
            .filter { $0.wasViewed && now.timeIntervalSince($0.lastActive) < recentGrace }
            .sorted { $0.lastActive > $1.lastActive }
            .prefix(maxGracedTabs)
            .map(\.id))
        func evictable(_ tab: TabSnapshot) -> Bool {
            pressure == .warning || !graced.contains(tab.id)
        }

        // If still over the count limit, discard the least recently used.
        // There can be more than one active tab with multiple windows.
        // Tabs that always stay awake still count toward the limit.
        let activeLoaded = tabs.filter { $0.isLoaded && ($0.isActive || $0.keepAwake) }.count
        // Eviction order: never-viewed tabs first, then least recently used.
        let survivors = background
            .filter { reasons[$0.id] == nil }
            .sorted { ($0.wasViewed ? 1 : 0, $0.lastActive) < ($1.wasViewed ? 1 : 0, $1.lastActive) }
        let excess = survivors.count + activeLoaded - maxLoadedTabs
        if excess > 0 {
            survivors.filter(evictable).prefix(excess).forEach { reasons[$0.id] = .tabLimit }
        }

        // If total memory still exceeds the budget, discard the least recently used
        // until under budget. Tabs without memory data are skipped since they don't help.
        if let budget = memoryBudget {
            var total = tabs
                .filter { $0.isLoaded && reasons[$0.id] == nil }
                .reduce(UInt64(0)) { $0 + $1.memoryBytes }
            for tab in survivors where reasons[tab.id] == nil && tab.memoryBytes > 0 && evictable(tab) {
                guard total > budget else { break }
                reasons[tab.id] = .memoryBudget
                total -= min(total, tab.memoryBytes)
            }
        }

        // Stable order matching tab order.
        return background.compactMap { tab in reasons[tab.id].map { (tab.id, $0) } }
    }
}
