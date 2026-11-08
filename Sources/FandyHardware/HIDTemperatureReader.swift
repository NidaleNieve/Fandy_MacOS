import Foundation
import CSMC
public struct HIDTemperature: Codable, Sendable, Equatable {
    public var name: String; public var celsius: Double
    public init(name: String, celsius: Double) { self.name = name; self.celsius = celsius }
}
public enum HIDTemperatureReader {
    /// `nil` reads every temperature service; a set reads only those, saving a driver round trip per skipped service.
    public static func read(names: Set<String>? = nil) -> [HIDTemperature] {
        guard let values = fandy_hid_temperatures(names.map { $0 as NSSet as CFSet }) as? [[String: Any]] else { return [] }
        return values.compactMap { value in
            guard let name=value["name"] as? String, let celsius=value["celsius"] as? Double, celsius.isFinite, celsius>0,celsius<150 else { return nil }
            return HIDTemperature(name:name,celsius:celsius)
        }
    }
}
