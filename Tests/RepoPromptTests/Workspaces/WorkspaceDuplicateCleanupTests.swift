@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import XCTest

#if DEBUG
    @MainActor
    final class WorkspaceDuplicateCleanupTests: XCTestCase {
        private var originalMCPAutoStart = false
        private var originalStoragePath: String?
        private var storageRoot: URL!
        private var agentWorkspaceRoot: URL!
        private var chatWorkspaceRoot: URL!
        private var managers: [WorkspaceManagerViewModel] = []

        override func setUp() async throws {
            try await super.setUp()
            originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            originalStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("WorkspaceDuplicateCleanupTests-\(UUID().uuidString)", isDirectory: true)
            storageRoot = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: storageRoot)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            agentWorkspaceRoot = storageRoot
            chatWorkspaceRoot = storageRoot
            await AgentSessionDataService.shared.test_setWorkspaceRootOverride(agentWorkspaceRoot)
            await ChatDataService.test_setWorkspaceRootOverride(chatWorkspaceRoot)
            UserDefaults.standard.set(storageRoot.path, forKey: "GlobalCustomStorageURL")
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
        }

        override func tearDown() async throws {
            managers.forEach { $0.prepareForWindowClose() }
            managers.removeAll()
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
            await AgentSessionDataService.shared.test_setWorkspaceRootOverride(nil)
            await ChatDataService.test_setWorkspaceRootOverride(nil)
            try? FileManager.default.removeItem(at: storageRoot)
            if let originalStoragePath {
                UserDefaults.standard.set(originalStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
            try await super.tearDown()
        }

        func testLegacyGlobalStorageMoveUpdatesRenamedWorkspaceWitnessAndSidecarDestination() async throws {
            let original = WorkspaceModel(name: "Before relocation", repoPaths: [])
            let alreadyMoved = WorkspaceModel(name: "Moved before earlier attempt failed", repoPaths: [])
            try writeWorkspace(original)
            try writeWorkspace(alreadyMoved)
            try writeLegacyIndex([original, alreadyMoved])
            let manager = makeManager(windowID: -786)
            await manager.awaitInitialized()
            XCTAssertTrue(manager.supportsGlobalStorageRelocation)
            let oldDocument = workspaceFileURL(for: original)
            let loaded = try XCTUnwrap(manager.workspace(withID: original.id))
            let newName = "After relocation"
            let indexURL = storageRoot.appendingPathComponent("workspacesIndex.json")
            manager.renameWorkspace(loaded, newName: newName)
            try await AsyncTestWait.waitUntil("legacy rename writes the original document and preserves its index location") {
                guard let bytes = try? Data(contentsOf: oldDocument),
                      let saved = try? JSONDecoder().decode(WorkspaceModel.self, from: bytes),
                      let indexBytes = try? Data(contentsOf: indexURL),
                      let rows = try? JSONDecoder().decode([WorkspaceIndexEntry].self, from: indexBytes)
                else { return false }
                return saved.name == newName && rows.contains {
                    $0.id == original.id && $0.name == newName
                        && $0.storageDirectoryName == oldDocument.deletingLastPathComponent().lastPathComponent
                }
            }
            let reloadedManager = makeManager(windowID: -787)
            await reloadedManager.awaitInitialized()
            let reloaded = try XCTUnwrap(reloadedManager.workspace(withID: original.id))
            XCTAssertEqual(reloaded.name, newName)
            XCTAssertEqual(reloaded.registeredDocumentURL?.path, oldDocument.path)
            let renamed = try XCTUnwrap(manager.workspace(withID: original.id))
            manager.activeWorkspace = renamed

            let selectedRoot = storageRoot.appendingPathComponent("relocated", isDirectory: true)
            let expectedRoot = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: selectedRoot)
            let priorDirectory = expectedRoot.appendingPathComponent(manager.directoryName(for: alreadyMoved), isDirectory: true)
            let priorDocument = priorDirectory.appendingPathComponent("workspace.json")
            // Reproduce the state left by a partial attempt, without relying on filesystem permissions.
            try FileManager.default.createDirectory(at: expectedRoot, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: workspaceFileURL(for: alreadyMoved).deletingLastPathComponent(), to: priorDirectory)
            let movedIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == alreadyMoved.id })
            manager.workspaces[movedIndex] = alreadyMoved.withRegisteredDocumentURL(priorDocument)

            let capturedGitDirectory = try XCTUnwrap(manager.qualifiedSidecarDirectory(for: renamed))
            XCTAssertTrue(MCPGitToolProvider.artifactStorageIsCurrent(
                workspaceID: renamed.id, directory: capturedGitDirectory, manager: manager
            ))
            try await manager.updateGlobalStoragePath(selectedRoot)
            XCTAssertFalse(MCPGitToolProvider.artifactStorageIsCurrent(
                workspaceID: renamed.id, directory: capturedGitDirectory, manager: manager
            ), "An artifact operation admitted before the move must not write to the captured directory")
            let newRoot = try XCTUnwrap(manager.globalCustomStorageURL)
            XCTAssertEqual(manager.workspace(withID: alreadyMoved.id)?.registeredDocumentURL?.path, priorDocument.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: priorDocument.path))
            let relocated = try XCTUnwrap(manager.activeWorkspace)
            let destination = newRoot.appendingPathComponent(manager.directoryName(for: renamed), isDirectory: true)
            XCTAssertEqual(relocated.registeredDocumentURL?.path, destination.appendingPathComponent("workspace.json").path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("workspace.json").path))
            let payloadURL = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(workspaceID: original.id), for: relocated)
            XCTAssertEqual(payloadURL.deletingLastPathComponent().deletingLastPathComponent().path, destination.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.deletingLastPathComponent().path))
        }

        func testStaleWindowEditPreservesPartialStorageMoveOnRestart() async throws {
            let first = WorkspaceModel(name: "Moves first", repoPaths: [])
            let second = WorkspaceModel(name: "Stays behind", repoPaths: [])
            try writeWorkspace(first)
            try writeWorkspace(second)
            try writeLegacyIndex([first, second])
            let mover = makeManager(windowID: -816)
            let stale = makeManager(windowID: -817)
            await mover.awaitInitialized()
            await stale.awaitInitialized()
            mover.workspaces = try [first, second].map { try XCTUnwrap(mover.workspace(withID: $0.id)) }
            let oldFirst = workspaceFileURL(for: first)
            let secondSource = workspaceFileURL(for: second).deletingLastPathComponent()
            let selectedRoot = storageRoot.appendingPathComponent("partial-before-other-edit", isDirectory: true)
            do {
                try await WorkspaceManagerViewModel.$test_beforeGlobalStorageMove.withValue({ source in
                    if source.path == secondSource.path {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }) {
                    try await mover.updateGlobalStoragePath(selectedRoot)
                }
                XCTFail("The second move must fail")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteNoPermission)
            }
            let movedDocument = try XCTUnwrap(mover.workspace(withID: first.id)?.registeredDocumentURL)
            XCTAssertNotEqual(movedDocument.path, oldFirst.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: movedDocument.path))
            XCTAssertEqual(stale.workspace(withID: first.id)?.registeredDocumentURL?.path, oldFirst.path)
            XCTAssertEqual(mover.globalCustomStorageURL?.path, storageRoot.path)

            let refused = stale.createWorkspace(name: "Would be unindexed", repoPaths: [])
            XCTAssertNil(stale.workspace(withID: refused.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspaceFileURL(for: refused).path))
            let unmoved = try XCTUnwrap(stale.workspace(withID: second.id))
            _ = try await stale.setWorkspaceHiddenFromSnapshot(unmoved, hidden: true)
            let restarted = makeManager(windowID: -818)
            await restarted.awaitInitialized()
            XCTAssertEqual(restarted.workspace(withID: first.id)?.registeredDocumentURL?.path, movedDocument.path)
            XCTAssertEqual(restarted.workspace(withID: second.id)?.isHiddenInMenus, true)

            stale.reloadWorkspacesFromDisk()
            await stale.test_pendingWorkspaceReload?.value
            XCTAssertEqual(stale.workspace(withID: first.id)?.registeredDocumentURL?.path, movedDocument.path)
            let reloaded = try XCTUnwrap(stale.workspace(withID: second.id))
            let indexURL = storageRoot.appendingPathComponent("workspacesIndex.json")
            let beforeReloadedEdit = try JSONDecoder().decode([WorkspaceIndexEntry].self, from: Data(contentsOf: indexURL))
            XCTAssertEqual(beforeReloadedEdit.first { $0.id == second.id }?.isHiddenInMenus, false)
            // Saves can rebuild the index again once the window has observed the new placement.
            _ = try await stale.setWorkspaceHiddenFromSnapshot(reloaded, hidden: true)
            let updatedIndex = try JSONDecoder().decode([WorkspaceIndexEntry].self, from: Data(contentsOf: indexURL))
            XCTAssertEqual(updatedIndex.first { $0.id == second.id }?.isHiddenInMenus, true)
            XCTAssertEqual(updatedIndex.first { $0.id == first.id }?.customStoragePath?.path, movedDocument.deletingLastPathComponent().path)
        }

        func testPartialGlobalStorageMoveRemainsDiscoverableAfterRenameAndReload() async throws {
            let first = WorkspaceModel(name: "First", repoPaths: [])
            let second = WorkspaceModel(name: "Second", repoPaths: [])
            try writeWorkspace(first)
            try writeWorkspace(second)
            try writeLegacyIndex([first, second])
            let manager = makeManager(windowID: -789)
            await manager.awaitInitialized()
            manager.workspaces = try [first, second].map { try XCTUnwrap(manager.workspace(withID: $0.id)) }
            let firstSource = workspaceFileURL(for: first).deletingLastPathComponent()
            let secondSource = workspaceFileURL(for: second).deletingLastPathComponent()
            let selectedRoot = storageRoot.appendingPathComponent("partial-move", isDirectory: true)
            let targetRoot = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: selectedRoot)
            let movedDirectory = targetRoot.appendingPathComponent(manager.directoryName(for: first), isDirectory: true)
            let movedDocument = movedDirectory.appendingPathComponent("workspace.json")
            let failure = CocoaError(.fileWriteNoPermission)

            do {
                try await WorkspaceManagerViewModel.$test_beforeGlobalStorageMove.withValue({ source in
                    if source.path == secondSource.path {
                        throw failure
                    }
                }) {
                    try await manager.updateGlobalStoragePath(selectedRoot)
                }
                XCTFail("The second move must fail")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, failure.code)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: firstSource.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: movedDocument.path))
            XCTAssertEqual(manager.globalCustomStorageURL?.path, storageRoot.path)
            let indexURL = storageRoot.appendingPathComponent("workspacesIndex.json")
            func readIndex() throws -> [WorkspaceIndexEntry] {
                try JSONDecoder().decode([WorkspaceIndexEntry].self, from: Data(contentsOf: indexURL))
            }
            let movedEntry = try XCTUnwrap(readIndex().first { $0.id == first.id })
            XCTAssertEqual(movedEntry.customStoragePath?.path, movedDirectory.path, "The move must be discoverable when failure returns")

            let moved = try XCTUnwrap(manager.workspace(withID: first.id))
            manager.renameWorkspace(moved, newName: "Renamed after partial move")
            try await AsyncTestWait.waitUntil("legacy rename saves document and index at the registered location") {
                guard let data = try? Data(contentsOf: movedDocument),
                      let workspace = try? JSONDecoder().decode(WorkspaceModel.self, from: data),
                      let entry = try? readIndex().first(where: { $0.id == first.id })
                else { return false }
                return workspace.name == "Renamed after partial move" && entry.name == workspace.name
            }

            let reload = makeManager(windowID: -790)
            await reload.awaitInitialized()
            let renamed = try XCTUnwrap(reload.workspace(withID: first.id))
            XCTAssertEqual(renamed.name, "Renamed after partial move")
            XCTAssertEqual(renamed.registeredDocumentURL?.path, movedDocument.path)
            XCTAssertNil(renamed.customStoragePath, "An index lookup override must not turn into a custom storage setting")
            XCTAssertEqual(reload.workspace(withID: second.id)?.registeredDocumentURL?.deletingLastPathComponent().path, secondSource.path)
            let payload = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(workspaceID: first.id), for: renamed)
            XCTAssertEqual(payload.deletingLastPathComponent().deletingLastPathComponent().path, movedDirectory.path)

            try await reload.updateGlobalStoragePath(selectedRoot)
            XCTAssertEqual(reload.globalCustomStorageURL?.path, targetRoot.path)
            XCTAssertEqual(reload.workspace(withID: first.id)?.registeredDocumentURL?.path, movedDocument.path)
            let finalEntries = try JSONDecoder().decode(
                [WorkspaceIndexEntry].self, from: Data(contentsOf: targetRoot.appendingPathComponent("workspacesIndex.json"))
            )
            let finalEntry = try XCTUnwrap(finalEntries.first { $0.id == first.id })
            XCTAssertNil(finalEntry.customStoragePath)
            XCTAssertEqual(finalEntry.storageDirectoryName, movedDirectory.lastPathComponent)
        }

        func testLegacyDocumentSaveRebindsMovedCarrierAndRefusesStaleManager() async throws {
            let original = WorkspaceModel(name: "Save after move", repoPaths: [])
            try writeWorkspace(original)
            try writeLegacyIndex([original])
            let mover = makeManager(windowID: -795)
            let staleManager = makeManager(windowID: -796)
            await mover.awaitInitialized()
            await staleManager.awaitInitialized()
            var captured = try XCTUnwrap(mover.workspace(withID: original.id))
            let oldDocument = try XCTUnwrap(captured.registeredDocumentURL)
            try await mover.updateGlobalStoragePath(storageRoot.appendingPathComponent("saved-move", isDirectory: true))
            let relocated = try XCTUnwrap(mover.workspace(withID: original.id)?.registeredDocumentURL)
            captured.name = "Edited after move"
            let saved = try await mover.saveWorkspaceToFileAsync(captured)
            XCTAssertEqual(saved.path, relocated.path)
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: saved)).name, captured.name)

            do {
                _ = try await staleManager.saveWorkspaceToFileAsync(captured)
                XCTFail("A stale manager must not recreate a registered directory")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileNoSuchFile)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.deletingLastPathComponent().path))
        }

        private func moveWorkspaceWithStaleSecondManager() async throws -> (staleManager: WorkspaceManagerViewModel, staleWorkspace: WorkspaceModel, movedDocument: URL) {
            let workspace = WorkspaceModel(name: "Workspace shared by two windows", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let mover = makeManager(windowID: -810)
            let staleManager = makeManager(windowID: -811)
            await mover.awaitInitialized()
            await staleManager.awaitInitialized()
            let staleWorkspace = try XCTUnwrap(staleManager.workspace(withID: workspace.id))
            let oldDocument = try XCTUnwrap(staleWorkspace.registeredDocumentURL)
            try await mover.updateGlobalStoragePath(storageRoot.appendingPathComponent("moved", isDirectory: true))
            let movedDocument = try XCTUnwrap(mover.workspace(withID: workspace.id)?.registeredDocumentURL)
            XCTAssertEqual(staleManager.workspace(withID: workspace.id)?.registeredDocumentURL?.path, oldDocument.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.deletingLastPathComponent().path))
            return (staleManager, staleWorkspace, movedDocument)
        }

        func testStaleLegacyManagerCannotRelocateGlobalStorageAgain() async throws {
            let fixture = try await moveWorkspaceWithStaleSecondManager()
            let activePath = UserDefaults.standard.string(forKey: WorkspaceStoragePreference.key)
            let rejectedRoot = storageRoot.appendingPathComponent("stale-destination", isDirectory: true)
            do {
                try await fixture.staleManager.updateGlobalStoragePath(rejectedRoot)
                XCTFail("A stale manager must not publish the next storage root")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteUnknown)
            }
            do {
                try await fixture.staleManager.resetGlobalStorageToDefault()
                XCTFail("A stale manager must not reset the active storage root")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteUnknown)
            }
            XCTAssertEqual(UserDefaults.standard.string(forKey: WorkspaceStoragePreference.key), activePath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rejectedRoot.path))
            let restarted = makeManager(windowID: -812)
            await restarted.awaitInitialized()
            XCTAssertEqual(restarted.workspace(withID: fixture.staleWorkspace.id)?.registeredDocumentURL?.path, fixture.movedDocument.path)
        }

        func testLegacyCreationReturnsTheCarrierBeforeAWorkspaceCanBeRelocated() async throws {
            let manager = makeManager(windowID: -814)
            await manager.awaitInitialized()
            let created = manager.createWorkspace(name: "Created in this window", repoPaths: [])
            let document = try XCTUnwrap(created.relocatableDocumentURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
            await manager.finishWorkspaceCreation(workspaceIDs: [created.id])
            try await manager.updateGlobalStoragePath(storageRoot.appendingPathComponent("newly-created-moved", isDirectory: true))
            do {
                _ = try await ChatDataService().saveChatSession(ChatSession(name: "Captured at creation"), for: created)
                XCTFail("The creation result must not recreate a moved-away directory")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileNoSuchFile)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: document.deletingLastPathComponent().path))
        }

        func testLegacyStorageMoveRefusesMissingRegisteredDocument() async throws {
            let workspace = WorkspaceModel(name: "Missing document", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -813)
            await manager.awaitInitialized()
            let document = try XCTUnwrap(manager.workspace(withID: workspace.id)?.registeredDocumentURL)
            try FileManager.default.removeItem(at: document)
            let target = storageRoot.appendingPathComponent("missing-source", isDirectory: true)
            do {
                try await manager.updateGlobalStoragePath(target)
                XCTFail("A workspace directory without its document must not be moved")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileNoSuchFile)
            }
            XCTAssertEqual(UserDefaults.standard.string(forKey: WorkspaceStoragePreference.key), storageRoot.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: document.deletingLastPathComponent().path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }

        func testStaleLegacyManagerCannotRecreateWorkspaceWhenSavingChat() async throws {
            let fixture = try await moveWorkspaceWithStaleSecondManager()
            let oldDocument = try XCTUnwrap(fixture.staleWorkspace.registeredDocumentURL)
            do {
                _ = try await ChatDataService().saveChatSession(ChatSession(name: "Stale chat"), for: fixture.staleWorkspace)
                XCTFail("A stale chat save must not recreate the old workspace directory")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileNoSuchFile)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.deletingLastPathComponent().path))
        }

        func testStaleLegacyManagerCannotRecreateWorkspaceWhenSavingAgentSession() async throws {
            let fixture = try await moveWorkspaceWithStaleSecondManager()
            let oldDocument = try XCTUnwrap(fixture.staleWorkspace.registeredDocumentURL)
            do {
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(workspaceID: fixture.staleWorkspace.id), for: fixture.staleWorkspace
                )
                XCTFail("A stale agent save must not recreate the old workspace directory")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileNoSuchFile)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.deletingLastPathComponent().path))
        }

        func testStorageMoveDrainsAdmittedDocumentWrite() async throws {
            let workspace = WorkspaceModel(name: "Workspace with a queued edit", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -815)
            await manager.awaitInitialized()
            var edited = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let document = try XCTUnwrap(edited.registeredDocumentURL)
            edited.currentPromptText = "Edit admitted before relocation"
            let writer = manager.workspaceDiskWriter
            let gate = TestReleaseFence(name: "queued document edit")
            defer { gate.release() }
            await writer.setAtomicWriteGateForTesting { await gate.enterAndWait() }
            try await writer.enqueue(data: JSONEncoder().encode(edited), url: document)
            let entered = await gate.waitUntilEntered()
            await writer.setAtomicWriteGateForTesting(nil)
            guard entered else { return }

            var finished = false
            let move = Task { @MainActor in
                defer { finished = true }
                try await manager.updateGlobalStoragePath(storageRoot.appendingPathComponent("move-after-edit", isDirectory: true))
            }
            try await AsyncTestWait.waitUntil("relocation drains the admitted document write") {
                if finished {
                    return true
                }
                return await writer.hasFlushWaiterForTesting(at: document)
            }
            XCTAssertFalse(finished)
            let denied = manager.createWorkspace(name: "Creation during the move", repoPaths: [])
            XCTAssertNil(denied.registeredDocumentURL)
            XCTAssertNil(manager.workspace(withID: denied.id), "A denied save must not publish a workspace without a document")
            gate.release()
            try await move.value

            let moved = try XCTUnwrap(manager.workspace(withID: workspace.id)?.registeredDocumentURL)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: moved))
            XCTAssertEqual(saved.currentPromptText, edited.currentPromptText)
            XCTAssertFalse(FileManager.default.fileExists(atPath: document.deletingLastPathComponent().path))
        }

        func testStaleLegacyManagerCannotLoadMovedGitDataRoot() async throws {
            let fixture = try await moveWorkspaceWithStaleSecondManager()
            let oldDocument = try XCTUnwrap(fixture.staleWorkspace.registeredDocumentURL)
            do {
                _ = try await WorkspaceFilesViewModel().ensureGitDataRootLoaded(
                    workspace: fixture.staleWorkspace, workspaceManager: fixture.staleManager
                )
                XCTFail("A stale Git root lookup must not recreate the old workspace directory")
            } catch let error as WorkspaceFilesViewModel.GitDataRootLoadError {
                XCTAssertEqual(error, .workspaceStorageUnavailable)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.deletingLastPathComponent().path))
        }

        func testReturningToPreviousStorageDrainsItsOlderIndexWrite() async throws {
            let first = WorkspaceModel(name: "Original workspace", repoPaths: [])
            try writeWorkspace(first)
            try writeLegacyIndex([first])
            let manager = makeManager(windowID: -797)
            await manager.awaitInitialized()
            let oldIndex = storageRoot.appendingPathComponent("workspacesIndex.json")
            let oldBytes = try Data(contentsOf: oldIndex)
            let writer = manager.workspaceDiskWriter
            let gate = TestReleaseFence(name: "pending index at previous root")
            defer { gate.release() }
            await writer.setAtomicWriteGateForTesting { await gate.enterAndWait() }
            await writer.enqueue(data: oldBytes, url: oldIndex)
            let entered = await gate.waitUntilEntered()
            await writer.setAtomicWriteGateForTesting(nil)
            guard entered else { return }

            try await manager.updateGlobalStoragePath(storageRoot.appendingPathComponent("alternate-root", isDirectory: true))
            let second = WorkspaceModel(name: "New workspace", repoPaths: [])
            _ = try manager.saveWorkspaceToFile(second)
            manager.workspaces.append(second)

            let originalRoot = try XCTUnwrap(storageRoot)
            var finished = false
            let returning = Task { @MainActor in
                defer { finished = true }
                try await manager.updateGlobalStoragePath(originalRoot)
            }
            try await AsyncTestWait.waitUntil("relocation reaches the destination writer barrier") {
                if finished {
                    return true
                }
                return await writer.hasFlushWaiterForTesting(at: oldIndex)
            }
            XCTAssertFalse(finished, "An older index write must complete before switching back to this root")
            gate.release()
            try await returning.value
            await writer.flush(url: oldIndex)

            let restarted = makeManager(windowID: -798)
            await restarted.awaitInitialized()
            XCTAssertNotNil(restarted.workspace(withID: first.id))
            XCTAssertNotNil(restarted.workspace(withID: second.id))
        }

        func testDelayedLegacyReloadDoesNotRepublishPreMoveWorkspaceLocation() async throws {
            let workspace = WorkspaceModel(name: "Reload while moving", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -799)
            await manager.awaitInitialized()
            let oldDocument = try XCTUnwrap(manager.workspace(withID: workspace.id)?.registeredDocumentURL)
            let gate = TestReleaseFence(name: "decoded legacy catalog")
            defer { gate.release() }
            let reload = try WorkspaceManagerViewModel.$test_beforeLegacyWorkspaceReloadApply.withValue({
                await gate.enterAndWait()
            }) {
                manager.reloadWorkspacesFromDisk()
                return try XCTUnwrap(manager.test_pendingWorkspaceReload)
            }
            guard await gate.waitUntilEntered() else { return }
            try await manager.updateGlobalStoragePath(storageRoot.appendingPathComponent("reload-move", isDirectory: true))
            gate.release()
            await reload.value

            let moved = try XCTUnwrap(manager.workspace(withID: workspace.id)?.registeredDocumentURL)
            XCTAssertNotEqual(moved.path, oldDocument.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDocument.path))
        }

        func testDestinationIndexFailureKeepsMovedWorkspaceDiscoverableAtPreviousRoot() async throws {
            let workspace = WorkspaceModel(name: "Index failure", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -791)
            await manager.awaitInitialized()
            let selectedRoot = storageRoot.appendingPathComponent("blocked-index", isDirectory: true)
            let destination = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: selectedRoot)
            let blockedIndex = destination.appendingPathComponent("workspacesIndex.json", isDirectory: true)
            try FileManager.default.createDirectory(at: blockedIndex, withIntermediateDirectories: true)
            let movedDocument = destination.appendingPathComponent(manager.directoryName(for: workspace))
                .appendingPathComponent("workspace.json")

            do {
                try await manager.updateGlobalStoragePath(selectedRoot)
                XCTFail("The destination index is a directory, so replacing it must fail")
            } catch {
                XCTAssertTrue(FileManager.default.fileExists(atPath: movedDocument.path), "The workspace must have moved before the index failed")
            }
            XCTAssertEqual(manager.globalCustomStorageURL?.path, storageRoot.path)
            XCTAssertEqual(UserDefaults.standard.string(forKey: "GlobalCustomStorageURL"), storageRoot.path)
            let restarted = makeManager(windowID: -792)
            await restarted.awaitInitialized()
            let recovered = try XCTUnwrap(restarted.workspace(withID: workspace.id))
            XCTAssertEqual(recovered.registeredDocumentURL?.path, movedDocument.path)
            XCTAssertNil(recovered.customStoragePath)

            try FileManager.default.removeItem(at: blockedIndex)
            try await restarted.updateGlobalStoragePath(selectedRoot)
            XCTAssertEqual(UserDefaults.standard.string(forKey: "GlobalCustomStorageURL"), destination.path)
            let afterRetry = makeManager(windowID: -793)
            await afterRetry.awaitInitialized()
            XCTAssertEqual(afterRetry.workspace(withID: workspace.id)?.registeredDocumentURL?.path, movedDocument.path)
        }

        func testMCPGitArtifactPublicationDoesNotRecreateRelocatedWorkspaceDirectory() async throws {
            try await assertGitArtifactRefusesRelocatedWorkspace(moveBeforeRequest: false)
        }

        func testMCPGitArtifactPublicationRefusesStaleSecondLegacyManagerAfterRelocation() async throws {
            try await assertGitArtifactRefusesRelocatedWorkspace(moveBeforeRequest: true)
        }

        func testPromptGitPublicationDoesNotRecreateRelocatedWorkspaceDirectory() async throws {
            try await assertGitArtifactRefusesRelocatedWorkspace(moveBeforeRequest: false, viaPrompt: true)
        }

        func testPromptGitPublicationRefusesStaleSecondLegacyManagerAfterRelocation() async throws {
            try await assertGitArtifactRefusesRelocatedWorkspace(moveBeforeRequest: true, viaPrompt: true)
        }

        private func assertGitArtifactRefusesRelocatedWorkspace(moveBeforeRequest: Bool, viaPrompt: Bool = false) async throws {
            let git = try ReviewGitRepositoryFixture(parentDirectory: storageRoot)
            defer { git.cleanup() }
            let repo = git.sandbox
            _ = try git.runGit(["init", "-b", "main"], at: repo)
            try git.write("initial\n", to: "README.md", at: repo)
            _ = try git.runGit(["add", "README.md"], at: repo)
            try git.commit("initial", at: repo)
            try git.write("changed\n", to: "README.md", at: repo)

            let workspace = WorkspaceModel(name: "Git relocation", repoPaths: [repo.path])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let composition = WindowStateCompositionFactory.make(
                windowID: -788, deferredInitialAgentSystemWorkspaceRefresh: true,
                sharedMCPService: MCPService(),
                keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
                loadStoredAPISettingsDataOnInit: false, automaticProviderModelDiscoveryEnabled: false
            )
            let manager = composition.workspaceManager
            managers.append(manager)
            await manager.awaitInitialized()
            let loaded = try XCTUnwrap(manager.workspace(withID: workspace.id))
            _ = await manager.switchWorkspace(to: loaded, saveState: false, reason: "Git relocation test")
            let reconciliation = try XCTUnwrap(manager.requestRootReconciliation(workspaceID: loaded.id))
            _ = try await manager.awaitRootReconciliationCompletion(ticket: reconciliation)
            if viaPrompt {
                await composition.promptManager.gitViewModel.refresh()
                try await AsyncTestWait.waitUntil("Prompt Git repository is available") {
                    composition.promptManager.gitViewModel.gitRootPath != nil
                }
            }
            let tools = await composition.mcpServer.windowMCPTools
            let gitTool = try XCTUnwrap(tools.first { $0.name == "git" })
            let oldDirectory = try XCTUnwrap(manager.qualifiedSidecarDirectory(for: loaded))
            let selectedRoot = storageRoot.appendingPathComponent("git-relocated", isDirectory: true)
            let invocation = ToolInvocationContext.trustedLocal(
                toolName: gitTool.name, metadata: .init(connectionID: nil, clientName: nil, windowID: -788)
            )

            let mover: WorkspaceManagerViewModel
            if moveBeforeRequest {
                mover = makeManager(windowID: -794)
                await mover.awaitInitialized()
                try await mover.updateGlobalStoragePath(selectedRoot)
                let stale = try XCTUnwrap(manager.workspace(withID: workspace.id))
                XCTAssertEqual(stale.registeredDocumentURL?.deletingLastPathComponent().path, oldDirectory.path)
                XCTAssertFalse(FileManager.default.fileExists(atPath: oldDirectory.path))
            } else {
                mover = manager
            }
            do {
                try await GitDiffSnapshotPublisher.$test_beforeSnapshotCommit.withValue({ @MainActor in
                    if !moveBeforeRequest {
                        try await mover.updateGlobalStoragePath(selectedRoot)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDirectory.path))
                    }
                }) {
                    if viaPrompt {
                        _ = try await composition.promptManager.publishGitDiffArtifacts(inclusionMode: .all, vsBranch: "HEAD")
                    } else {
                        _ = try await MCPInvocationContextBridge.withInvocation(invocation) {
                            try await gitTool(["op": .string("diff"), "artifacts": .bool(true), "repo_root": .string(repo.path)])
                        }
                    }
                }
                XCTFail("A stale artifact publication must be refused")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Workspace storage changed during the Git operation"), "\(error)")
            }
            let relocated = try XCTUnwrap(mover.workspace(withID: workspace.id))
            let newDirectory = try XCTUnwrap(mover.qualifiedSidecarDirectory(for: relocated))
            XCTAssertNotEqual(newDirectory, oldDirectory, "The move must have happened while publishing")
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldDirectory.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: newDirectory.appendingPathComponent("workspace.json").path))
        }

        func testAuthoritativeRetirementSurvivesReloadPreservesSidecarsAndUnhideRestoresDetection() async throws {
            let mergedPromptID = UUID()
            let duplicateTabID = UUID()
            let duplicateAgentSessionID = UUID()
            let duplicateChatSessionID = UUID()
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical",
                repoPaths: ["/tmp/shared-workspace-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "User Hidden Duplicate",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100),
                selectedMetaPromptIDs: [mergedPromptID],
                isHiddenInMenus: true,
                composeTabs: [
                    ComposeTabState(
                        id: duplicateTabID,
                        name: "Recovered history",
                        activeChatSessionID: duplicateChatSessionID,
                        activeAgentSessionID: duplicateAgentSessionID
                    )
                ],
                activeComposeTabID: duplicateTabID
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let chatsDirectory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            let agentSessionsDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            let chatSidecarURL = chatsDirectory.appendingPathComponent(
                "ChatSession-\(duplicateChatSessionID.uuidString).json"
            )
            let agentSidecarURL = agentSessionsDirectory.appendingPathComponent(
                "AgentSession-\(duplicateAgentSessionID.uuidString).json"
            )
            try FileManager.default.createDirectory(at: chatsDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: agentSessionsDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(ChatSession(
                id: duplicateChatSessionID,
                workspaceID: duplicate.id,
                composeTabID: duplicateTabID,
                name: "Recovered Oracle history",
                messages: [
                    StoredMessage(
                        isUser: false,
                        rawText: "Recovered transcript content",
                        sequenceIndex: 0
                    )
                ]
            )).write(to: chatSidecarURL, options: .atomic)
            try JSONEncoder().encode(AgentSession(
                id: duplicateAgentSessionID,
                workspaceID: duplicate.id,
                composeTabID: duplicateTabID,
                name: "Recovered Agent history",
                itemCount: 7
            )).write(to: agentSidecarURL, options: .atomic)

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-duplicate-retirement-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }
            let bootstrappedSnapshot = await runtime.workspaceStore.snapshot()
            let bootstrappedWorkspaceIDs = Set(bootstrappedSnapshot.workspaces.map(\.document.workspaceID))
            XCTAssertEqual(bootstrappedWorkspaceIDs, Set([canonical.id, duplicate.id]))
            let authorityClient = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: -781
            )
            let canonicalSnapshot = try XCTUnwrap(bootstrappedSnapshot.workspaces.first {
                $0.document.workspaceID == canonical.id
            })
            let materializeOutcome = try await authorityClient.replaceWorking(
                canonical,
                fileURL: workspaceFileURL(for: canonical),
                expectedWorkspaceRevision: canonicalSnapshot.revisions.workingRevision
            )
            XCTAssertTrue(
                materializeOutcome.disposition == .applied
                    || materializeOutcome.disposition == .unchanged
                    || materializeOutcome.disposition == .deduplicated
            )

            let manager = makeManager(
                windowID: -781,
                domainWorkspaceAuthorityClient: authorityClient
            )
            let backupDirectory = storageRoot.appendingPathComponent("cleanup-backups", isDirectory: true)
            manager.setDuplicateCleanupBackupDirectoryForTesting(backupDirectory)
            await manager.awaitInitialized()
            let presentationBridge = DomainWorkspacePresentationBridge(
                workspaceManager: manager,
                client: authorityClient
            )
            presentationBridge.start()
            defer { presentationBridge.stop() }
            let initialProjectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedInitial = await presentationBridge.waitUntilProjected(through: initialProjectionSequence)
            XCTAssertTrue(projectedInitial)

            XCTAssertFalse(manager.supportsGlobalStorageRelocation)
            let relocations: [@MainActor () async throws -> Void] = [
                { try await manager.updateGlobalStoragePath(self.storageRoot.appendingPathComponent("unadmitted-relocation")) },
                { try await manager.resetGlobalStorageToDefault() }
            ]
            for relocate in relocations {
                do {
                    try await relocate()
                    XCTFail("Registered storage relocation must be refused")
                } catch {
                    XCTAssertEqual((error as? CocoaError)?.code, .featureUnsupported)
                }
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: workspaceFileURL(for: canonical).path))

            let canonicalIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == canonical.id })
            let projectedCanonical = manager.workspaces[canonicalIndex]
            var mismatchedCanonical = projectedCanonical
            mismatchedCanonical.currentPromptText = "Uncommitted cleanup attempt"
            manager.workspaces[canonicalIndex] = mismatchedCanonical
            let authoritySnapshot = await authorityClient.snapshot()
            let canonicalBeforeLocalSave = try XCTUnwrap(authoritySnapshot.workspaces.first {
                $0.document.workspaceID == canonical.id
            })
            let suppressedOlderEcho = await presentationBridge.suppressSelfEchoForTesting(DomainWorkspaceEvent(
                runtimeID: runtime.identity.runtimeID,
                sequence: authoritySnapshot.publicationSequence,
                catalogRevision: authoritySnapshot.catalogRevision,
                kind: .workingStateCommitted,
                workspaceID: canonical.id,
                contextID: nil,
                operationID: UUID(),
                origin: .appPresentation(windowID: -781),
                revisions: canonicalBeforeLocalSave.revisions,
                timestamp: Date(),
                diagnostic: nil
            ))
            XCTAssertTrue(suppressedOlderEcho)
            XCTAssertEqual(
                manager.workspace(withID: canonical.id)?.currentPromptText,
                mismatchedCanonical.currentPromptText,
                "An older accepted self-echo must not overwrite a newer local edit."
            )
            let baselineAfterOlderEcho = manager.debugDomainAuthorityBaseline(for: canonical.id)
            XCTAssertEqual(baselineAfterOlderEcho.revisions, canonicalBeforeLocalSave.revisions)
            XCTAssertEqual(baselineAfterOlderEcho.digest, canonicalBeforeLocalSave.document.contentDigest)

            let projectionClient = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: -790
            )
            let projectionSnapshot = await projectionClient.snapshot()
            let projectionDuplicate = try XCTUnwrap(projectionSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            var projectionTrigger = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: projectionDuplicate.document.documentBytes,
                fileURL: projectionDuplicate.document.fileURL
            )
            projectionTrigger.currentPromptText = "Unrelated projection trigger"
            let projectionOutcome = try await projectionClient.save(
                projectionTrigger,
                fileURL: projectionDuplicate.document.fileURL,
                expectedWorkspaceRevision: projectionDuplicate.revisions.workingRevision,
                expectedContentDigest: projectionDuplicate.document.contentDigest
            )
            XCTAssertTrue(
                projectionOutcome.disposition == .applied
                    || projectionOutcome.disposition == .unchanged
                    || projectionOutcome.disposition == .deduplicated
            )
            let projectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedTrigger = await presentationBridge.waitUntilProjected(through: projectionSequence)
            XCTAssertTrue(projectedTrigger)
            XCTAssertEqual(
                manager.workspace(withID: canonical.id)?.currentPromptText,
                mismatchedCanonical.currentPromptText,
                "An unrelated projection must not reapply an older accepted self-echo."
            )

            _ = try await manager.saveWorkspaceToFileAsync(
                mismatchedCanonical,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false
            )
            let canonicalAfterLocalSave = try await authoritativeWorkspace(canonical.id, in: runtime)
            XCTAssertEqual(
                canonicalAfterLocalSave.currentPromptText,
                mismatchedCanonical.currentPromptText,
                "The preserved local edit must save from the advanced authority baseline."
            )

            // Runtime and the manager bootstrapped both records; now make the retired legacy index
            // stale. Cleanup must re-plan from DomainRuntime rather than making it authoritative.
            try writeLegacyIndex([canonical])

            XCTAssertEqual(
                manager.duplicateWorkspaceGroups().count,
                1,
                "A user-hidden, unretired workspace must remain detectable as a duplicate."
            )
            if manager.activeWorkspaceID != canonical.id {
                let canonicalSwitch = try await manager.requestWorkspaceSwitch(
                    to: XCTUnwrap(manager.workspace(withID: canonical.id)),
                    saveState: false,
                    reason: "duplicateCleanupTestSetup"
                )
                XCTAssertTrue(canonicalSwitch.didSwitch)
            }
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 1)
            XCTAssertEqual(cleanup.retiredWorkspaceIDs, [duplicate.id])
            XCTAssertTrue(cleanup.skipped.isEmpty, "Unexpected skips: \(cleanup.skipped)")
            XCTAssertEqual(cleanup.backupURL?.deletingLastPathComponent(), backupDirectory)
            XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(cleanup.backupURL).path))

            let locallyRetired = try XCTUnwrap(manager.workspace(withID: duplicate.id))
            XCTAssertTrue(locallyRetired.isHiddenInMenus)
            XCTAssertEqual(locallyRetired.consolidatedIntoWorkspaceID, canonical.id)
            let staleHideResult = try await manager.setWorkspaceHiddenFromSnapshot(
                duplicate,
                hidden: true
            )
            XCTAssertEqual(staleHideResult.consolidatedIntoWorkspaceID, canonical.id)
            var rejectedStaleOrdinaryUnhide = false
            do {
                _ = try await manager.setWorkspaceHiddenFromSnapshot(
                    duplicate,
                    hidden: false
                )
            } catch {
                rejectedStaleOrdinaryUnhide = true
            }
            XCTAssertTrue(rejectedStaleOrdinaryUnhide)
            XCTAssertEqual(
                manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id
            )
            let staleManager = makeManager(windowID: -789)
            await staleManager.awaitInitialized()
            let staleSwitch = await staleManager.switchWorkspace(
                to: duplicate,
                saveState: false,
                reason: "staleRetiredRecoveryTest"
            )
            XCTAssertFalse(staleSwitch.didSwitch)
            XCTAssertNotEqual(staleManager.activeWorkspaceID, duplicate.id)
            XCTAssertEqual(
                staleManager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id
            )

            let staleIndexEntries = try legacyIndexEntries()
            XCTAssertEqual(staleIndexEntries.map(\.id), [canonical.id])

            let authorityInventory = await manager.loadWorkspaceSnapshotFromDisk()
            let authorityUserInventory = authorityInventory.filter { !$0.isSystemWorkspace }
            XCTAssertEqual(Set(authorityUserInventory.map(\.id)), Set([canonical.id, duplicate.id]))
            let defaultInventory = WindowRoutingService.workspaceInventoryModels(
                authorityInventory,
                authorityIncompleteWorkspaceIDs: manager.pendingConsolidatedRestoreIDs,
                includeHidden: false
            )
            XCTAssertEqual(defaultInventory.filter { !$0.isSystemWorkspace }.map(\.id), [canonical.id])
            let recoveryInventory = WindowRoutingService.workspaceInventoryModels(
                authorityInventory,
                authorityIncompleteWorkspaceIDs: manager.pendingConsolidatedRestoreIDs,
                includeHidden: true
            )
            let inventoryRetired = try XCTUnwrap(recoveryInventory.first { $0.id == duplicate.id })
            XCTAssertTrue(inventoryRetired.isHiddenInMenus)
            XCTAssertEqual(inventoryRetired.consolidatedIntoWorkspaceID, canonical.id)

            let markedSwitch = await manager.requestWorkspaceSwitch(to: inventoryRetired)
            XCTAssertFalse(markedSwitch.didSwitch)

            let authoritativeCanonical = try await authoritativeWorkspace(
                canonical.id,
                in: runtime
            )
            XCTAssertTrue(authoritativeCanonical.selectedMetaPromptIDs.contains(mergedPromptID))
            let mergedTab = try XCTUnwrap(authoritativeCanonical.composeTabs.first {
                $0.id == duplicateTabID
            })
            XCTAssertEqual(mergedTab.activeAgentSessionID, duplicateAgentSessionID)
            XCTAssertEqual(mergedTab.activeChatSessionID, duplicateChatSessionID)

            let canonicalChatSidecarURL = sidecarWorkspaceDirectory(for: canonical, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
                .appendingPathComponent(chatSidecarURL.lastPathComponent)
            let canonicalAgentSidecarURL = sidecarWorkspaceDirectory(for: canonical, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
                .appendingPathComponent(agentSidecarURL.lastPathComponent)
            let migratedChat = try JSONDecoder().decode(
                ChatSession.self,
                from: Data(contentsOf: canonicalChatSidecarURL)
            )
            let migratedAgent = try JSONDecoder().decode(
                AgentSession.self,
                from: Data(contentsOf: canonicalAgentSidecarURL)
            )
            XCTAssertEqual(migratedChat.workspaceID, canonical.id)
            XCTAssertEqual(migratedChat.composeTabID, duplicateTabID)
            XCTAssertEqual(migratedChat.messages.map(\.rawText), ["Recovered transcript content"])
            XCTAssertEqual(migratedAgent.workspaceID, canonical.id)
            XCTAssertEqual(migratedAgent.composeTabID, duplicateTabID)
            XCTAssertEqual(migratedAgent.name, "Recovered Agent history")
            XCTAssertEqual(migratedAgent.effectiveItemCount, 7)

            let authoritativeRetired = try await authoritativeWorkspace(
                duplicate.id,
                in: runtime
            )
            XCTAssertTrue(authoritativeRetired.isHiddenInMenus)
            XCTAssertEqual(authoritativeRetired.consolidatedIntoWorkspaceID, canonical.id)
            XCTAssertTrue(FileManager.default.fileExists(atPath: chatSidecarURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: agentSidecarURL.path))

            let retiredProjectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedRetirement = await presentationBridge.waitUntilProjected(through: retiredProjectionSequence)
            XCTAssertTrue(projectedRetirement)
            let unrelated = WorkspaceModel(
                name: "Unrelated projection trigger",
                repoPaths: ["/tmp/unrelated-projection-trigger"]
            )
            let unrelatedOutcome = try await authorityClient.create(
                unrelated,
                fileURL: workspaceFileURL(for: unrelated)
            )
            XCTAssertEqual(unrelatedOutcome.disposition, .applied)
            let unrelatedProjectionSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let projectedUnrelated = await presentationBridge.waitUntilProjected(through: unrelatedProjectionSequence)
            XCTAssertTrue(projectedUnrelated)
            XCTAssertEqual(
                manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id,
                "A later projection must not resurrect the bridge's pre-retirement model."
            )

            // Make the reload assertion start false, so the wait proves the authority projection
            // completed instead of passing immediately on the already-projected retirement.
            manager.applyWorkspaceHiddenStateInMemory(
                workspaceID: duplicate.id,
                hidden: false,
                consolidatedIntoWorkspaceID: nil,
                dateModified: Date()
            )
            XCTAssertEqual(
                manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID,
                canonical.id,
                "A stale hidden-state fan-out must not erase a newer retirement marker."
            )
            let retiredIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == duplicate.id })
            manager.workspaces[retiredIndex].consolidatedIntoWorkspaceID = nil
            manager.reloadWorkspacesFromDisk()
            let reloadDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID != canonical.id,
                  ContinuousClock.now < reloadDeadline
            {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID, canonical.id)
            XCTAssertTrue(manager.duplicateWorkspaceGroups().isEmpty)

            let projectedRetired = try XCTUnwrap(manager.workspace(withID: duplicate.id))
            let restoreGate = WorkspaceDuplicateCleanupSuspensionGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, _ in
                guard workspaceID == duplicate.id else { return }
                await restoreGate.wait()
            }
            let restoreTask = Task { @MainActor in
                try await manager.setWorkspaceHiddenFromSnapshot(
                    inventoryRetired,
                    hidden: false
                )
            }
            let pendingDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !manager.pendingConsolidatedRestoreIDs.contains(duplicate.id),
                  ContinuousClock.now < pendingDeadline
            {
                await Task.yield()
            }
            XCTAssertTrue(manager.pendingConsolidatedRestoreIDs.contains(duplicate.id))
            let blockedSwitch = await manager.requestWorkspaceSwitch(to: projectedRetired)
            XCTAssertFalse(blockedSwitch.didSwitch)
            await restoreGate.open()
            let restored = try await restoreTask.value
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            XCTAssertFalse(restored.isHiddenInMenus)
            XCTAssertNil(restored.consolidatedIntoWorkspaceID)
            XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(duplicate.id))
            var rejectedStaleRetiredHide = false
            do {
                _ = try await manager.setWorkspaceHiddenFromSnapshot(
                    inventoryRetired,
                    hidden: true
                )
            } catch {
                rejectedStaleRetiredHide = true
            }
            XCTAssertTrue(rejectedStaleRetiredHide)
            XCTAssertNil(manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID)

            let authoritativeRestored = try await authoritativeWorkspace(
                duplicate.id,
                in: runtime
            )
            XCTAssertFalse(authoritativeRestored.isHiddenInMenus)
            XCTAssertNil(authoritativeRestored.consolidatedIntoWorkspaceID)
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: chatSidecarURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: agentSidecarURL.path))
        }

        func testConcurrentAuthorityUpdateWinsInsteadOfBeingOverwrittenByCleanup() async throws {
            let mergedPromptID = UUID()
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical",
                repoPaths: ["/tmp/concurrent-cleanup-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "Duplicate",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100),
                selectedMetaPromptIDs: [mergedPromptID]
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let configuration = DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-duplicate-concurrent-save-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            )
            let runtime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            let competingRuntime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await runtime.start()
            try await competingRuntime.start()
            defer {
                Task {
                    _ = await runtime.shutdown()
                    _ = await competingRuntime.shutdown()
                }
            }

            let managerClient = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -782)
            let externalClient = DomainWorkspaceAuthorityClient(store: competingRuntime.workspaceStore, windowID: -783)
            let manager = makeManager(windowID: -782, domainWorkspaceAuthorityClient: managerClient)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("cleanup-backups", isDirectory: true)
            )
            await manager.awaitInitialized()
            let presentationBridge = DomainWorkspacePresentationBridge(
                workspaceManager: manager,
                client: managerClient
            )
            presentationBridge.start()
            defer {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                presentationBridge.stop()
            }
            let initialSnapshot = await runtime.workspaceStore.snapshot()
            let projectedInitial = await presentationBridge.waitUntilProjected(
                through: initialSnapshot.publicationSequence
            )
            XCTAssertTrue(projectedInitial)

            let externalPrompt = "Concurrent authority winner"
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, remainingRetryCount in
                guard workspaceID == canonical.id, remainingRetryCount == 1 else { return }
                do {
                    let before = await externalClient.snapshot()
                    let authoritative = try XCTUnwrap(before.workspaces.first {
                        $0.document.workspaceID == canonical.id
                    })
                    var externalWinner = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                        documentBytes: authoritative.document.documentBytes,
                        fileURL: authoritative.document.fileURL
                    )
                    externalWinner.currentPromptText = externalPrompt
                    externalWinner.dateModified = Date(timeIntervalSince1970: 300)
                    let outcome = try await externalClient.save(
                        externalWinner,
                        fileURL: authoritative.document.fileURL,
                        expectedWorkspaceRevision: authoritative.revisions.workingRevision,
                        expectedContentDigest: authoritative.document.contentDigest
                    )
                    XCTAssertTrue(
                        outcome.disposition == .applied
                            || outcome.disposition == .unchanged
                            || outcome.disposition == .deduplicated
                    )
                } catch {
                    XCTFail("Failed to install concurrent authority winner: \(error)")
                }
            }

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("persist_failed:")
            }, "Unexpected skips: \(cleanup.skipped)")

            let authoritativeCanonical = try await authoritativeWorkspace(canonical.id, in: runtime)
            XCTAssertEqual(authoritativeCanonical.currentPromptText, externalPrompt)
            XCTAssertFalse(authoritativeCanonical.selectedMetaPromptIDs.contains(mergedPromptID))
            XCTAssertEqual(manager.workspace(withID: canonical.id), authoritativeCanonical)

            let finalSnapshot = await runtime.workspaceStore.snapshot()
            let finalCanonical = try XCTUnwrap(finalSnapshot.workspaces.first {
                $0.document.workspaceID == canonical.id
            })
            let managerBaseline = manager.debugDomainAuthorityBaseline(for: canonical.id)
            XCTAssertEqual(managerBaseline.revisions, finalCanonical.revisions)
            XCTAssertEqual(managerBaseline.digest, finalCanonical.document.contentDigest)
            XCTAssertEqual(managerBaseline.health, finalCanonical.health)

            let authoritativeDuplicate = try await authoritativeWorkspace(duplicate.id, in: runtime)
            XCTAssertNil(authoritativeDuplicate.consolidatedIntoWorkspaceID)
            XCTAssertFalse(authoritativeDuplicate.isHiddenInMenus)
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)

            let competingSnapshot = await externalClient.snapshot()
            let competingDuplicate = try XCTUnwrap(competingSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            var externallyRetired = duplicate
            externallyRetired.isHiddenInMenus = true
            externallyRetired.consolidatedIntoWorkspaceID = canonical.id
            externallyRetired.dateModified = Date(timeIntervalSince1970: 400)
            let retirementOutcome = try await externalClient.save(
                externallyRetired,
                fileURL: competingDuplicate.document.fileURL,
                expectedWorkspaceRevision: competingDuplicate.revisions.workingRevision,
                expectedContentDigest: competingDuplicate.document.contentDigest
            )
            XCTAssertTrue(
                retirementOutcome.disposition == .applied
                    || retirementOutcome.disposition == .unchanged
                    || retirementOutcome.disposition == .deduplicated
            )

            let retiredSnapshot = await externalClient.snapshot()
            let retiredDuplicate = try XCTUnwrap(retiredSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            let reservedSavedOperationID = UUID()
            _ = try await externalClient.replaceWorking(
                externallyRetired,
                fileURL: retiredDuplicate.document.fileURL,
                expectedWorkspaceRevision: retiredDuplicate.revisions.workingRevision,
                operationID: reservedSavedOperationID
            )
            let restoreSnapshot = await externalClient.snapshot()
            let restoreBaseline = try XCTUnwrap(restoreSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            var incompleteWorkingRestore = duplicate
            incompleteWorkingRestore.currentPromptText = "Exact incomplete restore"
            let incompleteRestore = try await externalClient.saveFailClosed(
                incompleteWorkingRestore,
                fileURL: restoreBaseline.document.fileURL,
                expectedWorkspaceRevision: restoreBaseline.revisions.workingRevision,
                expectedContentDigest: restoreBaseline.document.contentDigest,
                operationIDs: DomainWorkspaceSaveOperationIDs(
                    working: UUID(),
                    saved: reservedSavedOperationID
                )
            )
            XCTAssertTrue(incompleteRestore.workingCommitted)
            XCTAssertEqual(incompleteRestore.saved?.errorCode, .operationIDCollision)

            let staleRuntimeSnapshot = await managerClient.snapshot()
            let staleRuntimeDuplicate = try XCTUnwrap(staleRuntimeSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            XCTAssertNil(staleRuntimeDuplicate.document.metadata.consolidatedIntoWorkspaceID)
            var staleRename = duplicate
            staleRename.name = "Stale rename"
            let staleRenameOutcome = try await managerClient.save(
                staleRename,
                fileURL: staleRuntimeDuplicate.document.fileURL,
                expectedWorkspaceRevision: staleRuntimeDuplicate.revisions.workingRevision,
                expectedContentDigest: staleRuntimeDuplicate.document.contentDigest
            )
            XCTAssertEqual(staleRenameOutcome.disposition, .conflict)
            XCTAssertEqual(staleRenameOutcome.errorCode, .stateConflict)
            let preservedSnapshot = await managerClient.snapshot()
            let preservedIncomplete = try XCTUnwrap(preservedSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })

            let refreshedStaleRenameOutcome = try await managerClient.save(
                staleRename,
                fileURL: preservedIncomplete.document.fileURL,
                expectedWorkspaceRevision: preservedIncomplete.revisions.workingRevision,
                expectedContentDigest: preservedIncomplete.document.contentDigest
            )
            XCTAssertEqual(refreshedStaleRenameOutcome.disposition, .conflict)
            XCTAssertEqual(refreshedStaleRenameOutcome.errorCode, .stateConflict)

            let finalPreservedSnapshot = await managerClient.snapshot()
            let finalPreservedIncomplete = try XCTUnwrap(finalPreservedSnapshot.workspaces.first {
                $0.document.workspaceID == duplicate.id
            })
            XCTAssertNotNil(finalPreservedIncomplete.revisions.dirtyRevision)
            let preservedWorking = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: finalPreservedIncomplete.document.documentBytes
            )
            XCTAssertEqual(preservedWorking.currentPromptText, incompleteWorkingRestore.currentPromptText)
            let stillRetiredOnDisk = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: Data(contentsOf: finalPreservedIncomplete.document.fileURL)
            )
            XCTAssertEqual(stillRetiredOnDisk.consolidatedIntoWorkspaceID, canonical.id)
        }

        func testMergedCanonicalWorkspaceKeepsCanonicalColorElseFirstColoredDuplicate() {
            let uncolored = WorkspaceModel(name: "Duplicate uncolored", repoPaths: [])
            let red = WorkspaceModel(name: "Duplicate red", repoPaths: [], color: "red")
            let green = WorkspaceModel(name: "Duplicate green", repoPaths: [], color: "green")
            let coloredCanonical = WorkspaceModel(name: "Canonical", repoPaths: [], color: "blue")
            var plainCanonical = coloredCanonical
            plainCanonical.color = nil

            func merged(_ canonical: WorkspaceModel, _ duplicates: [WorkspaceModel]) -> String? {
                WorkspaceManagerViewModel.mergedCanonicalWorkspace(canonical: canonical, duplicates: duplicates).color
            }
            XCTAssertEqual(merged(coloredCanonical, [uncolored, red, green]), "blue")
            XCTAssertEqual(merged(plainCanonical, [uncolored, red, green]), "red")
            XCTAssertNil(merged(plainCanonical, [uncolored]))
        }

        func testWorkspaceRetirementMarkerRoundTripsAndDefaultsToNil() throws {
            let canonicalID = UUID()
            let retired = WorkspaceModel(
                name: "Retired",
                repoPaths: ["/tmp/retired"],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: canonicalID
            )
            let roundTripped = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: JSONEncoder().encode(retired)
            )
            XCTAssertEqual(roundTripped.consolidatedIntoWorkspaceID, canonicalID)
            XCTAssertEqual(roundTripped, retired)

            let ordinary = WorkspaceModel(name: "Ordinary", repoPaths: ["/tmp/ordinary"])
            let legacyCompatible = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: JSONEncoder().encode(ordinary)
            )
            XCTAssertNil(legacyCompatible.consolidatedIntoWorkspaceID)
        }

        func testBothSidecarFamiliesPreflightBeforeEitherWrites() async throws {
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical preflight target",
                repoPaths: ["/tmp/sidecar-preflight-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "Duplicate preflight source",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100)
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let sourceAgentDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            let sourceChatDirectory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceAgentDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sourceChatDirectory, withIntermediateDirectories: true)

            let sessionID = UUID()
            let agentFilename = "AgentSession-\(sessionID.uuidString).json"
            let sourceAgentURL = sourceAgentDirectory.appendingPathComponent(agentFilename)
            try JSONEncoder().encode(AgentSession(
                id: sessionID,
                workspaceID: duplicate.id,
                name: "Prepared only"
            )).write(to: sourceAgentURL, options: .atomic)
            let invalidChatURL = sourceChatDirectory
                .appendingPathComponent("ChatSession-\(UUID().uuidString).json")
            try Data("not-json".utf8).write(to: invalidChatURL, options: .atomic)

            let manager = makeManager(windowID: -786)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("preflight-backups", isDirectory: true)
            )
            await manager.awaitInitialized()

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_preflight_failed:")
            })

            let destinationAgentURL = sidecarWorkspaceDirectory(for: canonical, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
                .appendingPathComponent(agentFilename)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destinationAgentURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceAgentURL.path))
            XCTAssertNotNil(manager.workspace(withID: duplicate.id))
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)

            try FileManager.default.removeItem(at: invalidChatURL)
            try FileManager.default.removeItem(at: sourceAgentURL)
            let pendingSessionID = UUID()
            let pendingWriteEntered = WorkspaceDuplicateCleanupSuspensionGate()
            let releasePendingWrite = WorkspaceDuplicateCleanupSuspensionGate()
            await AgentSessionDataService.shared.test_setBeforeSessionWriteHook { url in
                guard url.lastPathComponent == "AgentSession-\(pendingSessionID.uuidString).json" else { return }
                await pendingWriteEntered.open()
                await releasePendingWrite.wait()
            }
            let pendingSave = Task {
                try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(
                        id: pendingSessionID,
                        workspaceID: duplicate.id,
                        name: "Pending new source"
                    ),
                    for: duplicate
                )
            }
            await pendingWriteEntered.wait()

            let pendingCleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(pendingCleanup.groupsDetected, 1)
            XCTAssertEqual(pendingCleanup.groupsConsolidated, 0)
            XCTAssertTrue(pendingCleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(pendingCleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_migration_failed:")
            })
            XCTAssertNotNil(manager.workspace(withID: duplicate.id))

            await releasePendingWrite.open()
            _ = try await pendingSave.value
            await AgentSessionDataService.shared.test_setBeforeSessionWriteHook(nil)
        }

        func testGroupedOracleHistoryPreventsRetirementWithoutMovingEitherSidecarFamily() async throws {
            let canonical = WorkspaceModel(
                name: "Canonical grouped target",
                repoPaths: ["/tmp/grouped-sidecar-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                name: "Duplicate grouped source",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100)
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])
            let tabID = UUID()
            let owner = try OracleViewModel.oracleGroupOwner(workspaceID: duplicate.id, tabID: tabID)
            let models = try ["model-a", "model-b"].map { try OracleModelReference(modelID: $0) }
            let descriptor = try OracleGroupDescriptor(size: models.count)
            let members = try models.enumerated().map { index, model in
                try OracleGroupMember(
                    laneID: OracleLaneID(index: index),
                    memberID: OracleMemberID(rawValue: UUID()),
                    publicChatID: "grouped-\(index)",
                    model: model
                )
            }
            let group = try OracleGroupDocument(
                group: descriptor,
                owner: owner,
                name: "Preserved group",
                revision: 1,
                createdAt: Date(),
                updatedAt: Date(),
                roster: OracleRoster(primary: models[0], additional: [models[1]]),
                members: members,
                turns: [OracleTurnRecord(
                    input: OracleInput(mode: .chat, userMessage: "Question"),
                    state: .prepared,
                    startedAt: Date()
                )]
            )
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await store.create(group)
            addTeardownBlock {
                try await store.delete(groupID: descriptor.id, owner: owner, expectedRevision: group.revision)
            }
            var originalPayloads: [URL: Data] = [:]
            for member in members {
                let directory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                    .appendingPathComponent("Chats", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("ChatSession-\(member.memberID.rawValue.uuidString).json")
                let data = try JSONEncoder().encode(ChatSession(
                    id: member.memberID.rawValue,
                    workspaceID: duplicate.id,
                    composeTabID: tabID,
                    oracleGroupID: descriptor.id.rawValue,
                    oracleLaneIndex: member.laneID.index,
                    oracleGroupSize: members.count,
                    oracleModelRaw: member.model.modelID,
                    name: "Grouped history",
                    shortID: member.publicChatID
                ))
                try data.write(to: url, options: .atomic)
                originalPayloads[url] = data
            }
            let agent = AgentSession(workspaceID: duplicate.id, name: "Keep with Oracle history")
            let agentDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
            let agentURL = agentDirectory.appendingPathComponent("AgentSession-\(agent.id.uuidString).json")
            let agentData = try JSONEncoder().encode(agent)
            try agentData.write(to: agentURL, options: .atomic)
            originalPayloads[agentURL] = agentData

            let manager = makeManager(windowID: -789)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("grouped-backups", isDirectory: true)
            )
            await manager.awaitInitialized()
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()

            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_preflight_failed:")
            })
            XCTAssertNil(manager.workspace(withID: duplicate.id)?.consolidatedIntoWorkspaceID)
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)
            for (url, data) in originalPayloads {
                XCTAssertEqual(try Data(contentsOf: url), data)
                let root = url == agentURL ? agentWorkspaceRoot! : chatWorkspaceRoot!
                let destination = sidecarWorkspaceDirectory(for: canonical, root: root)
                    .appendingPathComponent(url.deletingLastPathComponent().lastPathComponent)
                    .appendingPathComponent(url.lastPathComponent)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            }
            let retained = try await store.load(groupID: descriptor.id, owner: owner)
            XCTAssertEqual(retained, group)
        }

        func testChatCommitFailureWithdrawsTheAlreadyCommittedAgentBatch() async throws {
            let canonical = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 200),
                name: "Canonical rollback target",
                repoPaths: ["/tmp/sidecar-rollback-root"],
                lastUsed: Date(timeIntervalSince1970: 200)
            )
            let duplicate = WorkspaceModel(
                id: UUID(),
                dateModified: Date(timeIntervalSince1970: 100),
                name: "Duplicate rollback source",
                repoPaths: canonical.repoPaths,
                lastUsed: Date(timeIntervalSince1970: 100)
            )
            try writeWorkspace(canonical)
            try writeWorkspace(duplicate)
            try writeLegacyIndex([canonical, duplicate])

            let sourceAgentDirectory = sidecarWorkspaceDirectory(for: duplicate, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            let sourceChatDirectory = sidecarWorkspaceDirectory(for: duplicate, root: chatWorkspaceRoot)
                .appendingPathComponent("Chats", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceAgentDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sourceChatDirectory, withIntermediateDirectories: true)

            let agentSessionID = UUID()
            let agentFilename = "AgentSession-\(agentSessionID.uuidString).json"
            let sourceAgentURL = sourceAgentDirectory.appendingPathComponent(agentFilename)
            try JSONEncoder().encode(AgentSession(
                id: agentSessionID,
                workspaceID: duplicate.id,
                name: "Withdrawn on chat failure"
            )).write(to: sourceAgentURL, options: .atomic)

            let chatSessionID = UUID()
            try sidecarData(
                sessionID: chatSessionID,
                workspaceID: duplicate.id,
                name: "Blocked chat"
            ).write(
                to: sourceChatDirectory
                    .appendingPathComponent("ChatSession-\(chatSessionID.uuidString).json"),
                options: .atomic
            )

            // A regular file where the canonical Chats folder belongs passes Chat preflight -- which
            // reads the source and probes individual destination files -- and then fails the Chat
            // commit. That is the exact ordering that used to leave the Agent copy published.
            let canonicalChatDirectory = sidecarWorkspaceDirectory(for: canonical, root: chatWorkspaceRoot)
            try FileManager.default.createDirectory(
                at: canonicalChatDirectory,
                withIntermediateDirectories: true
            )
            try Data("blocked".utf8).write(
                to: canonicalChatDirectory.appendingPathComponent("Chats"),
                options: .atomic
            )

            let manager = makeManager(windowID: -787)
            manager.setDuplicateCleanupBackupDirectoryForTesting(
                storageRoot.appendingPathComponent("rollback-backups", isDirectory: true)
            )
            await manager.awaitInitialized()

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = []
            defer { WindowStatesManager.shared.allWindows = previousWindows }

            let cleanup = await manager.consolidateDuplicateWorkspaces()
            XCTAssertEqual(cleanup.groupsDetected, 1)
            XCTAssertEqual(cleanup.groupsConsolidated, 0)
            XCTAssertTrue(cleanup.retiredWorkspaceIDs.isEmpty)
            XCTAssertTrue(cleanup.skipped.contains {
                $0.workspaceID == duplicate.id && $0.reason.hasPrefix("sidecar_migration_failed:")
            })

            let destinationAgentDirectory = sidecarWorkspaceDirectory(for: canonical, root: agentWorkspaceRoot)
                .appendingPathComponent("AgentSessions", isDirectory: true)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: destinationAgentDirectory.appendingPathComponent(agentFilename).path
            ))
            if let indexData = try? Data(
                contentsOf: destinationAgentDirectory.appendingPathComponent("AgentSessionIndex.json")
            ) {
                XCTAssertFalse(
                    String(decoding: indexData, as: UTF8.self).contains(agentSessionID.uuidString)
                )
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceAgentURL.path))
            XCTAssertNotNil(manager.workspace(withID: duplicate.id))
            XCTAssertEqual(manager.duplicateWorkspaceGroups().count, 1)
        }

        func testFailClosedSaveReportsAWorkingOnlyCommit() async throws {
            let canonicalID = UUID()
            let canonical = WorkspaceModel(
                id: canonicalID,
                name: "Phase-aware canonical",
                repoPaths: ["/tmp/phase-aware-save"]
            )
            let workspace = WorkspaceModel(
                id: UUID(),
                name: "Phase-aware save",
                repoPaths: ["/tmp/phase-aware-save"],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: canonicalID
            )
            try writeWorkspace(canonical)
            try writeWorkspace(workspace)
            try writeLegacyIndex([canonical, workspace])

            let configuration = DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-phase-aware-save-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("phase-runtime", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("phase-events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("phase-tmp", isDirectory: true),
                externalReloadInterval: nil
            )
            let runtime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -784)
            let initialSnapshot = await client.snapshot()
            let initial = try XCTUnwrap(initialSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            let reservedSavedOperationID = UUID()
            let reservation = try await client.replaceWorking(
                workspace,
                fileURL: initial.document.fileURL,
                expectedWorkspaceRevision: initial.revisions.workingRevision,
                operationID: reservedSavedOperationID
            )
            XCTAssertTrue(
                reservation.disposition == .applied
                    || reservation.disposition == .unchanged
                    || reservation.disposition == .deduplicated
            )

            var updated = workspace
            updated.currentPromptText = "Durable working update"
            updated.isHiddenInMenus = false
            updated.consolidatedIntoWorkspaceID = nil
            let outcome = try await client.saveFailClosed(
                updated,
                fileURL: initial.document.fileURL,
                expectedWorkspaceRevision: reservation.after?.workingRevision
                    ?? reservation.workspace?.revisions.workingRevision
                    ?? initial.revisions.workingRevision,
                expectedContentDigest: reservation.resultingDigest
                    ?? reservation.workspace?.document.contentDigest
                    ?? initial.document.contentDigest,
                operationIDs: DomainWorkspaceSaveOperationIDs(
                    working: UUID(),
                    saved: reservedSavedOperationID
                )
            )

            XCTAssertTrue(outcome.workingCommitted)
            XCTAssertEqual(outcome.saved?.errorCode, .operationIDCollision)
            let afterSnapshot = await client.snapshot()
            let after = try XCTUnwrap(afterSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            XCTAssertNotNil(after.revisions.dirtyRevision)
            let authoritative = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: after.document.documentBytes
            )
            XCTAssertEqual(authoritative.currentPromptText, updated.currentPromptText)
            XCTAssertFalse(authoritative.isHiddenInMenus)
            XCTAssertNil(authoritative.consolidatedIntoWorkspaceID)

            let savedRetiredBytes = try Data(contentsOf: after.document.fileURL)
            let stillRetiredOnDisk = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: savedRetiredBytes
            )
            XCTAssertTrue(stillRetiredOnDisk.isHiddenInMenus)
            XCTAssertEqual(stillRetiredOnDisk.consolidatedIntoWorkspaceID, canonicalID)
            try FileManager.default.removeItem(at: after.document.fileURL)

            let secondClient = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: -787
            )
            let secondManager = makeManager(
                windowID: -787,
                domainWorkspaceAuthorityClient: secondClient
            )
            await secondManager.awaitInitialized()
            let secondBridge = DomainWorkspacePresentationBridge(
                workspaceManager: secondManager,
                client: secondClient
            )
            secondBridge.start()
            defer { secondBridge.stop() }
            let secondSequence = await (runtime.workspaceStore.snapshot()).publicationSequence
            let secondProjected = await secondBridge.waitUntilProjected(through: secondSequence)
            XCTAssertTrue(secondProjected)

            let secondInventory = await secondManager.loadWorkspaceSnapshotFromDisk()
            let secondTarget = try XCTUnwrap(secondInventory.first { $0.id == workspace.id })
            XCTAssertNil(secondTarget.consolidatedIntoWorkspaceID)
            XCTAssertTrue(secondManager.pendingConsolidatedRestoreIDs.contains(workspace.id))
            XCTAssertNil(secondManager.workspace(withID: workspace.id)?.consolidatedIntoWorkspaceID)
            XCTAssertTrue(secondManager.duplicateWorkspaceGroups().isEmpty)
            let secondSwitch = await secondManager.requestWorkspaceSwitch(to: secondTarget)
            XCTAssertFalse(secondSwitch.didSwitch)
            secondBridge.stop()

            try savedRetiredBytes.write(to: after.document.fileURL, options: .atomic)

            _ = await runtime.shutdown()

            let restartedRuntime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await restartedRuntime.start()
            defer { Task { _ = await restartedRuntime.shutdown() } }

            let restartedSnapshot = await restartedRuntime.workspaceStore.snapshot()
            let restartedRow = try XCTUnwrap(restartedSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            XCTAssertNotNil(restartedRow.revisions.dirtyRevision)
            let restartedWorking = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: restartedRow.document.documentBytes
            )
            XCTAssertNil(restartedWorking.consolidatedIntoWorkspaceID)

            let restartedClient = DomainWorkspaceAuthorityClient(
                store: restartedRuntime.workspaceStore,
                windowID: -788
            )
            let restartedManager = makeManager(
                windowID: -788,
                domainWorkspaceAuthorityClient: restartedClient
            )
            await restartedManager.awaitInitialized()
            let restartedBridge = DomainWorkspacePresentationBridge(
                workspaceManager: restartedManager,
                client: restartedClient
            )
            restartedBridge.start()
            defer { restartedBridge.stop() }
            let restartedSequence = await (restartedRuntime.workspaceStore.snapshot()).publicationSequence
            let restartedProjected = await restartedBridge.waitUntilProjected(through: restartedSequence)
            XCTAssertTrue(restartedProjected)

            let restartedInventory = await restartedManager.loadWorkspaceSnapshotFromDisk()
            let restartedTarget = try XCTUnwrap(restartedInventory.first { $0.id == workspace.id })
            XCTAssertNil(restartedTarget.consolidatedIntoWorkspaceID)
            XCTAssertTrue(restartedManager.pendingConsolidatedRestoreIDs.contains(workspace.id))
            XCTAssertNil(restartedManager.workspace(withID: workspace.id)?.consolidatedIntoWorkspaceID)
            XCTAssertTrue(restartedManager.duplicateWorkspaceGroups().isEmpty)
            let restartedSwitch = await restartedManager.requestWorkspaceSwitch(to: restartedTarget)
            XCTAssertFalse(restartedSwitch.didSwitch)

            let restoreCompletionSnapshot = await restartedClient.snapshot()
            let restoreCompletionBaseline = try XCTUnwrap(restoreCompletionSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            let restoreCompletion = try await restartedClient.saveFailClosed(
                restartedWorking,
                fileURL: restoreCompletionBaseline.document.fileURL,
                expectedWorkspaceRevision: restoreCompletionBaseline.revisions.workingRevision,
                expectedContentDigest: restoreCompletionBaseline.document.contentDigest
            )
            XCTAssertTrue(
                restoreCompletion.finalOutcome?.disposition == .applied
                    || restoreCompletion.finalOutcome?.disposition == .unchanged
                    || restoreCompletion.finalOutcome?.disposition == .deduplicated
            )

            let staleActivationClient = DomainWorkspaceAuthorityClient(
                store: restartedRuntime.workspaceStore,
                windowID: -791
            )
            let staleActivationManager = makeManager(
                windowID: -791,
                domainWorkspaceAuthorityClient: staleActivationClient
            )
            await staleActivationManager.awaitInitialized()
            let staleActivationTarget = try XCTUnwrap(
                staleActivationManager.workspace(withID: workspace.id)
            )
            XCTAssertNil(staleActivationTarget.consolidatedIntoWorkspaceID)

            let reservedRetirementSaveID = UUID()
            let retirementReservation = try await restartedClient.replaceWorking(
                restartedWorking,
                fileURL: restoreCompletionBaseline.document.fileURL,
                expectedWorkspaceRevision: restoreCompletion.finalOutcome?.after?.workingRevision
                    ?? restoreCompletionBaseline.revisions.workingRevision,
                operationID: reservedRetirementSaveID
            )
            let retirementBaselineSnapshot = await restartedClient.snapshot()
            let retirementBaseline = try XCTUnwrap(retirementBaselineSnapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            })
            var incompleteRetirement = restartedWorking
            incompleteRetirement.isHiddenInMenus = true
            incompleteRetirement.consolidatedIntoWorkspaceID = canonicalID
            let retirement = try await restartedClient.saveFailClosed(
                incompleteRetirement,
                fileURL: retirementBaseline.document.fileURL,
                expectedWorkspaceRevision: retirementReservation.after?.workingRevision
                    ?? retirementBaseline.revisions.workingRevision,
                expectedContentDigest: retirementReservation.resultingDigest
                    ?? retirementBaseline.document.contentDigest,
                operationIDs: DomainWorkspaceSaveOperationIDs(
                    working: UUID(),
                    saved: reservedRetirementSaveID
                )
            )
            XCTAssertTrue(retirement.workingCommitted)
            XCTAssertEqual(retirement.saved?.errorCode, .operationIDCollision)

            let staleActivation = await staleActivationManager.switchWorkspace(
                to: staleActivationTarget,
                saveState: false,
                reason: "workingOnlyRetirementActivationTest"
            )
            XCTAssertFalse(staleActivation.didSwitch)
            XCTAssertNotEqual(staleActivationManager.activeWorkspaceID, workspace.id)
        }

        func testSidecarMigrationRejectsAliasingAndStaleDestinations() throws {
            let fileManager = FileManager.default
            let aliasRoot = storageRoot.appendingPathComponent("sidecar-alias", isDirectory: true)
            let physicalRoot = storageRoot.appendingPathComponent("sidecar-physical", isDirectory: true)
            let physicalFolder = physicalRoot.appendingPathComponent("AgentSessions", isDirectory: true)
            try fileManager.createDirectory(at: physicalFolder, withIntermediateDirectories: true)
            try fileManager.createSymbolicLink(at: aliasRoot, withDestinationURL: physicalRoot)

            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
                source: physicalFolder,
                destination: aliasRoot.appendingPathComponent("AgentSessions", isDirectory: true)
            )) { error in
                guard case WorkspaceSessionSidecarMigrationError.aliasedSessionFolders = error else {
                    return XCTFail("Expected aliased session folders, got \(error)")
                }
            }

            let absentSessionID = UUID()
            let absentCanonicalID = UUID()
            let absentSource = storageRoot.appendingPathComponent("absent-source", isDirectory: true)
            let absentDestination = storageRoot.appendingPathComponent("absent-destination", isDirectory: true)
            try fileManager.createDirectory(at: absentSource, withIntermediateDirectories: true)
            let absentFilename = "AgentSession-\(absentSessionID.uuidString).json"
            let absentSourceURL = absentSource.appendingPathComponent(absentFilename)
            let absentSourceData = try sidecarData(
                sessionID: absentSessionID,
                workspaceID: UUID(),
                name: "Prepared absent"
            )
            try absentSourceData.write(to: absentSourceURL, options: .atomic)
            let absentCopies = try WorkspaceSessionSidecarMigration.prepareCopies(
                from: absentSource,
                to: absentDestination,
                filenamePrefix: "AgentSession-",
                canonicalWorkspaceID: absentCanonicalID
            )
            let absentBatch = WorkspaceSessionSidecarPreparedBatch(
                sourceFolder: absentSource,
                destinationFolder: absentDestination,
                filenamePrefix: "AgentSession-",
                copies: absentCopies
            )
            try Data("source changed after prepare".utf8).write(to: absentSourceURL, options: .atomic)
            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(absentBatch)) { error in
                guard case WorkspaceSessionSidecarMigrationError.sourceChanged = error else {
                    return XCTFail("Expected changed source, got \(error)")
                }
            }
            try absentSourceData.write(to: absentSourceURL, options: .atomic)
            try fileManager.createDirectory(at: absentDestination, withIntermediateDirectories: true)
            let appearedURL = absentDestination.appendingPathComponent(absentFilename)
            let appearedData = Data("appeared after prepare".utf8)
            try appearedData.write(to: appearedURL, options: .atomic)
            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(absentBatch)) { error in
                guard case WorkspaceSessionSidecarMigrationError.destinationChanged = error else {
                    return XCTFail("Expected changed absent destination, got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: appearedURL), appearedData)

            let changedSessionID = UUID()
            let changedSource = storageRoot.appendingPathComponent("changed-source", isDirectory: true)
            let changedDestination = storageRoot.appendingPathComponent("changed-destination", isDirectory: true)
            try fileManager.createDirectory(at: changedSource, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: changedDestination, withIntermediateDirectories: true)
            let changedFilename = "AgentSession-\(changedSessionID.uuidString).json"
            let preparedExistingData = try sidecarData(
                sessionID: changedSessionID,
                workspaceID: UUID(),
                name: "Prepared existing"
            )
            try preparedExistingData.write(
                to: changedSource.appendingPathComponent(changedFilename),
                options: .atomic
            )
            let changedURL = changedDestination.appendingPathComponent(changedFilename)
            try preparedExistingData.write(to: changedURL, options: .atomic)
            let changedCopies = try WorkspaceSessionSidecarMigration.prepareCopies(
                from: changedSource,
                to: changedDestination,
                filenamePrefix: "AgentSession-",
                canonicalWorkspaceID: UUID()
            )
            let changedBatch = WorkspaceSessionSidecarPreparedBatch(
                sourceFolder: changedSource,
                destinationFolder: changedDestination,
                filenamePrefix: "AgentSession-",
                copies: changedCopies
            )
            let interveningData = try sidecarData(
                sessionID: changedSessionID,
                workspaceID: UUID(),
                name: "Changed after prepare"
            )
            try interveningData.write(to: changedURL, options: .atomic)
            XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(changedBatch)) { error in
                guard case WorkspaceSessionSidecarMigrationError.destinationChanged = error else {
                    return XCTFail("Expected changed existing destination, got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: changedURL), interveningData)
        }

        private func authoritativeWorkspace(
            _ workspaceID: UUID,
            in runtime: MCPDomainRuntime
        ) async throws -> WorkspaceModel {
            let snapshot = await runtime.workspaceStore.snapshot()
            let authoritative = try XCTUnwrap(snapshot.workspaces.first {
                $0.document.workspaceID == workspaceID
            })
            return try JSONDecoder().decode(
                WorkspaceModel.self,
                from: authoritative.document.documentBytes
            )
        }

        private func writeWorkspace(_ workspace: WorkspaceModel) throws {
            let fileURL = workspaceFileURL(for: workspace)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(workspace).write(to: fileURL, options: .atomic)
        }

        private func workspaceFileURL(for workspace: WorkspaceModel) -> URL {
            storageRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
        }

        private func writeLegacyIndex(_ workspaces: [WorkspaceModel]) throws {
            let entries = workspaces.map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
            try JSONEncoder().encode(entries).write(
                to: storageRoot.appendingPathComponent("workspacesIndex.json"),
                options: .atomic
            )
        }

        private func legacyIndexEntries() throws -> [WorkspaceIndexEntry] {
            try JSONDecoder().decode(
                [WorkspaceIndexEntry].self,
                from: Data(contentsOf: storageRoot.appendingPathComponent("workspacesIndex.json"))
            )
        }

        private func sidecarWorkspaceDirectory(
            for workspace: WorkspaceModel,
            root: URL
        ) -> URL {
            root.appendingPathComponent(
                WorkspaceDirectoryName.directoryName(name: workspace.name, id: workspace.id),
                isDirectory: true
            )
        }

        private func sidecarData(
            sessionID: UUID,
            workspaceID: UUID,
            name: String
        ) throws -> Data {
            try JSONSerialization.data(
                withJSONObject: [
                    "id": sessionID.uuidString,
                    "workspaceID": workspaceID.uuidString,
                    "name": name
                ],
                options: [.sortedKeys]
            )
        }

        private func makeManager(
            windowID: Int,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil
        ) -> WorkspaceManagerViewModel {
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let aiQueriesService = AIQueriesService(keyManager: keyManager)
            let fileManager = WorkspaceFilesViewModel()
            let apiSettings = APISettingsViewModel(
                aiQueriesService: aiQueriesService,
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: windowID,
                settingsManager: WindowSettingsManager(windowID: windowID)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: domainWorkspaceAuthorityClient,
                workspaceActivityCoordinator: WorkspaceActivityCoordinator(),
                performInitialWorkspaceActivation: false
            )
            managers.append(manager)
            return manager
        }
    }

    private actor WorkspaceDuplicateCleanupSuspensionGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }
#endif

#if DEBUG
    final class WorkspaceRegisteredSidecarTests: XCTestCase {
        func testUnavailableRegistrationDoesNotFallBackToNameBasedPath() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let workspace = WorkspaceModel(name: "Unavailable", repoPaths: []).withRegisteredDocumentURL(nil)
            let agent = AgentSessionDataService()
            await agent.test_setWorkspaceRootOverride(root)
            do {
                _ = try await agent.saveAgentSession(AgentSession(workspaceID: workspace.id), for: workspace)
                XCTFail("An unavailable registration cannot qualify a save")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoSuchFile)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        }

        func testMismatchedCustomStorageDoesNotWriteToEitherDirectory() async throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let registered = root.appendingPathComponent("Registered", isDirectory: true)
            var workspace = WorkspaceModel(name: "Conflicting custom path", repoPaths: [])
            workspace.customStoragePath = root.appendingPathComponent("Custom", isDirectory: true)
            workspace = workspace.withRegisteredDocumentURL(registered.appendingPathComponent("workspace.json"))
            let agent = AgentSessionDataService()
            await agent.test_setWorkspaceRootOverride(root)
            do {
                _ = try await agent.saveAgentSession(AgentSession(workspaceID: workspace.id), for: workspace)
                XCTFail("Mismatched registration cannot qualify an Agent save")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoSuchFile)
            }
            do {
                _ = try await ChatDataService().saveChatSession(ChatSession(name: "Must not be saved"), for: workspace)
                XCTFail("Mismatched registration cannot qualify a Chat save")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoSuchFile)
            }
            XCTAssertFalse(fm.fileExists(atPath: root.path))
        }

        func testDecodedWorkspaceWithoutDocumentLocationCannotWriteSidecars() async throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let document = root.appendingPathComponent("Before/workspace.json")
            let workspace = WorkspaceModel(name: "After", repoPaths: []).withRegisteredDocumentURL(document)
            let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: JSONEncoder().encode(workspace))
            let agent = AgentSessionDataService()
            await agent.test_setWorkspaceRootOverride(root)
            do {
                _ = try await agent.saveAgentSession(AgentSession(workspaceID: decoded.id), for: decoded)
                XCTFail("Decoding without a location must not authorize Agent placement")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoSuchFile)
            }
            do {
                _ = try await ChatDataService().saveChatSession(ChatSession(name: "Unqualified"), for: decoded)
                XCTFail("Decoding without a location must not authorize Chat placement")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoSuchFile)
            }
            XCTAssertFalse(fm.fileExists(atPath: root.path))
        }

        func testRenamedWorkspaceReadsAndWritesSidecarsAtRegisteredDocument() async throws {
            let fm = FileManager.default
            let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let root = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: scratch)
            defer { try? fm.removeItem(at: scratch) }

            var workspace = WorkspaceModel(name: "Before", repoPaths: [])
            let original = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: root)
            let document = original.appendingPathComponent("workspace.json")
            let first = AgentSessionDataService()
            await first.test_setWorkspaceRootOverride(root)
            let oldOnly = AgentSession(workspaceID: workspace.id, name: "Registered copy")
            let payloadURL = try await first.saveAgentSession(oldOnly, for: workspace)

            workspace.name = "After"
            let peer = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: root)
            let trapFolder = peer.appendingPathComponent("AgentSessions", isDirectory: true)
            try fm.createDirectory(at: trapFolder, withIntermediateDirectories: true)
            let trap = trapFolder.appendingPathComponent(payloadURL.lastPathComponent)
            var divergent = oldOnly
            divergent.name = "Wrong copy in renamed peer"
            let trapBytes = try JSONEncoder().encode(divergent)
            try trapBytes.write(to: trap)
            let bytes = try JSONEncoder().encode(workspace)
            try bytes.write(to: document)
            let reopened = try WorkspaceManagerViewModel.loadWorkspaceFromFile(at: document, scheduleNormalizationWriteback: false)
            XCTAssertEqual(reopened.registeredDocumentURL, document.standardizedFileURL)
            let encoded = try JSONEncoder().encode(reopened)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertNil(json["registeredDocumentURL"])
            XCTAssertNil(json["requiresRegisteredDocument"])

            let fresh = AgentSessionDataService()
            let unrelatedBase = scratch.appendingPathComponent("LegacyDefaultRoot", isDirectory: true)
            await fresh.test_setWorkspaceRootOverride(unrelatedBase)
            let loaded = try await fresh.loadAgentSession(id: oldOnly.id, for: reopened)
            XCTAssertEqual(loaded?.name, "Registered copy")
            let index = try await fresh.indexedAgentSessionMetadataRecords(for: reopened)
            XCTAssertEqual(index.map(\.id), [oldOnly.id])
            var updated = oldOnly
            updated.name = "Saved after rename"
            let savedURL = try await fresh.saveAgentSession(updated, for: reopened)
            XCTAssertEqual(savedURL, payloadURL)

            let chats = ChatDataService()
            let chatURL = try await chats.saveChatSession(ChatSession(name: "Registered chat"), for: reopened)
            XCTAssertEqual(chatURL.deletingLastPathComponent().deletingLastPathComponent(), original)
            let chatURLs = try await ChatDataService().listChatSessions(for: reopened)
            XCTAssertEqual(chatURLs.map { $0.resolvingSymlinksInPath() }, [chatURL.resolvingSymlinksInPath()])
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: trapFolder.path), [trap.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: trap), trapBytes)
            XCTAssertFalse(fm.fileExists(atPath: unrelatedBase.path))
        }
    }
#endif
