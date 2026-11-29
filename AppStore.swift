import Foundation
import Combine
import SwiftUI

final class MetricProviderRegistry {
    private(set) var providers: [MetricProvider]

    init(providers: [MetricProvider] = []) {
        self.providers = providers
    }

    var ids: [String] { providers.map(\.id) }

    func register(_ provider: MetricProvider) {
        providers.removeAll { $0.id == provider.id }
        providers.append(provider)
    }

    func update(settings: AppSettings) {
        providers.forEach { $0.update(settings: settings) }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var settings: AppSettings
    @Published private(set) var snapshots: [String: MetricSnapshot] = [:]
    @Published private(set) var cycleMetricID: String? = nil
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var isPanelVisible = false
    @Published private(set) var rateHistory: [String: [LiveRate]] = [:]

    static let historyCapacity = 60

    var providerIDs: [String] {
        registry.ids.filter { isProviderEnabled($0) }
    }
    var statusMetricIDs: [String] {
        statusMetricIDs(antigravityEnabled: settings.antigravityEnabled)
    }
    var activeProviderIDs: [String] {
        if isPanelVisible || selectedMetric == .cycle {
            return providerIDs
        }
        return providerIDs.contains(selectedMetric.rawValue) ? [selectedMetric.rawValue] : []
    }

    func isProviderEnabled(_ providerID: String) -> Bool {
        if providerID == StatusMetricID.antigravity.rawValue {
            return settings.antigravityEnabled
        }
        return true
    }

    func statusMetricIDs(antigravityEnabled: Bool) -> [String] {
        let enabledIDs = registry.ids.filter { id in
            id != StatusMetricID.antigravity.rawValue || antigravityEnabled
        }
        return enabledIDs + [StatusMetricID.cycle.rawValue]
    }

    private let settingsStore: SettingsStore
    private let registry: MetricProviderRegistry
    private var refreshTasks: [String: Task<Void, Never>] = [:]
    private var refreshTokens: [String: UUID] = [:]

    init(settingsStore: SettingsStore = SettingsStore(), registry: MetricProviderRegistry? = nil) {
        self.settingsStore = settingsStore
        var loadedSettings = settingsStore.load()
        if !loadedSettings.antigravityEnabled && loadedSettings.statusMetricID == StatusMetricID.antigravity.rawValue {
            loadedSettings.statusMetricID = StatusMetricID.codex.rawValue
        }
        self.settings = loadedSettings
        self.registry = registry ?? MetricProviderRegistry(providers: [
            CodexProvider(),
            AntigravityProvider(settings: loadedSettings),
            LightsailProvider(settings: loadedSettings),
            YuhaiinProvider(settings: loadedSettings),
        ])
    }

    deinit { refreshTasks.values.forEach { $0.cancel() } }

    var selectedMetric: StatusMetricID {
        settings.selectedMetric
    }

    var activeMetricID: String {
        guard selectedMetric == .cycle else { return selectedMetric.rawValue }
        return cycleMetricID ?? availableMetricIDs.first ?? StatusMetricID.codex.rawValue
    }

    var selectedSnapshot: MetricSnapshot? {
        snapshots[activeMetricID]
    }

    func refreshInterval(for providerID: String) -> TimeInterval {
        switch providerID {
        case StatusMetricID.codex.rawValue: return settings.codexRefreshInterval
        case StatusMetricID.antigravity.rawValue: return settings.antigravityRefreshInterval
        case StatusMetricID.lightsail.rawValue: return settings.lightsailRefreshInterval
        case StatusMetricID.yuhaiin.rawValue: return settings.yuhaiinRefreshInterval
        default: return 60
        }
    }

    func applySettings(_ newSettings: AppSettings) {
        var normalized = newSettings
        normalized.codexRefreshInterval = max(30, min(normalized.codexRefreshInterval, 86_400))
        normalized.antigravityRefreshInterval = max(30, min(normalized.antigravityRefreshInterval, 86_400))
        normalized.lightsailRefreshInterval = max(60, min(normalized.lightsailRefreshInterval, 86_400))
        normalized.yuhaiinRefreshInterval = max(1, min(normalized.yuhaiinRefreshInterval, 3_600))
        normalized.cycleDisplayInterval = max(2, min(normalized.cycleDisplayInterval, 60))
        normalized.antigravityCLIPath = normalized.antigravityCLIPath.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.yuhaiinURL = normalized.yuhaiinURL.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.awsRegion = normalized.awsRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.antigravityEnabled && normalized.statusMetricID == StatusMetricID.antigravity.rawValue {
            normalized.statusMetricID = StatusMetricID.codex.rawValue
        }
        settings = normalized
        if !normalized.antigravityEnabled {
            snapshots.removeValue(forKey: StatusMetricID.antigravity.rawValue)
        }
        if normalized.selectedMetric != .cycle { cycleMetricID = nil }
        reconcileCycle()
        settingsStore.save(normalized)
        registry.update(settings: normalized)
        refreshVisibleProviders()
    }

    func refreshAll() {
        refreshVisibleProviders()
    }

    func setPanelVisible(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        refreshVisibleProviders()
    }

    func refreshVisibleProviders() {
        cancelInactiveRefreshes()
        activeProviderIDs.forEach(refresh)
    }

    func refresh(_ providerID: String) {
        guard refreshTasks[providerID] == nil,
              activeProviderIDs.contains(providerID),
              let provider = registry.providers.first(where: { $0.id == providerID }) else { return }

        isRefreshing = true
        let language = settings.language
        let refreshToken = UUID()
        refreshTokens[providerID] = refreshToken
        refreshTasks[providerID] = Task { [weak self] in
            defer {
                if let self, self.refreshTokens[providerID] == refreshToken {
                    self.refreshTasks[providerID] = nil
                    self.refreshTokens[providerID] = nil
                    self.isRefreshing = !self.refreshTasks.isEmpty
                }
            }

            let snapshot: MetricSnapshot
            do {
                snapshot = try await provider.load(language: language)
            } catch {
                guard !Task.isCancelled else { return }
                snapshot = Self.failureSnapshot(for: provider.id, error: error, language: language)
            }

            guard !Task.isCancelled else { return }
            guard let self, self.refreshTokens[providerID] == refreshToken else { return }
            withAnimation(Motion.update) {
                self.snapshots[provider.id] = snapshot
                self.reconcileCycle()
            }
            if let rate = snapshot.liveRate {
                var history = self.rateHistory[provider.id] ?? []
                history.append(rate)
                if history.count > Self.historyCapacity { history.removeFirst(history.count - Self.historyCapacity) }
                self.rateHistory[provider.id] = history
            }
            self.lastRefresh = Date()
        }
    }

    func snapshot(for id: String) -> MetricSnapshot? { snapshots[id] }

    func advanceCycle() {
        guard selectedMetric == .cycle else { return }
        let available = availableMetricIDs
        guard !available.isEmpty else {
            cycleMetricID = nil
            return
        }
        withAnimation(Motion.update) {
            if let current = cycleMetricID, let index = available.firstIndex(of: current) {
                cycleMetricID = available[(index + 1) % available.count]
            } else {
                cycleMetricID = available[0]
            }
        }
    }

    private var availableMetricIDs: [String] {
        providerIDs.filter { snapshots[$0]?.state == .ready }
    }

    private func reconcileCycle() {
        guard selectedMetric == .cycle else { return }
        if !availableMetricIDs.contains(cycleMetricID ?? "") {
            cycleMetricID = availableMetricIDs.first
        }
    }

    private func cancelInactiveRefreshes() {
        let activeIDs = Set(activeProviderIDs)
        let inactiveIDs = refreshTasks.keys.filter { !activeIDs.contains($0) }
        for providerID in inactiveIDs {
            refreshTasks[providerID]?.cancel()
            refreshTasks[providerID] = nil
            refreshTokens[providerID] = nil
        }
        isRefreshing = !refreshTasks.isEmpty
    }

    nonisolated private static func failureSnapshot(for id: String, error: Error, language: AppLanguage) -> MetricSnapshot {
        let isNotConfigured: Bool
        if let providerError = error as? ProviderError {
            if case .notConfigured = providerError { isNotConfigured = true } else { isNotConfigured = false }
        } else {
            isNotConfigured = false
        }
        let configured = !isNotConfigured
        let state: MetricState = configured ? .failed : .unavailable
        return MetricSnapshot(
            id: id,
            value: "—",
            subtitle: L10n.text(configured ? .error : .unavailable, language),
            rows: [MetricRow(label: L10n.text(.status, language), value: error.localizedDescription)],
            detailSections: [MetricDetailSection(id: "status", title: L10n.text(.status, language), rows: [MetricRow(label: L10n.text(.status, language), value: error.localizedDescription)])],
            detailStyle: .standard,
            accent: configured ? .warning : .neutral,
            state: state,
            progress: nil,
            updatedAt: nil,
            errorMessage: error.localizedDescription
        )
    }
}
