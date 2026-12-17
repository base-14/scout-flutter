import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scout_flutter/src/scout_platform_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.base14.scout_flutter');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
          calls.add(call);
          if (call.method == 'getMemoryUsage') {
            return {'used': 100000, 'max': 500000};
          }
          if (call.method == 'getCpuUsage') {
            return {'cpu_percent': 42.0};
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('ScoutPlatformChannel', () {
    group('getNetworkSubtype', () {
      test('returns the radio generation the platform reports', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              expect(call.method, 'getNetworkSubtype');
              return 'nrnsa';
            });
        expect(await ScoutPlatformChannel.getNetworkSubtype(), 'nrnsa');
      });

      test('falls back to empty when the platform has no answer', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async => null);
        expect(await ScoutPlatformChannel.getNetworkSubtype(), '');
      });

      test('swallows a missing platform implementation', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              throw MissingPluginException();
            });
        expect(await ScoutPlatformChannel.getNetworkSubtype(), '');
      });
    });

    group('getSessionIdentity', () {
      test('returns both ids when the engine answers', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              expect(call.method, 'getSessionIdentity');
              return {'sessionId': 's-1', 'anonymousId': 'a-1'};
            });
        final id = await ScoutPlatformChannel.getSessionIdentity();
        expect(id?.sessionId, 's-1');
        expect(id?.anonymousId, 'a-1');
        expect(id?.sampled, isNull);
      });

      test('returns the engine sampling decision', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              return {
                'sessionId': 's-1',
                'anonymousId': 'a-1',
                'sampled': false,
              };
            });
        final id = await ScoutPlatformChannel.getSessionIdentity();
        expect(id?.sampled, isFalse);
      });

      test('returns null when the engine is not running', () async {
        expect(await ScoutPlatformChannel.getSessionIdentity(), isNull);
      });

      test('returns null for an empty session id', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              return {'sessionId': '', 'anonymousId': 'a-1'};
            });
        expect(await ScoutPlatformChannel.getSessionIdentity(), isNull);
      });

      test('returns null on a channel error', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              throw PlatformException(code: 'boom');
            });
        expect(await ScoutPlatformChannel.getSessionIdentity(), isNull);
      });
    });

    group('getProcessStartTimeMillis', () {
      test('returns the epoch ms the platform reports', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              expect(call.method, 'getProcessStartTimeMillis');
              return 1700000000000;
            });
        expect(
          await ScoutPlatformChannel.getProcessStartTimeMillis(),
          1700000000000,
        );
      });

      test('accepts a double from the platform', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              return 1.7e12;
            });
        expect(
          await ScoutPlatformChannel.getProcessStartTimeMillis(),
          1700000000000,
        );
      });

      test('returns null when the platform returns null', () async {
        expect(await ScoutPlatformChannel.getProcessStartTimeMillis(), isNull);
      });

      test('returns null for a non-positive value', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async => 0);
        expect(await ScoutPlatformChannel.getProcessStartTimeMillis(), isNull);
      });

      test('returns null when the platform throws', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              throw PlatformException(code: 'unavailable');
            });
        expect(await ScoutPlatformChannel.getProcessStartTimeMillis(), isNull);
      });

      test('returns null when no plugin is registered', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        expect(await ScoutPlatformChannel.getProcessStartTimeMillis(), isNull);
      });
    });

    test('startAnrDetection sends correct method and args', () async {
      await ScoutPlatformChannel.startAnrDetection(thresholdMs: 3000);

      expect(calls, hasLength(1));
      expect(calls.first.method, 'startAnrDetection');
      expect(calls.first.arguments, {'thresholdMs': 3000});
    });

    test('stopAnrDetection sends correct method', () async {
      await ScoutPlatformChannel.stopAnrDetection();

      expect(calls, hasLength(1));
      expect(calls.first.method, 'stopAnrDetection');
    });

    test('getMemoryUsage returns platform data', () async {
      final result = await ScoutPlatformChannel.getMemoryUsage();

      expect(result, {'used': 100000, 'max': 500000});
    });

    test('getMemoryUsage returns empty map on null response', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
            return null;
          });

      final result = await ScoutPlatformChannel.getMemoryUsage();
      expect(result, isEmpty);
    });

    test('getCpuUsage returns platform data', () async {
      final result = await ScoutPlatformChannel.getCpuUsage();

      expect(result, {'cpu_percent': 42.0});
    });

    test('getCpuUsage returns empty map on null response', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
            return null;
          });

      final result = await ScoutPlatformChannel.getCpuUsage();
      expect(result, isEmpty);
    });

    test('setAnrHandler receives onAnrDetected calls', () async {
      final detections = <int>[];
      ScoutPlatformChannel.setAnrHandler((durationMs, dump) {
        detections.add(durationMs);
      });

      // Simulate native side sending an ANR event
      final ByteData message = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onAnrDetected', 5500),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage('com.base14.scout_flutter', message, (_) {});

      expect(detections, [5500]);
    });

    test('setAnrHandler receives thread dump payload', () async {
      int? duration;
      Map<String, dynamic>? received;
      ScoutPlatformChannel.setAnrHandler((durationMs, dump) {
        duration = durationMs;
        received = dump;
      });

      final ByteData message = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onAnrDetected', {
          'duration': 6000,
          'main_thread_stack': 'main.dart:1',
          // Android sends only the main thread (B14-3769).
          'threads_json':
              '[{"name":"main","state":"RUNNABLE","priority":5,'
              '"daemon":false,"frames":["main.dart:1"]}]',
        }),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage('com.base14.scout_flutter', message, (_) {});

      expect(duration, 6000);
      expect(received?['main_thread_stack'], 'main.dart:1');
      expect(received?.containsKey('thread_count'), isFalse);
      expect(received?['threads_json'], contains('"name":"main"'));
    });

    test('setAnrHandler ignores unknown methods', () async {
      final detections = <int>[];
      ScoutPlatformChannel.setAnrHandler((durationMs, dump) {
        detections.add(durationMs);
      });

      final ByteData message = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('unknownMethod', 1234),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage('com.base14.scout_flutter', message, (_) {});

      expect(detections, isEmpty);
    });
  });
}
