import AppKit
import CmuxTerminalCore
import CmuxTestSupport
import CmuxWorkspaces
import Foundation

/// Owns terminal-link policy and routes the resulting action through whichever
/// panel container currently owns the source terminal.
///
/// Local files that leave cmux go through the shared ``FileOpening`` seam
/// (`PreferredEditorService`), the single decision point for "open this file
/// for the user": the preferred editor when configured, otherwise the system
/// default for plain documents only (anything that could execute is shown in
/// Finder). Web and mail URLs go through `externalOpen`; any other scheme is
/// confirmed first.
@MainActor
struct TerminalLinkOpenCoordinator {
    private let defaults: UserDefaults
    private let containerResolver: @MainActor (UUID?, UUID?) -> (any TerminalLinkOpenContainer)?
    private let externalOpen: @MainActor @Sendable (URL) -> Bool
    private let fileOpen: any FileOpening
    private let confirmExternalOpen: @MainActor (URL) -> Bool
    private let deferOperation: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void

    /// Creates a coordinator using the supplied routing collaborators.
    ///
    /// The production preferred-editor service is created at the point of
    /// opening so it always reads the current editor setting.
    ///
    /// - Parameters:
    ///   - confirmExternalOpen: Asks the user before a non-web link is handed
    ///     to another app. Defaults to a warning alert; tests pass a fake.
    ///   - deferOperation: Runs work after Ghostty's `open_url` callback has
    ///     returned. Defaults to the next main-queue turn; tests capture it.
    init(
        defaults: UserDefaults = .standard,
        containerResolver: (@MainActor (UUID?, UUID?) -> (any TerminalLinkOpenContainer)?)? = nil,
        externalOpen: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) },
        fileOpen: (any FileOpening)? = nil,
        confirmExternalOpen: (@MainActor (URL) -> Bool)? = nil,
        deferOperation: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void = { operation in
            DispatchQueue.main.async { operation() }
        }
    ) {
        self.defaults = defaults
        self.containerResolver = containerResolver ?? Self.resolveContainer
        self.externalOpen = externalOpen
        self.fileOpen = fileOpen ?? PreferredEditorService(defaults: defaults)
        self.confirmExternalOpen = confirmExternalOpen ?? Self.confirmOpening
        self.deferOperation = deferOperation
    }

    /// Opens a terminal link according to the source terminal and URL policy.
    ///
    /// Ghostty calls this from its `open_url` action while it still holds the
    /// surface's renderer mutex, so nothing here may block or run a nested
    /// event loop: prompts and new panels are deferred until the callback has
    /// returned. When the action reports `false`, Ghostty falls back to
    /// running `/usr/bin/open` on the raw link itself, which would bypass
    /// ``SystemOpenSafetyPolicy`` and any declined prompt, so every terminal
    /// link is reported as handled, including ones deliberately not opened.
    @discardableResult
    func open(_ request: TerminalLinkOpenRequest) -> Bool {
        log("link.openURL raw=\(request.rawValue)")

        let trimmed = request.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let container = containerResolver(request.sourceWorkspaceId, request.sourcePanelId)
        var normalizedOpenURLString = request.rawValue
        let isExplicitLocalFileURL = isExplicitFileURL(trimmed)

        let canResolveLocalFilePath: Bool
        if let sourcePanelId = request.sourcePanelId, let container {
            canResolveLocalFilePath = !container.terminalLinkIsRemoteTerminal(sourcePanelId)
        } else {
            canResolveLocalFilePath = false
        }
        if !trimmed.isEmpty,
           canResolveLocalFilePath,
           let reference = TerminalPathResolver().resolveOpenURLFileReference(
               trimmed,
               cwd: resolvedWorkingDirectory(request: request, container: container)
           ) {
            if let line = reference.line, !isExplicitLocalFileURL {
                log(
                    "link.openURL resolvedAsFileLocation=\(reference.path):\(line)" +
                    (reference.column.map { ":\($0)" } ?? "")
                )
                PreferredEditorService(defaults: defaults).open(
                    URL(fileURLWithPath: reference.path),
                    line: reference.line,
                    column: reference.column
                )
                return true
            }

            if !isExplicitLocalFileURL,
               CommandClickFileOpenRouter.shouldRouteInCmux(
                   path: reference.path,
                   defaults: defaults
               ) {
                let fileURL = URL(fileURLWithPath: reference.path)
                log("link.openURL resolvedAsFilePath=\(reference.path)")
                return routeLocalFile(
                    fileURL,
                    request: request,
                    container: container,
                    unavailableReason: "file route unavailable"
                )
            }
            if !isExplicitLocalFileURL {
                normalizedOpenURLString = reference.path
            }
        }

        guard let target = resolveTerminalOpenURLTarget(normalizedOpenURLString) else {
            log("link.openURL resolve failed")
            return true
        }

        #if DEBUG
        if UITestCaptureSink().appendLineIfConfigured(
            envKey: "CMUX_UI_TEST_CAPTURE_OPEN_URL_PATH",
            line: target.url.absoluteString
        ) {
            return true
        }
        #endif

        if TerminalOpenURLFileRoutingPolicy().shouldAttemptCmuxFileRouting(
            rawOpenURLValue: trimmed,
            target: target
        ), CommandClickFileOpenRouter.shouldRouteInCmux(
            path: target.url.path,
            defaults: defaults
        ) {
            return routeLocalFile(
                target.url,
                request: request,
                container: container,
                unavailableReason: "file container unavailable"
            )
        }

        let destinationURL = target.url
        return openExternally(destinationURL, reason: "external target")
    }

    private func routeLocalFile(
        _ fileURL: URL,
        request: TerminalLinkOpenRequest,
        container: (any TerminalLinkOpenContainer)?,
        unavailableReason: String
    ) -> Bool {
        guard let sourcePanelId = request.sourcePanelId,
              let container,
              !container.terminalLinkIsRemoteTerminal(sourcePanelId) else {
            return openExternally(fileURL, reason: unavailableReason)
        }

        guard container.deferTerminalFileLinkOpen(
            sourcePanelId: sourcePanelId,
            filePath: fileURL.path,
            fallback: { [self] in _ = openExternally(fileURL, reason: "cmux file route fallback") }
        ) else {
            return openExternally(fileURL, reason: unavailableReason)
        }
        return true
    }

    private func resolvedWorkingDirectory(
        request: TerminalLinkOpenRequest,
        container: (any TerminalLinkOpenContainer)?
    ) -> String? {
        if let reported = request.workingDirectory?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !reported.isEmpty {
            return reported
        }
        guard let sourcePanelId = request.sourcePanelId else { return nil }
        return container?.terminalLinkWorkingDirectory(for: sourcePanelId)
    }

    /// Opens a URL outside cmux. Always returns `true`; see ``open(_:)``.
    private func openExternally(_ url: URL, reason: String) -> Bool {
        if url.isFileURL {
            log("link.openURL opening file via preferred-editor seam reason=\(reason) url=\(url)")
            fileOpen.open(url)
            return true
        }
        if SystemOpenSafetyPolicy.isDirectlyOpenable(url) {
            log("link.openURL opening externally reason=\(reason) url=\(url)")
            if !externalOpen(url) {
                log("link.openURL external open failed url=\(url)")
            }
            return true
        }
        // A path that did not resolve to a local file (missing, an ssh
        // session, `name.swift:12`) parses as a URL with no scheme or with
        // the file name as its scheme. It is not a link to another app.
        guard url.scheme != nil, !looksLikeUnresolvedFileLocation(url) else {
            log("link.openURL ignored unresolved path url=\(url)")
            return true
        }
        log("link.openURL confirming scheme=\(url.scheme ?? "") reason=\(reason) url=\(url)")
        deferOperation { [self] in
            guard confirmExternalOpen(url) else {
                log("link.openURL declined scheme=\(url.scheme ?? "") url=\(url)")
                return
            }
            log("link.openURL opening externally after confirmation url=\(url)")
            if !externalOpen(url) {
                log("link.openURL external open failed url=\(url)")
            }
        }
        return true
    }

    /// Whether `url` is really a relative `file:line[:column]` reference that
    /// `URL(string:)` read as a scheme, such as `main.swift:12:5`. Real URL
    /// schemes do not have a file extension followed by only line numbers.
    private func looksLikeUnresolvedFileLocation(_ url: URL) -> Bool {
        guard let scheme = url.scheme, scheme.contains(".") else { return false }
        let specifier = url.absoluteString.dropFirst(scheme.count + 1)
        let parts = specifier.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) }
        }
    }

    /// Asks before handing a non-web URL (custom app schemes, `ssh:`, `smb:`,
    /// `x-apple...`) to Launch Services. Terminal output controls both the
    /// visible link text and its real target, so the real target is shown and
    /// Cancel is the default.
    private static func confirmOpening(_ url: URL) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "terminal.link.confirmExternal.title",
            defaultValue: "Open this link in another app?"
        )
        alert.informativeText = String(
            localized: "terminal.link.confirmExternal.message",
            defaultValue: "The link was printed in the terminal and will be handed to the app registered for it:"
        ) + "\n\n" + String(url.absoluteString.prefix(2000))
        let cancel = alert.addButton(withTitle: String(
            localized: "terminal.link.confirmExternal.cancel",
            defaultValue: "Cancel"
        ))
        cancel.keyEquivalent = "\r"
        let open = alert.addButton(withTitle: String(
            localized: "terminal.link.confirmExternal.open",
            defaultValue: "Open"
        ))
        open.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Returns whether a raw link is an explicit local `file` URL.
    private func isExplicitFileURL(_ rawValue: String) -> Bool {
        URL(string: rawValue)?.scheme?.caseInsensitiveCompare("file") == .orderedSame
    }

    private static func resolveContainer(
        sourceWorkspaceId: UUID?,
        sourcePanelId: UUID?
    ) -> (any TerminalLinkOpenContainer)? {
        guard let sourcePanelId else { return nil }
        if let dock = DockSplitStore.liveStores.first(where: { $0.containsPanel(sourcePanelId) }) {
            return dock
        }
        guard let app = AppDelegate.shared else { return nil }
        return app.workspaceContainingPanel(
            panelId: sourcePanelId,
            preferredWorkspaceId: sourceWorkspaceId
        )?.workspace
    }

    private func log(_ message: @autoclosure () -> String) {
        #if DEBUG
        cmuxDebugLog(message())
        #endif
    }
}
