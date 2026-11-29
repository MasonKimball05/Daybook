import CloudKit
import CryptoKit
import Foundation

/// What the Mac and iPhone share through iCloud (CloudKit's private database):
/// the same things as the hidden Daybook list in Reminders, one record each.
/// A record holds its `DaybookMarker` and body, so everything that reads the
/// Reminders list reads these the same way.
public enum CloudRecord {
    public static let container = "iCloud.com.masonkimball.Daybook"
    public static let zone = "Daybook"
    public static let type = "Entry"

    /// The record for a marker: one per brief, page, done mark and event
    /// priority, and a single sleep and work record. Nil for markers that stay
    /// in Reminders (Canvas tasks, and old "ready" reminders).
    /// Event identifiers can hold any character, so they're hashed.
    public static func name(for marker: DaybookMarker) -> String? {
        switch marker {
        case .brief(let date): "brief-\(date)"
        case .briefPage(let date): "brief-page-\(date)"
        case .sleep: "sleep"
        case .work: "work"
        case .done(let eventID): "done-\(hash(eventID))"
        case .priority(let eventID, _): "priority-\(hash(eventID))"
        case .ready, .canvas: nil
        }
    }

    /// A short, unchanging stand-in for an identifier.
    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// What kind of record, readable by CloudKit (for alerts on new briefs); the
    /// marker and body are end-to-end encrypted when Advanced Data Protection is on.
    static func kind(_ marker: DaybookMarker) -> String {
        switch marker {
        case .brief: "brief"
        case .briefPage: "briefPage"
        case .sleep: "sleep"
        case .work: "work"
        case .done: "done"
        case .priority: "priority"
        case .ready: "ready"
        case .canvas: "canvas"
        }
    }

    public static func record(_ marker: DaybookMarker, body: String, in zone: CKRecordZone.ID) -> CKRecord? {
        guard let name = name(for: marker) else { return nil }
        let record = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zone))
        record["kind"] = kind(marker)
        record.encryptedValues["marker"] = marker.url.absoluteString
        record.encryptedValues["body"] = body
        return record
    }

    /// A record's marker and body, or nil for one Daybook doesn't recognize.
    public static func read(_ record: CKRecord) -> (marker: DaybookMarker, body: String)? {
        guard record.recordType == type,
              let text = record.encryptedValues["marker"] as? String,
              let marker = DaybookMarker(URL(string: text)) else { return nil }
        return (marker, record.encryptedValues["body"] as? String ?? "")
    }

    /// Entries from Reminders and iCloud together: iCloud's copy wins where both
    /// have one; anything only in one is kept. (While both are written, an older
    /// app that only knows Reminders still gets through.)
    public static func merge<Entry>(reminders: [Entry], cloud: [Entry], marker: (Entry) -> DaybookMarker) -> [Entry] {
        let inCloud = Set(cloud.compactMap { name(for: marker($0)) })
        return cloud + reminders.filter { entry in name(for: marker(entry)).map { !inCloud.contains($0) } ?? true }
    }
}
