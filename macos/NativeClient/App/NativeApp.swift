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
        let pages = ["home", "vpn", "zapret", "routes", "settings", "first-launch", "routes-active", "home-active"]
        for (index, page) in pages.enumerated() {
            var projection = try previewProjection(page: page)
            projection.revision = index + 2
            try dashboard.menu.receive(projection.snapshot())
            let host = NSHostingView(rootView: NativeDevelopmentView(dashboard: dashboard))
            let bounds = NSRect(origin: .zero, size: MenuController.menuSize)
            guard host.fittingSize == bounds.size else { throw AppError.unexpectedMenuSize }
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
            case .unexpectedMenuSize: return "Размер меню отличается от 375 × 600 точек"
            }
        }
    }
}

@MainActor
private final class MenuController: NSObject, NSApplicationDelegate {
    static let menuSize = NSSize(width: 375, height: 600)
    private let popover = NSPopover()
    private let contextMenu = NSMenu()
    private let dashboard: NativeDashboard
    private var item: NSStatusItem?
    private var iconUpdate: AnyCancellable?

    init(dashboard: NativeDashboard) { self.dashboard = dashboard }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggleMenu)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        self.item = item
        iconUpdate = dashboard.menu.$state.map { $0?.vpnRunning == true }.removeDuplicates().sink { [weak self] connected in
            self?.item?.button?.image = Self.statusImage(connected: connected)
        }

        let quit = NSMenuItem(title: "Выйти из CustomVPN", action: #selector(quitApplication), keyEquivalent: "q")
        quit.target = self
        contextMenu.addItem(quit)

        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: NativeDevelopmentView(dashboard: dashboard))
        popover.contentSize = Self.menuSize
        dashboard.startIfRequested()
    }

    static func statusImage(connected: Bool) -> NSImage? {
        let name = connected ? "checkmark.rectangle.fill" : "xmark.rectangle"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "CustomVPN")?
            .withSymbolConfiguration(.init(scale: .large))
        image?.isTemplate = true
        return image
    }

    @objc private func toggleMenu() {
        guard let button = item?.button else { return }
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: button)
            return
        }
        if popover.isShown { popover.performClose(nil) }
        else {
            dashboard.menu.refresh(opened: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    @objc private func quitApplication() { NSApplication.shared.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            let stopped = await dashboard.shutdown()
            sender.reply(toApplicationShouldTerminate: stopped)
        }
        return .terminateLater
    }
}

private struct NativeDevelopmentView: View {
    @ObservedObject var dashboard: NativeDashboard
    @State private var draft = ""
    @State private var webDAV = NativeWebDAV()

    var body: some View {
        VStack(spacing: 0) {
            if let editor = dashboard.editor {
                VStack(alignment: .leading, spacing: 14) {
                    Button("Назад") { dashboard.editor = nil }.disabled(dashboard.editorBusy)
                    if editor == .connections {
                        connectionsView
                    } else if editor == .webDAV {
                        Text("Резервная копия WebDAV").font(.headline)
                        TextField("Адрес сервера", text: $webDAV.uri)
                        TextField("Имя пользователя", text: $webDAV.user)
                        SecureField("Пароль", text: $webDAV.password)
                        TextField("Имя файла", text: $webDAV.fileName)
                        HStack {
                            Button("Сохранить") { dashboard.submitWebDAV(webDAV, action: "saveWebDAV") }
                            Button("Создать копию") { dashboard.submitWebDAV(webDAV, action: "uploadWebDAV") }
                            Button("Восстановить") { dashboard.submitWebDAV(webDAV, action: "restoreWebDAV") }
                        }.disabled(dashboard.editorBusy || webDAV.uri.isEmpty)
                        Spacer()
                    } else {
                        if editor == .network {
                            Text("Параметры подключения").font(.headline)
                            TextEditor(text: $draft).font(.system(.body, design: .monospaced))
                        } else {
                            Text("Добавить профиль").font(.headline)
                            SecureField("Адрес подписки", text: $draft)
                            Button("Выбрать YAML…") { dashboard.submitEditor(draft, localFile: true) }.disabled(dashboard.editorBusy)
                            Spacer()
                        }
                        Button(editor == .network ? "Сохранить" : "Загрузить") { dashboard.submitEditor(draft) }
                            .disabled(dashboard.editorBusy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if dashboard.editorBusy { ProgressView().controlSize(.small) }
                    if let message = dashboard.menu.message { Text(message).foregroundStyle(.secondary) }
                }
                .padding(16).frame(width: MenuController.menuSize.width, height: MenuController.menuSize.height)
            } else {
                NativeMenuView(model: dashboard.menu)
            }
        }
        .onChange(of: dashboard.editor) { editor in
            draft = dashboard.editorDraft
            webDAV = editor == .webDAV ? dashboard.webDAVDraft : NativeWebDAV()
        }
    }

    private var connectionsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Активные соединения").font(.headline)
                Spacer()
                Button("Обновить") { dashboard.refreshConnections() }.disabled(dashboard.editorBusy)
            }
            if dashboard.connections.isEmpty {
                Text("Нет активных соединений").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(dashboard.connections) { connection in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    let host = connection.metadata.host ?? ""
                                    Text(host.isEmpty ? connection.metadata.destinationIP ?? "Неизвестный адрес" : host)
                                        .font(.subheadline.weight(.medium)).lineLimit(1).textSelection(.enabled)
                                    if let chains = connection.chains, !chains.isEmpty {
                                        Text(chains.reversed().joined(separator: " → ")).font(.caption).foregroundStyle(.secondary)
                                    }
                                    if let received = connection.download, let sent = connection.upload {
                                        Text("↓ \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))  ↑ \(ByteCountFormatter.string(fromByteCount: sent, countStyle: .file))")
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 4)
                                Button { dashboard.refreshConnections(closing: connection.id) } label: { Image(systemName: "xmark") }
                                    .accessibilityLabel("Закрыть соединение").disabled(dashboard.editorBusy)
                            }
                            Divider()
                        }
                    }
                }
            }
        }
    }
}
