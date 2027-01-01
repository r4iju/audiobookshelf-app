import Foundation
import Combine
import Network
import UIKit

// The session uses the serial main queue so UIKit completion follows durable file publication.
// Temporary download files must move before the download callback returns.
@MainActor private final class DownloadDelegate: NSObject {
    weak var owner: NativeDownloads?
    var stagingDirectory = NativeDownloads.directory
    private var staged: [Int: URL] = [:]
    private var failures: [Int: Error] = [:]
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            let target = stagingDirectory.appendingPathComponent("staging-" + UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: target)
            staged[downloadTask.taskIdentifier] = target
        } catch { failures[downloadTask.taskIdentifier] = error }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let file = staged.removeValue(forKey: task.taskIdentifier)
        let failure = failures.removeValue(forKey: task.taskIdentifier) ?? error
        owner?.completed(task: task, file: file, error: failure)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        owner?.progress(task: downloadTask, received: totalBytesWritten, expected: totalBytesExpectedToWrite)
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = NativeDownloadAppDelegate.backgroundCompletion
        NativeDownloadAppDelegate.backgroundCompletion = nil
        // The app is suspended once this returns, so a book's next files have to be on their way first.
        Task { await owner?.startWaiting(); completion?() }
    }
}

#if compiler(>=6.0)
extension DownloadDelegate: @preconcurrency URLSessionDownloadDelegate {}
#else
extension DownloadDelegate: URLSessionDownloadDelegate {}
#endif

final class NativeDownloadAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var backgroundCompletion: (() -> Void)?
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        Self.backgroundCompletion = completionHandler
    }
}

/// How far running transfers are. The network reports this many times a second, so it is published separately from the
/// store, and at most four times a second: only a view that shows progress redraws, not every screen that lists downloads.
@MainActor final class DownloadTransfers: ObservableObject {
    struct Part: Equatable { let received: Int64; let expected: Int64? }
    @Published private(set) var parts: [String: Part] = [:]
    private var latest: [String: Part] = [:]
    private var publishing = false

    fileprivate func record(_ key: String, _ part: Part) {
        latest[key] = part
        guard !publishing else { return }
        publishing = true
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            publishing = false
            if parts != latest { parts = latest }
        }
    }
    fileprivate func remove(_ key: String) {
        latest[key] = nil
        if parts[key] != nil { parts[key] = nil }
    }
}

@MainActor final class NativeDownloads: ObservableObject {
    private enum Failure: LocalizedError {
        case invalidContent
        var errorDescription: String? { NativeStrings.current("The server returned unsupported content. Check the server and retry the download.") }
    }
    enum State: String, Codable { case queued, ready, failed, cancelled }
    struct Entry: Codable, Identifiable {
        let id: String
        let account: AccountIdentity
        var media: ListeningMedia
        let tracks: [AudioTrack]
        let chapters: [Chapter]
        var ebook: EbookFile?
        var readingProgress: MediaProgress? = nil
        var supplementaryID: String? = nil
        var cellularConsent: Bool? = nil
        var networkPolicy: String? = nil
        var parts: Range<Int> { 0..<(tracks.count + (ebook == nil ? 0 : 1)) }
        /// Every audio part is saved, even if the ebook part is still queued or failed.
        var audioAvailable: Bool { !tracks.isEmpty && tracks.indices.allSatisfy(finished.contains) }
        var ebookAvailable: Bool { ebook != nil && finished.contains(tracks.count) }
        let serverPosition: Double
        let serverUpdatedAt: Double
        var generation: String
        var finished: [Int]
        var state: State
        var error: String?
    }
    /// A title, episode or supplementary file the user can ask to download.
    struct Request: Hashable { let itemID: String; let episodeID: String?; let supplementaryID: String? }
    private struct PendingRequest: Hashable { let account: AccountIdentity?; let request: Request }
    enum Connection { case any, cellular, none }
    struct Transfer: Equatable {
        enum Activity: Equatable { case downloading, queued, waitingForWiFi, waitingForConnection }
        let activity: Activity
        /// Nil while a file of unknown size is arriving.
        let fraction: Double?
        let received: Int64
        /// Nil unless the server listed the size of every file.
        let total: Int64?
    }
    private struct Manifest: Codable { let version: Int; let entries: [Entry]; var adopted: [String]? }
    nonisolated static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("NativeDownloads", isDirectory: true)
    }
    nonisolated static let sessionID = "com.forkzed.audiobookshelf.native.preview.downloads"
    @Published private(set) var entries: [Entry] = []
    /// Ids of entries carried over from the legacy migration, kept after the user removes them so
    /// a later import never adds them again. Written in the same manifest write as the entries.
    private(set) var adoptedIDs: Set<String> = []
    @Published private(set) var error: String?
    /// Requests still being checked with the server, before they have an entry.
    @Published private var pending: Set<PendingRequest> = []
    var preparing: Set<Request> { Set(pending.filter { $0.account == account }.map(\.request)) }
    /// Sends the id of an entry whose cover was just saved.
    let coverSaved = PassthroughSubject<String, Never>()
    @Published var connection = Connection.any
    private var connectionKnown = false
    let transfers = DownloadTransfers()
    private let pathMonitor = NWPathMonitor()
    private var coverAttempts: Set<String> = []
    @Published var presented = false
    private var networkObserver: NSObjectProtocol?
    let api: APIClient
    private let delegate = DownloadDelegate()
    private var session: URLSession!
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var pumping = false
    private var recovered = false
    private var writable = true
    private var policyBlocked = false
    /// Where this store keeps its manifest and files; `directory` unless injected.
    let root: URL
    private var manifest: URL { root.appendingPathComponent("manifest.json") }
    init(api: APIClient, directory: URL = NativeDownloads.directory, configuration: URLSessionConfiguration = .background(withIdentifier: NativeDownloads.sessionID)) {
        self.api = api
        root = directory
        delegate.stagingDirectory = directory
        networkObserver = NotificationCenter.default.addObserver(forName: AppleNetworkPolicy.changed, object: nil, queue: .main) { [weak self] note in
            guard note.object as? String == AppleNetworkPolicy.downloadsKey else { return }
            Task { @MainActor in self?.applyCellularPolicy() }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connection: Connection = path.status != .satisfied ? .none : path.usesInterfaceType(.cellular) ? .cellular : .any
            Task { @MainActor in
                guard let self, !self.connectionKnown || self.connection != connection else { return }
                self.connectionKnown = true
                if self.connection != connection { self.connection = connection }
                if connection != .none { self.refresh() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "loft.downloads.connection"))
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var directory = root
            var resource = URLResourceValues(); resource.isExcludedFromBackup = true
            try directory.setResourceValues(resource)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
            if FileManager.default.fileExists(atPath: manifest.path) {
                let saved = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest))
                guard saved.version == 1, Set(saved.entries.map(\.id)).count == saved.entries.count,
                      saved.entries.allSatisfy({ entry in
                          UUID(uuidString: entry.id) != nil && UUID(uuidString: entry.generation) != nil && !entry.parts.isEmpty &&
                          entry.media.duration.isFinite && entry.media.duration >= 0 &&
                          Set(entry.finished).count == entry.finished.count && entry.finished.allSatisfy(entry.parts.contains) &&
                          (entry.state != .ready || entry.finished.count == entry.parts.count)
                      }) else { throw ListeningJournal.Failure.invalidData }
                entries = saved.entries
                adoptedIDs = Set(saved.adopted ?? [])
                var recovered = entries
                for index in recovered.indices {
                    let valid = recovered[index].finished.filter { part in
                        let file = localFile(recovered[index], part)
                        return ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
                    }
                    if valid.count != recovered[index].finished.count {
                        recovered[index].finished = valid; recovered[index].state = .failed
                        recovered[index].error = NativeStrings.current("A downloaded file is missing. Retry to restore it; existing files are retained.")
                    }
                }
                let policy = AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey).rawValue
                for index in recovered.indices where recovered[index].state == .queued && recovered[index].networkPolicy != policy {
                    recovered[index].generation = UUID().uuidString
                    recovered[index].cellularConsent = nil
                    recovered[index].networkPolicy = policy
                }
                if recovered.map(\.finished) != entries.map(\.finished) || recovered.map(\.generation) != entries.map(\.generation) { try save(recovered) }
            }
            for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where file.lastPathComponent.hasPrefix("staging-") {
                try? FileManager.default.removeItem(at: file)
            }
        } catch { self.error = NativeStrings.current("Downloads could not be restored: {0}", error.localizedDescription); writable = false }
        api.progressResetCommitted = { [weak self] account, item, episodeID in
            guard let self, let epoch = item.progressGenerations?[episodeID ?? ""] ?? item.progressGeneration else { return }
            var next = self.entries
            for index in next.indices where next[index].account == account && next[index].media.libraryItemID == item.id && next[index].media.episodeID == episodeID {
                let media = next[index].media
                next[index].media = ListeningMedia(itemID: media.libraryItemID, episodeID: media.episodeID, title: media.title, author: media.author, mediaType: media.mediaType, duration: media.duration, startTime: media.startTime, progressGeneration: epoch)
            }
            try self.save(next)
        }
        let config = configuration
        config.sessionSendsLaunchEvents = true; config.isDiscretionary = false
        config.allowsCellularAccess = true; config.httpMaximumConnectionsPerHost = 2
        delegate.owner = self
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: OperationQueue.main)
        session.getAllTasks { [weak self] existing in
            Task { @MainActor in
                guard let self else { return }
                guard self.writable else { existing.forEach { $0.cancel() }; return }
                var changedEntries = Set<String>()
                var candidates: [(String, URLSessionDownloadTask)] = []
                for task in existing {
                    guard let task = task as? URLSessionDownloadTask, task.state != .completed, task.state != .canceling, let key = task.taskDescription, let (entry, index) = self.part(for: key), !self.entries[entry].finished.contains(index) else { task.cancel(); continue }
                    if task.originalRequest?.allowsCellularAccess != self.allowsCellular(self.entries[entry]) {
                        task.cancel()
                        changedEntries.insert(self.entries[entry].id)
                    }
                    candidates.append((key, task))
                }
                if !changedEntries.isEmpty {
                    self.policyBlocked = true
                    for (key, task) in candidates where changedEntries.contains(String(key.split(separator: ":")[0])) { task.cancel() }
                    do {
                        var next = self.entries
                        for index in next.indices where changedEntries.contains(next[index].id) { next[index].generation = UUID().uuidString }
                        try self.save(next)
                        self.policyBlocked = false
                    } catch {
                        existing.forEach { $0.cancel() }
                        self.error = NativeStrings.current("Downloads could not restore network permissions: {0}", error.localizedDescription)
                        return
                    }
                }
                for (key, task) in candidates where !changedEntries.contains(String(key.split(separator: ":")[0])) { self.tasks[key] = task }
                self.recovered = true
                self.refresh()
            }
        }
    }
    var account: AccountIdentity? {
        guard let credentials = api.credentials, let id = credentials.userID else { return nil }
        return try? AccountIdentity(server: credentials.server, userID: id)
    }
    deinit { pathMonitor.cancel() }
    var visible: [Entry] { entries.filter { $0.account == account } }
    func entry(for request: Request) -> Entry? {
        visible.first { $0.media.libraryItemID == request.itemID && $0.media.episodeID == request.episodeID && $0.supplementaryID == request.supplementaryID }
    }
    private func applyCellularPolicy() {
        policyBlocked = true
        for task in tasks.values { task.cancel() }
        do {
            var next = entries
            for index in next.indices where next[index].state == .queued { next[index].generation = UUID().uuidString; next[index].cellularConsent = nil; next[index].networkPolicy = AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey).rawValue }
            try save(next)
            policyBlocked = false
            refresh()
        } catch { self.error = error.localizedDescription }
    }
    /// Weighted by file size when the server listed every size, else every file counts the same: a weight that changes
    /// as sizes become known would move the bar backwards.
    func transfer(for entry: Entry) -> Transfer {
        let finished = Set(entry.finished)
        var total: Int64 = 0, received: Int64 = 0, shares = 0.0, sized = true, measurable = true, active = false
        for index in entry.parts {
            if finished.contains(index) {
                let size = savedSize(entry, index)
                total += size; received += size; shares += 1
            } else if let part = transfers.parts[key(entry, index)] {
                active = true
                received += part.received
                if let size = part.expected ?? listedSize(entry, index) { total += size; shares += min(1, Double(part.received) / Double(size)) }
                else { measurable = false }
            } else { total += listedSize(entry, index) ?? 0 }
            if listedSize(entry, index) == nil { sized = false }
        }
        let activity: Transfer.Activity = connection == .none ? .waitingForConnection
            : connection == .cellular && !allowsCellular(entry) ? .waitingForWiFi
            : active ? .downloading : .queued
        return Transfer(activity: activity, fraction: !measurable ? nil : sized ? min(1, Double(received) / Double(max(total, 1))) : shares / Double(entry.parts.count),
                        received: received, total: sized ? total : nil)
    }
    /// The size of the files of `entry` that are on this device.
    func size(of entry: Entry) -> Int64 { entry.finished.reduce(0) { $0 + savedSize(entry, $1) } }
    private func savedSize(_ entry: Entry, _ index: Int) -> Int64 {
        Int64((try? localFile(entry, index).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    private func listedSize(_ entry: Entry, _ index: Int) -> Int64? {
        Self.plausible(index < entry.tracks.count ? entry.tracks[index].metadata?.size : entry.ebook?.metadata?.size)
    }
    /// The upper bound keeps a nonsense size from a server from overflowing the total.
    private static func plausible(_ size: Int64?) -> Int64? { size.flatMap { $0 > 0 && $0 < 1 << 40 ? $0 : nil } }
    func refresh() { Task { await pump() } }
    fileprivate func startWaiting() async {
        // A launch in the background may still be finding its running transfers. Bounded, as the system limits this time.
        for _ in 0..<100 where pumping || !recovered { try? await Task.sleep(nanoseconds: 50_000_000) }
        var started = false
        Task { await pump(); started = true }
        for _ in 0..<100 where !started || pumping { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
    private func save(_ values: [Entry], adopted: Set<String>? = nil) throws {
        guard writable else { throw ListeningJournal.Failure.invalidData }
        let ids = adopted ?? adoptedIDs
        try JSONEncoder().encode(Manifest(version: 1, entries: values, adopted: ids.isEmpty ? nil : ids.sorted())).write(to: manifest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        entries = values
        adoptedIDs = ids
    }
    func enqueue(item: LibraryItem, episode: Episode?, supplementaryID: String? = nil) async {
        let request = PendingRequest(account: account, request: Request(itemID: item.id, episodeID: episode?.id, supplementaryID: supplementaryID))
        guard pending.insert(request).inserted else { return }
        defer { pending.remove(request) }
        error = nil
        do {
            let identity = try await api.currentAccount()
            let policy = AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey)
            let consent = await AppleNetworkPolicy.request(AppleNetworkPolicy.downloadsKey, title: NativeStrings.current("this download"))
            guard account == identity, policy == AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey) else { throw CancellationError() }
            let user = try await api.me()
            guard account == identity else { throw CancellationError() }
            guard user.permissions.download == true else { throw APIError.http(403) }
            let detail = try await api.item(id: item.id)
            guard account == identity else { throw CancellationError() }
            let selected = episode.flatMap { old in detail.media.episodes?.first { $0.id == old.id } } ?? episode
            let attachment = supplementaryID.flatMap { id in detail.supplementaryEbooks.first { $0.ino == id }?.ebook }
            guard supplementaryID == nil || attachment != nil else { throw APIError.http(404) }
            let tracks = supplementaryID == nil ? (selected.map { $0.audioTrack.map { [$0] } ?? [] } ?? detail.media.tracks ?? []) : []
            let ebook = supplementaryID == nil ? (selected == nil ? detail.media.ebookFile : nil) : attachment
            let progress = supplementaryID == nil ? user.mediaProgress.first { $0.libraryItemId == item.id && $0.episodeId == episode?.id } : nil
            let epoch = detail.progressGenerations?[episode?.id ?? ""] ?? detail.progressGeneration
            guard !tracks.isEmpty || ebook != nil else { throw APIError.noAudio }
            guard tracks.allSatisfy({ $0.duration.isFinite && $0.duration > 0 && $0.startOffset.isFinite && $0.startOffset >= 0 }) else { throw APIError.noAudio }
            for track in tracks { _ = try downloadURL(track, account: identity, itemID: item.id) }
            if let index = entries.firstIndex(where: { $0.account == identity && $0.media.libraryItemID == item.id && $0.media.episodeID == episode?.id && $0.supplementaryID == supplementaryID }) {
                if entries[index].media.progressGeneration != epoch {
                    var next = entries
                    let media = next[index].media
                    next[index].media = ListeningMedia(itemID: media.libraryItemID, episodeID: media.episodeID, title: media.title, author: media.author, mediaType: media.mediaType, duration: media.duration, startTime: media.startTime, progressGeneration: epoch)
                    try save(next)
                }
                if entries[index].ebook == nil, let ebook {
                    _ = try downloadURL(path: "/api/items/" + item.id + "/file/" + ebook.ino, account: identity, itemID: item.id)
                    var next = entries
                    let oldGeneration = next[index].generation
                    policyBlocked = true
                    for (key, task) in tasks where key.hasPrefix(next[index].id + ":" + oldGeneration + ":") { task.cancel() }
                    next[index].ebook = ebook; next[index].generation = UUID().uuidString
                    next[index].readingProgress = progress
                    next[index].state = .queued; next[index].error = nil; next[index].cellularConsent = policy == .ask ? consent : nil; next[index].networkPolicy = policy.rawValue
                    try save(next)
                    policyBlocked = false
                    refresh()
                }
                if entries[index].state != .ready {
                    var next = entries
                    let oldGeneration = next[index].generation
                    policyBlocked = true
                    for (key, task) in tasks where key.hasPrefix(next[index].id + ":" + oldGeneration + ":") { task.cancel() }
                    next[index].generation = UUID().uuidString
                    next[index].state = .queued; next[index].error = nil
                    next[index].cellularConsent = policy == .ask ? consent : nil; next[index].networkPolicy = policy.rawValue
                    try save(next)
                    policyBlocked = false
                    refresh()
                }
                return
            }
            if let ebook { _ = try downloadURL(path: "/api/items/" + item.id + "/file/" + ebook.ino, account: identity, itemID: item.id) }
            let duration = tracks.map { $0.startOffset + $0.duration }.max() ?? 0
            let media = ListeningMedia(itemID: item.id, episodeID: episode?.id, title: attachment?.metadata?.filename ?? selected?.title ?? item.title, author: item.author, mediaType: item.mediaType, duration: duration, startTime: progress?.currentTime ?? 0, progressGeneration: epoch)
            let entry = Entry(id: UUID().uuidString, account: identity, media: media, tracks: tracks, chapters: supplementaryID == nil ? (selected?.chapters ?? detail.media.chapters ?? []) : [], ebook: ebook, readingProgress: progress, supplementaryID: supplementaryID, cellularConsent: policy == .ask ? consent : nil, networkPolicy: policy.rawValue, serverPosition: progress?.currentTime ?? 0, serverUpdatedAt: progress?.lastUpdate ?? 0, generation: UUID().uuidString, finished: [], state: .queued, error: nil)
            try FileManager.default.createDirectory(at: root.appendingPathComponent(entry.id), withIntermediateDirectories: true)
            try save(entries + [entry])
            refresh()
        } catch { self.error = error.localizedDescription }
    }
    private func downloadURL(_ track: AudioTrack, account: AccountIdentity, itemID: String) throws -> URL {
        return try downloadURL(path: track.contentUrl, account: account, itemID: itemID)
    }
    private func downloadURL(path: String, account: AccountIdentity, itemID: String) throws -> URL {
        let prefix = "/api/items/" + itemID + "/file/"
        guard path.hasPrefix(prefix), !path.contains("?"), !path.contains("#") else { throw APIError.unsafeMediaURL }
        let fileID = String(path.dropFirst(prefix.count))
        guard !fileID.isEmpty, !fileID.contains("/"), !fileID.contains("..") else { throw APIError.unsafeMediaURL }
        return try ServerAddress(account.server).url(path: path + "/download")
    }
    private func localFile(_ entry: Entry, _ index: Int) -> URL {
        if index == entry.tracks.count, let ebook = entry.ebook {
            let ext = ebook.format.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let safe = !ext.isEmpty && ext.count <= 10 && ext.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) ? ext : "ebook"
            return root.appendingPathComponent(entry.id).appendingPathComponent("ebook." + safe)
        }
        let track = entry.tracks[index]
        let known: [String: String] = ["audio/wav": "wav", "audio/x-wav": "wav", "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/aac": "aac", "audio/flac": "flac", "audio/ogg": "ogg"]
        let raw = track.metadata?.ext ?? track.metadata?.filename.map { URL(fileURLWithPath: $0).pathExtension } ?? known[track.mimeType ?? ""] ?? "m4b"
        let ext = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let safe = !ext.isEmpty && ext.count <= 10 && ext.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) ? ext : "m4b"
        return root.appendingPathComponent(entry.id).appendingPathComponent("audio-\(index)." + safe)
    }
    private func key(_ entry: Entry, _ index: Int) -> String { entry.id + ":" + entry.generation + ":" + String(index) }
    private func part(for key: String) -> (Int, Int)? {
        let parts = key.split(separator: ":")
        guard parts.count == 3, let index = Int(parts[2]), let entry = entries.firstIndex(where: { $0.id == parts[0] && $0.generation == parts[1] }), entries[entry].parts.contains(index), entries[entry].state == .queued else { return nil }
        return (entry, index)
    }
    private func allowsCellular(_ entry: Entry) -> Bool {
        switch AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey) {
        case .always: return true
        case .never: return false
        case .ask: return entry.cellularConsent == true
        }
    }
    private func pump() async {
        guard recovered, !pumping, writable, !policyBlocked else { return }
        pumping = true; defer { pumping = false }
        do {
            guard let identity = account else { return }
            saveMissingCovers(of: visible)
            guard tasks.count < 2, entries.contains(where: { entry in
                guard entry.account == identity, entry.state == .queued else { return false }
                return Set(entry.parts).subtracting(entry.finished).contains { tasks[key(entry, $0)] == nil }
            }) else { return }
            let token = try await api.validToken()
            guard identity == account, !policyBlocked else { return }
            for entry in entries where entry.account == identity && entry.state == .queued {
                for index in entry.parts where !entry.finished.contains(index) {
                    let key = key(entry, index)
                    guard tasks[key] == nil else { continue }
                    if tasks.count >= 2 { return }
                    let path = index < entry.tracks.count ? entry.tracks[index].contentUrl : "/api/items/" + entry.media.libraryItemID + "/file/" + entry.ebook!.ino
                    var request = URLRequest(url: try downloadURL(path: path, account: identity, itemID: entry.media.libraryItemID))
                    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                    request.allowsCellularAccess = allowsCellular(entry)
                    let task = session.downloadTask(with: request); task.taskDescription = key
                    tasks[key] = task; task.resume()
                }
            }
        } catch { self.error = NativeStrings.current("Downloads are waiting: {0}", error.localizedDescription) }
    }
    fileprivate func progress(task: URLSessionDownloadTask, received: Int64, expected: Int64) {
        guard let key = task.taskDescription, let (entry, index) = part(for: key) else { return }
        transfers.record(key, .init(received: received, expected: Self.plausible(expected) ?? listedSize(entries[entry], index)))
    }
    fileprivate func completed(task: URLSessionTask, file: URL?, error: Error?) {
        defer { if let file { try? FileManager.default.removeItem(at: file) }; refresh() }
        guard let key = task.taskDescription else { return }
        tasks.removeValue(forKey: key)
        transfers.remove(key)
        guard let (entry, index) = part(for: key) else { return }
        do {
            if let error { throw error }
            guard let response = task.response as? HTTPURLResponse, response.statusCode == 200, let file else { throw APIError.http((task.response as? HTTPURLResponse)?.statusCode ?? 0) }
            let type = response.mimeType?.lowercased() ?? ""
            let ebook = index == entries[entry].tracks.count && entries[entry].ebook != nil
            let valid = ebook ? ["application/pdf", "application/epub+zip", "application/zip", "application/vnd.amazon.ebook", "application/vnd.amazon.mobi8-ebook", "application/x-mobipocket-ebook", "application/vnd.comicbook+zip", "application/vnd.comicbook-rar", "application/x-cbz", "application/x-cbr", "application/x-rar-compressed"].contains(type) : type.hasPrefix("audio/") || type == "video/mp4"
            guard valid || type == "application/octet-stream" else { throw Failure.invalidContent }
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            // Without a Content-Length, as behind a streaming proxy, the size the server listed for the file is the
            // only way to tell a body that ended early from a complete one.
            let listed = ebook ? entries[entry].ebook?.metadata?.size : entries[entry].tracks[index].metadata?.size
            guard size > 0, response.expectedContentLength < 0 || response.expectedContentLength == size,
                  response.expectedContentLength >= 0 || listed.map({ $0 <= 0 || $0 == Int64(size) }) ?? true else { throw ListeningJournal.Failure.invalidData }
            let target = localFile(entries[entry], index)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: file, to: target)
            var next = entries
            if !next[entry].finished.contains(index) { next[entry].finished.append(index) }
            if next[entry].finished.count == next[entry].parts.count { next[entry].state = .ready }
            try save(next)
        } catch {
            var next = entries; next[entry].state = .failed
            next[entry].error = Self.outOfSpace(error) ? NativeStrings.current("There is not enough storage on this device for this download. Free up space, then retry.") : error.localizedDescription
            do { try save(next) } catch {
                // Without this the part stays queued and the refresh below starts the same transfer again. The
                // manifest still says queued, so the next launch tries once more.
                entries = next
                self.error = Self.outOfSpace(error) ? next[entry].error : error.localizedDescription
            }
            for (key, other) in tasks where key.hasPrefix(next[entry].id + ":") { other.cancel() }
        }
    }
    private static func outOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)): return true
        default: return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(outOfSpace) ?? false
        }
    }
    func cancel(_ entry: Entry) {
        do {
            var next = entries
            guard let index = next.firstIndex(where: { $0.id == entry.id && $0.account == account }) else { return }
            let old = next[index].generation; next[index].generation = UUID().uuidString; next[index].state = .cancelled
            try save(next)
            for (key, task) in tasks where key.hasPrefix(entry.id + ":" + old + ":") { task.cancel() }
        } catch { self.error = error.localizedDescription }
    }
    /// Stops a download the user no longer wants. Files already saved stay for a retry; without any, no entry is left behind.
    func stop(_ entry: Entry, player: ApplePlayback) async {
        // The last file may have been saved since the button was tapped.
        guard let current = entries.first(where: { $0.id == entry.id }), current.state == .queued else { return }
        if current.finished.isEmpty { await remove(entry, player: player) } else { cancel(entry) }
    }
    func retry(_ entry: Entry) async {
        error = nil
        let identity = account
        let policy = AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey)
        let consent = await AppleNetworkPolicy.request(AppleNetworkPolicy.downloadsKey, title: NativeStrings.current("this download"))
        guard identity == account, policy == AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey) else { return }
        let wasBlocked = policyBlocked
        do {
            var next = entries
            guard let index = next.firstIndex(where: { $0.id == entry.id && $0.account == account }) else { return }
            let oldGeneration = next[index].generation
            policyBlocked = true
            for (key, task) in tasks where key.hasPrefix(entry.id + ":" + oldGeneration + ":") { task.cancel() }
            next[index].generation = UUID().uuidString; next[index].state = .queued; next[index].error = nil; next[index].cellularConsent = policy == .ask ? consent : nil; next[index].networkPolicy = policy.rawValue
            try save(next); policyBlocked = false; refresh()
        } catch { policyBlocked = wasBlocked; self.error = error.localizedDescription }
    }
    func remove(_ entry: Entry, player: ApplePlayback) async {
        do {
            guard entry.account == account else { throw APIError.signInRequired }
            if player.offlineID == entry.id { try await player.stop() }
            cancel(entry)
            guard entries.first(where: { $0.id == entry.id })?.state != .queued else { return }
            try save(entries.filter { $0.id != entry.id })
            try FileManager.default.removeItem(at: root.appendingPathComponent(entry.id))
        } catch { self.error = error.localizedDescription }
    }
    private func coverFile(_ entry: Entry) -> URL { root.appendingPathComponent(entry.id).appendingPathComponent("cover") }
    /// The cover saved with `entry`, fetched and saved first if it is missing.
    func cover(for entry: Entry) async -> Data? {
        if let saved = try? Data(contentsOf: coverFile(entry)) { return saved }
        return try? await fetchCover(for: entry)
    }
    private func fetchCover(for entry: Entry) async throws -> Data? {
        guard entry.account == account else { return nil }
        let data = try await api.coverData(itemID: entry.media.libraryItemID, authorization: api.authorizationRevision)
        guard await ArtworkImage.decode(data, maximumPixelDimension: 64) != nil else { return nil }
        do {
            // Fails, as it should, if the download was removed meanwhile.
            try data.write(to: coverFile(entry), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            coverSaved.send(entry.id)
        } catch { coverAttempts.remove(entry.id) }
        return data
    }
    /// Covers must be here before the device goes offline, also for downloads made before covers were saved.
    private func saveMissingCovers(of entries: [Entry]) {
        guard connectionKnown else { return }
        let missing = entries.filter { coverAttempts.insert($0.id).inserted && !FileManager.default.fileExists(atPath: coverFile($0).path) }
        guard !missing.isEmpty else { return }
        Task {
            for entry in missing {
                guard connection != .cellular || allowsCellular(entry) else { coverAttempts.remove(entry.id); continue }
                do { _ = try await fetchCover(for: entry) }
                catch APIError.http(404) { /* This title has no cover. */ }
                catch { coverAttempts.remove(entry.id) }
            }
        }
    }
    /// Where part `part` of `entry` lives once finished; adoption places migrated files here.
    func adoptionFile(_ entry: Entry, part: Int) -> URL { localFile(entry, part) }

    /// Adds or updates entries carried over from the legacy migration in one manifest write. An
    /// update applies only if its `previous` entry is still unchanged; a new entry only if no
    /// entry has its id or stands for the same account, item, episode and supplementary file.
    /// Every finished part must already be in place. The entries' ids join `adoptedIDs` in the
    /// same write.
    func publishAdopted(_ changes: [(entry: Entry, previous: Entry?)]) throws {
        guard writable else { throw ListeningJournal.Failure.invalidData }
        var next = entries
        for (entry, previous) in changes {
            guard UUID(uuidString: entry.id) != nil, UUID(uuidString: entry.generation) != nil, !entry.parts.isEmpty,
                  entry.media.duration.isFinite, entry.media.duration >= 0,
                  Set(entry.finished).count == entry.finished.count, entry.finished.allSatisfy(entry.parts.contains),
                  entry.state != .queued, entry.state != .ready || entry.finished.count == entry.parts.count,
                  entry.finished.allSatisfy({ ((try? localFile(entry, $0).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 })
            else { throw ListeningJournal.Failure.invalidData }
            if let previous {
                guard entry.id == previous.id, let index = next.firstIndex(where: { $0.id == previous.id }),
                      next[index].generation == previous.generation, next[index].state == previous.state, next[index].finished == previous.finished
                else { throw CancellationError() }
                next[index] = entry
            } else {
                guard !next.contains(where: { $0.id == entry.id || ($0.account == entry.account && $0.media.libraryItemID == entry.media.libraryItemID && $0.media.episodeID == entry.media.episodeID && $0.supplementaryID == entry.supplementaryID) })
                else { throw CancellationError() }
                next.append(entry)
            }
        }
        try save(next, adopted: adoptedIDs.union(changes.map(\.entry.id)))
    }

    func ebookURL(_ entry: Entry) throws -> URL {
        guard entry.account == account, entry.ebookAvailable else { throw APIError.signInRequired }
        let file = localFile(entry, entry.tracks.count)
        guard FileManager.default.fileExists(atPath: file.path) else { throw ListeningJournal.Failure.invalidData }
        return file
    }
    func audio(_ entry: Entry, progress: MediaProgress? = nil) throws -> OfflineAudio {
        guard entry.account == account, entry.audioAvailable else { throw APIError.signInRequired }
        saveMissingCovers(of: [entry])
        let files = entry.tracks.indices.map { localFile(entry, $0) }
        guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { throw ListeningJournal.Failure.invalidData }
        let latest = progress.flatMap { value in
            value.libraryItemId == entry.media.libraryItemID && value.episodeId == entry.media.episodeID && (value.lastUpdate ?? 0) >= entry.serverUpdatedAt ? value : nil
        }
        return OfflineAudio(id: entry.id, account: entry.account, media: entry.media, files: files, tracks: entry.tracks, chapters: entry.chapters, serverPosition: latest?.currentTime ?? entry.serverPosition, serverUpdatedAt: latest?.lastUpdate ?? entry.serverUpdatedAt, cover: coverFile(entry))
    }
}
