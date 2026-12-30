import Foundation

@main struct ScheduleClient {
    static func main() {
        var failed = 0
        func same(_ got: String?, _ want: String?, _ line: Int = #line) { if got?.replacingOccurrences(of: "\u{202F}", with: " ") != want { failed += 1; print("FAILED \(line): \(got ?? "nil") instead of \(want ?? "nil")") } }
        let ny = TimeZone(identifier: "America/New_York")!, us = Locale(identifier: "en_US")
        func at(_ s: String) -> Date { try! Date(s, strategy: .iso8601) }
        let now = at("2026-12-28T12:30:00Z") // Monday, 7:30 AM in New York
        func say(_ raw: String?, here: TimeZone = ny, locale: Locale = us) -> String? { Schedule(raw, here: here, locale: locale, now: now)?.text }
        let start = "DTSTART;TZID=America/New_York:"

        // As Aside writes them.
        same(say(start + "20261225T080000\nRRULE:FREQ=DAILY;INTERVAL=1"), "Every day at 8:00 AM")
        same(say(start + "20270111T190000\nRRULE:FREQ=DAILY;COUNT=1"), "One time")
        same(say(start + "20270111T090000\nRRULE:FREQ=WEEKLY;BYDAY=MO;UNTIL=20270329T235900"), "Every Monday at 9:00 AM until Mar 29")
        same(say(start + "20261129T100000\r\nRRULE:FREQ=WEEKLY;INTERVAL=4;BYDAY=SU"), "Every 4 weeks on Sunday at 10:00 AM")
        same(say(start + "20261129T090000\nRRULE:FREQ=MONTHLY;INTERVAL=3;BYDAY=1FR;BYHOUR=09;BYMINUTE=0"), "Every 3 months on the first Friday at 9:00 AM")
        // Rules without a start, as before.
        same(say("FREQ=DAILY;BYHOUR=9;BYMINUTE=0"), "Every day at 9:00 AM")
        same(say("RRULE:FREQ=WEEKLY;BYDAY=FR,MO,TU,WE,TH;BYHOUR=8;BYMINUTE=30"), "Weekdays at 8:30 AM")
        same(say("FREQ=WEEKLY;BYDAY=SA,SU;BYHOUR=8"), "Weekends at 8:00 AM")
        same(say("FREQ=HOURLY;INTERVAL=2"), "Every 2 hours")
        same(say("FREQ=HOURLY;BYMINUTE=15"), "Every hour at 15 past")
        same(say("FREQ=MINUTELY;INTERVAL=30"), "Every 30 minutes")
        // What the start fills in, and more parts.
        same(say(start + "20261230T140500\nRRULE:FREQ=WEEKLY"), "Every Wednesday at 2:05 PM")
        same(say(start + "20261222T140000\nRRULE:FREQ=MONTHLY"), "Every month on the 22nd at 2:00 PM")
        same(say(start + "20261211T140000\nRRULE:FREQ=MONTHLY;BYMONTHDAY=1,11,-1"), "Every month on the 1st, 11th, and last day at 2:00 PM")
        same(say(start + "20261211T140000\nRRULE:FREQ=MONTHLY;BYDAY=FR;BYSETPOS=-1"), "Every month on the last Friday at 2:00 PM")
        same(say(start + "20260415T090000\nRRULE:FREQ=YEARLY"), "Every year on April 15 at 9:00 AM")
        same(say(start + "20261228T090000\nRRULE:FREQ=DAILY;BYHOUR=9,17;COUNT=5"), "Every day at 9:00 AM and 5:00 PM, 5 times")
        same(say(start + "20261228T090000\nRRULE:FREQ=WEEKLY;BYDAY=TU,TH;UNTIL=20280105T045959Z"), "Every Tue, Thu at 9:00 AM until Jan 4, 2028")
        same(say(start + "20261228T090000"), "One time")
        // Another clock than yours, and yours by another name.
        same(say(start + "20261225T080000\nRRULE:FREQ=DAILY", here: TimeZone(identifier: "America/Los_Angeles")!), "Every day at 8:00 AM (New York time)")
        same(say("DTSTART:20261225T130000Z\nRRULE:FREQ=DAILY"), "Every day at 1:00 PM UTC")
        same(say(start + "20261225T080000\nRRULE:FREQ=DAILY", here: TimeZone(identifier: "America/Toronto")!), "Every day at 8:00 AM")
        same(say(start + "20261225T180000\nRRULE:FREQ=DAILY", locale: Locale(identifier: "en_GB")), "Every day at 18:00")
        // Nothing to say, and nothing it can say for sure: never the rule itself.
        same(say(nil), nil); same(say(" \n "), nil)
        for odd in ["whenever", "FREQ=SECONDLY", "FREQ=DAILY;BYEASTER=1", "FREQ=WEEKLY;BYDAY=XX", "FREQ=DAILY;INTERVAL=0", "FREQ=DAILY;BYHOUR=25", "FREQ=MONTHLY;BYDAY=6FR", "FREQ=MONTHLY;BYDAY=FR", "FREQ=MONTHLY;BYMONTHDAY=0",
                    "FREQ=DAILY\nEXDATE:20261230T080000", "FREQ=DAILY\nRRULE:FREQ=WEEKLY", "DTSTART;TZID=Mars/Base:20261225T080000\nRRULE:FREQ=DAILY", "DTSTART:soon\nRRULE:FREQ=DAILY", "FREQ=DAILY;COUNT=x", "FREQ=DAILY;UNTIL=later", "FREQ=DAILY;FREQ=WEEKLY", "FREQ=DAILY;BYMINUTE=5"] {
            same(say(odd), "Custom schedule")
        }

        // When, seen from the phone.
        let words = Words(zone: ny, locale: us, now: now)
        same(words.dayAndTime(at("2026-12-28T13:00:00Z")), "Today at 8:00 AM")
        same(words.dayAndTime(at("2026-12-29T04:59:00Z")), "Today at 11:59 PM")
        same(words.dayAndTime(at("2026-12-29T05:00:00Z")), "Tomorrow at 12:00 AM")
        same(words.dayAndTime(at("2027-01-03T15:00:00Z")), "Sunday at 10:00 AM")
        same(words.dayAndTime(at("2027-01-04T15:00:00Z")), "Mon, Jan 4 at 10:00 AM")
        same(words.day(at("2028-02-01T15:00:00Z")), "Feb 1, 2028")

        // Groups and filters.
        func r(_ id: String, _ status: String, next: String? = nil, last: String? = nil, run: String = "idle", rule: String? = "FREQ=DAILY;BYHOUR=8", prompt: String = "") -> Routine {
            Routine(id: id, name: "Routine " + id, prompt: prompt, schedule: rule, status: status, nextRunAt: next, lastRun: last.map { .init(id: "s" + id, status: run, updatedAt: $0) }, runs: last == nil ? 0 : 1)
        }
        let once = start + "20270111T190000\nRRULE:FREQ=DAILY;COUNT=1"
        var list = RoutineList(routines: [
            r("later", "active", next: "2027-01-12T00:00:00.000Z", rule: once), r("done-old", "completed", last: "2026-12-16T14:00:19.000Z", run: "errored", rule: once), r("sunday", "active", next: "2027-01-03T15:00:00Z"),
            r("tomorrow", "active", next: "2026-12-29T13:00:00Z"), r("due", "active", next: "2026-12-28T12:00:00Z", prompt: "Look for mangoes"), r("today", "active", next: "2026-12-28T13:00:00Z"), r("none", "active"),
            r("paused", "paused", next: "2026-12-28T13:00:00Z"), r("done", "completed", last: "2026-12-26T15:48:45.000Z", rule: once)], words: words)
        func shape(_ f: RoutineList.Filter = .all, _ search: String = "") -> String { list.groups(f, search: search).map { $0.title + ": " + $0.routines.map(\.id).joined(separator: " ") }.joined(separator: " | ") }
        same(shape(), "Today: due today | Tomorrow: tomorrow | This Week: sunday | Later: later | No Next Run: none | Paused: paused | Finished: done done-old")
        same(shape(.upcoming), "Today: due today | Tomorrow: tomorrow | This Week: sunday | Later: later | No Next Run: none")
        same(shape(.once), "Later: later | Finished: done done-old")
        same(shape(.repeating), "Today: due today | Tomorrow: tomorrow | This Week: sunday | No Next Run: none | Paused: paused")
        same(shape(.failed), "Finished: done-old"); same(shape(.paused), "Paused: paused")
        same(shape(.all, " MANGO "), "Today: due"); same(shape(.all, "one time"), "Later: later | Finished: done done-old"); same(shape(.paused, "mango"), "")
        same(list.filters.map(\.rawValue).joined(separator: " "), "All Upcoming Repeating One time Failed Paused Finished")
        list = RoutineList(routines: [r("a", "active", next: "2026-12-28T13:00:00Z")], words: words)
        same(list.filters.map(\.rawValue).joined(separator: " "), "All Upcoming Repeating")
        print(failed == 0 ? "ok" : "\(failed) failed"); exit(failed == 0 ? 0 : 1)
    }
}
