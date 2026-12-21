import SwiftUI
import AppKit

struct NativeMenuView: View {
    @State var expandedVpnSlots: Set<String> = []
    @ObservedObject var model: NativeMenuModel
    var width: CGFloat = 375
    @State var detail = ""
    @State private var query = ""
    @State private var draftName = ""
    @State private var draftRoute = "vpn"
    @State private var previousRule: String?
    @State private var returnToApps = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let pages = [("home", "Главная", "house"), ("vpn", "VPN", "globe"), ("zapret", "Zapret", "shield.lefthalf.filled"), ("routes", "Маршруты", "point.3.connected.trianglepath.dotted"), ("settings", "Настройки", "gearshape")]
    private var accent: Color { MenuPalette.color(model.state?.accent) }

    var body: some View {
        VStack(spacing: 0) {
            if let state = model.state, state.initialized {
                navigation(state)
                if detail == "appPicker" {
                    NativeAppPicker(model: model, cancel: { returnToApps = true; detail = "" }, manual: { returnToApps = true; edit(nil, site: false) }).padding(12)
                } else {
                    ScrollViewReader { scroll in
                        ScrollView(showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 14) {
                                switch detail {
                                case "rules": allRules(state)
                                case "profiles": profiles(state)
                                case "advanced": advancedSettings(state)
                                case "application": applicationSettings(state)
                                case "site", "app": ruleEditor(state)
                                default:
                                    switch state.page {
                                    case "home": home(state)
                                    case "vpn": vpn(state)
                                    case "zapret": zapret(state)
                                    case "routes": routing(state)
                                    case "settings": settings(state)
                                    default: EmptyView()
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 16)
                        }
                        .onAppear { if detail.isEmpty && returnToApps { scroll.scrollTo("applications", anchor: .top); returnToApps = false } }
                        .onChange(of: detail) { screen in if screen.isEmpty && returnToApps { scroll.scrollTo("applications", anchor: .top); returnToApps = false } }
                    }
                }
            } else {
                Spacer()
                ProgressView()
                Text("Запуск CustomVPN…").font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 10)
                Spacer()
            }
            if let message = model.message {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                    Text(message).font(.system(size: 11)).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button { model.message = nil } label: { Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(.plain).help("Закрыть сообщение").accessibilityLabel("Закрыть сообщение")
                }.padding(10).background(Color(nsColor: .controlBackgroundColor)).accessibilityAddTraits(.updatesFrequently)
            }
        }.frame(width: width, height: 600)
            .font(.system(size: 13)).tint(accent)
            .background(MenuPalette.adaptive(0xf1f3f5, 0x242629))
            .preferredColorScheme(model.state?.appearance == "dark" ? .dark : model.state?.appearance == "light" ? .light : nil)
            .onChange(of: model.state?.page) { _ in detail = "" }
    }
    private func navigation(_ s: NativeMenuState) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                Button { detail = ""; model.send("navigate", value: page.0) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: page.2).font(.system(size: 17))
                        Text(page.1).font(.system(size: width <= 320 ? 9 : 10, weight: s.page == page.0 ? .semibold : .regular)).lineLimit(1)
                    }.frame(maxWidth: .infinity).frame(height: 44)
                        .contentShape(Rectangle())
                        .foregroundStyle(s.page == page.0 ? accent : .secondary)
                        .background(s.page == page.0 ? accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain).help(page.1).accessibilityLabel(page.1)
                    .accessibilityAddTraits(s.page == page.0 ? .isSelected : [])
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .option)
            }
        }.padding(4)
            .background(RoundedRectangle(cornerRadius: 17).fill(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.regularMaterial)))
            .padding(.horizontal, 10).padding(.top, 10)
    }
    private func small(_ text: String) -> some View { Text(text).font(.system(size: 11)).foregroundStyle(.secondary) }
    private func iconButton(_ symbol: String, _ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 29, height: 23)
                .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(disabled).help(title).accessibilityLabel(title)
    }
    private func toggle(_ title: String, value: Bool, action: String, disabled: Bool = false) -> some View {
        Toggle(title, isOn: Binding(get: { value }, set: { model.send(action, value: $0) }))
            .labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(disabled || model.busy.contains(action)).accessibilityLabel(title)
    }
    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 6) { Text(title); Spacer(minLength: 4); control() }.frame(minHeight: 39)
    }
    private func heading<Action: View>(_ title: String, @ViewBuilder action: () -> Action) -> some View {
        HStack { Text(title).font(.system(size: 12, weight: .semibold)); Spacer(minLength: 4); action() }
    }
    private func back(_ title: String, to destination: String = "") -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { detail = destination } label: { Label("Назад", systemImage: "chevron.left").font(.system(size: 12)).contentShape(Rectangle()) }.buttonStyle(.plain).keyboardShortcut(.escape, modifiers: [])
            Text(title).font(.system(size: 14, weight: .semibold))
        }
    }
    private func home(_ s: NativeMenuState) -> some View {
        Group {
            HStack(spacing: 8) {
                if s.vpnRunning, let start = s.connectionStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        vpnPad(s, elapsed: Self.connectionTime(since: start))
                    }
                } else {
                    vpnPad(s, elapsed: s.elapsed)
                }
                servicePad("Zapret", symbol: "shield.lefthalf.filled", on: s.zapretRunning, status: !s.zapretAvailable ? "Не установлен" : !s.zapretKnown ? "Проверяю…" : s.zapretBusy ? "Применяю…" : s.zapretRunning ? "Включён" : "Выключен", subtitle: s.strategyTitle, disabled: !s.zapretAvailable || !s.zapretKnown || s.zapretBusy || s.testing, action: "zapret")
            }
            profile(s)
            MenuModeSelector(mode: s.mode, enabled: !model.busy.contains("mode")) { model.send("mode", value: $0) }.frame(height: 24)
            HStack {
                HStack { Text("System Proxy").font(.system(size: 11)); Spacer(minLength: 2); toggle("System Proxy", value: s.systemProxy, action: "systemProxy") }
                Spacer(minLength: 14)
                HStack { Text("TUN").font(.system(size: 11)); Spacer(minLength: 2); toggle("TUN", value: s.tun, action: "tun") }
            }.padding(10).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            routeControls(s)
        }
    }
    private func vpnPad(_ s: NativeMenuState, elapsed: String) -> some View {
        let subtitle = [elapsed, s.currentServer?.activeServer ?? s.currentServer?.name ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return servicePad("VPN", symbol: "globe", on: s.vpnRunning, status: s.vpnBusy ? "Применяю…" : s.vpnRunning ? "Включён" : "Выключен",
                          subtitle: s.vpnRunning ? subtitle : "Соединение остановлено", disabled: s.vpnBusy || s.currentProfile == nil, action: "vpn")
    }

    private static func connectionTime(since start: TimeInterval) -> String {
        let seconds = Int(max(0, ProcessInfo.processInfo.systemUptime - start))
        let clock = String(format: "%02d:%02d:%02d", (seconds / 3_600) % 24, (seconds / 60) % 60, seconds % 60)
        return seconds >= 86_400 ? "\(seconds / 86_400)d \(clock)" : clock
    }
    private func servicePad(_ title: String, symbol: String, on: Bool, status: String, subtitle: String, disabled: Bool, action: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(accent).frame(width: 32, height: 32).background(Color(nsColor: .controlBackgroundColor), in: Circle())
                Spacer(minLength: 3); toggle(title, value: on, action: action, disabled: disabled)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 16, weight: .semibold))
                Text(status).font(.system(size: 11))
                Text(subtitle).font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).help(subtitle)
            }
        }.padding(width <= 320 ? 10 : 12).frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? accent.opacity(0.12) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
    }
    private func profile(_ s: NativeMenuState) -> some View {
        group {
            if let p = s.currentProfile {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        small("Профиль")
                        Menu {
                            ForEach(s.profiles) { item in
                                Section {
                                    Button { model.send("profile", value: item.id) } label: {
                                        if item.id == p.id { Label(item.name, systemImage: "checkmark") } else { Text(item.name) }
                                    }
                                    if let usage = item.usage { Text(usage) }
                                    Text(item.expires)
                                    if let updated = item.updated { Text("Обновлён \(updated)") }
                                    Button("Обновить \(item.name)") { model.send("updateProfile", value: item.id) }.disabled(item.updating)
                                }
                            }
                            Divider()
                            Button("Обновить все") { model.send("updateAll") }.disabled(s.profiles.contains { $0.updating })
                            Button("Добавить профиль…") { model.send("addProfile") }
                            Button("Управление профилями…") { detail = "profiles" }
                        } label: { Text(p.name).font(.system(size: 15, weight: .semibold)).lineLimit(1) }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true).help("Выбрать профиль")
                    }
                    Spacer(minLength: 4)
                    iconButton("arrow.clockwise", "Обновить активный профиль", disabled: p.updating || model.busy.contains("updateProfile")) { model.send("updateProfile", value: p.id) }
                }.padding(.bottom, 10)
                profileUsage(p)
            } else {
                HStack {
                    if s.tools.contains(where: { $0.id == "copyInstalled" }) {
                        Button(width <= 320 ? "Скопировать" : "Скопировать профили") { model.send("tool", value: "copyInstalled") }
                            .buttonStyle(.borderedProminent).disabled(model.busy.contains("tool"))
                            .help("Скопировать профили и правила установленного CustomVPN")
                    }
                    Button { model.send("addProfile") } label: { Label("Добавить профиль", systemImage: "plus") }.buttonStyle(.bordered)
                }
            }
        }
    }
    private func profileUsage(_ p: MenuProfile) -> some View {
        VStack(spacing: 6) {
            if let usage = p.usage { HStack { Text(usage).monospacedDigit(); Spacer(minLength: 0) }.font(.system(size: 11)) }
            if let fraction = p.fraction {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(nsColor: .quaternaryLabelColor).opacity(0.3))
                        Capsule().fill(accent).frame(width: g.size.width * min(1, max(0, fraction)))
                    }
                }.frame(height: 4).accessibilityLabel("Расход трафика").accessibilityValue(p.usage ?? "")
            }
            HStack { small(p.expires); Spacer(minLength: 3); small(p.updating ? "Обновление…" : p.updated.map { "Обновлён \($0)" } ?? "Не обновлён") }.font(.system(size: 10))
        }
    }
    private func routeControls(_ s: NativeMenuState) -> some View {
        VStack(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) { Text("Автовыбор").font(.system(size: 12, weight: .semibold)); small("Zapret → VPN") }
                Spacer(minLength: 3)
                toggle("Автовыбор", value: s.automatic, action: "automatic", disabled: s.rulesBusy)
                if model.busy.contains("pingRoutes") {
                    ProgressView().controlSize(.small).frame(width: 29, height: 23).accessibilityLabel("Проверяю пути")
                } else {
                    iconButton(s.routeBusy ? "xmark" : "waveform.path.ecg", s.routeBusy ? "Отменить проверку путей" : "Проверить пути", disabled: s.testing || s.rulesBusy) { model.send("pingRoutes") }
                }
            }
            ForEach(s.routes, id: \.name) { route in
                HStack(spacing: 4) {
                    Label(route.name, systemImage: route.name == "YouTube" ? "play.rectangle.fill" : "gamecontroller.fill")
                        .font(.system(size: 11)).frame(width: width <= 320 ? 72 : 78, alignment: .leading)
                    ForEach(route.paths) { path in
                        Button { model.send("route", value: path.id, fields: ["service": route.name]) } label: {
                            HStack(spacing: 2) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(path.name).font(.system(size: 10)).lineLimit(1).minimumScaleFactor(0.75)
                                    if let slot = path.activeSlot { Text(slot).font(.system(size: 8)).foregroundStyle(.secondary) }
                                }
                                Spacer(minLength: 0)
                                Text(path.result).font(.system(size: 9)).monospacedDigit().foregroundStyle(.secondary)
                            }.padding(.horizontal, 5).frame(maxWidth: .infinity).frame(height: 31)
                                .contentShape(Rectangle())
                                .background(path.selected ? accent.opacity(0.12) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(path.selected ? accent : Color(nsColor: .separatorColor), lineWidth: path.selected ? 1.5 : 0.7) }
                                .opacity(path.available ? 1 : 0.4)
                        }.buttonStyle(.plain).disabled(!path.selectable || model.busy.contains("route"))
                            .accessibilityLabel(([route.name, path.name, path.activeSlot, path.result].compactMap { $0 }).joined(separator: ", "))
                            .accessibilityAddTraits(path.selected ? .isSelected : [])
                    }
                }
            }
            if s.mode != "rule" {
                HStack {
                    small(s.mode == "direct" ? "Трафик идёт напрямую." : "Весь трафик использует VPN.")
                    Spacer(minLength: 0); Button("By rule") { model.send("mode", value: "rule") }.controlSize(.small)
                }
            }
        }
    }
    private func vpn(_ s: NativeMenuState) -> some View {
        Group {
            let slots = s.vpnSlots ?? [MenuVpnSlot(id: "main", name: "MAIN", enabled: s.vpnRunning, profileId: s.currentProfileId, server: s.currentServer?.name, groups: s.groups)]
            ForEach(slots) { slot in
              VStack(alignment: .leading, spacing: 10) {
                row(slot.name) {
                    if s.pingingSlot == slot.id && !expandedVpnSlots.contains(slot.id) {
                        ProgressView().controlSize(.small)
                        small("Проверяю пинг…")
                    } else {
                        small(slot.id == "main" ? (s.vpnBusy && !s.nodeBusy ? "Применяю…" : s.vpnRunning ? s.elapsed : "Выключен") : slot.enabled ? (s.vpnRunning ? "Включён" : "Ожидает MAIN") : "Выключен")
                    }
                    toggle(slot.name, value: slot.enabled, action: slot.id == "main" ? "vpn" : "reserveEnabled", disabled: s.vpnBusy || s.rulesBusy || slot.profileId == nil)
                }
                Picker("Профиль \(slot.name)", selection: Binding(get: { slot.profileId ?? "" }, set: { model.send(slot.id == "main" ? "profile" : "reserveProfile", value: $0) })) {
                    Text("Выберите профиль").tag("")
                    ForEach(s.profiles) { Text($0.name).tag($0.id) }
                }.controlSize(.small).disabled(s.vpnBusy || s.rulesBusy)
                if let p = s.profiles.first(where: { $0.id == slot.profileId }) { profileUsage(p) }
                if slot.id == "reserve" && !slot.enabled {
                    small(slot.server.map { "Сервер: \($0.replacingOccurrences(of: "RESERV / ", with: ""))" } ?? "Выберите профиль и включите резерв.")
                } else {
                  DisclosureGroup(isExpanded: Binding(get: { expandedVpnSlots.contains(slot.id) }, set: { if $0 { expandedVpnSlots.insert(slot.id) } else { expandedVpnSlots.remove(slot.id) } })) {
                    vpnServers(s, slot: slot)
                  } label: { Text(slot.server.map { $0.replacingOccurrences(of: "RESERV / ", with: "") } ?? "Серверы").font(.system(size: 12)).lineLimit(1) }
                }
              }.padding(11).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1) }
            }
        }
    }
    private func vpnServers(_ s: NativeMenuState, slot: MenuVpnSlot) -> some View {
        Group {
            if slot.groups.isEmpty { small("В выбранном профиле нет серверов.") }
            ForEach(slot.groups) { g in
                let checking = s.pingingSlot == slot.id
                let doneCount = checking ? g.servers.filter { $0.delay != nil }.count : 0
                VStack(spacing: 7) {
                    heading("Серверы") {
                        if checking || (s.nodeBusy && s.pingingSlot == nil) {
                            ProgressView().controlSize(.small).accessibilityLabel("Проверяю пинг")
                            if checking, g.servers.count > 1 {
                                Text("Проверено \(doneCount) из \(g.servers.count)").font(.system(size: 11)).monospacedDigit()
                            } else {
                                small("Проверяю…")
                            }
                        } else {
                            Button("Пинг всех") { model.send("pingNodes", fields: ["slot": slot.id]) }
                                .controlSize(.small).disabled(s.nodeBusy || s.vpnBusy)
                        }
                    }.frame(minHeight: 20)
                    ForEach(Array(g.servers.enumerated()), id: \.offset) { _, node in
                        let label = vpnServerLabel(node, checking: checking && node.delay == nil)
                        if s.nodeBusy {
                            label
                        } else {
                            Button { model.send("server", value: node.name, fields: ["group": g.id, "slot": slot.id]) } label: { label }
                                .buttonStyle(.plain).disabled(!(node.selectable ?? g.selectable) || model.busy.contains("server"))
                                .help([node.name, node.activeServer].compactMap { $0 }.joined(separator: " · "))
                                .accessibilityAddTraits(node.selected ? .isSelected : [])
                        }
                    }
                }
            }
        }
    }

    private func vpnServerLabel(_ node: MenuServer, checking: Bool) -> some View {
        HStack(spacing: 8) {
            Text(node.label ?? node.name).font(.system(size: 13)).lineLimit(1)
            if let server = node.activeServer { small("· \(server)").lineLimit(1) }
            Spacer(minLength: 3)
            if checking {
                Text("Пинг…").font(.system(size: 11)).foregroundStyle(accent)
            } else if let delay = node.delay, delay != 0 {
                Text(delay < 0 ? "Тайм-аут" : "\(delay) мс").font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(delay < 0 ? MenuPalette.adaptive(0x955216, 0xefba7b) : MenuPalette.adaptive(0x26743b, 0x91d6a2))
            }
            if node.selected { Image(systemName: "checkmark").font(.system(size: 10)).foregroundStyle(accent) }
        }.padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .background(node.selected ? accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(node.selected ? accent : .clear, lineWidth: 1.5) }
    }

    private func zapret(_ s: NativeMenuState) -> some View {
        Group {
            row("Zapret") { small(!s.zapretAvailable ? "Не установлен" : !s.zapretKnown ? "Проверяю…" : s.zapretRunning ? "Включён" : "Выключен"); toggle("Zapret", value: s.zapretRunning, action: "zapret", disabled: !s.zapretAvailable || !s.zapretKnown || s.zapretBusy || s.testing) }
            group {
                row("Стратегия") {
                    Picker("Стратегия", selection: Binding(get: { s.strategy }, set: { model.send("strategy", value: $0) })) { ForEach(s.strategies) { Text($0.name).tag($0.id) } }.labelsHidden().controlSize(.small).frame(maxWidth: 190).disabled(s.zapretBusy || s.testing)
                }; Divider()
                row("IPSet") {
                    Picker("IPSet", selection: Binding(get: { s.ipset }, set: { model.send("ipset", value: $0) })) { Text("Домены и правила").tag("none"); Text("Загруженный IPSet").tag("loaded"); Text("Любые адреса").tag("any") }.labelsHidden().controlSize(.small).frame(maxWidth: 180).disabled(s.zapretBusy || s.testing)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                heading("Списки доменов и IP") { Button("Открыть") { model.send("openLists") }.controlSize(.small) }
                HStack {
                    Button("Применить списки") { model.send("applyLists") }
                    if s.zapretMaintenance != false { Button("Обновить стратегии") { model.send("updateStrategies") } }
                }.buttonStyle(.bordered).controlSize(.small).disabled(s.zapretBusy || s.testing)
            }
            VStack(alignment: .leading, spacing: 10) {
                heading("Подключения") { EmptyView() }
                HStack {
                    ForEach(s.checks, id: \.name) { check in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(check.name, systemImage: check.name == "YouTube" ? "play.rectangle.fill" : "gamecontroller.fill").font(.system(size: 11))
                            small(check.result).monospacedDigit()
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if model.busy.contains("checkConnections") {
                    HStack { ProgressView().controlSize(.small); small("Проверяю подключения…") }
                } else {
                    Button(s.checking ? "Отменить проверку" : "Проверить подключения") { model.send("checkConnections") }.buttonStyle(.bordered).disabled(s.testing || s.zapretBusy)
                }
            }
            if s.zapretMaintenance != false { VStack(alignment: .leading, spacing: 10) {
                heading("Стратегии") { EmptyView() }
                if s.testing { small(s.progress.isEmpty ? "Проверяю стратегии…" : s.progress); ProgressView().controlSize(.small) }
                Button(s.testing ? "Отменить проверку" : "Проверить все стратегии") { model.send("testStrategies") }.buttonStyle(.borderedProminent).disabled(s.checking || (s.zapretBusy && !s.testing))
                if !s.scores.isEmpty {
                    group {
                        ForEach(s.scores, id: \.name) { score in HStack { Text(score.name).font(.system(size: 11)); Spacer(minLength: 4); small(score.score).monospacedDigit(); if s.best.contains(score.name) { Image(systemName: "checkmark").font(.system(size: 10)) } }.padding(.vertical, 5) }
                        if let best = s.strategies.first(where: { s.best.contains($0.name) }), best.id != s.strategy {
                            Button("Применить: \(best.name)") { model.send("strategy", value: best.id) }.buttonStyle(.borderedProminent).controlSize(.small).disabled(s.testing || s.zapretBusy)
                        }
                    }
                }
            } }
        }
    }
    private func routing(_ s: NativeMenuState) -> some View {
        Group {
            routeControls(s)
            Button { query = ""; detail = "rules" } label: { HStack { Label("Все правила", systemImage: "list.bullet"); small("\(s.runtimeRules.count)"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 10)) }.frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            ruleGroup(s, site: true)
            ruleGroup(s, site: false).id("applications")
        }
    }
    private func edit(_ rule: MenuRule?, site: Bool) {
        draftName = site ? rule?.name ?? "" : rule?.id ?? ""
        draftRoute = rule?.route ?? "vpn"
        previousRule = rule?.id
        detail = site ? "site" : "app"
    }
    private func ruleGroup(_ s: NativeMenuState, site: Bool) -> some View {
        VStack(spacing: 8) {
            heading(site ? "Сайты" : "Приложения") {
                HStack(spacing: 5) {
                    if site { iconButton("arrow.clockwise", "Применить правила", disabled: s.rulesBusy) { model.send("applyRules") } }
                    if site { iconButton("plus", "Добавить сайт", disabled: s.rulesBusy) { edit(nil, site: true) } }
                    else {
                        Menu {
                            Button("Выбрать приложение или процесс…") { detail = "appPicker" }
                            Button("Ввести имя, путь или шаблон…") { edit(nil, site: false) }
                        } label: { Image(systemName: "plus") }.menuStyle(.borderlessButton).fixedSize().help("Добавить приложение").accessibilityLabel("Добавить приложение")
                    }
                }
            }
            group {
                if !site { row("Только эти приложения через VPN") { toggle("Только эти приложения через VPN", value: s.onlyListed, action: "onlyListed", disabled: s.rulesBusy) }.font(.system(size: 11)); Divider() }
                let rules = s.rulesForDisplay(site: site)
                ForEach(Array(rules.enumerated()), id: \.element.id) { index, rule in
                    HStack(spacing: 5) {
                        Button { edit(rule, site: site) } label: {
                            Text(rule.name).font(.system(size: 11)).lineLimit(2)
                                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(rule.id)
                        routePicker(s, site: site, selection: Binding(
                            get: { rule.route },
                            set: { route in
                                guard route != rule.route else { return }
                                model.send(site ? "saveSite" : "saveApp", value: route,
                                           fields: ["name": rule.id, "previous": rule.id])
                            }
                        ))
                        .labelsHidden().frame(width: 118)
                        .accessibilityLabel("Маршрут для \(rule.name)")
                        Button { model.send(site ? "deleteSite" : "deleteApp", value: rule.id) } label: { Image(systemName: "trash").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(.plain).foregroundStyle(.secondary).help("Удалить \(rule.name)").accessibilityLabel("Удалить \(rule.name)")
                    }.frame(minHeight: 36).disabled(s.rulesBusy)
                    if index < rules.count - 1 { Divider() }
                }
                if rules.isEmpty { small(site ? "Добавьте сайт кнопкой «+»." : "Добавьте приложение кнопкой «+».").padding(.vertical, 10) }
            }
        }
    }
    private func allRules(_ s: NativeMenuState) -> some View {
        Group {
            back("Все действующие правила")
            TextField("Домен, процесс или маршрут", text: $query).textFieldStyle(.roundedBorder).accessibilityLabel("Поиск правил")
            let filtered = s.runtimeRules.filter { query.isEmpty || "\($0.name) \($0.type) \($0.target)".localizedCaseInsensitiveContains(query) }
            small("Найдено: \(filtered.count) из \(s.runtimeRules.count)")
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(filtered.enumerated()), id: \.offset) { _, rule in
                    HStack(alignment: .top) { VStack(alignment: .leading, spacing: 3) { Text(rule.name); small(rule.type) }; Spacer(minLength: 4); small(rule.target) }.font(.system(size: 11)).padding(.vertical, 9)
                    Divider()
                }
            }
            if filtered.isEmpty { small(s.runtimeRules.isEmpty ? "Правил нет: профиль ещё не применён." : "Правила не найдены.") }
            Button("Обновить список") { model.refresh() }.controlSize(.small)
        }
    }
    private func routePicker(_ s: NativeMenuState, site: Bool, selection: Binding<String>) -> some View {
        let options = s.routeOptions(site: site)
        let current = selection.wrappedValue
        return Picker("Маршрут", selection: selection) {
            if !options.contains(where: { $0.id == current }) {
                let name = current == "reserve" ? "VPN (RESERV)" : current == "best" ? "BEST VPN" : current
                Text("\(name) · недоступен").tag(current).disabled(true)
            }
            ForEach(options) { Text($0.name).tag($0.id) }
        }.controlSize(.small)
    }
    private func ruleEditor(_ s: NativeMenuState) -> some View {
        Group {
            let site = detail == "site"
            back((previousRule == nil ? "Добавить " : "Изменить ") + (site ? "сайт" : "приложение"))
            VStack(alignment: .leading, spacing: 5) {
                Text(site ? "Домен или ссылка" : "Имя, путь или шаблон").font(.system(size: 11))
                TextField(site ? "example.com" : "curl, codex*, /Applications/Example.app", text: $draftName).textFieldStyle(.roundedBorder).disabled(!site && previousRule != nil)
            }
            routePicker(s, site: site, selection: $draftRoute)
            if draftRoute == "best" { small(site ? "Выбирает доступный VPN по странице сайта. Вход в аккаунт проверка не выполняет." : "Выбирает VPN по общей проверке сети. Для сервиса с ограничением по стране выберите RESERV.") }
            HStack {
                Button("Отмена") { detail = "" }.buttonStyle(.bordered)
                Spacer()
                Button {
                    var fields: [String: Any] = ["name": draftName]
                    if let previousRule { fields["previous"] = previousRule }
                    model.send(site ? "saveSite" : "saveApp", value: draftRoute, fields: fields) { saved in if saved { detail = "" } }
                } label: {
                    Text("Сохранить").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary).padding(.horizontal, 12).frame(height: 24)
                        .background(accent.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || s.rulesBusy || model.busy.contains(site ? "saveSite" : "saveApp"))
                    .keyboardShortcut(.return, modifiers: [])
            }
        }
    }
    private func profiles(_ s: NativeMenuState) -> some View {
        Group {
            back("Профили")
            HStack { small("\(s.profiles.count)"); Spacer(); Button("Обновить все") { model.send("updateAll") }.controlSize(.small).disabled(s.profiles.contains { $0.updating }) }
            ForEach(s.profiles) { p in
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Button { model.send("profile", value: p.id); detail = "" } label: { HStack { Text(p.name).fontWeight(.semibold); if p.id == s.currentProfileId { Image(systemName: "checkmark").foregroundStyle(accent) } }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
                        iconButton("arrow.clockwise", "Обновить \(p.name)", disabled: p.updating) { model.send("updateProfile", value: p.id) }
                    }
                    profileUsage(p)
                }.padding(11).background(p.id == s.currentProfileId ? accent.opacity(0.1) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(p.id == s.currentProfileId ? accent : Color(nsColor: .separatorColor), lineWidth: 1) }
            }
            HStack {
                Button { model.send("addProfile") } label: { Label("Добавить", systemImage: "plus") }
                Spacer(); Button("Управление") { model.send("manageProfiles") }
            }.buttonStyle(.bordered).controlSize(.small)
        }
    }
    private func settings(_ s: NativeMenuState) -> some View {
        Group {
            VStack(alignment: .leading, spacing: 12) {
                heading("Акцентный цвет") { EmptyView() }
                HStack(spacing: 0) {
                    ForEach(Array(MenuPalette.accents.enumerated()), id: \.offset) { _, choice in
                        Button { model.send("accent", value: choice.1) } label: {
                            VStack(spacing: 6) {
                                ZStack { Circle().fill(MenuPalette.color(choice.1)).frame(width: 25, height: 25); if s.accent == choice.1 { Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(nsColor: .controlBackgroundColor)) } }
                                Text(choice.0).font(.system(size: 9)).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(choice.0).accessibilityAddTraits(s.accent == choice.1 ? .isSelected : [])
                    }
                }
            }
            group {
                row("Оформление") { Picker("Оформление", selection: Binding(get: { s.appearance }, set: { model.send("appearance", value: $0) })) { Text("Системное").tag("system"); Text("Светлое").tag("light"); Text("Тёмное").tag("dark") }.labelsHidden().controlSize(.small).frame(maxWidth: 150) }
                Divider(); row("Запускать при входе") { toggle("Запускать при входе", value: s.autoLaunch, action: "autoLaunch") }
                Divider(); row("Открывать") { Picker("Открывать", selection: Binding(get: { s.startPage }, set: { model.send("startPage", value: $0) })) { ForEach(pages, id: \.0) { p in Text(p.1).tag(p.0) } }.labelsHidden().controlSize(.small).frame(maxWidth: 150) }
            }
            VStack(alignment: .leading, spacing: 8) {
                heading("Сеть") { EmptyView() }
                group {
                    row("System Proxy") { toggle("System Proxy", value: s.systemProxy, action: "systemProxy") }; Divider()
                    row("TUN") { toggle("TUN", value: s.tun, action: "tun") }
                }
            }
            Button { detail = "advanced" } label: { HStack { Text("Все настройки"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 10)) }.frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { small("CustomVPN \(version)").font(.system(size: 10)) }
        }
    }

    private func advancedSettings(_ s: NativeMenuState) -> some View {
        Group {
            back("Все настройки")
            group {
                Button { detail = "application" } label: {
                    HStack { Text("Приложение"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.secondary) }
                        .frame(maxWidth: .infinity, minHeight: 35).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider()
                ForEach(s.tools) { tool in
                    Button { model.send("tool", value: tool.id) } label: {
                        HStack { Text(tool.name); Spacer(); Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.secondary) }
                            .frame(maxWidth: .infinity, minHeight: 35).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if tool.id != s.tools.last?.id { Divider() }
                }
            }
        }
    }
    private func applicationSettings(_ s: NativeMenuState) -> some View {
        Group {
            back("Приложение", to: "advanced")
            group {
                if !s.locales.isEmpty {
                    row("Язык редакторов") {
                        Picker("Язык редакторов", selection: Binding(get: { s.locale ?? "" }, set: { model.send("locale", value: $0) })) {
                            ForEach(s.locales) { Text($0.name).tag($0.id) }
                        }.labelsHidden().controlSize(.small).frame(maxWidth: 150)
                    }
                    Divider()
                }
                appOption("Автозапуск VPN", key: "autoRun", s)
                appOption("Запускать свёрнутым", key: "silentLaunch", s)
                appOption("Проверять обновления", key: "autoCheckUpdate", s)
            }
            group {
                appOption("Свои настройки вместо профиля", key: "overrideProviderSettings", s)
                appOption("Закрывать старые соединения", key: "closeConnections", s, disabled: s.application["overrideProviderSettings"] != true)
                appOption("Сворачивать при закрытии", key: "minimizeOnExit", s, disabled: s.application["overrideProviderSettings"] != true)
                appOption("Показывать журнал", key: "openLogs", s)
                appOption("Анимация переходов", key: "isAnimateToPage", s)
                appOption("zashboard в приложении", key: "zashboardInApp", s)
                if s.application["sendDeviceHeaders"] != nil {
                    appOption("Отправлять сведения об устройстве серверу подписки", key: "sendDeviceHeaders", s)
                }
            }
        }
    }
    @ViewBuilder private func appOption(_ title: String, key: String, _ s: NativeMenuState, disabled: Bool = false) -> some View {
        if s.applicationOptions?.contains(key) != false {
            row(title) {
                Toggle(title, isOn: Binding(get: { s.application[key] == true }, set: { model.send("application", value: $0, fields: ["key": key]) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(disabled || model.busy.contains("application")).accessibilityLabel(title)
            }.font(.system(size: 11))
        }
    }
}

private struct MenuModeSelector: NSViewRepresentable {
    let mode: String
    let enabled: Bool
    let change: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(change: change) }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: ["By rule", "Global", "Direct"], trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.choose(_:)))
        control.controlSize = .small; control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel("Режим маршрутизации")
        return control
    }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        control.selectedSegment = ["rule", "global", "direct"].firstIndex(of: mode) ?? -1
        control.isEnabled = enabled; context.coordinator.change = change
    }
    final class Coordinator: NSObject {
        var change: (String) -> Void
        init(change: @escaping (String) -> Void) { self.change = change }
        @objc func choose(_ sender: NSSegmentedControl) { change(["rule", "global", "direct"][sender.selectedSegment]) }
    }
}
