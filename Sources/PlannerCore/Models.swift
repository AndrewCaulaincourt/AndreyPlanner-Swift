import Foundation

public enum PlannerError: Error, LocalizedError, Equatable {
    case invalid(String)
    case storage(String)
    case model(String)
    public var errorDescription: String? {
        switch self { case .invalid(let s), .storage(let s), .model(let s): return s }
    }
}

// Keep snake_case on disk: the Python 0.1/0.2 database remains compatible.
public struct TaskInput: Codable, Equatable, Sendable {
    public var title: String
    public var project: String
    public var result: String
    public var minutes: Int
    public var priority: Int
    public var due_date: String
    public init(title: String = "", project: String = "Личное", result: String = "",
                minutes: Int = 30, priority: Int = 2, due_date: String = "") {
        self.title = title; self.project = project; self.result = result
        self.minutes = minutes; self.priority = priority; self.due_date = due_date
    }
    public func validated() throws -> TaskInput {
        var t = self
        t.title = try Validation.text(title, name: "Задача", limit: 180, required: true)
        t.project = try Validation.text(project, name: "Проект", limit: 60)
        if t.project.isEmpty { t.project = "Личное" }
        t.result = try Validation.text(result, name: "Результат", limit: 1600)
        try Validation.integer(minutes, name: "Длительность", range: 5...480)
        try Validation.integer(priority, name: "Приоритет", range: 1...3)
        t.due_date = try Validation.day(due_date, optional: true)
        return t
    }
}

public struct PlannerTask: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var title: String
    public var project: String
    public var result: String
    public var minutes: Int
    public var priority: Int
    public var due_date: String
    public var status: String
    public var created_at: String
    public var updated_at: String
    public var completed_at: String?
    public init(id: Int64, input: TaskInput, status: String = "todo", created_at: String = "",
                updated_at: String = "", completed_at: String? = nil) {
        self.id = id; title = input.title; project = input.project; result = input.result
        minutes = input.minutes; priority = input.priority; due_date = input.due_date
        self.status = status; self.created_at = created_at; self.updated_at = updated_at
        self.completed_at = completed_at
    }
    public var input: TaskInput {
        TaskInput(title: title, project: project, result: result, minutes: minutes,
                  priority: priority, due_date: due_date)
    }
}

public struct Draft: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var status: String
    public var task_id: Int64?
    public var task: TaskInput
}
public struct ChatMessage: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var role: String
    public var content: String
    public var created_at: String
    public var drafts: [Draft]
    public init(id: Int64, role: String, content: String, created_at: String = "", drafts: [Draft] = []) {
        self.id = id; self.role = role; self.content = content
        self.created_at = created_at; self.drafts = drafts
    }
}
public struct PlanSettings: Codable, Equatable, Sendable {
    public var day: String
    public var start: String
    public var end: String
    public var focus: Int
    public var pause: Int
    public var project: String
    public var busy: String
    public init(day: String, start: String = "10:00", end: String = "12:00", focus: Int = 50,
                pause: Int = 10, project: String = "", busy: String = "") {
        self.day = day; self.start = start; self.end = end; self.focus = focus
        self.pause = pause; self.project = project; self.busy = busy
    }
}
public struct PlanBlock: Codable, Equatable, Sendable {
    public var kind: String
    public var start: String
    public var end: String
    public var minutes: Int
    public var title: String
    public var task_id: Int64?
    public var project: String?
}
public struct RemainingWork: Codable, Equatable, Sendable {
    public var task_id: Int64
    public var title: String
    public var minutes: Int
}
public struct DayPlan: Codable, Equatable, Sendable {
    public var day: String
    public var start: String
    public var end: String
    public var focus: Int
    public var pause: Int
    public var project: String
    public var busy: String
    public var blocks: [PlanBlock]
    public var remaining: [RemainingWork]
    public var work_minutes: Int
    public var remaining_minutes: Int
    public var saved_at: String
    public var settings: PlanSettings {
        PlanSettings(day: day, start: start, end: end, focus: focus, pause: pause, project: project, busy: busy)
    }
}
public struct ModelReply: Codable, Equatable, Sendable {
    public var reply: String
    public var tasks: [TaskInput]
}
public struct ModelHealth: Equatable, Sendable {
    public var connected: Bool
    public var ready: Bool
    public var message: String
    public init(connected: Bool = false, ready: Bool = false, message: String = "Связь ещё не проверена") {
        self.connected = connected; self.ready = ready; self.message = message
    }
}
public enum PlannerClock {
    public static func now() -> String { ISO8601DateFormatter().string(from: Date()) }
    public static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"; return f.string(from: date)
    }
    public static func time(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
    public static func date(_ day: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm"; f.isLenient = false
        return f.date(from: day + " 12:00")
    }
    public static func timestampDate(_ timestamp: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let date = f.date(from: timestamp) { return date }
        f.formatOptions.insert(.withFractionalSeconds)
        return f.date(from: timestamp)
    }
}
