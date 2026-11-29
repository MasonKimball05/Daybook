import DaybookCore
import SwiftUI

/// The left column on the iPad and the Mac: things to glance at while the tabs
/// do the work. A small month (tap a day to open it), what's next,
/// the open time left today, tasks due, and the nearest countdown. Updates each
/// minute.
struct DayPanel: View {
    let store: CalendarStore
    /// A day tapped in the small month.
    let pick: (Date) -> Void
    @State private var month = Date.now
    @State private var picked = 0

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = context.date
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    miniMonth(now: now)
                    nextUp(now: now)
                    openTime(now: now)
                    tasksDue(now: now)
                    countdown(now: now)
                }
                .padding(.horizontal, 18)
                .padding(.top, 20)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
        .background(.background.secondary)
        .sensoryFeedback(.selection, trigger: picked)
    }

    // MARK: Month

    private func miniMonth(now: Date) -> some View {
        let grid = MonthGrid(containing: month)
        let calendar = Calendar.current
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(grid.month.formatted(.dateTime.month(.wide).year())).font(.headline)
                Spacer()
                Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Previous month")
                Button { shift(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Next month")
                    .padding(.leading, 10)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            Grid(horizontalSpacing: 2, verticalSpacing: 4) {
                GridRow {
                    ForEach(Array(["S", "M", "T", "W", "T", "F", "S"].enumerated()), id: \.offset) { _, letter in
                        Text(letter).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).frame(maxWidth: .infinity)
                    }
                }
                ForEach(grid.weeks, id: \.first) { week in
                    GridRow {
                        ForEach(week, id: \.self) { day in
                            dayButton(day, inMonth: calendar.isDate(day, equalTo: grid.month, toGranularity: .month),
                                      today: calendar.isDate(day, inSameDayAs: now))
                        }
                    }
                }
            }
        }
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            if abs(drag.translation.width) > abs(drag.translation.height) { shift(drag.translation.width < 0 ? 1 : -1) }
        })
        .sensoryFeedback(.selection, trigger: month)
    }

    private func dayButton(_ day: Date, inMonth: Bool, today: Bool) -> some View {
        let next = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        let busy = !store.events(from: day, to: next).filter { !$0.isAllDay }.isEmpty
        return Button { picked += 1; pick(day) } label: {
            VStack(spacing: 2) {
                Text(day.formatted(.dateTime.day()))
                    .font(.callout.weight(today ? .semibold : .regular))
                    .foregroundStyle(today ? Color.white : inMonth ? Color.primary : Color.secondary.opacity(0.6))
                    .frame(width: 28, height: 28)
                    .background(today ? Color.red : .clear, in: Circle())
                Circle().fill(busy && inMonth ? Color.accentColor : .clear).frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
    }

    private func shift(_ months: Int) {
        withAnimation(.snappy) { month = Calendar.current.date(byAdding: .month, value: months, to: month) ?? month }
    }

    // MARK: Glances

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content()
        }
    }

    @ViewBuilder private func nextUp(now: Date) -> some View {
        let calendar = Calendar.current
        let next = store.events
            .filter { !$0.isAllDay && $0.end > now && !store.isDone($0) && calendar.isDate($0.start, inSameDayAs: now) || (!$0.isAllDay && $0.start <= now && $0.end > now) }
            .min { $0.start < $1.start }
        section("Next up") {
            if let next {
                Text(next.title).font(.body.weight(.semibold)).lineLimit(2)
                Text(next.start <= now ? "Now, until \(next.end.formatted(date: .omitted, time: .shortened))"
                     : "\(next.start.formatted(date: .omitted, time: .shortened)) \u{00B7} in \(FreeTime.length(next.start.timeIntervalSince(now)))")
                    .font(.subheadline).foregroundStyle(next.start <= now ? Color.red : .secondary)
                if let place = next.place {
                    Label(place, systemImage: "mappin").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } else {
                Text("Nothing else today").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func openTime(now: Date) -> some View {
        let blocks = FreeTime.blocks(on: now, events: store.events.filter { !store.isDone($0) }, now: now)
        section("Open today") {
            if let longest = blocks.max(by: { $0.duration < $1.duration }) {
                Text("\(FreeTime.length(blocks.map(\.duration).reduce(0, +))) free").font(.body.weight(.semibold)).foregroundStyle(.green)
                Text("Longest \(longest.start.formatted(date: .omitted, time: .shortened))\u{2013}\(longest.end.formatted(date: .omitted, time: .shortened))")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                Text("No open time left").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func tasksDue(now: Date) -> some View {
        let calendar = Calendar.current
        let open = store.tasks.filter { !$0.isCompleted }
        let overdue = open.filter { $0.isOverdue(now: now, calendar: calendar) }.count
        let today = open.filter { task in
            (task.due.map { calendar.isDate($0, inSameDayAs: now) } ?? false) && !task.isOverdue(now: now, calendar: calendar)
        }.count
        if overdue + today > 0 {
            section("Tasks") {
                if overdue > 0 { Text("\(overdue) overdue").font(.body.weight(.semibold)).foregroundStyle(.red) }
                if today > 0 { Text("\(today) due today").font(overdue > 0 ? .subheadline : .body.weight(.semibold)) }
            }
        }
    }

    @ViewBuilder private func countdown(now: Date) -> some View {
        if let next = store.countdowns.first(where: { Calendar.current.startOfDay(for: $0.start) > Calendar.current.startOfDay(for: now) }) {
            section("Countdown") {
                Text(next.title).font(.body.weight(.semibold)).lineLimit(2)
                Text(Countdown.label(until: next.start, now: now)).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

#if os(iOS)
/// The day panel beside `content` when there's room (the iPad at full or half
/// width); just `content` on the iPhone and in narrow iPad windows. A view of its
/// own because the size class is only known inside a view, not in the App.
struct WithDayPanel<Content: View>: View {
    let store: CalendarStore
    let pick: (Date) -> Void
    @ViewBuilder let content: Content
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        HStack(spacing: 0) {
            if sizeClass == .regular {
                DayPanel(store: store, pick: pick).frame(width: 280)
                Divider().ignoresSafeArea()
                // Breathing room between the panel and the large titles.
                content.safeAreaPadding(.leading, 12)
            } else {
                content
            }
        }
    }
}
#endif
