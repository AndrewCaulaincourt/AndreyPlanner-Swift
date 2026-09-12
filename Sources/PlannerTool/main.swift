import Foundation
import PlannerCore

// Explicit-path diagnostic harness. Never selects or modifies the user's real database implicitly.
@main struct PlannerTool {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count >= 2 else { throw PlannerError.invalid("Usage: PlannerTool plan-json INPUT | export DB | add DB INPUT | health") }
            switch args[1] {
            case "plan-json":
                guard args.count == 3 else { throw PlannerError.invalid("Input required") }
                struct Input:Decodable { var tasks:[PlannerTask]; var settings:PlanSettings }
                let input = try JSONDecoder().decode(Input.self,from:Data(contentsOf:URL(fileURLWithPath:args[2])))
                let plan = try Scheduler.make(tasks:input.tasks,settings:input.settings)
                print(String(decoding:try JSONEncoder().encode(plan),as:UTF8.self))
            case "export":
                guard args.count == 3 else { throw PlannerError.invalid("Database path required") }
                let store = try PlannerStore(url:URL(fileURLWithPath:args[2]),backupBeforeNative:false)
                print(String(decoding:try store.exportJSON(),as:UTF8.self))
            case "add":
                guard args.count == 4 else { throw PlannerError.invalid("Database and input path required") }
                let input = try JSONDecoder().decode(TaskInput.self,from:Data(contentsOf:URL(fileURLWithPath:args[3])))
                let store = try PlannerStore(url:URL(fileURLWithPath:args[2]),backupBeforeNative:false)
                print(try store.addTask(input))
            case "health":
                let health = await OllamaClient().health()
                let data = try JSONSerialization.data(withJSONObject:["ready":health.ready,"connected":health.connected,"message":health.message])
                print(String(decoding:data,as:UTF8.self))
            case "chat-test":
                let result = try await OllamaClient().chat(message:"Проверка",history:[],tasks:[],day:"2026-09-12",time:"10:00")
                print(String(decoding:try JSONEncoder().encode(result),as:UTF8.self))
            default: throw PlannerError.invalid("Unknown command")
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8))
            exit(1)
        }
    }
}
