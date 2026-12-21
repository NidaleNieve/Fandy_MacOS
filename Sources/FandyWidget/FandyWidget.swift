import AppIntents
import SwiftUI
import WidgetKit

enum TemperatureMode: String, AppEnum {
    case automatic, peak, average
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Temperatures"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .automatic: "Automatic", .peak: "Peak", .average: "Average"
    ]
}

enum FanModeChoice: String, AppEnum {
    case automatic, rpm, percent, hidden
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Fan speed"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .automatic: "Automatic", .rpm: "RPM", .percent: "Percentage", .hidden: "Hidden"
    ]
}

enum ExtraSensor: String, AppEnum {
    case trackpad, airflow, chip, hidden
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Extra sensor"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .trackpad: "Trackpad", .airflow: "Airflow (left / right)", .chip: "Chip peak", .hidden: "Hidden"
    ]
}

struct StatusOptions: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Fandy"
    @Parameter(title: "Show profile", default: true) var showProfile: Bool
    @Parameter(title: "Temperatures", default: .automatic) var temperatures: TemperatureMode
    @Parameter(title: "Extra sensor", default: .trackpad) var extraSensor: ExtraSensor
    @Parameter(title: "Fan speed", default: .automatic) var fans: FanModeChoice

    static var parameterSummary: some ParameterSummary {
        Switch(.widgetFamily) {
            Case(.systemSmall) {
                Summary {
                    \.$showProfile
                    \.$temperatures
                    \.$fans
                }
            }
            DefaultCase {
                Summary {
                    \.$showProfile
                    \.$extraSensor
                    \.$fans
                }
            }
        }
    }
}

struct StatusEntry: TimelineEntry {
    let date: Date
    let sample: DesktopReading?
    let options: StatusOptions
}

struct StatusProvider: AppIntentTimelineProvider {
    private func example(_ options: StatusOptions) -> StatusEntry {
        let now = Date()
        let sample = DesktopReading(at: now, cpu: 52, gpu: 44, fans: [2180, 2210], profile: "Cool Chassis",
            cpuAverage: 45, gpuAverage: 38, fanPercent: [21, 23], trackpad: 31, airflowLeft: 32, airflowRight: 34, chipPeak: 56)
        return StatusEntry(date: now, sample: sample, options: options)
    }
    func placeholder(in context: Context) -> StatusEntry { example(StatusOptions()) }
    private func latest(_ options: StatusOptions) -> StatusEntry {
        let now = Date()
        let value = DesktopReading.location.flatMap { try? Data(contentsOf: $0) }
            .flatMap { DesktopReading.read($0, now: now) }
        return StatusEntry(date: now, sample: value, options: options)
    }
    func snapshot(for configuration: StatusOptions, in context: Context) async -> StatusEntry {
        // When re-adding a cached widget macOS may only ask for a gallery snapshot.
        DistributedNotificationCenter.default().postNotificationName(DesktopReading.galleryRequested,
            object: nil, userInfo: nil, deliverImmediately: true)
        return context.isPreview ? example(configuration) : latest(configuration)
    }
    func timeline(for configuration: StatusOptions, in context: Context) async -> Timeline<StatusEntry> {
        DistributedNotificationCenter.default().postNotificationName(DesktopReading.timelineRequested,
            object: nil, userInfo: nil, deliverImmediately: true)
        return Self.timeline(startingWith: latest(configuration))
    }

    static func timeline(startingWith current: StatusEntry) -> Timeline<StatusEntry> {
        var entries = [current]
        if let sample = current.sample {
            entries.append(StatusEntry(date: sample.at.addingTimeInterval(DesktopReading.lifetime), sample: nil, options: current.options))
        }
        // Fandy requests fresh timelines. The expiry entry clears stale values on its own.
        return Timeline(entries: entries, policy: .never)
    }
}

struct StatusView: View {
    @Environment(\.widgetFamily) private var family
    let entry: StatusEntry
    private var sample: DesktopReading? { entry.sample }
    private var compact: Bool { family == .systemSmall }
    private var mode: FanModeChoice { entry.options.fans }
    private var averages: Bool { entry.options.temperatures == .average }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias Number = DesktopReading.DisplayNumber

    private func rolling(_ number: Number) -> some View {
        Text(verbatim: number.text)
            .contentTransition(reduceMotion || number.value == nil
                ? .identity : .numericText(value: Double(number.value ?? 0)))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: number.value)
    }

    private func readings(_ numbers: [Number]) -> some View {
        HStack(spacing: 0) {
            ForEach(numbers.indices, id: \.self) { index in
                if index > 0 { Text(" / ") }
                rolling(numbers[index])
            }
        }.accessibilityElement(children: .combine)
    }

    private var extra: (label: String, numbers: [Number])? {
        guard !compact, let sample else { return nil }
        switch entry.options.extraSensor {
        case .trackpad: return ("Trackpad", [.temperature(sample.trackpad)])
        case .airflow: return ("Airflow", [.temperature(sample.airflowLeft), .temperature(sample.airflowRight)])
        case .chip: return ("Chip peak", [.temperature(sample.chipPeak)])
        case .hidden: return nil
        }
    }

    private func temperature(cpu: Bool, average: Bool) -> some View {
        let reading = cpu ? (average ? sample?.cpuAverage : sample?.cpu) : (average ? sample?.gpuAverage : sample?.gpu)
        let estimated = cpu ? (average ? sample?.estimatedCPUAverage : sample?.estimatedCPU)
                            : (average ? sample?.estimatedGPUAverage : sample?.estimatedGPU)
        return rolling(.temperature(reading, estimated: estimated == true))
    }

    private var title: some View {
        HStack(spacing: 5) {
            Image(systemName: "fan.fill").foregroundStyle(.teal)
            if entry.options.showProfile {
                Text(sample?.profile ?? "Fandy").font(.headline).privacySensitive()
            } else { Text("Fandy").font(.headline) }
            Spacer(minLength: 0)
            if let extra {
                HStack(spacing: 5) {
                    Text(extra.label).font(.caption).foregroundStyle(.secondary)
                    readings(extra.numbers).font(.system(.headline, design: .rounded))
                }.layoutPriority(1).accessibilityElement(children: .combine)
            }
        }
    }

    private func sensor(_ label: String, cpu: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            temperature(cpu: cpu, average: averages)
                .font(.system(size: compact ? 24 : 28, weight: .medium, design: .rounded))
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private var temperatures: some View {
        if !compact {
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 3) {
                GridRow {
                    Text("°C").foregroundStyle(.secondary)
                    Text("Peak").foregroundStyle(.secondary)
                    Text("Avg").foregroundStyle(.secondary)
                }.font(.caption)
                ForEach(["CPU", "GPU"], id: \.self) { label in
                    GridRow {
                        Text(label).font(.caption.weight(.medium))
                        temperature(cpu: label == "CPU", average: false).fontWeight(.semibold)
                        temperature(cpu: label == "CPU", average: true).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                }
            }.font(.system(size: 22, weight: .medium, design: .rounded))
        } else {
            HStack(spacing: 6) {
                sensor("CPU °C", cpu: true)
                Spacer(minLength: 0)
                sensor("GPU °C", cpu: false)
            }
        }
    }

    private var compactFans: some View {
        let speeds = (mode == .percent ? sample?.fanPercent : sample?.fans) ?? []
        return HStack(spacing: 4) {
            readings(speeds.isEmpty ? [Number(nil)] : speeds.map { Number($0) }).font(.caption.weight(.medium))
            Text(mode == .percent ? "%" : "RPM").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var fanDetails: some View {
        let speeds = sample?.fans ?? []
        return VStack(spacing: 14) {
            if speeds.isEmpty { Text("—").foregroundStyle(.secondary) }
            ForEach(0..<min(speeds.count, 2), id: \.self) { index in
                let percent = sample?.fanPercent?[index]
                VStack(spacing: 3) {
                    HStack(spacing: 4) {
                        Text("Fan \(index + 1)").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if mode != .percent { rolling(Number(speeds[index], suffix: " RPM")).fontWeight(.medium) }
                        if mode != .rpm, let percent { rolling(Number(percent, suffix: "%")).foregroundStyle(.secondary) }
                    }.font(.caption)
                    if let percent {
                        GeometryReader { bounds in
                            Capsule().fill(.secondary.opacity(0.2))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(.teal).frame(width: bounds.size.width * CGFloat(percent) / 100)
                                }
                        }.frame(height: 4).accessibilityHidden(true)
                    }
                }.accessibilityElement(children: .combine)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 3) {
            title
            Spacer(minLength: 0)
            if compact {
                temperatures
                if mode != .hidden { Spacer(minLength: 0); compactFans }
            } else {
                HStack(spacing: 8) {
                    temperatures.frame(maxWidth: .infinity)
                    if mode != .hidden {
                        Divider().frame(height: 72)
                        fanDetails.frame(width: 126)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.76).monospacedDigit()
        .containerBackground(.background, for: .widget)
    }
}

@main struct FandyWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "FandyStatus", intent: StatusOptions.self, provider: StatusProvider()) { StatusView(entry: $0) }
            .configurationDisplayName("Fandy")
            .description("Temperatures, fan speed and selected profile.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}
