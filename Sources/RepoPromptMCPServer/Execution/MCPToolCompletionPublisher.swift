// Exported Swift 5 package values need explicit cross-module Sendable contracts.
// swiftformat:disable redundantSendable
import Foundation
import MCP
import os
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// One invocation can reserve work that may only start once its result passes publication checks.
package final class MCPToolPublicationHandoff: Sendable {
    private struct Hooks: Sendable {
        let commit: @Sendable () async throws -> Void
        let abort: @Sendable () -> Void
    }

    private struct State {
        var hooks: Hooks?
        var closed = false
        var abortedInstalledHandoff = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    package func install(commit: @escaping @Sendable () async throws -> Void, abort: @escaping @Sendable () -> Void) throws {
        let installed = state.withLock { state in
            guard !state.closed, state.hooks == nil else { return false }
            state.hooks = Hooks(commit: commit, abort: abort)
            return true
        }
        guard installed else { throw CancellationError() }
    }

    func abort() {
        let hooks = state.withLock { state in
            state.closed = true
            let hooks = state.hooks
            state.hooks = nil
            if hooks != nil { state.abortedInstalledHandoff = true }
            return hooks
        }
        hooks?.abort()
    }

    func publish() async throws {
        let hooks = try state.withLock { state in
            guard !state.abortedInstalledHandoff else { throw CancellationError() }
            state.closed = true
            let hooks = state.hooks
            state.hooks = nil
            return hooks
        }
        guard let hooks else { return }
        do {
            try await hooks.commit()
        } catch {
            hooks.abort()
            throw error
        }
    }
}

/// Owns provider-return -> format -> observer -> handler-result order. App callbacks
/// supply presentation and live observer routing, not a second execution pipeline.
package struct MCPToolCompletionPublisher: Sendable {
    package let toolName: String
    package let supervisor: MCPToolExecutionSupervisor
    package let gate: MCPToolPublicationGate
    package let beforeFormatting: @Sendable () async -> Void
    package let beforeObservers: @Sendable () async -> Void
    package let format: @Sendable (Value) -> [Tool.Content]
    package let notify: @Sendable (Value, Bool, Bool) async -> Void
    package let errorResult: @Sendable (Error) -> CallTool.Result
    package let logError: @Sendable (Error) -> Void
    package let finish: @Sendable (CallTool.Result, String) -> CallTool.Result

    package init(
        toolName: String,
        supervisor: MCPToolExecutionSupervisor,
        gate: MCPToolPublicationGate,
        beforeFormatting: @escaping @Sendable () async -> Void,
        beforeObservers: @escaping @Sendable () async -> Void,
        format: @escaping @Sendable (Value) -> [Tool.Content],
        notify: @escaping @Sendable (Value, Bool, Bool) async -> Void,
        errorResult: @escaping @Sendable (Error) -> CallTool.Result,
        logError: @escaping @Sendable (Error) -> Void,
        finish: @escaping @Sendable (CallTool.Result, String) -> CallTool.Result
    ) {
        self.toolName = toolName
        self.supervisor = supervisor
        self.gate = gate
        self.beforeFormatting = beforeFormatting
        self.beforeObservers = beforeObservers
        self.format = format
        self.notify = notify
        self.errorResult = errorResult
        self.logError = logError
        self.finish = finish
    }

    /// The caller's exact window ownership scope encloses this entire sequence.
    /// Global dispatch intentionally does not perform window publication checks.
    package func dispatchAndComplete(
        operation: @escaping @Sendable () async throws -> Value,
        windowScoped: Bool,
        publicationHandoff: MCPToolPublicationHandoff? = nil,
        release: @Sendable () -> Void
    ) async throws -> CallTool.Result {
        defer { publicationHandoff?.abort() }
        return try await withTaskCancellationHandler {
            try await complete(operation: operation, windowScoped: windowScoped, publicationHandoff: publicationHandoff, release: release)
        } onCancel: {
            publicationHandoff?.abort()
        }
    }

    private func complete(
        operation: @escaping @Sendable () async throws -> Value,
        windowScoped: Bool,
        publicationHandoff: MCPToolPublicationHandoff?,
        release: @Sendable () -> Void
    ) async throws -> CallTool.Result {
        let value = try await EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.dispatch,
            EditFlowPerf.Dimensions(toolName: toolName),
            operation: operation
        )
        release()
        let state = EditFlowPerf.begin(
            EditFlowPerf.Stage.MCPToolCall.permitPostDispatchEnvelope,
            EditFlowPerf.Dimensions(toolName: toolName, outcome: "success")
        )
        defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.permitPostDispatchEnvelope, state) }
        if windowScoped { await supervisor.reportPostProviderPhase(.promptExportFormatting) }
        await beforeFormatting()
        if windowScoped { try await gate.validate() }
        let blocks = EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.formatResult,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) { format(value) }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPToolCall.formatResultReturned,
            EditFlowPerf.Dimensions(toolName: toolName)
        )
        if windowScoped {
            await supervisor.reportPostProviderPhase(.promptExportFormatting, transition: .completed)
            await supervisor.reportPostProviderPhase(.promptExportPublication)
        }
        await beforeObservers()
        if windowScoped { try await gate.validate() }
        // A standalone receipt must not reach success observers if its start fence lost.
        // This commits at MCP publication, not socket delivery; a lost receipt can be listed by the same session.
        try await publicationHandoff?.publish()
        await EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.completionObservers,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) {
            let shouldNotify = windowScoped ? true : await gate.isPublicationCurrent()
            if shouldNotify {
                await notify(value, false, windowScoped)
            }
        }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPToolCall.completionObserverReturned,
            EditFlowPerf.Dimensions(toolName: toolName, status: "success")
        )
        if windowScoped {
            try await gate.validate()
            await supervisor.reportPostProviderPhase(.promptExportPublication, transition: .completed)
        }
        return finish(CallTool.Result(content: blocks, isError: false), "success")
    }

    /// Contract failures are handled before this fallback, including the existing
    /// cleanup-unresponsive abort boundary which must retain its resource lease.
    package func failure(_ error: Error, windowScoped: Bool) async -> CallTool.Result {
        let state = EditFlowPerf.begin(
            EditFlowPerf.Stage.MCPToolCall.permitPostDispatchEnvelope,
            EditFlowPerf.Dimensions(toolName: toolName, outcome: "dispatchError")
        )
        defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.permitPostDispatchEnvelope, state) }
        logError(error)
        await EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.completionObservers,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) {
            if await gate.isCompletionObserverCurrent() {
                await notify(.object(["error": .string(error.localizedDescription), "tool": .string(toolName)]), true, windowScoped)
            }
        }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPToolCall.completionObserverReturned,
            EditFlowPerf.Dimensions(toolName: toolName, status: "dispatchError")
        )
        return finish(errorResult(error), "dispatchError")
    }
}
