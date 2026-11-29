import DaybookCore
import SwiftUI

struct ContentView: View {
    @Bindable var store: CalendarStore
    @State private var tab = Tab.today
    @State private var query = ""
    #if os(macOS)
    @State private var showingBrief = false
    @State private var addingEvent = false
    @State private var planning = false
    /// The day panel on the left (the small month, next up, open time), shown or hidden.
    @AppStorage("showsDayPanel") private var showsDayPanel = true
    #endif
    /// The day picked in the day panel, for Month to open.
    @State private var monthDay: Date?

    enum Tab: String, CaseIterable, Identifiable {
        case today = "Today", week = "Week", month = "Month", agenda = "Agenda", tasks = "Tasks", time = "Time"
        var id: String { rawValue }
    }

    var body: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            if showsDayPanel && (store.eventAccess == .granted || store.reminderAccess == .granted) {
                DayPanel(store: store) { day in
                    query = ""
                    if Calendar.current.isDateInToday(day) {
                        tab = .today
                    } else {
                        monthDay = day
                        tab = .month
                    }
                }
                .frame(width: 250)
                Divider()
            }
            main
        }
        #else
        main
        #endif
    }

    private var main: some View {
        Group {
            if (store.eventAccess == .granted || store.reminderAccess == .granted) && !query.isEmpty {
                SearchResultsView(store: store, query: query)
            } else if store.eventAccess == .granted || store.reminderAccess == .granted {
                switch tab {
                case .today: DayListView(store: store, start: .now, days: 1)
                #if os(macOS)
                case .week: WeekGridView(store: store)
                #else
                case .week: DayListView(store: store, start: .now, days: 7)
                #endif
                case .agenda: DayListView(store: store, start: .now, days: 7)
                case .time: TimeView(store: store)
                case .month: MonthView(store: store, showDay: monthDay)
                case .tasks: TasksView(store: store)
                }
            } else {
                PermissionView(store: store)
            }
        }
        .frame(minWidth: 560, minHeight: 600)
        #if os(macOS)
        .searchable(text: $query, placement: .toolbar, prompt: "Search events and tasks")
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 440)
            }
            #if os(macOS)
            ToolbarItem(placement: .navigation) {
                Button { withAnimation(.snappy) { showsDayPanel.toggle() } } label: {
                    Label(showsDayPanel ? "Hide Day Panel" : "Show Day Panel", systemImage: "sidebar.left")
                }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .help(showsDayPanel ? "Hide the day panel (\u{2325}\u{2318}0)" : "Show the day panel (\u{2325}\u{2318}0)")
            }
            ToolbarItem {
                Button { planning = true } label: { Label("Plan My Day", systemImage: "wand.and.stars") }
                    .help("Fit today\u{2019}s tasks into your free time")
            }
            ToolbarItem {
                Button { addingEvent = true } label: { Label("New Event", systemImage: "calendar.badge.plus") }
                    .keyboardShortcut("n")
                    .help("New event (\u{2318}N)")
            }
            ToolbarItem {
                Button { showingBrief = true } label: { Label("Morning Brief", systemImage: "sun.horizon") }
                    .help("Today\u{2019}s morning brief")
                    .disabled(!Brief.exists && Brief.past.isEmpty)
            }
            #endif
            ToolbarItem {
                CalendarFilter(store: store)
            }
            ToolbarItem {
                Button { Task { await store.sync() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r")
            }
        }
        #if os(macOS)
        .sheet(isPresented: $showingBrief) { BriefSheet().onAppear { store.briefSeen() } }
        // A daybook://show or daybook://brief link (from hop).
        .onReceive(NotificationCenter.default.publisher(for: .daybookShow)) { note in
            guard let view = note.object as? String else { return }
            if view == "brief" {
                if Brief.exists || !Brief.past.isEmpty { showingBrief = true }
            } else if let match = Tab.allCases.first(where: { $0.rawValue.lowercased() == view.lowercased() }) {
                query = ""
                tab = match
            }
        }
        .sheet(isPresented: $addingEvent) { EventEditor(store: store) }
        .sheet(isPresented: $planning) { PlanDayView(store: store) }
        // A new brief pops up once: on launch, or the next time Daybook comes to the front.
        .onAppear(perform: showNewBrief)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in showNewBrief() }
        #endif
        .overlay(alignment: .bottom) { UndoBanner(store: store).animation(.snappy, value: store.undoAction?.id) }
        .overlay(alignment: .bottom) {
            if let error = store.lastError {
                Text(error)
                    .font(.callout)
                    .padding(8)
                    .background(.red.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                    .padding()
            }
        }
    }

    #if os(macOS)
    private func showNewBrief() {
        if Brief.isUnseen && !showingBrief { showingBrief = true }
    }
    #endif
}

// MARK: Today and Week

struct DayListView: View {
    let store: CalendarStore
    let start: Date
    let days: Int
    var showsQuickAdd = true
    /// New tasks typed here land on this day unless they say otherwise (the month view's selected day).
    var quickAddDate: Date? = nil
    /// Goes up to put the cursor in the quick-add field (the iPhone's Add Task control).
    var quickAddFocus = 0
    /// Goes up to scroll to the Now line (tapping the tab you're already on).
    var jumpToNow = 0
    /// Opens scrolled to the Now line, once part of the day is over (Today on the iPhone).
    var startsAtNow = false
    /// Overdue tasks past the first few, shown.
    @State private var showingAllOverdue = false
    @State private var scrolledToNow = false

    /// How many overdue tasks show before "Show more": the full list on Today, none
    /// (just the header) where Today already shows them.
    private var overdueShown: Int { days == 1 ? 3 : 0 }

    var body: some View {
        // Redrawn each minute, so the Now line keeps up.
        TimelineView(.everyMinute) { timeline in
            list(now: timeline.date)
        }
    }

    private func list(now: Date) -> some View {
        // Canvas assignments show as their tasks, not again as calendar items.
        let agenda = Agenda.days(from: start, count: days, events: store.events.filter { Canvas.assignmentID($0.id) == nil },
                                 tasks: store.tasks)
        let isToday = days == 1 && Calendar.current.isDateInToday(start)
        let overdue = isToday || days > 1 ? store.tasks.filter { $0.isOverdue(now: now, calendar: .current) } : []
        let dayStart = Calendar.current.startOfDay(for: start)
        let loaded = store.hasEvents(from: dayStart, to: Calendar.current.date(byAdding: .day, value: days, to: dayStart)!)
        // Something today is already over, so there's something to scroll past.
        let dayUnderWay = agenda.first { Calendar.current.isDateInToday($0.date) }?.timed.contains { $0.end <= now } == true
        return ScrollViewReader { proxy in
            List {
                if days == 1 && showsQuickAdd {
                    QuickAddField(store: store, defaultDate: quickAddDate, focusRequest: quickAddFocus)
                }
                if isToday && !store.countdowns.isEmpty {
                    Section("Counting down") {
                        ForEach(store.countdowns.prefix(3)) { CountdownRow(store: store, item: $0) }
                    }
                }
                if !overdue.isEmpty {
                    overdueSection(overdue)
                }
                ForEach(agenda) { day in
                    let work = store.coding(on: day.date)
                    Section {
                        if day.isEmpty && work.sessions.isEmpty && work.activities.isEmpty {
                            Text("Nothing scheduled").foregroundStyle(.secondary)
                        }
                        ForEach(day.allDay) { EventRow(store: store, item: $0) }
                        // Overdue tasks are already listed above. Ones due at a time go
                        // in among the events; the rest follow them.
                        let tasks = day.tasks.filter { task in !overdue.contains { $0.id == task.id } }
                        let today = Calendar.current.isDate(day.date, inSameDayAs: now)
                        ForEach(Self.slots(day, tasks: tasks.filter(\.dueHasTime), shortestFree: days > 1 ? 3600 : 0,
                                           now: today ? now : nil)) { slot in
                            switch slot {
                            case .event(let item): EventRow(store: store, item: item)
                            case .free(let block): FreeRow(store: store, block: block)
                            case .task(let task): TaskRow(store: store, task: task, showDate: false)
                            case .now(let time): NowRow(time: time).id(Self.nowID)
                            }
                        }
                        ForEach(tasks.filter { !$0.dueHasTime }) { TaskRow(store: store, task: $0, showDate: false) }
                        // Coding, in orange so it stands apart from the calendar.
                        ForEach(work.sessions) { SessionRow(session: $0) }
                        ForEach(work.activities) { ActivityRow(activity: $0) }
                    } header: {
                        Text(Self.heading(day.date)).font(.headline)
                    }
                }
                if isToday && !store.completedToday.isEmpty {
                    Section("Done today") {
                        ForEach(store.completedToday) { TaskRow(store: store, task: $0, showDate: false) }
                    }
                }
            }
            .listStyle(.inset)
            .scrollDismissesKeyboard(.immediately)
            .onChange(of: jumpToNow) {
                withAnimation(.snappy) { proxy.scrollTo(Self.nowID, anchor: .center) }
            }
            // Once the day has loaded: straight to what's next, past what's over.
            .onChange(of: loaded, initial: true) {
                guard startsAtNow, loaded, dayUnderWay, !scrolledToNow else { return }
                scrolledToNow = true
                Task { proxy.scrollTo(Self.nowID, anchor: .center) }
            }
        }
        // Until EventKit answers, the empty list would say "Nothing scheduled".
        .loading(!loaded, "Loading your calendar\u{2026}")
        #if os(macOS)
        // Today's commits: gather again if the last look is over 10 minutes old.
        .task { if isToday { await store.refreshWorkIfStale() } }
        #endif
    }

    private static let nowID = "now"

    /// The first few overdue tasks (all of them once asked), with a way to move
    /// them all to today.
    @ViewBuilder private func overdueSection(_ overdue: [TaskItem]) -> some View {
        let shown = showingAllOverdue ? overdue : Array(overdue.prefix(overdueShown))
        Section {
            ForEach(shown) { TaskRow(store: store, task: $0, showDate: true) }
            if shown.count < overdue.count {
                Button {
                    withAnimation(.snappy) { showingAllOverdue = true }
                } label: {
                    Text(shown.isEmpty ? "Show \(overdue.count) overdue" : "Show \(overdue.count - shown.count) more")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
            } else if overdue.count > overdueShown {
                Button {
                    withAnimation(.snappy) { showingAllOverdue = false }
                } label: {
                    Text("Show fewer").font(.callout)
                }
                .buttonStyle(.borderless)
            }
        } header: {
            HStack {
                Text("Overdue")
                Spacer()
                Button("Move All to Today") { store.moveToToday(overdue) }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .textCase(nil)
            }
        }
    }

    /// Timed events with the free stretches between them, in order, and the Now
    /// line on today. Past days get no free rows.
    enum Slot: Identifiable {
        case event(AgendaItem)
        case free(DateInterval)
        case task(TaskItem)
        case now(Date)
        var id: String {
            switch self {
            case .event(let item): item.id
            case .free(let block): "free-\(block.start.timeIntervalSince1970)"
            case .task(let task): "task-" + task.id
            case .now: "now"
            }
        }
        var start: Date {
            switch self {
            case .event(let item): item.start
            case .free(let block): block.start
            case .task(let task): task.due ?? .distantFuture
            case .now(let time): time
            }
        }
    }

    /// The week leaves out free stretches under `shortestFree`, so seven days of
    /// them don't crowd out the events. `now` (for today) puts the Now line in:
    /// after what's started, before what hasn't.
    static func slots(_ day: Agenda.Day, tasks: [TaskItem] = [], shortestFree: TimeInterval = 0, now: Date? = nil) -> [Slot] {
        let isPast = Calendar.current.startOfDay(for: day.date) < Calendar.current.startOfDay(for: .now)
        let free = isPast ? [] : FreeTime.blocks(on: day.date, events: day.timed).filter { $0.duration >= shortestFree }
        var slots = (day.timed.map(Slot.event) + free.map(Slot.free) + tasks.map(Slot.task)).sorted { $0.start < $1.start }
        if let now { slots.insert(.now(now), at: QuickDates.nowPosition(starts: slots.map(\.start), now: now)) }
        return slots
    }

    static func heading(_ date: Date) -> String {
        let text = date.formatted(.dateTime.weekday(.wide).month(.wide).day())
        if Calendar.current.isDateInToday(date) { return "Today \u{00B7} " + text }
        if Calendar.current.isDateInTomorrow(date) { return "Tomorrow \u{00B7} " + text }
        return text
    }
}

/// A red line at the current time, like Calendar's.
struct NowRow: View {
    let time: Date

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(.red).frame(width: 8, height: 8)
            Rectangle().fill(.red).frame(height: 1.5)
            Text("Now \u{00B7} \(time.formatted(date: .omitted, time: .shortened))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
                .fixedSize()
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 16))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Now, \(time.formatted(date: .omitted, time: .shortened))")
    }
}

/// The check button shared by events and tasks.
struct DoneButton: View {
    let done: Bool
    let action: () -> Void

    var body: some View {
        Button { action() } label: {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(done ? Color.green : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .help(done ? "Mark not done" : "Mark done")
    }
}

struct EventRow: View {
    let store: CalendarStore
    let item: AgendaItem
    @State private var showingDetails = false
    /// Counts swipes to Done, for a tap you can feel.

    var body: some View {
        let done = store.isDone(item)
        HStack(alignment: .center, spacing: 10) {
            DoneButton(done: done) { store.setDone(item, !done) }
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(hex: item.color))
                .frame(width: 4)
                .frame(minHeight: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    PriorityBadge(priority: store.priority(of: item))
                    Text(item.title).font(.body.weight(.medium)).strikethrough(done)
                }
                HStack(spacing: 6) {
                    Text(item.isAllDay ? "All day" : "\(item.start.formatted(date: .omitted, time: .shortened)) \u{2013} \(item.end.formatted(date: .omitted, time: .shortened))")
                    Text("\u{00B7} \(item.calendar)").lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                // On its own line, so a long address can't push the time and calendar around.
                if let place = item.place {
                    Label(place, systemImage: "mappin.and.ellipse")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer()
            if let meeting = joinable {
                // From 10 minutes before a call until it ends.
                Link(destination: meeting) { Label("Join", systemImage: "video.fill").font(.caption.weight(.semibold)) }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
            } else if let url = item.url {
                Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                    .help(url.absoluteString)
            }
        }
        .opacity(done || isPast ? 0.5 : 1)
        .padding(.vertical, 2)
        // Tapping anywhere but the check opens the details.
        .contentShape(Rectangle())
        // A renewal comes from email, not the calendar: there are no event details to show.
        .onTapGesture { if !item.id.hasPrefix("bill-") { showingDetails = true } }
        #if os(macOS)
        .popover(isPresented: $showingDetails, arrowEdge: .trailing) {
            EventDetailView(store: store, item: item).frame(width: 380).frame(maxHeight: 620)
        }
        #else
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                EventDetailView(store: store, item: item)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showingDetails = false } }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        #endif
        // Swipe right to check it off, like Mail's swipe to mark read.
        .swipeActions(edge: .leading) {
            Button { store.setDone(item, !done) } label: {
                Label(done ? "Not Done" : "Done", systemImage: done ? "arrow.uturn.backward" : "checkmark")
            }
            .tint(done ? .gray : .green)
        }
        .contextMenu {
            Button("Show Details") { showingDetails = true }
            Button(done ? "Mark Not Done" : "Mark Done") { store.setDone(item, !done) }
            PriorityMenu(current: store.priority(of: item)) { store.setPriority(item, $0) }
        }
    }

    private var isPast: Bool { !item.isAllDay && item.end < .now }

    /// The video call to join, if it starts within 10 minutes or is on now.
    private var joinable: URL? {
        guard !item.isAllDay, item.end > .now, item.start.timeIntervalSinceNow < 600 else { return nil }
        return MeetingLink.find(in: [item.location, item.url?.absoluteString])
    }
}

/// Everything about one event, from tapping it in a list.
struct EventDetailView: View {
    let store: CalendarStore
    let item: AgendaItem
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var changed = false
    @State private var travel: Int?
    @State private var findingTravel = false

    var body: some View {
        let details = store.details(for: item)
        let done = store.isDone(item)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Title, calendar, and when.
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 2).fill(Color(hex: item.color)).frame(width: 5)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.title2.weight(.semibold)).strikethrough(done)
                            .textSelection(.enabled)
                        Text([item.calendar, details?.account].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " \u{00B7} "))
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text(when).font(.subheadline)
                        if let repeats = details?.repeats {
                            Label(repeats, systemImage: "repeat").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                // What can be done with it.
                HStack(spacing: 8) {
                    if let meeting = details?.meeting {
                        Button { openURL(meeting) } label: { Label("Join", systemImage: "video.fill") }
                            .buttonStyle(.borderedProminent)
                    } else if let directions = directionsURL {
                        Button { openURL(directions) } label: { Label("Directions", systemImage: "arrow.triangle.turn.up.right.diamond.fill") }
                            .buttonStyle(.borderedProminent)
                    }
                    Button { store.setDone(item, !done) } label: {
                        Label(done ? "Not Done" : "Mark Done", systemImage: done ? "arrow.uturn.backward" : "checkmark.circle")
                    }
                    .buttonStyle(.bordered)
                    PriorityMenu(current: store.priority(of: item), compact: true) { store.setPriority(item, $0) }
                        .buttonStyle(.bordered)
                    if store.canEdit(item) {
                        Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                            .buttonStyle(.bordered)
                    } else if let url = calendarURL(details) {
                        Button { openURL(url) } label: { Label("Calendar", systemImage: "calendar") }
                            .buttonStyle(.bordered)
                    }
                }
                .controlSize(.regular)

                if let location = item.location?.trimmingCharacters(in: .whitespacesAndNewlines), !location.isEmpty {
                    section("Location", systemImage: "mappin.and.ellipse") {
                        Text(location).textSelection(.enabled)
                        #if os(iOS)
                        if let travel, !item.isAllDay {
                            let walking = AlertScheduler.settings.walking
                            let leave = item.start.addingTimeInterval(-Double(travel) * 60)
                            Label("\(travel) min \(walking ? "walk" : "drive") \u{00B7} leave by \(leave.formatted(date: .omitted, time: .shortened))",
                                  systemImage: walking ? "figure.walk" : "car.fill")
                                .font(.callout).foregroundStyle(.secondary)
                        } else if findingTravel {
                            Label { Text("Working out travel time\u{2026}") } icon: { ProgressView().controlSize(.small) }
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        #endif
                        if let maps = mapsURL(location) {
                            Link("Open in Maps", destination: maps).font(.callout)
                        }
                    }
                }

                if let url = item.url {
                    section("Link", systemImage: "link") {
                        Link(url.absoluteString, destination: url).lineLimit(2).font(.callout)
                    }
                }

                if let people = details?.people, !people.isEmpty {
                    section("\(people.count) \(people.count == 1 ? "Person" : "People")", systemImage: "person.2") {
                        ForEach(people, id: \.self) { person in
                            HStack(spacing: 8) {
                                Image(systemName: icon(person.response)).foregroundStyle(color(person.response))
                                Text(person.name + (person.isMe ? " (you)" : "")).lineLimit(1)
                                if person.isOrganizer {
                                    Text("Organizer").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                if let alerts = details?.alerts, !alerts.isEmpty {
                    section("Alerts", systemImage: "bell") {
                        ForEach(alerts, id: \.self) { Text($0) }
                    }
                }

                if let notes = details?.notes {
                    section("Notes", systemImage: "note.text") {
                        Text(Self.linked(notes)).textSelection(.enabled)
                    }
                }

                if details == nil {
                    Text("The full details aren\u{2019}t loaded. Pull to refresh and try again.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(iOS)
        .task {
            guard item.end > .now else { return }
            findingTravel = LeaveBy.allowed && !item.isAllDay
            travel = await LeaveBy.travelMinutes(to: item, walking: AlertScheduler.settings.walking)
            findingTravel = false
        }
        #endif
        // After an edit or delete these details are out of date, so close them too.
        .sheet(isPresented: $editing, onDismiss: { if changed { dismiss() } }) {
            EventEditor(store: store, editing: item) { changed = true }
        }
    }

    private func section<Content: View>(_ title: String, systemImage: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: systemImage).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Wednesday, October 7 · 2:00 – 3:00 PM", or the span for all-day and multi-day events.
    private var when: String {
        let calendar = Calendar.current
        let day = Date.FormatStyle.dateTime.weekday(.wide).month(.wide).day()
        if item.isAllDay {
            let last = calendar.date(byAdding: .day, value: -1, to: item.end) ?? item.start
            if calendar.isDate(item.start, inSameDayAs: last) { return item.start.formatted(day) + " \u{00B7} All day" }
            return item.start.formatted(day) + " \u{2013} " + last.formatted(day)
        }
        if calendar.isDate(item.start, inSameDayAs: item.end) {
            return item.start.formatted(day) + " \u{00B7} " + item.start.formatted(date: .omitted, time: .shortened)
                + " \u{2013} " + item.end.formatted(date: .omitted, time: .shortened)
        }
        return item.start.formatted(day.hour().minute()) + " \u{2013} " + item.end.formatted(day.hour().minute())
    }

    /// Apple Maps directions to the event's place (driving, or walking if that's
    /// the travel setting), when it has a place and isn't over.
    private var directionsURL: URL? {
        guard let place = item.place, !place.contains("http"), item.end > .now else { return nil }
        var components = URLComponents(string: "https://maps.apple.com/")
        components?.queryItems = [URLQueryItem(name: "daddr", value: place),
                                  URLQueryItem(name: "dirflg", value: AlertScheduler.settings.walking ? "w" : "d")]
        return components?.url
    }

    private func mapsURL(_ location: String) -> URL? {
        var components = URLComponents(string: "https://maps.apple.com/")
        components?.queryItems = [URLQueryItem(name: "q", value: location.replacingOccurrences(of: "\n", with: ", "))]
        return components?.url
    }

    /// Opens the event in Apple's Calendar app.
    private func calendarURL(_ details: CalendarStore.EventDetails?) -> URL? {
        #if os(macOS)
        guard let id = details?.eventIdentifier?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: "ical://ekevent/\(id)?method=show&options=more")
        #else
        // iOS can only open Calendar to a moment, so open it to the event's start.
        return URL(string: "calshow:\(item.start.timeIntervalSinceReferenceDate)")
        #endif
    }

    private func icon(_ response: CalendarStore.EventDetails.Person.Response) -> String {
        switch response {
        case .accepted: "checkmark.circle.fill"
        case .declined: "xmark.circle.fill"
        case .tentative: "questionmark.circle.fill"
        case .waiting: "circle.dotted"
        }
    }

    private func color(_ response: CalendarStore.EventDetails.Person.Response) -> Color {
        switch response {
        case .accepted: .green
        case .declined: .red
        case .tentative: .orange
        case .waiting: .secondary
        }
    }

    /// Notes with their web addresses made tappable.
    static func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].link = url
        }
        return result
    }
}

/// Makes a new event, or changes or deletes one. Subscribed calendars (Gradtrack,
/// Job Tracker, Parliament) are read-only, so they never show up here.
struct EventEditor: View {
    let store: CalendarStore
    let item: AgendaItem?
    /// Called after a save or delete.
    var onFinish: () -> Void = {}
    @State private var draft: CalendarStore.EventDraft
    @State private var askingSpan = false
    @State private var askingDelete = false
    @Environment(\.dismiss) private var dismiss

    init(store: CalendarStore, editing item: AgendaItem? = nil, on day: Date? = nil, onFinish: @escaping () -> Void = {}) {
        self.store = store
        self.item = item
        self.onFinish = onFinish
        _draft = State(initialValue: item.flatMap(store.draft(for:)) ?? store.newDraft(on: day))
    }

    /// A new event in a free stretch.
    init(store: CalendarStore, at block: DateInterval) {
        self.store = store
        self.item = nil
        _draft = State(initialValue: store.newDraft(at: block.start, until: block.end))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $draft.title)
                    TextField("Location", text: $draft.location)
                }
                Section {
                    Toggle("All day", isOn: $draft.isAllDay)
                    DatePicker("Starts", selection: $draft.start, displayedComponents: draft.isAllDay ? .date : [.date, .hourAndMinute])
                    DatePicker("Ends", selection: $draft.end, in: draft.start..., displayedComponents: draft.isAllDay ? .date : [.date, .hourAndMinute])
                }
                Section {
                    Picker("Calendar", selection: $draft.calendarID) {
                        ForEach(store.writableCalendars) { info in
                            Label {
                                Text(info.account.isEmpty ? info.title : "\(info.title) (\(info.account))")
                            } icon: {
                                Image(systemName: "circle.fill").foregroundStyle(Color(hex: info.color))
                            }
                            .tag(info.id)
                        }
                    }
                }
                Section("Notes") {
                    TextField("Notes", text: $draft.notes, axis: .vertical).lineLimit(3...8)
                }
                if item != nil {
                    Section {
                        Button("Delete Event", role: .destructive) { askingDelete = true }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(item == nil ? "New Event" : "Edit Event")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(item == nil ? "Add" : "Save") {
                        if let item, store.repeats(item) { askingSpan = true } else { save(futureToo: false) }
                    }
                    .disabled(draft.title.trimmingCharacters(in: .whitespaces).isEmpty || draft.calendarID.isEmpty)
                }
            }
            // Moving the start keeps the length the same, like Calendar does.
            .onChange(of: draft.start) { old, new in draft.end = draft.end.addingTimeInterval(new.timeIntervalSince(old)) }
            .confirmationDialog("This is a repeating event.", isPresented: $askingSpan) {
                Button("Save for This Event Only") { save(futureToo: false) }
                Button("Save for Future Events") { save(futureToo: true) }
            }
            .confirmationDialog(item.map { "Delete \u{201C}\($0.title)\u{201D}?" } ?? "", isPresented: $askingDelete, titleVisibility: .visible) {
                if let item {
                    if store.repeats(item) {
                        Button("Delete This Event Only", role: .destructive) { store.delete(item); finish() }
                        Button("Delete All Future Events", role: .destructive) { store.delete(item, futureToo: true); finish() }
                    } else {
                        Button("Delete Event", role: .destructive) { store.delete(item); finish() }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 520)
        #endif
    }

    private func save(futureToo: Bool) {
        if store.save(draft, editing: item, futureToo: futureToo) { finish() }
    }

    private func finish() {
        onFinish()
        dismiss()
    }
}

/// An open stretch between events. Tap it to block time for a task or add an
/// event there; or drag a task onto it.
struct FreeRow: View {
    let store: CalendarStore
    let block: DateInterval
    @State private var targeted = false
    @State private var addingEvent = false

    var body: some View {
        let tasks = store.tasks.filter { task in
            // Tasks for that day or earlier, or with no date, soonest first.
            task.due.map { Calendar.current.startOfDay(for: $0) <= block.start } ?? true
        }
        .sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }

        Menu {
            Section("Block this time for") {
                ForEach(tasks.prefix(12)) { task in
                    Button(task.title) { store.blockTime(for: task, in: block) }
                }
                if tasks.isEmpty { Text("No open tasks") }
            }
            Button("New Event Here\u{2026}", systemImage: "calendar.badge.plus") { addingEvent = true }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "clock").foregroundStyle(.green)
                Text("Free \u{00B7} \(block.start.formatted(date: .omitted, time: .shortened)) \u{2013} \(block.end.formatted(date: .omitted, time: .shortened))")
                Text(FreeTime.length(block.duration)).foregroundStyle(.secondary)
                Spacer()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .foregroundStyle(targeted ? Color.green : Color.secondary.opacity(0.4))
                    .background(targeted ? Color.green.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first, let task = store.tasks.first(where: { $0.id == id }) else { return false }
            store.blockTime(for: task, in: block)
            return true
        } isTargeted: { targeted = $0 }
        .sheet(isPresented: $addingEvent) { EventEditor(store: store, at: block) }
    }
}

/// "○ Lab 6 · Thu, Oct 9        2 days": check it off, click for details,
/// right-click for more. A Canvas assignment's check also checks its task.
struct CountdownRow: View {
    let store: CalendarStore
    let item: AgendaItem
    @State private var showingDetails = false
    @State private var editingBill = false

    var body: some View {
        let done = store.isDone(item)
        HStack(spacing: 8) {
            DoneButton(done: done) { store.setDone(item, !done) }
            Circle().fill(Color(hex: item.color)).frame(width: 7, height: 7)
            Text(item.title).lineLimit(1).strikethrough(done)
            Text(item.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(Countdown.label(until: item.start, now: .now))
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(Countdown.days(until: item.start, now: .now) <= 3 ? Color.red : Color.primary)
        }
        .opacity(done ? 0.5 : 1)
        .contentShape(Rectangle())
        .onTapGesture { showingDetails = true }
        #if os(macOS)
        .popover(isPresented: $showingDetails, arrowEdge: .trailing) {
            EventDetailView(store: store, item: item).frame(width: 380).frame(maxHeight: 620)
        }
        .popover(isPresented: $editingBill, arrowEdge: .trailing) {
            if let merchant = store.billMerchant(item), let sub = store.bills?.subscriptions.first(where: { $0.merchant == merchant }) {
                BillEditor(store: store, sub: sub)
            }
        }
        #else
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                EventDetailView(store: store, item: item)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showingDetails = false } }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        #endif
        .contextMenu {
            Button(done ? "Mark Not Done" : "Mark Done") { store.setDone(item, !done) }
            if let merchant = store.billMerchant(item) {
                #if os(macOS)
                Button("Edit Subscription\u{2026}") { editingBill = true }
                #endif
                // Cancelled, or not a subscription at all: stop tracking it.
                Button("Remove Subscription", role: .destructive) { store.ignoreBill(merchant) }
            } else {
                Button("Show Details") { showingDetails = true }
            }
        }
    }
}

// MARK: Undo

/// "Checked off “Pay rent”  Undo", for a few seconds after a change.
struct UndoBanner: View {
    let store: CalendarStore

    var body: some View {
        if let action = store.undoAction {
            HStack(spacing: 12) {
                Text(action.message).lineLimit(1)
                Button("Undo") { store.performUndo() }
                    .fontWeight(.semibold)
                    .keyboardShortcut("z", modifiers: .command)
                Button { store.dismissUndo() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.bottom, 12)
            // Flick it down to put it away.
            .gesture(DragGesture(minimumDistance: 10).onEnded { if $0.translation.height > 20 { store.dismissUndo() } })
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(action.id)
        }
    }
}

// MARK: Plan my day

/// Proposes today's plan: open tasks in the free stretches, most pressing first.
/// Switch tasks off or change their length and the rest move to fit; nothing is
/// saved until Add to Calendar.
struct PlanDayView: View {
    let store: CalendarStore
    @State private var skipped: Set<String> = []
    @State private var lengths: [String: Int] = [:]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let candidates = DayPlanner.candidates(store.tasks, now: .now)
        let slots = DayPlanner.plan(candidates.filter { !skipped.contains($0.id) }, into: store.freeToday, lengths: lengths)
        let placed = Set(slots.map(\.id))
        NavigationStack {
            List {
                if !store.loaded {
                    // Nothing until the tasks are in; the spinner covers this.
                } else if candidates.isEmpty {
                    Text("Nothing pressing today: no urgent, overdue or due-today tasks.").foregroundStyle(.secondary)
                } else if store.freeToday.isEmpty {
                    Text("No free time left today.").foregroundStyle(.secondary)
                }
                if !slots.isEmpty {
                    Section("The plan") {
                        ForEach(slots.sorted { $0.start < $1.start }) { slot in row(slot.task, slot: slot) }
                    }
                }
                let left = candidates.filter { !placed.contains($0.id) }
                if !left.isEmpty {
                    Section {
                        ForEach(left) { row($0, slot: nil) }
                    } header: {
                        Text("Not planned")
                    } footer: {
                        Text("Switched off, or no free stretch long enough.")
                    }
                }
            }
            .loading(!store.loaded, "Loading your day\u{2026}")
            .navigationTitle("Plan My Day")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add to Calendar") {
                        store.schedule(slots)
                        dismiss()
                    }
                    .disabled(slots.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 520)
        #endif
    }

    private func row(_ task: TaskItem, slot: DayPlanner.Slot?) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { !skipped.contains(task.id) },
                set: { on in if on { skipped.remove(task.id) } else { skipped.insert(task.id) } }))
                .labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    PriorityBadge(priority: task.priority)
                    Text(task.title)
                }
                if let slot {
                    Text("\(slot.start.formatted(date: .omitted, time: .shortened)) \u{2013} \(slot.end.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                ForEach([15, 30, 45, 60, 90, 120], id: \.self) { minutes in
                    Button(FreeTime.length(Double(minutes) * 60)) { lengths[task.id] = minutes }
                }
            } label: {
                Text(FreeTime.length(Double(slot?.minutes ?? lengths[task.id] ?? 30) * 60)).font(.callout)
            }
            .fixedSize()
        }
        .opacity(slot == nil ? 0.6 : 1)
    }
}

// MARK: Priority

/// "!" in orange for high, "!!" in red for urgent; nothing below that.
struct PriorityBadge: View {
    let priority: Priority

    var body: some View {
        switch priority {
        case .urgent: Image(systemName: "exclamationmark.2").foregroundStyle(.red).fontWeight(.bold)
            .accessibilityLabel("Urgent")
        case .high: Image(systemName: "exclamationmark").foregroundStyle(.orange).fontWeight(.bold)
            .accessibilityLabel("High priority")
        default: EmptyView()
        }
    }
}

/// Picks a priority, from a context menu or a button.
struct PriorityMenu: View {
    let current: Priority
    var compact = false
    let set: (Priority) -> Void

    var body: some View {
        Menu {
            ForEach(Priority.allCases.reversed(), id: \.self) { priority in
                Button { set(priority) } label: {
                    if priority == current { Label(priority.name, systemImage: "checkmark") } else { Text(priority.name) }
                }
            }
        } label: {
            if compact {
                Label(current == .none ? "Priority" : current.name, systemImage: "flag")
            } else {
                Label("Priority", systemImage: "flag")
            }
        }
    }
}

/// When Daybook alerts, by priority. The same screen on the Mac (Settings) and
/// the iPhone (the gear on Tasks); each device keeps its own.
struct AlertSettingsView: View {
    let store: CalendarStore
    @State private var settings = AlertScheduler.settings

    var body: some View {
        Form {
            Section {
                Toggle("Alerts on this device", isOn: $settings.enabled)
            } footer: {
                #if os(macOS)
                Text("Off on the Mac by default, so you aren\u{2019}t alerted twice when the iPhone has them on.")
                #else
                Text("Turn this off on whichever device you don\u{2019}t want alerts on, so they don\u{2019}t come twice.")
                #endif
            }
            Section {
                ForEach(AlertSettings.offsetChoices, id: \.self) { minutes in
                    Toggle(AlertSettings.describe(minutes), isOn: Binding(
                        get: { settings.importantOffsets.contains(minutes) },
                        set: { on in
                            if on { settings.importantOffsets.append(minutes) } else { settings.importantOffsets.removeAll { $0 == minutes } }
                        }))
                }
            } header: {
                Text("High and urgent")
            } footer: {
                Text("One alert at each time checked: \(settings.importantOffsets.count) in all.")
            }
            Section("Urgent tasks") {
                Picker("After it\u{2019}s due, remind me", selection: $settings.urgentRepeatMinutes) {
                    Text("Never").tag(Int?.none)
                    ForEach([5, 10, 15, 30, 60], id: \.self) { Text("Every \($0) minutes").tag(Int?.some($0)) }
                }
                if settings.urgentRepeatMinutes != nil {
                    Stepper("Up to \(settings.urgentRepeatCount) times", value: $settings.urgentRepeatCount, in: 1...10)
                }
            }
            Section {
                Picker("Tasks", selection: $settings.normalTaskOffset) { offsetChoices }
                Picker("Events", selection: $settings.normalEventOffset) { offsetChoices }
            } header: {
                Text("Everything else")
            } footer: {
                Text("One alert. Calendar may already alert you for events with alerts of their own.")
            }
            #if os(iOS)
            Section {
                Toggle("Leave-by alerts", isOn: $settings.leaveBy)
                if settings.leaveBy {
                    Picker("Getting there", selection: $settings.walking) {
                        Text("Driving").tag(false)
                        Text("Walking").tag(true)
                    }
                    Picker("Extra time", selection: $settings.leaveBuffer) {
                        ForEach([0, 5, 10, 15, 20], id: \.self) { Text($0 == 0 ? "None" : "\($0) minutes").tag($0) }
                    }
                }
            } header: {
                Text("Leaving for events")
            } footer: {
                Text("For events with a place in the next 12 hours, an alert when it\u{2019}s time to go, from Apple Maps travel time. Needs your location while Daybook is open.")
            }
            .onChange(of: settings.leaveBy, initial: true) { if settings.leaveBy { LeaveBy.authorize() } }
            #endif
            Section {
                Picker("Alert at", selection: $settings.allDayHour) {
                    ForEach(5...12, id: \.self) { hour in
                        Text(Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now)!
                            .formatted(date: .omitted, time: .shortened)).tag(hour)
                    }
                }
            } header: {
                Text("Days without a time")
            } footer: {
                Text("For all-day events, and tasks with a day but no time.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings) {
            AlertScheduler.settings = settings
            Task { await AlertScheduler.reschedule(store) }
        }
    }

    @ViewBuilder private var offsetChoices: some View {
        Text("None").tag(Int?.none)
        ForEach(AlertSettings.offsetChoices, id: \.self) { Text(AlertSettings.describe($0)).tag(Int?.some($0)) }
    }
}

// MARK: Search

/// Events (six months back to a year ahead) and tasks matching the search text.
struct SearchResultsView: View {
    let store: CalendarStore
    let query: String
    @State private var results = CalendarStore.SearchResults()
    @State private var searched = ""

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Search event titles, places and notes, and task names.").foregroundStyle(.secondary)
            } else if searched != query {
                Label { Text("Searching\u{2026}") } icon: { ProgressView().controlSize(.small) }
                    .foregroundStyle(.secondary)
            } else if results.isEmpty {
                Text("Nothing matches \u{201C}\(query)\u{201D}.").foregroundStyle(.secondary)
            }
            if !results.upcoming.isEmpty {
                Section("Upcoming") { ForEach(results.upcoming) { dated($0) } }
            }
            if !results.tasks.isEmpty {
                Section("Tasks") { ForEach(results.tasks) { TaskRow(store: store, task: $0, showDate: true) } }
            }
            if !results.past.isEmpty {
                Section("Past") { ForEach(results.past) { dated($0) } }
            }
        }
        .listStyle(.inset)
        .scrollDismissesKeyboard(.immediately)
        // Wait for a pause in typing before searching.
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            results = await store.search(query)
            searched = query
        }
    }

    private func dated(_ item: AgendaItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            EventRow(store: store, item: item)
        }
    }
}

// MARK: Coding work

/// The color for everything from GitHub and git, apart from calendar items.
let codingColor = Color.orange

/// "Coding 9:10 – 11:45 AM · daybook, sift · 12 commits", opening to its commits.
struct SessionRow: View {
    let session: Work.Session
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            ForEach(session.items.reversed()) { CommitRow(commit: $0) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.callout.weight(.semibold)).foregroundStyle(codingColor).frame(width: 22)
                RoundedRectangle(cornerRadius: 2).fill(codingColor).frame(width: 4, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Coding \(session.start.formatted(date: .omitted, time: .shortened)) \u{2013} \(session.end.formatted(date: .omitted, time: .shortened))")
                        .font(.body.weight(.medium))
                    Text("\(session.repos.joined(separator: ", ")) \u{00B7} \(session.commits) commit\(session.commits == 1 ? "" : "s") \u{00B7} \(TimeReport.hours(session.duration / 3600))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.snappy) { open.toggle() } }
        }
        .tint(codingColor)
    }
}

/// One commit: its message, then "a1b2c3d · 2:14 PM · sift · +120 −8 · 3 files".
struct CommitRow: View {
    let commit: Work.Commit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(commit.message).lineLimit(2).textSelection(.enabled)
            HStack(spacing: 6) {
                Text(commit.shortHash).font(.caption.monospaced()).foregroundStyle(codingColor)
                Text("\u{00B7} \(commit.date.formatted(date: .omitted, time: .shortened)) \u{00B7} \(commit.repo)")
                if let changes = commit.changes { Text("\u{00B7} \(changes)").monospacedDigit() }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy Hash") { Clipboard.copy(commit.hash) }
            Button("Copy Message") { Clipboard.copy(commit.message) }
        }
    }
}

/// "Merged PR #12 · gradtrack" with its title.
struct ActivityRow: View {
    let activity: Work.Activity

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.callout.weight(.semibold)).foregroundStyle(codingColor).frame(width: 22)
            RoundedRectangle(cornerRadius: 2).fill(codingColor).frame(width: 4, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(activity.label) \u{00B7} \(activity.repo)").font(.body.weight(.medium))
                // GitHub's newer events often leave out the title.
                Text((activity.title.isEmpty ? "" : activity.title + " \u{00B7} ") + activity.date.formatted(date: .omitted, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var icon: String {
        switch activity.kind {
        case .prMerged: "arrow.triangle.merge"
        case .prOpened, .prClosed: "arrow.triangle.pull"
        case .issueOpened, .issueClosed: "smallcircle.filled.circle"
        case .review: "checkmark.bubble"
        case .comment: "text.bubble"
        case .push: "arrow.up.circle"
        }
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

// MARK: Month

struct MonthView: View {
    let store: CalendarStore
    /// Goes up to come back to this month with today picked (tapping the open tab).
    var jumpToToday = 0
    /// A day to open, from outside (the iPad's day panel).
    var showDay: Date? = nil
    @State private var month = Date.now
    @State private var selected = Calendar.current.startOfDay(for: .now)
    /// The day a long press asked for a new event on.
    @State private var newEventDay: Date?

    var body: some View {
        let grid = MonthGrid(containing: month)
        VStack(spacing: 0) {
            header(grid)
            weekdayLabels
            VStack(spacing: 1) {
                ForEach(grid.weeks, id: \.first) { week in
                    HStack(spacing: 1) {
                        ForEach(week, id: \.self) { day in
                            DayCell(store: store, day: day, inMonth: grid.contains(day), selected: Calendar.current.isDate(day, inSameDayAs: selected))
                                .onTapGesture {
                                    selected = day
                                    #if os(iOS)
                                    // Tapping the grid also puts the keyboard away.
                                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                    #endif
                                }
                                // Long-press (right-click on the Mac) a day for a new event on it.
                                .contextMenu {
                                    Button("New Event", systemImage: "plus") { newEventDay = day }
                                }
                        }
                    }
                }
            }
            .background(Color.secondary.opacity(0.2))
            Divider()
            DayListView(store: store, start: selected, days: 1, quickAddDate: selected)
                .frame(minHeight: 180)
        }
        #if os(iOS)
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            // Swipe the grid sideways to change months, like Calendar on iPhone.
            if abs(drag.translation.width) > abs(drag.translation.height) { shift(drag.translation.width < 0 ? 1 : -1) }
        })
        #endif
        .sheet(isPresented: Binding(get: { newEventDay != nil }, set: { if !$0 { newEventDay = nil } })) {
            EventEditor(store: store, on: newEventDay)
        }
        .onChange(of: jumpToToday) { withAnimation(.snappy) { showToday() } }
        .onChange(of: showDay, initial: true) {
            guard let showDay else { return }
            withAnimation(.snappy) {
                month = showDay
                selected = Calendar.current.startOfDay(for: showDay)
            }
        }
        .onAppear { store.extraRange = grid.range }
        .onChange(of: month) { store.extraRange = MonthGrid(containing: month).range }
        #if os(iOS)
        // A tick as the month turns.
        .sensoryFeedback(.selection, trigger: Calendar.current.dateComponents([.year, .month], from: month))
        #endif
    }

    private func header(_ grid: MonthGrid) -> some View {
        HStack {
            Text(grid.month.formatted(.dateTime.month(.wide).year())).font(.title2.weight(.semibold))
            if !store.hasEvents(from: grid.range.start, to: grid.range.end) {
                ProgressView().controlSize(.small).accessibilityLabel("Loading the month")
            }
            Spacer()
            Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Button("Today", action: showToday)
            Button { shift(1) } label: { Image(systemName: "chevron.right") }
                .keyboardShortcut(.rightArrow, modifiers: .command)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var weekdayLabels: some View {
        HStack(spacing: 1) {
            ForEach(Calendar.current.shortWeekdaySymbols, id: \.self) { name in
                Text(name.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.bottom, 4)
    }

    private func showToday() {
        month = .now
        selected = Calendar.current.startOfDay(for: .now)
    }

    private func shift(_ months: Int) {
        month = Calendar.current.date(byAdding: .month, value: months, to: month) ?? month
    }
}

struct DayCell: View {
    #if os(iOS)
    static let cellHeight: CGFloat = 46
    #else
    static let cellHeight: CGFloat = 84
    #endif

    let store: CalendarStore
    let day: Date
    let inMonth: Bool
    let selected: Bool

    var body: some View {
        let calendar = Calendar.current
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: day)!
        let items = store.events.filter { $0.start < dayEnd && $0.end > day }
            .sorted { ($0.isAllDay ? 0 : 1, $0.start) < ($1.isAllDay ? 0 : 1, $1.start) }
        let tasks = store.tasks.filter { $0.due.map { calendar.isDate($0, inSameDayAs: day) } == true }
        let commits = store.work?.commitCount(on: day) ?? 0
        let isToday = calendar.isDateInToday(day)
        VStack(alignment: .leading, spacing: 2) {
            Text("\(calendar.component(.day, from: day))")
                .font(.callout.weight(isToday ? .bold : .regular))
                .foregroundStyle(isToday ? Color.white : (inMonth ? Color.primary : Color.secondary))
                .frame(width: 24, height: 24)
                .background(isToday ? Color.red : Color.clear, in: Circle())
            #if os(iOS)
            // A phone-width cell only fits dots: one per event (up to four), gray for tasks.
            HStack(spacing: 2) {
                ForEach(items.prefix(4)) { item in
                    Circle().fill(Color(hex: item.color)).frame(width: 5, height: 5).opacity(store.isDone(item) ? 0.35 : 1)
                }
                if !tasks.isEmpty { Circle().strokeBorder(Color.secondary, lineWidth: 1.2).frame(width: 6, height: 6) }
                if commits > 0 { Circle().fill(codingColor).frame(width: 5, height: 5) }
            }
            #else
            // Events first, then tasks (with an open circle, like a checkbox): three lines
            // in all, counting "+N more", which is all an 84-point cell has room for.
            // An orange coding line takes one of the three when there were commits.
            let room = commits > 0 ? 2 : 3
            let lines = items.count + tasks.count > room ? room - 1 : room
            let shownEvents = Array(items.prefix(lines))
            let shownTasks = Array(tasks.prefix(lines - shownEvents.count))
            ForEach(shownEvents) { item in
                HStack(spacing: 3) {
                    Circle().fill(Color(hex: item.color)).frame(width: 6, height: 6)
                    Text(item.title).lineLimit(1).truncationMode(.tail).strikethrough(store.isDone(item))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.caption2)
                .opacity(store.isDone(item) ? 0.5 : 1)
            }
            ForEach(shownTasks) { task in
                HStack(spacing: 3) {
                    Image(systemName: "circle").font(.system(size: 6, weight: .bold))
                    Text(task.title).lineLimit(1).truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            let extra = items.count + tasks.count - shownEvents.count - shownTasks.count
            if extra > 0 {
                Text("+\(extra) more")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if commits > 0 {
                Label("\(commits) commit\(commits == 1 ? "" : "s")", systemImage: "chevron.left.forwardslash.chevron.right")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(codingColor)
                    .lineLimit(1)
            }
            #endif
            Spacer(minLength: 0)
        }
        .padding(4)
        // minWidth 0 lets every day take an equal share of the week, so a long title
        // gets cut off with "…" instead of widening its day into the next one.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.cellHeight, alignment: .topLeading)
        .clipped()
        .background(selected ? Color.accentColor.opacity(0.15) : Color(white: 0.5, opacity: inMonth ? 0.04 : 0.0))
        .background(.background)
        .contentShape(Rectangle())
    }
}

// MARK: Tasks

struct TasksView: View {
    let store: CalendarStore

    var body: some View {
        let now = Date.now
        let calendar = Calendar.current
        let overdue = store.tasks.filter { $0.isOverdue(now: now, calendar: calendar) }
        let today = store.tasks.filter { task in task.due.map { calendar.isDateInToday($0) } == true && !task.isOverdue(now: now, calendar: calendar) }
        let later = store.tasks.filter { task in task.due.map { $0 >= calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))! } == true }
            .sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
        let undated = store.tasks.filter { $0.due == nil }

        List {
            QuickAddField(store: store)
            if store.reminderAccess != .granted {
                Text("Allow Reminders access to see and add tasks.").foregroundStyle(.secondary)
            }
            #if os(macOS)
            if !store.waiting.isEmpty {
                Section {
                    ForEach(store.waiting) { WaitingRow(store: store, item: $0) }
                } header: {
                    Text("Waiting for replies")
                } footer: {
                    Text("Emails you sent that haven\u{2019}t had an answer in 3 days or more. Updated each morning.")
                }
            }
            #endif
            #if os(macOS)
            if let bills = store.bills, !bills.subscriptions.isEmpty {
                Section {
                    ForEach(bills.subscriptions) { SubscriptionRow(store: store, sub: $0) }
                } header: {
                    Text("Subscriptions")
                } footer: {
                    Text(bills.monthlyTotal > 0
                         ? "About \(Bills.dollars(bills.monthlyTotal)) a month for the active ones. Found in billing emails; checked weekly."
                         : "Found in billing emails; checked weekly.")
                }
            }
            #endif
            section("Overdue", overdue)
            section("Today", today)
            section("Upcoming", later)
            section("No date", undated)
            section("Done today", store.completedToday)
        }
        .listStyle(.inset)
        .scrollDismissesKeyboard(.immediately)
        .loading(!store.loaded, "Loading your tasks\u{2026}")
    }

    @ViewBuilder private func section(_ title: String, _ tasks: [TaskItem]) -> some View {
        if !tasks.isEmpty {
            Section(title) {
                ForEach(tasks) { TaskRow(store: store, task: $0, showDate: title != "Today" && title != "Done today") }
            }
        }
    }
}

struct TaskRow: View {
    let store: CalendarStore
    let task: TaskItem
    let showDate: Bool
    @State private var editingDate = false
    @State private var showingDetails = false
    /// Count the swipe actions, for a tap you can feel with each.

    var body: some View {
        HStack(spacing: 10) {
            DoneButton(done: task.isCompleted) { store.setDone(task, !task.isCompleted) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    PriorityBadge(priority: task.priority)
                    Text(task.title).strikethrough(task.isCompleted)
                }
                HStack(spacing: 6) {
                    if let due = task.due {
                        if showDate { Text(due.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) }
                        if task.dueHasTime { Text(due.formatted(date: .omitted, time: .shortened)) }
                    }
                    if task.repeats { Image(systemName: "repeat").accessibilityLabel("Repeats") }
                    if !task.alarms.isEmpty { Image(systemName: "bell").accessibilityLabel("Has reminders") }
                    Text(task.list)
                }
                .font(.caption)
                .foregroundStyle(task.isOverdue(now: .now, calendar: .current) ? .red : .secondary)
            }
            Spacer()
            if !task.isCompleted {
                Button { editingDate = true } label: {
                    Image(systemName: task.due == nil ? "calendar.badge.plus" : "calendar")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(task.due == nil ? "Add a date" : "Change the date")
                .popover(isPresented: $editingDate) {
                    DueEditor(due: task.due, hasTime: task.dueHasTime) { due, hasTime in
                        store.setDue(task, due, hasTime: hasTime)
                    }
                }
            }
        }
        .opacity(task.isCompleted ? 0.5 : 1)
        .padding(.vertical, 2)
        // Tapping anywhere but the check and date buttons opens the details.
        .contentShape(Rectangle())
        .onTapGesture { showingDetails = true }
        .sheet(isPresented: $showingDetails) { TaskDetailView(store: store, task: task) }
        // Drag onto a free stretch to block out time for it.
        .draggable(task.id) { Label(task.title, systemImage: "checklist").padding(6) }
        // Swipe right to check it off; swipe left to put it off a day or delete it
        // (the undo banner brings a deleted task back).
        .swipeActions(edge: .leading) {
            Button { store.setDone(task, !task.isCompleted) } label: {
                Label(task.isCompleted ? "Not Done" : "Done", systemImage: task.isCompleted ? "arrow.uturn.backward" : "checkmark")
            }
            .tint(task.isCompleted ? .gray : .green)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { store.delete(task) } label: { Label("Delete", systemImage: "trash") }
            if !task.isCompleted {
                Button { store.setDue(task, tomorrow, hasTime: task.dueHasTime) } label: {
                    Label("Tomorrow", systemImage: "arrow.turn.up.right")
                }
                .tint(.orange)
            }
        }
        .contextMenu {
            Button("Show Details") { showingDetails = true }
            Button(task.isCompleted ? "Mark Not Done" : "Mark Done") { store.setDone(task, !task.isCompleted) }
            if !task.isCompleted {
                Button(task.due == nil ? "Add Date\u{2026}" : "Change Date\u{2026}") { editingDate = true }
                PriorityMenu(current: task.priority) { store.setPriority(task, $0) }
            }
        }
    }

    /// Tomorrow, at the same time of day when the task has one.
    private var tomorrow: Date { QuickDates.tomorrow(keeping: task.due, hasTime: task.dueHasTime, now: .now) }
}

/// Everything about a task, editable: notes, link, list, date, repeat, priority.
struct TaskDetailView: View {
    let store: CalendarStore
    let task: TaskItem
    @State private var draft: CalendarStore.TaskDraft
    @State private var askingDelete = false
    @State private var pickingAlarm = false
    @State private var alarmDate = Date.now.addingTimeInterval(3600)
    @Environment(\.dismiss) private var dismiss

    init(store: CalendarStore, task: TaskItem) {
        self.store = store
        self.task = task
        _draft = State(initialValue: store.draft(for: task) ?? CalendarStore.TaskDraft(title: task.title))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $draft.title)
                    TextField("Notes", text: $draft.notes, axis: .vertical).lineLimit(2...8)
                    TextField("Link", text: $draft.link)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }
                Section {
                    Toggle("Date", isOn: Binding(
                        get: { draft.due != nil },
                        set: { draft.due = $0 ? (draft.due ?? Calendar.current.startOfDay(for: .now)) : nil }))
                    if let due = draft.due {
                        DatePicker("Day", selection: Binding(get: { due }, set: { draft.due = $0 }), displayedComponents: .date)
                        Toggle("Time", isOn: $draft.hasTime)
                        if draft.hasTime {
                            DatePicker("At", selection: Binding(get: { due }, set: { draft.due = $0 }), displayedComponents: .hourAndMinute)
                        }
                    }
                    Picker("Repeat", selection: $draft.repeats) {
                        ForEach(CalendarStore.Repeat.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                Section {
                    ForEach(draft.alarms, id: \.self) { alarm in
                        HStack {
                            Label(alarm.label, systemImage: "bell")
                            Spacer()
                            Button { draft.alarms.removeAll { $0 == alarm } } label: { Image(systemName: "minus.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                                .accessibilityLabel("Remove reminder")
                        }
                    }
                    Menu {
                        if draft.due != nil {
                            ForEach([0, 5, 15, 30, 60, 180, 1440, 2880, 10080], id: \.self) { minutes in
                                let alarm = CalendarStore.TaskAlarm.before(minutes: minutes)
                                Button(alarm.label) { if !draft.alarms.contains(alarm) { draft.alarms.append(alarm) } }
                            }
                            Divider()
                        }
                        Button("Pick a Date and Time\u{2026}") {
                            alarmDate = draft.due.map { $0.addingTimeInterval(-3600) } ?? .now.addingTimeInterval(3600)
                            pickingAlarm = true
                        }
                    } label: {
                        Label("Add Reminder", systemImage: "bell.badge")
                    }
                    if pickingAlarm {
                        DatePicker("Remind me", selection: $alarmDate)
                        HStack {
                            Button("Cancel") { pickingAlarm = false }
                            Spacer()
                            Button("Add") {
                                draft.alarms.append(.at(alarmDate))
                                pickingAlarm = false
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .buttonStyle(.borderless)
                    }
                } header: {
                    Text("Reminders")
                } footer: {
                    Text(draft.due == nil
                         ? "Give the task a date to be reminded before it, or pick an exact time."
                         : "Saved in Reminders, so they go off on every device, even when Daybook isn\u{2019}t open. For a task with no time, \u{201C}before\u{201D} counts back from 9 AM.")
                }
                Section {
                    Picker("Priority", selection: $draft.priority) {
                        ForEach(Priority.allCases.reversed(), id: \.self) { Text($0.name).tag($0) }
                    }
                    Picker("List", selection: $draft.listID) {
                        ForEach(store.reminderLists) { list in
                            Text(list.account.isEmpty ? list.title : "\(list.title) (\(list.account))").tag(list.id)
                        }
                    }
                }
                Section {
                    Button("Delete Task", role: .destructive) { askingDelete = true }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if store.save(draft, for: task) { dismiss() } }
                        .disabled(draft.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("Delete \u{201C}\(task.title)\u{201D}?", isPresented: $askingDelete, titleVisibility: .visible) {
                Button("Delete Task", role: .destructive) {
                    store.delete(task)
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 560)
        #endif
    }
}

#if os(macOS)
/// "Spotify · $11.99 monthly · renews Sat, Oct 10", with Not a Subscription.
struct SubscriptionRow: View {
    let store: CalendarStore
    let sub: Bills.Subscription
    @State private var editing = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "creditcard").foregroundStyle(Color(hex: "#8E5BD7"))
            VStack(alignment: .leading, spacing: 2) {
                Text(sub.merchant)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let next = sub.nextRenewal {
                Text(Countdown.label(until: next, now: .now)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button("Edit") { editing = true }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .popover(isPresented: $editing, arrowEdge: .trailing) { BillEditor(store: store, sub: sub) }
            Button("Remove") { store.ignoreBill(sub.merchant) }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .help("Cancelled, or not a subscription: stop tracking \(sub.merchant), now and after future scans")
        }
        .opacity(sub.nextRenewal == nil ? 0.6 : 1)
    }

    private var detail: String {
        var parts: [String] = []
        if let amount = sub.amount { parts.append(Bills.dollars(amount) + (sub.cadence.map { " \($0.rawValue)" } ?? "")) }
        if let next = sub.nextRenewal {
            parts.append("renews " + next.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
        } else {
            parts.append("no charge lately, may be cancelled")
        }
        return parts.joined(separator: " \u{00B7} ")
    }
}

/// Sets a subscription's amount, how often it bills, and its next renewal, when
/// the emails got it wrong or didn't say.
struct BillEditor: View {
    let store: CalendarStore
    let sub: Bills.Subscription
    @State private var amount: String
    @State private var cadence: Bills.Cadence
    @State private var hasDate: Bool
    @State private var next: Date
    @Environment(\.dismiss) private var dismiss

    init(store: CalendarStore, sub: Bills.Subscription) {
        self.store = store
        self.sub = sub
        _amount = State(initialValue: sub.amount.map { String(format: "%.2f", $0) } ?? "")
        _cadence = State(initialValue: sub.cadence ?? .monthly)
        _hasDate = State(initialValue: sub.nextRenewal != nil)
        _next = State(initialValue: sub.nextRenewal ?? Calendar.current.startOfDay(for: .now))
    }

    /// "$11.99", "11.99" or "1,299" -> the number.
    private var parsedAmount: Double? {
        Double(amount.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        Form {
            Section {
                TextField("Amount", text: $amount, prompt: Text("11.99"))
                Picker("Bills", selection: $cadence) {
                    Text("Weekly").tag(Bills.Cadence.weekly)
                    Text("Monthly").tag(Bills.Cadence.monthly)
                    Text("Every 3 months").tag(Bills.Cadence.quarterly)
                    Text("Yearly").tag(Bills.Cadence.yearly)
                }
                Toggle("Next renewal", isOn: $hasDate)
                if hasDate {
                    DatePicker("Renews on", selection: $next, displayedComponents: .date)
                }
            } header: {
                Text(sub.merchant)
            } footer: {
                Text("Your changes win over what Daybook reads in the emails, and stay after the weekly scan. A renewal date rolls forward on its own each cycle.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 340)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    store.editBill(sub.merchant, amount: parsedAmount, cadence: cadence, nextRenewal: hasDate ? next : nil)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!amount.isEmpty && parsedAmount == nil)
            }
            .padding(12)
        }
    }
}

/// "Dr. Smith · “Research position” · 6 days", with Follow Up and Got a Reply.
struct WaitingRow: View {
    let store: CalendarStore
    let item: FollowUps.Waiting

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "paperplane").foregroundStyle(item.days >= 7 ? Color.orange : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.to.joined(separator: ", ")).lineLimit(1)
                Text("\u{201C}\(item.subject)\u{201D} \u{00B7} \(item.account) \u{00B7} \(item.days) days")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("Follow Up") { store.followUp(item) }
                .help("Adds a task, due today, to follow up")
            Button("Got a Reply") { store.dismiss(item) }
                .help("Stop showing this one")
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
    }
}
#endif

/// Picks a day, and optionally a time, for a task. "Remove Date" makes it undated.
struct DueEditor: View {
    let onSave: (Date?, Bool) -> Void
    @State private var date: Date
    @State private var hasTime: Bool
    private let hadDate: Bool
    @Environment(\.dismiss) private var dismiss

    init(due: Date?, hasTime: Bool, onSave: @escaping (Date?, Bool) -> Void) {
        self.onSave = onSave
        hadDate = due != nil
        // No date yet: start on today at the next hour, in case a time is wanted.
        let calendar = Calendar.current
        let nextHour = calendar.nextDate(after: .now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? .now
        _date = State(initialValue: due ?? nextHour)
        _hasTime = State(initialValue: hasTime)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DatePicker("Day", selection: $date, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            Toggle("At a specific time", isOn: $hasTime.animation())
            if hasTime {
                DatePicker("Time", selection: $date, displayedComponents: .hourAndMinute)
            }
            HStack {
                if hadDate {
                    Button("Remove Date", role: .destructive) { finish(nil) }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { finish(hasTime ? date : Calendar.current.startOfDay(for: date)) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 300)
        .presentationDetents([.large])
    }

    private func finish(_ due: Date?) {
        onSave(due, hasTime && due != nil)
        dismiss()
    }
}

struct QuickAddField: View {
    let store: CalendarStore
    /// Used when nothing is picked and the text names no date.
    var defaultDate: Date? = nil
    /// Goes up to put the cursor here.
    var focusRequest = 0
    @State private var text = ""
    @State private var picked: (due: Date, hasTime: Bool)?
    @State private var picking = false
    @State private var makingEvent = false
    @FocusState private var typing: Bool

    var body: some View {
        let parsed = QuickAdd.parse(text)
        HStack {
            // Switches between adding a task and adding a calendar event.
            Button { makingEvent.toggle() } label: {
                Image(systemName: makingEvent ? "calendar.circle.fill" : "plus.circle.fill").font(.title3)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tint)
            .help(makingEvent ? "Adding an event. Click to add a task instead." : "Adding a task. Click to add an event instead.")
            .accessibilityLabel(makingEvent ? "Adding an event" : "Adding a task")
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .focused($typing)
                .onSubmit(add)
                #if os(iOS)
                .submitLabel(.done)
                #endif
            // What the task will be due: picked, else typed, else this view's day.
            if let picked {
                Text(Self.label(picked.due, hasTime: picked.hasTime)).font(.caption).foregroundStyle(.tint)
            } else if !text.isEmpty, let due = parsed.due {
                Text(Self.label(due, hasTime: parsed.hasTime)).font(.caption).foregroundStyle(.secondary)
            }
            Button { picking = true } label: {
                Image(systemName: picked == nil ? "calendar.badge.plus" : "calendar.badge.checkmark")
            }
            .buttonStyle(.borderless)
            .help("Pick a date")
            .popover(isPresented: $picking) {
                DueEditor(due: picked?.due ?? defaultDate, hasTime: picked?.hasTime ?? false) { due, hasTime in
                    picked = due.map { ($0, hasTime) }
                }
            }
            #if os(iOS)
            // While typing: a way out of the keyboard without adding the task.
            if typing {
                if !text.isEmpty {
                    Button { text = ""; picked = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear")
                }
                Button("Done") { typing = false }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            #endif
        }
        .animation(.snappy(duration: 0.2), value: typing)
        .padding(.vertical, 4)
        #if os(iOS)
        // Common dates, above the keyboard, so there's no need to type "friday".
        .toolbar {
            ToolbarItem(placement: .keyboard) {
                if typing { dateChips }
            }
        }
        #endif
        .onChange(of: focusRequest, initial: true) {
            guard focusRequest > 0 else { return }
            // Once the app is open and on this tab (any sooner and iOS ignores it).
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                typing = true
            }
        }
    }

    #if os(iOS)
    private var dateChips: some View {
        let calendar = Calendar.current
        let choices = QuickDates.choices(now: .now, calendar: calendar)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(choices, id: \.name) { name, date in
                    let chosen = picked.map { calendar.isDate($0.due, inSameDayAs: date) && !$0.hasTime } == true
                    Button(name) { picked = chosen ? nil : (date, false) }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(chosen ? .accentColor : .secondary)
                        .fontWeight(chosen ? .semibold : .regular)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                }
                Button { picking = true } label: { Label("Pick a Date", systemImage: "calendar") }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(.secondary)
            }
            .controlSize(.small)
        }
    }
    #endif

    private var placeholder: String {
        let kind = makingEvent ? "an event" : "a task"
        if let defaultDate {
            return "Add \(kind) for \(defaultDate.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))"
        }
        return makingEvent ? "Add an event: \u{201C}coffee with Sam thu 2pm\u{201D}" : "Add a task: \u{201C}submit report friday 3pm\u{201D}"
    }

    private func add() {
        if makingEvent {
            store.addEvent(text, picked: picked, day: defaultDate)
        } else if let picked {
            store.addTask(text, due: picked.due, hasTime: picked.hasTime)
        } else if QuickAdd.parse(text).due == nil, let defaultDate {
            store.addTask(text, due: defaultDate, hasTime: false)
        } else {
            store.addTask(text)
        }
        text = ""
        picked = nil
    }

    static func label(_ due: Date, hasTime: Bool) -> String {
        hasTime ? due.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                : due.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

// MARK: Calendars and permission

struct CalendarFilter: View {
    @Bindable var store: CalendarStore

    var body: some View {
        Menu {
            if let focus = CalendarStore.focusCalendars {
                Section("Focus filter on: \(focus.count) \(focus.count == 1 ? "calendar" : "calendars") showing") {}
            }
            ForEach(Dictionary(grouping: store.calendars, by: \.account).sorted { $0.key < $1.key }, id: \.key) { account, calendars in
                Section(account.isEmpty ? "Other" : account) {
                    ForEach(calendars) { info in
                        Toggle(info.title, isOn: Binding(
                            get: { !store.hiddenCalendars.contains(info.id) },
                            set: { shown in
                                if shown { store.hiddenCalendars.remove(info.id) } else { store.hiddenCalendars.insert(info.id) }
                            }))
                    }
                }
            }
        } label: {
            Label("Calendars", systemImage: "calendar")
        }
        .help("Choose which calendars to show")
    }
}

struct PermissionView: View {
    let store: CalendarStore

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "calendar.badge.checkmark").font(.system(size: 44)).foregroundStyle(.tint)
            Text("Daybook needs access to Calendars and Reminders").font(.title3.weight(.semibold))
            Text("It shows every calendar in one place, and keeps your tasks in Reminders so they sync between your Mac and iPhone.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            if store.eventAccess == .denied {
                Button("Open Privacy Settings") { CalendarStore.openPrivacySettings() }
            } else {
                Button("Allow Access") { Task { await store.requestAccess() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Morning brief (text)

/// The morning brief as text, as the scheduled task posts it to Reminders for the
/// iPhone, which shows it when the drawn page didn't come too. (The Mac shows the
/// page from its file; see BriefView.swift.)
struct BriefTextView: View {
    let markdown: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(BriefMarkdown.blocks(markdown).enumerated()), id: \.offset) { _, block in
                    view(for: block)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func view(for block: BriefMarkdown.Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(level == 1 ? .title2.weight(.semibold) : .headline)
                .padding(.top, level == 1 ? 0 : 10)
        case .bullet(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\u{2022}").foregroundStyle(.secondary)
                Text(Self.inline(text))
            }
        case .numbered(let number, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(number).").monospacedDigit().foregroundStyle(.secondary)
                Text(Self.inline(text))
            }
        case .paragraph(let text):
            Text(Self.inline(text))
        }
    }

    /// Bold, italics and links within a line.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }

    /// "Today", "Yesterday", or "Mon, Oct 5" for a brief's "2026-10-05".
    static func label(_ key: String) -> String {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return key }
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

/// Today's brief, as it pops up once a day.
struct BriefPopup: View {
    let brief: CalendarStore.PostedBrief
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            briefView(brief)
                .navigationTitle(BriefMarkdown.isWeekly(brief.markdown) ? "Week Ahead" : "Morning Brief")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Got It") { dismiss() } }
                }
        }
    }
}

/// Every brief Daybook has (the last two weeks), newest first, from the sun button.
struct BriefHistoryView: View {
    let briefs: [CalendarStore.PostedBrief]
    /// The Daybook list in Reminders hasn't been read yet.
    var loading = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(briefs) { brief in
                NavigationLink {
                    briefView(brief)
                        .navigationTitle(BriefTextView.label(brief.date))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(BriefTextView.label(brief.date) + (BriefMarkdown.isWeekly(brief.markdown) ? " \u{00B7} Week ahead" : ""))
                            .font(.body.weight(.medium))
                        // The brief's headline, as a preview.
                        if case .heading(_, let headline)? = BriefMarkdown.blocks(brief.markdown).first {
                            Text(BriefTextView.inline(headline)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
            .overlay {
                if briefs.isEmpty && loading {
                    ProgressView("Loading briefs\u{2026}")
                } else if briefs.isEmpty {
                    ContentUnavailableView("No briefs yet", systemImage: "sun.horizon",
                                           description: Text("The morning brief shows up here after it runs on your Mac."))
                }
            }
            .navigationTitle("Briefs")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// A brief as the iPhone shows it: the drawn page when there is one (see
/// BriefPageView), else the text.
@MainActor @ViewBuilder private func briefView(_ brief: CalendarStore.PostedBrief) -> some View {
    #if os(iOS)
    BriefContent(brief: brief)
    #else
    BriefTextView(markdown: brief.markdown)
    #endif
}

extension View {
    /// A spinner in place of a view whose data hasn't arrived yet, so an empty
    /// list doesn't read as "nothing there".
    func loading(_ isLoading: Bool, _ label: String) -> some View {
        overlay {
            if isLoading {
                ProgressView(label)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
            }
        }
    }
}

extension Notification.Name {
    /// Asks the main window to show a view ("today", "time"...) or the brief.
    static let daybookShow = Notification.Name("daybookShow")
}
