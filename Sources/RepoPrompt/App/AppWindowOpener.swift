//
//  AppWindowOpener.swift
//  RepoPrompt
//
//  Created by Claude on 2025-01-15.
//
//  Singleton to store the SwiftUI openWindow action, enabling programmatic
//  window creation from non-SwiftUI contexts like WindowStatesManager.
//

import SwiftUI

/// Enables programmatic opening of new windows from non-SwiftUI contexts.
///
/// WindowStatesManager cannot directly access `@Environment(\.openWindow)`,
/// so this singleton stores the action captured from a SwiftUI view.
///
/// Usage:
/// 1. A SwiftUI view calls `install(openMainWindow:)` to register the action
/// 2. Non-SwiftUI code calls `openMainWindow()` to trigger window creation
struct MainWindowOpenToken: Codable, Hashable {
    private static let currentLaunch = UUID()
    private let presentationID: UUID
    private let correlationID: UUID?
    private let launch: UUID

    init(requestID: UUID? = nil) {
        presentationID = UUID()
        correlationID = requestID
        launch = Self.currentLaunch
    }

    /// SwiftUI can restore the value, but the request that scheduled it is process-local.
    var requestID: UUID? {
        launch == Self.currentLaunch ? correlationID : nil
    }
}

@MainActor
final class AppWindowOpener: ObservableObject {
    static let shared = AppWindowOpener()
    let commandCenter = CommandCenterWindowOpener()

    private var openMainWindowImpl: (() -> Void)?
    private var openCorrelatedMainWindowImpl: ((UUID) -> Void)?
    @Published private(set) var pendingDockWindowRequestCount = 0
    private var queuedURLWindowInFlight = false
    @Published private(set) var pendingURLWindowRequest = false

    private init() {}

    /// Installs the openWindow action from a SwiftUI view.
    /// MainWindowCommands supports zero-window startup; WindowContentView also installs on appearance.
    func install(openMainWindow: @escaping () -> Void) {
        openMainWindowImpl = openMainWindow

        let pendingRequestCount = pendingDockWindowRequestCount
        if pendingRequestCount > 0 { pendingDockWindowRequestCount = 0 }
        if pendingURLWindowRequest {
            pendingURLWindowRequest = false
            openMainWindow()
        }
        for _ in 0 ..< pendingRequestCount {
            openMainWindow()
        }
    }

    func install(sceneOpenWindow: OpenWindowAction) {
        installCorrelatedMainWindow { id in
            sceneOpenWindow(id: "main", value: MainWindowOpenToken(requestID: id))
        }
        install {
            sceneOpenWindow(id: "main", value: MainWindowOpenToken())
        }
    }

    /// Requests a new main window from the Dock menu.
    /// Queues the request until SwiftUI has installed the window-opening action.
    func requestMainWindowFromDock() {
        guard let openMainWindowImpl else {
            pendingDockWindowRequestCount += 1
            return
        }
        openMainWindowImpl()
    }

    func requestWindowForQueuedURLs(hasLiveWindows: Bool, hasPendingURLs: Bool) {
        guard !hasLiveWindows, hasPendingURLs, !queuedURLWindowInFlight else { return }
        queuedURLWindowInFlight = true
        if let openMainWindowImpl {
            openMainWindowImpl()
        } else {
            pendingURLWindowRequest = true
        }
    }

    func mainWindowRegistered() {
        queuedURLWindowInFlight = false
        if pendingURLWindowRequest { pendingURLWindowRequest = false }
    }

    /// Opens a new main window.
    /// - Throws: `WindowOpenError.openerUnavailable` if no action has been installed.
    func openMainWindow() throws {
        guard let impl = openMainWindowImpl else {
            throw WindowOpenError.openerUnavailable
        }
        impl()
    }

    func installCorrelatedMainWindow(_ open: @escaping (UUID) -> Void) {
        openCorrelatedMainWindowImpl = open
    }

    func openCorrelatedMainWindow(requestID: UUID) throws {
        guard let openCorrelatedMainWindowImpl else { throw WindowOpenError.openerUnavailable }
        openCorrelatedMainWindowImpl(requestID)
    }

    /// Checks if the opener is ready to create windows.
    var isAvailable: Bool {
        openMainWindowImpl != nil
    }

    #if DEBUG
        func installForTesting(openMainWindow: @escaping () -> Void) {
            openMainWindowImpl = openMainWindow
        }

        func resetForTesting() {
            openMainWindowImpl = nil
            openCorrelatedMainWindowImpl = nil
            pendingDockWindowRequestCount = 0
            queuedURLWindowInFlight = false
            pendingURLWindowRequest = false
        }
    #endif
}

/// Errors that can occur when opening windows programmatically.
enum WindowOpenError: Error, LocalizedError {
    case openerUnavailable

    var errorDescription: String? {
        switch self {
        case .openerUnavailable:
            "Window opener not available. No SwiftUI view has installed the openWindow action."
        }
    }
}

struct MainWindowCommands: Commands {
    let title: String
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var opener = AppWindowOpener.shared

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(title) {
                opener.requestMainWindowFromDock()
            }
            .onChange(of: opener.pendingURLWindowRequest, initial: true) { _, _ in
                opener.install(sceneOpenWindow: openWindow)
            }
            .onChange(of: opener.pendingDockWindowRequestCount, initial: true) { _, _ in
                opener.install(sceneOpenWindow: openWindow)
            }
        }
    }
}
