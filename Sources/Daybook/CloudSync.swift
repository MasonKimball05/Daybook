import CloudKit
import DaybookCore
import Foundation

/// Daybook's records in iCloud (CloudKit's private database, in its own zone):
/// briefs, sleep, coding work, done marks and event priorities, shared between
/// the Mac and the iPhone. It asks only for what changed since last time and
/// keeps a copy on disk, so a reload costs one small request, and the last copy
/// still shows when iCloud can't be reached.
///
/// For now Reminders is written too (see CalendarStore), so an older app on the
/// other device keeps working while both move over.
actor CloudSync {
    /// One record, as CalendarStore reads it.
    struct Entry: Codable, Sendable {
        let marker: String // DaybookMarker's URL
        let body: String
        /// Changes with every save, so a brief posted again counts as new.
        let version: String
    }

    /// Nil where iCloud isn't set up: a build without the iCloud entitlement (the
    /// Swift package's own build, tests) would crash on first use of CloudKit.
    static let shared: CloudSync? = Bundle.main.bundleURL.pathExtension == "app" ? CloudSync() : nil

    private let container = CKContainer(identifier: CloudRecord.container)
    private var database: CKDatabase { container.privateCloudDatabase }
    private let zone = CKRecordZone.ID(zoneName: CloudRecord.zone)
    private let file = DailySummary.folder.appending(path: "cloud.json")

    /// What's on disk: every record by name, and how far the copy goes.
    private struct Saved: Codable {
        var records: [String: Entry] = [:]
        var token: Data?
    }
    private var saved = Saved()
    private var loadedFromDisk = false
    private var zoneReady = UserDefaults.standard.bool(forKey: "cloudZoneReady")
    /// Why the last request failed, if it did, kept for `--check-sync` (which
    /// runs as its own copy of the app).
    private(set) var lastProblem: String? {
        get { UserDefaults.standard.string(forKey: "cloudLastProblem") }
        set { UserDefaults.standard.set(newValue.map { "\(Date.now.formatted()): \($0)" }, forKey: "cloudLastProblem") }
    }

    // MARK: Reading

    /// Every record, after catching up with iCloud. Nil when there's no iCloud
    /// account (or it's restricted); the last copy when iCloud can't be reached.
    func entries() async -> [Entry]? {
        load()
        guard await accountReady() else { return nil }
        do {
            try await catchUp()
        } catch let error as CKError where error.code == .changeTokenExpired {
            saved = Saved() // start over
            try? await catchUp()
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            saved = Saved()
            zoneReady = false
            try? await ensureZone()
        } catch {
            lastProblem = error.localizedDescription
        }
        store()
        return Array(saved.records.values)
    }

    /// `entries()`, but giving up after `seconds`: the calendar shouldn't wait on
    /// iCloud (no account on a simulator, a bad connection). The fetch carries on
    /// and its results show at the next reload; until then, the last copy.
    nonisolated func entries(within seconds: Double) async -> [Entry]? {
        let first = FirstAnswer<[Entry]?>()
        Task { first.give(await self.entries()) }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            first.give(await self.lastCopy())
        }
        return await first.value
    }

    private func lastCopy() -> [Entry]? {
        load()
        return saved.records.isEmpty ? nil : Array(saved.records.values)
    }

    private func catchUp() async throws {
        try await ensureZone()
        var more = true
        while more {
            let token = saved.token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
            let changes = try await database.recordZoneChanges(inZoneWith: zone, since: token)
            for (id, result) in changes.modificationResultsByID {
                guard case .success(let modification) = result,
                      let found = CloudRecord.read(modification.record) else { continue }
                saved.records[id.recordName] = Entry(marker: found.marker.url.absoluteString, body: found.body,
                                                     version: Self.version(modification.record))
            }
            for deletion in changes.deletions {
                saved.records[deletion.recordID.recordName] = nil
            }
            saved.token = try? NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
            more = changes.moreComing
        }
    }

    // MARK: Writing

    /// Saves the record for `marker` (replacing what's there). False if it didn't
    /// reach iCloud.
    @discardableResult
    func save(_ marker: DaybookMarker, body: String) async -> Bool {
        load()
        guard await accountReady(), let record = CloudRecord.record(marker, body: body, in: zone) else { return false }
        do {
            try await ensureZone()
            let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
            switch result.saveResults[record.recordID] {
            case .failure(let error)?: lastProblem = "saving \(record.recordID.recordName): \(error)"; return false
            case nil: return false
            case .success: break
            }
            guard case .success(let saved)? = result.saveResults[record.recordID] else { return false }
            self.saved.records[record.recordID.recordName] = Entry(marker: marker.url.absoluteString, body: body,
                                                                   version: Self.version(saved))
            lastProblem = nil
            store()
            return true
        } catch {
            lastProblem = "saving \(record.recordID.recordName): \(error)"
            return false
        }
    }

    /// Copies entries that are only in Reminders (from before iCloud, or from an
    /// app that doesn't use it yet) into iCloud, in batches. Ones already there
    /// are left alone.
    func copyIn(_ entries: [(marker: DaybookMarker, body: String)]) async {
        load()
        // One per record: the same entry can be in both Daybook lists (iCloud and Samford).
        var seen = Set<String>()
        let missing = entries.filter { entry in
            guard let name = CloudRecord.name(for: entry.marker), saved.records[name] == nil else { return false }
            return seen.insert(name).inserted
        }
        guard !missing.isEmpty, await accountReady() else { return }
        let records = missing.compactMap { CloudRecord.record($0.marker, body: $0.body, in: zone) }
        do {
            try await ensureZone()
            for start in stride(from: 0, to: records.count, by: 300) {
                let batch = Array(records[start..<min(start + 300, records.count)])
                // .ifServerRecordUnchanged: never overwrite a newer copy from the other device.
                let result = try await database.modifyRecords(saving: batch, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
                for (id, outcome) in result.saveResults {
                    guard case .success(let record) = outcome, let found = CloudRecord.read(record) else { continue }
                    saved.records[id.recordName] = Entry(marker: found.marker.url.absoluteString, body: found.body, version: Self.version(record))
                }
            }
            store()
        } catch {
            lastProblem = "copying from Reminders: \(error)"
        }
    }

    /// Deletes the records whose marker matches.
    func delete(where matches: @Sendable (DaybookMarker) -> Bool) async {
        load()
        let names = saved.records.compactMap { name, entry in
            DaybookMarker(URL(string: entry.marker)).map(matches) == true ? name : nil
        }
        guard !names.isEmpty, await accountReady() else { return }
        let ids = names.map { CKRecord.ID(recordName: $0, zoneID: zone) }
        do {
            let result = try await database.modifyRecords(saving: [], deleting: ids)
            for (id, outcome) in result.deleteResults {
                if case .success = outcome { saved.records[id.recordName] = nil }
                // Already gone counts as deleted.
                if case .failure(let error as CKError) = outcome, error.code == .unknownItem { saved.records[id.recordName] = nil }
            }
            store()
        } catch {
            lastProblem = error.localizedDescription
        }
    }

    // MARK: Push

    /// Asks iCloud to tell this device when anything changes: a silent push that
    /// wakes Daybook to fetch it (on the iPhone, it then announces a new brief
    /// itself; see BriefNotifier). Saving it again just replaces it, so this runs
    /// at every launch. One subscription per iCloud account, shared by the devices.
    func subscribe() async {
        guard await accountReady() else { return }
        let changes = CKDatabaseSubscription(subscriptionID: "daybook-changes")
        let silent = CKSubscription.NotificationInfo()
        silent.shouldSendContentAvailable = true
        changes.notificationInfo = silent
        do {
            try await ensureZone()
            let result = try await database.modifySubscriptions(saving: [changes], deleting: [])
            let outcome = result.saveResults["daybook-changes"]
            if case .failure(let error)? = outcome { lastProblem = "subscribing: \(error)" }
            // For --check-sync.
            UserDefaults.standard.set(outcome.map { if case .success = $0 { "ok" } else { "failed" } } ?? "no answer",
                                      forKey: "cloudSubscription")
        } catch {
            lastProblem = "subscribing: \(error)"
            UserDefaults.standard.set("failed", forKey: "cloudSubscription")
        }
    }

    /// Forgets the copy on disk and that the zone exists, for a run against the
    /// other database (development vs production): the change token and zone are
    /// that database's. The next normal run fetches everything again.
    func resetForOtherDatabase() {
        saved = Saved()
        loadedFromDisk = true
        zoneReady = false
        UserDefaults.standard.set(false, forKey: "cloudZoneReady")
        store()
    }

    // MARK: Plumbing

    private func accountReady() async -> Bool {
        do {
            let status = try await container.accountStatus()
            if status != .available { lastProblem = "iCloud account status: \(status.rawValue)" }
            return status == .available
        } catch {
            lastProblem = error.localizedDescription
            return false
        }
    }

    /// Daybook's zone, made the first time.
    private func ensureZone() async throws {
        guard !zoneReady else { return }
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: [])
        zoneReady = true
        UserDefaults.standard.set(true, forKey: "cloudZoneReady")
    }

    private static func version(_ record: CKRecord) -> String {
        record.recordChangeTag ?? record.modificationDate.map { "\($0.timeIntervalSince1970)" } ?? UUID().uuidString
    }

    private func load() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        if let data = try? Data(contentsOf: file), let found = try? JSONDecoder().decode(Saved.self, from: data) { saved = found }
    }

    private func store() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

/// Whichever of several tasks answers first; later answers are dropped.
private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Value??
    private var waiting: CheckedContinuation<Value, Never>?

    func give(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        guard answer == nil else { return }
        answer = .some(value)
        waiting?.resume(returning: value)
        waiting = nil
    }

    var value: Value {
        get async {
            await withCheckedContinuation { continuation in
                lock.lock()
                defer { lock.unlock() }
                if let answer, let value = answer { continuation.resume(returning: value) } else { waiting = continuation }
            }
        }
    }
}
