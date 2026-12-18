import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flclashx/clash/core.dart';
import 'package:flclashx/common/routing.dart';
import 'package:flclashx/common/site_rules.dart';
import 'package:flclashx/common/site_dependencies.dart';
import 'package:flclashx/common/path.dart';
import 'package:flclashx/common/vpn_slots.dart';
import 'package:flclashx/common/zapret_control.dart';
import 'package:path/path.dart';

class ZapretStrategy {
  const ZapretStrategy(this.id, this.title);

  final String id;
  final String title;
}

/// Parsed `strategy-test.txt` written by test-strategies.sh.
class ZapretTestReport {
  const ZapretTestReport({
    required this.date,
    required this.scores,
    required this.best,
  });

  final String date;

  /// Strategy title -> "score/total", or "ошибка запуска".
  final Map<String, String> scores;

  /// Titles of the best strategies.
  final List<String> best;
}

/// Controls the ZapretMac LaunchDaemon using the payload bundled into the app.
/// User data (lists, selected strategy, IPSet mode) is shared with ZapretMac.
/// Strategy updates from upstream releases live in an overlay in user data and
/// are merged over the bundled payload whenever a script runs.
class Zapret {
  factory Zapret() => _instance ??= Zapret._internal();

  Zapret._internal();

  static Zapret? _instance;

  static const defaultStrategy = 'general-simple-fake';
  static const ipsetModes = ['none', 'loaded', 'any'];
  static const _releasesUrl =
      'https://api.github.com/repos/Flowseal/zapret-mac-discord-youtube/releases/latest';

  String get payloadPath => join(
        dirname(dirname(Platform.resolvedExecutable)),
        'Resources',
        'zapret',
        'Payload',
      );

  String get dataRoot => join(
        Platform.environment['HOME'] ?? '',
        'Library',
        'Application Support',
        'ZapretMac',
      );

  String get listsPath => join(dataRoot, 'lists');

  String get overlayPath => join(dataRoot, 'payload-overlay');

  bool get isAvailable =>
      Platform.isMacOS && File(join(payloadPath, 'install.sh')).existsSync();

  /// The zapret dashboard widgets get added to an existing dashboard once;
  /// removing them afterwards sticks.
  bool get dashboardWidgetsAdded =>
      _readState('customvpn-dashboard-widgets').isNotEmpty;

  set dashboardWidgetsAdded(bool value) =>
      value ? _writeState('customvpn-dashboard-widgets', 'added') : null;

  /// Automatic DIRECT-to-VPN fallback; manual service routes are independent.
  bool get routingEnabled => _readState('flclashx-routing') == 'on';

  set routingEnabled(bool value) =>
      _writeState('flclashx-routing', value ? 'on' : 'off');

  Map<String, ServicePath> get manualRoutes => {
        for (final service in zapretRoutes)
          service.name: switch (
              _readState('route-${service.name.toLowerCase()}')) {
            '' => ServicePath.zapret,
            final value => ServicePath.values.byName(value),
          },
      };

  void setManualRoute(String service, ServicePath path) {
    if (!zapretRoutes.any((route) => route.name == service)) {
      throw ArgumentError.value(service, 'service');
    }
    _writeState('route-${service.toLowerCase()}', path.name);
  }

  void useVpnRoutes() {
    for (final entry in manualRoutes.entries) {
      if (entry.value != ServicePath.vpn)
        setManualRoute(entry.key, ServicePath.vpn);
    }
  }

  String get strategy {
    final value = _readState('selected-strategy');
    return value.isEmpty ? defaultStrategy : value;
  }

  String get ipsetMode {
    final value = _readState('ipset-mode');
    return ipsetModes.contains(value) ? value : 'none';
  }

  /// Version of the strategies in use: the overlay if present, else bundled.
  String get version {
    final overlay = File(join(overlayPath, 'VERSION'));
    final file =
        overlay.existsSync() ? overlay : File(join(payloadPath, 'VERSION'));
    return file.existsSync() ? file.readAsStringSync().trim() : '';
  }

  List<ZapretStrategy> get strategies {
    final overlay = File(join(overlayPath, 'strategies.tsv'));
    final file = overlay.existsSync()
        ? overlay
        : File(join(payloadPath, 'strategies.tsv'));
    if (!file.existsSync()) return [];
    return file
        .readAsLinesSync()
        .map((line) => line.split('\t'))
        .where((parts) => parts.length == 2)
        .map((parts) => ZapretStrategy(parts[0], parts[1]))
        .toList();
  }

  Future<bool> isRunning() async {
    final result = await Process.run('/usr/bin/pgrep', ['-x', 'utunws']);
    return result.exitCode == 0;
  }

  /// Same first-run setup as ZapretMac: copy default lists, default state.
  void initUserData() {
    Directory(listsPath).createSync(recursive: true);
    final defaults = Directory(join(payloadPath, 'default-lists'));
    if (defaults.existsSync()) {
      for (final entity in defaults.listSync().whereType<File>()) {
        final target = File(join(listsPath, basename(entity.path)));
        if (!target.existsSync()) entity.copySync(target.path);
      }
    }
    if (_readState('selected-strategy').isEmpty) {
      _writeState('selected-strategy', defaultStrategy);
    }
    if (_readState('ipset-mode').isEmpty) _writeState('ipset-mode', 'none');
  }

  /// Returns an error message, or null on success.
  Future<String?> start() async {
    initUserData();
    return _applyControl(enabled: true);
  }

  /// Proxy servers of the running config (see [syncVpnServers]).
  Set<String> _proxyServers = {};
  int _vpnServersEpoch = 0;
  DateTime? _vpnServersResolvedAt;

  /// Writes the VPN servers' IPv4 addresses for run.sh, which lets traffic to
  /// them bypass zapret: with IPSet any/loaded zapret would otherwise desync
  /// the VPN tunnel itself. Picked up on the next zapret (re)start.
  Future<void> writeVpnServers() async {
    final epoch = ++_vpnServersEpoch;
    final addresses = <String>{};
    final cached = <String, List<String>>{};
    try {
      final previous = jsonDecode(_readState('vpn-server-cache.json')) as Map;
      for (final entry in previous.entries) {
        cached['${entry.key}'] = List<String>.from(entry.value as List);
      }
    } catch (_) {}
    final updated = <String, List<String>>{};
    var incomplete = false;
    final servers = _proxyServers.toList();
    Future<void> resolveServer(String server) async {
      final ip = InternetAddress.tryParse(server);
      if (ip != null) {
        if (ip.type == InternetAddressType.IPv4) addresses.add(server);
      } else {
        final resolved = await _resolveIPv4(server);
        final valid = resolved
            .where((address) =>
                InternetAddress.tryParse(address)?.type ==
                InternetAddressType.IPv4)
            .toList();
        if (valid.isEmpty && (cached[server]?.isEmpty ?? true))
          incomplete = true;
        updated[server] = valid.isNotEmpty ? valid : cached[server] ?? [];
        addresses.addAll(updated[server]!);
      }
    }

    for (var offset = 0; offset < servers.length; offset += 4) {
      await Future.wait(servers.skip(offset).take(4).map(resolveServer));
    }
    if (epoch != _vpnServersEpoch) return;
    // Keep old tunnel endpoints through failed applies and surviving connections.
    addresses.addAll(_readState('vpn-servers.txt')
        .split(RegExp(r'\s+'))
        .where((value) =>
            InternetAddress.tryParse(value)?.type == InternetAddressType.IPv4)
        .take(512));
    _writeState('vpn-server-cache.json', jsonEncode(updated));
    _writeState('vpn-servers.txt', (addresses.toList()..sort()).join('\n'));
    _vpnServersResolvedAt = incomplete ? null : DateTime.now();
  }

  /// DoH lookup: the system resolver may answer with the VPN's fake IPs.
  Future<List<String>> _resolveIPv4(String host) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      return await (() async {
        final request = await client.getUrl(
            Uri.https('1.1.1.1', '/dns-query', {'name': host, 'type': 'A'}));
        request.headers.set('accept', 'application/dns-json');
        final response = await request.close();
        if (response.statusCode != 200) return <String>[];
        final body = jsonDecode(await response.transform(utf8.decoder).join());
        return <String>[
          for (final answer in (body['Answer'] as List? ?? const []))
            if (answer is Map && answer['type'] == 1) answer['data'].toString(),
        ];
      })()
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      return [];
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> stop() async {
    final error = await _applyControl(enabled: false);
    if (error == null) useVpnRoutes();
    return error;
  }

  Future<String?> setStrategy(String id) async {
    _writeState('selected-strategy', id);
    return _restartIfRunning();
  }

  Future<String?> setIpsetMode(String mode) async {
    _writeState('ipset-mode', mode);
    return _restartIfRunning();
  }

  /// The installed controller copies and validates lists before restarting.
  Future<String?> reload() => _restartIfRunning();

  Future<String?>? _siteRulesSync;

  /// Every config apply must synchronize the daemon before direct exceptions
  /// become active. The installed marker also covers app restarts and retries.
  Future<String?> syncSiteRules() => _siteRulesSync ??=
      _syncSiteRules().whenComplete(() => _siteRulesSync = null);

  Future<String?> _syncSiteRules() async {
    if (!isAvailable || !await isRunning()) return null;
    if (_controlInstalled &&
        _control.matches(_controlSettings(enabled: true))) {
      return null;
    }
    return _restartIfRunning();
  }

  Future<String?> _restartIfRunning() async {
    if (!await isRunning()) return null;
    return _applyControl(enabled: true);
  }

  late final _control = ZapretControl(
    dataRoot: dataRoot,
    statusFile:
        File('/Library/Application Support/ZapretMac/control-status.json'),
  );

  bool get _controlInstalled {
    final revision = File(join(payloadPath, 'CONTROL_VERSION'));
    if (!revision.existsSync()) {
      throw StateError('В сборке отсутствует контроллер Zapret');
    }
    final installed =
        File('/Library/Application Support/ZapretMac/CONTROL_VERSION');
    final installedVersion =
        File('/Library/Application Support/ZapretMac/VERSION');
    return installed.existsSync() &&
        installed.readAsStringSync() == revision.readAsStringSync() &&
        installedVersion.existsSync() &&
        installedVersion.readAsStringSync().trim() == version;
  }

  Map<String, dynamic> _controlSettings({required bool enabled}) {
    final servers = File(join(dataRoot, 'vpn-servers.txt'));
    return {
      'enabled': enabled,
      'strategy': strategy,
      'ipset': ipsetMode,
      ...zapretSiteSettings(siteRules.rules,
          dependencies: siteDependencies, reserveEnabled: vpnSlots.enabled),
      'vpnServers': servers.existsSync()
          ? servers.readAsLinesSync().where((line) => line.isNotEmpty).toList()
          : <String>[],
    };
  }

  Future<String?> _installControl() =>
      _runStaged('install.sh', (payload) => [payload, dataRoot]);

  Future<String?>? _controlInstall;

  Future<String?> _ensureControlInstalled() {
    if (_controlInstalled) return Future.value();
    return _controlInstall ??=
        _installControl().whenComplete(() => _controlInstall = null);
  }

  Future<String?> _applyControl({required bool enabled}) async {
    try {
      initUserData();
      if (enabled &&
          (_vpnServersResolvedAt == null ||
              _vpnServersResolvedAt!.isBefore(
                  DateTime.now().subtract(const Duration(seconds: 30)))))
        await writeVpnServers();
      final error = await _ensureControlInstalled();
      if (error != null) return error;
      final previous = _control.status?['settings'];
      final settings = !enabled && previous is Map<String, dynamic>
          ? {...previous, 'enabled': false}
          : _controlSettings(enabled: enabled);
      await _control.apply(settings);
      return null;
    } catch (error) {
      return error.toString();
    }
  }

  /// Runs every strategy against YouTube/Discord (takes minutes) and writes
  /// the report; the previous strategy and running state are restored after.
  Future<String?> testStrategies() async {
    initUserData();
    final error = await _applyControl(enabled: await isRunning());
    if (error != null) return error;
    _deleteState('strategy-test-cancel');
    await writeVpnServers();
    final uid = await _id('-u');
    final gid = await _id('-g');
    return _runStaged(
      'test-strategies.sh',
      (payload) => [payload, dataRoot, uid, gid],
    );
  }

  void cancelTest() => _writeState('strategy-test-cancel', '1');

  String get testProgress => _readState('strategy-test-progress');

  ZapretTestReport? get testReport {
    final file = File(join(dataRoot, 'strategy-test.txt'));
    if (!file.existsSync()) return null;
    final lines = file.readAsLinesSync();
    if (lines.isEmpty) return null;
    final scores = <String, String>{};
    final best = <String>[];
    final scoreLine = RegExp(r'^(.*?)\s+(\d+/\d+)\s+\S+\s+\S+\s+\S+\s+\S+\s*$');
    final errorLine = RegExp(r'^(.*?)\s+(ошибка запуска)\s*$');
    final bestLine = RegExp(r'^Лучшая: (.*) \(\d+/\d+\)$');
    var inTable = false;
    for (final line in lines) {
      if (line.startsWith('Strategy ')) {
        inTable = true;
        continue;
      }
      final bestMatch = bestLine.firstMatch(line);
      if (bestMatch != null) {
        best.addAll(bestMatch.group(1)!.split(', '));
        continue;
      }
      if (!inTable) continue;
      final match = scoreLine.firstMatch(line) ?? errorLine.firstMatch(line);
      if (match != null) scores[match.group(1)!.trim()] = match.group(2)!;
    }
    return ZapretTestReport(date: lines.first, scores: scores, best: best);
  }

  /// Checks upstream ZapretMac releases and installs newer strategies, fake
  /// packets and default lists into the overlay. Scripts and utunws stay the
  /// bundled ones (they carry the VPN-compatible pf rules).
  /// Returns a status message.
  Future<String> updateStrategies() async {
    final client = HttpClient()..userAgent = 'FlClashX';
    final temp =
        await Directory.systemTemp.createTemp('flclashx-zapret-update-');
    try {
      final release = jsonDecode(await _get(client, _releasesUrl)) as Map;
      final tag = release['tag_name'].toString();
      if (!_isNewer(tag, version)) return 'Стратегии актуальны ($version)';
      final asset = (release['assets'] as List)
          .cast<Map>()
          .firstWhere((asset) => asset['name'].toString().endsWith('.zip'));
      final zip = File(join(temp.path, 'release.zip'));
      final request = await client
          .getUrl(Uri.parse(asset['browser_download_url'].toString()));
      final response = await request.close();
      await response.pipe(zip.openWrite());
      final unpacked = join(temp.path, 'unpacked');
      await _check(
          Process.run('/usr/bin/ditto', ['-x', '-k', zip.path, unpacked]));
      final payload = Directory(unpacked)
          .listSync(recursive: true)
          .whereType<Directory>()
          .firstWhere((dir) =>
              basename(dir.path) == 'Payload' &&
              File(join(dir.path, 'strategies.tsv')).existsSync());

      final next = Directory('$overlayPath.new');
      if (next.existsSync()) next.deleteSync(recursive: true);
      next.createSync(recursive: true);
      for (final name in ['strategies', 'default-lists']) {
        await _check(Process.run('/usr/bin/ditto',
            [join(payload.path, name), join(next.path, name)]));
      }
      File(join(payload.path, 'strategies.tsv'))
          .copySync(join(next.path, 'strategies.tsv'));
      Directory(join(next.path, 'bin')).createSync();
      for (final file in Directory(join(payload.path, 'bin'))
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.bin'))) {
        file.copySync(join(next.path, 'bin', basename(file.path)));
      }
      File(join(next.path, 'VERSION')).writeAsStringSync('$tag\n');

      final current = Directory(overlayPath);
      if (current.existsSync()) current.deleteSync(recursive: true);
      next.renameSync(overlayPath);

      if (await isRunning()) {
        final error = await start();
        if (error != null) return error;
      }
      return 'Стратегии обновлены до $tag';
    } catch (e) {
      return 'Не удалось обновить стратегии: $e';
    } finally {
      client.close();
      temp.deleteSync(recursive: true);
    }
  }

  /// Whether each service is reachable directly (through zapret, past the
  /// VPN): route name -> delay in ms, or null when it doesn't get through.
  Future<Map<String, int?>> checkServices() async {
    final results = await Future.wait(zapretRoutes.map(
      (route) => clashCore.getDelay(route.testUrl, 'DIRECT'),
    ));
    return {
      for (var i = 0; i < zapretRoutes.length; i++)
        zapretRoutes[i].name:
            (results[i].value ?? -1) > 0 ? results[i].value : null,
    };
  }

  /// Tests both transports against each service's own URL, without selecting it.
  Future<Map<String, Map<ServicePath, int?>>> checkPaths(
    Map<String, String?> vpnTargets,
  ) async {
    final result = <String, Map<ServicePath, int?>>{};
    await Future.wait(
      zapretRoutes.map((service) async {
        final vpnTarget = vpnTargets[service.name];
        final paths = <ServicePath, int?>{};
        await Future.wait(
          ServicePath.values.map((path) async {
            if (path == ServicePath.vpn && vpnTarget == null) {
              paths[path] = null;
              return;
            }
            final delay = await clashCore.getDelay(
              service.testUrl,
              path == ServicePath.zapret ? 'DIRECT' : vpnTarget!,
            );
            paths[path] = (delay.value ?? -1) > 0 ? delay.value : null;
          }),
        );
        result[service.name] = paths;
      }),
    );
    return result;
  }

  /// Re-checks DIRECT for every route so traffic switches right away instead
  /// of waiting for the next health-check interval.
  Future<void> recheckRoutes() async {
    final groups = {
      if (routingEnabled)
        for (final route in zapretRoutes) route.group,
      for (final site in siteRules.rules)
        if (site.route == SiteRoute.zapret) zapretGroupForDomain(site.domain),
    };
    for (final group in groups) {
      await clashCore.healthCheck(group);
    }
  }

  /// Records tunnel endpoints for the daemon's packet-filter exclusions.
  Future<void> syncVpnServers(Map<String, dynamic> rawConfig) async {
    if (!isAvailable) return;
    final proxies = <dynamic>[...rawConfig['proxies'] as List? ?? []];
    for (final item in (rawConfig['proxy-providers'] as Map? ?? {}).values) {
      if (item is! Map) continue;
      if (item['payload'] is List) proxies.addAll(item['payload'] as List);
      final path = item['path'];
      if (path is! String) continue;
      final file =
          File(isAbsolute(path) ? path : join(await appPath.homeDirPath, path));
      if (!await file.exists()) continue;
      final cached = await clashCore.getConfigFile(file.path);
      proxies.addAll(cached['proxies'] as List? ?? []);
    }
    final next = <String>{
      for (final proxy in proxies)
        if (proxy is Map && proxy['server'] != null) proxy['server'].toString(),
    };
    if (next.length == _proxyServers.length &&
        next.containsAll(_proxyServers) &&
        _vpnServersResolvedAt?.isAfter(
                DateTime.now().subtract(const Duration(minutes: 5))) ==
            true) return;
    _proxyServers = next;
    await writeVpnServers();
  }

  /// Runs [script] as root from a temporary copy of the bundled payload with
  /// the update overlay merged on top.
  Future<String?> _runStaged(
    String script,
    List<String> Function(String payload) arguments,
  ) async {
    final temp = await Directory.systemTemp.createTemp('flclashx-zapret-');
    try {
      final payload = join(temp.path, 'Payload');
      await _check(Process.run('/usr/bin/ditto', [payloadPath, payload]));
      if (Directory(overlayPath).existsSync()) {
        await _check(Process.run('/usr/bin/ditto', [overlayPath, payload]));
      }
      return await _runPrivileged(join(payload, script), arguments(payload));
    } catch (e) {
      return e.toString();
    } finally {
      temp.deleteSync(recursive: true);
    }
  }

  Future<String?> _runPrivileged(String script, List<String> arguments) async {
    final command =
        ['/bin/sh', script, ...arguments].map(_shellQuote).join(' ');
    final appleScript =
        'do shell script "${_appleScriptEscape('$command 2>&1')}" with administrator privileges';
    final result = await Process.run('/usr/bin/osascript', ['-e', appleScript]);
    if (result.exitCode == 0) return null;
    final output = '${result.stdout}${result.stderr}'.trim();
    return output.isEmpty ? 'zapret: ${basename(script)} failed' : output;
  }

  Future<void> _check(Future<ProcessResult> process) async {
    final result = await process;
    if (result.exitCode != 0) throw '${result.stderr}'.trim();
  }

  Future<String> _get(HttpClient client, String url) async {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode != 200) throw 'HTTP ${response.statusCode}';
    return body;
  }

  Future<String> _id(String flag) async =>
      (await Process.run('/usr/bin/id', [flag])).stdout.toString().trim();

  bool _isNewer(String candidate, String current) {
    List<int> parts(String value) => value
        .replaceFirst(RegExp('^[vV]'), '')
        .split(RegExp(r'[.-]'))
        .map((part) => int.tryParse(part) ?? 0)
        .toList();
    final a = parts(candidate);
    final b = parts(current);
    for (var i = 0; i < a.length || i < b.length; i++) {
      final x = i < a.length ? a[i] : 0;
      final y = i < b.length ? b[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }

  String _readState(String name) {
    final file = File(join(dataRoot, name));
    return file.existsSync() ? file.readAsStringSync().trim() : '';
  }

  void _writeState(String name, String value) {
    Directory(dataRoot).createSync(recursive: true);
    File(join(dataRoot, name)).writeAsStringSync('$value\n');
  }

  void _deleteState(String name) {
    final file = File(join(dataRoot, name));
    if (file.existsSync()) file.deleteSync();
  }

  String _shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

  String _appleScriptEscape(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
}

final zapret = Zapret();
