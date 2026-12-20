import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io' show ProcessInfo;
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:dsh_design_export/dsh_design_export.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_mana/flutter_mana.dart';

import '../mana_dio_inspector/mana_dio_collector.dart';
import '../mana_log_viewer/mana_log_collector.dart';

/// Thin wrapper over `package:dsh_design_export` using the `ext.mana.dsh`
/// VM service extension prefix.
abstract final class ManaDshExport {
  static const String prefix = 'ext.mana.dsh';

  static Map<String, dynamic> exportTree({
    int maxNodes = 8000,
    bool includeHidden = false,
    DshComponentPredicate? isComponent,
    DshPropsExtractor? extractProps,
    Element? rootElement,
  }) =>
      DshDesignExport.exportTree(
        maxNodes: maxNodes,
        includeHidden: includeHidden,
        isComponent: isComponent,
        extractProps: extractProps,
        rootElement: rootElement,
      );

  static void registerServiceExtensions({
    String prefix = ManaDshExport.prefix,
    DshNavigator? navigator,
    DshComponentPredicate? isComponent,
    DshPropsExtractor? extractProps,
  }) =>
      DshDesignExport.registerServiceExtensions(
        prefix: prefix,
        navigator: navigator,
        isComponent: isComponent,
        extractProps: extractProps,
      );
}

class _WsBucket {
  _WsBucket(this.channel, this.startMs);
  final String channel;
  final int startMs;
  int endMs = 0;
  int count = 0;
  int bytes = 0;
  double totalMs = 0;
  double maxMs = 0;

  Map<String, dynamic> toJson() => <String, dynamic>{
        't': endMs == 0 ? startMs : endMs,
        'start': startMs,
        'ch': channel,
        'n': count,
        'bytes': bytes,
        'ms': _r2(totalMs),
        'max': _r2(maxMs),
      };
}

/// NavigatorObserver that feeds route pushes, pops, replacements and dialogs
/// into [ManaDshBridge].
class ManaDshRouteObserver extends NavigatorObserver {
  ManaDshRouteObserver(this.bridge);

  final ManaDshBridge bridge;

  static String _labelFor(Route<dynamic>? route) {
    if (route == null) return '';
    final name = route.settings.name;
    if (name != null && name.isNotEmpty) return name;
    return route.runtimeType.toString();
  }

  static bool _isDialogOrSheet(Route<dynamic> route) {
    return route is PopupRoute;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    final label = _labelFor(route);
    final prev = _labelFor(previousRoute);
    if (_isDialogOrSheet(route)) {
      bridge.pushDialog(label);
    } else {
      bridge.recordRoute(
        action: 'push',
        route: label,
        from: prev.isEmpty ? null : prev,
      );
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    final label = _labelFor(route);
    final prev = _labelFor(previousRoute);
    if (_isDialogOrSheet(route)) {
      bridge.popDialog(label);
    } else {
      bridge.recordRoute(
        action: 'pop',
        route: prev.isEmpty ? '/' : prev,
        from: label.isEmpty ? null : label,
      );
    }
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    final label = _labelFor(newRoute);
    final prev = _labelFor(oldRoute);
    bridge.recordRoute(
      action: 'replace',
      route: label.isEmpty ? '/' : label,
      from: prev.isEmpty ? null : prev,
    );
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    final label = _labelFor(route);
    if (_isDialogOrSheet(route)) {
      bridge.popDialog(label);
    } else {
      bridge.recordRoute(
        action: 'remove',
        route: _labelFor(previousRoute),
        from: label.isEmpty ? null : label,
      );
    }
  }
}

/// Core DSH VM service bridge for `flutter_mana`.
///
/// Captures bounded rings of route transitions (including tabs & dialogs),
/// path-only Dio requests, logs, frame timings, throttled WebSocket traffic,
/// and response-to-model parse durations, and exposes them via `ext.mana.dsh.*`.
class ManaDshBridge extends ChangeNotifier {
  ManaDshBridge({
    this.maxEvents = 2000,
    this.wsBucketMs = 250,
    this.pluginName = 'mana_dsh_bridge',
  }) : _startedAtMs = DateTime.now().millisecondsSinceEpoch;

  static final ManaDshBridge instance = ManaDshBridge();
  static const int protocolVersion = 1;
  static const String defaultPrefix = 'ext.mana.dsh';

  final int maxEvents;
  final int wsBucketMs;
  final String pluginName;
  final int _startedAtMs;

  final ListQueue<Map<String, dynamic>> _routes =
      ListQueue<Map<String, dynamic>>();
  final ListQueue<Map<String, dynamic>> _requests =
      ListQueue<Map<String, dynamic>>();
  final ListQueue<Map<String, dynamic>> _logs =
      ListQueue<Map<String, dynamic>>();
  final ListQueue<List<num?>> _frames = ListQueue<List<num?>>();
  final ListQueue<Map<String, dynamic>> _ws = ListQueue<Map<String, dynamic>>();
  final ListQueue<Map<String, dynamic>> _parses =
      ListQueue<Map<String, dynamic>>();
  final Map<String, _WsBucket> _openWsBuckets = <String, _WsBucket>{};

  final List<String> _routeStack = <String>[];
  final List<String> _tabs = <String>[];
  final List<String> _dialogs = <String>[];
  final List<Map<String, dynamic>> _diagnoses = <Map<String, dynamic>>[];

  String? _route0;
  int _lost = 0;
  int _resets = 0;
  double _appSelfMs = 0;
  double _appExtMs = 0;
  int _appCalls = 0;
  bool _timingsAttached = false;
  VoidCallback? _logDetach;

  ManaController? _controller;
  DshNavigator? _navigator;
  DshComponentPredicate? _isComponent;
  DshPropsExtractor? _extractProps;

  static final Set<String> _registeredExtensions = <String>{};

  late final ManaDshRouteObserver routeObserver = ManaDshRouteObserver(this);

  /// Current composite route including active tabs and open dialogs/sheets,
  /// e.g. `home › Trade › Orders › DialogRoute`.
  String get currentRoute {
    final parts = <String>[
      if (_routeStack.isNotEmpty) _routeStack.last else _route0 ?? '/',
      ..._tabs,
      ..._dialogs,
    ];
    return parts.join(' › ');
  }

  List<Map<String, dynamic>> get diagnoses =>
      List<Map<String, dynamic>>.unmodifiable(_diagnoses);

  int get routeCount => _routes.length;
  int get requestCount => _requests.length;
  int get logCount => _logs.length;
  int get frameCount => _frames.length;
  int get wsCount => _ws.length + _openWsBuckets.length;
  int get parseCount => _parses.length;

  void attachController(ManaController? controller) {
    _controller = controller;
  }

  void attachNavigator(DshNavigator? navigator) {
    _navigator = navigator;
  }

  void configureDesignExport({
    DshComponentPredicate? isComponent,
    DshPropsExtractor? extractProps,
  }) {
    _isComponent = isComponent;
    _extractProps = extractProps;
  }

  /// Attaches [SchedulerBinding.instance.addTimingsCallback] to capture in-app
  /// frame build/raster/total durations.
  void startFrameCapture() {
    if (_timingsAttached) return;
    _timingsAttached = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
  }

  void stopFrameCapture() {
    if (!_timingsAttached) return;
    _timingsAttached = false;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
  }

  void _onTimings(List<FrameTiming> timings) {
    final sw = Stopwatch()..start();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final t in timings) {
      final buildMs = _r2(t.buildDuration.inMicroseconds / 1000.0);
      final rasterMs = _r2(t.rasterDuration.inMicroseconds / 1000.0);
      final totalMs = _r2(t.totalSpan.inMicroseconds / 1000.0);
      recordFrame(
        timestampMs: now,
        frameNumber: t.frameNumber,
        buildMs: buildMs,
        rasterMs: rasterMs,
        totalMs: totalMs,
      );
    }
    sw.stop();
    _appSelfMs += sw.elapsedMicroseconds / 1000.0;
  }

  /// Attaches a [ManaLogCollector] so captured logs are mirrored into the
  /// bridge ring buffer.
  void attachLogCollector(ManaLogCollector collector) {
    _logDetach?.call();
    var lastSeen = collector.data.length;
    void listener() {
      final items = collector.data;
      if (items.length < lastSeen) {
        lastSeen = 0;
      }
      while (lastSeen < items.length) {
        final ev = items[lastSeen++];
        recordLog(
          level: ev.level.name,
          message: ev.lines.isNotEmpty
              ? ev.lines.join('\n')
              : ev.origin.message.toString(),
          timestampMs: ev.origin.time.millisecondsSinceEpoch,
        );
      }
    }

    collector.addListener(listener);
    _logDetach = () => collector.removeListener(listener);
  }

  /// Instruments a [Dio] instance with a lightweight path-only interceptor
  /// (never recording query strings, headers, or request/response bodies).
  Interceptor instrumentDio(Dio dio, {ManaDioCollector? collector}) {
    final interceptor = InterceptorsWrapper(
      onRequest: (RequestOptions options, RequestInterceptorHandler handler) {
        options.extra['__dshStartMs'] = DateTime.now().millisecondsSinceEpoch;
        handler.next(options);
      },
      onResponse: (Response<dynamic> response, ResponseInterceptorHandler handler) {
        _captureDio(response.requestOptions, response: response);
        handler.next(response);
      },
      onError: (DioException err, ErrorInterceptorHandler handler) {
        _captureDio(err.requestOptions, response: err.response);
        handler.next(err);
      },
    );
    dio.interceptors.add(interceptor);
    if (collector != null && !dio.interceptors.contains(collector)) {
      dio.interceptors.add(collector);
    }
    return interceptor;
  }

  void _captureDio(RequestOptions options, {Response<dynamic>? response}) {
    final sw = Stopwatch()..start();
    final now = DateTime.now().millisecondsSinceEpoch;
    final start = (options.extra['__dshStartMs'] as int?) ?? now;
    final uri = options.uri;
    final bytes = _estimateBytes(response?.data);
    recordRequest(
      timestampMs: now,
      startMs: start,
      method: options.method,
      host: uri.host.isEmpty ? null : uri.host,
      path: uri.path.isEmpty ? '/' : uri.path,
      status: response?.statusCode,
      durationMs: (now - start).toDouble(),
      bytes: bytes,
    );
    sw.stop();
    _appSelfMs += sw.elapsedMicroseconds / 1000.0;
  }

  static int? _estimateBytes(Object? data) {
    if (data == null) return null;
    if (data is List<int>) return data.length;
    if (data is String) return data.length;
    return null;
  }

  void recordRoute({
    required String action,
    required String route,
    String? from,
    int? timestampMs,
  }) {
    final t = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    if (action == 'push' || action == 'replace') {
      if (action == 'replace' && _routeStack.isNotEmpty) {
        _routeStack.removeLast();
      }
      if (route.isNotEmpty) _routeStack.add(route);
      _tabs.clear();
      _dialogs.clear();
    } else if (action == 'pop') {
      if (_routeStack.length > 1) _routeStack.removeLast();
      _dialogs.clear();
    }
    _route0 ??= currentRoute;
    _pushBounded(_routes, <String, dynamic>{
      't': t,
      'a': action,
      'route': currentRoute,
      if (from != null && from.isNotEmpty) 'from': from,
    });
    notifyListeners();
  }

  /// Updates the active tab segment at [depth] (0 = primary tab bar,
  /// 1 = nested sub-tab) and records a `tab` route event.
  void tab(String name, {int depth = 0, int? timestampMs}) {
    final prev = currentRoute;
    while (_tabs.length > depth) {
      _tabs.removeLast();
    }
    if (name.isNotEmpty) {
      _tabs.add(name);
    }
    _route0 ??= currentRoute;
    _pushBounded(_routes, <String, dynamic>{
      't': timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      'a': 'tab',
      'route': currentRoute,
      'from': prev,
    });
    notifyListeners();
  }

  /// Records a dialog or modal sheet pushed on top of the current route.
  void pushDialog(String name, {int? timestampMs}) {
    final prev = currentRoute;
    _dialogs.add(name.isEmpty ? 'Dialog' : name);
    _route0 ??= currentRoute;
    _pushBounded(_routes, <String, dynamic>{
      't': timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      'a': 'dialog_push',
      'route': currentRoute,
      'from': prev,
    });
    notifyListeners();
  }

  /// Records a dialog or modal sheet dismissed from the current route.
  void popDialog([String? name, int? timestampMs]) {
    final prev = currentRoute;
    if (name != null && _dialogs.contains(name)) {
      _dialogs.remove(name);
    } else if (_dialogs.isNotEmpty) {
      _dialogs.removeLast();
    }
    _pushBounded(_routes, <String, dynamic>{
      't': timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      'a': 'dialog_pop',
      'route': currentRoute,
      'from': prev,
    });
    notifyListeners();
  }

  void recordRequest({
    required String method,
    required String path,
    String? host,
    int? status,
    double? durationMs,
    int? bytes,
    double? decodeMs,
    int? startMs,
    int? timestampMs,
  }) {
    final t = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    // Strip query string if caller passed a raw path.
    final qIdx = path.indexOf('?');
    final cleanPath = qIdx >= 0 ? path.substring(0, qIdx) : path;
    _pushBounded(_requests, <String, dynamic>{
      't': t,
      'start': ?startMs,
      'm': method,
      if (host != null && host.isNotEmpty) 'host': host,
      'path': cleanPath,
      's': ?status,
      if (durationMs != null) 'ms': _r2(durationMs),
      'bytes': ?bytes,
      if (decodeMs != null) 'dec': _r2(decodeMs),
    });
  }

  void recordLog({
    required String message,
    String level = 'debug',
    int? timestampMs,
  }) {
    final trimmed = message.length > 300 ? message.substring(0, 300) : message;
    _pushBounded(_logs, <String, dynamic>{
      't': timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      'lv': level,
      'msg': trimmed,
    });
  }

  void recordFrame({
    int? timestampMs,
    int? frameNumber,
    double? buildMs,
    double? rasterMs,
    double? totalMs,
  }) {
    _pushBounded(_frames, <num?>[
      timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      frameNumber,
      buildMs,
      rasterMs,
      totalMs,
    ]);
  }

  /// Aggregates WebSocket messages per [channel] into [wsBucketMs]-wide
  /// buckets on the UI isolate so high-frequency streams do not flood the ring.
  void ws(
    String channel, {
    int bytes = 0,
    double ms = 0,
    int? timestampMs,
  }) {
    final now = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    var bucket = _openWsBuckets[channel];
    if (bucket != null && (now - bucket.startMs) >= wsBucketMs) {
      _pushBounded(_ws, bucket.toJson());
      bucket = null;
    }
    bucket ??= _openWsBuckets[channel] = _WsBucket(channel, now);
    bucket.endMs = now;
    bucket.count += 1;
    bucket.bytes += bytes;
    bucket.totalMs += ms;
    if (ms > bucket.maxMs) bucket.maxMs = ms;
  }

  /// Records a response-to-model parse duration.
  void parse(
    String path,
    String type,
    double ms, {
    int? timestampMs,
  }) {
    final qIdx = path.indexOf('?');
    final cleanPath = qIdx >= 0 ? path.substring(0, qIdx) : path;
    _pushBounded(_parses, <String, dynamic>{
      't': timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      'path': cleanPath,
      'type': type,
      'ms': _r2(ms),
    });
  }

  /// Replaces the diagnoses displayed in the in-app `dsh 诊断` panel.
  void pushDiagnoses(List<Map<String, dynamic>> items) {
    _diagnoses
      ..clear()
      ..addAll(items);
    notifyListeners();
  }

  void _flushWsBuckets() {
    if (_openWsBuckets.isEmpty) return;
    for (final bucket in _openWsBuckets.values) {
      _pushBounded(_ws, bucket.toJson());
    }
    _openWsBuckets.clear();
  }

  /// Drains all buffered events in O(k) time and clears the rings.
  Map<String, dynamic> drain() {
    final sw = Stopwatch()..start();
    _flushWsBuckets();
    final payload = <String, dynamic>{
      'version': protocolVersion,
      'route0': _route0 ?? currentRoute,
      'routes': _routes.toList(),
      'requests': _requests.toList(),
      'logs': _logs.toList(),
      'frames': _frames.toList(),
      'ws': _ws.toList(),
      'parses': _parses.toList(),
    };
    _routes.clear();
    _requests.clear();
    _logs.clear();
    _frames.clear();
    _ws.clear();
    _parses.clear();
    _route0 = currentRoute;
    sw.stop();
    _appCalls += 1;
    _appExtMs += sw.elapsedMicroseconds / 1000.0;
    payload['overhead'] = _overheadJson();
    return payload;
  }

  /// Non-destructive snapshot of bridge state, diagnoses, and memory/perf info.
  Map<String, dynamic> snapshotState() {
    final sw = Stopwatch()..start();
    final out = <String, dynamic>{
      'version': protocolVersion,
      'route0': _route0 ?? currentRoute,
      'currentRoute': currentRoute,
      'stack': List<String>.from(_routeStack),
      'tabs': List<String>.from(_tabs),
      'dialogs': List<String>.from(_dialogs),
      'diagnoses': List<Map<String, dynamic>>.from(_diagnoses),
      'counts': <String, int>{
        'routes': _routes.length,
        'requests': _requests.length,
        'logs': _logs.length,
        'frames': _frames.length,
        'ws': _ws.length + _openWsBuckets.length,
        'parses': _parses.length,
        'diagnoses': _diagnoses.length,
      },
      'perf': perfSnapshot(),
      'uptimeMs': DateTime.now().millisecondsSinceEpoch - _startedAtMs,
    };
    sw.stop();
    _appCalls += 1;
    _appExtMs += sw.elapsedMicroseconds / 1000.0;
    out['overhead'] = _overheadJson();
    return out;
  }

  /// Live performance summary computed over buffered frame timings & RSS.
  Map<String, dynamic> perfSnapshot() {
    final totals = <double>[];
    final builds = <double>[];
    final rasters = <double>[];
    var jankCount = 0;
    for (final f in _frames) {
      final b = f[2]?.toDouble();
      final r = f[3]?.toDouble();
      final t = f[4]?.toDouble();
      if (b != null) builds.add(b);
      if (r != null) rasters.add(r);
      if (t != null) {
        totals.add(t);
        if (t > 16.67) jankCount += 1;
      }
    }
    int? rssBytes;
    if (!kIsWeb) {
      try {
        rssBytes = ProcessInfo.currentRss;
      } catch (_) {
        rssBytes = null;
      }
    }
    return <String, dynamic>{
      'route': currentRoute,
      'frameCount': totals.length,
      'jankCount': jankCount,
      'totalMs': <String, double?>{
        'p50': _percentile(totals, 0.50),
        'p90': _percentile(totals, 0.90),
        'max': totals.isEmpty ? null : _r2(totals.reduce(math.max)),
      },
      'buildMs': <String, double?>{
        'p50': _percentile(builds, 0.50),
        'p90': _percentile(builds, 0.90),
      },
      'rasterMs': <String, double?>{
        'p50': _percentile(rasters, 0.50),
        'p90': _percentile(rasters, 0.90),
      },
      'rssBytes': ?rssBytes,
      'requests': _requests.length,
      'ws': _ws.length + _openWsBuckets.length,
      'parses': _parses.length,
    };
  }

  /// Clears all event rings and increments the reset counter.
  void resetRings() {
    _routes.clear();
    _requests.clear();
    _logs.clear();
    _frames.clear();
    _ws.clear();
    _parses.clear();
    _openWsBuckets.clear();
    _resets += 1;
    notifyListeners();
  }

  Map<String, dynamic> _overheadJson() => <String, dynamic>{
        'lost': _lost,
        'resets': _resets,
        'appSelfMs': _r2(_appSelfMs),
        'appExtMs': _r2(_appExtMs),
        'appCalls': _appCalls,
      };

  void _pushBounded<T>(ListQueue<T> queue, T item) {
    if (queue.length >= maxEvents) {
      queue.removeFirst();
      _lost += 1;
    }
    queue.addLast(item);
  }

  /// Registers all `<prefix>.*` VM service extensions (default `ext.mana.dsh`).
  void registerServiceExtensions({String prefix = defaultPrefix}) {
    _reg('$prefix.state', (Map<String, String> params) async => snapshotState());

    _reg('$prefix.drain', (Map<String, String> params) async => drain());

    _reg(
      '$prefix.route',
      (Map<String, String> params) async => <String, dynamic>{
        'route': currentRoute,
        'stack': List<String>.from(_routeStack),
        'tabs': List<String>.from(_tabs),
        'dialogs': List<String>.from(_dialogs),
      },
    );

    _reg('$prefix.perf', (Map<String, String> params) async => perfSnapshot());

    _reg('$prefix.pushDiagnoses', (Map<String, String> params) async {
      final raw = params['items'] ?? params['diagnoses'] ?? '[]';
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        throw const FormatException('items must be a JSON array');
      }
      final list = decoded
          .whereType<Map<dynamic, dynamic>>()
          .map((Map<dynamic, dynamic> m) => Map<String, dynamic>.from(m))
          .toList();
      pushDiagnoses(list);
      return <String, dynamic>{'ok': true, 'count': list.length};
    });

    _reg('$prefix.showPanel', (Map<String, String> params) async {
      final visible = params['visible'] != 'false';
      final ctrl = _controller;
      if (ctrl == null) {
        return <String, dynamic>{'ok': false, 'reason': 'no_controller'};
      }
      if (visible) {
        ctrl.toggleOverlay(visible: true);
        final activated = await ctrl.activatePlugin(pluginName);
        return <String, dynamic>{'ok': activated, 'visible': true};
      } else {
        ctrl.minimizeWindow();
        ctrl.closePluginPanel();
        return <String, dynamic>{'ok': true, 'visible': false};
      }
    });

    _reg('$prefix.overlay', (Map<String, String> params) async {
      final ctrl = _controller;
      if (ctrl == null) {
        return <String, dynamic>{'ok': false, 'reason': 'no_controller'};
      }
      final raw = params['button'] ?? params['visible'];
      final visible = raw == null ? null : raw != 'false';
      ctrl.toggleOverlay(visible: visible);
      return <String, dynamic>{
        'ok': true,
        'overlayVisible': ctrl.state.overlayVisible,
      };
    });

    _reg('$prefix.exportTree', (Map<String, String> params) async {
      final maxNodes = int.tryParse(params['maxNodes'] ?? '') ?? 8000;
      final includeHidden = params['includeHidden'] == 'true';
      return ManaDshExport.exportTree(
        maxNodes: maxNodes,
        includeHidden: includeHidden,
        isComponent: _isComponent,
        extractProps: _extractProps,
      );
    });

    _reg('$prefix.navigate', (Map<String, String> params) async {
      final route = params['route'] ?? '';
      if (route.isEmpty) {
        throw const FormatException('Missing route parameter');
      }
      final nav = _navigator;
      if (nav == null) {
        return <String, dynamic>{
          'ok': false,
          'route': route,
          'errors': <String>['DshNavigator is not attached'],
        };
      }
      final settleMs = int.tryParse(params['settleMs'] ?? '') ?? 1500;
      final errors = await nav.navigate(
        route,
        settle: Duration(milliseconds: settleMs.clamp(0, 30000)),
      );
      return <String, dynamic>{
        'ok': errors.isEmpty,
        'route': route,
        'errors': errors,
      };
    });

    _reg('$prefix.reset', (Map<String, String> params) async {
      if (params['rings'] == 'true') {
        resetRings();
      }
      if (_navigator != null) {
        await _navigator!.reset();
      }
      return <String, dynamic>{'ok': true, 'route': currentRoute};
    });
  }

  void _reg(
    String name,
    Future<Map<String, dynamic>> Function(Map<String, String> params) handler,
  ) {
    if (!_registeredExtensions.add(name)) return;
    developer.registerExtension(
      name,
      (String method, Map<String, String> params) async {
        try {
          final result = await handler(params);
          return developer.ServiceExtensionResponse.result(jsonEncode(result));
        } catch (error, stack) {
          return developer.ServiceExtensionResponse.error(
            developer.ServiceExtensionResponse.extensionError,
            '$name failed: $error\n$stack',
          );
        }
      },
    );
  }

  @override
  void dispose() {
    stopFrameCapture();
    _logDetach?.call();
    _logDetach = null;
    super.dispose();
  }
}

double? _percentile(List<double> values, double q) {
  if (values.isEmpty) return null;
  final sorted = List<double>.from(values)..sort();
  final idx = ((sorted.length - 1) * q).round().clamp(0, sorted.length - 1);
  return _r2(sorted[idx]);
}

double _r2(double v) => (v * 100).round() / 100;
