import Foundation

/// When a routine runs, in words. Aside keeps it as an iCalendar rule ("DTSTART;TZID=…" and "RRULE:FREQ=…"), which is never shown.
struct Schedule: Equatable {
    let isOnce: Bool
    let text: String   // "Every Monday at 9:00 AM until Mar 29"

    /// Unknown parts give "Custom schedule", never a guess and never the rule itself. nil: it has no schedule.
    init?(_ raw: String?, here: TimeZone = .current, locale: Locale = .current, now: Date = .now) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard let rule = Rule(raw, here: here) else { (isOnce, text) = (false, "Custom schedule"); return }
        isOnce = rule.isOnce
        text = rule.isOnce ? "One time" : rule.words(Words(zone: rule.zone, locale: locale, now: now), here: here) ?? "Custom schedule"
    }
}

/// Dates the way you'd say them.
struct Words {
    var zone: TimeZone = .current, locale: Locale = .current, now: Date = .now

    private var calendar: Calendar { var c = Calendar(identifier: .gregorian); (c.timeZone, c.locale) = (zone, locale); return c }
    private func style(_ s: Date.FormatStyle) -> Date.FormatStyle { var s = s; (s.timeZone, s.locale, s.calendar) = (zone, locale, calendar); return s }

    func time(_ date: Date) -> String { date.formatted(style(.dateTime.hour().minute())) }
    func time(_ hour: Int, _ minute: Int) -> String {
        // On a day without a clock change, so every time of day exists.
        time(calendar.date(from: DateComponents(year: 2001, month: 1, day: 15, hour: hour, minute: minute)) ?? now)
    }

    /// "Today", "Tomorrow", "Friday", "Mon, Jan 11": with the year only when it is far away.
    func day(_ date: Date) -> String {
        switch days(to: date) {
        case 0: "Today"
        case 1: "Tomorrow"
        case -1: "Yesterday"
        case 2...6: date.formatted(style(.dateTime.weekday(.wide)))
        default: abs(date.timeIntervalSince(now)) > 300 * 86400 ? date.formatted(style(.dateTime.month().day().year()))
            : date.formatted(style(.dateTime.weekday().month().day()))
        }
    }
    func dayAndTime(_ date: Date) -> String { "\(day(date)) at \(time(date))" }
    func short(_ date: Date) -> String {
        abs(date.timeIntervalSince(now)) > 300 * 86400 ? date.formatted(style(.dateTime.month().day().year())) : date.formatted(style(.dateTime.month().day()))
    }
    func monthAndDay(_ month: Int, _ day: Int) -> String? {
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        return calendar.date(from: DateComponents(year: 2004, month: month, day: day))?.formatted(style(.dateTime.month(.wide).day()))
    }
    func days(to date: Date) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }
}

private struct Rule {
    var zone: TimeZone
    var start: DateComponents?          // as written: the clock in `zone`
    var parts: [String: String] = [:]
    var isOnce: Bool { parts["FREQ"] == nil || parts["COUNT"] == "1" }

    private static let known: Set<String> = ["FREQ", "INTERVAL", "COUNT", "UNTIL", "WKST", "BYDAY", "BYHOUR", "BYMINUTE", "BYSECOND", "BYMONTHDAY", "BYMONTH", "BYSETPOS"]
    private static let order = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]
    private static let short = ["MO": "Mon", "TU": "Tue", "WE": "Wed", "TH": "Thu", "FR": "Fri", "SA": "Sat", "SU": "Sun"]
    private static let full = ["MO": "Monday", "TU": "Tuesday", "WE": "Wednesday", "TH": "Thursday", "FR": "Friday", "SA": "Saturday", "SU": "Sunday"]
    private static let places = [1: "first", 2: "second", 3: "third", 4: "fourth", 5: "fifth", -1: "last"]

    init?(_ raw: String, here: TimeZone) {
        zone = here
        for line in raw.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            if line.uppercased().hasPrefix("DTSTART") {
                guard let colon = line.lastIndex(of: ":"), let (time, utc) = Self.moment(String(line[line.index(after: colon)...])) else { return nil }
                start = time
                if utc { zone = .gmt }
                for option in line[..<colon].split(separator: ";").dropFirst() where option.uppercased().hasPrefix("TZID=") {
                    guard let named = TimeZone(identifier: String(option.dropFirst(5))) else { return nil }
                    zone = named
                }
                continue
            }
            // Only one rule, and none of the lines that add or leave out single days.
            guard parts.isEmpty else { return nil }
            for entry in (line.uppercased().hasPrefix("RRULE:") ? String(line.dropFirst(6)) : line).split(separator: ";") {
                let pair = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
                guard pair.count == 2, Self.known.contains(pair[0]), !pair[1].isEmpty, parts[pair[0]] == nil else { return nil }
                parts[pair[0]] = pair[1]
            }
            guard parts["FREQ"] != nil else { return nil }
        }
        guard start != nil || !parts.isEmpty else { return nil }
    }

    /// "20270111T190000", with "Z" for UTC, or only a day.
    private static func moment(_ text: String) -> (DateComponents, utc: Bool)? {
        let utc = text.uppercased().hasSuffix("Z"), digits = text.filter(\.isASCII).filter(\.isNumber)
        guard digits.count == 8 || digits.count == 14 else { return nil }
        func n(_ from: Int, _ count: Int) -> Int { Int(digits.dropFirst(from).prefix(count)) ?? 0 }
        var c = DateComponents(year: n(0, 4), month: n(4, 2), day: n(6, 2))
        if digits.count == 14 { (c.hour, c.minute) = (n(8, 2), n(10, 2)) }
        return (c, utc)
    }

    private func numbers(_ key: String, _ range: ClosedRange<Int>) -> [Int]?? {
        guard let raw = parts[key] else { return .some(nil) }
        let all = raw.split(separator: ",").map { Int($0) }
        guard !all.isEmpty, all.allSatisfy({ $0.map(range.contains) ?? false }) else { return nil }
        return Set(all.compactMap { $0 }).sorted()
    }

    func words(_ say: Words, here: TimeZone) -> String? {
        guard let freq = parts["FREQ"], parts["BYSECOND"] ?? "0" == "0", let every = Int(parts["INTERVAL"] ?? "1"), every >= 1,
              let hours = numbers("BYHOUR", 0...23), let minutes = numbers("BYMINUTE", 0...59), let dates = numbers("BYMONTHDAY", -1...31),
              let months = numbers("BYMONTH", 1...12), let position = numbers("BYSETPOS", -1...5) else { return nil }
        guard (minutes?.count ?? 1) == 1, dates?.contains(0) != true else { return nil }
        let days = parts["BYDAY"]?.split(separator: ",").map(String.init), minute = minutes?.first ?? start?.minute
        func each(_ unit: String) -> String { every == 1 ? "Every \(unit)" : "Every \(every) \(unit)s" }

        var text: String, timed = true
        switch freq {
        case "MINUTELY", "HOURLY":
            guard days == nil, hours == nil, dates == nil, months == nil, position == nil else { return nil }
            timed = false
            text = each(freq == "HOURLY" ? "hour" : "minute")
            if freq == "HOURLY", let minute, minute > 0 { text += " at \(minute) past" }
        case "DAILY":
            guard dates == nil, months == nil, position == nil else { return nil }
            if let days {
                guard every == 1, let list = Self.list(days, every: 1) else { return nil }
                text = list
            } else { text = each("day") }
        case "WEEKLY":
            guard dates == nil, months == nil, position == nil else { return nil }
            if let days = days ?? startDay.map({ [$0] }) {
                guard let list = Self.list(days, every: every) else { return nil }
                text = list
            } else { text = each("week") }
        case "MONTHLY":
            guard months == nil else { return nil }
            text = each("month")
            if let days {
                guard dates == nil, days.count == 1, let name = Self.full[String(days[0].suffix(2))] else { return nil }
                let written = String(days[0].dropLast(2))
                guard (position?.count ?? 1) == 1, written.isEmpty != (position == nil),
                      let place = Self.places[written.isEmpty ? position![0] : Int(written) ?? 0] else { return nil }
                text += " on the \(place) \(name)"
            } else if let dates = dates ?? start?.day.map({ [$0] }) {
                guard position == nil else { return nil }
                text += " on the " + dates.sorted { ($0 < 0 ? 99 : $0) < ($1 < 0 ? 99 : $1) }.map { $0 < 0 ? "last day" : Self.nth($0) }.formatted(.list(type: .and).locale(Locale(identifier: "en")))
            }
        case "YEARLY":
            guard days == nil, position == nil, (months?.count ?? 1) == 1, (dates?.count ?? 1) == 1 else { return nil }
            text = each("year")
            if let month = months?.first ?? start?.month, let day = dates?.first ?? start?.day {
                guard let date = say.monthAndDay(month, day) else { return nil }
                text += " on \(date)"
            }
        default: return nil
        }

        if timed {
            if let hours = hours ?? start?.hour.map({ [$0] }) {
                text += " at " + hours.map { say.time($0, minute ?? 0) }.formatted(.list(type: .and).locale(Locale(identifier: "en")))
                // The clock it goes by, when that isn't yours right now.
                if zone.secondsFromGMT(for: say.now) != here.secondsFromGMT(for: say.now) {
                    text += zone == .gmt ? " UTC" : " (\((zone.identifier.split(separator: "/").last ?? "").replacingOccurrences(of: "_", with: " ")) time)"
                }
            } else if minutes != nil { return nil }
        }
        if let raw = parts["COUNT"] {
            guard let count = Int(raw), count > 0 else { return nil }
            text += ", \(count) times"
        }
        if let raw = parts["UNTIL"] {
            guard let (end, utc) = Self.moment(raw) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = utc ? .gmt : zone
            guard let date = calendar.date(from: end) else { return nil }
            text += " until \(say.short(date))"
        }
        return text
    }

    private var startDay: String? {
        guard let start else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(year: start.year, month: start.month, day: start.day)).map { Self.order[(calendar.component(.weekday, from: $0) + 5) % 7] }
    }

    private static func list(_ days: [String], every: Int) -> String? {
        guard !days.isEmpty, days.allSatisfy({ full[$0] != nil }) else { return nil }
        let set = Set(days), sorted = order.filter(set.contains)
        if every == 1 {
            if set.count == 7 { return "Every day" }
            if set == ["SA", "SU"] { return "Weekends" }
            if set == Set(order.prefix(5)) { return "Weekdays" }
        }
        let names = sorted.count == 1 ? full[sorted[0]]! : sorted.compactMap { short[$0] }.joined(separator: ", ")
        return every == 1 ? "Every \(names)" : "Every \(every) weeks on \(names)"
    }

    private static func nth(_ n: Int) -> String {
        let end = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return "\(n)\(end)"
    }
}

/// The routines as the screen shows them: what comes next first, then what rests.
struct RoutineList {
    enum Filter: String, CaseIterable { case all = "All", upcoming = "Upcoming", repeating = "Repeating", once = "One time", failed = "Failed", paused = "Paused", finished = "Finished" }
    struct Group: Equatable, Identifiable { let title: String, routines: [Routine]; var id: String { title } }

    let routines: [Routine]
    var words = Words()

    static func date(_ text: String?) -> Date? {
        text.flatMap { (try? Date($0, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date($0, strategy: .iso8601)) }
    }
    static func failed(_ routine: Routine) -> Bool { ["errored", "error", "failed"].contains(routine.lastRun?.status?.lowercased()) }

    func holds(_ filter: Filter, _ r: Routine) -> Bool {
        switch filter {
        case .all: true
        case .upcoming: r.status == "active"
        case .repeating: Schedule(r.schedule).map { !$0.isOnce } ?? false
        case .once: Schedule(r.schedule)?.isOnce ?? false
        case .failed: Self.failed(r)
        case .paused: r.status == "paused"
        case .finished: r.status == "completed"
        }
    }
    /// Only filters that would show something, so a tap never leads to an empty list.
    var filters: [Filter] { Filter.allCases.filter { f in f == .all || routines.contains { holds(f, $0) } } }

    func groups(_ filter: Filter = .all, search: String = "") -> [Group] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = routines.filter { r in
            holds(filter, r) && (term.isEmpty || [r.name, r.prompt, Schedule(r.schedule)?.text ?? ""].contains { $0.localizedCaseInsensitiveContains(term) })
        }
        let next = { (r: Routine) in Self.date(r.nextRunAt) ?? .distantFuture }, last = { (r: Routine) in Self.date(r.lastRun?.updatedAt) ?? .distantPast }
        var found: [String: [Routine]] = [:]
        for r in shown { found[title(r), default: []].append(r) }
        return ["Today", "Tomorrow", "This Week", "Later", "No Next Run", "Paused", "Finished"].compactMap { title in
            found[title].map { all in
                Group(title: title, routines: ["Paused", "Finished"].contains(title) ? all.sorted { last($0) > last($1) } : all.sorted { next($0) < next($1) })
            }
        }
    }

    private func title(_ r: Routine) -> String {
        if r.status == "paused" { return "Paused" }
        if r.status != "active" { return "Finished" }
        guard let date = Self.date(r.nextRunAt) else { return "No Next Run" }
        switch words.days(to: date) {
        case ...0: return "Today" // also one that is due: the Mac runs it when it wakes
        case 1: return "Tomorrow"
        case 2...6: return "This Week"
        default: return "Later"
        }
    }
}
