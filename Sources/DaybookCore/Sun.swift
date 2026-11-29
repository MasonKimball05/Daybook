import Foundation

/// Sunrise and sunset, worked out from where you are and the date (the
/// standard sunrise equation, good to a minute or two), so nothing goes online.
public enum Sun {
    public struct Times: Codable, Sendable, Equatable {
        public let rise: Date
        public let set: Date
        /// Where they're for ("Birmingham, AL"), when it's known.
        public var place: String?

        public init(rise: Date, set: Date, place: String? = nil) {
            self.rise = rise
            self.set = set
            self.place = place
        }
    }

    /// The sunrise and sunset on `day` (in `calendar`'s time zone), or nil where
    /// the sun doesn't rise or doesn't set that day (far north or south).
    /// Longitude is east-positive, as Core Location gives it.
    public static func times(on day: Date, latitude: Double, longitude: Double, calendar: Calendar = .current) -> Times? {
        let rad = Double.pi / 180
        guard let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day) else { return nil }
        let julian = noon.timeIntervalSince1970 / 86400 + 2440587.5
        let n = (julian - 2451545.0 + 0.0008).rounded()
        let meanNoon = n - longitude / 360
        let anomaly = (357.5291 + 0.98560028 * meanNoon).truncatingRemainder(dividingBy: 360)
        let center = 1.9148 * sin(anomaly * rad) + 0.02 * sin(2 * anomaly * rad) + 0.0003 * sin(3 * anomaly * rad)
        let ecliptic = (anomaly + center + 180 + 102.9372).truncatingRemainder(dividingBy: 360)
        let transit = 2451545.0 + meanNoon + 0.0053 * sin(anomaly * rad) - 0.0069 * sin(2 * ecliptic * rad)
        let declination = asin(sin(ecliptic * rad) * sin(23.4397 * rad))
        // -0.833°: the sun's disc touching the horizon, with the air bending its light.
        let cosHour = (sin(-0.833 * rad) - sin(latitude * rad) * sin(declination)) / (cos(latitude * rad) * cos(declination))
        guard (-1...1).contains(cosHour) else { return nil }
        let hour = acos(cosHour) / rad / 360
        func date(_ j: Double) -> Date { Date(timeIntervalSince1970: (j - 2440587.5) * 86400) }
        return Times(rise: date(transit - hour), set: date(transit + hour))
    }
}
