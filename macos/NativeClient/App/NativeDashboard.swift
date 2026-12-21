import AppKit
import Foundation
import NativeCore
import Network
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class LiveTelemetryStore: ObservableObject {
    @Published var traffic = CoreEngine.Traffic(up: 0, down: 0)
    @Published var connections: [CoreEngine.Connection] = []
    @Published var wireGuardDomainsCount = 0
}

@MainActor
final class NativeDashboard: ObservableObject {
    enum Editor: String { case addProfile, editProfile, network, webDAV, connections }

    let menu = NativeMenuModel()
    let telemetry = LiveTelemetryStore()
    @Published var editor: Editor?
    @Published private(set) var editorDraft = ""
    @Published private(set) var editingProfileID: String?
    @Published private(set) var editingProfileName = ""
    @Published private(set) var editingProfileURL = ""
    @Published private(set) var webDAVDraft = NativeWebDAV()
    @Published private(set) var editorBusy = false
    @Published private(set) var favoriteServers: Set<String> = []
    @Published private(set) var autoFastestSlots: Set<String> = []
    @Published private(set) var networkFlags: [String: Bool] = [:]
    var onModalPanelStateChange: ((Bool) -> Void)?
    var inspectorActive = false
    var overviewActive = true
    private var uiVisible = false
    private var telemetryTask: Task<Void, Never>?
    private var wireGuardCountTask: Task<Void, Never>?
    private var autoFastestTask: Task<Void, Never>?
    private var autoFastestConsecutiveFailures: [String: Int] = [:]
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var lastPathInterfaces: Set<NWInterface.InterfaceType> = []
    private var wakeObserver: NSObjectProtocol?
    private var recoveryDebounceTask: Task<Void, Never>?
    private var recoveryExecutionTask: Task<Void, Never>?
    private var pendingRecoveryAfterCurrent = false
    private var pingTask: Task<Void, Never>?
    private var store: NativeProfileStore
    private let runtime: NativeLocalRuntime
    private let directory: URL
    private let preferences: UserDefaults
    private let network: NativeSystemNetwork
    private let zapret: NativeZapretControl
    private let zapretDirectory: URL
    private var screen: NativeMenuProjection
    private var mode: String?
    private var operation: Task<Void, Never>?
    private var proxyWatch: Task<Void, Never>?
    private var subscriptionDeadlines: [String: Date] = [:]
    private var retryAfter: [String: Date] = [:]
    private var recoveryWatch: Task<Void, Never>?
    private var backgroundLockActive = false
    private var userIntentGeneration: UInt64 = 0
    private var desiredRunning = false
    private var modalPanelDepth = 0
    private var shuttingDown = false
    private var proxyBypass = WireGuardBypass.local
    private var recoveryJournal: URL { directory.appendingPathComponent("network-recovery.json") }
    private var hasActiveOperation: Bool { operation != nil || backgroundLockActive }

    init(executable: URL, directory: URL, preferences: UserDefaults = .standard) {
        self.directory = directory
        self.preferences = preferences
        let library = preferences.string(forKey: "profileLibrary").flatMap(UUID.init(uuidString:))
        store = NativeProfileStore(directory: library.map { directory.appendingPathComponent("libraries/\($0.uuidString)") } ?? directory)
        runtime = NativeLocalRuntime(executable: executable, directory: directory.appendingPathComponent("runs"))
        network = Self.systemNetwork(directory)
        zapretDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ZapretMac")
        zapret = NativeZapretControl(dataDirectory: zapretDirectory, statusFile: URL(fileURLWithPath: "/Library/Application Support/ZapretMac/control-status.json"))
        screen = NativeMenuProjection()
        screen.startPage = preferences.string(forKey: "startPage") ?? "home"
        screen.page = screen.startPage
        screen.tun = preferences.bool(forKey: "useTun")
        screen.blockAds = preferences.object(forKey: "blockAds") as? Bool ?? true
        screen.automatic = preferences.bool(forKey: "automatic")
        if let savedMode = preferences.string(forKey: "outboundMode"),
           ["rule", "global", "direct"].contains(savedMode) {
            mode = savedMode
        }
        screen.application["autoRun"] = preferences.bool(forKey: "autoRun")
        if #available(macOS 13, *) { screen.autoLaunch = SMAppService.mainApp.status == .enabled }
        screen.manualRoutes = preferences.dictionary(forKey: "serviceRoutes") as? [String: String] ?? [:]
        favoriteServers = Set(preferences.stringArray(forKey: "favoriteServers") ?? [])
        autoFastestSlots = Set(preferences.stringArray(forKey: "autoFastestSlots") ?? [])
        screen.tools = [["id": "export", "name": "Сохранить резервную копию"],
                        ["id": "restore", "name": "Восстановить резервную копию"],
                        ["id": "webDAV", "name": "Резервная копия WebDAV"],
                        ["id": "network", "name": "JSON-параметры ядра"],
                        ["id": "localEndpoint", "name": "Скопировать прокси для терминала"],
                        ["id": "copyInstalled", "name": "Миграция из старого CustomVPN"],
                        ["id": "migrate", "name": "Импорт файлов настроек"]]
        menu.transport = { [weak self] method, arguments, reply in
            guard let self else { reply(NativeMenuFailure(message: "Контроллер закрыт")); return }
            self.dispatch(method, arguments: arguments ?? [:], reply: reply)
        }
        do { refreshProfiles(try store.load()) }
        catch { menu.message = error.localizedDescription }
        publish()
        startSystemObservers()
    }

    func startIfRequested() {
        let autoRun = screen.application["autoRun"] == true
        guard autoRun || FileManager.default.fileExists(atPath: recoveryJournal.path) else { return }
        let startIntent: UInt64?
        if autoRun {
            userIntentGeneration &+= 1
            desiredRunning = true
            startIntent = userIntentGeneration
        } else {
            startIntent = nil
        }
        screen.busy = true
        publish()
        operation = Task {
            defer { screen.busy = false; operation = nil; publish() }
            do {
                try await restoreSystemNetwork()
                watchOrphanedNetwork()
                if autoRun {
                    _ = await refreshZapret()
                    try Task.checkCancellation()
                    try await applyProfile(expectedIntent: startIntent)
                    watchRuntime()
                }
            } catch is CancellationError {
                if autoRun, screen.localPort == nil, userIntentGeneration == startIntent {
                    desiredRunning = false
                }
                return
            } catch {
                if autoRun, screen.localPort == nil, userIntentGeneration == startIntent {
                    desiredRunning = false
                }
                menu.message = error.localizedDescription
                watchOrphanedNetwork()
            }
        }
    }

    func shutdown() async -> Bool {
        guard !shuttingDown else { return false }
        shuttingDown = true
        userIntentGeneration &+= 1
        desiredRunning = false
        pendingRecoveryAfterCurrent = false
        stopSystemObservers()
        telemetryTask?.cancel()
        telemetryTask = nil
        wireGuardCountTask?.cancel()
        wireGuardCountTask = nil
        await cancelAndAwaitBackgroundTasks()
        let activeOp = operation
        activeOp?.cancel()
        await activeOp?.value
        await cancelAndAwaitBackgroundTasks()
        do { try await restoreSystemNetwork() }
        catch {
            // A live service may still point at this listener. Keep serving it and resume monitoring.
            shuttingDown = false
            startSystemObservers()
            menu.message = error.localizedDescription
            if screen.localPort != nil {
                desiredRunning = true
                watchRuntime()
                updateAutoFastestLoop()
            }
            watchOrphanedNetwork()
            publish()
            return false
        }
        await runtime.shutdown()
        clearRuntime()
        return true
    }

    private func cancelAndAwaitBackgroundTasks() async {
        pendingRecoveryAfterCurrent = false

        let debounce = recoveryDebounceTask
        recoveryDebounceTask = nil
        debounce?.cancel()
        await debounce?.value

        let recovery = recoveryExecutionTask
        recovery?.cancel()
        await recovery?.value

        let autoFastest = autoFastestTask
        autoFastestTask = nil
        autoFastest?.cancel()
        await autoFastest?.value

        let ping = pingTask
        ping?.cancel()
        await ping?.value

        let proxy = proxyWatch
        proxyWatch = nil
        proxy?.cancel()
        await proxy?.value

        let watch = recoveryWatch
        recoveryWatch = nil
        watch?.cancel()
        await watch?.value
    }

    private func runWithBackgroundLock(_ body: () async -> Void) async {
        guard !hasActiveOperation, !shuttingDown else { return }
        backgroundLockActive = true
        defer { backgroundLockActive = false }
        await body()
    }

    private func dispatch(_ method: String, arguments: [String: Any], reply: @escaping (Any?) -> Void) {
        if method == "state" || method == "opened" {
            Task {
                if method == "opened" {
                    if #available(macOS 13, *) { screen.autoLaunch = SMAppService.mainApp.status == .enabled }
                    if !hasActiveOperation, screen.localPort == nil { _ = await refreshZapret() }
                }
                reply(snapshot())
            }
            return
        }
        if method == "appCatalog" {
            reply(["items": appCatalog(processes: arguments["kind"] as? String == "processes")])
            return
        }
        if method == "processPattern" {
            let names = arguments["paths"] as? [String] ?? []
            let pattern = arguments["pattern"] as? String ?? ""
            reply(["pattern": pattern, "values": names, "matches": names, "extra": [],
                   "error": pattern.isEmpty ? "Задайте точный шаблон" : NSNull()])
            return
        }
        guard method == "action", let action = arguments["action"] as? String else {
            reply(NativeMenuFailure(message: "Неизвестная команда")); return
        }
        if action == "navigate", let page = arguments["value"] as? String {
            screen.page = page
            reply(snapshot())
            return
        }
        if action == "pingNodes" {
            guard pingTask == nil, !hasActiveOperation, !shuttingDown else {
                reply(NativeMenuFailure(message: "Предыдущая операция ещё выполняется")); return
            }
            pingTask = Task { [weak self] in
                guard let self else { reply(NativeMenuFailure(message: "Контроллер закрыт")); return }
                defer { self.pingTask = nil }
                do {
                    try await self.performPingNodes(arguments: arguments)
                    reply(self.snapshot())
                } catch is CancellationError {
                    self.publish()
                    reply(self.snapshot())
                } catch {
                    self.publish()
                    reply(NativeMenuFailure(message: error.localizedDescription))
                }
            }
            return
        }
        let stopping = action == "vpn" && arguments["value"] as? Bool == false
        let starting = action == "vpn" && arguments["value"] as? Bool == true
        guard operation == nil, !shuttingDown, (!backgroundLockActive || stopping) else {
            reply(NativeMenuFailure(message: "Предыдущая операция ещё выполняется")); return
        }
        let intentForAction: UInt64?
        if stopping {
            userIntentGeneration &+= 1
            desiredRunning = false
            pendingRecoveryAfterCurrent = false
            intentForAction = userIntentGeneration
        } else if starting {
            userIntentGeneration &+= 1
            desiredRunning = true
            intentForAction = userIntentGeneration
        } else {
            intentForAction = nil
        }
        screen.busy = true
        publish()
        operation = Task {
            do {
                try await perform(action, arguments: arguments, expectedIntent: intentForAction)
                refreshProfiles(try store.load())
                screen.busy = false
                operation = nil
                reply(snapshot())
            } catch {
                if starting, screen.localPort == nil, userIntentGeneration == intentForAction {
                    desiredRunning = false
                }
                screen.busy = false
                operation = nil
                publish()
                reply(NativeMenuFailure(message: error.localizedDescription))
            }
        }
    }

    private func perform(_ action: String, arguments: [String: Any], expectedIntent: UInt64? = nil) async throws {
        let value = arguments["value"]
        let label = value as? String ?? ""
        let state = try store.load()
        switch action {
        case "vpn":
            if value as? Bool == true {
                try await applyProfile(expectedIntent: expectedIntent)
                watchRuntime()
            } else {
                await cancelAndAwaitBackgroundTasks()
                do { try await restoreSystemNetwork() }
                catch {
                    if screen.localPort != nil {
                        desiredRunning = true
                        watchRuntime()
                        updateAutoFastestLoop()
                    }
                    watchOrphanedNetwork()
                    throw error
                }
                await runtime.stop()
                clearRuntime()
                watchOrphanedNetwork()
            }
        case "systemProxy":
            let enable = value as? Bool == true
            let port = enable ? await runtime.activePort() : nil
            if enable, port == nil { throw Failure.missingListener }
            if let port {
                try await changeSystemProxy(port: port, previousPort: screen.systemProxy ? screen.localPort : nil)
                screen.systemProxy = true
            } else {
                try await restoreSystemNetwork()
                watchOrphanedNetwork()
            }
        case "tun":
            let previous = screen.tun
            screen.tun = value as? Bool ?? false
            do { try await reconfigureIfRunning() }
            catch { screen.tun = previous; throw error }
            preferences.set(screen.tun, forKey: "useTun")
        case "blockAds":
            let previous = screen.blockAds
            screen.blockAds = value as? Bool ?? false
            do { try await reconfigureIfRunning() }
            catch { screen.blockAds = previous; throw error }
            preferences.set(screen.blockAds, forKey: "blockAds")
        case "zapret", "strategy", "ipset", "applyLists":
            try await updateZapret(action, value: value, state: state)
        case "openLists":
            NSWorkspace.shared.open(zapretDirectory.appendingPathComponent("lists", isDirectory: true))
        case "mode":
            guard ["rule", "global", "direct"].contains(label) else { throw Failure.invalidInput }
            let previous = mode
            mode = label
            do { try await reconfigureIfRunning() }
            catch { mode = previous; throw error }
            preferences.set(label, forKey: "outboundMode")
            screen.config["mode"] = label
        case "profile":
            try store.setCurrentProfile(label)
            do { try await reconfigureIfRunning() }
            catch {
                if let previous = state.currentProfileId { try store.setCurrentProfile(previous) }
                throw error
            }
        case "reserveProfile", "reserveEnabled":
            let previous = state.reserveSlot
            try store.setReserve(profileId: action == "reserveProfile" ? label : previous.profileId,
                                 enabled: action == "reserveEnabled" ? value as? Bool ?? false : previous.enabled)
            do { try await reconfigureIfRunning() }
            catch { try store.setReserve(profileId: previous.profileId, enabled: previous.enabled); throw error }
        case "server":
            let slotKey = arguments["slot"] as? String == "reserve" ? "reserve" : "main"
            autoFastestConsecutiveFailures[slotKey] = nil
            if autoFastestSlots.remove(slotKey) != nil {
                preferences.set(Array(autoFastestSlots).sorted(), forKey: "autoFastestSlots")
                updateAutoFastestLoop()
            }
            try await select(label, reserve: slotKey == "reserve", state: state)
        case "automatic", "route":
            let previous = (screen.automatic, screen.manualRoutes)
            if action == "automatic" { screen.automatic = value as? Bool ?? false }
            else if let service = arguments["service"] as? String, ["YouTube", "Discord"].contains(service),
                    label == "vpn" || (label == "zapret" && screen.zapretRunning) {
                screen.manualRoutes[service] = label
            } else { throw Failure.noSystemIntegration }
            do { try await reconfigureIfRunning() }
            catch { (screen.automatic, screen.manualRoutes) = previous; throw error }
            preferences.set(screen.automatic, forKey: "automatic")
            preferences.set(screen.manualRoutes, forKey: "serviceRoutes")
        case "saveSite", "deleteSite", "toggleSite":
            let name = try NativeRouting.normalizeSiteDomain(action == "saveSite" ? arguments["name"] as? String ?? "" : label)
            var rules = state.siteRules
            if action == "deleteSite" {
                rules.removeAll { $0.domain == name }
            } else if action == "toggleSite" {
                let enabled = arguments["enabled"] as? Bool ?? true
                if let index = rules.firstIndex(where: { $0.domain == name }) {
                    rules[index] = .init(domain: rules[index].domain, route: rules[index].route, enabled: enabled)
                }
            } else {
                let existingEnabled = rules.first(where: { $0.domain == name })?.enabled ?? true
                if let previous = arguments["previous"] as? String, previous != name {
                    rules.removeAll { $0.domain == previous }
                }
                let rule = NativeProfileState.SiteRule(domain: name, route: label, enabled: existingEnabled)
                if let index = rules.firstIndex(where: { $0.domain == name }) { rules[index] = rule }
                else { rules.append(rule) }
            }
            try store.setSiteRules(rules)
            do { try await reconfigureIfRunning() }
            catch { try store.setSiteRules(state.siteRules); throw error }
        case "saveSitesBatch":
            let domains = arguments["domains"] as? [String] ?? []
            var rules = state.siteRules
            for raw in domains {
                let normalized = try NativeRouting.normalizeSiteDomain(raw)
                if let index = rules.firstIndex(where: { $0.domain == normalized }) {
                    rules[index] = .init(domain: normalized, route: label, enabled: true)
                } else {
                    rules.append(.init(domain: normalized, route: label, enabled: true))
                }
            }
            try store.setSiteRules(rules)
            do { try await reconfigureIfRunning() }
            catch { try store.setSiteRules(state.siteRules); throw error }
        case "saveApp", "deleteApp", "saveApps", "onlyListed", "toggleApp":
            var rules = state.appRules
            if action == "deleteApp" { rules.removeAll { $0.app == label } }
            if action == "toggleApp" {
                let enabled = arguments["enabled"] as? Bool ?? true
                if let index = rules.firstIndex(where: { $0.app == label }) {
                    rules[index] = .init(app: rules[index].app, route: rules[index].route, enabled: enabled)
                }
            }
            if action == "saveApp" {
                let name = try appName(arguments["name"] as? String ?? "")
                let existingEnabled = rules.first(where: { $0.app == name })?.enabled ?? true
                let rule = NativeProfileState.AppRule(app: name, route: label, enabled: existingEnabled)
                if let index = rules.firstIndex(where: { $0.app == name }) { rules[index] = rule }
                else { rules.append(rule) }
            }
            if action == "saveApps" {
                for name in try (value as? [String] ?? []).map(appName) where !rules.contains(where: { $0.app == name }) {
                    rules.append(.init(app: name, route: "vpn"))
                }
            }
            try store.setAppRules(rules, onlyListed: action == "onlyListed" ? value as? Bool ?? false : state.appRulesOnlyListed)
            do { try await reconfigureIfRunning() }
            catch { try store.setAppRules(state.appRules, onlyListed: state.appRulesOnlyListed); throw error }
        case "applyRules": try await reconfigureIfRunning()
        case "addProfile":
            editorDraft = ""
            editor = .addProfile
        case "addLocalProfile":
            guard let url = await choose(types: [UTType(filenameExtension: "yaml"), .json].compactMap { $0 }) else { return }
            _ = try await runtime.readProfiles(at: [url])
            _ = try store.importYAML(from: url, label: url.deletingPathExtension().lastPathComponent)
            editor = nil
        case "addSubscription":
            try await updateSubscription(address: label, existing: nil, state: state)
            editor = nil
        case "saveNetwork": try await saveNetwork(label, previous: state)
        case "refreshConnections": telemetry.connections = try await runtime.connections()
        case "closeConnection":
            guard telemetry.connections.contains(where: { $0.id == label }) else { throw Failure.invalidInput }
            try await runtime.closeConnection(label)
            telemetry.connections = try await runtime.connections()
        case "closeAllConnections":
            _ = try await runtime.closeConnections()
            telemetry.connections = try await runtime.connections()
            menu.message = "Все активные соединения закрыты"
        case "editProfile":
            guard let profile = state.profiles.first(where: { $0.id == label }) else { throw Failure.missingProfile }
            editingProfileID = profile.id
            editingProfileName = profile.label ?? profile.id
            editingProfileURL = profile.url
            editor = .editProfile
        case "saveProfileMeta":
            guard let id = arguments["id"] as? String else { throw Failure.invalidInput }
            let name = arguments["name"] as? String ?? ""
            let url = arguments["url"] as? String
            try store.updateProfile(id: id, label: name, url: url)
            editor = nil
        case "deleteProfile":
            try store.deleteProfile(id: label)
            let updated = try store.load()
            if updated.currentProfileId == nil, screen.localPort != nil {
                userIntentGeneration &+= 1
                desiredRunning = false
                await cancelAndAwaitBackgroundTasks()
                _ = try? await restoreSystemNetwork()
                await runtime.stop()
                clearRuntime()
            } else {
                try await reconfigureIfRunning()
            }
        case "networkFlag":
            guard let key = arguments["key"] as? String, let enabled = value as? Bool else { throw Failure.invalidInput }
            if key == "overrideDNS" {
                try store.setNetworkSettings(patch: [:], overrideNetworkSettings: state.overrideNetworkSettings, overrideDNS: enabled)
            } else if key == "ipv6" {
                try store.setNetworkSettings(patch: ["ipv6": enabled], overrideNetworkSettings: true, overrideDNS: state.overrideDNS)
            } else {
                throw Failure.invalidInput
            }
            do { try await reconfigureIfRunning() }
            catch {
                try store.setNetworkSettings(patch: try jsonObject(state.patchClashConfigJSON), overrideNetworkSettings: state.overrideNetworkSettings, overrideDNS: state.overrideDNS)
                throw error
            }
        case "selectFastest", "toggleAutoFastest":
            let slotKey = label == "reserve" ? "reserve" : "main"
            let slotTitle = slotKey == "reserve" ? "RESERV" : "MAIN"
            if autoFastestSlots.contains(slotKey) {
                autoFastestSlots.remove(slotKey)
                autoFastestConsecutiveFailures[slotKey] = nil
                preferences.set(Array(autoFastestSlots).sorted(), forKey: "autoFastestSlots")
                updateAutoFastestLoop()
                menu.message = "Автовыбор по избранным для \(slotTitle) выключен"
                return
            }
            let isReserve = slotKey == "reserve"
            guard let list = screen.serverList(reserve: isReserve) else { throw Failure.invalidInput }
            let favoritesInSlot = list.names.filter { favoriteServers.contains(NativeVPNServerList.label($0)) }
            guard !favoritesInSlot.isEmpty else {
                menu.message = "Отметьте нужные серверы звёздочкой ★"
                return
            }
            autoFastestSlots.insert(slotKey)
            autoFastestConsecutiveFailures[slotKey] = 0
            preferences.set(Array(autoFastestSlots).sorted(), forKey: "autoFastestSlots")
            try await evaluateAutoFastest(slot: slotKey, announce: true)
            updateAutoFastestLoop()
        case "saveWebDAV", "uploadWebDAV", "restoreWebDAV":
            guard let configuration = value as? NativeWebDAV else { throw Failure.invalidInput }
            try await updateWebDAV(configuration, action: action, state: state)
        case "updateProfile":
            guard let profile = state.profiles.first(where: { $0.id == label }), !profile.url.isEmpty else { throw Failure.missingSubscription }
            try await updateSubscription(address: profile.url, existing: profile, state: state)
        case "updateAll":
            for profile in state.profiles where !profile.url.isEmpty {
                try await updateSubscription(address: profile.url, existing: profile, state: state)
            }
        case "manageProfiles": screen.page = "vpn"
        case "autoLaunch":
            guard #available(macOS 13, *), let enabled = value as? Bool else { throw Failure.loginRequiresVentura }
            let loginItem = SMAppService.mainApp
            if enabled && loginItem.status != .enabled { try loginItem.register() }
            if !enabled && loginItem.status != .notRegistered { try await loginItem.unregister() }
            screen.autoLaunch = loginItem.status == .enabled
            if loginItem.status == .requiresApproval { throw Failure.loginRequiresApproval }
        case "application" where arguments["key"] as? String == "sendDeviceHeaders":
            guard let enabled = value as? Bool else { throw Failure.invalidInput }
            try store.setSendDeviceHeaders(enabled)
        case "application" where arguments["key"] as? String == "autoRun":
            guard let enabled = value as? Bool else { throw Failure.invalidInput }
            screen.application["autoRun"] = enabled
            preferences.set(enabled, forKey: "autoRun")
        case "application" where arguments["key"] as? String == "overrideProviderSettings":
            guard let enabled = value as? Bool else { throw Failure.invalidInput }
            try store.setNetworkSettings(patch: [:], overrideNetworkSettings: enabled, overrideDNS: state.overrideDNS)
            do { try await reconfigureIfRunning() }
            catch {
                try store.setNetworkSettings(patch: [:], overrideNetworkSettings: state.overrideNetworkSettings, overrideDNS: state.overrideDNS)
                throw error
            }
        case "appearance": screen.appearance = label; preferences.set(label, forKey: "appearance")
        case "accent": if let color = value as? UInt32 { screen.accent = color; preferences.set(color, forKey: "accent") }
        case "startPage": screen.startPage = label; preferences.set(label, forKey: "startPage")
        case "tool":
            if label == "copyInstalled" { try await copyInstalled() }
            else if label == "migrate" { try await migrate() }
            else if label == "export" { try await export(state) }
            else if label == "restore" { try await restore() }
            else if label == "webDAV" { webDAVDraft = state.webDAV ?? NativeWebDAV(); editor = .webDAV }
            else if label == "network" { try openNetworkEditor(state) }
            else if label == "connections" {
                telemetry.connections = try await runtime.connections()
                editor = .connections
            }
            else if label == "localEndpoint" {
                copyTerminalProxy()
            } else { throw Failure.noSystemIntegration }
        case "pingNodes":
            try await performPingNodes(arguments: arguments)
        case "pingRoutes", "checkConnections":
            guard screen.localPort != nil else { throw Failure.missingListener }
            for service in NativeRouting.zapretServices {
                let name = service.name
                let groups = ["BEST VPN / \(name)", "VPN (MAIN)", "GLOBAL"]
                if let group = groups.first(where: { screen.proxies[$0] != nil }) {
                    screen.results["\(name)/vpn"] = try await runtime.delay(proxy: group, url: service.testUrl) ?? -1
                }
                if screen.zapretRunning {
                    screen.results["\(name)/zapret"] = try await runtime.delay(proxy: "DIRECT", url: service.testUrl) ?? -1
                }
            }
            screen.proxies = try await runtime.proxies()
        default: throw Failure.noSystemIntegration
        }
    }

    func submitEditor(_ draft: String, localFile: Bool = false) {
        guard let editor, !editorBusy else { return }
        let action: String
        switch editor {
        case .addProfile: action = localFile ? "addLocalProfile" : "addSubscription"
        case .network: action = "saveNetwork"
        case .editProfile, .webDAV, .connections: return
        }
        submit(action, value: draft)
    }

    func submitWebDAV(_ configuration: NativeWebDAV, action: String) {
        guard editor == .webDAV, !editorBusy else { return }
        submit(action, value: configuration)
    }

    func submitProfileEdit(id: String, name: String, url: String) {
        guard editor == .editProfile, !editorBusy else { return }
        editorBusy = true
        dispatch("action", arguments: ["action": "saveProfileMeta", "id": id, "name": name, "url": url]) { [weak self] result in
            guard let self else { return }
            self.editorBusy = false
            if let error = result as? NativeMenuFailure { self.menu.message = error.message }
            else { self.publish() }
        }
    }

    func toggleFavorite(_ serverLabel: String) {
        if favoriteServers.contains(serverLabel) { favoriteServers.remove(serverLabel) }
        else { favoriteServers.insert(serverLabel) }
        preferences.set(Array(favoriteServers).sorted(), forKey: "favoriteServers")
    }

    func copyTerminalProxy() {
        guard let port = screen.localPort else {
            menu.message = "Сначала включите VPN"
            return
        }
        let command = "export http_proxy=http://127.0.0.1:\(port) https_proxy=http://127.0.0.1:\(port) all_proxy=socks5://127.0.0.1:\(port)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        menu.message = "Скопировано: export http_proxy=…:\(port)"
    }

    func testRule(_ query: String) -> NativeRouting.RuleMatch? {
        let rules = screen.config["rule"] as? [String] ?? screen.config["rules"] as? [String] ?? []
        let activeMode = screen.config["mode"] as? String ?? mode ?? "rule"
        return NativeRouting.matchRule(query: query, in: rules, mode: activeMode)
    }

    var vpnHasNoTransport: Bool {
        screen.localPort != nil && !screen.tun && !screen.systemProxy
    }

    var localPortValue: UInt16? { screen.localPort }

    private func performPingNodes(arguments: [String: Any]) async throws {
        guard let slot = arguments["slot"] as? String, ["main", "reserve"].contains(slot),
              let list = screen.serverList(reserve: slot == "reserve") else { throw Failure.invalidInput }
        screen.pingingSlot = slot
        defer { screen.pingingSlot = nil }
        for name in list.names { screen.results[name] = nil }
        publish()
        let results = try await runtime.delays(
            proxies: list.names,
            url: "https://www.gstatic.com/generate_204",
            concurrency: 16
        ) { [weak self] name, delay in
            Task { @MainActor [weak self] in
                guard let self, self.screen.pingingSlot == slot else { return }
                self.screen.results[name] = delay ?? -1
                self.publish()
            }
        }
        try Task.checkCancellation()
        for name in list.names {
            screen.results[name] = (results[name] ?? nil) ?? -1
        }
    }

    func setUIVisible(_ visible: Bool) {
        uiVisible = visible
        if visible {
            refreshWireGuardDomainsCount()
            startTelemetryLoop()
        } else {
            telemetryTask?.cancel()
            telemetryTask = nil
            telemetry.traffic = CoreEngine.Traffic(up: 0, down: 0)
        }
    }

    func pollConnectionsNow() {
        Task { [weak self] in
            guard let self, self.screen.localPort != nil else { return }
            if let list = try? await self.runtime.connections() {
                self.telemetry.connections = list
            }
        }
    }

    private func startTelemetryLoop() {
        telemetryTask?.cancel()
        telemetryTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self, self.uiVisible else { return }
                if self.screen.localPort != nil, !self.hasActiveOperation {
                    if let sample = try? await self.runtime.traffic() {
                        if self.telemetry.traffic != sample {
                            self.telemetry.traffic = sample
                        }
                    }
                    let fastConnections = self.inspectorActive || self.editor == .connections
                    let shouldPollConnections = (fastConnections && tick % 2 == 0) || (self.overviewActive && tick % 6 == 0)
                    if shouldPollConnections {
                        if let list = try? await self.runtime.connections() {
                            self.telemetry.connections = list
                        }
                    }
                } else if self.screen.localPort == nil {
                    if self.telemetry.traffic != CoreEngine.Traffic(up: 0, down: 0) {
                        self.telemetry.traffic = CoreEngine.Traffic(up: 0, down: 0)
                    }
                    if !self.telemetry.connections.isEmpty {
                        self.telemetry.connections = []
                    }
                }
                tick += 1
                do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                catch { return }
            }
        }
    }

    private func startSystemObservers() {
        stopSystemObservers()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let types = Set(path.availableInterfaces.map(\.type))
            let status = path.status
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previousStatus = self.lastPathStatus
                let previousTypes = self.lastPathInterfaces
                self.lastPathStatus = status
                self.lastPathInterfaces = types
                guard previousStatus != nil,
                      status == .satisfied,
                      previousStatus != .satisfied || previousTypes != types else { return }
                self.scheduleNetworkRecovery()
            }
        }
        monitor.start(queue: DispatchQueue(label: "NativeDashboard.networkPath"))
        pathMonitor = monitor

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleNetworkRecovery()
            }
        }
    }

    private func stopSystemObservers() {
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func scheduleNetworkRecovery() {
        guard screen.localPort != nil, desiredRunning, !shuttingDown else { return }
        if recoveryExecutionTask != nil {
            pendingRecoveryAfterCurrent = true
            return
        }
        recoveryDebounceTask?.cancel()
        recoveryDebounceTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.recoveryDebounceTask = nil
            self.startNetworkRecoveryIfNeeded()
        }
    }

    private func startNetworkRecoveryIfNeeded() {
        guard recoveryExecutionTask == nil else {
            pendingRecoveryAfterCurrent = true
            return
        }
        guard screen.localPort != nil, desiredRunning, !shuttingDown, !hasActiveOperation else { return }
        let expectedIntent = userIntentGeneration
        backgroundLockActive = true
        pendingRecoveryAfterCurrent = false
        recoveryExecutionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.backgroundLockActive = false
                self.recoveryExecutionTask = nil
                if self.pendingRecoveryAfterCurrent, !Task.isCancelled, !self.shuttingDown, self.desiredRunning, self.screen.localPort != nil {
                    self.pendingRecoveryAfterCurrent = false
                    self.scheduleNetworkRecovery()
                }
            }
            await self.executeNetworkRecovery(expectedIntent: expectedIntent)
        }
    }

    private func executeNetworkRecovery(expectedIntent: UInt64) async {
        guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent, screen.localPort != nil else { return }
        let alive = await runtime.activePort(checkTunnelRoutes: true) != nil
        guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent, screen.localPort != nil else { return }
        if alive {
            _ = try? await runtime.closeConnections()
            guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else { return }
            if screen.systemProxy, let port = screen.localPort,
               let bypass = await currentWireGuardBypass() {
                updateWireGuardDomainsCount(from: bypass)
                if bypass != proxyBypass {
                    guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else { return }
                    try? await changeSystemProxy(port: port, previousPort: port, exceptions: bypass)
                }
            }
            if !autoFastestSlots.isEmpty {
                var changed = false
                for slot in autoFastestSlots.sorted() {
                    guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else { break }
                    if (try? await evaluateAutoFastest(slot: slot, announce: false)) == true {
                        changed = true
                    }
                }
                if changed { publish() }
            }
        } else {
            await restartRuntime(expectedIntent: expectedIntent)
        }
    }

    private func updateAutoFastestLoop() {
        autoFastestTask?.cancel()
        autoFastestTask = nil
        guard screen.localPort != nil, !autoFastestSlots.isEmpty, desiredRunning, !shuttingDown else { return }
        autoFastestTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 180_000_000_000) } catch { return }
                guard let self, !Task.isCancelled, self.screen.localPort != nil, !self.autoFastestSlots.isEmpty, self.desiredRunning, !self.shuttingDown else { return }
                guard !self.hasActiveOperation, self.pingTask == nil else { continue }
                await self.runWithBackgroundLock {
                    var changed = false
                    for slot in self.autoFastestSlots.sorted() {
                        guard !Task.isCancelled, !self.shuttingDown, self.desiredRunning, self.screen.localPort != nil else { break }
                        if (try? await self.evaluateAutoFastest(slot: slot, announce: false)) == true {
                            changed = true
                        }
                    }
                    if changed { self.publish() }
                }
            }
        }
    }

    @discardableResult
    private func evaluateAutoFastest(slot: String, announce: Bool) async throws -> Bool {
        let isReserve = slot == "reserve"
        guard let list = screen.serverList(reserve: isReserve) else { return false }
        let favoritesInSlot = list.names.filter { favoriteServers.contains(NativeVPNServerList.label($0)) }
        guard !favoritesInSlot.isEmpty else { return false }

        screen.pingingSlot = slot
        defer { screen.pingingSlot = nil }
        if announce { publish() }

        let measured = try await runtime.delays(
            proxies: favoritesInSlot,
            url: "https://www.gstatic.com/generate_204",
            concurrency: 16
        ) { [weak self] name, delay in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.screen.results[name] = delay ?? -1
                if announce { self.publish() }
            }
        }
        try Task.checkCancellation()

        var delays: [String: Int] = [:]
        for name in favoritesInSlot {
            let value = (measured[name] ?? nil) ?? -1
            screen.results[name] = value
            delays[name] = value
        }

        let currentList = screen.serverList(reserve: isReserve) ?? list
        let current = currentList.selected
        let currentIsFavorite = current.map { favoritesInSlot.contains($0) } ?? false
        let currentTimedOut = currentIsFavorite && ((current.flatMap { delays[$0] } ?? -1) <= 0)

        if currentIsFavorite {
            if currentTimedOut {
                let failures = (autoFastestConsecutiveFailures[slot] ?? 0) + 1
                autoFastestConsecutiveFailures[slot] = failures
                if !announce && failures < 2 {
                    return false
                }
            } else {
                autoFastestConsecutiveFailures[slot] = 0
            }
        } else {
            autoFastestConsecutiveFailures[slot] = 0
        }

        if let candidate = NativeVPNServerList.bestFavoriteCandidate(
            favorites: favoritesInSlot,
            current: current,
            delays: delays
        ) {
            guard !Task.isCancelled, autoFastestSlots.contains(slot) else { return false }
            let freshState = try store.load()
            try await select(candidate.name, reserve: isReserve, state: freshState)
            autoFastestConsecutiveFailures[slot] = 0
            if announce {
                menu.message = "Автовыбор: \(NativeVPNServerList.label(candidate.name)) (\(candidate.delay) мс)"
            }
            return true
        }
        if announce {
            if let current, let delay = delays[current], delay > 0 {
                menu.message = "Автовыбор включён · лучший уже выбран (\(NativeVPNServerList.label(current)), \(delay) мс)"
            } else {
                menu.message = "Ни один из избранных серверов не ответил"
            }
        }
        return false
    }

    func refreshConnections(closing id: String? = nil) {
        guard !editorBusy else { return }
        submit(id == nil ? "refreshConnections" : "closeConnection", value: id ?? "")
    }

    func closeAllConnections() {
        guard !editorBusy else { return }
        submit("closeAllConnections", value: "")
    }

    func quickAction(_ action: String, value: Any? = nil, fields: [String: Any] = [:]) {
        menu.send(action, value: value, fields: fields)
    }

    private func submit(_ action: String, value: Any) {
        editorBusy = true
        dispatch("action", arguments: ["action": action, "value": value]) { [weak self] result in
            guard let self else { return }
            self.editorBusy = false
            if let error = result as? NativeMenuFailure { self.menu.message = error.message }
            else { self.publish() }
        }
    }

    private func openNetworkEditor(_ state: NativeProfileState) throws {
        let app = try jsonObject(state.appSettingJSON)
        let legacy = try jsonObject(state.legacyConfigJSON)
        let settings: [String: Any] = ["patchClashConfig": try jsonObject(state.patchClashConfigJSON),
                                      "overrideDns": legacy["overrideDns"] as? Bool ?? false,
                                      "overrideNetworkSettings": app["overrideNetworkSettings"] as? Bool ?? false]
        editorDraft = String(decoding: try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
        editor = .network
    }

    private func saveNetwork(_ raw: String, previous: NativeProfileState) async throws {
        let object = try jsonObject(Data(raw.utf8))
        guard let patch = object["patchClashConfig"] as? [String: Any],
              let overrideDNS = object["overrideDns"] as? Bool,
              let overrideNetwork = object["overrideNetworkSettings"] as? Bool else { throw Failure.invalidInput }
        let oldApp = try jsonObject(previous.appSettingJSON)
        let oldLegacy = try jsonObject(previous.legacyConfigJSON)
        try store.setNetworkSettings(patch: patch, overrideNetworkSettings: overrideNetwork, overrideDNS: overrideDNS)
        do { try await reconfigureIfRunning() }
        catch {
            try store.setNetworkSettings(patch: jsonObject(previous.patchClashConfigJSON), overrideNetworkSettings: oldApp["overrideNetworkSettings"] as? Bool ?? false, overrideDNS: oldLegacy["overrideDns"] as? Bool ?? false)
            throw error
        }
        editor = nil
    }

    private func updateSubscription(address: String, existing: NativeProfileState.Profile?, state: NativeProfileState) async throws {
        let patch = try jsonObject(state.patchClashConfigJSON)
        let result = try await NativeSubscription.downloadDetailed(address, userAgent: patch["global-ua"] as? String, sendDeviceHeaders: state.sendDeviceHeaders)
        if result.hwidNotSupported && !state.sendDeviceHeaders {
            menu.message = "Сервер подписки требует HWID — включите «Отправлять заголовки устройства» в Настройках и обновите профиль"
        } else if result.hwidLimitReached {
            menu.message = "Достигнут лимит устройств на сервере подписки"
        }
        let downloaded = result.data
        let bytes = try NativeXraySubscription.convertIfNeeded(downloaded) ?? downloaded
        try Task.checkCancellation()
        if let existing, let previous = state.profileYAMLURLs[existing.id],
           try Data(contentsOf: previous) == bytes {
            try store.recordSubscriptionUpdate(for: existing.id)
            return
        }
        let staging = directory.appendingPathComponent("download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let candidate = staging.appendingPathComponent("candidate.yaml")
        try bytes.write(to: candidate)
        let parsed: [Data]
        do { parsed = try await runtime.readProfiles(at: [candidate]) }
        catch CoreSessionError.rpcFailed(method: "getConfig", code: _, response: _) {
            if let existing {
                if existing.id == state.reserveSlot.profileId { throw Failure.invalidSubscription("RESERV") }
                if existing.id == state.currentProfileId { throw Failure.invalidSubscription("MAIN") }
            }
            throw Failure.invalidSubscription(nil)
        }
        guard let config = try parsed.first.map(jsonObject),
              !(config["proxies"] as? [Any] ?? []).isEmpty || !(config["proxy-providers"] as? [String: Any] ?? [:]).isEmpty else {
            throw Failure.emptySubscription
        }
        try Task.checkCancellation()
        if let existing {
            let previousCopy = staging.appendingPathComponent("previous.yaml")
            let previous = state.profileYAMLURLs[existing.id]
            if let previous { try FileManager.default.copyItem(at: previous, to: previousCopy) }
            try store.replaceYAML(forProfile: existing.id, from: candidate)
            if state.currentProfileId == existing.id || (state.reserveSlot.enabled && state.reserveSlot.profileId == existing.id) {
                do { try await reconfigureIfRunning() }
                catch {
                    if previous != nil { try store.replaceYAML(forProfile: existing.id, from: previousCopy) }
                    throw error
                }
            }
            try store.recordSubscriptionUpdate(for: existing.id)
        } else {
            let label = URLComponents(string: address)?.host ?? "Подписка"
            _ = try store.importYAML(from: candidate, label: label, subscriptionURL: address)
        }
    }

    private func jsonObject(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidInput }
        return object
    }

    private func applyProfile(resumeProxy: Bool = false, expectedIntent: UInt64? = nil) async throws {
        if let ping = pingTask {
            ping.cancel()
            await ping.value
        }
        let state = try store.load()
        guard let id = state.currentProfileId, let main = state.profileYAMLURLs[id] else { throw Failure.missingProfile }
        let reserve = state.reserveSlot.enabled ? state.reserveSlot.profileId.flatMap { state.profileYAMLURLs[$0] } : nil
        var profileData = try await runtime.readProfiles(at: [main] + (reserve.map { [$0] } ?? []))
        let script = try NativeProfilePlanner.script(in: state)
        if let script {
            guard let executable = Bundle.main.executableURL else { throw Failure.invalidInput }
            profileData = try await ProfileScriptWorker.evaluate(profileData, source: script, executable: executable)
        }
        guard let primary = profileData.first else { throw Failure.missingProfile }
        let prepared = try NativeProfilePlanner.prepare(
            main: primary, reserve: profileData.dropFirst().first, state: state, home: directory, mode: mode,
            zapretAvailable: screen.zapretAvailable, zapretRunning: screen.zapretRunning,
            automatic: screen.automatic, manualRoutes: ["YouTube": "vpn", "Discord": "vpn"].merging(screen.manualRoutes) { _, selected in selected },
            scriptsEvaluated: script != nil, blockAds: screen.blockAds
        )
        try Task.checkCancellation()
        if let expectedIntent {
            guard !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else {
                throw CancellationError()
            }
        } else if shuttingDown {
            throw CancellationError()
        }
        // TUN handles DNS through Mihomo's dns-hijack. Keep macOS service DNS
        // untouched, including when a legacy profile has autoSetSystemDns enabled.
        let activate: (@Sendable (UInt16, UInt16?) async throws -> Void)?
        if screen.systemProxy || resumeProxy {
            activate = { [weak self] next, previous in
                guard let self else { throw CancellationError() }
                try await self.changeSystemProxy(port: next, previousPort: previous)
            }
        } else { activate = nil }
        screen.localPort = try await runtime.replace(configuration: prepared.configuration, selected: prepared.selections, useTunnel: screen.tun,
                                                    importedProviderCache: state.providerCacheDirectory, activate: activate)
        if resumeProxy { screen.systemProxy = true }
        if screen.connectionStartedAt == nil { screen.connectionStartedAt = ProcessInfo.processInfo.systemUptime }
        screen.config = try JSONSerialization.jsonObject(with: prepared.configuration) as? [String: Any] ?? [:]
        screen.proxies = try await runtime.proxies()
        screen.results.removeAll()
        if screen.zapretRunning {
            await syncZapretIfNeeded(state: state, configuration: screen.config)
        }
        updateAutoFastestLoop()
    }

    private func reconfigureIfRunning() async throws {
        if screen.localPort != nil { try await applyProfile() }
    }

    private func changeSystemProxy(port: UInt16?, previousPort: UInt16?, exceptions: [String]? = nil) async throws {
        let bypass: [String]
        if port == nil {
            bypass = WireGuardBypass.local
        } else if let exceptions {
            bypass = exceptions
        } else {
            let detected = await currentWireGuardBypass()
            updateWireGuardDomainsCount(from: detected)
            bypass = detected ?? proxyBypass
        }
        let report = try await network.restore()
        guard report.unavailable.isEmpty, report.changedExternally.isEmpty else {
            screen.systemProxy = false
            throw Failure.networkNeedsReview
        }
        do {
            if let port { try await network.apply(proxy: .init(port: Int(port), bypassDomains: bypass)) }
            proxyBypass = bypass
        } catch {
            let failure = error
            let rollback = try await network.restore()
            if rollback.unavailable.isEmpty, rollback.changedExternally.isEmpty, let previousPort {
                try await network.apply(proxy: .init(port: Int(previousPort), bypassDomains: proxyBypass))
            } else {
                screen.systemProxy = false
            }
            throw failure
        }
    }

    @discardableResult
    private func restoreSystemNetwork() async throws -> Bool {
        guard screen.systemProxy || FileManager.default.fileExists(atPath: recoveryJournal.path) else { return false }
        let report = try await network.restore()
        screen.systemProxy = false
        proxyBypass = WireGuardBypass.local
        // Missing services remain in the journal. All reachable services have been handled.
        return report.unavailable.isEmpty && report.changedExternally.isEmpty
    }

    private func watchOrphanedNetwork() {
        recoveryWatch?.cancel()
        guard !screen.systemProxy, FileManager.default.fileExists(atPath: recoveryJournal.path) else { return }
        recoveryWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                guard let self, !self.screen.systemProxy, !self.shuttingDown else { return }
                guard !self.hasActiveOperation else { continue }
                var resolved = false
                await self.runWithBackgroundLock {
                    do {
                        try await self.restoreSystemNetwork()
                        if !FileManager.default.fileExists(atPath: self.recoveryJournal.path) {
                            self.publish()
                            resolved = true
                        }
                    } catch {
                        // Retry on next tick.
                    }
                }
                if resolved { return }
            }
        }
    }

    private func clearRuntime() {
        autoFastestTask?.cancel()
        autoFastestTask = nil
        autoFastestConsecutiveFailures.removeAll()
        screen.localPort = nil
        screen.connectionStartedAt = nil
        screen.proxies = [:]
        screen.results.removeAll()
        telemetry.traffic = CoreEngine.Traffic(up: 0, down: 0)
        telemetry.connections = []
    }

    private func restartRuntime(expectedIntent: UInt64) async {
        defer { publish() }
        guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else { return }
        let hadProxy = screen.systemProxy
        do {
            let restored = try await restoreSystemNetwork()
            guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else { return }
            await runtime.stop()
            clearRuntime()
            guard !Task.isCancelled, !shuttingDown, desiredRunning, userIntentGeneration == expectedIntent else { return }
            menu.message = "Восстанавливаю VPN…"
            publish()
            try await NativeRuntimeHealth.reconnect {
                guard !Task.isCancelled, !self.shuttingDown, self.desiredRunning, self.userIntentGeneration == expectedIntent else {
                    throw CancellationError()
                }
                try await self.applyProfile(resumeProxy: hadProxy && restored, expectedIntent: expectedIntent)
            }
            menu.message = hadProxy && !restored ? "VPN восстановлен. Проверьте системный прокси." : "VPN восстановлен"
        } catch is CancellationError {
            return
        } catch {
            menu.message = "Не удалось восстановить VPN. \(error.localizedDescription)"
        }
        watchOrphanedNetwork()
    }

    private func watchRuntime() {
        proxyWatch?.cancel()
        proxyWatch = nil
        guard !shuttingDown, desiredRunning else { return }
        proxyWatch = Task { [weak self] in
            var health = NativeRuntimeHealth()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: health.delaySeconds * 1_000_000_000) } catch { return }
                guard let self, self.screen.localPort != nil, self.desiredRunning, !self.shuttingDown else { return }
                guard !self.hasActiveOperation else { continue }
                let watchedPort = self.screen.localPort
                let watchedIntent = self.userIntentGeneration
                let alive = await self.runtime.activePort(checkTunnelRoutes: health.checkRoutes) != nil
                guard !Task.isCancelled, !self.hasActiveOperation, !self.shuttingDown, self.desiredRunning,
                      self.userIntentGeneration == watchedIntent, self.screen.localPort == watchedPort else { continue }
                switch health.record(alive: alive) {
                case .confirm: continue
                case .restart:
                    await self.runWithBackgroundLock {
                        await self.restartRuntime(expectedIntent: watchedIntent)
                    }
                    continue
                case .healthy: break
                }
                // WireGuard may connect or disconnect while the same proxy is listening.
                if self.screen.systemProxy, let bypass = await self.currentWireGuardBypass() {
                    self.updateWireGuardDomainsCount(from: bypass)
                    if bypass != self.proxyBypass {
                        guard !Task.isCancelled, !self.hasActiveOperation, !self.shuttingDown, self.desiredRunning,
                              self.userIntentGeneration == watchedIntent, self.screen.localPort == watchedPort else { continue }
                        await self.runWithBackgroundLock {
                            do {
                                try await self.changeSystemProxy(port: watchedPort, previousPort: watchedPort, exceptions: bypass)
                            } catch {
                                self.menu.message = error.localizedDescription
                                self.watchOrphanedNetwork()
                                self.publish()
                            }
                        }
                        continue
                    }
                }
                if self.refreshDueSubscription(at: Date()) { continue }
                let prev = self.screen.zapretRunning
                if await self.refreshZapret(), !Task.isCancelled, !self.hasActiveOperation, !self.shuttingDown,
                   self.desiredRunning, self.userIntentGeneration == watchedIntent, prev != self.screen.zapretRunning {
                    await self.runWithBackgroundLock {
                        if !self.screen.zapretRunning {
                            for service in ["YouTube", "Discord"] { self.screen.manualRoutes[service] = "vpn" }
                        }
                        do { try await self.applyProfile(expectedIntent: watchedIntent) }
                        catch { self.menu.message = error.localizedDescription }
                        self.publish()
                    }
                }
            }
        }
    }

    // Only the live runtime calls this, after checking the tunnel and the operation lock.
    private func refreshDueSubscription(at now: Date) -> Bool {
        guard let id = subscriptionDeadlines.first(where: { id, date in
            date <= now && (retryAfter[id] ?? .distantPast) <= now
        })?.key else { return false }
        retryAfter[id] = now.addingTimeInterval(15 * 60)
        menu.send("updateProfile", value: id) { [weak self] saved in
            if saved { self?.retryAfter[id] = nil }
        }
        return true
    }

    @discardableResult
    private func refreshZapret() async -> Bool {
        let previous = screen.zapretRunning
        let current: NativeZapretControl.Status?
        do { current = try await zapret.readStatus() }
        catch { return false }
        guard let status = current else {
            screen.zapretAvailable = false
            screen.zapretRunning = false
            screen.strategies = []
            return previous
        }
        screen.zapretAvailable = true
        screen.zapretRunning = status.state == "running" && status.error.isEmpty
        screen.strategy = status.settings?.strategy ?? ""
        screen.ipset = status.settings?.ipset ?? "none"
        if screen.strategies.isEmpty, !screen.strategy.isEmpty {
            let catalog = URL(fileURLWithPath: "/Library/Application Support/ZapretMac/strategies.tsv")
            let values = (try? FileHandle(forReadingFrom: catalog)).flatMap { try? $0.read(upToCount: 65_536) } ?? Data()
            screen.strategies = String(decoding: values, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
                let columns = line.split(separator: "\t")
                guard columns.count == 2, !columns[0].isEmpty else { return nil }
                return ["id": String(columns[0]), "name": String(columns[1])]
            }
        }
        if !screen.strategy.isEmpty, !screen.strategies.contains(where: { $0["id"] == screen.strategy }) {
            screen.strategies.append(["id": screen.strategy, "name": screen.strategy])
        }
        return previous != screen.zapretRunning
    }

    private func updateZapret(_ action: String, value: Any?, state: NativeProfileState) async throws {
        guard let existing = (try await zapret.readStatus())?.settings else { throw Failure.noSystemIntegration }
        let enabled = action == "zapret" ? value as? Bool ?? false : existing.enabled
        let strategy = action == "strategy" ? value as? String ?? existing.strategy : existing.strategy
        let ipset = action == "ipset" ? value as? String ?? existing.ipset : existing.ipset
        let settings = try await buildZapretSettings(
            existing: existing,
            enabled: enabled,
            strategy: strategy,
            ipset: ipset,
            state: state,
            configuration: screen.config
        )
        try await zapret.apply(settings)
        _ = await refreshZapret()
        try await reconfigureIfRunning()
    }

    private func buildZapretSettings(
        existing: NativeZapretControl.Settings,
        enabled: Bool,
        strategy: String,
        ipset: String,
        state: NativeProfileState,
        configuration: [String: Any]
    ) async throws -> NativeZapretControl.Settings {
        let sites = state.siteRules.map { ["domain": $0.domain, "route": $0.route] }
        let routed = try NativeRouting.controllerSettings(
            siteRules: sites,
            dependencies: jsonObject(state.siteDependenciesJSON),
            reserveEnabled: state.reserveSlot.enabled
        )
        let proxyHosts = NativeRouting.proxyServers(from: configuration)
        let vpnServers = await Task.detached {
            NativeZapretControl.resolveVPNServerIPs(hosts: proxyHosts, preserving: existing.vpnServers)
        }.value
        return NativeZapretControl.Settings(
            enabled: enabled,
            strategy: strategy,
            ipset: ipset,
            sites: try JSONDecoder().decode([NativeZapretControl.Settings.Site].self, from: JSONSerialization.data(withJSONObject: routed["sites"] ?? [])),
            customHosts: routed["customHosts"] as? [String] ?? [],
            udpBypassPorts: try JSONDecoder().decode([NativeZapretControl.Settings.PortRange].self, from: JSONSerialization.data(withJSONObject: routed["udpBypassPorts"] ?? [])),
            vpnServers: vpnServers
        )
    }

    private func syncZapretIfNeeded(state: NativeProfileState, configuration: [String: Any]) async {
        guard let existing = (try? await zapret.readStatus())?.settings, existing.enabled else { return }
        guard let updated = try? await buildZapretSettings(
            existing: existing,
            enabled: existing.enabled,
            strategy: existing.strategy,
            ipset: existing.ipset,
            state: state,
            configuration: configuration
        ), updated != existing else { return }
        try? await zapret.apply(updated)
        _ = await refreshZapret()
    }

    private static func systemNetwork(_ directory: URL) -> NativeSystemNetwork {
        let file = directory.appendingPathComponent("network-recovery.json")
        return NativeSystemNetwork(executor: NativeSystemNetwork.SystemConfigurationExecutor(createAuthorization: true), recovery: .init(
            load: {
                do { return try Data(contentsOf: file) }
                catch CocoaError.fileReadNoSuchFile { return nil }
            },
            save: { data in
                if let data {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try data.write(to: file, options: .atomic)
                } else if FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
            }
        ))
    }

    private func select(_ proxy: String, reserve: Bool, state: NativeProfileState) async throws {
        guard let list = screen.serverList(reserve: reserve), let group = list.selector,
              list.names.contains(proxy) else { throw Failure.invalidInput }
        try await runtime.select(proxy: proxy, in: group)
        let app = (try? jsonObject(state.appSettingJSON)) ?? [:]
        if app["closeConnections"] as? Bool ?? true {
            _ = try? await runtime.closeConnections()
        }
        if reserve, let id = state.reserveSlot.profileId {
            var selections = state.reserveSlot.selectedMap
            selections[NativeVPNServerList.label(group)] = NativeVPNServerList.label(proxy)
            try store.setReserveSelectedMap(selections, forProfile: id)
        } else if let profile = state.mainProfile {
            var selections = profile.selectedMap
            selections[group] = proxy
            try store.setSelectedMap(selections, forProfile: profile.id)
        }
        screen.proxies = try await runtime.proxies()
    }

    private func copyInstalled() async throws {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let appID = "io.github.zelebo.customvpn"
        let plist = library.appendingPathComponent("Preferences/\(appID).plist")
        let profiles = library.appendingPathComponent("Application Support/\(appID)/profiles", isDirectory: true)
        let rules = library.appendingPathComponent("Application Support/CustomVPN", isDirectory: true)
        guard FileManager.default.fileExists(atPath: plist.path), FileManager.default.fileExists(atPath: profiles.path) else {
            throw Failure.missingInstalledData
        }
        let rulesCopy = FileManager.default.fileExists(atPath: rules.path) ? rules : nil
        try await replaceLibrary { candidate in
            try candidate.migrate(preferencesCopy: plist, profileDirectory: profiles, rulesDirectory: rulesCopy)
        }
        menu.message = "Профили и правила скопированы"
    }

    private func migrate() async throws {
        guard let plist = await choose(types: [.propertyList], prompt: "Выберите копию plist настроек"),
              let profiles = await choose(directory: true, prompt: "Выберите копию каталога profiles") else { return }
        let rules = await choose(directory: true, prompt: "Выберите копию каталога правил или нажмите Отмена")
        try await replaceLibrary { candidate in
            try candidate.migrate(preferencesCopy: plist, profileDirectory: profiles, rulesDirectory: rules)
        }
    }

    private static let encryptedBackup = UTType(filenameExtension: "cvpn") ?? .data

    private func withModalPanel<T>(_ body: () -> T) -> T {
        modalPanelDepth += 1
        if modalPanelDepth == 1 { onModalPanelStateChange?(true) }
        defer {
            modalPanelDepth = max(0, modalPanelDepth - 1)
            if modalPanelDepth == 0 { onModalPanelStateChange?(false) }
        }
        return body()
    }

    private func withModalPanel<T>(_ body: () async throws -> T) async rethrows -> T {
        modalPanelDepth += 1
        if modalPanelDepth == 1 { onModalPanelStateChange?(true) }
        defer {
            modalPanelDepth = max(0, modalPanelDepth - 1)
            if modalPanelDepth == 0 { onModalPanelStateChange?(false) }
        }
        return try await body()
    }

    private func backupPassword(creating: Bool) -> String? {
        withModalPanel {
            let alert = NSAlert()
            alert.messageText = creating ? "Зашифровать резервную копию" : "Открыть резервную копию"
            let minimum = NativeProfileTransfer.minimumPasswordLength
            let hint = creating
                ? "Минимум \(minimum) символов. Сохраните пароль отдельно. Без него восстановить копию не получится."
                : "Введите пароль, который вы задали при создании копии."
            alert.informativeText = hint
            alert.addButton(withTitle: creating ? "Зашифровать" : "Открыть")
            alert.addButton(withTitle: "Отмена")
            let password = NSSecureTextField()
            let confirmation = NSSecureTextField()
            password.placeholderString = "Пароль резервной копии"
            confirmation.placeholderString = "Повторите пароль"
            let fields = NSStackView(views: creating ? [password, confirmation] : [password])
            fields.orientation = .vertical
            fields.alignment = .leading
            for field in fields.arrangedSubviews { field.widthAnchor.constraint(equalToConstant: 300).isActive = true }
            fields.setFrameSize(fields.fittingSize)
            alert.accessoryView = fields
            alert.window.initialFirstResponder = password
            NSApp.activate(ignoringOtherApps: true)
            while alert.runModal() == .alertFirstButtonReturn {
                let value = password.stringValue
                if creating && (value.count < minimum || value.allSatisfy(\.isWhitespace)) {
                    alert.informativeText = hint
                } else if creating && confirmation.stringValue != value {
                    alert.informativeText = "Пароли не совпадают. Повторите ввод."
                    confirmation.stringValue = ""
                } else if !value.isEmpty { return value }
            }
            return nil
        }
    }

    private func confirmLegacyBackup() -> Bool {
        withModalPanel {
            let alert = NSAlert()
            alert.messageText = "Восстановить старую копию без шифрования?"
            alert.informativeText = "Подлинность ZIP проверить нельзя. Продолжайте, только если доверяете источнику файла."
            alert.addButton(withTitle: "Отмена")
            alert.addButton(withTitle: "Восстановить")
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertSecondButtonReturn
        }
    }

    private func export(_ state: NativeProfileState) async throws {
        let destination: URL? = await withModalPanel {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [Self.encryptedBackup]
            panel.nameFieldStringValue = "CustomVPN.cvpn"
            NSApp.activate(ignoringOtherApps: true)
            return await withCheckedContinuation { continuation in
                panel.begin { outcome in continuation.resume(returning: outcome == .OK ? panel.url : nil) }
            }
        }
        guard let destination, let password = backupPassword(creating: true) else { return }
        let scratch = directory.appendingPathComponent("transfer")
        try await Task.detached {
            let data = try NativeProfileTransfer.export(state: state, scratch: scratch, password: password)
            try NativeProfileTransfer.write(data, to: destination)
        }.value
        menu.message = "Резервная копия сохранена"
    }

    private func restore() async throws {
        guard let archive = await choose(types: [Self.encryptedBackup, .zip], prompt: "Выберите резервную копию CustomVPN") else { return }
        let encrypted = try NativeProfileTransfer.requiresPassword(at: archive)
        let password = encrypted ? backupPassword(creating: false) : nil
        guard encrypted ? password != nil : confirmLegacyBackup() else { return }
        let scratch = directory.appendingPathComponent("transfer")
        try await replaceLibrary { candidate in
            try NativeProfileTransfer.restoreNewStore(from: archive, store: candidate, scratch: scratch, password: password)
        }
        menu.message = "Копия восстановлена. Предыдущий каталог профилей сохранён"
    }

    private func updateWebDAV(_ configuration: NativeWebDAV, action: String, state: NativeProfileState) async throws {
        try configuration.validate()
        let scratch = directory.appendingPathComponent("transfer")
        switch action {
        case "saveWebDAV":
            try store.setWebDAV(configuration)
        case "uploadWebDAV":
            guard let password = backupPassword(creating: true) else { return }
            let archive = try await Task.detached {
                try NativeProfileTransfer.export(state: state, scratch: scratch, password: password)
            }.value
            try await configuration.save(archive)
            try store.setWebDAV(configuration)
            menu.message = "Копия сохранена на WebDAV"
        case "restoreWebDAV":
            let archive = try await configuration.load()
            let encrypted = NativeProfileTransfer.requiresPassword(for: archive)
            let password = encrypted ? backupPassword(creating: false) : nil
            guard encrypted ? password != nil : confirmLegacyBackup() else { return }
            try await replaceLibrary { candidate in
                try NativeProfileTransfer.restoreNewStore(from: archive, store: candidate, scratch: scratch, password: password)
                try candidate.setWebDAV(configuration)
            }
            menu.message = "Копия WebDAV восстановлена. Предыдущий каталог профилей сохранён"
        default: throw Failure.invalidInput
        }
        editor = nil
    }

    private func replaceLibrary(_ importLibrary: @escaping @Sendable (NativeProfileStore) throws -> Void) async throws {
        let identifier = UUID()
        let libraryDirectory = directory.appendingPathComponent("libraries/\(identifier.uuidString)")
        let candidate = NativeProfileStore(directory: libraryDirectory)
        let previous = store
        do {
            try await Task.detached { try importLibrary(candidate) }.value
            store = candidate
            try await reconfigureIfRunning()
            preferences.set(identifier.uuidString, forKey: "profileLibrary")
        } catch {
            store = previous
            try? FileManager.default.removeItem(at: libraryDirectory)
            throw error
        }
    }

    private func choose(types: [UTType] = [], directory: Bool = false, prompt: String = "Выберите локальный профиль") async -> URL? {
        await withModalPanel {
            let panel = NSOpenPanel()
            panel.message = prompt
            panel.allowedContentTypes = types
            panel.canChooseDirectories = directory
            panel.canChooseFiles = !directory
            NSApp.activate(ignoringOtherApps: true)
            return await withCheckedContinuation { continuation in
                panel.begin { outcome in continuation.resume(returning: outcome == .OK ? panel.url : nil) }
            }
        }
    }

    private func appName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(","), !name.contains(where: \.isNewline),
              !name.filter({ !"*?".contains($0) }).isEmpty else { throw Failure.invalidInput }
        return name.hasPrefix("~/") ? NSHomeDirectory() + name.dropFirst() : name
    }

    private func appCatalog(processes: Bool) -> [[String: Any]] {
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> [String: Any]? in
            guard let url = processes ? app.executableURL : app.bundleURL else { return nil }
            return ["path": url.path, "name": app.localizedName ?? url.lastPathComponent, "network": false]
        }
        return running
    }

    private func refreshProfiles(_ state: NativeProfileState) {
        let legacy = (try? jsonObject(state.legacyConfigJSON)) ?? [:]
        let theme = legacy["themeProps"] as? [String: Any]
        screen.appearance = preferences.string(forKey: "appearance") ?? theme?["themeMode"] as? String ?? "system"
        screen.accent = preferences.object(forKey: "accent") as? UInt32 ?? (theme == nil ? 0xff03a9f4 : theme?["primaryColor"] as? UInt32)
        let oldProfiles = legacy["profiles"] as? [[String: Any]] ?? []
        subscriptionDeadlines.removeAll()
        screen.profiles = state.profiles.map { profile in
            let source = oldProfiles.first { $0["id"] as? String == profile.id } ?? [:]
            let updated = state.subscriptionUpdates[profile.id] ?? NativeMenuProjection.lastUpdate(in: source)
            let active = state.currentProfileId == profile.id || (state.reserveSlot.enabled && state.reserveSlot.profileId == profile.id)
            if active, !profile.url.isEmpty, source["autoUpdate"] as? Bool != false {
                subscriptionDeadlines[profile.id] = (updated ?? .distantPast).addingTimeInterval(2 * 60 * 60)
            }
            return NativeMenuProjection.profileCard(id: profile.id, label: profile.label, source: source, updated: updated)
        }
        screen.currentProfile = state.currentProfileId
        screen.reserveProfile = state.reserveSlot.profileId
        screen.reserveEnabled = state.reserveSlot.enabled
        screen.siteRules = state.siteRules.map { ["domain": $0.domain, "route": $0.route, "enabled": $0.enabled] }
        screen.appRules = state.appRules.map { ["app": $0.app, "route": $0.route, "enabled": $0.enabled] }
        screen.onlyListed = state.appRulesOnlyListed
        let app = (try? jsonObject(state.appSettingJSON)) ?? [:]
        let patch = (try? jsonObject(state.patchClashConfigJSON)) ?? [:]
        networkFlags = [
            "ipv6": patch["ipv6"] as? Bool ?? true,
            "overrideDNS": state.overrideDNS,
            "overrideProviderSettings": state.overrideNetworkSettings,
            "closeConnections": app["closeConnections"] as? Bool ?? true,
        ]
        refreshWireGuardDomainsCount()
        screen.application["sendDeviceHeaders"] = state.sendDeviceHeaders
        screen.application["overrideProviderSettings"] = state.overrideNetworkSettings
        screen.application["closeConnections"] = app["closeConnections"] as? Bool ?? true
    }

    private func currentWireGuardBypass() async -> [String]? {
        await Task.detached(priority: .utility) {
            WireGuardBypass.current()
        }.value
    }

    private func updateWireGuardDomainsCount(from bypass: [String]?) {
        let count = max(0, (bypass ?? WireGuardBypass.local).count - WireGuardBypass.local.count)
        if telemetry.wireGuardDomainsCount != count {
            telemetry.wireGuardDomainsCount = count
        }
    }

    private func refreshWireGuardDomainsCount() {
        wireGuardCountTask?.cancel()
        wireGuardCountTask = Task { [weak self] in
            let bypass = await Task.detached(priority: .utility) {
                WireGuardBypass.current()
            }.value
            guard let self, !Task.isCancelled else { return }
            self.updateWireGuardDomainsCount(from: bypass)
        }
    }

    private func snapshot() -> [String: Any] { screen.revision += 1; return screen.snapshot() }
    private func publish() { try? menu.receive(snapshot()) }

    private enum Failure: LocalizedError {
        case invalidSubscription(String?)
        case invalidInput, missingProfile, missingSubscription, emptySubscription, missingListener, networkNeedsReview, missingInstalledData, noSystemIntegration
        case loginRequiresVentura, loginRequiresApproval
        var errorDescription: String? {
            switch self {
            case .invalidSubscription(let slot):
                if let slot { return "Не удалось прочитать подписку \(slot). Сохранён прежний профиль." }
                return "Не удалось прочитать подписку. Проверьте формат профиля."
            case .invalidInput: return "Проверьте параметры действия"
            case .missingProfile: return "Сначала выберите локальный профиль MAIN"
            case .missingSubscription: return "Этот профиль не связан с подпиской"
            case .emptySubscription: return "Подписка не содержит VPN-выходов"
            case .missingListener: return "Сначала запустите локальный прокси"
            case .networkNeedsReview: return "Сетевые настройки изменились вне CustomVPN. Проверьте текущий сетевой сервис"
            case .missingInstalledData: return "Не удалось найти настройки установленного CustomVPN"
            case .noSystemIntegration: return "Действие недоступно в изолированной сборке"
            case .loginRequiresVentura: return "Для запуска при входе нужна macOS 13 или новее"
            case .loginRequiresApproval: return "Разрешите CustomVPN Native Dev в системных настройках объектов входа"
            }
        }
    }
}
