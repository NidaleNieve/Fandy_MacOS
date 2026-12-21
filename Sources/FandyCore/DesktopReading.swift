import Foundation

/// Shared with the extension by source. No dependency on the fan service.
public struct DesktopReading: Codable, Sendable {
    public let at: Date
    public let cpu: Double?
    public let gpu: Double?
    public let estimatedCPU: Bool?
    public let estimatedGPU: Bool?
    public let cpuAverage: Double?
    public let gpuAverage: Double?
    public let estimatedCPUAverage: Bool?
    public let estimatedGPUAverage: Bool?
    public let trackpad: Double?
    public let airflowLeft: Double?
    public let airflowRight: Double?
    public let chipPeak: Double?
    public let fanPercent: [Int]?
    public let fans: [Int]
    public let profile: String
    public static let galleryRequested = Notification.Name("is.dsr.fandy.widget.galleryRequested")
    public static let timelineRequested = Notification.Name("is.dsr.fandy.widget.timelineRequested")
    public static let lifetime: TimeInterval = 900

    public init(at: Date, cpu: Double?, gpu: Double?, fans: [Int], profile: String,
                estimatedCPU: Bool = false, estimatedGPU: Bool = false,
                cpuAverage: Double? = nil, gpuAverage: Double? = nil,
                estimatedCPUAverage: Bool = false, estimatedGPUAverage: Bool = false,
                fanPercent: [Int]? = nil, trackpad: Double? = nil,
                airflowLeft: Double? = nil, airflowRight: Double? = nil, chipPeak: Double? = nil) {
        self.trackpad = trackpad
        self.airflowLeft = airflowLeft
        self.airflowRight = airflowRight
        self.chipPeak = chipPeak
        self.cpuAverage = cpuAverage
        self.gpuAverage = gpuAverage
        self.estimatedCPUAverage = estimatedCPUAverage
        self.estimatedGPUAverage = estimatedGPUAverage
        self.fanPercent = fanPercent
        self.estimatedCPU = estimatedCPU
        self.estimatedGPU = estimatedGPU
        self.at = at
        self.cpu = cpu
        self.gpu = gpu
        self.fans = fans
        self.profile = profile
    }

    public static func read(_ data: Data, now: Date) -> Self? {
        guard data.count < 2048, let sample = try? JSONDecoder().decode(Self.self, from: data),
              (0..<lifetime).contains(now.timeIntervalSince(sample.at)),
              sample.profile.count <= 80, sample.fans.count <= 8,
              sample.fanPercent.map({ $0.count == sample.fans.count && $0.allSatisfy { (0...100).contains($0) } }) ?? true,
              sample.fans.allSatisfy({ (0...30000).contains($0) }),
              [sample.cpu, sample.gpu, sample.cpuAverage, sample.gpuAverage,
               sample.trackpad, sample.airflowLeft, sample.airflowRight, sample.chipPeak].compactMap({ $0 }).allSatisfy({ $0 > 0 && $0 < 150 })
        else { return nil }
        return sample
    }

    public static var location: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "FandyGroup") as? String,
              !group.hasPrefix("."), group.hasSuffix(".is.dsr.fandy.readings") else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("desktop-v1.json")
    }
}

extension DesktopReading {
    /// Use the displayed integer for direction so fractional noise never starts a roll.
    public struct DisplayNumber: Equatable, Sendable {
        public let value: Int?
        public let text: String

        public init(_ value: Int?, prefix: String = "", suffix: String = "") {
            self.value = value
            text = value.map { prefix + String($0) + suffix } ?? "—"
        }

        public static func temperature(_ reading: Double?, estimated: Bool = false) -> Self {
            Self(reading.map { Int($0.rounded()) }, prefix: estimated ? "≈" : "", suffix: "°")
        }
    }
}
