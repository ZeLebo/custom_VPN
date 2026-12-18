import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart';
import 'vpn_slots.dart';

/// Where traffic of an app goes.
enum AppRoute {
  direct('DIRECT'),
  vpn('VPN (MAIN)'),
  reserve('VPN (RESERV)'),
  best('BEST VPN'),
  block('BLOCK');

  const AppRoute(this.label);

  final String label;
}

/// Routing of one app, matched by the core with PROCESS-* rules.
///
/// [app] is an app bundle (`/Applications/Telegram.app`), an executable path
/// (`/usr/bin/curl`) or a bare process name (`curl`). Paths and names may be
/// wildcards (`codex*`, `/Users/me/.local/share/claude/versions/*`): `*` is
/// any run of characters including `/`, `?` is one character.
class AppRule {
  const AppRule({required this.app, required this.route});

  factory AppRule.fromJson(Map<String, dynamic> json) => AppRule(
        app: json['app'] as String,
        route: AppRoute.values.firstWhere(
          (route) => route.name == json['route'],
          orElse: () => AppRoute.vpn,
        ),
      );

  final String app;
  final AppRoute route;

  Map<String, dynamic> toJson() => {'app': app, 'route': route.name};

  /// `Telegram` for `/Applications/Telegram.app`; a path wildcard keeps its
  /// tail, e.g. `claude/versions/*`.
  String get name {
    if (isWildcard && app.startsWith('/')) {
      final parts = split(app);
      return joinAll(parts.sublist(parts.length > 3 ? parts.length - 3 : 1));
    }
    return basenameWithoutExtension(app);
  }

  bool get isWildcard => app.contains('*') || app.contains('?');

  bool get isBundle => app.endsWith('.app') && !isWildcard;

  /// Rule payload without the target. A bundle also covers its helper
  /// processes (`Google Chrome Helper` lives inside `Google Chrome.app`), so
  /// it is matched by path; mihomo's `*` matches `/` too.
  String get payload {
    if (isBundle) return 'PROCESS-PATH-WILDCARD,$app/*';
    if (app.startsWith('/')) {
      return isWildcard ? 'PROCESS-PATH-WILDCARD,$app' : 'PROCESS-PATH,$app';
    }
    return isWildcard ? 'PROCESS-NAME-WILDCARD,$app' : 'PROCESS-NAME,$app';
  }

  AppRule copyWith({AppRoute? route}) =>
      AppRule(app: app, route: route ?? this.route);
}

/// Per-app routing on top of the profile rules, stored outside the profile so
/// it survives subscription updates and applies to every profile.
class AppRules {
  factory AppRules() => _instance ??= AppRules._internal();

  AppRules._internal() : _file = null;

  AppRules.fromFile(File file) : _file = file;

  static AppRules? _instance;

  final File? _file;

  /// mihomo has no reliable process lookup on Android/iOS, and app paths are
  /// macOS-shaped here.
  bool get isAvailable => Platform.isMacOS;

  File get _storage =>
      _file ??
      File(
        join(
          Platform.environment['HOME'] ?? '',
          'Library',
          'Application Support',
          'CustomVPN',
          'app-rules.json',
        ),
      );

  List<AppRule>? _rules;
  bool? _onlyListed;
  void reload() {
    _rules = null;
    _onlyListed = null;
  }

  List<AppRule> get rules {
    if (_rules == null) _load();
    return List.unmodifiable(_rules!);
  }

  /// Only the listed VPN apps use the VPN; everything else goes direct.
  bool get onlyListed {
    if (_onlyListed == null) _load();
    return _onlyListed!;
  }

  set onlyListed(bool value) {
    if (_onlyListed == null) _load();
    _onlyListed = value;
    _save();
  }

  /// Adds [rule] or replaces the rule for the same app.
  void put(AppRule rule) {
    final next = [...rules];
    final index = next.indexWhere((item) => item.app == rule.app);
    if (index < 0) {
      next.add(rule);
    } else {
      next[index] = rule;
    }
    _rules = next;
    _save();
  }

  void remove(String app) {
    _rules = rules.where((rule) => rule.app != app).toList();
    _save();
  }

  void _load() {
    _rules = [];
    _onlyListed = false;
    try {
      final file = _storage;
      if (!file.existsSync()) return;
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      _onlyListed = json['onlyListed'] == true;
      _rules = [
        for (final item in (json['rules'] as List? ?? const []))
          if (item is Map<String, dynamic>) AppRule.fromJson(item),
      ];
    } catch (_) {}
  }

  void _save() {
    final file = _storage;
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(jsonEncode({
      'onlyListed': onlyListed,
      'rules': [for (final rule in rules) rule.toJson()],
    }));
  }

  /// Adds app rules above the profile. Site and service routes are added
  /// afterwards, above these rules, including when [onlyListed] is enabled.
  ///
  /// Exact rules go first, then wildcards from the longest, so `a-b-c`
  /// direct wins over `a*` through the VPN whatever the list order.
  List<dynamic> patchConfig(Map<String, dynamic> rawConfig, List<dynamic> rules,
      {List<dynamic> inferred = const []}) {
    if (!isAvailable) return [...inferred, ...rules];
    final appRules = [
      ...this.rules.where((rule) => !rule.isWildcard),
      ...this.rules.where((rule) => rule.isWildcard).toList()
        ..sort((a, b) => b.app.length.compareTo(a.app.length)),
    ];
    if (appRules.isEmpty && !onlyListed) return [...inferred, ...rules];
    final vpnTarget = vpnTargetFor(rawConfig, rules);
    final patched = [
      for (final rule in appRules)
        // commas would split the rule; no VPN group means nowhere to send it
        if (!rule.app.contains(',') &&
            (!{AppRoute.vpn, AppRoute.reserve, AppRoute.best}
                    .contains(rule.route) ||
                vpnTarget != null))
          '${rule.payload},${switch (rule.route) {
            AppRoute.vpn => vpnTarget,
            AppRoute.reserve ||
            AppRoute.best =>
              routeVpnTarget(rule.route.name, rawConfig, vpnTarget),
            AppRoute.direct => 'DIRECT',
            AppRoute.block => 'REJECT',
          }}',
    ];
    if (patched.isNotEmpty && rawConfig['find-process-mode'] == 'off') {
      rawConfig['find-process-mode'] = 'strict';
    }
    return [
      ...patched,
      ...inferred,
      if (onlyListed) 'MATCH,DIRECT' else ...rules,
    ];
  }
}

/// The profile's default VPN group, or its first selector when MATCH is direct.
String? vpnTargetFor(Map<String, dynamic> rawConfig, List<dynamic> rules) {
  for (final rule in rules.reversed) {
    final parts = rule.toString().split(',');
    if (parts.length >= 2 && parts.first.trim() == 'MATCH') {
      final target = parts[1].trim();
      if (target != 'DIRECT' && !target.startsWith('REJECT')) return target;
      break;
    }
  }
  final groups = rawConfig['proxy-groups'];
  if (groups is List) {
    for (final group in groups) {
      if (group is Map && group['name'] != null && group['type'] == 'select') {
        return group['name'].toString();
      }
    }
  }
  return null;
}

final appRules = AppRules();
