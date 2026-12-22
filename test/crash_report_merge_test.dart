import 'package:flutter_test/flutter_test.dart';
import 'package:scout_flutter/scout_flutter.dart';

void main() {
  group('mergeExitRecordsIntoInProcess', () {
    const death = 1797864000000;

    Map<String, dynamic> jvm({int pid = 3551, int at = death - 40}) => {
      'crash_type': 'jvm_exception',
      'crash_reason': 'java.lang.IllegalStateException: boom',
      'crash_timestamp':
          DateTime.fromMillisecondsSinceEpoch(
            at,
            isUtc: true,
          ).toIso8601String(),
      'crash_pid': pid,
      'crash_report_id': 'in-process-id',
      'crash_stack_trace': 'at Foo.bar',
    };

    Map<String, dynamic> exit(String type, {int pid = 3551, int at = death}) =>
        {
          'crash_type': type,
          'crash_reason': 'crash',
          'crash_timestamp': 'exit-time',
          'crash_death_timestamp_ms': at,
          'crash_pid': pid,
          'crash_tombstone': 'tombstone text',
          'crash_importance': 100,
        };

    test('an exit record of the same death folds into the in-process '
        'report (API 30+ sent both)', () {
      final inProcess = [jvm()];
      final kept = ScoutFlutter.mergeExitRecordsIntoInProcess(inProcess, [
        exit('jvm_crash'),
      ]);
      expect(kept, isEmpty);
      final merged = inProcess.single;
      expect(merged['crash_type'], 'jvm_exception', reason: 'richer one kept');
      expect(merged['crash_report_id'], 'in-process-id');
      expect(merged['crash_stack_trace'], 'at Foo.bar');
      expect(merged['crash_timestamp'], isNot('exit-time'));
      expect(merged['crash_tombstone'], 'tombstone text');
      expect(merged['crash_importance'], 100);
      expect(merged['crash_death_timestamp_ms'], death);
    });

    test('a native signal report and its native_crash record are one', () {
      final ndk = <String, dynamic>{
        'crash_type': 'native_signal',
        'crash_timestamp': DateTime.fromMillisecondsSinceEpoch(
          death - 1000,
          isUtc: true,
        ).toIso8601String().replaceFirst(RegExp(r'\.\d+Z$'), '.000Z'),
        'crash_pid': 3883,
      };
      final kept = ScoutFlutter.mergeExitRecordsIntoInProcess(
        [ndk],
        [exit('native_crash', pid: 3883)],
      );
      expect(kept, isEmpty);
      expect(ndk['crash_tombstone'], 'tombstone text');
    });

    test('other deaths are kept', () {
      final inProcess = [jvm()];
      final records = [
        exit('jvm_crash', pid: 9999), // another process
        exit('jvm_crash', at: death + 5 * 60000), // same pid, much later
        exit('anr'), // an ANR is never an in-process crash report
        exit('low_memory'),
      ];
      final kept = ScoutFlutter.mergeExitRecordsIntoInProcess(
        inProcess,
        records,
      );
      expect(kept, records);
      expect(inProcess.single.containsKey('crash_tombstone'), isFalse);
    });

    test('an in-process report without a pid (older release) is not '
        'matched', () {
      final old = jvm()..remove('crash_pid');
      final records = [exit('jvm_crash')];
      expect(
        ScoutFlutter.mergeExitRecordsIntoInProcess([old], records),
        records,
      );
    });

    test('one in-process report absorbs one exit record', () {
      final inProcess = [jvm()];
      final kept = ScoutFlutter.mergeExitRecordsIntoInProcess(inProcess, [
        exit('jvm_crash'),
        exit('jvm_crash', at: death + 10),
      ]);
      expect(kept.length, 1);
    });
  });

  group('crashReportIdOf', () {
    test('an in-process report keeps its own id', () {
      expect(
        ScoutFlutter.crashReportIdOf({
          'crash_report_id': 'abc',
          'crash_pid': 1,
          'crash_death_timestamp_ms': 2,
        }, installId: 'i'),
        'abc',
      );
    });

    test('an exit record\'s id is the same on every launch', () {
      final record = {'crash_pid': 4410, 'crash_death_timestamp_ms': 17000};
      final id = ScoutFlutter.crashReportIdOf(record, installId: 'install');
      expect(
        ScoutFlutter.crashReportIdOf(Map.of(record), installId: 'install'),
        id,
      );
      expect(
        ScoutFlutter.crashReportIdOf({
          'crash_pid': 4410,
          'crash_death_timestamp_ms': 17001,
        }, installId: 'install'),
        isNot(id),
      );
      expect(
        ScoutFlutter.crashReportIdOf(record, installId: 'other'),
        isNot(id),
      );
    });
  });
}
