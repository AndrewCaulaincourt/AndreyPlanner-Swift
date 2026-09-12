import Foundation

public enum Validation {
    public static func text(_ value: String, name: String, limit: Int, required: Bool = false) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Match Python len for persisted fields rather than grapheme-cluster length.
        if (required && value.isEmpty) || value.unicodeScalars.count > limit || value.contains("\0") {
            throw PlannerError.invalid("Поле «\(name)»: от \(required ? 1 : 0) до \(limit) символов, без нулевого символа.")
        }
        return value
    }
    public static func integer(_ value: Int, name: String, range: ClosedRange<Int>) throws {
        guard range.contains(value) else {
            throw PlannerError.invalid("Поле «\(name)»: целое число от \(range.lowerBound) до \(range.upperBound).")
        }
    }
    public static func day(_ value: String, optional: Bool = false) throws -> String {
        if optional && value.isEmpty { return "" }
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
              bytes.enumerated().allSatisfy({ [4,7].contains($0.offset) || (48...57).contains($0.element) }) else {
            throw PlannerError.invalid("Дата должна иметь формат ГГГГ-ММ-ДД.")
        }
        let p = value.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, (1...9999).contains(p[0]), (1...12).contains(p[1]) else {
            throw PlannerError.invalid("Такой даты нет в календаре.")
        }
        let leap = (p[0] % 4 == 0 && p[0] % 100 != 0) || p[0] % 400 == 0
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...days[p[1]-1]).contains(p[2]) else { throw PlannerError.invalid("Такой даты нет в календаре.") }
        return value
    }
    public static func clock(_ value: String) throws -> Int {
        let bytes = Array(value.utf8)
        guard bytes.count == 5, bytes[2] == 58,
              bytes.enumerated().allSatisfy({ $0.offset == 2 || (48...57).contains($0.element) }) else {
            throw PlannerError.invalid("Время должно иметь формат ЧЧ:ММ.")
        }
        let h = Int(bytes[0]-48)*10+Int(bytes[1]-48), m = Int(bytes[3]-48)*10+Int(bytes[4]-48)
        guard h < 24, m < 60 else { throw PlannerError.invalid("Укажи время от 00:00 до 23:59.") }
        return h*60+m
    }
    public static func hhmm(_ value: Int) -> String { String(format: "%02d:%02d", value/60, value%60) }
}
public struct BusyInterval: Equatable, Sendable {
    public var start: Int; public var end: Int
    public init(_ start: Int, _ end: Int) { self.start = start; self.end = end }
}
public enum Scheduler {
    public static func busy(_ raw: String, start: Int, end: Int) throws -> [BusyInterval] {
        let raw = try Validation.text(raw, name: "Занятые интервалы", limit: 2000)
        var ranges: [BusyInterval] = []
        for line in raw.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let pieces = line.components(separatedBy: CharacterSet(charactersIn: "-–—"))
            guard pieces.count == 2 else { throw PlannerError.invalid("Занятые интервалы: один на строку, например 14:00–15:30.") }
            let a = try Validation.clock(pieces[0].trimmingCharacters(in: .whitespaces))
            let b = try Validation.clock(pieces[1].trimmingCharacters(in: .whitespaces))
            guard a < b else { throw PlannerError.invalid("Конец занятого интервала должен быть позже начала.") }
            let lo = max(a,start), hi = min(b,end)
            if lo < hi { ranges.append(BusyInterval(lo,hi)) }
        }
        var merged: [BusyInterval] = []
        for r in ranges.sorted(by: { ($0.start,$0.end) < ($1.start,$1.end) }) {
            if let last = merged.last, r.start <= last.end { merged[merged.count-1].end = max(last.end,r.end) }
            else { merged.append(r) }
        }
        return merged
    }
    public static func make(tasks: [PlannerTask], settings s: PlanSettings) throws -> DayPlan {
        let day = try Validation.day(s.day)
        let start = try Validation.clock(s.start), end = try Validation.clock(s.end)
        guard start < end else { throw PlannerError.invalid("Конец рабочего окна должен быть позже начала, в тот же день.") }
        try Validation.integer(s.focus,name: "Рабочий блок",range: 15...120)
        try Validation.integer(s.pause,name: "Перерыв",range: 0...60)
        let project = try Validation.text(s.project,name: "Проект",limit: 60)
        let busyText = try Validation.text(s.busy,name: "Занятые интервалы",limit: 2000)
        let busy = try busy(busyText, start: start, end: end)
        let candidates = tasks.filter { $0.status == "todo" && (project.isEmpty || $0.project == project) }.sorted {
            func key(_ t: PlannerTask) -> (Int,Int,String,Int64) {
                (t.due_date.isEmpty || t.due_date > day ? 1 : 0, t.priority,
                 t.due_date.isEmpty ? "9999-12-31" : t.due_date, t.id)
            }
            return key($0) < key($1)
        }
        var remaining: [Int64:Int] = [:]
        for t in candidates {
            _ = try t.input.validated()
            guard remaining[t.id] == nil else { throw PlannerError.invalid("Повторяющийся идентификатор задачи.") }
            remaining[t.id] = t.minutes
        }
        var slots: [BusyInterval] = [], cursor = start
        for r in busy {
            if cursor < r.start { slots.append(BusyInterval(cursor,r.start)) }
            cursor = r.end
        }
        if cursor < end { slots.append(BusyInterval(cursor,end)) }
        var blocks = busy.map { PlanBlock(kind: "busy",start: Validation.hhmm($0.start),end: Validation.hhmm($0.end),
            minutes: $0.end-$0.start,title: "Занято",task_id: nil,project: nil) }
        var index = 0
        for slot in slots {
            cursor = slot.start
            while cursor < slot.end && index < candidates.count {
                let t = candidates[index]
                let length = min(s.focus, remaining[t.id] ?? 0, slot.end-cursor)
                if length <= 0 { break }
                blocks.append(PlanBlock(kind: "work", start: Validation.hhmm(cursor), end: Validation.hhmm(cursor+length),
                                        minutes: length,title: t.title,task_id: t.id,project: t.project))
                remaining[t.id, default: 0] -= length
                cursor += length
                if remaining[t.id] == 0 { index += 1 }
                if s.pause > 0 && index < candidates.count && cursor < slot.end {
                    let stop = min(cursor+s.pause,slot.end)
                    blocks.append(PlanBlock(kind: "break",start: Validation.hhmm(cursor),end: Validation.hhmm(stop),
                                            minutes: stop-cursor,title: "Перерыв",task_id: nil,project: nil))
                    cursor = stop
                }
            }
        }
        blocks.sort { ($0.start,$0.end) < ($1.start,$1.end) }
        let leftovers = candidates.filter { remaining[$0.id, default:0] > 0 }.map {
            RemainingWork(task_id: $0.id,title: $0.title,minutes: remaining[$0.id, default:0])
        }
        return DayPlan(day: day,start: s.start,end: s.end,focus: s.focus,pause: s.pause,project: project,busy: busyText,
                       blocks: blocks,remaining: leftovers,work_minutes: blocks.filter{$0.kind == "work"}.reduce(0){$0+$1.minutes},
                       remaining_minutes: leftovers.reduce(0){$0+$1.minutes},saved_at: PlannerClock.now())
    }
}
