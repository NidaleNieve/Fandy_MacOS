import SwiftUI
import AppKit
import FandyCore

struct ScheduleEditor: View {
    static func parseEntry(_ text: String, use24HourTime: Bool, endOfDay: Bool = false) throws -> Int {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if use24HourTime { return try ScheduleEngine.parseTime(input, allowEndOfDay: endOfDay) }
        if let value = try? ScheduleEngine.parseTime(input, allowEndOfDay: endOfDay) { return value }
        let suffix = input.suffix(2).uppercased()
        let fields = input.dropLast(2).trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard suffix == "AM" || suffix == "PM", fields.count == 2,
              (1...2).contains(fields[0].count), fields[1].count == 2,
              fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(fields[0]), (1...12).contains(hour),
              let minutes = Int(fields[1]), minutes < 60 else { throw ScheduleError("Invalid time.") }
        let value = (hour % 12 + (suffix == "PM" ? 12 : 0)) * 60 + minutes
        return endOfDay && value == 0 ? 1440 : value
    }
    static func displayTime(_ minute: Int, use24HourTime: Bool) -> String {
        guard !use24HourTime else { return ScheduleEngine.time(minute) }
        let hour = minute / 60 % 24
        let minutes = String(format: "%02d", minute % 60)
        return "\(hour % 12 == 0 ? 12 : hour % 12):\(minutes) \(hour < 12 ? "AM" : "PM")"
    }
    @Bindable var model: AppModel
    let profile: Profile
    @State private var day = 1
    @State private var start: String
    @State private var end: String
    private var use24: Bool { model.automation.preferences.use24HourTime }
    init(model: AppModel, profile: Profile) {
        self.model = model
        self.profile = profile
        let use24 = model.automation.preferences.use24HourTime
        _start = State(initialValue: Self.displayTime(510, use24HourTime: use24))
        _end = State(initialValue: Self.displayTime(990, use24HourTime: use24))
    }
    @State private var importing = false
    @State private var showingSchedule = false
    @State private var editing: WeeklyPeriod?
    @State private var pendingPeriods: [WeeklyPeriod]?
    @State private var pendingPauses: [SchedulePause] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("See Schedule", systemImage: "calendar") { showingSchedule = true }
                        .accessibilityIdentifier("schedule.overview")
                    Spacer()
                    Button("Import Schedule from Text…") { importing = true }
                }.buttonStyle(.borderless).controlSize(.small)
                Divider()
                HStack {
                    Picker("Day", selection: $day) { ForEach(1...7, id: \.self) { Text(ScheduleTextImport.days[$0 - 1]).tag($0) } }.labelsHidden().frame(width: 130)
                    TextField("Start", text: $start).frame(width: use24 ? 70 : 90)
                    Text("–")
                    TextField("End", text: $end).frame(width: use24 ? 70 : 90)
                    Spacer()
                    Button("Add") { add() }
                }
                ForEach(1...7, id: \.self) { weekday in
                    let rows = dayRows(weekday)
                    if !rows.isEmpty {
                        Text(ScheduleTextImport.days[weekday - 1]).font(.subheadline).bold()
                        ForEach(rows, id: \.id) { row in
                            HStack {
                                Toggle("\(Self.displayTime(row.start, use24HourTime: use24))–\(Self.displayTime(row.end, use24HourTime: use24))\(row.spill ? " · from previous day" : "")", isOn: Binding(get: { row.period.enabled }, set: { value in
                                    var incoming = row.period; incoming.enabled = value
                                    if value { model.reviewPeriods([incoming]) }
                                    else { var config = model.automation; if let index = config.periods.firstIndex(where: { $0.id == incoming.id }) { config.periods[index] = incoming }; model.setAutomation(config) }
                                }))
                                Spacer()
                                Button("Edit") { editing = row.period }.buttonStyle(.borderless)
                                Button { model.removePeriod(row.period.id) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help("Remove entire time range")
                            }.font(.caption)
                        }
                    }
                }
                Divider()
                DisclosureGroup("Pause Schedule") {
                    PauseScheduleEditor(model: model, profile: profile).padding(.top, 8)
                }
            }
        }.accessibilityIdentifier("profile.schedule")
        .onChange(of: use24) { old, new in
            if let value = try? Self.parseEntry(start, use24HourTime: old) { start = Self.displayTime(value, use24HourTime: new) }
            if let value = try? Self.parseEntry(end, use24HourTime: old, endOfDay: true) { end = Self.displayTime(value, use24HourTime: new) }
        }
        .sheet(isPresented: $showingSchedule) { WeeklyScheduleOverview(model: model) }
        .sheet(isPresented: $importing, onDismiss: finishPendingReview) {
            ScheduleTextSheet(model: model, onImport: { periods, pauses in pendingPeriods = periods; pendingPauses = pauses })
        }
        .sheet(item: $editing, onDismiss: finishPendingReview) { period in
            WeeklyPeriodEditor(model: model, period: period, onSave: { pendingPeriods = [$0]; pendingPauses = [] })
        }
    }
    private func finishPendingReview() {
        guard let incoming = pendingPeriods else { return }
        let pauses = pendingPauses; pendingPeriods = nil; pendingPauses = []
        model.reviewPeriods(incoming, pauses: pauses)
    }
    private struct Row {
        let period: WeeklyPeriod; let start: Int; let end: Int; let spill: Bool
        var id: String { "\(period.id):\(start):\(spill)" }
    }
    private func dayRows(_ day: Int) -> [Row] {
        let dayStart = (day - 1) * 1440, dayEnd = day * 1440
        return model.automation.periods.filter { $0.profileID == profile.id }.flatMap { period in
            period.segments.compactMap { segment in
                guard let clipped = segment.intersection(WeekSegment(start: dayStart, end: dayEnd)) else { return nil }
                return Row(period: period, start: clipped.start - dayStart, end: clipped.end - dayStart, spill: period.weekday != day)
            }
        }.sorted { $0.start < $1.start }
    }
    private func add() {
        do {
            let period = try WeeklyPeriod(profileID: profile.id, weekday: day,
                startMinute: Self.parseEntry(start, use24HourTime: use24),
                endMinute: Self.parseEntry(end, use24HourTime: use24, endOfDay: true))
            model.reviewPeriods([period])
        } catch { model.draftError = error.localizedDescription }
    }
}
struct WeeklyPeriodEditor: View {
    @Bindable var model: AppModel
    let period: WeeklyPeriod
    let onSave: (WeeklyPeriod) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var day: Int
    @State private var start: String
    @State private var end: String
    @State private var error: String?
    init(model: AppModel, period: WeeklyPeriod, onSave: @escaping (WeeklyPeriod) -> Void) {
        self.model = model; self.period = period; self.onSave = onSave
        _day = State(initialValue: period.weekday)
        let use24 = model.automation.preferences.use24HourTime
        _start = State(initialValue: ScheduleEditor.displayTime(period.startMinute, use24HourTime: use24))
        _end = State(initialValue: ScheduleEditor.displayTime(period.endMinute, use24HourTime: use24))
    }
    var body: some View {
        Form {
            Picker("Day", selection: $day) { ForEach(1...7, id: \.self) { Text(ScheduleTextImport.days[$0 - 1]).tag($0) } }
            TextField("Start", text: $start)
            TextField("End", text: $end)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }; Spacer()
                Button("Save") {
                    do {
                        var next = period; next.weekday = day
                        let use24 = model.automation.preferences.use24HourTime
                        next.startMinute = try ScheduleEditor.parseEntry(start, use24HourTime: use24)
                        if end != ScheduleEditor.displayTime(period.endMinute, use24HourTime: use24) {
                            next.endMinute = try ScheduleEditor.parseEntry(end, use24HourTime: use24, endOfDay: true)
                        }
                        try next.validate(profileIDs: Set(model.profiles.map(\.id)))
                        onSave(next); dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }.padding(20).frame(width: 350, height: 220)
    }
}
struct ScheduleTextSheet: View {
    @Bindable var model: AppModel
    let onImport: ([WeeklyPeriod], [SchedulePause]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Schedule from Text").font(.headline)
            Text("Copy the format prompt into your chatbot, add your schedule, then paste its JSON here. Fandy does not contact the chatbot.").font(.caption)
            Button("Copy Chatbot Prompt") { copy(ScheduleTextImport.prompt(profiles: model.profiles)) }
            TextEditor(text: $text).font(.system(.body, design: .monospaced)).frame(minHeight: 200)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                Button("Copy Errors") { copy(error) }
            }
            HStack {
                Button("Cancel") { dismiss() }; Spacer()
                Button("Review Import") {
                    do {
                        let incoming = try ScheduleTextImport.decode(text, profiles: model.profiles)
                        var config = model.automation; config.periods += incoming.periods; config.pauses += incoming.pauses
                        try config.validate(profileIDs: Set(model.profiles.map(\.id)), allowConflicts: true)
                        // The parent's onDismiss presents review only after this sheet is gone.
                        onImport(incoming.periods, incoming.pauses); dismiss()
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 580, height: 420)
    }
    private func copy(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
}
struct ScheduleConflictSheet: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Schedule Conflicts").font(.headline)
            if let review = model.scheduleReview, let incoming = review.remaining.first {
                Text("Adding \(name(incoming.profileID)) · \(ScheduleTextImport.days[incoming.weekday - 1]) \(time(incoming.startMinute))–\(time(incoming.endMinute))")
                Text("Override shortens the existing range. Skip leaves it unchanged and skips this incoming range.").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    ForEach(review.conflict) { conflict in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(name(conflict.incumbent.profileID)) currently takes priority").bold()
                            ForEach(Array(conflict.overlaps.enumerated()), id: \.offset) { _, segment in
                                Text(overlapDescription(segment)).font(.caption)
                            }
                            Button("Override") { model.overrideScheduleConflict(conflict.id) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                        Divider()
                    }
                }
                HStack {
                    Button("Cancel Import") { model.scheduleReview = nil }
                    Spacer()
                    Button("Skip") { model.resolveScheduleConflict(override: false) }
                    Button("Skip All") { model.resolveScheduleConflict(override: false, all: true) }
                    Button("Override All") { model.resolveScheduleConflict(override: true, all: true) }
                }
            }
        }.padding(20).frame(width: 540, height: 400)
    }
    private func time(_ minute: Int) -> String {
        ScheduleEditor.displayTime(minute, use24HourTime: model.automation.preferences.use24HourTime)
    }
    private func overlapDescription(_ segment: WeekSegment) -> String {
        let firstDay = segment.start / 1440, lastDay = (segment.end - 1) / 1440
        let endTime = time(segment.end % 1440 == 0 ? 1440 : segment.end % 1440)
        let endDay = firstDay == lastDay ? "" : ScheduleTextImport.days[lastDay] + " "
        return "\(ScheduleTextImport.days[firstDay]) · \(time(segment.start % 1440))–\(endDay)\(endTime)"
    }
    private func name(_ id: String) -> String {
        (model.profiles + (model.scheduleReview?.addedProfiles ?? [])).first { $0.id == id }?.name ?? "Profile"
    }
}
