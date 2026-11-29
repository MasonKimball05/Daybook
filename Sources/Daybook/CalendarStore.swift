import CoreGraphics
import CryptoKit
import DaybookCore
@preconcurrency import EventKit
import Foundation
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
import WidgetKit
#endif

/// Everything Daybook knows, read from EventKit: every calendar the device syncs
/// (iCloud, Samford's Exchange, subscribed feeds like Gradtrack, Job Tracker and
/// Parliament) and the reminders that back the task list. Shared by the Mac and
/// iPhone apps; iCloud keeps the two in step.
@MainActor
@Observable
final class CalendarStore {
    struct CalendarInfo: Identifiable, Hashable {
        let id: String
        let title: String
        let color: String
        let account: String
    }

    enum Access { case unknown, granted, denied }

    /// The hidden Reminders list Daybook keeps its own things in, as completed
    /// reminders that iCloud syncs: done marks for calendar events (which have no
    /// "done" of their own, and school or subscribed calendars can't be written to)
    /// and the morning brief for the iPhone. See DaybookMarker.
    static let doneListName = "Daybook"

    private(set) var eventAccess = Access.unknown
    private(set) var reminderAccess = Access.unknown
    private(set) var calendars: [CalendarInfo] = []
    private(set) var events: [AgendaItem] = []
    /// The first read from EventKit is in. Until then an empty list means "not
    /// loaded yet", not "nothing scheduled".
    private(set) var loaded = false
    /// The dates the last load read events for. A month or week moved to outside
    /// them shows a spinner until the reload it started comes back.
    private(set) var loadedRange: (start: Date, end: Date)?

    /// Whether `events` holds everything between these dates yet.
    func hasEvents(from start: Date, to end: Date) -> Bool {
        guard loaded else { return false }
        guard eventAccess == .granted else { return true }
        guard let loadedRange else { return false }
        return loadedRange.start <= start && end <= loadedRange.end
    }
    private(set) var tasks: [TaskItem] = []
    /// Tasks completed today, so they can be seen (crossed out) and undone.
    private(set) var completedToday: [TaskItem] = []
    /// AgendaItem ids marked done.
    private(set) var doneEventIDs: Set<String> = []
    /// Canvas assignments whose task is checked off (by assignment number): the
    /// feed's calendar item for one counts as done too.
    private(set) var canvasDone: Set<String> = []
    /// Each Canvas assignment's task, by assignment number.
    @ObservationIgnored private var canvasTaskIDs: [String: String] = [:]
    /// Emails waiting on a reply (Mac only: read from followups.json, which the
    /// morning export writes).
    private(set) var waiting: [FollowUps.Waiting] = []
    /// Coding work: commits and GitHub activity, gathered on the Mac (see
    /// WorkCollector) and shared with the iPhone through the Daybook list.
    private(set) var work: Work.Snapshot? {
        didSet { workSessions = work?.sessions ?? [] }
    }
    /// Time in Eclipse (the browser) by Space and site, from the browsing.json it
    /// writes in Daybook's folder (Mac only).
    private(set) var browsing: Browsing?
    /// Nights of sleep, from Apple Health: read on the iPhone (SleepReader) and
    /// shared through the Daybook list, so the Mac has them too.
    private(set) var sleepNights: [Sleep.Night] = []
    /// What happened the last time the iPhone read Health, for the Time tab.
    var sleepStatus: String?

    /// Subscriptions found in billing emails (Mac only; see BillReader).
    private(set) var bills: Bills.Snapshot?

    /// Your corrections to subscriptions, by merchant (saved on this Mac).
    static var billOverrides: [String: Bills.Override] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "billOverrides") else { return [:] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode([String: Bills.Override].self, from: data)) ?? [:]
        }
        set {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            UserDefaults.standard.set(try? encoder.encode(newValue), forKey: "billOverrides")
        }
    }

    /// Saves your amount, cadence and renewal date for a subscription, and
    /// rewrites bills.json / bills.md so the brief sees them too.
    func editBill(_ merchant: String, amount: Double?, cadence: Bills.Cadence?, nextRenewal: Date?) {
        var overrides = Self.billOverrides
        overrides[merchant] = Bills.Override(amount: amount, cadence: cadence, nextRenewal: nextRenewal)
        Self.billOverrides = overrides
        if let saved = Bills.Snapshot.read() {
            let updated = saved.applying(overrides)
            try? updated.write()
            bills = updated
        }
    }

    /// The merchant behind a renewal in the countdowns ("bill-Spotify@…"), or nil.
    func billMerchant(_ item: AgendaItem) -> String? {
        guard item.id.hasPrefix("bill-"), let at = item.id.lastIndex(of: "@") else { return nil }
        return String(item.id[item.id.index(item.id.startIndex, offsetBy: 5)..<at])
    }

    /// Cancelled, or not a subscription: stop tracking a merchant, now and after
    /// future scans (they skip it), and offer to undo.
    func ignoreBill(_ merchant: String) {
        var ignored = Set(UserDefaults.standard.stringArray(forKey: "ignoredBills") ?? [])
        ignored.insert(merchant)
        UserDefaults.standard.set(Array(ignored), forKey: "ignoredBills")
        guard let bills else { return }
        let removed = bills.subscriptions.filter { $0.merchant == merchant }
        let updated = Bills.Snapshot(gathered: bills.gathered, subscriptions: bills.subscriptions.filter { $0.merchant != merchant })
        try? updated.write()
        self.bills = updated
        offerUndo("Stopped tracking \(merchant)") { [weak self] in
            guard let self, let current = self.bills else { return }
            var ignored = Set(UserDefaults.standard.stringArray(forKey: "ignoredBills") ?? [])
            ignored.remove(merchant)
            UserDefaults.standard.set(Array(ignored), forKey: "ignoredBills")
            let restored = Bills.Snapshot(gathered: current.gathered, subscriptions: current.subscriptions + removed)
            try? restored.write()
            self.bills = restored
        }
    }

    /// Renewals in the next two weeks, as all-day items for the countdowns.
    var renewals: [AgendaItem] {
        let soon = Date.now.addingTimeInterval(14 * 86_400)
        return (bills?.subscriptions ?? []).compactMap { sub in
            guard let next = sub.nextRenewal, next < soon else { return nil }
            let day = Calendar.current.startOfDay(for: next)
            let title = sub.merchant + " renews" + (sub.amount.map { " \u{00B7} \(Bills.dollars($0))" } ?? "")
            return AgendaItem(id: "bill-\(sub.merchant)@\(Int(day.timeIntervalSince1970))", title: title, start: day,
                              end: day.addingTimeInterval(86_400), isAllDay: true, calendar: "Subscription renewals", color: "#8E5BD7")
        }
    }

    /// The sessions worked out from `work`, kept so views don't redo it.
    private(set) var workSessions: [Work.Session] = []

    /// A day's coding sessions and GitHub activity (none on the iPhone).
    func coding(on date: Date) -> (sessions: [Work.Session], activities: [Work.Activity]) {
        let calendar = Calendar.current
        let sessions = workSessions.filter { calendar.isDate($0.start, inSameDayAs: date) || calendar.isDate($0.end, inSameDayAs: date) }
        let activities = (work?.activities ?? []).filter { $0.kind != .push && calendar.isDate($0.date, inSameDayAs: date) }
        return (sessions, activities.sorted { $0.date < $1.date })
    }
    /// Priorities set on events in Daybook, by AgendaItem id.
    private(set) var eventPriorities: [String: Priority] = [:]
    /// Morning briefs posted by the scheduled task (the last two weeks), newest first.
    private(set) var briefs: [PostedBrief] = []
    var brief: PostedBrief? { briefs.first }

    struct PostedBrief: Identifiable, Hashable {
        let date: String // "2026-10-07"
        let markdown: String
        /// The drawn page the Mac shows, when the Mac sent it too (iPhone).
        var html: String? = nil
        /// This posting's reminder. A rerun on the same day posts a new one, so
        /// "seen" is tracked by this, not the date.
        let version: String
        var id: String { date }
    }
    private(set) var lastError: String? {
        didSet { if lastError != nil { buzz(.failed) } }
    }

    /// A haptic for what was just done here: checking off, adding, moving,
    /// deleting, undoing, or something failing. The iPhone and iPad play it (see
    /// DaybookiOSApp); only things done on this device set it, never a change
    /// synced from another, so nothing buzzes on its own.
    struct Haptic: Equatable {
        enum Kind { case done, undone, added, moved, priority, deleted, undo, failed }
        let kind: Kind
        let id = UUID()
    }
    private(set) var haptic: Haptic?
    func buzz(_ kind: Haptic.Kind) { haptic = Haptic(kind: kind) }
    /// Daybook's records in iCloud (nil in builds without iCloud).
    @ObservationIgnored private let cloud = CloudSync.shared

    var hiddenCalendars: Set<String> {
        didSet { UserDefaults.standard.set(Array(hiddenCalendars), forKey: "hiddenCalendars"); Task { await reload() } }
    }

    /// The calendars the current Focus shows, from Daybook's Focus filter (iPhone
    /// Settings ▸ Focus), or nil when there's no filter. On top of hiddenCalendars.
    nonisolated static var focusCalendars: Set<String>? {
        get { UserDefaults.standard.stringArray(forKey: "focusCalendars").map(Set.init) }
        set { UserDefaults.standard.set(newValue.map(Array.init), forKey: "focusCalendars") }
    }

    /// A range the month view needs, on top of the usual next four weeks.
    var extraRange: (start: Date, end: Date)? {
        didSet { Task { await reload() } }
    }

    /// The last change that can be taken back, shown as a banner for a few seconds.
    struct UndoAction: Identifiable {
        let id = UUID()
        let message: String
        let undo: @MainActor () -> Void
    }

    private(set) var undoAction: UndoAction?

    func offerUndo(_ message: String, _ undo: @escaping @MainActor () -> Void) {
        let action = UndoAction(message: message, undo: undo)
        undoAction = action
        Task {
            try? await Task.sleep(for: .seconds(6))
            if undoAction?.id == action.id { undoAction = nil }
        }
    }

    func performUndo() {
        let action = undoAction
        undoAction = nil
        action?.undo()
        buzz(.undo)
    }

    func dismissUndo() { undoAction = nil }

    @ObservationIgnored let store = EKEventStore()
    /// The event a save just wrote, so a later undo can find it.
    @ObservationIgnored private(set) var lastSavedEventID: String?
    /// The EventKit events behind `events`, by AgendaItem id, for the details view.
    @ObservationIgnored private var ekEvents: [String: EKEvent] = [:]
    @ObservationIgnored private var observer: NSObjectProtocol?

    init() {
        // Known at once, so the app doesn't flash "needs access" while it starts.
        eventAccess = Self.access(.event)
        reminderAccess = Self.access(.reminder)
        hiddenCalendars = Set(UserDefaults.standard.stringArray(forKey: "hiddenCalendars") ?? [])
        #if os(iOS)
        // The last nights read from Health, so the Time tab has them before Health answers.
        sleepNights = Sleep.decode(UserDefaults.standard.string(forKey: "sleepNights") ?? "[]")
        #endif
        // Another app (or iCloud) changed a calendar or reminder: refresh.
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.reload() } }
        }
    }

    // MARK: Access

    /// Picks up access granted on an earlier launch, without asking again.
    func checkAccess() async {
        eventAccess = Self.access(.event)
        reminderAccess = Self.access(.reminder)
        await reload()
    }

    private static func access(_ type: EKEntityType) -> Access {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: .granted
        case .notDetermined: .unknown
        default: .denied
        }
    }

    func requestAccess() async {
        do {
            eventAccess = try await store.requestFullAccessToEvents() ? .granted : .denied
            reminderAccess = try await store.requestFullAccessToReminders() ? .granted : .denied
        } catch {
            lastError = error.localizedDescription
        }
        await reload()
    }

    static func openPrivacySettings() {
        #if os(macOS)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars")!)
        #else
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #endif
    }

    // MARK: Loading

    /// Events from yesterday through four weeks out (plus the month on screen),
    /// open reminders, today's completed ones, and the done marks.
    /// The Refresh button: asks iCloud and the other accounts for anything new
    /// (what arrives comes in through EKEventStoreChanged, which reloads again),
    /// re-reads what's here now, and on the Mac gathers coding work again.
    func sync() async {
        store.refreshSourcesIfNecessary()
        await reload()
        #if os(macOS)
        await refreshWork()
        #endif
    }

    /// One reload at a time: calls that arrive while one runs (launch, coming back
    /// to the app, and EventKit's change notices often land together) share a
    /// single follow-up pass, so an older read never overwrites a newer one.
    func reload() async {
        if let queuedReload { return await queuedReload.value }
        let previous = currentReload
        let task = Task {
            await previous?.value
            queuedReload = nil
            await load()
        }
        queuedReload = task
        currentReload = task
        await task.value
    }

    @ObservationIgnored private var currentReload: Task<Void, Never>?
    @ObservationIgnored private var queuedReload: Task<Void, Never>?

    /// Runs EventKit's synchronous reads on a background thread. Reading two
    /// months of events across every account can take EventKit many seconds on a
    /// cold launch; on the main actor that held up the app's first frame.
    private func offMain<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { Unchecked(value: work()) }.value.value
    }

    /// EventKit objects handed back from a background read. They're safe to read
    /// from any thread; they just aren't marked Sendable.
    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    private func load() async {
        let calendar = Calendar.current
        var start = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: .now))!
        // Two months ahead, for the deadline countdowns.
        var end = calendar.date(byAdding: .day, value: Countdown.horizonDays + 1, to: start)!
        if let extra = extraRange {
            start = min(start, extra.start)
            end = max(end, extra.end)
        }

        if eventAccess == .granted {
            let hiddenCalendars = hiddenCalendars
            let focus = Self.focusCalendars
            let (all, found) = await offMain { [store, start, end] in
                let all = store.calendars(for: .event)
                let visible = all.filter { !hiddenCalendars.contains($0.calendarIdentifier) && focus?.contains($0.calendarIdentifier) != false }
                // No calendars would mean every calendar, so check first.
                let found = visible.isEmpty ? [] : store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: visible))
                return (all, found)
            }
            calendars = all.map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, color: EKConvert.hex($0.cgColor), account: $0.source?.title ?? "") }
                .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
            events = found.map(EKConvert.item)
            ekEvents = Dictionary(zip(events.map(\.id), found), uniquingKeysWith: { first, _ in first })
            loadedRange = (start, end)
        }
        var reminderEntries: [Entry]?
        if reminderAccess == .granted {
            let allLists = await offMain { [store] in store.calendars(for: .reminder) }
            let daybookLists = allLists.filter { $0.title == Self.doneListName }
            let hidden = Set(daybookLists.map(\.calendarIdentifier))
            let lists = allLists.filter { !hidden.contains($0.calendarIdentifier) }
            tasks = await fetch(store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists))
            completedToday = await fetch(store.predicateForCompletedReminders(
                withCompletionDateStarting: calendar.startOfDay(for: .now), ending: nil, calendars: lists))
            let canvas: [String: Canvas.Existing] = lists.isEmpty ? [:] : await withCheckedContinuation { continuation in
                store.fetchReminders(matching: store.predicateForReminders(in: lists)) { reminders in
                    continuation.resume(returning: Self.canvasTasks(reminders ?? []))
                }
            }
            canvasTaskIDs = canvas.mapValues(\.reminderID)
            canvasDone = Set(canvas.filter(\.value.isCompleted).keys)
            reminderEntries = await fetchEntries(in: daybookLists)
        }
        // What the other device shared: iCloud first, the Daybook list in Reminders
        // for anything only there (from an app that doesn't use iCloud yet).
        let cloudEntries = await cloud?.entries(within: 8)
        if reminderEntries != nil || cloudEntries != nil {
            let fromCloud = (cloudEntries ?? []).compactMap { entry in
                DaybookMarker(URL(string: entry.marker)).map { Entry(reminderID: "icloud:" + entry.version, marker: $0, body: entry.body) }
            }
            let entries = CloudRecord.merge(reminders: reminderEntries ?? [], cloud: fromCloud, marker: \.marker)
            // Anything only in Reminders goes into iCloud too (once; then it's there).
            if cloudEntries != nil, let reminderEntries {
                let names = Set(fromCloud.compactMap { CloudRecord.name(for: $0.marker) })
                let missing = reminderEntries.filter { CloudRecord.name(for: $0.marker).map { !names.contains($0) } ?? false }
                    .map { (marker: $0.marker, body: $0.body) }
                if !missing.isEmpty, let cloud { Task { await cloud.copyIn(missing) } }
            }
            doneEventIDs = Set(entries.compactMap { if case .done(let id) = $0.marker { id } else { nil } })
            eventPriorities = Dictionary(entries.compactMap { entry -> (String, Priority)? in
                guard case .priority(let id, let level) = entry.marker, let priority = Priority(rawValue: level) else { return nil }
                return (id, priority)
            }, uniquingKeysWith: { a, _ in a })
            if let shared = entries.first(where: { $0.marker == .sleep }) {
                // The iPhone's own reading from Health is usually fresher; a shared
                // copy only wins when it has a later night.
                sleepNights = Sleep.newer(Sleep.decode(shared.body), than: sleepNights)
            }
            #if os(iOS)
            if let shared = entries.first(where: { $0.marker == .work }), let snapshot = Work.Snapshot.decodeShared(shared.body) {
                work = snapshot
            }
            #endif
            let pages = Dictionary(entries.compactMap { entry -> (String, String)? in
                if case .briefPage(let date) = entry.marker, !entry.body.isEmpty { (date, entry.body) } else { nil }
            }, uniquingKeysWith: { a, _ in a })
            briefs = entries.compactMap { entry in
                if case .brief(let date) = entry.marker {
                    PostedBrief(date: date, markdown: entry.body, html: pages[date], version: entry.reminderID)
                } else { nil }
            }.sorted { $0.date > $1.date }
        }
        loaded = true
        exportSummary()
        #if os(macOS)
        if reminderAccess == .granted && eventAccess == .granted { await syncCanvas() }
        if work == nil { work = Work.Snapshot.read() }
        refreshBrowsing()
        bills = Bills.Snapshot.read()?.applying(Self.billOverrides)
        let dismissed = FollowUpReader.dismissed
        waiting = FollowUps.read().filter { !dismissed.contains($0.id) }
        #endif
        await AlertScheduler.reschedule(self)
        #if os(iOS)
        // Keep the home screen widget, the Live Activity and Spotlight in step with what the app shows.
        WidgetCenter.shared.reloadAllTimelines()
        await NextUp.refresh(self)
        Spotlight.index(self)
        #endif
    }

    private func fetch(_ predicate: NSPredicate) async -> [TaskItem] {
        await withCheckedContinuation { continuation in
            // EventKit calls back on its own queue; convert to plain values there.
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: (reminders ?? []).map(EKConvert.task))
            }
        }
    }

    /// One reminder from a Daybook list, reduced to what it stands for.
    struct Entry: Sendable {
        let reminderID: String
        let marker: DaybookMarker
        let body: String
    }

    /// Everything in the given Daybook lists that Daybook recognizes.
    private func fetchEntries(in lists: [EKCalendar]) async -> [Entry] {
        // An empty list of calendars would mean "every list", so check first.
        guard !lists.isEmpty else { return [] }
        // Open ones too: the "brief is ready" reminder stays open so its alert fires.
        let predicate = store.predicateForReminders(in: lists)
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: (reminders ?? []).compactMap(Self.entry))
            }
        }
    }

    nonisolated static func entry(_ reminder: EKReminder) -> Entry? {
        guard let marker = DaybookMarker(url: reminder.url, notes: reminder.notes) else { return nil }
        return Entry(reminderID: reminder.calendarItemIdentifier, marker: marker, body: BriefNote.body(reminder.notes))
    }

    // MARK: Tasks

    /// Adds a task from typed text ("submit report friday 3pm") to the default Reminders list.
    /// A date picked in the app (`due`) wins over one typed in the text.
    func addTask(_ text: String, due picked: Date? = nil, hasTime pickedHasTime: Bool = false) {
        buzz(.added)
        let parsed = QuickAdd.parse(text)
        guard !parsed.title.isEmpty, let list = store.defaultCalendarForNewReminders() else { return }
        let reminder = EKReminder(eventStore: store)
        reminder.title = parsed.title
        reminder.calendar = list
        reminder.priority = (parsed.priority ?? .none).reminderPriority
        if let picked {
            Self.setDue(picked, hasTime: pickedHasTime, on: reminder)
        } else if let due = parsed.due {
            Self.setDue(due, hasTime: parsed.hasTime, on: reminder)
        }
        save(reminder)
    }

    /// Gives a task a new date (or none). It shows on that day in the calendar views.
    func setDue(_ task: TaskItem, _ due: Date?, hasTime: Bool) {
        buzz(.moved)
        guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { return }
        Self.setDue(due, hasTime: hasTime, on: reminder)
        save(reminder)
    }

    /// Overdue tasks, all due today. Without their times: an earlier time today
    /// would leave them overdue still. Undo puts every date back.
    func moveToToday(_ tasks: [TaskItem]) {
        buzz(.moved)
        let today = Calendar.current.startOfDay(for: .now)
        var before: [(id: String, due: Date?, hasTime: Bool)] = []
        for task in tasks {
            guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { continue }
            before.append((task.id, task.due, task.dueHasTime))
            Self.setDue(today, hasTime: false, on: reminder)
            try? store.save(reminder, commit: false)
        }
        guard !before.isEmpty else { return }
        try? store.commit()
        Task { await reload() }
        offerUndo("Moved \(before.count) \(before.count == 1 ? "task" : "tasks") to today") { [weak self] in
            guard let self else { return }
            for old in before {
                guard let reminder = store.calendarItem(withIdentifier: old.id) as? EKReminder else { continue }
                Self.setDue(old.due, hasTime: old.hasTime, on: reminder)
                try? store.save(reminder, commit: false)
            }
            try? store.commit()
            Task { await self.reload() }
        }
    }

    private static func setDue(_ due: Date?, hasTime: Bool, on reminder: EKReminder) {
        // Drop the alert Daybook added for the old time; leave any others alone.
        let oldDue = reminder.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
        for alarm in reminder.alarms ?? [] where oldDue != nil && alarm.absoluteDate == oldDue {
            reminder.removeAlarm(alarm)
        }
        guard let due else {
            reminder.dueDateComponents = nil
            return
        }
        let fields: Set<Calendar.Component> = hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
        reminder.dueDateComponents = Calendar.current.dateComponents(fields, from: due)
        // A timed task also gets an alert at that time, like Reminders would add.
        if hasTime { reminder.addAlarm(EKAlarm(absoluteDate: due)) }
    }

    func setPriority(_ task: TaskItem, _ priority: Priority) {
        buzz(.priority)
        guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { return }
        reminder.priority = priority.reminderPriority
        save(reminder)
    }

    // MARK: Canvas

    /// Tasks made from Canvas assignments, by assignment number.
    nonisolated static func canvasTasks(_ reminders: [EKReminder]) -> [String: Canvas.Existing] {
        var found: [String: Canvas.Existing] = [:]
        for reminder in reminders {
            guard case .canvas(let id) = DaybookMarker(url: nil, notes: reminder.notes) else { continue }
            let due = reminder.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
            found[id] = Canvas.Existing(reminderID: reminder.calendarItemIdentifier, title: reminder.title ?? "",
                                        due: due, isCompleted: reminder.isCompleted)
        }
        return found
    }


    #if os(macOS)
    @ObservationIgnored private var syncingCanvas = false

    /// Canvas assignments (from the subscribed feed) as tasks: new ones added to
    /// the school list, open ones kept in step with the feed. Only the Mac does
    /// this, so the Mac and iPhone never both add the same one; iCloud brings
    /// the tasks to the phone.
    func syncCanvas() async {
        guard !syncingCanvas else { return }
        syncingCanvas = true
        defer { syncingCanvas = false }
        let calendar = Calendar.current
        // Half a year back as well as ahead: past assignments only fill in the course
        // list for sift (Canvas.changes never makes tasks for them).
        let start = calendar.date(byAdding: .day, value: -180, to: calendar.startOfDay(for: .now))!
        let end = calendar.date(byAdding: .day, value: 360, to: start)!
        // Every calendar, so hiding the Canvas calendar in Daybook doesn't stop this.
        let assignments = await offMain { [store] in store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil)) }
            .filter { $0.calendarItemExternalIdentifier?.hasPrefix("event-assignment-") == true }
            .map(EKConvert.item)
            .compactMap(Canvas.assignment)
        guard !assignments.isEmpty else { return }
        try? Canvas.writeCourses(Canvas.courses(assignments))

        let hidden = Set(doneLists().map(\.calendarIdentifier))
        let lists = store.calendars(for: .reminder).filter { !hidden.contains($0.calendarIdentifier) }
        guard !lists.isEmpty else { return }
        // Tasks already made, wherever they've been moved since, found by their marker.
        let existing: [String: Canvas.Existing] = await withCheckedContinuation { continuation in
            // EventKit answers on its own queue, so the work there is a nonisolated
            // function; a closure written here would count as main-actor code and trap.
            store.fetchReminders(matching: store.predicateForReminders(in: lists)) { reminders in
                continuation.resume(returning: Self.canvasTasks(reminders ?? []))
            }
        }
        let changes = Canvas.changes(assignments: assignments, existing: existing, now: .now)
        guard !changes.isEmpty, let list = schoolList() else { return }
        for change in changes {
            let reminder: EKReminder
            let assignment: Canvas.Assignment
            switch change {
            case .create(let a):
                reminder = EKReminder(eventStore: store)
                reminder.calendar = list
                reminder.notes = DaybookMarker.canvas(assignment: a.id).url.absoluteString + "\n\nFrom Canvas."
                assignment = a
            case .update(let id, let a):
                guard let found = store.calendarItem(withIdentifier: id) as? EKReminder else { continue }
                reminder = found
                assignment = a
            }
            reminder.title = assignment.taskTitle
            reminder.url = assignment.url
            reminder.dueDateComponents = calendar.dateComponents([.year, .month, .day], from: assignment.due)
            try? store.save(reminder, commit: false)
        }
        try? store.commit()
    }

    /// The list Canvas tasks go in: one with "school" in its name (iCloud's
    /// first), else a new "School" list in iCloud.
    private func schoolList() -> EKCalendar? {
        let lists = store.calendars(for: .reminder).filter { $0.allowsContentModifications && $0.title.localizedCaseInsensitiveContains("school") }
        if let list = lists.first(where: { Self.isICloud($0.source) }) ?? lists.first { return list }
        guard let source = store.sources.first(where: { Self.isICloud($0) && !$0.calendars(for: .reminder).isEmpty })
                ?? store.defaultCalendarForNewReminders()?.source else { return nil }
        let list = EKCalendar(for: .reminder, eventStore: store)
        list.title = "School"
        list.source = source
        return (try? store.saveCalendar(list, commit: true)) == nil ? nil : list
    }
    #endif

    // MARK: Time

    /// Events between two dates, from the calendars that are showing, plus the
    /// Time Log calendar always (logged time counts even if it's hidden).
    func events(from start: Date, to end: Date) -> [AgendaItem] {
        guard eventAccess == .granted else { return [] }
        let visible = store.calendars(for: .event)
            .filter { !hiddenCalendars.contains($0.calendarIdentifier) || $0.title == TimeReport.logCalendar }
        guard !visible.isEmpty else { return [] }
        return store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: visible)).map(EKConvert.item)
    }

    /// The Sunday-to-Saturday week holding `date`.
    func timeReport(weekOf date: Date) -> TimeReport {
        let start = TimeReport.weekStart(of: date)
        let end = Calendar.current.date(byAdding: .day, value: 7, to: start)!
        #if DEBUG
        // `-demoTime` (a debug launch argument): a made-up week, for checking the
        // Time tab's layout in the Simulator, which has no calendars or Health.
        if ProcessInfo.processInfo.arguments.contains("-demoTime") { return Self.demoReport(start) }
        #endif
        return TimeReport(start: start, days: 7, events: events(from: start, to: end), snapshot: work, nights: sleepNights,
                          browsing: browsing)
    }

    #if DEBUG
    private static func demoReport(_ start: Date) -> TimeReport {
        let calendar = Calendar.current
        func at(_ day: Int, _ hour: Double) -> Date {
            calendar.date(byAdding: .day, value: day, to: start)!.addingTimeInterval(hour * 3600)
        }
        var events: [AgendaItem] = []
        var nights: [Sleep.Night] = []
        var commits: [Work.Commit] = []
        for day in 0..<7 {
            nights.append(Sleep.Night(start: at(day - 1, 23.5), end: at(day, 7.5), asleep: 7.4 * 3600))
            if (1...5).contains(day) {
                events.append(AgendaItem(id: "c\(day)", title: "Class", start: at(day, 9), end: at(day, 11.5), isAllDay: false,
                                         calendar: "Chapter Events - Mason Kimball", color: "#3478F6"))
                events.append(AgendaItem(id: "w\(day)", title: "Shift", start: at(day, 13), end: at(day, 16), isAllDay: false,
                                         calendar: "Home", color: "#34C759"))
            }
            events.append(AgendaItem(id: "l\(day)", title: "Study", start: at(day, 19), end: at(day, 20.5), isAllDay: false,
                                     calendar: TimeReport.logCalendar))
            commits += [17, 18, 21.5].map { Work.Commit(hash: "\(day)-\($0)", repo: day % 2 == 0 ? "daybook" : "sift", date: at(day, $0), message: "Demo") }
        }
        let work = Work.Snapshot(gathered: .now, commits: commits, activities: [], problems: [])
        return TimeReport(start: start, days: 7, events: events, snapshot: work, nights: nights)
    }
    #endif

    /// New nights from Health (on the iPhone): keep them, and share them with the
    /// Mac through the Daybook list when they've changed.
    func updateSleep(_ nights: [Sleep.Night]) async {
        // Another device (the iPhone, if this is the iPad) shared a later night than
        // this one's Health has yet: keep that, and don't send an older copy over it.
        if let shared = sleepNights.last?.end, let mine = nights.last?.end, shared > mine {
            sleepStatus = "\(nights.count) nights from Health here; a newer copy came from your other device."
            return
        }
        sleepNights = nights
        let json = Sleep.encode(nights)
        UserDefaults.standard.set(json, forKey: "sleepNights")
        // `--share-again` (launching from Xcode or devicectl) posts even when nothing
        // changed, to check sharing works.
        let again = ProcessInfo.processInfo.arguments.contains("--share-again")
        guard again || json != UserDefaults.standard.string(forKey: "postedSleep") else {
            sleepStatus = "\(nights.count) nights from Health, shared with the Mac."
            return
        }
        let inCloud = await cloud?.save(.sleep, body: json) ?? false
        guard let list = doneMarksList(create: true) else {
            if inCloud { UserDefaults.standard.set(json, forKey: "postedSleep") }
            sleepStatus = inCloud ? "\(nights.count) nights from Health, shared with the Mac."
                : "\(nights.count) nights from Health, but couldn\u{2019}t share them with the Mac."
            return
        }
        if await postShared(.sleep, title: "Sleep from Health", body: json, in: list) || inCloud {
            UserDefaults.standard.set(json, forKey: "postedSleep")
            sleepStatus = "\(nights.count) nights from Health, shared with the Mac."
        } else {
            sleepStatus = "\(nights.count) nights from Health; sharing with the Mac failed."
        }
    }

    /// What's been logged before, most used first, for the Log Activity sheet.
    var loggedNames: [String] {
        let since = Calendar.current.date(byAdding: .day, value: -90, to: .now)!
        let names = events(from: since, to: .now).filter { $0.calendar == TimeReport.logCalendar }.map(\.title)
        let counts = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key).prefix(8).map { $0 }
    }

    /// Logs time spent ("Study, 10 to 11 PM") as an event on the Time Log
    /// calendar in iCloud, made the first time. It shows on the calendar and
    /// counts in the weekly recap under its own name.
    @discardableResult
    func logActivity(_ title: String, from start: Date, to end: Date) -> Bool {
        buzz(.added)
        let name = title.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, end > start, let calendar = timeLogCalendar() else { return false }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = name
        event.startDate = start
        event.endDate = end
        do {
            try store.save(event, span: .thisEvent, commit: true)
            let id = event.eventIdentifier
            offerUndo("Logged \u{201C}\(name)\u{201D}") { [weak self] in if let id { self?.removeEvents([id]) } }
            Task { await reload() }
            return true
        } catch {
            lastError = "Couldn\u{2019}t log that: \(error.localizedDescription)"
            return false
        }
    }

    private func timeLogCalendar() -> EKCalendar? {
        let calendars = store.calendars(for: .event)
        if let existing = calendars.first(where: { $0.title == TimeReport.logCalendar && $0.allowsContentModifications }) {
            return existing
        }
        guard let source = store.sources.first(where: { Self.isICloud($0) && !$0.calendars(for: .event).isEmpty })
                ?? store.defaultCalendarForNewEvents?.source else { return nil }
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = TimeReport.logCalendar
        calendar.source = source
        calendar.cgColor = CGColor(srgbRed: 0.18, green: 0.62, blue: 0.56, alpha: 1) // teal, apart from coding's orange
        do {
            try store.saveCalendar(calendar, commit: true)
            return calendar
        } catch {
            lastError = "Couldn\u{2019}t make the Time Log calendar: \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: Coding work

    #if os(macOS)
    /// Gathers commits and GitHub activity again, saves them, and writes the
    /// summaries the briefs read.
    func refreshWork() async {
        refreshBrowsing()
        let snapshot = await WorkCollector.gather()
        try? snapshot.write()
        work = snapshot
        exportWork()
        await shareWork(snapshot)
    }

    /// Posts the last nine weeks of work to the Daybook list for the iPhone,
    /// when it's changed since the last post.
    private func shareWork(_ snapshot: Work.Snapshot) async {
        let trimmed = snapshot.trimmed()
        // Compare without the gathered time, which changes on every refresh.
        let digest = SHA256.hash(data: Data("\(trimmed.commits.map(\.hash))|\(trimmed.activities.map(\.id))".utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        guard let text = trimmed.encodedForSharing(),
              key != UserDefaults.standard.string(forKey: "postedWork") else { return }
        let inCloud = await cloud?.save(.work, body: text) ?? false
        var inReminders = false
        if reminderAccess == .granted, let list = doneMarksList(create: true) {
            inReminders = await postShared(.work, title: "Coding work from the Mac", body: text, in: list)
        }
        if inCloud || inReminders { UserDefaults.standard.set(key, forKey: "postedWork") }
    }

    /// Reads browsing.json again (Eclipse rewrites it every minute it's in use).
    func refreshBrowsing() {
        let read = Browsing.read()
        if read != browsing { browsing = read }
    }

    func refreshWorkIfStale() async {
        guard (work?.gathered ?? .distantPast).timeIntervalSinceNow < -600 else { return }
        await refreshWork()
    }

    /// work.md (yesterday, for the morning brief) and time.md (the last 7 days,
    /// for the Sunday preview).
    func exportWork() {
        guard let work else { return }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        // The last full Sunday-to-Saturday week (on a Sunday, the one that just ended).
        let lastWeekStart = calendar.date(byAdding: .day, value: -7, to: TimeReport.weekStart(of: today))!
        let week = timeReport(weekOf: lastWeekStart)
        let lastDay = TimeReport(start: yesterday, days: 1, events: events(from: yesterday, to: today), snapshot: work,
                                 browsing: browsing)
        let range = lastWeekStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + " \u{2013} "
            + calendar.date(byAdding: .day, value: 6, to: lastWeekStart)!.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        var problems = work.problems.map { "- \($0)" }.joined(separator: "\n")
        if !problems.isEmpty { problems = "\n## Couldn\u{2019}t include\n" + problems + "\n" }
        let folder = DailySummary.folder
        try? Data((week.markdown(title: "Where your time went: \(range)") + problems).utf8)
            .write(to: folder.appending(path: "time.md"), options: .atomic)
        try? Data((lastDay.markdown(title: "Yesterday\u{2019}s work") + problems).utf8)
            .write(to: folder.appending(path: "work.md"), options: .atomic)
    }
    #endif

    // MARK: Waiting on replies

    #if os(macOS)

    /// "Got a reply" (or followed up): stop showing it, here and in the brief.
    func dismiss(_ item: FollowUps.Waiting) {
        FollowUpReader.dismissed.insert(item.id)
        waiting.removeAll { $0.id == item.id }
    }

    /// A task to nudge them, due today, and the conversation leaves the list.
    func followUp(_ item: FollowUps.Waiting) {
        let who = item.to.first ?? "them"
        addTask("Follow up with \(who): \(item.subject) today")
        dismiss(item)
    }
    #endif

    // MARK: Task details

    enum Repeat: String, CaseIterable, Identifiable {
        case never = "Never", daily = "Every day", weekdays = "Every weekday", weekly = "Every week",
             monthly = "Every month", yearly = "Every year"
        var id: String { rawValue }
    }

    /// One of a task's own Reminders alerts.
    enum TaskAlarm: Hashable {
        case before(minutes: Int)  // before the due time (0 is "at the due time")
        case at(Date)

        var label: String {
            switch self {
            case .before(let minutes): minutes == 0 ? "At the due time" : AlertSettings.describe(minutes)
            case .at(let date): date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
            }
        }
    }

    struct TaskDraft: Equatable {
        var title = ""
        var notes = ""
        var link = ""
        var listID = ""
        var due: Date?
        var hasTime = false
        var priority = Priority.none
        var repeats = Repeat.never
        var alarms: [TaskAlarm] = []
    }

    /// Reminders lists a task can be in (not Daybook's hidden one).
    var reminderLists: [CalendarInfo] {
        let hidden = Set(doneLists().map(\.calendarIdentifier))
        return store.calendars(for: .reminder)
            .filter { $0.allowsContentModifications && !hidden.contains($0.calendarIdentifier) }
            .map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, color: EKConvert.hex($0.cgColor), account: $0.source?.title ?? "") }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    func draft(for task: TaskItem) -> TaskDraft? {
        guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { return nil }
        return TaskDraft(title: reminder.title ?? "", notes: reminder.notes ?? "", link: reminder.url?.absoluteString ?? "",
                         listID: reminder.calendar?.calendarIdentifier ?? "", due: task.due, hasTime: task.dueHasTime,
                         priority: task.priority, repeats: Self.repeatKind(reminder.recurrenceRules?.first),
                         alarms: (reminder.alarms ?? []).map { alarm in
                             alarm.absoluteDate.map(TaskAlarm.at) ?? .before(minutes: Int((-alarm.relativeOffset / 60).rounded()))
                         })
    }

    @discardableResult
    func save(_ draft: TaskDraft, for task: TaskItem) -> Bool {
        buzz(.added)
        guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { return false }
        reminder.title = draft.title.trimmingCharacters(in: .whitespaces)
        reminder.notes = draft.notes.isEmpty ? nil : draft.notes
        reminder.url = URL(string: draft.link.trimmingCharacters(in: .whitespaces)).flatMap { $0.scheme == nil ? nil : $0 }
        if let list = store.calendar(withIdentifier: draft.listID) { reminder.calendar = list }
        reminder.priority = draft.priority.reminderPriority
        // A repeating task needs a date to repeat from: today, if it had none.
        var due = draft.due
        if draft.repeats != .never && due == nil { due = Calendar.current.startOfDay(for: .now) }
        Self.setDue(due, hasTime: draft.hasTime, on: reminder)
        for rule in reminder.recurrenceRules ?? [] { reminder.removeRecurrenceRule(rule) }
        if let rule = Self.rule(draft.repeats) { reminder.addRecurrenceRule(rule) }
        Self.setAlarms(draft.alarms, due: due, hasTime: draft.hasTime, on: reminder)
        do {
            try store.save(reminder, commit: true)
            lastError = nil
            Task { await reload() }
            return true
        } catch {
            lastError = "Couldn\u{2019}t save the task: \(error.localizedDescription)"
            return false
        }
    }

    func delete(_ task: TaskItem) {
        buzz(.deleted)
        guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { return }
        let copy = draft(for: task)
        do {
            try store.remove(reminder, commit: true)
            if let copy {
                offerUndo("Deleted \u{201C}\(task.title)\u{201D}") { [weak self] in self?.restore(copy) }
            }
        } catch {
            lastError = "Couldn\u{2019}t delete the task: \(error.localizedDescription)"
        }
        Task { await reload() }
    }

    /// Replaces a task's own alerts. "Before" alerts follow the due time; on a task
    /// with a day but no time they count back from 9 AM that day (not midnight), so
    /// those are saved as exact times.
    private static func setAlarms(_ alarms: [TaskAlarm], due: Date?, hasTime: Bool, on reminder: EKReminder) {
        for alarm in reminder.alarms ?? [] { reminder.removeAlarm(alarm) }
        let hour = AlertSettings(enabled: true).allDayHour
        for alarm in Set(alarms) {
            switch alarm {
            case .at(let date):
                reminder.addAlarm(EKAlarm(absoluteDate: date))
            case .before(let minutes):
                guard let due else { continue } // nothing to count back from
                if hasTime {
                    // Relative to the due time, so it moves with the task if the date changes.
                    reminder.addAlarm(EKAlarm(relativeOffset: -Double(minutes) * 60))
                } else if let morning = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: due) {
                    reminder.addAlarm(EKAlarm(absoluteDate: morning.addingTimeInterval(-Double(minutes) * 60)))
                }
            }
        }
    }

    /// A deleted task, back as a new reminder with the same details.
    private func restore(_ draft: TaskDraft) {
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = store.calendar(withIdentifier: draft.listID) ?? store.defaultCalendarForNewReminders()
        reminder.title = draft.title
        reminder.notes = draft.notes.isEmpty ? nil : draft.notes
        reminder.url = URL(string: draft.link)
        reminder.priority = draft.priority.reminderPriority
        Self.setDue(draft.due, hasTime: draft.hasTime, on: reminder)
        if let rule = Self.rule(draft.repeats) { reminder.addRecurrenceRule(rule) }
        Self.setAlarms(draft.alarms, due: draft.due, hasTime: draft.hasTime, on: reminder)
        save(reminder)
    }

    /// Removes events Daybook just made (an undo of blocking time or a day plan).
    func removeEvents(_ identifiers: [String]) {
        buzz(.deleted)
        for id in identifiers {
            if let event = store.event(withIdentifier: id) { try? store.remove(event, span: .thisEvent, commit: true) }
        }
        Task { await reload() }
    }

    /// Puts an event back how it was before a change (an undo of a move).
    func restoreEvent(_ identifier: String, to draft: EventDraft) {
        guard let event = store.event(withIdentifier: identifier) else { return }
        event.startDate = draft.start
        event.endDate = draft.end
        event.isAllDay = draft.isAllDay
        event.title = draft.title
        try? store.save(event, span: .thisEvent, commit: true)
        Task { await reload() }
    }

    private static func rule(_ kind: Repeat) -> EKRecurrenceRule? {
        switch kind {
        case .never: nil
        case .daily: EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
        case .weekdays: EKRecurrenceRule(recurrenceWith: .weekly, interval: 1,
                                         daysOfTheWeek: [.monday, .tuesday, .wednesday, .thursday, .friday].map { EKRecurrenceDayOfWeek($0) },
                                         daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil, end: nil)
        case .weekly: EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
        case .monthly: EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
        case .yearly: EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)
        }
    }

    private static func repeatKind(_ rule: EKRecurrenceRule?) -> Repeat {
        guard let rule else { return .never }
        switch rule.frequency {
        case .daily: return .daily
        case .weekly: return (rule.daysOfTheWeek?.count ?? 0) == 5 ? .weekdays : .weekly
        case .monthly: return .monthly
        case .yearly: return .yearly
        @unknown default: return .never
        }
    }

    /// Checks a task off, or (for one completed today) un-checks it.
    func setDone(_ task: TaskItem, _ done: Bool, undoable: Bool = true) {
        buzz(done ? .done : .undone)
        guard let reminder = store.calendarItem(withIdentifier: task.id) as? EKReminder else { return }
        reminder.isCompleted = done
        save(reminder)
        if undoable {
            offerUndo(done ? "Checked off \u{201C}\(task.title)\u{201D}" : "Unchecked \u{201C}\(task.title)\u{201D}") { [weak self] in
                self?.setDone(task, !done, undoable: false)
            }
        }
    }

    // MARK: Events

    func isDone(_ item: AgendaItem) -> Bool {
        doneEventIDs.contains(item.id) || Canvas.assignmentID(item.id).map(canvasDone.contains) == true
    }

    func priority(of item: AgendaItem) -> Priority { eventPriorities[item.id] ?? .none }

    /// The next big dates, for the countdowns.
    var countdowns: [AgendaItem] {
        Countdown.upcoming((events + renewals).filter { !isDone($0) }, priorities: eventPriorities, now: .now)
    }

    /// An event's priority lives in the Daybook list, like done marks, since
    /// events have no priority of their own and many calendars are read-only.
    func setPriority(_ item: AgendaItem, _ priority: Priority) {
        buzz(.priority)
        eventPriorities[item.id] = priority == .none ? nil : priority // show it right away
        Task {
            let id = item.id
            await remove { if case .priority(let other, _) = $0 { other == id } else { false } }
            let marker = DaybookMarker.priority(eventID: id, level: priority.rawValue)
            if priority != .none { await cloud?.save(marker, body: "") }
            if priority != .none, let list = doneMarksList(create: true) {
                let mark = EKReminder(eventStore: store)
                mark.calendar = list
                mark.title = "\(priority.name) priority: \(item.title)"
                mark.url = marker.url
                mark.notes = marker.url.absoluteString
                mark.isCompleted = true
                try? store.save(mark, commit: true)
            }
            await reload()
        }
    }

    /// Marks a calendar event done (or not) with a completed reminder in the
    /// Daybook list. The event itself is never changed.
    func setDone(_ item: AgendaItem, _ done: Bool, undoable: Bool = true) {
        buzz(done ? .done : .undone)
        if undoable {
            offerUndo(done ? "Marked \u{201C}\(item.title)\u{201D} done" : "Marked \u{201C}\(item.title)\u{201D} not done") { [weak self] in
                self?.setDone(item, !done, undoable: false)
            }
        }
        // A Canvas assignment with a task: checking one checks the other.
        if let assignment = Canvas.assignmentID(item.id), let taskID = canvasTaskIDs[assignment],
           let reminder = store.calendarItem(withIdentifier: taskID) as? EKReminder {
            if done { canvasDone.insert(assignment) } else { canvasDone.remove(assignment) }
            doneEventIDs.remove(item.id)
            reminder.isCompleted = done
            save(reminder)
            let id = item.id
            if !done { Task { await remove { $0 == .done(eventID: id) } } } // an older mark would keep it done
            return
        }
        if done {
            guard !isDone(item) else { return }
            let marker = DaybookMarker.done(eventID: item.id)
            doneEventIDs.insert(item.id) // show it right away; the reload confirms
            Task { await cloud?.save(marker, body: "") }
            guard let list = doneMarksList(create: true) else { return }
            let mark = EKReminder(eventStore: store)
            mark.calendar = list
            mark.title = "\u{2713} " + item.title
            mark.url = marker.url
            mark.notes = marker.url.absoluteString // survives accounts that drop the URL
            mark.isCompleted = true
            save(mark)
        } else {
            doneEventIDs.remove(item.id)
            let id = item.id
            Task {
                await remove { $0 == .done(eventID: id) }
                await reload()
            }
        }
    }

    /// Removes the Daybook reminders whose marker matches, from every Daybook
    /// list, and the matching records in iCloud.
    private func remove(where matches: @escaping @Sendable (DaybookMarker) -> Bool) async {
        await cloud?.delete(where: matches)
        await removeReminders(where: matches)
    }

    /// Removes the Daybook reminders whose marker matches, from every Daybook list.
    private func removeReminders(where matches: (DaybookMarker) -> Bool) async {
        for entry in await fetchEntries(in: doneLists()) where matches(entry.marker) {
            if let reminder = store.calendarItem(withIdentifier: entry.reminderID) as? EKReminder {
                try? store.remove(reminder, commit: true)
            }
        }
    }

    /// Puts `body` in the one reminder for `marker` (sleep, work): edits the one
    /// there in place, rather than deleting and making a new one each time
    /// (fewer changes for iCloud to sync), and clears out any extra copies.
    @discardableResult
    private func postShared(_ marker: DaybookMarker, title: String, body: String, in list: EKCalendar) async -> Bool {
        let matching = await fetchEntries(in: doneLists()).filter { $0.marker == marker }
            .compactMap { store.calendarItem(withIdentifier: $0.reminderID) as? EKReminder }
        let reminder = matching.first { $0.calendar.calendarIdentifier == list.calendarIdentifier } ?? EKReminder(eventStore: store)
        for extra in matching where extra !== reminder { try? store.remove(extra, commit: false) }
        reminder.calendar = list
        reminder.title = title
        reminder.url = marker.url
        reminder.notes = marker.url.absoluteString + "\n\n" + body
        reminder.isCompleted = true
        do {
            try store.save(reminder, commit: false)
            try store.commit()
            return true
        } catch {
            return false
        }
    }

    // MARK: Morning brief

    /// Puts the morning brief (Markdown) in the Daybook list, where the iPhone app
    /// finds it and pops it up, with its drawn page (`html`) beside it when there
    /// is one. Replaces today's, and clears out ones over two weeks old.
    func postBrief(_ markdown: String, html: String? = nil, date: Date = .now) async -> Bool {
        let key = BriefNote.dayKey(date)
        let cutoff = BriefNote.dayKey(Calendar.current.date(byAdding: .day, value: -14, to: date)!)
        // Old ones out of iCloud (today's is replaced in place).
        await cloud?.delete { marker in
            switch marker {
            case .brief(let day), .briefPage(let day): day < cutoff
            default: false
            }
        }
        var inCloud = await cloud?.save(.brief(date: key), body: markdown.trimmingCharacters(in: .whitespacesAndNewlines)) ?? false
        if let html, !html.isEmpty {
            inCloud = await cloud?.save(.briefPage(date: key), body: BriefPage.forPhone(html)) ?? false && inCloud
        } else {
            await cloud?.delete { $0 == .briefPage(date: key) }
        }
        guard reminderAccess == .granted, let list = doneMarksList(create: true) else { return inCloud }
        await removeReminders { marker in
            switch marker {
            case .brief(let day), .briefPage(let day): day == key || day < cutoff
            case .ready: true // from an older version, which alerted through Reminders
            case .done, .priority, .canvas, .sleep, .work: false
            }
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = "Morning brief \u{00B7} " + date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        reminder.url = DaybookMarker.brief(date: key).url
        reminder.notes = BriefNote.compose(date: key, markdown: markdown)
        reminder.isCompleted = true
        do {
            try store.save(reminder, commit: true)
        } catch {
            lastError = "Couldn\u{2019}t save the brief to Reminders: \(error.localizedDescription)"
            return inCloud
        }
        // The page is extra: the phone shows the text without it.
        if let html, !html.isEmpty {
            let page = EKReminder(eventStore: store)
            page.calendar = list
            page.title = reminder.title + " (page)"
            page.url = DaybookMarker.briefPage(date: key).url
            page.notes = BriefNote.composePage(date: key, html: html)
            page.isCompleted = true
            try? store.save(page, commit: true)
        }
        return true
    }

    /// The brief has been seen: clear any "brief is ready" reminder an older version left.
    func briefSeen() {
        Task { await remove { if case .ready = $0 { true } else { false } } }
    }

    /// Every list named Daybook. There can be more than one: an older version made
    /// it in the default account, which on the Mac was Samford's Exchange.
    private func doneLists() -> [EKCalendar] {
        store.calendars(for: .reminder).filter { $0.title == Self.doneListName }
    }

    /// The Daybook list new things go in: the one in iCloud, made on first use.
    /// iCloud keeps everything on a reminder; Exchange drops its URL.
    private func doneMarksList(create: Bool) -> EKCalendar? {
        let lists = doneLists()
        if let iCloud = lists.first(where: { Self.isICloud($0.source) }) { return iCloud }
        guard create else { return lists.first }
        let iCloud = store.sources.first { Self.isICloud($0) && !$0.calendars(for: .reminder).isEmpty }
        guard let source = iCloud ?? store.defaultCalendarForNewReminders()?.source else { return lists.first }
        let list = EKCalendar(for: .reminder, eventStore: store)
        list.title = Self.doneListName
        list.source = source
        do {
            try store.saveCalendar(list, commit: true)
            return list
        } catch {
            lastError = "Couldn\u{2019}t create the Daybook list in Reminders: \(error.localizedDescription)"
            return lists.first
        }
    }

    nonisolated static func isICloud(_ source: EKSource?) -> Bool {
        source?.sourceType == .calDAV && source?.title == "iCloud"
    }

    private func save(_ reminder: EKReminder) {
        do {
            try store.save(reminder, commit: true)
            lastError = nil
        } catch {
            lastError = "Couldn\u{2019}t save to Reminders: \(error.localizedDescription)"
        }
        Task { await reload() }
    }

    // MARK: Creating and editing events

    /// The fields of an event, for the editor.
    struct EventDraft: Equatable {
        var title = ""
        var start = Date.now
        var end = Date.now.addingTimeInterval(3600)
        var isAllDay = false
        var calendarID = ""
        var location = ""
        var notes = ""
    }

    /// Calendars Daybook can write to (not subscribed feeds), for the editor's picker.
    var writableCalendars: [CalendarInfo] {
        let writable = Set(store.calendars(for: .event).filter(\.allowsContentModifications).map(\.calendarIdentifier))
        return calendars.filter { writable.contains($0.id) }
    }

    /// New events go in the calendar used last, else iCloud's default, so they
    /// sync to the iPhone and don't land in Samford's by accident.
    var defaultEventCalendarID: String? {
        let writable = writableCalendars
        if let last = UserDefaults.standard.string(forKey: "lastEventCalendar"), writable.contains(where: { $0.id == last }) { return last }
        if let fallback = store.defaultCalendarForNewEvents, Self.isICloud(fallback.source) { return fallback.calendarIdentifier }
        let iCloud = store.calendars(for: .event).first { $0.allowsContentModifications && Self.isICloud($0.source) }
        return iCloud?.calendarIdentifier ?? store.defaultCalendarForNewEvents?.calendarIdentifier
    }

    func canEdit(_ item: AgendaItem) -> Bool { ekEvents[item.id]?.calendar?.allowsContentModifications ?? false }
    func repeats(_ item: AgendaItem) -> Bool { ekEvents[item.id]?.hasRecurrenceRules ?? false }

    /// A new event starting at `start`, an hour long (or as long as `end` allows).
    func newDraft(at start: Date, until end: Date? = nil) -> EventDraft {
        EventDraft(start: start, end: min(end ?? .distantFuture, start.addingTimeInterval(3600)), calendarID: defaultEventCalendarID ?? "")
    }

    /// Blocks out time for a task: an event with its name at the start of `block`,
    /// an hour long or the whole block if that's shorter. The task itself stays open.
    func blockTime(for task: TaskItem, in block: DateInterval) {
        buzz(.added)
        var draft = newDraft(at: block.start, until: block.end)
        draft.title = task.title
        draft.notes = "Time for a task in Daybook."
        if save(draft), let id = lastSavedEventID {
            offerUndo("Blocked time for \u{201C}\(task.title)\u{201D}") { [weak self] in self?.removeEvents([id]) }
        }
    }

    /// Today's free stretches from now on, for planning the day.
    var freeToday: [DateInterval] {
        let today = Calendar.current.startOfDay(for: .now)
        return FreeTime.blocks(on: today, events: events.filter { Calendar.current.isDateInToday($0.start) || ($0.start < today && $0.end > today) })
    }

    /// Puts a day plan on the calendar: one event per task, named after it.
    @discardableResult
    func schedule(_ slots: [DayPlanner.Slot]) -> Int {
        buzz(.added)
        var saved: [String] = []
        for slot in slots {
            var draft = newDraft(at: slot.start)
            draft.title = slot.task.title
            draft.end = slot.end
            draft.notes = "Planned in Daybook."
            if save(draft), let id = lastSavedEventID { saved.append(id) }
        }
        if !saved.isEmpty {
            offerUndo("Planned \(saved.count) \(saved.count == 1 ? "task" : "tasks")") { [weak self] in self?.removeEvents(saved) }
        }
        return saved.count
    }

    /// A new event starting at the next whole hour (or on `day`, at that hour).
    func newDraft(on day: Date? = nil) -> EventDraft {
        let calendar = Calendar.current
        let nextHour = calendar.nextDate(after: .now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? .now
        var start = nextHour
        if let day, !calendar.isDateInToday(day) {
            start = calendar.date(bySettingHour: calendar.component(.hour, from: nextHour), minute: 0, second: 0, of: day) ?? day
        }
        return EventDraft(start: start, end: start.addingTimeInterval(3600), calendarID: defaultEventCalendarID ?? "")
    }

    func draft(for item: AgendaItem) -> EventDraft? {
        guard let event = ekEvents[item.id] else { return nil }
        return EventDraft(title: event.title ?? "", start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                          calendarID: event.calendar?.calendarIdentifier ?? "", location: event.location ?? "", notes: event.notes ?? "")
    }

    /// Saves a new event, or changes to `item`. For a repeating event, `futureToo`
    /// changes this and every later one; otherwise just this one.
    @discardableResult
    func save(_ draft: EventDraft, editing item: AgendaItem? = nil, futureToo: Bool = false) -> Bool {
        buzz(.added)
        let event: EKEvent
        if let item {
            guard let existing = ekEvents[item.id] else { return false }
            event = existing
        } else {
            event = EKEvent(eventStore: store)
        }
        guard let calendar = store.calendar(withIdentifier: draft.calendarID) ?? store.defaultCalendarForNewEvents else { return false }
        event.calendar = calendar
        event.title = draft.title.trimmingCharacters(in: .whitespaces)
        event.isAllDay = draft.isAllDay
        event.startDate = draft.start
        event.endDate = max(draft.end, draft.start)
        event.location = draft.location.isEmpty ? nil : draft.location
        event.notes = draft.notes.isEmpty ? nil : draft.notes
        do {
            try store.save(event, span: futureToo ? .futureEvents : .thisEvent, commit: true)
            lastSavedEventID = event.eventIdentifier
            UserDefaults.standard.set(calendar.calendarIdentifier, forKey: "lastEventCalendar")
            lastError = nil
            Task { await reload() }
            return true
        } catch {
            lastError = "Couldn\u{2019}t save the event: \(error.localizedDescription)"
            return false
        }
    }

    func delete(_ item: AgendaItem, futureToo: Bool = false) {
        buzz(.deleted)
        guard let event = ekEvents[item.id] else { return }
        // A single event can come back as a copy; a run of repeats can't.
        let copy = event.hasRecurrenceRules ? nil : draft(for: item)
        do {
            try store.remove(event, span: futureToo ? .futureEvents : .thisEvent, commit: true)
            lastError = nil
            if let copy {
                offerUndo("Deleted \u{201C}\(item.title)\u{201D}") { [weak self] in self?.save(copy) }
            }
        } catch {
            lastError = "Couldn\u{2019}t delete the event: \(error.localizedDescription)"
        }
        Task { await reload() }
    }

    /// An event from typed text ("Coffee with Sam thu 2pm"): an hour long at that
    /// time, all day on a bare date, or at the next hour with no date at all.
    /// A picked date wins over a typed one; `day` is used when there's neither.
    func addEvent(_ text: String, picked: (due: Date, hasTime: Bool)? = nil, day: Date? = nil) {
        buzz(.added)
        let parsed = QuickAdd.parse(text)
        guard !parsed.title.isEmpty else { return }
        var draft = newDraft(on: day)
        draft.title = parsed.title
        let when = picked ?? parsed.due.map { ($0, parsed.hasTime) }
        if let (due, hasTime) = when {
            if hasTime {
                draft.start = due
                draft.end = due.addingTimeInterval(3600)
            } else {
                draft.isAllDay = true
                draft.start = Calendar.current.startOfDay(for: due)
                draft.end = draft.start
            }
        }
        if save(draft), let priority = parsed.priority, priority != .none {
            // The new event's id is known once it's saved and reloaded.
            Task {
                await reload()
                if let item = events.first(where: { $0.title == draft.title && $0.start == draft.start }) { setPriority(item, priority) }
            }
        }
    }

    // MARK: Search

    struct SearchResults {
        var upcoming: [AgendaItem] = []
        var past: [AgendaItem] = []   // most recent first
        var tasks: [TaskItem] = []    // open first
        var isEmpty: Bool { upcoming.isEmpty && past.isEmpty && tasks.isEmpty }
    }

    /// Events from six months back to a year ahead, and every task (done or not),
    /// whose title, location or notes contain the text.
    func search(_ text: String) async -> SearchResults {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return SearchResults() }
        func matches(_ value: String?) -> Bool {
            value?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var results = SearchResults()
        let calendar = Calendar.current
        if eventAccess == .granted {
            let start = calendar.date(byAdding: .month, value: -6, to: .now)!
            let end = calendar.date(byAdding: .year, value: 1, to: .now)!
            let found = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
                .filter { matches($0.title) || matches($0.location) || matches($0.notes) }
                .prefix(300)
            for event in found {
                let item = EKConvert.item(event)
                ekEvents[item.id] = event // so tapping a result shows its details
                if item.end > .now { results.upcoming.append(item) } else { results.past.append(item) }
            }
            results.upcoming.sort { $0.start < $1.start }
            results.past.sort { $0.start > $1.start }
        }
        if reminderAccess == .granted {
            let hidden = Set(doneLists().map(\.calendarIdentifier))
            let lists = store.calendars(for: .reminder).filter { !hidden.contains($0.calendarIdentifier) }
            if !lists.isEmpty {
                let all = await withCheckedContinuation { continuation in
                    store.fetchReminders(matching: store.predicateForReminders(in: lists)) { reminders in
                        continuation.resume(returning: (reminders ?? []).map(EKConvert.task))
                    }
                }
                results.tasks = all.filter { matches($0.title) }
                    .sorted { ($0.isCompleted ? 1 : 0, $0.due ?? .distantFuture) < ($1.isCompleted ? 1 : 0, $1.due ?? .distantFuture) }
            }
        }
        return results
    }

    // MARK: Event details

    /// Everything about an event that the agenda rows leave out.
    struct EventDetails {
        struct Person: Hashable {
            enum Response { case accepted, declined, tentative, waiting }
            let name: String
            let response: Response
            let isOrganizer: Bool
            let isMe: Bool
        }

        let account: String
        let notes: String?
        let people: [Person]
        let repeats: String?
        let alerts: [String]
        let meeting: URL?
        let eventIdentifier: String?
    }

    func details(for item: AgendaItem) -> EventDetails? {
        guard let event = ekEvents[item.id] else { return nil }
        let organizerURL = event.organizer?.url
        var people = (event.attendees ?? []).map { person in
            EventDetails.Person(name: Self.name(of: person), response: Self.response(person.participantStatus),
                                isOrganizer: person.url == organizerURL, isMe: person.isCurrentUser)
        }
        // The organizer isn't always among the attendees.
        if let organizer = event.organizer, !people.contains(where: \.isOrganizer) {
            people.insert(EventDetails.Person(name: Self.name(of: organizer), response: .accepted, isOrganizer: true,
                                              isMe: organizer.isCurrentUser), at: 0)
        }
        people.sort { ($0.isOrganizer ? 0 : 1, $0.name) < ($1.isOrganizer ? 0 : 1, $1.name) }
        let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        return EventDetails(
            account: event.calendar?.source?.title ?? "",
            notes: notes?.isEmpty == false ? notes : nil,
            people: people,
            repeats: event.recurrenceRules?.first.map(Self.describe),
            alerts: (event.alarms ?? []).map(Self.describe),
            meeting: MeetingLink.find(in: [event.url?.absoluteString, event.location, event.notes]),
            eventIdentifier: event.eventIdentifier)
    }

    private static func name(of person: EKParticipant) -> String {
        if let name = person.name, !name.isEmpty { return name }
        // No name: the address from "mailto:someone@samford.edu".
        return person.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
    }

    private static func response(_ status: EKParticipantStatus) -> EventDetails.Person.Response {
        switch status {
        case .accepted, .completed, .delegated: .accepted
        case .declined: .declined
        case .tentative: .tentative
        default: .waiting
        }
    }

    /// "Every week on Tue, Thu, until Dec 12, 2026"
    private static func describe(_ rule: EKRecurrenceRule) -> String {
        let unit = switch rule.frequency {
        case .daily: "day"
        case .weekly: "week"
        case .monthly: "month"
        case .yearly: "year"
        @unknown default: "time"
        }
        var text = rule.interval == 1 ? "Every \(unit)" : "Every \(rule.interval) \(unit)s"
        if rule.frequency == .weekly, let days = rule.daysOfTheWeek, !days.isEmpty {
            let symbols = Calendar.current.shortWeekdaySymbols
            text += " on " + days.map { symbols[$0.dayOfTheWeek.rawValue - 1] }.joined(separator: ", ")
        }
        if let end = rule.recurrenceEnd?.endDate {
            text += ", until " + end.formatted(date: .abbreviated, time: .omitted)
        } else if let count = rule.recurrenceEnd?.occurrenceCount, count > 0 {
            text += ", \(count) times"
        }
        return text
    }

    /// "15 minutes before", "1 day before", "At time of event"
    private static func describe(_ alarm: EKAlarm) -> String {
        if let date = alarm.absoluteDate { return date.formatted(date: .abbreviated, time: .shortened) }
        let seconds = -alarm.relativeOffset
        if seconds == 0 { return "At time of event" }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 2
        let amount = formatter.string(from: abs(seconds)) ?? ""
        return seconds > 0 ? "\(amount) before" : "\(amount) after"
    }

    // MARK: Summary for the morning brief

    func exportSummary() {
        // Only the Mac runs the morning brief; the iPhone has nothing to write.
        #if os(macOS)
        do {
            let open = events.filter { !isDone($0) }
            try DailySummary(now: .now, events: open, tasks: tasks, eventPriorities: eventPriorities,
                             sun: SunLocation.today()).write()
            // For hop, the launcher.
            let commitsToday = work?.commitCount(on: .now) ?? 0
            try HopFeed.build(now: .now, events: open.filter { Canvas.assignmentID($0.id) == nil }, tasks: tasks,
                              countdowns: countdowns, waitingOnReplies: waiting.count, sessions: workSessions,
                              commitsToday: commitsToday).write()
            try WeekSummary(now: .now, events: open, tasks: tasks).write()
        } catch {
            lastError = "Couldn\u{2019}t write the daily summary: \(error.localizedDescription)"
        }
        #endif
    }

}
