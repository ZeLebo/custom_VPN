import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'site_rules.dart';

/// Observed hosts and public health-check locations. No cookies/query strings.
class SiteDependencies {
  SiteDependencies(this.file);
  final File file;
  Map<String, dynamic>? _data;
  String? _loadError;
  String? get loadError {
    _entries;
    return _loadError;
  }

  void reload() {
    _data = null;
    _loadError = null;
  }

  Map<String, dynamic> get _entries {
    if (_data != null) return _data!;
    try {
      final raw = file.existsSync()
          ? jsonDecode(file.readAsStringSync())
          : <String, dynamic>{};
      if (raw is! Map) throw const FormatException('Неверный формат');
      for (final value in raw.values) {
        final entry = value as Map;
        List<String>.from(entry['hosts'] as List? ?? []);
        if (entry['healthUrl'] != null && entry['healthUrl'] is! String)
          throw const FormatException('Неверный URL');
      }
      return _data = Map<String, dynamic>.from(raw);
    } catch (_) {
      _loadError = 'Файл зависимостей повреждён. Обновите зависимости сайта.';
      return _data = {};
    }
  }

  static String? _publicHost(String candidate) {
    try {
      final host = normalizeSiteDomain(candidate);
      if (['.local', '.localhost', '.lan', '.internal', '.home', '.home.arpa']
          .any(host.endsWith)) return null;
      return host;
    } on FormatException {
      return null;
    }
  }

  List<String> hosts(String domain) => [
        for (final candidate in List<String>.from(
            (_entries[domain] as Map?)?['hosts'] as List? ?? []))
          if (_publicHost(candidate) case final host?) host,
      ];

  DateTime? updated(String domain) =>
      DateTime.tryParse('${(_entries[domain] as Map?)?['updated'] ?? ''}');

  String? healthUrl(String domain) {
    final raw = (_entries[domain] as Map?)?['healthUrl'] as String?;
    final uri = raw == null ? null : Uri.tryParse(raw);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.userInfo.isNotEmpty ||
        _publicHost(uri.host) == null) return null;
    if (uri.host != domain &&
        !uri.host.endsWith('.$domain') &&
        !hosts(domain).contains(uri.host)) return null;
    return Uri(
            scheme: uri.scheme,
            host: uri.host,
            port: uri.hasPort ? uri.port : null,
            path: uri.path)
        .toString();
  }

  bool isFresh(String domain) =>
      updated(domain)
          ?.isAfter(DateTime.now().subtract(const Duration(hours: 24))) ??
      false;

  Set<String> conflictingHosts(Iterable<SiteRule> rules,
      {bool reserveEnabled = true}) {
    final sites = rules.toList();
    final claims = <String, Set<String>>{};
    for (final site in sites) {
      if (site.route == SiteRoute.block ||
          !reserveEnabled && site.route == SiteRoute.reserve) continue;
      final route = site.route == SiteRoute.best && reserveEnabled
          ? 'best:${site.domain}'
          : site.route == SiteRoute.best
              ? 'vpn'
              : site.route == SiteRoute.zapret
                  ? 'zapret:${site.domain}'
                  : site.route.name;
      for (final host in hosts(site.domain)) {
        (claims[host] ??= {}).add(route);
      }
    }
    return {
      for (final entry in claims.entries)
        if (entry.value.length > 1 &&
            !sites.any((site) =>
                entry.key == site.domain ||
                entry.key.endsWith('.${site.domain}')))
          entry.key,
    };
  }

  void save(String domain, Iterable<String> candidates, {String? healthUrl}) {
    domain = normalizeSiteDomain(domain);
    final valid = <String>{};
    for (final candidate in candidates.take(512)) {
      final host = _publicHost(candidate);
      if (host != null && host != domain && !host.endsWith('.$domain'))
        valid.add(host);
    }
    if (valid.length > 128)
      throw const FormatException('Сайт запросил слишком много доменов');
    String? testUrl;
    final uri = healthUrl == null ? null : Uri.tryParse(healthUrl);
    if (uri != null &&
        {'https', 'http'}.contains(uri.scheme) &&
        uri.userInfo.isEmpty &&
        _publicHost(uri.host) != null &&
        (uri.host == domain ||
            uri.host.endsWith('.$domain') ||
            valid.contains(uri.host))) {
      testUrl = Uri(
              scheme: uri.scheme,
              host: uri.host,
              port: uri.hasPort ? uri.port : null,
              path: uri.path)
          .toString();
    }
    final next = {
      ..._entries,
      domain: {
        'hosts': valid.toList()..sort(),
        'updated': DateTime.now().toUtc().toIso8601String(),
        if (testUrl != null) 'healthUrl': testUrl,
      }
    };
    file.parent.createSync(recursive: true);
    if (loadError != null && file.existsSync())
      file.copySync(
          '${file.path}.invalid-${DateTime.now().millisecondsSinceEpoch}');
    File('${file.path}.tmp').writeAsStringSync(jsonEncode(next), flush: true);
    File('${file.path}.tmp').renameSync(file.path);
    _data = next;
    _loadError = null;
  }
}

final siteDependencies = SiteDependencies(File(p.join(
  Platform.environment['HOME'] ?? '',
  'Library',
  'Application Support',
  'CustomVPN',
  'site-dependencies.json',
)));
