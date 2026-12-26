import Foundation

/// Which zone the guide's times are shown in, and its days.
enum LiveTVTimeZone {
    /// The profile's `tv.timezone` once the viewer chose one; the device's
    /// zone until then. The server resolves an unset value to `UTC`, so
    /// "unset" is told by the setting's source, not by its value.
    ///
    /// A zone this device's database does not know by name is shown at the
    /// offset the server gave for it, so the times still agree with the
    /// profile's other devices instead of falling back to this device's zone.
    static func display(
        guideZone: String?, isSet: Bool, utcOffsetSeconds: Int? = nil, device: TimeZone = .current
    ) -> TimeZone {
        guard isSet, let guideZone else { return device }
        if let zone = TimeZone(identifier: guideZone) { return zone }
        return utcOffsetSeconds.flatMap { TimeZone(secondsFromGMT: $0) } ?? device
    }

    static func calendar(in zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    static func clock(_ date: Date, in zone: TimeZone, locale: Locale) -> String {
        let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: zone)
        let displayed = date.formatted(style)
        if displayed.contains(where: \.isNumber) { return displayed }

        // After a device language reset Foundation can return an empty
        // shortened time. Retry with the language's default region.
        let resolved = Locale(identifier: locale.language.maximalIdentifier)
        let retried = date.formatted(style.locale(resolved))
        if retried.contains(where: \.isNumber) { return retried }

        // Keep the guide clock usable even if the system has no time pattern.
        let calendar = calendar(in: zone)
        return String(format: "%02d:%02d", locale: locale,
                      calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    }

    /// Resolve the zone at the time of the listing. A guide window can
    /// straddle a daylight saving transition.
    static func label(for zone: TimeZone, at date: Date, device: TimeZone = .current) -> String? {
        guard zone != device else { return nil }
        return abbreviation(for: zone, at: date)
    }

    static func abbreviation(for zone: TimeZone, at date: Date) -> String {
        if zone.secondsFromGMT(for: date) == 0 { return "UTC" } // i18n-ignore: time zone abbreviation
        return zone.abbreviation(for: date) ?? zone.identifier
    }

    /// Whether two instants fall on the same calendar day in `zone`.
    static func isSameDay(_ a: Date, _ b: Date, in zone: TimeZone) -> Bool {
        calendar(in: zone).isDate(a, inSameDayAs: b)
    }
}
