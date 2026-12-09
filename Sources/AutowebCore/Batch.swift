import Foundation

/// `autoweb batch`: many commands in one round-trip. The CLI parses and checks every step before it sends anything, so
/// a typo in step 5 fails before step 1 runs. The steps travel as JSON in the batch request's `steps` option; the app
/// runs them in order in the workspace's queue and stops at the first failure.
///
/// Input is a JSON array of steps, or one step per line (JSONL). A step is an argv array (`["fill","e1","Alice",
/// "--submit"]`) or an object (`{"command":"fill","args":["e1","Alice"],"options":{"submit":true}}`).
public enum Batch {
    public static let maxBytes = 1 << 20
    public static let maxSteps = 100

    /// Commands the CLI answers itself, or that make no sense as a step.
    static func isClientOnly(_ command: String) -> Bool {
        ["help", "version", "mcp"].contains(command)
            || ["install ", "update ", "serve "].contains { command.hasPrefix($0) }
    }

    /// Each step as the argv words a command line would have.
    public static func parse(_ text: String) throws -> [[String]] {
        guard text.utf8.count <= maxBytes else { throw Failure("batch input is larger than \(maxBytes / 1024) KB") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var values: [Any]
        if let whole = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)), let array = whole as? [Any] {
            // One JSONL line that is an argv array is a single step, not a list of steps.
            values = array.allSatisfy({ $0 is String }) && !array.isEmpty ? [array] : array
        } else {
            values = []
            for line in trimmed.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
                    throw Failure("batch step \(values.count + 1): not a JSON array or object")
                }
                values.append(value)
            }
        }
        guard !values.isEmpty else { throw Failure("batch has no steps") }
        guard values.count <= maxSteps else { throw Failure("a batch takes at most \(maxSteps) steps, not \(values.count)") }
        return try values.enumerated().map { index, value in
            do { return try argv(value) } catch { throw Failure("batch step \(index + 1): \(error)") }
        }
    }

    private static func argv(_ value: Any) throws -> [String] {
        if let words = value as? [Any] {
            return try words.map {
                guard let word = $0 as? String else { throw Failure("an argv step holds only strings") }
                return word
            }
        }
        guard let object = value as? [String: Any] else { throw Failure("a step is an argv array or an object") }
        if let unknown = object.keys.first(where: { !["command", "args", "options"].contains($0) }) {
            throw Failure("unknown key '\(unknown)'; a step object takes command, args and options")
        }
        guard let command = object["command"] as? String, !command.isEmpty else { throw Failure("a step object needs a command") }
        if object["args"] != nil, !(object["args"] is [Any]) { throw Failure("args must be an array of strings") }
        if object["options"] != nil, !(object["options"] is [String: Any]) { throw Failure("options must be an object") }
        let args = try (object["args"] as? [Any] ?? []).map {
            guard let arg = $0 as? String else { throw Failure("args holds only strings") }
            return arg
        }
        var words = command.split(separator: " ").map(String.init)
        for (name, value) in (object["options"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            words += try optionWords(name, value)
        }
        // `--` keeps an argument that starts with dashes from reading as an option.
        return words + ["--"] + args
    }

    private static func optionWords(_ name: String, _ value: Any) throws -> [String] {
        guard let spec = CommandRegistry.optionsByName[name] else { throw Failure("unknown option --\(name)") }
        let isBool = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        guard spec.value != nil else {
            switch value {
            case let flag as NSNumber where isBool: return flag.boolValue ? ["--\(name)"] : []
            case let text as String where ["", "true"].contains(text): return ["--\(name)"]
            case let text as String where text == "false": return []
            default: throw Failure("--\(name) is a flag: give true or false")
            }
        }
        switch value {
        case let text as String: return ["--\(name)", text]
        case let number as NSNumber where !isBool: return ["--\(name)", number.stringValue]
        case let list as [Any] where spec.repeatable:
            return try list.flatMap { item -> [String] in
                guard let text = item as? String else { throw Failure("--\(name) takes strings") }
                return ["--\(name)", text]
            }
        default: throw Failure("--\(name) takes a \(spec.repeatable ? "string or a list of strings" : "string")")
        }
    }

    /// The steps parsed and checked as commands, with the batch's -w, -p, --instant and --timeout where a step gives none.
    public static func invocations(_ steps: [[String]], batch: Invocation) throws -> [Invocation] {
        try steps.enumerated().map { index, argv in
            do {
                guard case .run(var step) = try CLIParser.parse(argv) else { throw Failure("help is not a batch step") }
                if step.command == "batch" { throw Failure("batch cannot run inside a batch") }
                if isClientOnly(step.command) { throw Failure("\(step.command) runs in the CLI alone; it cannot be a batch step") }
                if step.raw || step.json { throw Failure("--raw and --json go on the batch, not on a step") }
                if let workspace = step.workspace, workspace != batch.workspace {
                    throw Failure("every step runs in the batch's workspace; put -w on the batch")
                }
                step.workspace = batch.workspace
                step.profile = step.profile ?? batch.profile
                step.instant = step.instant || batch.instant
                step.timeout = step.timeout ?? batch.timeout
                return step
            } catch {
                throw Failure("batch step \(index + 1): \(error)")
            }
        }
    }

    public static func encode(_ steps: [Request]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(steps), as: UTF8.self)
    }

    /// The steps of a batch request; the socket takes any JSON, so the app checks again.
    public static func decode(_ raw: String?) throws -> [Request] {
        guard let raw, let steps = try? JSONDecoder().decode([Request].self, from: Data(raw.utf8)) else {
            throw Failure("batch request has no readable steps")
        }
        guard !steps.isEmpty else { throw Failure("batch has no steps") }
        guard steps.count <= maxSteps else { throw Failure("a batch takes at most \(maxSteps) steps, not \(steps.count)") }
        return steps
    }

    /// Seconds the whole batch may take: each step's own limit, added up.
    public static func timeout(of steps: [Request]) -> Int {
        steps.reduce(0) { $0 + ($1.timeout ?? (($1.command == "ask") ? 600 : 120)) }
    }

    /// One step as the summary shows it: the command and its arguments, cut short. A filled secret never shows.
    public static func label(_ step: Request, maxLength: Int = 80) -> String {
        let args = (step.command == "fill" || step.command == "storage set") && step.options["secret"] != nil ? Array(step.args.prefix(1)) + ["<hidden>"] : step.args
        let text = ([step.command] + args).joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
        return text.count <= maxLength ? text : String(text.prefix(maxLength - 1)) + "…"
    }
}
