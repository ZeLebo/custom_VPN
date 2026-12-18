import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flclashx/common/site_dependencies.dart';
import 'package:flclashx/common/site_rules.dart';
import 'package:flclashx/common/app_rules.dart';
import 'package:flclashx/common/routing.dart';

void main() {
  late Directory temp;
  late SiteDependencies dependencies;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('site-dependencies-test-');
    dependencies = SiteDependencies(File('${temp.path}/dependencies.json'));
  });
  tearDown(() => temp.deleteSync(recursive: true));
  test(
      'stores only normalized hosts and excludes private addresses and local names',
      () {
    dependencies.save('video.example.org', [
      'https://image.example.net/x?TOKEN=secret',
      'image.example.net',
      'video.example.org',
      'www.video.example.org',
      '127.0.0.1',
      '[::1]',
      'router.local',
      'service.internal',
      'invalid,DIRECT'
    ]);
    expect(dependencies.hosts('video.example.org'), ['image.example.net']);
    expect(dependencies.file.readAsStringSync(), isNot(contains('TOKEN')));
    expect(dependencies.isFresh('video.example.org'), true);
    expect(SiteDependencies(dependencies.file).hosts('video.example.org'),
        ['image.example.net']);
  });
  test(
      'dependency route beats app catch-all and explicit domain beats dependency',
      () {
    dependencies.save('video.example.org', ['image.example.net', 'cdn.example.net']);
    final raw = <String, dynamic>{
      'proxy-groups': [
        {
          'name': 'VPN',
          'type': 'select',
          'proxies': ['node']
        }
      ]
    };
    final apps = AppRules.fromFile(File('${temp.path}/apps.json'))
      ..onlyListed = true;
    final rules = patchRoutingConfig(raw, ['MATCH,VPN'],
        apps: apps,
        sites: [
          SiteRule(domain: 'video.example.org', route: SiteRoute.vpn),
          SiteRule(domain: 'image.example.net', route: SiteRoute.direct)
        ],
        zapretAvailable: false,
        zapretEnabled: false,
        automatic: false,
        manualRoutes: const {},
        dependencies: dependencies);
    expect(rules.indexOf('DOMAIN-SUFFIX,image.example.net,DIRECT'),
        lessThan(rules.indexOf('DOMAIN,image.example.net,VPN')));
    expect(rules.indexOf('DOMAIN,cdn.example.net,VPN'),
        lessThan(rules.indexOf('MATCH,DIRECT')));
  });
  test('oversized result cannot replace the previous working dependency list',
      () {
    dependencies.save('video.example.org', ['image.example.net']);
    expect(
        () => dependencies.save(
            'video.example.org', List.generate(129, (i) => 'host$i.example.com')),
        throwsFormatException);
    expect(dependencies.hosts('video.example.org'), ['image.example.net']);
  });
  test('shared hosts with conflicting routes require an explicit rule', () {
    dependencies.save('first.test', ['image.example.net']);
    dependencies.save('second.test', ['image.example.net']);
    final rules = [
      SiteRule(domain: 'first.test', route: SiteRoute.vpn),
      SiteRule(domain: 'second.test', route: SiteRoute.direct)
    ];
    expect(dependencies.conflictingHosts(rules), {'image.example.net'});
    expect(
        dependencies.conflictingHosts([
          ...rules,
          SiteRule(domain: 'image.example.net', route: SiteRoute.vpn)
        ]),
        isEmpty);
  });
  test('learned final page is sanitized and used for site health checks', () {
    dependencies.save('video.example.org', ['image.example.net'],
        healthUrl: 'https://video.example.org/home?TOKEN=secret#x');
    expect(dependencies.healthUrl('video.example.org'),
        startsWith('https://video.example.org/home'));
    expect(dependencies.file.readAsStringSync(), isNot(contains('TOKEN')));
    dependencies.save('video.example.org', [], healthUrl: 'file:///tmp/private');
    expect(dependencies.healthUrl('video.example.org'), isNull);
  });
  test('reserve-off does not block shared dependencies globally', () {
    dependencies.save('video.example.org', ['image.example.net']);
    final raw = <String, dynamic>{
      'proxy-groups': [
        {
          'name': 'VPN',
          'type': 'select',
          'proxies': ['node']
        }
      ]
    };
    final apps = AppRules.fromFile(File('${temp.path}/apps.json'));
    final result = patchRoutingConfig(raw, ['MATCH,VPN'],
        apps: apps,
        sites: [SiteRule(domain: 'video.example.org', route: SiteRoute.reserve)],
        zapretAvailable: false,
        zapretEnabled: false,
        automatic: false,
        manualRoutes: const {},
        dependencies: dependencies);
    expect(result, contains('DOMAIN-SUFFIX,video.example.org,REJECT'));
    expect(
        result.where((r) => r.toString().contains('image.example.net')), isEmpty);
  });
  test('controller understands new VPN routes and inferred Zapret hosts', () {
    dependencies.save('video.example.org', ['image.example.net']);
    final config = zapretSiteSettings(
        [SiteRule(domain: 'video.example.org', route: SiteRoute.best)]);
    expect((config['sites'] as List).single['route'], 'vpn');
    final expanded = zapretSiteSettings(
        [SiteRule(domain: 'video.example.org', route: SiteRoute.zapret)],
        dependencies: dependencies);
    expect(expanded['customHosts'], contains('image.example.net'));
    expect((expanded['sites'] as List).last,
        {'host': 'image.example.net', 'exact': true, 'route': 'zapret'});
  });
  test('different per-site Zapret groups cannot claim the same dependency', () {
    dependencies.save('first.test', ['cdn.example.com']);
    dependencies.save('second.test', ['cdn.example.com']);
    final rules = [
      SiteRule(domain: 'first.test', route: SiteRoute.zapret),
      SiteRule(domain: 'second.test', route: SiteRoute.zapret)
    ];
    expect(dependencies.conflictingHosts(rules), {'cdn.example.com'});
    final config = zapretSiteSettings(rules, dependencies: dependencies);
    expect(
        (config['sites'] as List)
            .where((entry) => entry['host'] == 'cdn.example.com'),
        isEmpty);
    expect(config['customHosts'], isNot(contains('cdn.example.com')));
  });
  test(
      'corrupt dependency storage is recoverable without losing the original file',
      () {
    dependencies.file.writeAsStringSync('{bad');
    expect(dependencies.hosts('video.example.org'), isEmpty);
    expect(dependencies.loadError, isNotNull);
    dependencies.save('video.example.org', ['image.example.net']);
    expect(dependencies.hosts('video.example.org'), ['image.example.net']);
    expect(
        temp.listSync().where((f) => f.path.contains('.invalid-')).length, 1);
  });
}
