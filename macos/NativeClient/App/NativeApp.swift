import AppKit
import Combine
import Foundation
import NativeCore
import SwiftUI

@main
struct NativeApp {
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.count == 3 && arguments.first == "--profile-script-worker" {
            do { try await ProfileScriptWorker.run(script: arguments[1], configuration: arguments[2]) }
            catch { exit(EXIT_FAILURE) }
            return
        }
        if arguments.count == 4 && arguments.first == "--check-migration" {
            do { try await checkMigration(paths: Array(arguments.dropFirst()), outboundInterface: nil) }
            catch { fputs("Native migration check failed: \(error.localizedDescription)\n", stderr); exit(EXIT_FAILURE) }
            return
        }
        if arguments.count == 5 && arguments.first == "--check-traffic" {
            do { try await checkMigration(paths: Array(arguments[1...3]), outboundInterface: arguments[4]) }
            catch { fputs("Native traffic check failed before the expected responses were confirmed\n", stderr); exit(EXIT_FAILURE) }
            return
        }
        if arguments.count == 2 && arguments.first == "--render-native-preview" {
            do { try renderPreview(to: URL(fileURLWithPath: arguments[1])) }
            catch { fputs("Native preview failed: \(error.localizedDescription)\n", stderr); exit(EXIT_FAILURE) }
            return
        }
        if Array(CommandLine.arguments.dropFirst()) == ["--check-core"] {
            do {
                try await checkCore()
                try await checkProfileWorker()
                let fixture = try previewProjection(page: "routes-active")
                let menu = try NativeMenuState.decode(fixture.snapshot())
                guard menu.routes.first?.paths.first(where: { $0.id == "vpn" })?.activeSlot == "RESERV" else {
                    throw AppError.unexpectedSelection
                }
                guard menu.currentProfile?.usage != nil, menu.currentProfile?.updated != nil,
                      menu.accent == 0xfff2b078, menu.connectionStartedAt != nil else { throw AppError.unexpectedAppearance }
                guard let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                      NSImage(contentsOf: icon)?.isValid == true,
                      MenuController.statusImage(connected: false)?.isTemplate == true,
                      MenuController.statusImage(connected: true)?.isTemplate == true else { throw AppError.missingIcon }
                print("Native Swift ↔ Mihomo: init, configuration, groups and selector passed")
                print("Native SwiftUI: menu state and isolated profile worker passed")
            } catch {
                fputs("Native core check failed: \(error.localizedDescription)\n", stderr)
                exit(EXIT_FAILURE)
            }
            return
        }
        showMenuBar()
    }

    fileprivate static func checkCore() async throws {
        let check = try await LocalCoreCheck.connect(executable: coreExecutable())
        do {
            let before = try await check.engine.proxies()[LocalCoreCheck.group]?.now
            guard before == "DIRECT" else { throw AppError.unexpectedSelection }
            try await check.engine.select(proxy: "REJECT", in: LocalCoreCheck.group)
            let after = try await check.engine.proxies()[LocalCoreCheck.group]?.now
            guard after == "REJECT" else { throw AppError.unexpectedSelection }
        } catch {
            await check.close()
            throw error
        }
        await check.close()
    }

    private static func checkProfileWorker() async throws {
        guard let executable = Bundle.main.executableURL else { throw AppError.missingCore }
        let configuration = Data(#"{"rule":["MATCH,DIRECT"]}"#.utf8)
        let result = try await ProfileScriptWorker.evaluate([configuration], source: "function main(config) { config.rules = ['MATCH,REJECT']; return config; }", executable: executable)
        guard let data = result.first,
              let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              config["rules"] as? [String] == ["MATCH,REJECT"] else { throw AppError.unexpectedSelection }
    }

    private static func checkMigration(paths: [String], outboundInterface: String?) async throws {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        let store = NativeProfileStore(directory: stage.appendingPathComponent("store"))
        try store.migrate(preferencesCopy: URL(fileURLWithPath: paths[0]), profileDirectory: URL(fileURLWithPath: paths[1]), rulesDirectory: URL(fileURLWithPath: paths[2]))
        let state = try store.load()
        guard let mainID = state.currentProfileId, let main = state.profileYAMLURLs[mainID] else { throw AppError.unexpectedSelection }
        let reserve = state.reserveSlot.enabled ? state.reserveSlot.profileId.flatMap { state.profileYAMLURLs[$0] } : nil
        let runtime = NativeLocalRuntime(executable: try coreExecutable(), directory: stage.appendingPathComponent("parser"))
        var data = try await runtime.readProfiles(at: [main] + (reserve.map { [$0] } ?? []))
        let script = try NativeProfilePlanner.script(in: state)
        if let script {
            guard let executable = Bundle.main.executableURL else { throw AppError.missingCore }
            data = try await ProfileScriptWorker.evaluate(data, source: script, executable: executable)
        }
        guard let first = data.first else { throw AppError.unexpectedSelection }
        let draft = try NativeProfilePlanner.prepare(main: first, reserve: data.dropFirst().first, state: state, home: stage,
                                                    zapretAvailable: true, manualRoutes: ["YouTube": "vpn", "Discord": "vpn"], scriptsEvaluated: script != nil)
        let raw = try JSONSerialization.jsonObject(with: draft.configuration) as? [String: Any] ?? [:]
        let ruleCount = (raw["rule"] as? [String] ?? []).count
        let groups = (raw["proxy-groups"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        print("Copied profiles: \(state.profileYAMLURLs.count); RESERV enabled: \(state.reserveSlot.enabled); compiled rules: \(ruleCount); YouTube BEST group: \(groups.contains("BEST VPN / YouTube"))")
        if let configData = state.legacyConfigJSON,
           let config = try JSONSerialization.jsonObject(with: configData) as? [String: Any] {
            let profiles = config["profiles"] as? [[String: Any]] ?? []
            let cards = profiles.map { NativeMenuProjection.profileCard(id: "profile", label: nil, source: $0) }
            let decorated = cards.filter { $0["usage"] != nil && $0["updated"] != nil }.count
            let theme = config["themeProps"] as? [String: Any]
            print("Profile cards with usage and update date: \(decorated); legacy accent available: \(theme?["primaryColor"] is UInt32)")
        }
        if let outboundInterface {
            do {
                let port = try await runtime.replace(configuration: draft.configuration, selected: draft.selections,
                                                     importedProviderCache: state.providerCacheDirectory, outboundInterface: outboundInterface)
                var accepted = true
                for service in NativeRouting.zapretServices {
                    let group = "BEST VPN / \(service.name)"
                    let proxies = try await runtime.proxies()
                    let selected = proxies[group]?.now.flatMap { ["VPN (MAIN)": "MAIN", "VPN (RESERV)": "RESERV"][$0] } ?? "unavailable"
                    let delay = try await runtime.delay(proxy: group, url: service.testUrl)
                    let status = try await trafficStatus(service.testUrl, proxyPort: port)
                    for slot in ["MAIN", "RESERV"] where proxies["VPN (\(slot))"] != nil {
                        let health = try await runtime.delay(proxy: "VPN (\(slot))", url: service.testUrl)
                        print("\(service.name) \(slot): \(health.map { "\($0) ms" } ?? "timeout")")
                    }
                    print("\(service.name) BEST: \(selected), \(delay.map { "\($0) ms" } ?? "timeout"), HTTP \(status)")
                    accepted = accepted && delay != nil && (service.name == "YouTube" ? status == "204" : status == "200")
                }
                guard accepted else { throw AppError.unexpectedSelection }
            } catch {
                await runtime.shutdown()
                throw error
            }
            await runtime.shutdown()
        }
    }

    private static func trafficStatus(_ url: String, proxyPort: UInt16) async throws -> String {
        try await Task.detached {
            let curl = Process()
            let output = Pipe()
            curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["--disable", "--silent", "--max-time", "12", "--noproxy", "", "--proxy", "http://127.0.0.1:\(proxyPort)",
                              "--output", "/dev/null", "--write-out", "%{http_code}", url]
            curl.standardOutput = output
            curl.standardError = FileHandle.nullDevice
            try curl.run()
            let response = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            curl.waitUntilExit()
            return response
        }.value
    }

    @MainActor private static func renderPreview(to directory: URL) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard let preferences = UserDefaults(suiteName: "customvpn.preview.\(UUID())") else { throw AppError.unexpectedSelection }
        let dashboard = NativeDashboard(executable: try coreExecutable(), directory: temporary, preferences: preferences)
        let pages = ["home", "vpn", "routes", "inspector", "settings", "first-launch", "routes-active", "home-active"]
        for (index, page) in pages.enumerated() {
            var projection = try previewProjection(page: page)
            projection.revision = index + 2
            try dashboard.menu.receive(projection.snapshot())
            let host = NSHostingView(rootView: NativeStudioView(dashboard: dashboard))
            let bounds = NSRect(origin: .zero, size: MenuController.menuSize)
            let window = NSWindow(contentRect: bounds.offsetBy(dx: -10_000, dy: -10_000), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame = bounds
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else { throw AppError.unexpectedSelection }
            host.cacheDisplay(in: bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw AppError.unexpectedSelection }
            try png.write(to: directory.appendingPathComponent(page + ".png"))
        }
    }

    private static func previewProjection(page: String) throws -> NativeMenuProjection {
        var projection = NativeMenuProjection()
        switch page {
        case "first-launch":
            projection.tools = [["id": "copyInstalled", "name": "Скопировать настройки установленного CustomVPN"]]
        case "routes-active", "home-active":
            projection.page = page == "routes-active" ? "routes" : "home"
            projection.localPort = 54321
            projection.connectionStartedAt = ProcessInfo.processInfo.systemUptime
            projection.reserveEnabled = true
            projection.accent = 0xfff2b078
            projection.profiles = [NativeMenuProjection.profileCard(id: "preview", label: "Профиль MAIN", source: [
                "subscriptionInfo": ["download": 46_041_798_738, "total": 644_245_094_400, "expire": 1_800_902_400],
                "lastUpdateDate": "2026-11-15T12:00:00.000"
            ])]
            projection.currentProfile = "preview"
            projection.proxies = try JSONDecoder().decode([String: CoreEngine.Proxy].self, from: Data(#"""
            {
              "BEST VPN / YouTube": {"name":"BEST VPN / YouTube","type":"URLTest","now":"VPN (RESERV)"},
              "BEST VPN / Discord": {"name":"BEST VPN / Discord","type":"URLTest","now":"VPN (MAIN)"}
            }
            """#.utf8))
            projection.results = ["YouTube/vpn": 112, "Discord/vpn": 116]
        default:
            projection.page = page
            projection.profiles = [NativeMenuProjection.profileCard(id: "preview", label: "Профиль MAIN", source: [:])]
            projection.currentProfile = "preview"
        }
        return projection
    }

    private static func coreExecutable() throws -> URL {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "FlClashCore") else { throw AppError.missingCore }
        return executable
    }

    @MainActor private static func showMenuBar() {
        let app = NSApplication.shared
        guard let executable = try? coreExecutable() else {
            fputs("CustomVPN: missing bundled core\n", stderr)
            return
        }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.github.zelebo.customvpn.native-dev", isDirectory: true)
        let delegate = MenuController(dashboard: NativeDashboard(executable: executable, directory: directory))
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private enum AppError: LocalizedError {
        case missingCore, missingIcon, unexpectedSelection, unexpectedAppearance, unexpectedMenuSize

        var errorDescription: String? {
            switch self {
            case .missingCore: return "В сборке отсутствует FlClashCore"
            case .missingIcon: return "В сборке отсутствует штатная иконка"
            case .unexpectedSelection: return "Ядро не подтвердило выбор тестового маршрута"
            case .unexpectedAppearance: return "Карточка или оформление отличаются от ожидаемых"
            case .unexpectedMenuSize: return "Размер меню отличается от ожидаемого"
            }
        }
    }
}

@MainActor
final class MenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, NSMenuDelegate {
    static let menuSize = NSSize(width: 396, height: 616)
    private let popover = NSPopover()
    private let contextMenu = NSMenu()
    private let dashboard: NativeDashboard
    private var item: NSStatusItem?
    private var detachedWindow: NSWindow?
    private var iconUpdate: AnyCancellable?
    private var appearanceUpdate: AnyCancellable?
    private var currentAppearance: NSAppearance?
    private var terminationReplied = false

    init(dashboard: NativeDashboard) { self.dashboard = dashboard }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggleMenu)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        self.item = item
        applyStatusIcon(connected: false, mode: "rule")

        iconUpdate = dashboard.menu.$state
            .map { state -> String in
                let connected = state?.vpnRunning == true
                let mode = state?.mode ?? "rule"
                return connected ? "on:\(mode)" : "off"
            }
            .removeDuplicates()
            .sink { [weak self] token in
                let connected = token.hasPrefix("on:")
                let mode = connected ? String(token.dropFirst(3)) : "rule"
                self?.applyStatusIcon(connected: connected, mode: mode)
            }

        appearanceUpdate = dashboard.menu.$state
            .map { $0?.appearance ?? "system" }
            .removeDuplicates()
            .sink { [weak self] mode in
                self?.applyAppearance(mode)
            }

        dashboard.onModalPanelStateChange = { [weak self] isPresenting in
            guard let self else { return }
            self.popover.behavior = isPresenting ? .applicationDefined : .transient
        }

        contextMenu.delegate = self
        popover.behavior = .transient
        popover.delegate = self
        popover.appearance = currentAppearance
        popover.contentViewController = NSHostingController(rootView: NativeStudioView(dashboard: dashboard, isDetached: false) { [weak self] in
            self?.openDetachedWindow()
        })
        popover.contentSize = Self.menuSize
        dashboard.startIfRequested()
    }

    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "CustomVPN")
        appMenu.addItem(withTitle: "Выйти из CustomVPN", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        return mainMenu
    }

    private func applyAppearance(_ mode: String) {
        let appearance: NSAppearance?
        switch mode {
        case "light": appearance = NSAppearance(named: .aqua)
        case "dark": appearance = NSAppearance(named: .darkAqua)
        default: appearance = nil
        }
        currentAppearance = appearance
        popover.appearance = appearance
        detachedWindow?.appearance = appearance
    }

    private func applyStatusIcon(connected: Bool, mode: String) {
        guard let button = item?.button else { return }
        if let image = Self.statusImage(connected: connected, mode: mode) {
            button.image = image
            button.title = ""
            item?.length = NSStatusItem.squareLength
        } else {
            button.image = nil
            button.title = "VPN"
            item?.length = NSStatusItem.variableLength
        }
    }

    static func statusImage(connected: Bool, mode: String = "rule") -> NSImage? {
        let candidates: [String]
        if !connected {
            candidates = ["shield.slash", "shield", "network"]
        } else {
            switch mode {
            case "global": candidates = ["shield.fill", "shield", "globe"]
            case "direct": candidates = ["arrow.triangle.branch", "arrow.right.circle", "network"]
            default: candidates = ["shield.lefthalf.filled", "shield", "lock.shield"]
            }
        }
        for name in candidates {
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: "CustomVPN")?
                .withSymbolConfiguration(.init(scale: .large)) {
                image.isTemplate = true
                return image
            }
        }
        return nil
    }

    @objc private func toggleMenu() {
        guard let button = item?.button else { return }
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            if popover.isShown { popover.performClose(nil) }
            NSMenu.popUpContextMenu(contextMenu, with: event, for: button)
            return
        }
        if let window = detachedWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            updateVisibility()
            return
        }
        if popover.isShown { popover.performClose(nil) }
        else {
            NSApp.activate(ignoringOtherApps: true)
            dashboard.menu.refresh(opened: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
            popover.contentViewController?.view.window?.makeKey()
            updateVisibility()
        }
    }

    private func openDetachedWindow() {
        if popover.isShown { popover.performClose(nil) }
        if let existing = detachedWindow, existing.isVisible || existing.isMiniaturized {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            updateVisibility()
            return
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.menuSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "CustomVPN"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.appearance = currentAppearance
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: NativeStudioView(dashboard: dashboard, isDetached: true))
        window.setContentSize(Self.menuSize)
        window.contentMinSize = Self.menuSize
        window.center()
        detachedWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        updateVisibility()
    }

    private func updateVisibility() {
        let detachedVisible = detachedWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false
        let visible = popover.isShown || detachedVisible
        dashboard.setUIVisible(visible)
    }

    func popoverDidShow(_ notification: Notification) { updateVisibility() }
    func popoverDidClose(_ notification: Notification) { updateVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }
    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === detachedWindow {
            window.contentViewController = nil
            detachedWindow = nil
        }
        updateVisibility()
    }

    // MARK: - Rich Right-Click Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = dashboard.menu.state
        let running = state?.vpnRunning == true
        let mode = state?.mode ?? "rule"

        let statusTitle = running
            ? "VPN включён · \(mode == "global" ? "Весь трафик" : mode == "direct" ? "Напрямую" : "По правилам")"
            : "VPN выключен"
        let header = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let toggleItem = NSMenuItem(
            title: running ? "Выключить VPN" : "Включить VPN",
            action: #selector(toggleVPNFromMenu),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        for (id, label) in [("rule", "По правилам"), ("global", "Весь трафик (Global)"), ("direct", "Напрямую (Direct)")] {
            let item = NSMenuItem(title: label, action: #selector(selectModeFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = (mode == id) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let copyProxy = NSMenuItem(title: "Скопировать proxy для терминала", action: #selector(copyProxyFromMenu), keyEquivalent: "")
        copyProxy.target = self
        copyProxy.isEnabled = running
        menu.addItem(copyProxy)

        let closeAll = NSMenuItem(title: "Закрыть все соединения", action: #selector(closeAllFromMenu), keyEquivalent: "")
        closeAll.target = self
        closeAll.isEnabled = running
        menu.addItem(closeAll)

        let openWin = NSMenuItem(title: "Открыть в отдельном окне", action: #selector(openWindowFromMenu), keyEquivalent: "")
        openWin.target = self
        menu.addItem(openWin)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Выйти из CustomVPN", action: #selector(quitApplication), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func toggleVPNFromMenu() {
        let running = dashboard.menu.state?.vpnRunning == true
        dashboard.quickAction("vpn", value: !running)
    }

    @objc private func selectModeFromMenu(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        dashboard.quickAction("mode", value: mode)
    }

    @objc private func copyProxyFromMenu() { dashboard.copyTerminalProxy() }
    @objc private func closeAllFromMenu() { dashboard.closeAllConnections() }
    @objc private func openWindowFromMenu() { openDetachedWindow() }
    @objc private func quitApplication() { NSApplication.shared.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationReplied = false
        let replyOnce: (Bool) -> Void = { [weak self] shouldTerminate in
            guard let self, !self.terminationReplied else { return }
            self.terminationReplied = true
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        let timeoutTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            replyOnce(true)
        }
        Task { @MainActor in
            let stopped = await self.dashboard.shutdown()
            timeoutTask.cancel()
            replyOnce(stopped)
        }
        return .terminateLater
    }
}
