import SwiftUI

@MainActor private final class StatisticsStore: ObservableObject {
    @Published private(set) var stats: ListeningStats?
    @Published private(set) var finished = 0
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    let api: APIClient
    private var generation = UUID()
    init(api: APIClient) { self.api = api }
    func load() async {
        let request = UUID(); generation = request; loading = true; error = nil; stats = nil; finished = 0
        defer { if generation == request { loading = false } }
        do {
            let owner = try await api.currentAccount()
            async let response = api.listeningStats()
            async let currentUser = api.me()
            let (stats, user) = try await (response, currentUser)
            guard request == generation, try await api.currentAccount() == owner else { return }
            self.stats = stats
            finished = user.mediaProgress.filter { $0.isFinished == true }.count
        } catch { if request == generation { self.error = ConnectionStore.recovery(for: error) } }
    }
}

struct StatisticsView: View {
    @StateObject private var store: StatisticsStore
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.sizeCategory) private var sizeCategory
    init(api: APIClient) { _store = StateObject(wrappedValue: StatisticsStore(api: api)) }
    private func minutes(_ seconds: Double) -> String {
        let formatter = NumberFormatter(); formatter.numberStyle = .decimal; formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: (seconds / 60).rounded())) ?? "0"
    }
    private var recentDays: [(date: String, time: Double)] {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"; formatter.locale = Locale(identifier: "en_US_POSIX")
        let today = Calendar.current.startOfDay(for: Date())
        return (0..<7).reversed().compactMap { offset in
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = formatter.string(from: date)
            return (key, store.stats?.days[key] ?? 0)
        }
    }
    /// The fixed date column would truncate at accessibility text sizes, so the bar moves below the date there.
    @ViewBuilder private func dayRow(_ day: (date: String, time: Double)) -> some View {
        let bar = GeometryReader { geometry in
            RoundedRectangle(cornerRadius: 4).fill(ShelfStyle.accent)
                .frame(width: geometry.size.width * min(max(day.time / max(recentDays.map(\.time).max() ?? 0, 1), 0), 1))
        }.frame(height: 10).accessibilityHidden(true)
        let date = Text(day.date).font(.caption.monospacedDigit())
        let total = Text(minutes(day.time)).font(.caption.monospacedDigit())
        if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: 6) { HStack { date; Spacer(); total }; bar }
        } else {
            HStack { date.frame(width: 90, alignment: .leading); bar; total.frame(minWidth: 32, alignment: .trailing) }
        }
    }
    var body: some View {
        ShelfList {
            if store.loading { ProgressView(l10n("Opening your statistics…")) }
            if let error = store.error { RecoveryCard(message: error) { Task { await store.load() } } }
            if let stats = store.stats {
                NavigationLink(destination: YearReviewView(api: store.api)) { Label(l10n("Year in review"), systemImage: "calendar") }
                Section(header: Text(l10n("Your listening")).foregroundColor(ShelfStyle.secondaryText)) {
                    Text(l10n("{0} minutes listened", minutes(stats.totalTime))).font(.title2.bold())
                    Text(l10n("{0} days listened", stats.days.count))
                    Text(l10n(store.finished == 1 ? "{0} title finished" : "{0} titles finished", store.finished))
                }
                Section(header: Text(l10n("Listening minutes this week")).foregroundColor(ShelfStyle.secondaryText)) {
                    ForEach(recentDays, id: \.date) { day in
                        dayRow(day).accessibilityElement(children: .ignore).accessibilityLabel(l10n("{0}, {1} minutes listened", day.date, minutes(day.time)))
                    }
                }
                Section(header: Text(l10n("Recent sessions")).foregroundColor(ShelfStyle.secondaryText)) {
                    if stats.recentSessions.isEmpty { Text(l10n("No listening sessions yet.")).foregroundColor(ShelfStyle.secondaryText) }
                    ForEach(stats.recentSessions) { session in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(session.mediaMetadata?.title ?? l10n("Unavailable title")).font(.headline)
                            if let author = session.mediaMetadata?.authorName, !author.isEmpty { Text(author).foregroundColor(ShelfStyle.secondaryText) }
                            Text(l10n("{0} minutes listened", minutes(session.timeListening))).font(.caption)
                            Text(Date(timeIntervalSince1970: session.updatedAt / 1000), style: .date).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                        }.padding(.vertical, 6)
                    }
                }
            }
        }.listStyle(InsetGroupedListStyle()).givesTabsRoom().navigationTitle(l10n("Statistics")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Refresh")) { Task { await store.load() } }.disabled(store.loading) } }
            .onAppear { Task { await store.load() } }
    }
}
