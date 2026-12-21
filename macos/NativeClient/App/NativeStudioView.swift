import AppKit
import NativeCore
import SwiftUI

struct NativeStudioView: View {
    enum Tab: String, CaseIterable {
        case overview = "home"
        case servers = "vpn"
        case rules = "routes"
        case inspector = "inspector"

        var title: String {
            switch self {
            case .overview: return "Обзор"
            case .servers: return "Серверы"
            case .rules: return "Правила"
            case .inspector: return "Поток"
            }
        }

        var icon: String {
            switch self {
            case .overview: return "square.grid.2x2"
            case .servers: return "server.rack"
            case .rules: return "arrow.triangle.branch"
            case .inspector: return "waveform.path.ecg"
            }
        }
    }

    enum Overlay: Equatable {
        case settings
        case profiles
        case allRules
        case appPicker
        case siteEditor(previous: String?)
        case appEditor(previous: String?)
    }

    enum RulesSubtab: String, CaseIterable {
        case sites = "Сайты"
        case apps = "Приложения"
        case services = "Сервисы"
    }

    enum InspectorFilter: String, CaseIterable {
        case all = "Все"
        case vpn = "VPN"
        case direct = "DIRECT"
    }

    @ObservedObject var dashboard: NativeDashboard
    @ObservedObject var model: NativeMenuModel
    var onDetach: (() -> Void)?
    var isDetached: Bool = false

    @State private var selectedTab: Tab = .overview
    @State private var didSyncInitialTab = false
    @State private var overlay: Overlay?
    @State private var selectedSlot: String = "main"
    @State private var serverQuery = ""
    @State private var sortServersByDelay = false
    @State private var hideUnavailableServers = false
    @State private var rulesSubtab: RulesSubtab = .sites
    @State private var rulesQuery = ""
    @State private var ruleTestQuery = ""
    @State private var runtimeRulesQuery = ""
    @State private var inspectorQuery = ""
    @State private var inspectorFilter: InspectorFilter = .all
    @State private var draftName = ""
    @State private var draftRoute = "vpn"
    @State private var editorText = ""
    @State private var editProfileName = ""
    @State private var editProfileURL = ""
    @State private var webDAV = NativeWebDAV()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    private enum DS {
        static let cardRadius: CGFloat = 12
        static let controlRadius: CGFloat = 9
        static let toolRadius: CGFloat = 8
        static let toolHeight: CGFloat = 28
        static let actionHeight: CGFloat = 38
        static let segmentHeight: CGFloat = 34
        static let cardPadding: CGFloat = 12
    }

    private var accent: Color { MenuPalette.color(model.state?.accent) }

    init(dashboard: NativeDashboard, isDetached: Bool = false, onDetach: (() -> Void)? = nil) {
        self.dashboard = dashboard
        self.model = dashboard.menu
        self.isDetached = isDetached
        self.onDetach = onDetach
    }

    var body: some View {
        VStack(spacing: 0) {
            if let state = model.state, state.initialized {
                if let editor = dashboard.editor {
                    editorChrome(editor, state: state)
                } else if let overlay {
                    overlayChrome(overlay, state: state)
                } else {
                    headerBar(state)
                    tabBar(state)
                    Divider().opacity(0.45)
                    tabContent(state)
                }
            } else {
                Spacer()
                ProgressView()
                Text("Запуск CustomVPN…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.top, 10)
                Spacer()
            }
            if let message = model.message {
                toastBanner(message)
            }
        }
        .frame(
            minWidth: MenuController.menuSize.width,
            idealWidth: MenuController.menuSize.width,
            maxWidth: isDetached ? .infinity : MenuController.menuSize.width,
            minHeight: isDetached ? 540 : MenuController.menuSize.height,
            idealHeight: MenuController.menuSize.height,
            maxHeight: isDetached ? .infinity : MenuController.menuSize.height
        )
        .font(.system(size: 13))
        .tint(accent)
        .background(backgroundSurface)
        .preferredColorScheme(
            model.state?.appearance == "dark" ? .dark :
            model.state?.appearance == "light" ? .light : nil
        )
        .onAppear {
            syncInitialTab()
            syncEditorState(dashboard.editor)
            syncTelemetrySurface()
        }
        .onChange(of: selectedTab) { _ in
            syncTelemetrySurface()
        }
        .onChange(of: rulesSubtab) { _ in
            rulesQuery = ""
        }
        .onChange(of: dashboard.editor) { editor in
            syncEditorState(editor)
            if editor == .connections { dashboard.pollConnectionsNow() }
        }
        .onChange(of: model.state?.page) { page in
            guard let page else { return }
            didSyncInitialTab = true
            switch page {
            case "home": selectedTab = .overview
            case "vpn": selectedTab = .servers
            case "routes": selectedTab = .rules
            case "inspector": selectedTab = .inspector
            case "settings": overlay = .settings
            default: break
            }
        }
    }

    @ViewBuilder
    private var backgroundSurface: some View {
        if reduceTransparency {
            MenuPalette.adaptive(0xf3f5f8, 0x1e2024)
        } else {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                MenuPalette.adaptive(0xf4f6f9, 0x1a1c20).opacity(0.65)
            }
        }
    }

    private func syncInitialTab() {
        guard !didSyncInitialTab, let page = model.state?.page else { return }
        didSyncInitialTab = true
        switch page {
        case "vpn": selectedTab = .servers
        case "routes": selectedTab = .rules
        case "inspector": selectedTab = .inspector
        case "settings": overlay = .settings
        default: selectedTab = .overview
        }
    }

    private func syncEditorState(_ editor: NativeDashboard.Editor?) {
        editorText = dashboard.editorDraft
        editProfileName = dashboard.editingProfileName
        editProfileURL = dashboard.editingProfileURL
        webDAV = editor == .webDAV ? dashboard.webDAVDraft : NativeWebDAV()
    }

    private func syncTelemetrySurface() {
        dashboard.inspectorActive = (selectedTab == .inspector)
        dashboard.overviewActive = (selectedTab == .overview)
        if selectedTab == .inspector || dashboard.editor == .connections {
            dashboard.pollConnectionsNow()
        }
    }

    fileprivate static func safeSymbol(_ primary: String, fallback: String) -> String {
        NSImage(systemSymbolName: primary, accessibilityDescription: nil) != nil ? primary : fallback
    }

    // MARK: - Top Header & Tab Bar

    private func headerBar(_ s: NativeMenuState) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor(s).opacity(0.18))
                    .frame(width: 30, height: 30)
                Circle()
                    .fill(statusColor(s))
                    .frame(width: 9, height: 9)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(headerTitle(s))
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    if s.vpnRunning {
                        Text(modeShortLabel(s.mode))
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(accent)
                    }
                }
                HeaderSubtitleView(
                    telemetry: dashboard.telemetry,
                    vpnRunning: s.vpnRunning,
                    connectionStartedAt: s.connectionStartedAt,
                    profileName: s.currentProfile?.name
                )
            }

            Spacer(minLength: 4)

            if !isDetached, let onDetach {
                headerIconButton(
                    Self.safeSymbol("macwindow.on.rectangle", fallback: "macwindow"),
                    help: "Открыть в отдельном окне",
                    action: onDetach
                )
            }
            headerIconButton("gearshape", help: "Настройки") { overlay = .settings }

            Toggle("VPN", isOn: Binding(
                get: { s.vpnRunning },
                set: { model.send("vpn", value: $0) }
            ))
            .labelsHidden()
            .toggleStyle(AccentSwitchStyle(accent: accent, large: true))
            .disabled(s.vpnBusy || s.currentProfile == nil || model.busy.contains("vpn"))
            .accessibilityLabel("VPN")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private func statusColor(_ s: NativeMenuState) -> Color {
        if s.vpnBusy { return .orange }
        if s.vpnRunning && dashboard.vpnHasNoTransport { return .orange }
        return s.vpnRunning ? Color(nsColor: .systemGreen) : .secondary.opacity(0.55)
    }

    private func headerTitle(_ s: NativeMenuState) -> String {
        if s.vpnBusy && !s.nodeBusy { return "Применяю…" }
        if !s.vpnRunning { return "CustomVPN" }
        if let active = s.currentServer?.label ?? s.currentServer?.name {
            return active.replacingOccurrences(of: "RESERV / ", with: "")
        }
        return s.currentProfile?.name ?? "CustomVPN"
    }

    private func tabBar(_ s: NativeMenuState) -> some View {
        HStack(spacing: 3) {
            ForEach(Array(Tab.allCases.enumerated()), id: \.element) { index, tab in
                let active = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                        Text(tab.title)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                        if tab == .inspector {
                            InspectorBadgeView(telemetry: dashboard.telemetry, active: active, accent: accent)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: DS.toolHeight)
                    .contentShape(Rectangle())
                    .foregroundStyle(active ? accent : .secondary)
                    .background(active ? accent.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .option)
            }
        }
        .padding(3)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.controlRadius + 2))
        .overlay { RoundedRectangle(cornerRadius: DS.controlRadius + 2).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1) }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private func tabContent(_ s: NativeMenuState) -> some View {
        switch selectedTab {
        case .overview:
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    overviewTab(s)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        case .servers:
            serversTab(s)
        case .rules:
            rulesTab(s)
        case .inspector:
            inspectorTab(s)
        }
    }

    // MARK: - Tab 1: Overview

    @ViewBuilder
    private func overviewTab(_ s: NativeMenuState) -> some View {
        if dashboard.vpnHasNoTransport {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Нет активного транспорта")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("Включите TUN или System Proxy, иначе трафик идёт мимо VPN.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                primaryButton("Вкл. TUN") { model.send("tun", value: true) }
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.cardRadius))
            .overlay { RoundedRectangle(cornerRadius: DS.cardRadius).strokeBorder(Color.orange.opacity(0.35), lineWidth: 1) }
        }

        // Mode bubbles: 3 equal cards aligned 1:1 above TUN / Proxy / Zapret
        HStack(spacing: 8) {
            modeBubble("По правилам", icon: "arrow.triangle.branch", id: "rule", current: s.mode)
            modeBubble("Весь трафик", icon: "globe", id: "global", current: s.mode)
            modeBubble("Напрямую", icon: "arrow.right", id: "direct", current: s.mode)
        }
        .disabled(model.busy.contains("mode"))

        // Transport chips row (same 3-column grid)
        HStack(spacing: 8) {
            transportChip(
                title: "TUN",
                subtitle: s.tun ? "Системный" : "Выкл",
                icon: "network",
                tint: accent,
                active: s.tun,
                disabled: model.busy.contains("tun")
            ) { model.send("tun", value: !s.tun) }

            transportChip(
                title: "Proxy",
                subtitle: s.systemProxy ? "Системный" : "Выкл",
                icon: "arrow.left.arrow.right",
                tint: accent,
                active: s.systemProxy,
                disabled: !s.vpnRunning || model.busy.contains("systemProxy")
            ) { model.send("systemProxy", value: !s.systemProxy) }

            transportChip(
                title: "Zapret",
                subtitle: !s.zapretAvailable ? "Нет" : s.zapretRunning ? "Активен" : "Выкл",
                icon: Self.safeSymbol("shield.lefthalf.filled", fallback: "shield"),
                tint: accent,
                active: s.zapretRunning,
                disabled: !s.zapretAvailable || s.zapretBusy
            ) { model.send("zapret", value: !s.zapretRunning) }
        }

        // VPN Slots (MAIN + RESERV)
        if s.profiles.isEmpty {
            emptyProfilesCard(s)
        } else {
            let slots = s.vpnSlots ?? [
                MenuVpnSlot(id: "main", name: "MAIN", enabled: s.vpnRunning, profileId: s.currentProfileId, server: s.currentServer?.name, groups: s.groups)
            ]
            ForEach(slots) { slot in
                slotOverviewCard(s, slot: slot)
            }
        }

        // Live connections & services summary (above utility buttons)
        OverviewStatusFooterView(
            telemetry: dashboard.telemetry,
            vpnRunning: s.vpnRunning,
            localPort: dashboard.localPortValue,
            routes: s.routes,
            accent: accent,
            surfaceCard: surfaceCard,
            onOpenInspector: { selectedTab = .inspector },
            onOpenServices: {
                rulesSubtab = .services
                selectedTab = .rules
            }
        )

        // Utility / debug actions at the bottom of the overview screen
        HStack(spacing: 8) {
            quickActionButton("Терминал", icon: Self.safeSymbol("terminal", fallback: "chevron.right.square"), disabled: !s.vpnRunning) {
                dashboard.copyTerminalProxy()
            }
            quickActionButton("Сбросить", icon: "bolt.slash", disabled: !s.vpnRunning || dashboard.editorBusy) {
                dashboard.closeAllConnections()
            }
            quickActionButton("Профили", icon: "tray.full") {
                overlay = .profiles
            }
        }
    }

    private func modeBubble(_ title: String, icon: String, id: String, current: String) -> some View {
        let active = current == id
        return Button {
            if !active { model.send("mode", value: id) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? accent : .secondary)
                Text(title)
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? accent : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 33)
            .background(active ? accent.opacity(0.14) : surfaceCard, in: RoundedRectangle(cornerRadius: DS.controlRadius + 1))
            .overlay {
                RoundedRectangle(cornerRadius: DS.controlRadius + 1)
                    .strokeBorder(active ? accent.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func transportChip(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        active: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(active ? tint : .secondary)
                    Spacer(minLength: 0)
                    Circle()
                        .fill(active ? tint : Color.secondary.opacity(0.3))
                        .frame(width: 6.5, height: 6.5)
                }
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(active ? tint.opacity(0.9) : .secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? tint.opacity(0.13) : surfaceCard, in: RoundedRectangle(cornerRadius: DS.cardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: DS.cardRadius)
                    .strokeBorder(active ? tint.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    private func slotOverviewCard(_ s: NativeMenuState, slot: MenuVpnSlot) -> some View {
        let isReserve = slot.id == "reserve"
        let badgeColor: Color = isReserve ? Color(nsColor: .systemPurple) : accent
        let profile = s.profiles.first { $0.id == slot.profileId }
        let selectedNode = slot.groups.flatMap(\.servers).first { $0.selected }
        let serverLabel = (selectedNode?.label ?? slot.server)?.replacingOccurrences(of: "RESERV / ", with: "")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(slot.name)
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(badgeColor)

                if dashboard.autoFastestSlots.contains(slot.id) {
                    Label("Авто", systemImage: "bolt.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(accent)
                        .help("Автовыбор лучшего из избранных (★) каждые 3 мин")
                }

                Menu {
                    ForEach(s.profiles) { item in
                        Button {
                            model.send(isReserve ? "reserveProfile" : "profile", value: item.id)
                        } label: {
                            if item.id == slot.profileId { Label(item.name, systemImage: "checkmark") }
                            else { Text(item.name) }
                        }
                    }
                    Divider()
                    Button("Добавить профиль…") { model.send("addProfile") }
                    Button("Управление профилями…") { overlay = .profiles }
                } label: {
                    Text(profile?.name ?? "Выберите профиль")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                if let profile {
                    compactIcon("arrow.clockwise", help: "Обновить подписку", disabled: profile.updating) {
                        model.send("updateProfile", value: profile.id)
                    }
                }
                if isReserve {
                    Toggle("Резерв", isOn: Binding(
                        get: { slot.enabled },
                        set: { model.send("reserveEnabled", value: $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(AccentSwitchStyle(accent: Color(nsColor: .systemPurple)))
                    .disabled(s.vpnBusy || s.rulesBusy || slot.profileId == nil)
                }
            }

            if !isReserve || slot.enabled {
                Button {
                    selectedSlot = slot.id
                    selectedTab = .servers
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "globe")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(serverLabel ?? "Выбрать сервер")
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let delay = selectedNode?.delay, delay != 0 {
                            delayPill(delay)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: DS.controlRadius))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Text("Резервный слот выключен")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let profile, (profile.usage != nil || profile.updated != nil) {
                profileUsageCompact(profile)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        }
    }

    private func profileUsageCompact(_ p: MenuProfile) -> some View {
        VStack(spacing: 4) {
            if let fraction = p.fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.09))
                        Capsule().fill(accent).frame(width: geo.size.width * min(1, max(0, fraction)))
                    }
                }
                .frame(height: 3.5)
            }
            HStack {
                if let usage = p.usage {
                    Text(usage).monospacedDigit()
                } else {
                    Text(p.expires)
                }
                Spacer(minLength: 4)
                Text(p.updated.map { "Обн. \($0)" } ?? p.expires)
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
        }
    }

    private func emptyProfilesCard(_ s: NativeMenuState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Нет профилей VPN")
                .font(.system(size: 13, weight: .semibold))
            Text("Добавьте ссылку на подписку или выберите локальный YAML-файл.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                primaryButton("Добавить профиль", icon: "plus") { model.send("addProfile") }
                if s.tools.contains(where: { $0.id == "copyInstalled" }) {
                    secondaryButton("Скопировать старые") { model.send("tool", value: "copyInstalled") }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 12))
    }

    private func quickActionButton(_ title: String, icon: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.controlRadius))
            .overlay { RoundedRectangle(cornerRadius: DS.controlRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    // MARK: - Tab 2: Servers (60+ friendly)

    private func serversTab(_ s: NativeMenuState) -> some View {
        let slots = s.vpnSlots ?? [
            MenuVpnSlot(id: "main", name: "MAIN", enabled: s.vpnRunning, profileId: s.currentProfileId, server: s.currentServer?.name, groups: s.groups)
        ]
        let activeSlot = slots.first { $0.id == selectedSlot } ?? slots.first
        let rawServers = activeSlot?.groups.first?.servers ?? []
        let checking = activeSlot != nil && s.pingingSlot == activeSlot?.id
        let doneCount = checking ? rawServers.filter { $0.delay != nil }.count : 0
        let filtered = filteredServers(rawServers)
        let activeSlotID = activeSlot?.id ?? "main"
        let keyed = keyedServers(filtered, slotID: activeSlotID)
        let rowDisabled = model.busy.contains("server") || (s.vpnBusy && !s.nodeBusy)

        return VStack(spacing: 8) {
            VStack(spacing: 8) {
                if slots.count > 1 {
                    unifiedBubbles(
                        options: slots.map { slot in
                            let count = slot.groups.first?.servers.count ?? 0
                            let title = count > 0 ? "\(slot.name) (\(count))" : slot.name
                            let icon = slot.id == "reserve" ? "bolt.shield" : "globe"
                            let color: Color = slot.id == "reserve" ? Color(nsColor: .systemPurple) : accent
                            return (slot.id, title, icon, color)
                        },
                        selection: selectedSlot
                    ) { selectedSlot = $0 }
                }

                searchBar("Поиск сервера или страны…", text: $serverQuery)

                HStack(spacing: 6) {
                    if checking {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Проверено \(doneCount) из \(rawServers.count)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                        }
                        .frame(height: DS.toolHeight)
                    } else {
                        primaryButton(
                            "Пинг всех",
                            icon: "bolt.horizontal",
                            height: DS.toolHeight,
                            disabled: s.nodeBusy || s.vpnBusy || rawServers.isEmpty
                        ) {
                            if let id = activeSlot?.id {
                                model.send("pingNodes", fields: ["slot": id])
                            }
                        }
                    }

                    Spacer(minLength: 2)

                    compactToggleChip("По пингу", icon: "arrow.up.arrow.down", active: sortServersByDelay) {
                        sortServersByDelay.toggle()
                    }
                    compactToggleChip("Живые", icon: "checkmark.circle", active: hideUnavailableServers) {
                        hideUnavailableServers.toggle()
                    }
                    if let slotID = activeSlot?.id {
                        let isAuto = dashboard.autoFastestSlots.contains(slotID)
                        let hasFavorite = rawServers.contains { dashboard.favoriteServers.contains($0.label ?? $0.name) }
                        Button {
                            model.send("toggleAutoFastest", value: slotID)
                        } label: {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(isAuto ? (colorScheme == .dark ? Color.black.opacity(0.88) : Color.white) : .primary)
                                .frame(width: DS.toolHeight, height: DS.toolHeight)
                                .background(isAuto ? accent : surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                                .overlay {
                                    RoundedRectangle(cornerRadius: DS.toolRadius)
                                        .strokeBorder(isAuto ? Color.white.opacity(0.22) : Color.primary.opacity(0.08), lineWidth: 0.8)
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(s.nodeBusy || s.vpnBusy || (!isAuto && !hasFavorite))
                        .opacity((s.nodeBusy || s.vpnBusy || (!isAuto && !hasFavorite)) ? 0.38 : 1)
                        .help(isAuto
                            ? "Автовыбор по избранным (★) включён · каждые 3 мин (нажмите, чтобы выключить)"
                            : "Включить автовыбор лучшего из избранных (★) каждые 3 мин")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            if let activeSlot, activeSlot.id == "reserve" && !activeSlot.enabled {
                Spacer()
                VStack(spacing: 10) {
                    Text("Резервный слот выключен")
                        .font(.system(size: 13, weight: .semibold))
                    primaryButton("Включить RESERV", disabled: activeSlot.profileId == nil) {
                        model.send("reserveEnabled", value: true)
                    }
                }
                Spacer()
            } else if filtered.isEmpty {
                Spacer()
                Text(rawServers.isEmpty ? "Включите VPN, чтобы увидеть список серверов." : "Ничего не найдено по фильтру.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 5) {
                        ForEach(keyed, id: \.id) { entry in
                            serverRow(
                                entry.server,
                                slotID: activeSlotID,
                                groupID: activeSlot?.groups.first?.id ?? "servers",
                                checking: checking && entry.server.delay == nil,
                                disabled: rowDisabled
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private func keyedServers(_ servers: [MenuServer], slotID: String) -> [(id: String, server: MenuServer)] {
        var seen: [String: Int] = [:]
        return servers.map { server in
            let count = seen[server.name, default: 0]
            seen[server.name] = count + 1
            let id = count == 0 ? "\(slotID):\(server.name)" : "\(slotID):\(server.name)#\(count)"
            return (id: id, server: server)
        }
    }

    private func filteredServers(_ servers: [MenuServer]) -> [MenuServer] {
        var list = servers
        if !serverQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let q = serverQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            list = list.filter {
                ($0.label ?? $0.name).localizedCaseInsensitiveContains(q) ||
                ($0.activeServer ?? "").localizedCaseInsensitiveContains(q)
            }
        }
        if hideUnavailableServers {
            list = list.filter { ($0.delay ?? 1) > 0 }
        }
        let favorites = dashboard.favoriteServers
        return list.sorted { lhs, rhs in
            let lFav = favorites.contains(lhs.label ?? lhs.name)
            let rFav = favorites.contains(rhs.label ?? rhs.name)
            if lFav != rFav { return lFav }
            if sortServersByDelay {
                let lDelay = lhs.delay.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
                let rDelay = rhs.delay.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
                if lDelay != rDelay { return lDelay < rDelay }
            }
            return false
        }
    }

    private func serverRow(_ node: MenuServer, slotID: String, groupID: String, checking: Bool, disabled: Bool) -> some View {
        let label = node.label ?? node.name
        let isFav = dashboard.favoriteServers.contains(label)
        return HStack(spacing: 8) {
            Button { dashboard.toggleFavorite(label) } label: {
                Image(systemName: isFav ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(isFav ? .yellow : .secondary.opacity(0.45))
                    .frame(width: 20, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                model.send("server", value: node.name, fields: ["group": groupID, "slot": slotID])
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label)
                            .font(.system(size: 12.5, weight: node.selected ? .semibold : .regular))
                            .lineLimit(1)
                        if let active = node.activeServer {
                            Text(active)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if checking {
                        Text("Пинг…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(accent)
                    } else if let delay = node.delay, delay != 0 {
                        delayPill(delay)
                    }
                    if node.selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(accent)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(node.selected ? accent.opacity(0.13) : surfaceCard, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(node.selected ? accent.opacity(0.7) : Color.primary.opacity(0.05), lineWidth: node.selected ? 1.2 : 0.8)
        }
    }

    // MARK: - Tab 3: Rules + Rule Tester

    private func rulesTab(_ s: NativeMenuState) -> some View {
        VStack(spacing: 8) {
            VStack(spacing: 8) {
                // Live Rule Tester
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass.circle.fill")
                            .foregroundStyle(accent)
                            .font(.system(size: 13))
                        TextField("Проверить маршрут: домен или процесс…", text: $ruleTestQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                        if !ruleTestQuery.isEmpty {
                            Button { ruleTestQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(surfaceCard, in: RoundedRectangle(cornerRadius: 9))
                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1) }

                    if let match = dashboard.testRule(ruleTestQuery) {
                        HStack(spacing: 6) {
                            Text(match.ruleType)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(match.pattern)
                                .font(.system(size: 10.5))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            targetPill(match.target)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                    }
                }

                unifiedBubbles(
                    options: [
                        (RulesSubtab.sites.rawValue, "Сайты (\(s.sites.count))", "globe", accent),
                        (RulesSubtab.apps.rawValue, "Приложения (\(s.apps.count))", "app.badge", accent),
                        (RulesSubtab.services.rawValue, "Сервисы", "sparkles", accent),
                    ],
                    selection: rulesSubtab.rawValue
                ) { raw in
                    if let next = RulesSubtab(rawValue: raw) { rulesSubtab = next }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    switch rulesSubtab {
                    case .sites:
                        sitesSection(s)
                    case .apps:
                        appsSection(s)
                    case .services:
                        servicesSection(s)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func sitesSection(_ s: NativeMenuState) -> some View {
        HStack(spacing: 6) {
            searchBar("Фильтр сайтов…", text: $rulesQuery)
            Menu {
                Button("RU Госсервисы → DIRECT") {
                    model.send("saveSitesBatch", value: "direct", fields: [
                        "domains": ["gosuslugi.ru", "esia.gosuslugi.ru", "nalog.gov.ru", "sberbank.ru", "tbank.ru", "mos.ru"]
                    ])
                }
                Button("AI и разработка → RESERV") {
                    model.send("saveSitesBatch", value: s.reserveEnabled == true ? "reserve" : "vpn", fields: [
                        "domains": ["chatgpt.com", "openai.com", "claude.ai", "anthropic.com", "gemini.google.com", "antigravity.google"]
                    ])
                }
                Button("Мессенджеры → BEST") {
                    model.send("saveSitesBatch", value: s.reserveEnabled == true ? "best" : "vpn", fields: [
                        "domains": ["telegram.org", "t.me", "discord.com"]
                    ])
                }
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(accent)
                    .frame(width: DS.toolHeight, height: DS.toolHeight)
                    .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                    .overlay { RoundedRectangle(cornerRadius: DS.toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Добавить пресет доменов")

            compactIcon("plus", help: "Добавить сайт", disabled: s.rulesBusy) {
                openRuleEditor(nil, site: true)
            }
        }

        let sites = s.rulesForDisplay(site: true).filter {
            rulesQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(rulesQuery) || $0.target.localizedCaseInsensitiveContains(rulesQuery)
        }

        if sites.isEmpty {
            Text("Нет сайтов. Нажмите «+» или выберите пресет.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.vertical, 12)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(sites.enumerated()), id: \.element.id) { index, rule in
                    ruleRow(s, rule: rule, site: true)
                    if index < sites.count - 1 { Divider().padding(.leading, 8) }
                }
            }
            .padding(.horizontal, 8)
            .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))
        }
    }

    @ViewBuilder
    private func appsSection(_ s: NativeMenuState) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Только перечисленные через VPN")
                    .font(.system(size: 12, weight: .medium))
                Text(s.onlyListed ? "Остальной трафик идёт напрямую (DIRECT)" : "Используются правила профиля по умолчанию")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Toggle("Только эти приложения через VPN", isOn: Binding(
                get: { s.onlyListed },
                set: { model.send("onlyListed", value: $0) }
            ))
            .labelsHidden()
            .toggleStyle(AccentSwitchStyle(accent: accent))
            .disabled(s.rulesBusy)
        }
        .padding(10)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))

        HStack(spacing: 6) {
            searchBar("Фильтр приложений…", text: $rulesQuery)
            Menu {
                Button("Выбрать приложение или процесс…") { overlay = .appPicker }
                Button("Ввести имя, путь или шаблон…") { openRuleEditor(nil, site: false) }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: DS.toolHeight, height: DS.toolHeight)
                    .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                    .overlay { RoundedRectangle(cornerRadius: DS.toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Добавить приложение")
        }

        let apps = s.rulesForDisplay(site: false).filter {
            rulesQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(rulesQuery) || $0.id.localizedCaseInsensitiveContains(rulesQuery)
        }

        if apps.isEmpty {
            Text("Нет правил приложений.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.vertical, 12)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, rule in
                    ruleRow(s, rule: rule, site: false)
                    if index < apps.count - 1 { Divider().padding(.leading, 8) }
                }
            }
            .padding(.horizontal, 8)
            .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))
        }
    }

    @ViewBuilder
    private func servicesSection(_ s: NativeMenuState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Автовыбор (Zapret → VPN)")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Переключает YouTube и Discord автоматически")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Toggle("Автовыбор", isOn: Binding(
                    get: { s.automatic },
                    set: { model.send("automatic", value: $0) }
                ))
                .labelsHidden()
                .toggleStyle(AccentSwitchStyle(accent: accent))
                .disabled(s.rulesBusy)

                compactIcon("waveform.path.ecg", help: "Проверить пути", disabled: s.rulesBusy || model.busy.contains("pingRoutes")) {
                    model.send("pingRoutes")
                }
            }

            ForEach(s.routes, id: \.name) { route in
                HStack(spacing: 6) {
                    Label(route.name, systemImage: route.name == "YouTube" ? "play.rectangle.fill" : "gamecontroller.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 82, alignment: .leading)
                    ForEach(route.paths) { path in
                        Button { model.send("route", value: path.id, fields: ["service": route.name]) } label: {
                            HStack(spacing: 4) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(path.name).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                                    if let slot = path.activeSlot {
                                        Text(slot).font(.system(size: 8.5)).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 2)
                                Text(path.result).font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 7)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(path.selected ? accent.opacity(0.14) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(path.selected ? accent : Color.primary.opacity(0.08), lineWidth: path.selected ? 1.3 : 0.7)
                            }
                            .opacity(path.available ? 1 : 0.45)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!path.selectable || model.busy.contains("route"))
                    }
                }
            }
        }
        .padding(10)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))

        Button {
            runtimeRulesQuery = ""
            overlay = .allRules
        } label: {
            HStack {
                Label("Все скомпилированные правила", systemImage: "list.bullet.rectangle")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(s.runtimeRules.count)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .padding(10)
            .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func ruleRow(_ s: NativeMenuState, rule: MenuRule, site: Bool) -> some View {
        let options = routeOptions(in: s, site: site, including: rule.route, fallbackLabel: rule.target)
        return HStack(spacing: 6) {
            Toggle("Включить \(rule.name)", isOn: Binding(
                get: { rule.isEnabled },
                set: { enabled in
                    model.send(site ? "toggleSite" : "toggleApp", value: rule.id, fields: ["enabled": enabled])
                }
            ))
            .labelsHidden()
            .toggleStyle(AccentSwitchStyle(accent: accent))

            Button { openRuleEditor(rule, site: site) } label: {
                Text(rule.name)
                    .strikethrough(!rule.isEnabled)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                    .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(rule.id)

            Picker("Маршрут", selection: Binding(
                get: { rule.route },
                set: { route in
                    guard route != rule.route else { return }
                    model.send(site ? "saveSite" : "saveApp", value: route, fields: ["name": rule.id, "previous": rule.id])
                }
            )) {
                ForEach(options) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 108)

            Button {
                model.send(site ? "deleteSite" : "deleteApp", value: rule.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Удалить \(rule.name)")
        }
        .disabled(s.rulesBusy)
    }

    private func routeOptions(in s: NativeMenuState, site: Bool, including currentRoute: String, fallbackLabel: String? = nil) -> [MenuOption] {
        let base = s.routeOptions(site: site)
        if base.contains(where: { $0.id == currentRoute }) { return base }
        let label = (fallbackLabel?.isEmpty == false) ? fallbackLabel! : currentRoute
        return base + [MenuOption(id: currentRoute, name: label)]
    }

    // MARK: - Tab 4: Live Inspector

    private func inspectorTab(_ s: NativeMenuState) -> some View {
        InspectorConnectionsListView(
            telemetry: dashboard.telemetry,
            state: s,
            inspectorFilter: $inspectorFilter,
            inspectorQuery: $inspectorQuery,
            accent: accent,
            surfaceCard: surfaceCard,
            onPoll: { dashboard.pollConnectionsNow() },
            onCloseAll: { dashboard.closeAllConnections() },
            onCloseConnection: { dashboard.refreshConnections(closing: $0) },
            onSaveSite: { route, host in model.send("saveSite", value: route, fields: ["name": host]) },
            onSaveApp: { route, process in model.send("saveApp", value: route, fields: ["name": process]) }
        )
    }

    // MARK: - Unified Overlays (Settings, Profiles, Rule Editor, App Picker, All Rules)

    @ViewBuilder
    private func overlayChrome(_ current: Overlay, state s: NativeMenuState) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    overlay = nil
                } label: {
                    Label("Назад", systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .medium))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])

                Spacer()
                Text(overlayTitle(current))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 48, height: 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider().opacity(0.45)

            if current == .appPicker {
                NativeAppPicker(
                    model: model,
                    cancel: { overlay = nil },
                    manual: { openRuleEditor(nil, site: false) }
                )
                .padding(12)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        switch current {
                        case .settings: settingsOverlay(s)
                        case .profiles: profilesOverlay(s)
                        case .allRules: allRulesOverlay(s)
                        case .siteEditor(let prev): ruleEditorOverlay(s, site: true, previous: prev)
                        case .appEditor(let prev): ruleEditorOverlay(s, site: false, previous: prev)
                        case .appPicker: EmptyView()
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func overlayTitle(_ current: Overlay) -> String {
        switch current {
        case .settings: return "Настройки"
        case .profiles: return "Профили"
        case .allRules: return "Все правила"
        case .appPicker: return "Выбор приложения"
        case .siteEditor(let prev): return prev == nil ? "Добавить сайт" : "Изменить сайт"
        case .appEditor(let prev): return prev == nil ? "Добавить приложение" : "Изменить приложение"
        }
    }

    @ViewBuilder
    private func settingsOverlay(_ s: NativeMenuState) -> some View {
        // Section: General & Behavior
        settingsCard("Поведение") {
            settingsRow("Запускать при входе") {
                Toggle("", isOn: Binding(get: { s.autoLaunch }, set: { model.send("autoLaunch", value: $0) }))
                    .labelsHidden().toggleStyle(AccentSwitchStyle(accent: accent))
            }
            Divider()
            settingsRow("Автозапуск VPN") {
                Toggle("", isOn: Binding(get: { s.application["autoRun"] == true }, set: { model.send("application", value: $0, fields: ["key": "autoRun"]) }))
                    .labelsHidden().toggleStyle(AccentSwitchStyle(accent: accent))
            }
            Divider()
            settingsRow("Открывать вкладку") {
                Picker("", selection: Binding(get: { s.startPage }, set: { model.send("startPage", value: $0) })) {
                    Text("Обзор").tag("home")
                    Text("Серверы").tag("vpn")
                    Text("Правила").tag("routes")
                    Text("Поток").tag("inspector")
                }
                .labelsHidden().controlSize(.small).frame(maxWidth: 130)
            }
        }

        // Section: Network & Privacy (friendly toggles instead of raw JSON!)
        settingsCard("Сеть и приватность") {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Блокировка рекламы")
                        .font(.system(size: 12))
                    Text("Режет баннеры и трекеры (GeoSite: category-ads-all)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 6)
                Toggle("Блокировка рекламы", isOn: Binding(
                    get: { s.blockAds ?? true },
                    set: { model.send("blockAds", value: $0) }
                ))
                .labelsHidden()
                .toggleStyle(AccentSwitchStyle(accent: accent))
                .disabled(s.rulesBusy || model.busy.contains("blockAds"))
            }
            .padding(.vertical, 6)
            Divider()
            settingsRow("IPv6") {
                Toggle("", isOn: Binding(
                    get: { dashboard.networkFlags["ipv6"] ?? true },
                    set: { model.send("networkFlag", value: $0, fields: ["key": "ipv6"]) }
                ))
                .labelsHidden().toggleStyle(AccentSwitchStyle(accent: accent))
            }
            Divider()
            settingsRow("Переопределять DNS профиля") {
                Toggle("", isOn: Binding(
                    get: { dashboard.networkFlags["overrideDNS"] ?? false },
                    set: { model.send("networkFlag", value: $0, fields: ["key": "overrideDNS"]) }
                ))
                .labelsHidden().toggleStyle(AccentSwitchStyle(accent: accent))
            }
            Divider()
            settingsRow("Свои настройки вместо профиля") {
                Toggle("", isOn: Binding(
                    get: { s.application["overrideProviderSettings"] == true },
                    set: { model.send("application", value: $0, fields: ["key": "overrideProviderSettings"]) }
                ))
                .labelsHidden().toggleStyle(AccentSwitchStyle(accent: accent))
            }
            Divider()
            settingsRow("Отправлять заголовки устройства") {
                Toggle("", isOn: Binding(
                    get: { s.application["sendDeviceHeaders"] == true },
                    set: { model.send("application", value: $0, fields: ["key": "sendDeviceHeaders"]) }
                ))
                .labelsHidden().toggleStyle(AccentSwitchStyle(accent: accent))
            }
        }

        // Section: Zapret (cleanly integrated here!)
        if s.zapretAvailable {
            settingsCard("Zapret") {
                settingsRow("Стратегия") {
                    Picker("", selection: Binding(get: { s.strategy }, set: { model.send("strategy", value: $0) })) {
                        ForEach(s.strategies) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().controlSize(.small).frame(maxWidth: 175)
                }
                Divider()
                settingsRow("IPSet") {
                    Picker("", selection: Binding(get: { s.ipset }, set: { model.send("ipset", value: $0) })) {
                        Text("Домены и правила").tag("none")
                        Text("Загруженный IPSet").tag("loaded")
                        Text("Любые адреса").tag("any")
                    }
                    .labelsHidden().controlSize(.small).frame(maxWidth: 175)
                }
                Divider()
                HStack(spacing: 8) {
                    secondaryButton("Списки…", height: DS.toolHeight) { model.send("openLists") }
                    primaryButton("Применить списки", height: DS.toolHeight) { model.send("applyLists") }
                    Spacer()
                }
                .padding(.vertical, 8)
            }
        }

        // Section: Appearance
        settingsCard("Оформление") {
            settingsRow("Тема") {
                Picker("", selection: Binding(get: { s.appearance }, set: { model.send("appearance", value: $0) })) {
                    Text("Системная").tag("system")
                    Text("Светлая").tag("light")
                    Text("Тёмная").tag("dark")
                }
                .labelsHidden().controlSize(.small).frame(maxWidth: 130)
            }
            Divider()
            HStack(spacing: 0) {
                ForEach(Array(MenuPalette.accents.enumerated()), id: \.offset) { _, choice in
                    Button { model.send("accent", value: choice.1) } label: {
                        VStack(spacing: 4) {
                            ZStack {
                                Circle().fill(MenuPalette.color(choice.1)).frame(width: 22, height: 22)
                                if s.accent == choice.1 {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            Text(choice.0).font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        // Section: Backups & Tools
        if !s.tools.isEmpty {
            settingsCard("Резервные копии и инструменты") {
                ForEach(s.tools) { tool in
                    Button { model.send("tool", value: tool.id) } label: {
                        HStack {
                            Text(tool.name).font(.system(size: 12))
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if tool.id != s.tools.last?.id { Divider() }
                }
            }
        }

        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            Text("CustomVPN \(version)")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    @ViewBuilder
    private func profilesOverlay(_ s: NativeMenuState) -> some View {
        HStack(spacing: 8) {
            Text("Всего профилей: \(s.profiles.count)")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            secondaryButton("Обновить все", height: DS.toolHeight, disabled: s.profiles.contains { $0.updating }) {
                model.send("updateAll")
            }
            primaryButton("Добавить", icon: "plus", height: DS.toolHeight) {
                model.send("addProfile")
            }
        }

        ForEach(s.profiles) { p in
            let isCurrent = p.id == s.currentProfileId
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button {
                        model.send("profile", value: p.id)
                    } label: {
                        HStack(spacing: 5) {
                            Text(p.name)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            if isCurrent {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(accent)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    compactIcon("arrow.clockwise", help: "Обновить подписку", disabled: p.updating) {
                        model.send("updateProfile", value: p.id)
                    }
                    compactIcon("pencil", help: "Переименовать / URL") {
                        model.send("editProfile", value: p.id)
                    }
                    compactIcon("trash", help: "Удалить профиль", disabled: s.profiles.count <= 1) {
                        model.send("deleteProfile", value: p.id)
                    }
                }
                profileUsageCompact(p)
            }
            .padding(11)
            .background(isCurrent ? accent.opacity(0.1) : surfaceCard, in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(isCurrent ? accent.opacity(0.6) : Color.primary.opacity(0.07), lineWidth: 1)
            }
        }
    }

    @ViewBuilder
    private func allRulesOverlay(_ s: NativeMenuState) -> some View {
        searchBar("Домен, процесс или маршрут…", text: $runtimeRulesQuery)
        let filtered = s.runtimeRules.filter {
            runtimeRulesQuery.isEmpty ||
            "\($0.name) \($0.type) \($0.target)".localizedCaseInsensitiveContains(runtimeRulesQuery)
        }
        Text("Показано \(filtered.count) из \(s.runtimeRules.count)")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(filtered.enumerated()), id: \.offset) { _, rule in
                HStack(alignment: .center, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.name).font(.system(size: 11.5)).lineLimit(1)
                        Text(rule.type).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    targetPill(rule.target)
                }
                .padding(.vertical, 7)
                Divider()
            }
        }
    }

    @ViewBuilder
    private func ruleEditorOverlay(_ s: NativeMenuState, site: Bool, previous: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(site ? "Домен или ссылка" : "Имя процесса, путь или шаблон")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(site ? "example.com" : "curl, codex*, /Applications/Example.app", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!site && previous != nil)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Маршрут")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Маршрут", selection: $draftRoute) {
                    ForEach(routeOptions(in: s, site: site, including: draftRoute)) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
            }

            HStack(spacing: 8) {
                secondaryButton("Отмена") { overlay = nil }
                Spacer()
                primaryButton(
                    "Сохранить",
                    icon: "checkmark",
                    disabled: draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || s.rulesBusy
                ) {
                    var fields: [String: Any] = ["name": draftName]
                    if let previous { fields["previous"] = previous }
                    model.send(site ? "saveSite" : "saveApp", value: draftRoute, fields: fields) { saved in
                        if saved { overlay = nil }
                    }
                }
                .keyboardShortcut(.return, modifiers: [])
            }
            .padding(.top, 6)
        }
        .padding(12)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Modal Editors (Add/Edit Profile, WebDAV, Raw Network JSON)

    @ViewBuilder
    private func editorChrome(_ editor: NativeDashboard.Editor, state s: NativeMenuState) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { dashboard.editor = nil } label: {
                    Label("Назад", systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .disabled(dashboard.editorBusy)
                .keyboardShortcut(.escape, modifiers: [])
                Spacer()
                Text(editorTitle(editor)).font(.system(size: 13, weight: .semibold))
                Spacer()
                if dashboard.editorBusy { ProgressView().controlSize(.small).frame(width: 48) }
                else { Color.clear.frame(width: 48, height: 1) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider().opacity(0.45)

            VStack(alignment: .leading, spacing: 12) {
                switch editor {
                case .addProfile:
                    Text("Ссылка на подписку (HTTPS)").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("https://…", text: $editorText)
                            .textFieldStyle(.roundedBorder)
                        secondaryButton("Вставить", height: DS.toolHeight) {
                            if let clip = NSPasteboard.general.string(forType: .string) {
                                editorText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        secondaryButton("Выбрать YAML…", disabled: dashboard.editorBusy) {
                            dashboard.submitEditor(editorText, localFile: true)
                        }
                        Spacer()
                        primaryButton(
                            "Загрузить",
                            icon: "arrow.down.circle",
                            disabled: dashboard.editorBusy || editorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            dashboard.submitEditor(editorText)
                        }
                    }
                    Spacer()

                case .editProfile:
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Название профиля").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("Название", text: $editProfileName).textFieldStyle(.roundedBorder)
                        Text("URL подписки (необязательно)").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("https://…", text: $editProfileURL).textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        secondaryButton("Отмена") { dashboard.editor = nil }
                        Spacer()
                        primaryButton(
                            "Сохранить",
                            icon: "checkmark",
                            disabled: dashboard.editorBusy || editProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            if let id = dashboard.editingProfileID {
                                dashboard.submitProfileEdit(id: id, name: editProfileName, url: editProfileURL)
                            }
                        }
                    }
                    Spacer()

                case .webDAV:
                    TextField("Адрес сервера (https://…)", text: $webDAV.uri).textFieldStyle(.roundedBorder)
                    TextField("Имя пользователя", text: $webDAV.user).textFieldStyle(.roundedBorder)
                    SecureField("Пароль", text: $webDAV.password).textFieldStyle(.roundedBorder)
                    TextField("Имя файла", text: $webDAV.fileName).textFieldStyle(.roundedBorder)
                    HStack(spacing: 8) {
                        primaryButton("Сохранить", height: DS.toolHeight, disabled: dashboard.editorBusy || webDAV.uri.isEmpty) {
                            dashboard.submitWebDAV(webDAV, action: "saveWebDAV")
                        }
                        secondaryButton("Создать копию", height: DS.toolHeight, disabled: dashboard.editorBusy || webDAV.uri.isEmpty) {
                            dashboard.submitWebDAV(webDAV, action: "uploadWebDAV")
                        }
                        secondaryButton("Восстановить", height: DS.toolHeight, disabled: dashboard.editorBusy || webDAV.uri.isEmpty) {
                            dashboard.submitWebDAV(webDAV, action: "restoreWebDAV")
                        }
                    }
                    Spacer()

                case .network:
                    TextEditor(text: $editorText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .padding(6)
                        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 8))
                    HStack {
                        secondaryButton("Отмена") { dashboard.editor = nil }
                        Spacer()
                        primaryButton(
                            "Сохранить JSON",
                            icon: "checkmark",
                            disabled: dashboard.editorBusy || editorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            dashboard.submitEditor(editorText)
                        }
                    }

                case .connections:
                    inspectorTab(s)
                }
            }
            .padding(14)
        }
    }

    private func editorTitle(_ editor: NativeDashboard.Editor) -> String {
        switch editor {
        case .addProfile: return "Добавить профиль"
        case .editProfile: return "Редактировать профиль"
        case .webDAV: return "Резервная копия WebDAV"
        case .network: return "JSON-параметры ядра"
        case .connections: return "Активные соединения"
        }
    }

    // MARK: - Reusable Micro-Components

    private var surfaceCard: Color {
        MenuPalette.adaptive(0xffffff, 0x2a2d33).opacity(reduceTransparency ? 1 : 0.85)
    }

    private func primaryButton(
        _ title: String,
        icon: String? = nil,
        height: CGFloat = 32,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: height)
            .foregroundStyle(colorScheme == .dark ? Color.black.opacity(0.88) : Color.white)
            .background(accent, in: RoundedRectangle(cornerRadius: DS.toolRadius))
            .overlay {
                RoundedRectangle(cornerRadius: DS.toolRadius)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1)
    }

    private func secondaryButton(
        _ title: String,
        icon: String? = nil,
        height: CGFloat = 32,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: height)
            .foregroundStyle(.primary)
            .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
            .overlay {
                RoundedRectangle(cornerRadius: DS.toolRadius)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.9)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
    }

    private func unifiedBubbles(
        options: [(id: String, title: String, icon: String, tint: Color)],
        selection: String,
        disabled: Bool = false,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.id) { option in
                let active = option.id == selection
                Button {
                    if !active { onSelect(option.id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: option.icon)
                            .font(.system(size: 10, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? option.tint : .secondary)
                        Text(option.title)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? option.tint : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity)
                    .frame(height: DS.toolHeight)
                    .background(active ? option.tint.opacity(0.15) : surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: DS.toolRadius)
                            .strokeBorder(active ? option.tint.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 0.9)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
    }

    private func headerIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: DS.toolHeight, height: DS.toolHeight)
                .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                .overlay { RoundedRectangle(cornerRadius: DS.toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func compactIcon(_ symbol: String, help: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: DS.toolHeight, height: DS.toolHeight)
                .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
                .overlay { RoundedRectangle(cornerRadius: DS.toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .help(help)
    }

    private func compactToggleChip(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10, weight: .medium))
                Text(title).font(.system(size: 10.5, weight: active ? .semibold : .medium))
            }
            .padding(.horizontal, 9)
            .frame(height: DS.toolHeight)
            .foregroundStyle(active ? accent : .secondary)
            .background(active ? accent.opacity(0.15) : surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
            .overlay {
                RoundedRectangle(cornerRadius: DS.toolRadius)
                    .strokeBorder(active ? accent.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func searchBar(_ placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: DS.toolHeight)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: DS.toolRadius))
        .overlay { RoundedRectangle(cornerRadius: DS.toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
    }

    private func delayPill(_ delay: Int) -> some View {
        let color: Color = delay < 0 ? Color(nsColor: .systemRed) :
            delay < 120 ? Color(nsColor: .systemGreen) :
            delay < 260 ? Color(nsColor: .systemOrange) : Color(nsColor: .systemRed)
        return Text(delay < 0 ? "Тайм-аут" : "\(delay) мс")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func targetPill(_ target: String) -> some View {
        let upper = target.uppercased()
        let color: Color = upper.contains("REJECT") || upper.contains("BLOCK") ? .red :
            upper == "DIRECT" || upper.hasPrefix("DIRECT") ? .orange :
            upper.contains("RESERV") ? .purple :
            upper.contains("BEST") ? .teal : accent
        return Text(target)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func settingsCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
            .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8) }
        }
    }

    private func settingsRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer(minLength: 6)
            control()
        }
        .frame(minHeight: 34)
    }

    private func toastBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(accent)
            Text(message).font(.system(size: 11)).textSelection(.enabled)
            Spacer(minLength: 0)
            Button { model.message = nil } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(surfaceCard)
        .overlay(alignment: .top) { Divider().opacity(0.5) }
    }

    private func openRuleEditor(_ rule: MenuRule?, site: Bool) {
        draftName = site ? rule?.name ?? "" : rule?.id ?? ""
        draftRoute = rule?.route ?? "vpn"
        overlay = site ? .siteEditor(previous: rule?.id) : .appEditor(previous: rule?.id)
    }

    private func modeShortLabel(_ mode: String) -> String {
        switch mode {
        case "global": return "GLOBAL"
        case "direct": return "DIRECT"
        default: return "RULES"
        }
    }

    fileprivate static func formatElapsed(since start: TimeInterval) -> String {
        let seconds = Int(max(0, ProcessInfo.processInfo.systemUptime - start))
        let h = seconds / 3_600
        let m = (seconds / 60) % 60
        let s = seconds % 60
        return h > 0 ? String(format: "%02d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    fileprivate static func formatSpeed(_ bytesPerSec: Int64) -> String {
        let b = Double(max(0, bytesPerSec))
        if b < 1024 { return "\(Int(b)) B/s" }
        if b < 1024 * 1024 { return String(format: "%.0f KB/s", b / 1024) }
        return String(format: "%.1f MB/s", b / (1024 * 1024))
    }

    fileprivate static func shortBytes(_ bytes: Int64) -> String {
        let b = Double(max(0, bytes))
        if b < 1024 { return "\(Int(b))B" }
        if b < 1024 * 1024 { return String(format: "%.0fK", b / 1024) }
        if b < 1024 * 1024 * 1024 { return String(format: "%.1fM", b / (1024 * 1024)) }
        return String(format: "%.1fG", b / (1024 * 1024 * 1024))
    }

    fileprivate static func targetPillView(_ target: String, accent: Color) -> some View {
        let upper = target.uppercased()
        let color: Color = upper.contains("REJECT") || upper.contains("BLOCK") ? .red :
            upper == "DIRECT" || upper.hasPrefix("DIRECT") ? .orange :
            upper.contains("RESERV") ? .purple :
            upper.contains("BEST") ? .teal : accent
        return Text(target)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct HeaderSubtitleView: View {
    @ObservedObject var telemetry: LiveTelemetryStore
    let vpnRunning: Bool
    let connectionStartedAt: TimeInterval?
    let profileName: String?

    var body: some View {
        if vpnRunning, let start = connectionStartedAt {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let elapsed = NativeStudioView.formatElapsed(since: start)
                let down = NativeStudioView.formatSpeed(telemetry.traffic.down)
                let up = NativeStudioView.formatSpeed(telemetry.traffic.up)
                Text("\(elapsed) · ↓ \(down)  ↑ \(up)")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            Text(profileName ?? "Добавьте профиль")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct InspectorBadgeView: View {
    @ObservedObject var telemetry: LiveTelemetryStore
    let active: Bool
    let accent: Color

    var body: some View {
        if !telemetry.connections.isEmpty {
            Text("\(telemetry.connections.count)")
                .font(.system(size: 9, weight: .semibold))
                .monospacedDigit()
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(active ? accent.opacity(0.24) : Color.primary.opacity(0.08), in: Capsule())
        }
    }
}

private struct OverviewStatusFooterView: View {
    @ObservedObject var telemetry: LiveTelemetryStore
    let vpnRunning: Bool
    let localPort: UInt16?
    let routes: [MenuServiceRoute]
    let accent: Color
    let surfaceCard: Color
    let onOpenInspector: () -> Void
    let onOpenServices: () -> Void

    var body: some View {
        let total = telemetry.connections.count
        let direct = telemetry.connections.filter(\.isDirect).count
        VStack(alignment: .leading, spacing: 7) {
            Button(action: onOpenInspector) {
                HStack(spacing: 7) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(accent)
                    Text(vpnRunning ? "Соединения: \(total)" : "Соединения не отслеживаются")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                    if vpnRunning && direct > 0 {
                        Text("\(direct) DIRECT")
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Spacer(minLength: 4)
                    if let port = localPort {
                        Text(":\(String(port))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !routes.isEmpty {
                Divider().opacity(0.45)
                HStack(spacing: 8) {
                    ForEach(routes, id: \.name) { route in
                        let selected = route.paths.first { $0.selected }
                        Button(action: onOpenServices) {
                            HStack(spacing: 6) {
                                Image(systemName: route.name == "YouTube" ? "play.rectangle.fill" : "gamecontroller.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text(route.name)
                                    .font(.system(size: 11, weight: .medium))
                                Spacer(minLength: 2)
                                Text(selected?.name ?? "VPN")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(accent)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if telemetry.wireGuardDomainsCount > 0 {
                Divider().opacity(0.45)
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("WireGuard bypass: \(telemetry.wireGuardDomainsCount) зон/сетей")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        }
    }
}

private struct InspectorConnectionsListView: View {
    @ObservedObject var telemetry: LiveTelemetryStore
    let state: NativeMenuState
    @Binding var inspectorFilter: NativeStudioView.InspectorFilter
    @Binding var inspectorQuery: String
    let accent: Color
    let surfaceCard: Color
    let onPoll: () -> Void
    let onCloseAll: () -> Void
    let onCloseConnection: (String) -> Void
    let onSaveSite: (String, String) -> Void
    let onSaveApp: (String, String) -> Void

    private let toolRadius: CGFloat = 8
    private let toolHeight: CGFloat = 28

    var body: some View {
        let filtered = filteredConnections()
        let directCount = telemetry.connections.filter(\.isDirect).count

        VStack(spacing: 8) {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    filterBubbles(
                        options: [
                            (NativeStudioView.InspectorFilter.all.rawValue, "Все (\(telemetry.connections.count))", "circle.grid.2x2", accent),
                            (NativeStudioView.InspectorFilter.vpn.rawValue, "VPN (\(max(0, telemetry.connections.count - directCount)))", "shield", accent),
                            (NativeStudioView.InspectorFilter.direct.rawValue, "DIRECT (\(directCount))", "arrow.right", Color(nsColor: .systemOrange)),
                        ],
                        selection: inspectorFilter.rawValue
                    ) { raw in
                        if let next = NativeStudioView.InspectorFilter(rawValue: raw) { inspectorFilter = next }
                    }

                    compactIcon("arrow.clockwise", help: "Обновить соединения", disabled: !state.vpnRunning, action: onPoll)
                    compactIcon("xmark.circle", help: "Закрыть все соединения", disabled: !state.vpnRunning || telemetry.connections.isEmpty, action: onCloseAll)
                }
                searchBar
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            if !state.vpnRunning {
                Spacer()
                Text("Включите VPN, чтобы видеть активные соединения в реальном времени.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                Spacer()
            } else if filtered.isEmpty {
                Spacer()
                Text(telemetry.connections.isEmpty ? "Нет активных соединений." : "Соединений по фильтру нет.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 6) {
                        ForEach(filtered) { connection in
                            connectionCard(connection)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private func filteredConnections() -> [CoreEngine.Connection] {
        var list = telemetry.connections
        switch inspectorFilter {
        case .all: break
        case .vpn: list = list.filter { !$0.isDirect && !$0.isRejected }
        case .direct: list = list.filter(\.isDirect)
        }
        let q = inspectorQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter { conn in
                conn.displayHost.localizedCaseInsensitiveContains(q) ||
                (conn.metadata.process ?? "").localizedCaseInsensitiveContains(q) ||
                (conn.rule ?? "").localizedCaseInsensitiveContains(q) ||
                (conn.rulePayload ?? "").localizedCaseInsensitiveContains(q) ||
                (conn.chains ?? []).joined(separator: " ").localizedCaseInsensitiveContains(q)
            }
        }
        return list
    }

    private func connectionCard(_ connection: CoreEngine.Connection) -> some View {
        let host = connection.displayHost
        let port = connection.metadata.destinationPort.map { ":\($0)" } ?? ""
        let proto = (connection.metadata.network ?? "tcp").uppercased()
        let process = (connection.metadata.process ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let chainText = (connection.chains ?? []).reversed().joined(separator: " → ")
        let canAddDomain = (try? NativeRouting.normalizeSiteDomain(host)) != nil

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(host + port)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .textSelection(.enabled)
                Text(proto)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let down = connection.download, let up = connection.upload {
                    Text("↓\(NativeStudioView.shortBytes(down)) ↑\(NativeStudioView.shortBytes(up))")
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                if !process.isEmpty {
                    Label(process, systemImage: "app")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let rule = connection.rule, !rule.isEmpty {
                    let ruleLabel = [rule, connection.rulePayload].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
                    Text(ruleLabel)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                NativeStudioView.targetPillView(chainText.isEmpty ? "DIRECT" : chainText, accent: accent)
                Spacer(minLength: 4)
                if canAddDomain || !process.isEmpty {
                    Menu {
                        if canAddDomain {
                            Section("Домен \(host)") {
                                ForEach(state.routeOptions(site: true)) { option in
                                    Button("→ \(option.name)") {
                                        onSaveSite(option.id, host)
                                    }
                                }
                            }
                        }
                        if !process.isEmpty {
                            Section("Процесс \(process)") {
                                ForEach(state.routeOptions(site: false)) { option in
                                    Button("→ \(option.name)") {
                                        onSaveApp(option.id, process)
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("В правила", systemImage: "plus.circle")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                Button { onCloseConnection(connection.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Закрыть соединение")
            }
        }
        .padding(9)
        .background(connection.isDirect ? Color.orange.opacity(0.06) : surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(connection.isDirect ? Color.orange.opacity(0.28) : Color.primary.opacity(0.06), lineWidth: 0.9)
        }
    }

    private func filterBubbles(
        options: [(id: String, title: String, icon: String, tint: Color)],
        selection: String,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.id) { option in
                let active = option.id == selection
                Button {
                    if !active { onSelect(option.id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: option.icon)
                            .font(.system(size: 10, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? option.tint : .secondary)
                        Text(option.title)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? option.tint : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity)
                    .frame(height: toolHeight)
                    .background(active ? option.tint.opacity(0.15) : surfaceCard, in: RoundedRectangle(cornerRadius: toolRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: toolRadius)
                            .strokeBorder(active ? option.tint.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 0.9)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func compactIcon(_ symbol: String, help: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: toolHeight, height: toolHeight)
                .background(surfaceCard, in: RoundedRectangle(cornerRadius: toolRadius))
                .overlay { RoundedRectangle(cornerRadius: toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .help(help)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("Фильтр: домен, процесс, правило…", text: $inspectorQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !inspectorQuery.isEmpty {
                Button { inspectorQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: toolHeight)
        .background(surfaceCard, in: RoundedRectangle(cornerRadius: toolRadius))
        .overlay { RoundedRectangle(cornerRadius: toolRadius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8) }
    }
}

/// Custom accent-tinted switch that stays vivid inside accessory NSPopover windows
/// (where macOS dims native `.switch` controls to inactive gray).
private struct AccentSwitchStyle: ToggleStyle {
    let accent: Color
    var large: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        SwitchBody(configuration: configuration, accent: accent, large: large)
    }

    private struct SwitchBody: View {
        let configuration: Configuration
        let accent: Color
        let large: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let width: CGFloat = large ? 36 : 28
            let height: CGFloat = large ? 20 : 16
            let knob: CGFloat = height - 4

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? accent : Color.primary.opacity(0.18))
                        .frame(width: width, height: height)
                    Circle()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.22), radius: 1.2, y: 0.5)
                        .frame(width: knob, height: knob)
                        .padding(2)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1 : 0.45)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) {
                    configuration.label
                }
                .accessibilityValue(configuration.isOn ? "Вкл" : "Выкл")
            }
        }
    }
}
