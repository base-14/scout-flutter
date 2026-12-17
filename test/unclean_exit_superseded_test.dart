import 'package:flutter_test/flutter_test.dart';
import 'package:scout_flutter/scout_flutter.dart';
import 'package:scout_flutter/src/crash_detector.dart';

void main() {
  // The previous session started at 10:00:00 UTC and was last active at 10:05.
  final started = DateTime.utc(2026, 12, 17, 10);
  final previous = CrashReport(
    sessionId: 'prev',
    startedAt: started,
    lastActiveAt: started.add(const Duration(minutes: 5)),
    status: 'started',
  );
  final ms = started.millisecondsSinceEpoch;

  group('crashReportsCoverDeath', () {
    test('no reports: the unclean exit is still sent (OOM, watchdog kill)', () {
      expect(ScoutFlutter.crashReportsCoverDeath(previous, []), isFalse);
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [[], [], []]),
        isFalse,
      );
    });

    test('a native crash of that death supersedes it', () {
      final native = {
        'crash_type': 'jvm_exception',
        'crash_timestamp': '2026-12-17T10:04:59.000Z',
      };
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [native],
          [],
          [],
        ]),
        isTrue,
      );
    });

    test('an exit record of that death supersedes it', () {
      final exit = {
        'crash_type': 'low_memory',
        'crash_death_timestamp_ms': ms + 300000,
      };
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [],
          [],
          [exit],
        ]),
        isTrue,
      );
    });

    test('only the main process\'s exit record supersedes it', () {
      final remote = {
        'crash_type': 'native_crash',
        'crash_death_timestamp_ms': ms + 300000,
        'crash_process_name': 'com.example.app:remote',
      };
      final main = {...remote, 'crash_process_name': 'com.example.app'};
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [],
          [],
          [remote],
        ], mainProcessName: 'com.example.app'),
        isFalse,
      );
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [],
          [],
          [remote],
        ]),
        isFalse,
        reason: 'without the package name, a ":" name is a secondary process',
      );
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [],
          [],
          [main],
        ], mainProcessName: 'com.example.app'),
        isTrue,
      );
    });

    test('a report of an earlier death does not', () {
      final older = {
        'crash_type': 'native_crash',
        'crash_death_timestamp_ms': ms - 3600000,
      };
      final olderMetricKit = {
        'crash_type': 'metrickit_crash',
        'crash_timestamp': '2026-12-16T09:00:00Z',
      };
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [],
          [olderMetricKit],
          [older],
        ]),
        isFalse,
      );
    });

    test('an in-process report without a time counts; others do not', () {
      final untimed = {'crash_type': 'native_signal'};
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [untimed],
        ]),
        isTrue,
      );
      expect(
        ScoutFlutter.crashReportsCoverDeath(previous, [
          [],
          [untimed],
        ]),
        isFalse,
      );
    });
  });

  group('crashReportMillis', () {
    test('reads death ms, ISO strings, and epoch seconds or ms', () {
      expect(
        ScoutFlutter.crashReportMillis({'crash_death_timestamp_ms': ms}),
        ms,
      );
      expect(
        ScoutFlutter.crashReportMillis({
          'crash_timestamp': '2026-12-17T10:00:00.000Z',
        }),
        ms,
      );
      expect(ScoutFlutter.crashReportMillis({'crash_timestamp': ms}), ms);
      expect(
        ScoutFlutter.crashReportMillis({'crash_timestamp': ms / 1000}),
        ms,
      );
      expect(ScoutFlutter.crashReportMillis({}), isNull);
    });
  });
}
