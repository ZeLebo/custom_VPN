import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

const mainVpn = 'VPN (MAIN)';
const reserveVpn = 'VPN (RESERV)';
const bestVpn = 'BEST VPN';
const reservePrefix = 'RESERV / ';
final scannerPassword = base64UrlEncode(
    List<int>.generate(24, (_) => Random.secure().nextInt(256)));
const _builtins = {'DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'COMPATIBLE'};

String reserveName(String name) =>
    _builtins.contains(name) ? name : '$reservePrefix$name';
String originalReserveName(String name) => name.startsWith(reservePrefix)
    ? name.substring(reservePrefix.length)
    : name;

/// Mihomo uses regexp2 for provider-name filters, including lookbehind.
String reserveFilterPattern(String pattern) {
  final prefix = RegExp.escape(reservePrefix).replaceAll(' ', r'\x20');
  return pattern.split('`').map((part) {
    if (RegExp(r'\(\?[a-z-]*m').hasMatch(part)) {
      throw const FormatException(
          'Многострочный фильтр резервного профиля не поддерживается');
    }
    final result = StringBuffer();
    var inClass = false;
    for (var i = 0; i < part.length; i++) {
      final char = part[i];
      if (char == r'\' && i + 1 < part.length) {
        final next = part[++i];
        result.write(!inClass && {'A', 'G'}.contains(next)
            ? '(?<=\\A$prefix)'
            : '\\$next');
      } else if (char == '[') {
        inClass = true;
        result.write(char);
      } else if (char == ']') {
        inClass = false;
        result.write(char);
      } else {
        result.write(char == '^' && !inClass ? '(?<=\\A$prefix)' : char);
      }
    }
    return '\\A$prefix(?s:.*?)(?:$result)';
  }).join('`');
}

/// The main profile remains the existing current profile, including its DNS/TUN.
class VpnSlots {
  VpnSlots(this.file);
  final File file;
  Map<String, dynamic>? _data;
  String? _loadError;
  String? get loadError {
    _settings;
    return _loadError;
  }

  void reload() {
    _data = null;
    _loadError = null;
  }

  Map<String, dynamic> get _settings {
    if (_data != null) return _data!;
    try {
      final raw = file.existsSync()
          ? jsonDecode(file.readAsStringSync())
          : <String, dynamic>{};
      if (raw is! Map ||
          raw['profileId'] != null && raw['profileId'] is! String ||
          raw['enabled'] != null && raw['enabled'] is! bool)
        throw const FormatException('Неверный формат');
      for (final value in (raw['selections'] as Map? ?? {}).values) {
        Map<String, String>.from(value as Map);
      }
      return _data = Map<String, dynamic>.from(raw);
    } catch (_) {
      _loadError =
          'Настройки RESERV повреждены. Резерв выключен; сохранённые RESERV-правила блокируются.';
      return _data = {};
    }
  }

  String? get profileId => _settings['profileId'] as String?;
  bool get enabled => _settings['enabled'] == true && profileId != null;
  Map<String, String> get selectedMap {
    final all = _settings['selections'] as Map? ?? {};
    return Map<String, String>.from(all[profileId] as Map? ?? {});
  }

  void select(String group, String proxy) {
    if (profileId == null) throw StateError('Не выбран резервный профиль');
    final all =
        Map<String, dynamic>.from(_settings['selections'] as Map? ?? {});
    all[profileId!] = {...selectedMap, group: proxy};
    _persist({..._settings, 'selections': all});
  }

  void save({String? profileId, bool? enabled}) {
    final next = {..._settings};
    if (profileId != null) next['profileId'] = profileId;
    if (enabled != null) next['enabled'] = enabled;
    _persist(next);
  }

  void _persist(Map<String, dynamic> next) {
    file.parent.createSync(recursive: true);
    final pending = File('${file.path}.tmp');
    if (loadError != null && file.existsSync())
      file.copySync(
          '${file.path}.invalid-${DateTime.now().millisecondsSinceEpoch}');
    pending.writeAsStringSync(jsonEncode(next), flush: true);
    pending.renameSync(file.path);
    _data = next;
    _loadError = null;
  }
}

final vpnSlots = VpnSlots(File(p.join(
  Platform.environment['HOME'] ?? '',
  'Library',
  'Application Support',
  'CustomVPN',
  'vpn-slots.json',
)));

/// Imports outbound definitions only. Reserve DNS, listeners and rules never
/// replace the main profile's network configuration.
void mergeReserveConfig(
  Map<String, dynamic> main,
  Map<String, dynamic> reserve,
  String mainTarget,
  String reserveTarget,
) {
  final imported = jsonDecode(jsonEncode(reserve)) as Map<String, dynamic>;
  if (mainTarget == 'GLOBAL' || reserveTarget == 'GLOBAL') {
    throw const FormatException(
        'Для двух VPN нужен профиль с отдельной VPN-группой вместо MATCH,GLOBAL');
  }
  final hasGlobal = (imported['proxy-groups'] as List? ?? [])
      .any((g) => g is Map && g['name'] == 'GLOBAL');
  if (!hasGlobal) {
    for (final item in [
      ...imported['proxies'] as List? ?? [],
      ...imported['proxy-groups'] as List? ?? [],
      ...(imported['proxy-providers'] as Map? ?? {}).values
    ]) {
      if (item is! Map) continue;
      final refs = [
        item['proxy'],
        item['dialer-proxy'],
        (item['override'] as Map?)?['dialer-proxy'],
        ...item['proxies'] as List? ?? []
      ];
      if (refs.contains('GLOBAL'))
        throw const FormatException(
            'Резервный профиль ссылается на неявный GLOBAL. Укажите VPN-группу или DIRECT.');
    }
  }
  final mainGroups = [
    for (final group in main['proxy-groups'] as List? ?? [])
      Map<String, dynamic>.from(group as Map)
  ];
  final mainProxies = List<dynamic>.from(main['proxies'] as List? ?? []);
  final providers =
      Map<String, dynamic>.from(main['proxy-providers'] as Map? ?? {});
  final names = {
    ...providers.keys,
    ..._builtins,
    'GLOBAL',
    mainVpn,
    reserveVpn,
    bestVpn,
    for (final item in [...mainGroups, ...mainProxies])
      if (item is Map && item['name'] is String) item['name'] as String,
  };
  final importedNames = <String>{};
  if (names.any((name) =>
      name.startsWith(reservePrefix) || name.startsWith('$bestVpn / '))) {
    throw const FormatException(
        'Основной профиль использует зарезервированные имена CustomVPN');
  }
  for (final item in [
    ...imported['proxies'] as List? ?? [],
    ...imported['proxy-groups'] as List? ?? [],
  ]) {
    if (item is! Map || item['name'] is! String) {
      throw const FormatException('У резервного узла или группы нет имени');
    }
    final name = reserveName(item['name'] as String);
    if (names.contains(name) || !importedNames.add(name)) {
      throw FormatException('Конфликт имени резервного VPN: $name');
    }
  }
  if (!importedNames.contains(reserveName(reserveTarget)) &&
      (imported['proxy-providers'] as Map? ?? {}).isEmpty) {
    throw const FormatException('Не найден выход резервного VPN');
  }
  for (final name in [mainVpn, reserveVpn, bestVpn]) {
    if ([...mainGroups, ...mainProxies]
        .any((item) => item is Map && item['name'] == name)) {
      throw FormatException('Имя «$name» зарезервировано CustomVPN');
    }
  }

  final reserveProviders =
      Map<String, dynamic>.from(imported['proxy-providers'] as Map? ?? {});
  for (final entry in reserveProviders.entries) {
    final name = reserveName(entry.key);
    if (providers.containsKey(name))
      throw FormatException('Конфликт provider: $name');
    final provider = Map<String, dynamic>.from(entry.value as Map);
    final override =
        Map<String, dynamic>.from(provider['override'] as Map? ?? {});
    override['additional-prefix'] =
        '$reservePrefix${override['additional-prefix'] ?? ''}';
    if (override['dialer-proxy'] is String)
      override['dialer-proxy'] =
          reserveName(override['dialer-proxy'] as String);
    provider['override'] = override;
    if (provider['proxy'] is String)
      provider['proxy'] = reserveName(provider['proxy'] as String);
    if (provider['dialer-proxy'] is String)
      provider['dialer-proxy'] =
          reserveName(provider['dialer-proxy'] as String);
    providers[name] = provider;
  }
  final reserveProxies = [
    for (final item in imported['proxies'] as List? ?? [])
      Map<String, dynamic>.from(item as Map),
  ];
  for (final proxy in reserveProxies) {
    proxy['name'] = reserveName(proxy['name'] as String);
    for (final key in ['dialer-proxy']) {
      if (proxy[key] is String) proxy[key] = reserveName(proxy[key] as String);
    }
  }
  final reserveGroups = <Map<String, dynamic>>[];
  for (final item in imported['proxy-groups'] as List? ?? []) {
    final group = Map<String, dynamic>.from(item as Map);
    for (final key in ['filter', 'exclude-filter']) {
      if (group[key] is String && (group[key] as String).isNotEmpty) {
        group[key] = reserveFilterPattern(group[key] as String);
      }
    }
    group['name'] = reserveName(group['name'] as String);
    final proxies = [
      for (final name in group['proxies'] as List? ?? []) reserveName('$name')
    ];
    final uses = [
      for (final name in group['use'] as List? ?? []) reserveName('$name')
    ];
    if (group['include-all'] == true || group['include-all-proxies'] == true) {
      proxies.addAll(reserveProxies.map((proxy) => proxy['name'] as String));
    }
    if (group['include-all'] == true ||
        group['include-all-providers'] == true) {
      uses.addAll(reserveProviders.keys.map(reserveName));
    }
    for (final key in [
      'include-all',
      'include-all-proxies',
      'include-all-providers'
    ]) {
      group.remove(key);
    }
    group['proxies'] = proxies.toSet().toList();
    if (uses.isNotEmpty) group['use'] = uses.toSet().toList();
    reserveGroups.add(group);
  }
  // Materialize the main include-all selectors before adding reserve nodes.
  for (final item in mainGroups) {
    if (item['include-all'] == true || item['include-all-proxies'] == true) {
      item['proxies'] = {
        ...item['proxies'] as List? ?? [],
        for (final proxy in mainProxies)
          if (proxy is Map) proxy['name'],
      }.toList();
    }
    if (item['include-all'] == true || item['include-all-providers'] == true) {
      item['use'] = {
        ...item['use'] as List? ?? [],
        ...providers.keys.where((name) => !name.startsWith(reservePrefix))
      }.toList();
    }
    for (final key in [
      'include-all',
      'include-all-proxies',
      'include-all-providers'
    ]) {
      item.remove(key);
    }
  }
  main['proxies'] = [...mainProxies, ...reserveProxies];
  main['proxy-providers'] = providers;
  main['proxy-groups'] = [
    ...mainGroups,
    ...reserveGroups,
    {
      'name': mainVpn,
      'type': 'select',
      'proxies': [mainTarget],
      'hidden': true
    },
    {
      'name': reserveVpn,
      'type': 'select',
      'proxies': [reserveName(reserveTarget)],
      'hidden': true
    },
    vpnBestGroup(bestVpn, 'https://www.gstatic.com/generate_204'),
  ];
}

Map<String, dynamic> vpnBestGroup(String name, String url) => {
      'name': name,
      'type': 'url-test',
      'proxies': [mainVpn, reserveVpn],
      'url': url,
      'interval': 120,
      'timeout': 5000,
      'tolerance': 100,
      'expected-status': '200-299',
      'lazy': false,
      'hidden': true,
    };

void addScannerListeners(
    Map<String, dynamic> raw, Map<String, int> ports, String mainTarget) {
  final rules = Map<String, dynamic>.from(raw['sub-rules'] as Map? ?? {});
  final listeners = List<dynamic>.from(raw['listeners'] as List? ?? []);
  for (final entry in ports.entries) {
    final name = 'CustomVPN scan ${entry.key}';
    if (rules.containsKey(name) ||
        listeners.any((item) => item is Map && item['name'] == name))
      throw const FormatException('Конфликт имени сканера');
    final target = entry.key == 'direct'
        ? 'DIRECT'
        : entry.key == 'reserve'
            ? (hasReserveVpn(raw) ? reserveVpn : 'REJECT')
            : mainTarget;
    rules[name] = [
      for (final cidr in [
        '0.0.0.0/8',
        '10.0.0.0/8',
        '100.64.0.0/10',
        '127.0.0.0/8',
        '169.254.0.0/16',
        '172.16.0.0/12',
        '192.168.0.0/16',
        '224.0.0.0/4'
      ])
        'IP-CIDR,$cidr,REJECT',
      for (final cidr in [
        '::/128',
        '::1/128',
        'fc00::/7',
        'fe80::/10',
        'ff00::/8',
        '::ffff:0:0/96',
        '64:ff9b::/104',
        '64:ff9b::a00:0/104',
        '64:ff9b::6440:0/106',
        '64:ff9b::7f00:0/104',
        '64:ff9b::a9fe:0/112',
        '64:ff9b::ac10:0/108',
        '64:ff9b::c0a8:0/112',
        '64:ff9b::e000:0/100'
      ])
        'IP-CIDR6,$cidr,REJECT',
      'MATCH,$target',
    ];
    listeners.add({
      'name': name,
      'type': 'http',
      'listen': '127.0.0.1',
      'port': entry.value,
      'rule': name,
      'users': [
        {'username': 'customvpn-scan', 'password': scannerPassword}
      ],
    });
  }
  raw['sub-rules'] = rules;
  raw['listeners'] = listeners;
}

bool hasReserveVpn(Map<String, dynamic> raw) =>
    (raw['proxy-groups'] as List? ?? [])
        .any((g) => g is Map && g['name'] == reserveVpn);

String? routeVpnTarget(
    String route, Map<String, dynamic> raw, String? mainTarget,
    {String? site, String? healthUrl}) {
  switch (route) {
    case 'reserve':
      return hasReserveVpn(raw) ? reserveVpn : 'REJECT';
    case 'best':
      if (!hasReserveVpn(raw)) return mainTarget;
      if (site == null) return bestVpn;
      final name = '$bestVpn / $site';
      final groups = raw['proxy-groups'] as List;
      if (!groups.any((g) => g is Map && g['name'] == name)) {
        groups.add(vpnBestGroup(name, healthUrl ?? 'https://$site/')
          ..['expected-status'] = '200-399');
      }
      return name;
    default:
      return mainTarget;
  }
}
