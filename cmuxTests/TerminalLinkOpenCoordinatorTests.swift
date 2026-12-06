import AppKit
import Foundation
import Testing
import struct CmuxSettings.AppCatalogSection
import protocol CmuxWorkspaces.FileOpening

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@Suite("Terminal link open coordinator", .serialized)
struct TerminalLinkOpenCoordinatorTests {
    private func makeDefaults() -> UserDefaults {
        let suiteName = "terminal-link-open-coordinator-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(
            true,
            forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey
        )
        return defaults
    }

    @Test("Embedded URL without an owning container falls back externally")
    @MainActor
    func unresolvedSourceFallsBackExternally() throws {
        let defaults = makeDefaults()
        let url = try #require(URL(string: "https://example.com/unresolved"))
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: url.absoluteString,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(externallyOpened == [url])
    }

    @Test("Local file external opens honor the preferred editor, not the raw system opener")
    @MainActor
    func localFileExternalOpenHonorsPreferredEditor() throws {
        let defaults = makeDefaults()
        // The reporter's configuration from issue #10222: a preferred editor is
        // set, terminal links in the cmux browser are off, and supported-file
        // routing is off, so the file must go to exactly one external handler —
        // the preferred editor.
        defaults.set(
            "/usr/bin/true",
            forKey: AppCatalogSection().preferredEditor.userDefaultsKey
        )
        defaults.set(
            false,
            forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey
        )

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-preferred-editor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fileURL)

        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: fileURL.path,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(
            externallyOpened.isEmpty,
            "A local file open must be routed through the preferred-editor seam when app.preferredEditor is configured, never handed to the raw system opener (issue #10222)."
        )
    }

    @Test("Local file external opens are handed to the injected file-opening seam")
    @MainActor
    func localFileExternalOpenRoutesThroughFileOpeningSeam() throws {
        let defaults = makeDefaults()
        defaults.set(
            false,
            forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey
        )

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-open-seam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fileURL)

        var externallyOpened: [URL] = []
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: fileURL.path,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(fileOpener.opened == [URL(fileURLWithPath: fileURL.path)])
        #expect(externallyOpened.isEmpty)
    }

    @Test("Explicit file URLs with locations keep the URL handler route")
    @MainActor
    func explicitFileURLWithLocationDoesNotUsePreferredEditor() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-url-location-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("main.swift")
        try "print(\"hello\")\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let marker = directory.appendingPathComponent("preferred-editor-used")
        let editorScript = directory.appendingPathComponent("editor.sh")
        try #"""
        #!/bin/sh
        touch '#(marker.path)'
        """#.write(to: editorScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editorScript.path)
        defaults.set(editorScript.path, forKey: AppCatalogSection().preferredEditor.userDefaultsKey)

        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )
        let rawValue = URL(fileURLWithPath: fileURL.path).absoluteString + ":42"
        let expectedURL = try #require(URL(string: rawValue))

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: rawValue,
            sourceWorkspaceId: nil,
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(fileOpener.opened == [expectedURL])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("Web URLs still open through the raw system opener with a preferred editor configured")
    @MainActor
    func webURLExternalOpenIgnoresPreferredEditor() throws {
        let defaults = makeDefaults()
        defaults.set(
            "/usr/bin/true",
            forKey: AppCatalogSection().preferredEditor.userDefaultsKey
        )

        let url = try #require(URL(string: "https://example.com/reference"))
        var externallyOpened: [URL] = []
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: url.absoluteString,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(externallyOpened == [url])
        #expect(fileOpener.opened.isEmpty)
    }

    // MARK: - Ghostty open_url callback contract
    //
    // Ghostty calls `open()` from `Surface.processLinks` while it still holds
    // the surface's renderer mutex, and when the callback returns false it
    // falls back to running `/usr/bin/open <url>` itself. So the coordinator
    // must (1) never block in a modal prompt inside the callback, or the app
    // deadlocks, and (2) report every terminal link as handled, or Ghostty
    // opens what the user declined and bypasses `SystemOpenSafetyPolicy`.

    @Test("Custom-scheme links ask only after the Ghostty callback returns")
    @MainActor
    func customSchemeConfirmationIsDeferred() throws {
        let url = try #require(URL(string: "vscode://file/tmp/project/main.swift"))
        let harness = LinkOpenHarness(approve: true)
        let coordinator = harness.makeCoordinator(defaults: makeDefaults())

        let handled = coordinator.open(harness.request(url.absoluteString))

        #expect(handled)
        #expect(
            harness.confirmations.isEmpty,
            "A modal prompt inside Ghostty's open_url callback deadlocks on the renderer mutex."
        )
        #expect(harness.externallyOpened.isEmpty)

        harness.runDeferred()

        #expect(harness.confirmations == [url])
        #expect(harness.externallyOpened == [url])
    }

    @Test("A declined custom-scheme link is still reported as handled")
    @MainActor
    func declinedCustomSchemeIsReportedHandled() throws {
        let url = try #require(URL(string: "x-unknown-app://run?cmd=whoami"))
        let harness = LinkOpenHarness(approve: false)
        let coordinator = harness.makeCoordinator(defaults: makeDefaults())

        let handled = coordinator.open(harness.request(url.absoluteString))
        harness.runDeferred()

        #expect(
            handled,
            "Returning false makes Ghostty run /usr/bin/open on the link the user declined."
        )
        #expect(harness.confirmations == [url])
        #expect(harness.externallyOpened.isEmpty)
    }

    @Test(
        "Unresolved file paths are ignored without a prompt",
        arguments: [
            "src/comux-missing-file.swift",
            "comux-missing-file.swift:12",
            "comux-missing-file.swift:12:5",
        ]
    )
    @MainActor
    func unresolvedPathIsIgnoredWithoutPrompt(rawValue: String) {
        let harness = LinkOpenHarness(approve: true)
        let coordinator = harness.makeCoordinator(defaults: makeDefaults())

        let handled = coordinator.open(harness.request(rawValue))
        harness.runDeferred()

        #expect(handled)
        #expect(harness.confirmations.isEmpty, "A path is not an app link; it must not prompt.")
        #expect(harness.externallyOpened.isEmpty)
        #expect(harness.fileOpener.opened.isEmpty)
    }

    @Test("An empty link is reported as handled")
    @MainActor
    func emptyLinkIsReportedHandled() {
        let harness = LinkOpenHarness(approve: true)
        let coordinator = harness.makeCoordinator(defaults: makeDefaults())

        #expect(coordinator.open(harness.request("   ")))
        harness.runDeferred()
        #expect(harness.confirmations.isEmpty)
        #expect(harness.externallyOpened.isEmpty)
    }

    @Test("A web link the system fails to open is still reported as handled")
    @MainActor
    func failedWebOpenIsReportedHandled() throws {
        let url = try #require(URL(string: "https://example.com/unreachable"))
        let harness = LinkOpenHarness(approve: true, externalOpenSucceeds: false)
        let coordinator = harness.makeCoordinator(defaults: makeDefaults())

        #expect(coordinator.open(harness.request(url.absoluteString)))
        #expect(harness.externallyOpened == [url])
        #expect(harness.confirmations.isEmpty)
    }

    private func makeHTMLFixture(pathExtension: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-html-click-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("index.\(pathExtension)")
        try "<h1>hello</h1><p style=\"color:green\">rendered</p>".write(
            to: fileURL,
            atomically: true,
            encoding: .utf8
        )
        return fileURL
    }
}

/// Records URLs handed to the coordinator's file-opening seam.
@MainActor
private final class RecordingFileOpener: FileOpening {
    private(set) var opened: [URL] = []

    func open(_ url: URL) {
        opened.append(url)
    }
}

/// Drives the coordinator the way Ghostty's open_url callback does: deferred
/// work is queued instead of run, so a test can tell what happened inside the
/// callback from what happened after it returned.
@MainActor
private final class LinkOpenHarness {
    let approve: Bool
    let externalOpenSucceeds: Bool
    let fileOpener = RecordingFileOpener()
    private(set) var confirmations: [URL] = []
    private(set) var externallyOpened: [URL] = []
    private var deferred: [@MainActor @Sendable () -> Void] = []

    init(approve: Bool, externalOpenSucceeds: Bool = true) {
        self.approve = approve
        self.externalOpenSucceeds = externalOpenSucceeds
    }

    func makeCoordinator(defaults: UserDefaults) -> TerminalLinkOpenCoordinator {
        TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { [self] url in
                externallyOpened.append(url)
                return externalOpenSucceeds
            },
            fileOpen: fileOpener,
            confirmExternalOpen: { [self] url in
                confirmations.append(url)
                return approve
            },
            deferOperation: { [self] operation in
                deferred.append(operation)
            }
        )
    }

    func request(_ rawValue: String) -> TerminalLinkOpenRequest {
        TerminalLinkOpenRequest(
            rawValue: rawValue,
            sourceWorkspaceId: nil,
            sourcePanelId: UUID(),
            workingDirectory: nil
        )
    }

    /// Runs the work queued during the callback, as the next main-queue turn would.
    func runDeferred() {
        while !deferred.isEmpty {
            deferred.removeFirst()()
        }
    }
}
