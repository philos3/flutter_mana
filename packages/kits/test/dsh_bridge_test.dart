import 'package:flutter/widgets.dart';
import 'package:flutter_mana/flutter_mana.dart';
import 'package:flutter_mana_kits/dsh_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryPrefs implements ManaPreferences {
  final Map<String, Object?> _data = <String, Object?>{};

  @override
  Future<ManaSettings> load() async => const ManaSettings();

  @override
  Future<void> save(ManaSettings settings) async {}

  @override
  Object? read(String key) => _data[key];

  @override
  Future<void> write(String key, Object? value) async {
    if (value == null) {
      _data.remove(key);
    } else {
      _data[key] = value;
    }
  }

  @override
  Future<void> close() async => _data.clear();
}

void main() {
  test(
      'tracks routes, tabs, dialogs, path-only requests, ws buckets, parses and drains in O(k)',
      () {
    final bridge = ManaDshBridge(maxEvents: 100, wsBucketMs: 250);
    const t0 = 1796800000000;

    bridge.recordRoute(action: 'push', route: 'indexPage', timestampMs: t0);
    bridge.tab('Trade', depth: 0, timestampMs: t0 + 10);
    bridge.tab('Orders', depth: 1, timestampMs: t0 + 20);
    bridge.pushDialog('ConfirmDialog', timestampMs: t0 + 30);
    expect(
      bridge.currentRoute,
      equals('indexPage › Trade › Orders › ConfirmDialog'),
    );

    bridge.popDialog('ConfirmDialog', t0 + 40);
    expect(bridge.currentRoute, equals('indexPage › Trade › Orders'));

    // Path-only request sanitization
    bridge.recordRequest(
      method: 'GET',
      host: 'api.example.com',
      path: '/v1/depth?secret=123',
      status: 200,
      durationMs: 42.5,
      bytes: 12000,
      decodeMs: 3.1,
      startMs: t0 + 50,
      timestampMs: t0 + 92,
    );

    // WS throttling into 250ms buckets
    bridge.ws('ticker', bytes: 100, ms: 1.5, timestampMs: t0 + 100);
    bridge.ws('ticker', bytes: 200, ms: 4.0, timestampMs: t0 + 150);
    bridge.ws('ticker', bytes: 150, ms: 2.0, timestampMs: t0 + 400);

    // Model parse timing
    bridge.parse(
      '/v1/depth?token=abc',
      'DepthModel',
      5.25,
      timestampMs: t0 + 120,
    );

    // Frames & perf snapshot
    bridge.recordFrame(
      timestampMs: t0 + 200,
      frameNumber: 1,
      buildMs: 6.0,
      rasterMs: 4.0,
      totalMs: 10.0,
    );
    bridge.recordFrame(
      timestampMs: t0 + 220,
      frameNumber: 2,
      buildMs: 22.0,
      rasterMs: 8.0,
      totalMs: 31.0,
    );

    final perf = bridge.perfSnapshot();
    expect(perf['frameCount'], equals(2));
    expect(perf['jankCount'], equals(1));

    final drained = bridge.drain();
    expect(drained['version'], equals(1));
    final reqs =
        (drained['requests'] as List<dynamic>).cast<Map<String, dynamic>>();
    expect(reqs.length, equals(1));
    expect(reqs.first['path'], equals('/v1/depth'));

    final wsList =
        (drained['ws'] as List<dynamic>).cast<Map<String, dynamic>>();
    expect(wsList.length, equals(2));
    expect(wsList.first['n'], equals(2));
    expect(wsList.first['bytes'], equals(300));
    expect(wsList.first['max'], equals(4.0));

    final parses =
        (drained['parses'] as List<dynamic>).cast<Map<String, dynamic>>();
    expect(parses.length, equals(1));
    expect(parses.first['path'], equals('/v1/depth'));
    expect(parses.first['type'], equals('DepthModel'));

    // Rings are cleared after drain
    expect(bridge.requestCount, equals(0));
    expect(bridge.wsCount, equals(0));
    expect(bridge.frameCount, equals(0));
  });

  testWidgets(
      'ManaDshBridgePlugin renders pushed diagnoses and ManaDshExport exports tree',
      (WidgetTester tester) async {
    final bridge = ManaDshBridge();
    bridge.recordRoute(action: 'push', route: '/home');
    bridge.pushDiagnoses(<Map<String, dynamic>>[
      <String, dynamic>{
        'title': 'Jank on list scroll',
        'location': 'lib/feed.dart:88',
        'detail': 'Heavy JSON parse on UI isolate',
      },
    ]);

    final plugin = ManaDshBridgePlugin(bridge: bridge);
    expect(
      plugin.getLocalizedDisplayName(const Locale('zh')),
      equals('dsh 诊断'),
    );
    expect(
      plugin.getLocalizedDisplayName(const Locale('en')),
      equals('DSH Diagnostics'),
    );

    final controller = ManaController(
      plugins: <ManaPluggable>[plugin],
      preferences: _MemoryPrefs(),
    );
    bridge.attachController(controller);

    await tester.pumpWidget(
      ManaWidget(
        controller: controller,
        child: const Directionality(
          textDirection: TextDirection.ltr,
          child: Text('HostApp'),
        ),
      ),
    );
    await tester.pump();

    final tree = ManaDshExport.exportTree();
    expect(tree['schema'], equals('dsh.renderTree/1'));
    final nodes = (tree['nodes'] as List<dynamic>).cast<Map<String, dynamic>>();
    expect(
      nodes.any((Map<String, dynamic> n) => n['text'] == 'HostApp'),
      isTrue,
    );

    await controller.activatePlugin(plugin.name);
    await tester.pump();
    expect(find.text('Jank on list scroll'), findsOneWidget);

    await controller.close();
  });
}
