import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:scout_flutter/src/crash_outbox.dart';
import 'package:scout_flutter/src/report_ids.dart';

void main() {
  group('CrashOutbox', () {
    late Directory tmp;
    late CrashOutbox outbox;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('scout_crash_outbox_test_');
      outbox = CrashOutbox(directory: tmp);
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    PendingReport report(String id, {Map<String, Object>? attrs}) =>
        PendingReport(
          id: id,
          spanName: 'native_crash',
          attributes:
              attrs ??
              {'crash.report_id': id, 'crash.pid': 42, 'crash.uptime': 1.5},
        );

    test('a report survives the process until it is confirmed', () async {
      await outbox.addAll([report('a'), report('b')]);
      final next = CrashOutbox(directory: tmp); // a later launch
      final loaded = await next.load();
      expect(loaded.map((r) => r.id), ['a', 'b']);
      expect(loaded.first.attributes, {
        'crash.report_id': 'a',
        'crash.pid': 42,
        'crash.uptime': 1.5,
      }, reason: 'the first send\'s attributes, types kept');

      final sent = await next.beginSend(['a', 'b']);
      next.track('span-a', sent[0].id);
      next.track('span-b', sent[1].id);
      await next.confirmSpans(['span-a', 'other-span']);
      expect((await next.load()).map((r) => r.id), ['b']);
      await next.confirmSpans(['span-a']); // already confirmed
      expect((await next.load()).map((r) => r.id), ['b']);
      await next.confirmSpans(['span-b']);
      expect(await next.load(), isEmpty);
      expect(tmp.listSync(), isEmpty, reason: 'nothing left on disk');
    });

    test('a report already pending is not added twice', () async {
      await outbox.addAll([report('a')]);
      await outbox.addAll([
        report('a', attrs: {'changed': true}),
        report('c'),
      ]);
      final loaded = await outbox.load();
      expect(loaded.map((r) => r.id), ['a', 'c']);
      expect(loaded.first.attributes['changed'], isNull);
    });

    test('a report is given up after maxSends launches', () async {
      await outbox.addAll([report('a')]);
      for (var i = 1; i <= CrashOutbox.maxSends; i++) {
        final sent = await CrashOutbox(directory: tmp).beginSend(['a']);
        expect(sent.single.sends, i);
      }
      expect(await outbox.beginSend(['a']), isEmpty);
      expect(await outbox.load(), isEmpty);
    });

    test('keeps at most maxReports, dropping the oldest', () async {
      await outbox.addAll([
        for (var i = 0; i < CrashOutbox.maxReports + 3; i++) report('r$i'),
      ]);
      final ids = (await outbox.load()).map((r) => r.id).toList();
      expect(ids.length, CrashOutbox.maxReports);
      expect(ids.first, 'r3');
    });

    test('a corrupt file reads as empty', () async {
      await File('${tmp.path}/pending_reports.json').writeAsString('[{');
      expect(await outbox.load(), isEmpty);
      await outbox.addAll([report('a')]);
      expect((await outbox.load()).single.id, 'a');
    });

    test('overlapping operations all apply', () async {
      await Future.wait([
        for (var i = 0; i < 20; i++) outbox.addAll([report('r$i')]),
        outbox.remove(['r0']),
      ]);
      expect((await outbox.load()).length, anyOf(19, 20));
      await outbox.remove(['r0']);
      expect((await outbox.load()).length, 19);
    });
  });

  group('reportIdOf', () {
    test('matches scout-core ReportIds', () {
      // Values computed with scout-core's algorithm.
      expect(
        reportIdOf(['exit', 'install-1', '4410', '1766380000123']),
        '85d93320-976b-8d90-bef3-422eecfa81eb',
      );
      expect(
        reportIdOf(['anr', 'x', '1', '2']),
        'f6239ea3-fc70-8cf5-bc29-cdabffd38fde',
      );
      expect(reportIdOf(['é']), '0ac21707-b718-8e01-b39a-edcb02a0b304');
    });

    test('is stable and separates its parts', () {
      expect(reportIdOf(['a', 'b']), reportIdOf(['a', 'b']));
      expect(reportIdOf(['44', '10']), isNot(reportIdOf(['4', '410'])));
    });
  });
}
