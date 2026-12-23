import 'dart:convert';
import 'dart:io';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart' show OTel;
import 'package:dartastic_opentelemetry/proto/collector/trace/v1/trace_service.pb.dart';
import 'package:dartastic_opentelemetry/proto/common/v1/common.pb.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scout_flutter/scout_flutter.dart';

/// Crash reports drained at launch are kept until the upload carrying them
/// succeeds, through the real `ScoutFlutter.initialize()` against a local
/// OTLP collector (standalone: the Dart layer exports). Each "launch" is an
/// initialize; `resetForTesting` stands in for the process dying.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Collector collector;
  late Directory docs;
  late _FakeCrashFiles native;
  const channel = MethodChannel('com.base14.scout_flutter');
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    HttpOverrides.global = null; // talk to a real local server
    collector = await _Collector.start();
    docs = await Directory.systemTemp.createTemp('scout_crash_delivery');
    messenger.setMockMethodCallHandler(pathProvider, (call) async => docs.path);
    native = _FakeCrashFiles();
    messenger.setMockMethodCallHandler(channel, native.handle);
  });

  tearDown(() async {
    ScoutFlutter.resetForTesting();
    // ignore: invalid_use_of_visible_for_testing_member
    await OTel.reset();
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(pathProvider, null);
    await collector.close();
    await docs.delete(recursive: true);
  });

  ScoutFlutterConfig config() => ScoutFlutterConfig(
    serviceName: 'crash-delivery-sim',
    endpoint: collector.baseUrl,
    secure: false,
    sessionSampleRate: 100,
    // Long: anything arriving quickly was sent by the crash check itself.
    exportIntervalSeconds: 30,
    enableErrorTracking: false, // leave flutter_test's error handlers alone
    enableAutoTapTracking: false,
    enableLifecycleTracking: false,
    enableStartupTracking: false,
    enableConnectivityTracking: false,
    enableNetworkTracking: false,
    enableLongTaskDetection: false,
    enableAnrDetection: false,
    enablePerformanceMetrics: false,
  );

  Directory crashDir() => Directory('${docs.path}/scout_crash');
  File outboxFile() => File('${crashDir().path}/pending_reports.json');
  List<Object?> pendingIds() =>
      outboxFile().existsSync()
          ? [
            for (final r
                in json.decode(outboxFile().readAsStringSync()) as List)
              (r as Map)['id'],
          ]
          : const [];

  Future<void> launch() async {
    ScoutFlutter.initialize(config: config());
    await _initialized();
  }

  Future<void> die() async {
    ScoutFlutter.resetForTesting();
    // ignore: invalid_use_of_visible_for_testing_member
    await OTel.reset();
  }

  /// What a process that crashed on 'CrashedScreen' left on disk.
  void crashedProcessLeft({required int pid}) {
    crashDir().createSync(recursive: true);
    File('${crashDir().path}/session_marker.json').writeAsStringSync(
      jsonEncode({
        'session_id': 'crashed-session',
        'started_at': DateTime.now().millisecondsSinceEpoch - 60000,
        'last_active_at': DateTime.now().millisecondsSinceEpoch - 60000,
        'status': 'started',
        'last_screen': 'CrashedScreen',
        'pid': pid,
      }),
    );
    File('${crashDir().path}/breadcrumbs.json').writeAsStringSync(
      jsonEncode([
        {'type': 'navigation', 'message': 'before the crash', 'time': 't'},
      ]),
    );
  }

  test('an in-process crash report stays until its upload succeeds, and '
      'is sent again with its first send\'s context', () async {
    crashedProcessLeft(pid: 777);
    native.files['crash_1.json'] = {
      'crash_type': 'jvm_exception',
      'crash_reason': 'java.lang.IllegalStateException: boom',
      'crash_timestamp': DateTime.now().toUtc().toIso8601String(),
      'crash_pid': 777,
      'crash_report_id': 'r1',
    };

    // Launch 1: the upload fails (or the process dies before it is done).
    collector.failTraces = true;
    await launch();
    await _until(() => collector.refused.contains('native_crash'));
    expect(native.files, isEmpty, reason: 'its file is deleted once saved');
    expect(pendingIds(), ['r1'], reason: 'kept until the upload succeeds');
    final firstSession = ScoutFlutter.sessionId;
    ScoutFlutter.addBreadcrumb('navigation', 'launch 1 crumb');
    await die();

    // Launch 2: the upload succeeds.
    collector.failTraces = false;
    await launch();
    await collector.awaitSpan('native_crash');
    final sent = collector.spans('native_crash').single;
    expect(sent['crash.report_id'], 'r1');
    expect(sent['session.id'], firstSession, reason: 'the first send\'s');
    expect(sent['breadcrumbs'], contains('before the crash'));
    expect(sent['breadcrumbs'], isNot(contains('launch 1 crumb')));
    expect(sent['screen.name'], 'CrashedScreen', reason: 'the crashed one');
    await _until(() => pendingIds().isEmpty);
    await die();

    // Launch 3: nothing is sent again.
    collector.clear();
    await launch();
    ScoutFlutter.logEvent('probe');
    ScoutFlutter.setEnabled(false); // flushes what was recorded
    await collector.awaitSpan('probe');
    expect(collector.spans('native_crash'), isEmpty);
  });

  test('an unclean exit is kept until its upload succeeds, with a stable '
      'crash.report_id', () async {
    crashedProcessLeft(pid: 555);
    collector.failTraces = true;
    await launch();
    await _until(() => collector.refused.contains('app_crash'));
    final pending = pendingIds();
    expect(pending.length, 1);
    await die();

    collector.failTraces = false;
    await launch();
    await _until(
      () => collector
          .spans('app_crash')
          .any((s) => s['crash.previous_session_id'] == 'crashed-session'),
    );
    final crash = collector
        .spans('app_crash')
        .singleWhere(
          (s) => s['crash.previous_session_id'] == 'crashed-session',
        );
    expect(crash['crash.report_id'], pending.single);
    expect(crash['crash.previous_session_id'], 'crashed-session');
    expect(crash['crash.last_screen'], 'CrashedScreen');
    expect(crash['screen.name'], 'CrashedScreen');
    await _until(() => pendingIds().isEmpty);
  });

  test('Android 11+: the in-process report and the exit record of one '
      'death are sent as one native_crash', () async {
    final death = DateTime.now().millisecondsSinceEpoch - 5000;
    native.files['crash_2.json'] = {
      'crash_type': 'native_signal',
      'crash_reason': 'SIGSEGV',
      'crash_timestamp':
          DateTime.fromMillisecondsSinceEpoch(
            death - 300,
            isUtc: true,
          ).toIso8601String(),
      'crash_pid': 3883,
      'crash_report_id': 'ndk-1',
    };
    native.exitInfo = [
      {
        'crash_type': 'native_crash',
        'crash_reason': 'crash',
        'crash_death_timestamp_ms': death,
        'crash_pid': 3883,
        'crash_tombstone': '*** *** *** tombstone',
      },
      {
        'crash_type': 'low_memory',
        'crash_reason': 'lmk',
        'crash_death_timestamp_ms': death - 60 * 60000,
        'crash_pid': 1200,
      },
    ];
    await launch();
    await collector.awaitSpan('native_crash');
    await _until(() => collector.spans('native_crash').length >= 2);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final spans = collector.spans('native_crash');
    expect(
      spans.map((s) => s['crash.type']),
      unorderedEquals(['native_signal', 'low_memory']),
    );
    final ndk = spans.firstWhere((s) => s['crash.type'] == 'native_signal');
    expect(ndk['crash.report_id'], 'ndk-1');
    expect(ndk['crash.tombstone'], contains('tombstone'));
    final lmk = spans.firstWhere((s) => s['crash.type'] == 'low_memory');
    expect(
      lmk['crash.report_id'],
      ScoutFlutter.crashReportIdOf(
        native.exitInfo[1],
        installId: ScoutFlutter.anonymousId!,
      ),
      reason: 'an exit record gets an id that is the same on every launch',
    );
  });
}

Future<void> _initialized() async {
  final sw = Stopwatch()..start();
  while (!ScoutFlutter.isInitialized &&
      sw.elapsed < const Duration(seconds: 15)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ScoutFlutter.isInitialized, isTrue, reason: 'bootstrap stalled');
  await ScoutFlutter.refreshSessionIdentity();
}

Future<void> _until(bool Function() cond) async {
  final sw = Stopwatch()..start();
  while (!cond() && sw.elapsed < const Duration(seconds: 15)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(cond(), isTrue, reason: 'condition not reached');
}

/// The Android plugin's saved crash files, read with `keep` and deleted by
/// name, like `CrashReporter`.
class _FakeCrashFiles {
  final files = <String, Map<String, Object>>{};
  List<Map<String, Object>> exitInfo = const [];

  Future<Object?> handle(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? {};
    switch (call.method) {
      case 'initNativeDelegate':
        return false; // Dart exports
      case 'getNativeCrashReports':
        final keep = args['keep'] == true;
        final out = [
          for (final e in files.entries)
            {...e.value, if (keep) 'scout_file': e.key},
        ];
        if (!keep) files.clear();
        return out;
      case 'deleteNativeCrashReports':
        for (final f in (args['files'] as List).cast<String>()) {
          files.remove(f);
        }
        return null;
      case 'getExitInfoReports':
        return exitInfo;
      default:
        return null;
    }
  }
}

/// OTLP/protobuf sink; answers 503 to traces while [failTraces] is set.
class _Collector {
  _Collector._(this._server);
  final HttpServer _server;
  bool failTraces = false;
  final _spans = <Map<String, String>>[];

  /// Names of the spans in uploads answered with 503.
  final refused = <String>[];

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  static Future<_Collector> start() async {
    final c = _Collector._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    c._server.listen(c._handle);
    return c;
  }

  Future<void> _handle(HttpRequest req) async {
    final bytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    final traces = req.uri.path.endsWith('/v1/traces');
    final refuse = traces && failTraces;
    try {
      if (traces) {
        final r = ExportTraceServiceRequest.fromBuffer(bytes);
        for (final rs in r.resourceSpans) {
          for (final ss in rs.scopeSpans) {
            for (final sp in ss.spans) {
              if (refuse) {
                refused.add(sp.name);
              } else {
                _spans.add({'@name': sp.name, ..._attrs(sp.attributes)});
              }
            }
          }
        }
      }
    } catch (_) {}
    if (refuse) {
      req.response.statusCode = 503;
      await req.response.close();
      return;
    }
    req.response.statusCode = 200;
    req.response.write('{}');
    await req.response.close();
  }

  void clear() => _spans.clear();

  List<Map<String, String>> spans(String name) =>
      _spans.where((s) => s['@name'] == name).toList();

  Future<void> awaitSpan(String name) async {
    final sw = Stopwatch()..start();
    while (sw.elapsed < const Duration(seconds: 15)) {
      if (spans(name).isNotEmpty) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fail('timed out waiting for span $name');
  }

  Future<void> close() => _server.close(force: true);

  static Map<String, String> _attrs(List<KeyValue> kvs) => {
    for (final kv in kvs)
      kv.key: switch (kv.value) {
        final v when v.hasStringValue() => v.stringValue,
        final v when v.hasBoolValue() => '${v.boolValue}',
        final v when v.hasIntValue() => '${v.intValue}',
        final v when v.hasDoubleValue() => '${v.doubleValue}',
        final v => v.toString(),
      },
  };
}
