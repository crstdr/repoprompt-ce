import MCP

package enum MCPAgentRunComputerUse {
    package static let parameter = "computer_use"
    package static let conflictingOptionsMessage = "Computer Use helper options conflict. Use the configured model and inherited workspace."
    package static let description = "[start] Start a Codex Computer Use helper for this app chat. Requires user consent. Reuse with steer."

    package static func requested(_ arguments: [String: Value], operation: String) throws -> Bool {
        guard let value = arguments[parameter] else { return false }
        guard operation == "start", case let .bool(enabled) = value else {
            throw MCPError.invalidParams("computer_use is a boolean accepted only on agent_run start.")
        }
        return enabled
    }

    package static func requireHeadlessCompatibility(_ arguments: [String: Value], operation: String) throws {
        if try requested(arguments, operation: operation) {
            throw MCPError.invalidRequest("Computer Use helpers require the RepoPrompt app.")
        }
    }

    package static func validateStartOptions(_ arguments: [String: Value]) throws {
        let allowed: Set<String> = ["op", parameter, "message", "detach", "timeout"]
        guard arguments.keys.allSatisfy(allowed.contains) else {
            throw MCPError.invalidParams(conflictingOptionsMessage)
        }
    }
}
