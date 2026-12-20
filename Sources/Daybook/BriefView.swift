#if os(macOS)
import AppKit
import DaybookCore
import SwiftUI
import WebKit

/// The morning brief the scheduled Claude task writes each day. Daybook shows a
/// new one once, as a sheet, the next time it comes to the front.
enum Brief {
    static var file: URL { DailySummary.folder.appending(path: "brief.html") }

    static var exists: Bool { FileManager.default.fileExists(atPath: file.path()) }

    /// True when today's brief was written after the last one shown.
    static var isUnseen: Bool {
        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
        guard let written = values?.contentModificationDate, Calendar.current.isDateInToday(written) else { return false }
        let seen = UserDefaults.standard.object(forKey: "briefSeenAt") as? Date ?? .distantPast
        return seen < written
    }

    static func markSeen() { UserDefaults.standard.set(Date.now, forKey: "briefSeenAt") }

    /// A saved brief: the scheduled tasks keep a copy of each page in briefs/,
    /// as brief-2026-11-28.html (morning) or week-2026-11-23.html (week ahead).
    struct Past: Hashable, Identifiable {
        let file: URL
        let day: Date
        let weekly: Bool
        var id: URL { file }
        var label: String {
            let date = day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            return weekly ? "Week ahead \u{00B7} \(date)" : date
        }
    }

    /// Deletes saved pages older than 30 days (BriefArchive), to keep the folder
    /// from growing forever. Runs each time a brief is posted.
    static func prune(now: Date = .now) {
        let folder = DailySummary.folder.appending(path: "briefs")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path())) ?? []
        for name in BriefArchive.expired(names, now: now) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    /// Every saved brief, newest first.
    static var past: [Past] {
        let folder = DailySummary.folder.appending(path: "briefs")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        return files.compactMap { file -> Past? in
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "html", let match = name.wholeMatch(of: /(brief|week)-(\d{4}-\d{2}-\d{2})/),
                  let day = parser.date(from: String(match.2)) else { return nil }
            return Past(file: file, day: day, weekly: match.1 == "week")
        }
        .sorted { ($0.day, $0.weekly ? 1 : 0) > ($1.day, $1.weekly ? 1 : 0) }
    }
}

struct BriefSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let past = Brief.past
    /// The page showing: the latest (brief.html) to start with, or a past one.
    @State private var file = Brief.exists ? Brief.file : (Brief.past.first?.file ?? Brief.file)

    var body: some View {
        VStack(spacing: 0) {
            BriefWebView(file: file)
            Divider()
            HStack {
                Picker("Brief", selection: $file) {
                    if Brief.exists { Text("Latest").tag(Brief.file) }
                    if !past.isEmpty {
                        Divider()
                        ForEach(past) { Text($0.label).tag($0.file) }
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Past briefs")
                Button("Open in Browser") { NSWorkspace.shared.open(file) }
                Spacer()
                Button("Got It") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 820, height: 760)
        .onAppear { Brief.markSeen() }
    }
}

/// The brief is a self-contained HTML page, so it renders as-is. Links in it open
/// in the browser rather than inside the sheet.
struct BriefWebView: NSViewRepresentable {
    let file: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        view.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard view.url?.standardizedFileURL != file.standardizedFileURL else { return }
        view.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            NSWorkspace.shared.open(url)
            return .cancel
        }
    }
}
#endif
