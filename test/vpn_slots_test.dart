import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flclashx/common/vpn_slots.dart';
import 'package:flclashx/common/routing.dart';
import 'package:flclashx/common/app_rules.dart';
import 'package:flclashx/common/site_rules.dart';

Map<String, dynamic> profile(String host) => {
      'dns': {
        'nameserver': [host]
      },
      'proxies': [
        {'name': 'node', 'type': 'socks5', 'server': host, 'port': 1080}
      ],
      'proxy-groups': [
        {
          'name': 'VPN',
          'type': 'select',
          'proxies': ['node']
        }
      ],
    };

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('vpn-slots-test-');
  });
  tearDown(() {
    dir.deleteSync(recursive: true);
  });
  test(
      'reserve settings and independent profile choices survive disable/reload',
      () {
    final file = File('${dir.path}/slots.json');
    final slots = VpnSlots(file);
    expect(slots.enabled, false);
    slots.save(profileId: 'a', enabled: true);
    slots.select('VPN', 'node-a');
    slots.save(profileId: 'b');
    slots.select('VPN', 'node-b');
    slots.save(profileId: 'a', enabled: false);
    final restored = VpnSlots(file);
    expect(restored.enabled, false);
    expect(restored.profileId, 'a');
    expect(restored.selectedMap, {'VPN': 'node-a'});
  });
  test('same names from two profiles remain independent and main DNS survives',
      () {
    final main = profile('main.test');
    final reserve = profile('reserve.test');
    final before = jsonEncode(reserve);
    mergeReserveConfig(main, reserve, 'VPN', 'VPN');
    expect(main['dns'], {
      'nameserver': ['main.test']
    });
    expect((main['proxies'] as List).map((p) => p['name']),
        ['node', 'RESERV / node']);
    expect(
        (main['proxy-groups'] as List)
            .firstWhere((g) => g['name'] == reserveVpn)['proxies'],
        ['RESERV / VPN']);
    expect(jsonEncode(reserve), before);
  });
  test('namespace preserves builtins and rewrites dialer dependencies', () {
    final main = profile('main.test');
    final reserve = profile('reserve.test');
    (reserve['proxies'] as List).add({
      'name': 'chained',
      'type': 'socks5',
      'server': 'other.test',
      'port': 1080,
      'dialer-proxy': 'VPN'
    });
    reserve['proxy-groups'][0]['proxies'].add('DIRECT');
    mergeReserveConfig(main, reserve, 'VPN', 'VPN');
    expect((main['proxies'] as List).last['dialer-proxy'], 'RESERV / VPN');
    expect(
        (main['proxy-groups'] as List)
            .firstWhere((g) => g['name'] == 'RESERV / VPN')['proxies'],
        ['RESERV / node', 'DIRECT']);
  });
  test('include-all cannot accidentally select the other VPN', () {
    final main = profile('main.test');
    final reserve = profile('reserve.test');
    main['proxy-groups'][0]['include-all'] = true;
    reserve['proxy-groups'][0]['include-all'] = true;
    mergeReserveConfig(main, reserve, 'VPN', 'VPN');
    expect(main['proxy-groups'][0]['proxies'], ['node']);
    expect(main['proxy-groups'][1]['proxies'], ['RESERV / node']);
    expect(main['proxy-groups'][0].containsKey('include-all'), false);
  });
  test('providers and cached paths retain their own identity', () {
    final main = profile('main.test');
    final reserve = profile('reserve.test');
    main['proxy-providers'] = {
      'pool': {'type': 'http', 'url': 'https://main.test/sub'}
    };
    reserve['proxy-providers'] = {
      'pool': {
        'type': 'http',
        'url': 'https://reserve.test/sub',
        'path': '/tmp/reserve-cache',
        'override': {'additional-prefix': 'EU '}
      }
    };
    reserve['proxy-groups'][0]['use'] = ['pool'];
    mergeReserveConfig(main, reserve, 'VPN', 'VPN');
    expect(
        main['proxy-providers']['RESERV / pool']['path'], '/tmp/reserve-cache');
    expect(
        main['proxy-providers']['RESERV / pool']['override']
            ['additional-prefix'],
        'RESERV / EU ');
    expect(main['proxy-groups'][1]['use'], ['RESERV / pool']);
  });
  test('reserved and imported name collisions fail before applying a config',
      () {
    final main = profile('main.test');
    main['proxies'].add({'name': 'RESERV / node'});
    expect(
        () => mergeReserveConfig(main, profile('reserve.test'), 'VPN', 'VPN'),
        throwsFormatException);
  });
  test('reserve rules fail closed and BEST degrades to main without reserve',
      () {
    final raw = profile('main.test');
    final apps = AppRules.fromFile(File('${dir.path}/apps.json'));
    apps.put(const AppRule(app: 'test-app', route: AppRoute.reserve));
    final rules = patchRoutingConfig(raw, ['MATCH,VPN'],
        apps: apps,
        sites: [
          SiteRule(domain: 'video.example.org', route: SiteRoute.reserve),
          SiteRule(domain: 'other.test', route: SiteRoute.best)
        ],
        zapretAvailable: false,
        zapretEnabled: false,
        automatic: false,
        manualRoutes: const {});
    expect(rules, contains('DOMAIN-SUFFIX,video.example.org,REJECT'));
    expect(rules, contains('DOMAIN-SUFFIX,other.test,VPN'));
    expect(rules, contains('PROCESS-NAME,test-app,REJECT'));
  });
  test('BEST site checks its own URL and preserves routing priority', () {
    final raw = profile('main.test');
    mergeReserveConfig(raw, profile('reserve.test'), 'VPN', 'VPN');
    final apps = AppRules.fromFile(File('${dir.path}/apps.json'))
      ..onlyListed = true;
    final rules = patchRoutingConfig(raw, ['MATCH,VPN'],
        apps: apps,
        sites: [SiteRule(domain: 'video.example.org', route: SiteRoute.best)],
        zapretAvailable: false,
        zapretEnabled: false,
        automatic: false,
        manualRoutes: const {});
    expect(rules.first, 'DOMAIN-SUFFIX,video.example.org,BEST VPN / video.example.org');
    expect(rules.last, 'MATCH,DIRECT');
    final group = (raw['proxy-groups'] as List)
        .firstWhere((g) => g['name'] == 'BEST VPN / video.example.org');
    expect(group['url'], 'https://video.example.org/');
    expect(group['proxies'], [mainVpn, reserveVpn]);
    expect(group['expected-status'], '200-399');
  });
  test(
      'corrupt reserve settings disable the slot and preserve the bad file on save',
      () {
    final file = File('${dir.path}/slots.json')..writeAsStringSync('{bad');
    final slots = VpnSlots(file);
    expect(slots.enabled, false);
    expect(slots.loadError, isNotNull);
    slots.save(profileId: 'new', enabled: true);
    expect(slots.enabled, true);
    expect(dir.listSync().where((f) => f.path.contains('.invalid-')).length, 1);
  });
  test('implicit GLOBAL cannot silently include the other VPN', () {
    final raw = profile('main.test');
    expect(
        () => mergeReserveConfig(raw, profile('reserve.test'), 'GLOBAL', 'VPN'),
        throwsFormatException);
    final reserve = profile('reserve.test');
    reserve['proxy-groups'][0]['proxies'].add('GLOBAL');
    expect(() => mergeReserveConfig(raw, reserve, 'VPN', 'VPN'),
        throwsFormatException);
  });
  test(
      'scanner listeners are authenticated and apply private-address rejection first',
      () {
    final raw = profile('main.test');
    addScannerListeners(raw, {'main': 18001}, 'VPN');
    final listener = (raw['listeners'] as List).single as Map;
    expect(listener['listen'], '127.0.0.1');
    expect(listener['users'][0]['password'], isNotEmpty);
    expect(listener.containsKey('proxy'), false);
    final rules = raw['sub-rules'][listener['rule']] as List;
    expect(rules.indexOf('IP-CIDR,127.0.0.0/8,REJECT'),
        lessThan(rules.indexOf('MATCH,VPN')));
  });
}
