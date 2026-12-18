part of 'menubar.dart';

const _nativePages = {
  PageLabel.dashboard: 'home',
  PageLabel.proxies: 'vpn',
  PageLabel.zapret: 'zapret',
  PageLabel.routing: 'routes',
  PageLabel.tools: 'settings',
};

const _nativeApplicationKeys = {
  'autoRun',
  'silentLaunch',
  'autoCheckUpdate',
  'overrideProviderSettings',
  'closeConnections',
  'minimizeOnExit',
  'openLogs',
  'isAnimateToPage',
  'zashboardInApp',
};

typedef _MenuProxyStep = ({Group group, Proxy proxy});
typedef _MenuServerRow = ({
  Proxy proxy,
  Group group,
  List<_MenuProxyStep> path,
  bool selected,
  String? activeServer,
});

extension _NativeMenuController on _MenubarViewState {
  Map<String, _MenuServerRow> _nativeServerRows({bool reserve = false}) {
    final groups = ref.read(groupsProvider);
    final mode = ref.read(patchClashConfigProvider).mode;
    final root = reserve
        ? groups.getGroup(reserveVpn)
        : mode == Mode.global
            ? groups.getGroup(GroupName.GLOBAL.name)
            : groups.getGroup(_vpnTarget ?? '') ?? _vpnGroups.firstOrNull;
    if (root == null) return {};

    final rows = <String, _MenuServerRow>{};
    final generated = _generatedVpnGroups;
    void visit(Group group, List<_MenuProxyStep> path, bool active) {
      if (group.type != GroupType.Selector) {
        final leaf = groups.resolveToLeafProxy(group.name);
        final row = (
          proxy: Proxy(name: group.name, type: group.type.value),
          group: group,
          path: path,
          selected: active,
          activeServer: leaf == group.name ? null : leaf,
        );
        if (active || !rows.containsKey(group.name)) rows[group.name] = row;
        return;
      }
      final current = group.realNow.isNotEmpty
          ? group.realNow
          : ref.read(getSelectedProxyNameProvider(group.name));
      for (final proxy in group.all) {
        if (generated.contains(proxy.name) ||
            proxy.name.startsWith('$bestVpn / ') ||
            !reserve && proxy.name.startsWith(reservePrefix)) continue;
        final nested = groups.getGroup(proxy.name);
        final selected = active && current == proxy.name;
        final next = [...path, (group: group, proxy: proxy)];
        if (nested != null) {
          if (nested.hidden != true &&
              nested.name != group.name &&
              !path.any((step) => step.group.name == nested.name)) {
            visit(nested, next, selected);
          }
        } else if (selected || !rows.containsKey(proxy.name)) {
          rows[proxy.name] = (
            proxy: proxy,
            group: group,
            path: next,
            selected: selected,
            activeServer: null,
          );
        }
      }
    }

    visit(root, [], mode != Mode.direct);
    return rows;
  }

  void _scheduleNativeState() {
    if (!nativeMenu.attached || _nativeStateScheduled) return;
    _nativeStateScheduled = true;
    scheduleMicrotask(() async {
      _nativeStateScheduled = false;
      if (!mounted || !nativeMenu.attached) return;
      try {
        await nativeMenu.publish('state', _nativeSnapshot());
      } catch (error) {
        debugPrint('Native menu state: $error');
      }
    });
  }

  Map<String, Object?> _nativeProfile(Profile profile) {
    final info = profile.subscriptionInfo;
    final limited = info != null && info.total > 0;
    return {
      'id': profile.id,
      'name': profile.label ?? profile.id,
      'updating': profile.isUpdating,
      'usage': limited
          ? '${TrafficValue(value: info.upload + info.download).show} / ${TrafficValue(value: info.total).show}'
          : null,
      'fraction': limited
          ? ((info.upload + info.download) / info.total).clamp(0, 1)
          : null,
      'expires': info == null || info.expire == 0
          ? 'Без срока действия'
          : 'До ${DateFormat('dd.MM.yyyy').format(DateTime.fromMillisecondsSinceEpoch(info.expire * 1000))}',
      'updated': profile.lastUpdateDate == null
          ? null
          : DateFormat('dd.MM HH:mm').format(profile.lastUpdateDate!),
    };
  }

  List<Map<String, Object?>> _nativeGroups(Map<String, _MenuServerRow> servers,
          {bool reserve = false}) =>
      [
        if (servers.isNotEmpty)
          {
            'id': 'servers',
            'selectable': true,
            'servers': [
              for (final row in servers.values)
                {
                  'name': row.proxy.name,
                  'label': reserve
                      ? originalReserveName(row.proxy.name)
                      : row.proxy.name,
                  'type': row.proxy.type,
                  'selected': row.selected,
                  'selectable': row.path.isNotEmpty,
                  'activeServer': row.activeServer,
                  'delay': ref.read(getDelayProvider(
                      proxyName: row.proxy.name, testUrl: row.group.testUrl)),
                }
            ],
          },
      ];

  Map<String, Object?> _nativeSnapshot() {
    final config = ref.read(patchClashConfigProvider);
    final app = ref.read(appSettingProvider);
    final theme = ref.read(themeSettingProvider);
    final runTime = ref.read(runTimeProvider);
    final rawRules = globalState.lastRuntimeConfig?['rule'] as List? ?? [];
    final servers = _nativeServerRows();
    final mainGroups = _nativeGroups(servers);
    final reserveServers = _nativeServerRows(reserve: true);
    final slots = ref.read(menuVpnSlotsProvider);
    final reserveProfile =
        ref.read(profilesProvider).getProfile(slots.profileId);
    return {
      'protocolVersion': 1,
      'revision': nativeMenu.nextRevision(),
      'initialized': ref.read(initProvider),
      'legacyVisible': nativeMenu.legacyVisible,
      'page': _nativePages[ref.read(currentPageLabelProvider)] ?? 'home',
      'vpnRunning': _vpnRunning,
      'vpnBusy': _vpnBusy,
      'elapsed': runTime == null ? '' : utils.getTimeText(runTime),
      'zapretAvailable': _zapret.isAvailable,
      'zapretKnown': _knownZapret,
      'zapretRunning': _zapretRunning,
      'zapretBusy': _zapretBusy,
      'mode': config.mode.name,
      'systemProxy': ref.read(networkSettingProvider).systemProxy,
      'tun': config.tun.enable,
      'automatic': _zapret.routingEnabled,
      'rulesBusy': _applyingRules,
      'routeBusy': _routePinging,
      'nodeBusy': _nodePinging,
      'checking': _checking,
      'testing': _testing,
      'progress': _progress,
      'strategy': _zapret.strategy,
      'strategyTitle': _strategyTitle,
      'ipset': _zapret.ipsetMode,
      'strategies': [
        for (final s in _zapret.strategies) {'id': s.id, 'name': s.title}
      ],
      'scores': [
        for (final e in _report?.scores.entries ?? <MapEntry<String, String>>[])
          {'name': e.key, 'score': e.value}
      ],
      'best': _report?.best ?? <String>[],
      'checks': [
        for (final service in zapretRoutes)
          {
            'name': service.name,
            'result': !_zapretRunning
                ? 'Сервис выключен'
                : _checking
                    ? 'Проверяю…'
                    : _checks == null
                        ? 'Не проверен'
                        : _checks![service.name] == null
                            ? 'Тайм-аут'
                            : '${_checks![service.name]} мс'
          }
      ],
      'currentProfileId': ref.read(currentProfileProvider)?.id,
      'reserveEnabled': slots.enabled,
      'dependencyBusy': _dependencyBusy,
      'dependencyMessage': _dependencyMessage ??
          slots.loadError ??
          ref.read(menuDependenciesProvider).loadError,
      'vpnSlots': [
        {
          'id': 'main',
          'name': 'MAIN',
          'enabled': _vpnRunning,
          'profileId': ref.read(currentProfileProvider)?.id,
          'server': servers.values
              .where((row) => row.selected)
              .firstOrNull
              ?.proxy
              .name,
          'groups': mainGroups
        },
        {
          'id': 'reserve',
          'name': 'RESERV',
          'enabled': slots.enabled,
          'profileId': slots.profileId,
          'server': reserveServers.values
                  .where((row) => row.selected)
                  .firstOrNull
                  ?.proxy
                  .name ??
              slots.selectedMap.values.firstOrNull,
          'groups': slots.enabled
              ? _nativeGroups(reserveServers, reserve: true)
              : <Object>[]
        },
      ],
      'siteRouteOptions': [
        for (final route in SiteRoute.values)
          if (slots.enabled && reserveProfile != null ||
              !{SiteRoute.reserve, SiteRoute.best}.contains(route))
            {'id': route.name, 'name': route.label}
      ],
      'appRouteOptions': [
        for (final route in AppRoute.values)
          if (slots.enabled && reserveProfile != null ||
              !{AppRoute.reserve, AppRoute.best}.contains(route))
            {'id': route.name, 'name': route.label}
      ],
      'profiles': [
        for (final p in ref.read(profilesProvider)) _nativeProfile(p)
      ],
      'groups': mainGroups,
      'routes': [
        for (final service in zapretRoutes)
          {
            'name': service.name,
            'paths': [
              for (final path in ServicePath.values)
                {
                  'id': path.name,
                  'name': path == ServicePath.vpn
                      ? _serviceVpnLabel(service)
                      : 'Zapret',
                  'available': path == ServicePath.zapret
                      ? _zapretRunning
                      : _vpnRunning && _vpnTarget != null,
                  'selected': _pathFor(service) == path,
                  'selectable': (path == ServicePath.zapret
                          ? _zapretRunning
                          : _vpnRunning && _vpnTarget != null) &&
                      config.mode == Mode.rule &&
                      !_zapret.routingEnabled &&
                      !_applyingRules,
                  'result': (path == ServicePath.vpn
                          ? !_vpnRunning
                          : !_zapretRunning)
                      ? 'Выкл.'
                      : _routePinging
                          ? '…'
                          : _routeChecks == null
                              ? '—'
                              : _routeChecks![service.name]?[path] == null
                                  ? 'Тайм-аут'
                                  : '${_routeChecks![service.name]![path]} мс',
                }
            ]
          }
      ],
      'sites': [
        for (final rule in _sites.rules)
          {
            'id': rule.domain,
            'name': rule.domain,
            'route': rule.route.name,
            'target': rule.route.label,
            'dependencies':
                ref.read(menuDependenciesProvider).hosts(rule.domain),
            'dependencyConflict': ref
                .read(menuDependenciesProvider)
                .conflictingHosts(_sites.rules, reserveEnabled: slots.enabled)
                .any((host) => ref
                    .read(menuDependenciesProvider)
                    .hosts(rule.domain)
                    .contains(host)),
          }
      ],
      'apps': [
        for (final rule in _apps.rules)
          {
            'id': rule.app,
            'name': rule.name,
            'route': rule.route.name,
            'target': rule.route.label
          }
      ],
      'onlyListed': _apps.onlyListed,
      'runtimeRules': [
        for (final item in rawRules)
          if (RuntimeRule.parse('$item') case final rule)
            {
              'name': rule.payload.isEmpty ? 'Остальной трафик' : rule.payload,
              'type': rule.type,
              'target': rule.target
            }
      ],
      'accent': theme.primaryColor,
      'appearance': theme.themeMode.name,
      'autoLaunch': app.autoLaunch,
      'startPage': _nativePages[app.menubarStartPage] ?? 'home',
      'application': {
        for (final key in _nativeApplicationKeys) key: app.toJson()[key]
      },
      'locale': app.locale,
      'locales': [
        {'id': '', 'name': 'Системный'},
        for (final locale in AppLocalizations.delegate.supportedLocales)
          {
            'id': locale.toString(),
            'name': switch (locale.toString()) {
              'ru' => 'Русский',
              'en' => 'English',
              'zh_CN' => '简体中文',
              'zh_TW' => '繁體中文',
              _ => locale.toString(),
            }
          },
      ],
      'tools': [
        for (final e in menuToolViews(ref).entries)
          {'id': e.key, 'name': e.value.$1}
      ],
    };
  }

  Future<Object?> _handleNativeMenu(MethodCall call) async {
    try {
      switch (call.method) {
        case 'attach':
        case 'state':
          return _nativeSnapshot();
        case 'opened':
          if (_vpnRunning && !_applyingRules && _dependencyBusy == null) {
            final stale = _sites.rules
                .where((rule) =>
                    rule.route != SiteRoute.block &&
                    rule.route != SiteRoute.direct &&
                    !ref.read(menuDependenciesProvider).isFresh(rule.domain) &&
                    (_dependencyAttempts[rule.domain]?.isBefore(DateTime.now()
                            .subtract(const Duration(minutes: 30))) ??
                        true))
                .firstOrNull;
            if (stale != null) _queueDependencyScan(stale);
          }
          if (ref.read(initProvider) &&
              ref.read(currentPageLabelProvider) == PageLabel.proxies) {
            unawaited(_pingNodes());
          }
          return _nativeSnapshot();
        case 'action':
          if (!ref.read(initProvider)) {
            throw StateError('Приложение ещё запускается');
          }
          await _nativeAction(Map<String, dynamic>.from(call.arguments as Map));
          return _nativeSnapshot();
        case 'appCatalog':
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final kind = args['kind'] as String;
          if (kind == 'apps') {
            return {
              'items': [
                for (final path in await ref.read(menuInstalledAppsProvider)())
                  {
                    'path': path,
                    'name': AppRule(app: path, route: AppRoute.vpn).name,
                    'network': false
                  }
              ]
            };
          }
          if (kind != 'processes') {
            throw const FormatException('Неизвестный список');
          }
          final epoch = ++_nativeProcessEpoch;
          final processes = await ref.read(menuProcessesProvider)();
          if (epoch == _nativeProcessEpoch) _nativeProcesses = processes;
          return {
            'items': [
              for (final process in processes)
                {
                  'path': process.path,
                  'name': process.name,
                  'network': process.network
                }
            ]
          };
        case 'processPattern':
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final paths = Set<String>.from(args['paths'] as List);
          final selected =
              _nativeProcesses.where((p) => paths.contains(p.path)).toList();
          if (selected.isEmpty || selected.length != paths.length) {
            throw const FormatException('Выберите процессы из списка');
          }
          final byPath = args['byPath'] as bool;
          final values =
              selected.map((p) => byPath ? p.path : p.name).toSet().toList();
          final pattern = (args['pattern'] as String?) ??
              (byPath
                  ? suggestPathPattern(values)
                  : suggestNamePattern(values));
          final error = pattern.trim().isEmpty
              ? 'Введите шаблон'
              : pattern.contains(',')
                  ? 'Шаблон не должен содержать запятую'
                  : isTooBroadPattern(pattern)
                      ? 'Уточните шаблон: он охватывает все процессы'
                      : null;
          final matches = error == null
              ? _nativeProcesses
                  .where(
                      (p) => wildcardMatch(pattern, byPath ? p.path : p.name))
                  .toList()
              : <RunningProcess>[];
          return {
            'pattern': pattern,
            'values': values,
            'error': error,
            'matches': [for (final p in matches) p.name],
            'extra': [
              for (final p in matches)
                if (!paths.contains(p.path)) p.name
            ]
          };
        default:
          throw MissingPluginException(
              'Unknown native menu method: ${call.method}');
      }
    } catch (error) {
      throw PlatformException(code: 'MENU_ACTION', message: error.toString());
    }
  }

  Future<void> _nativeAction(Map<String, dynamic> args) async {
    final action = args['action'] as String;
    final value = args['value'];
    switch (action) {
      case 'navigate':
        _navigate(_nativePages.entries.firstWhere((e) => e.value == value).key);
      case 'vpn':
        final enabled = value as bool;
        if (enabled != _vpnRunning) {
          await _toggleVpn();
        }
      case 'zapret':
        final enabled = value as bool;
        if (!_zapret.isAvailable || !_knownZapret || _testing) {
          throw StateError('Zapret недоступен');
        }
        if (enabled != _zapretRunning) {
          unawaited(_runZapret(enabled ? _zapret.start : _zapret.stop));
        }
      case 'mode':
        globalState.appController
            .changeMode(Mode.values.byName(value as String));
      case 'systemProxy':
        ref
            .read(networkSettingProvider.notifier)
            .updateState((s) => s.copyWith(systemProxy: value as bool));
      case 'tun':
        ref
            .read(patchClashConfigProvider.notifier)
            .updateState((s) => s.copyWith.tun(enable: value as bool));
      case 'automatic':
        await _changeRouting(() => _zapret.routingEnabled = value as bool);
      case 'route':
        final service =
            zapretRoutes.firstWhere((s) => s.name == args['service']);
        final path = ServicePath.values.byName(value as String);
        final available = path == ServicePath.zapret
            ? _zapretRunning
            : _vpnRunning && _vpnTarget != null;
        if (!available ||
            _zapret.routingEnabled ||
            ref.read(patchClashConfigProvider).mode != Mode.rule) {
          throw StateError('Этот путь сейчас недоступен');
        }
        await _changeRouting(() => _zapret.setManualRoute(service.name, path));
      case 'pingRoutes':
        if (_routePinging) {
          setState(() {
            _routeCheckEpoch++;
            _routePinging = false;
            _routeChecks = null;
          });
        } else {
          unawaited(_pingRoutes());
        }
      case 'pingNodes':
        unawaited(_pingNodes());
      case 'server':
        final row =
            _nativeServerRows(reserve: args['slot'] == 'reserve')[value];
        if (args['group'] != 'servers' || row == null || row.path.isEmpty) {
          throw StateError('Группа выбирает сервер автоматически');
        }
        _invalidateChecks();
        final profileId = ref.read(currentProfileProvider)?.id;
        try {
          for (final step in row.path.reversed) {
            if (ref.read(currentProfileProvider)?.id != profileId) break;
            if (step.group.realNow != step.proxy.name) {
              await globalState.appController.changeProxy(
                groupName: step.group.name,
                proxyName: step.proxy.name,
                requireSuccess: true,
              );
            }
            if (ref.read(currentProfileProvider)?.id != profileId) break;
            globalState.appController.updateCurrentSelectedMap(
              step.group.name,
              step.proxy.name,
            );
          }
        } finally {
          await globalState.appController.updateGroups();
        }
      case 'profile':
        final profile =
            ref.read(profilesProvider).firstWhere((p) => p.id == value);
        _pendingPingProfile = profile.id;
        ref.read(currentProfileIdProvider.notifier).value = profile.id;
      case 'reserveProfile':
        final profile =
            ref.read(profilesProvider).firstWhere((p) => p.id == value);
        await _changeRouting(
            () => ref.read(menuVpnSlotsProvider).save(profileId: profile.id));
      case 'reserveEnabled':
        final slots = ref.read(menuVpnSlotsProvider);
        if (value == true &&
            ref.read(profilesProvider).getProfile(slots.profileId) == null) {
          throw StateError('Сначала выберите профиль RESERV');
        }
        await _changeRouting(() => slots.save(enabled: value as bool));
      case 'updateProfile':
        await _updateProfile(
            ref.read(profilesProvider).firstWhere((p) => p.id == value));
      case 'updateAll':
        await globalState.appController.updateProfiles();
        await _pingNodes();
      case 'strategy':
        final strategy = _zapret.strategies.firstWhere((s) => s.id == value);
        unawaited(_runZapret(() => _zapret.setStrategy(strategy.id)));
      case 'ipset':
        if (!Zapret.ipsetModes.contains(value)) {
          throw const FormatException('Неизвестный режим IPSet');
        }
        unawaited(_runZapret(() => _zapret.setIpsetMode(value as String)));
      case 'testStrategies':
        unawaited(_testStrategies());
      case 'checkConnections':
        if (_checking) {
          setState(() {
            _routeCheckEpoch++;
            _checking = false;
            _checks = null;
          });
        } else {
          unawaited(_checkConnections());
        }
      case 'openLists':
        await Process.run('/usr/bin/open', [_zapret.listsPath]);
      case 'applyLists':
        unawaited(_runZapret(_zapret.reload));
      case 'updateStrategies':
        final result = await _zapret.updateStrategies();
        _notify(result);
      case 'saveSite':
        final rule = SiteRule(
            domain: args['name'] as String,
            route: SiteRoute.values.byName(value as String));
        await _changeRouting(() =>
            _sites.put(rule, previousDomain: args['previous'] as String?));
        _queueDependencyScan(rule);
      case 'scanSite':
        final rule = _sites.rules.firstWhere((r) => r.domain == value);
        _queueDependencyScan(rule);
      case 'deleteSite':
        await _changeRouting(() => _sites.remove(value as String));
      case 'saveApp':
        final rule = _nativeAppRule(
            args['name'] as String, AppRoute.values.byName(value as String));
        await _changeRouting(() => _apps.put(rule));
      case 'saveApps':
        final names = List<String>.from(value as List);
        if (names.isEmpty) {
          throw const FormatException('Выберите приложение или процесс');
        }
        final rules = [
          for (final name in names)
            _nativeAppRule(
                name,
                _apps.rules.where((r) => r.app == name).firstOrNull?.route ??
                    AppRoute.vpn)
        ];
        await _changeRouting(() {
          rules.forEach(_apps.put);
        });
      case 'deleteApp':
        await _changeRouting(() => _apps.remove(value as String));
      case 'onlyListed':
        await _changeRouting(() => _apps.onlyListed = value as bool);
      case 'applyRules':
        await _changeRouting(() {});
      case 'accent':
        if (!MenubarStyle.accents.values.any((c) => c.toARGB32() == value)) {
          throw const FormatException('Неизвестный акцентный цвет');
        }
        ref
            .read(themeSettingProvider.notifier)
            .updateState((s) => s.copyWith(primaryColor: value as int));
      case 'appearance':
        ref.read(themeSettingProvider.notifier).updateState((s) =>
            s.copyWith(themeMode: ThemeMode.values.byName(value as String)));
      case 'autoLaunch':
        ref
            .read(appSettingProvider.notifier)
            .updateState((s) => s.copyWith(autoLaunch: value as bool));
      case 'startPage':
        final page =
            _nativePages.entries.firstWhere((e) => e.value == value).key;
        ref
            .read(appSettingProvider.notifier)
            .updateState((s) => s.copyWith(menubarStartPage: page));
      case 'addProfile':
        _addProfile();
      case 'manageProfiles':
        _open('Профили', const ProfilesView(standalone: true));
      case 'application':
        final key = args['key'] as String;
        if (!_nativeApplicationKeys.contains(key)) {
          throw const FormatException('Неизвестная настройка');
        }
        if ((key == 'closeConnections' || key == 'minimizeOnExit') &&
            !ref.read(appSettingProvider).overrideProviderSettings) {
          throw StateError('Настройка управляется профилем');
        }
        final enabled = value as bool;
        ref.read(appSettingProvider.notifier).updateState(
            (s) => AppSettingProps.fromJson({...s.toJson(), key: enabled}));
      case 'locale':
        final locale = value as String;
        if (locale.isNotEmpty &&
            !AppLocalizations.delegate.supportedLocales
                .any((l) => l.toString() == locale)) {
          throw const FormatException('Неизвестный язык');
        }
        ref.read(appSettingProvider.notifier).updateState(
            (s) => s.copyWith(locale: locale.isEmpty ? null : locale));
      case 'tool':
        final tool = menuToolViews(ref)[value];
        if (tool == null) throw const FormatException('Неизвестный раздел');
        _open(tool.$1, tool.$2);
      default:
        throw ArgumentError('Unknown native menu action: $action');
    }
    _scheduleNativeState();
  }

  AppRule _nativeAppRule(String input, AppRoute route) {
    final name = input.trim();
    if (name.isEmpty ||
        name.contains(',') ||
        ((name.contains('*') || name.contains('?')) &&
            isTooBroadPattern(name))) {
      throw const FormatException('Уточните имя, путь или шаблон процесса');
    }
    final home = Platform.environment['HOME'];
    if (name.startsWith('~/') && home == null) {
      throw StateError('Не удалось определить домашнюю папку');
    }
    return AppRule(
        app: name.startsWith('~/') ? '$home/${name.substring(2)}' : name,
        route: route);
  }
}
