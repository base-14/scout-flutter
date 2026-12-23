import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:scout_flutter/src/crash_detector.dart';

void main() {
  group('CrashDetector', () {
    late Directory tmp;
    late CrashDetector detector;
    late File markerFile;
    late File breadcrumbFile;

    /// A new process reading what the previous one left.
    CrashDetector relaunch({int? processId}) =>
        CrashDetector(directory: tmp, processId: processId);

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('scout_crash_detector_test_');
      detector = CrashDetector(directory: tmp);
      markerFile = File('${tmp.path}/session_marker.json');
      breadcrumbFile = File('${tmp.path}/breadcrumbs.json');
    });

    tearDown(() async {
      detector.dispose();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    Map<String, dynamic> marker() =>
        json.decode(markerFile.readAsStringSync()) as Map<String, dynamic>;

    test('checkPreviousCrash returns null with no marker', () async {
      final report = await detector.checkPreviousCrash();
      expect(report, isNull);
    });

    test('a paused marker is no crash, but its breadcrumbs are read', () async {
      await detector.markSessionStarted(sessionId: 'sess-1');
      await detector.persistBreadcrumbs(
        '[{"type":"navigation","message":"home"}]',
      );
      await detector.markSessionPaused();

      final next = relaunch();
      final previous = await next.readPrevious();
      expect(previous?.crash, isNull);
      expect(
        previous?.breadcrumbs,
        contains('navigation'),
        reason:
            'a native crash report of that process drained on this launch '
            'still gets the breadcrumbs that were live when it crashed',
      );
      expect(await markerFile.exists(), isTrue, reason: 'kept until released');
      await next.releasePrevious();
      expect(await markerFile.exists(), isFalse);
      expect(await breadcrumbFile.exists(), isFalse);
    });

    test('crash times are UTC, so their ISO strings carry the zone', () async {
      await detector.markSessionStarted(sessionId: 'sess-utc');

      final report = await relaunch().checkPreviousCrash();
      expect(report, isNotNull);
      expect(report!.startedAt.isUtc, isTrue);
      expect(report.startedAt.toIso8601String(), endsWith('Z'));
      final lastActive = report.lastActiveAt;
      if (lastActive != null) {
        expect(lastActive.isUtc, isTrue);
        expect(lastActive.toIso8601String(), endsWith('Z'));
      }
      expect(report.estimatedDeathTime.toIso8601String(), endsWith('Z'));
      // The same instant as the local reading the SDK used to send.
      final ms = report.startedAt.millisecondsSinceEpoch;
      expect(DateTime.fromMillisecondsSinceEpoch(ms).toUtc(), report.startedAt);
    });

    test('started marker returns crash report with breadcrumbs', () async {
      await detector.markSessionStarted(sessionId: 'sess-2');
      await detector.persistBreadcrumbs('[{"type":"error","message":"boom"}]');

      final report = await relaunch().checkPreviousCrash();
      expect(report, isNotNull);
      expect(report!.sessionId, 'sess-2');
      expect(report.status, 'started');
      expect(report.breadcrumbs, contains('boom'));
      expect(await markerFile.exists(), isFalse);
      expect(
        await breadcrumbFile.exists(),
        isFalse,
        reason:
            'a confirmed crash drains breadcrumbs into the report and '
            'deletes the file so the next session starts fresh.',
      );
    });

    test('updateLastScreen surfaces in the next crash report', () async {
      await detector.markSessionStarted(sessionId: 'sess-5');
      await detector.updateLastScreen('SettingsScreen');
      expect(marker()['last_screen'], 'SettingsScreen');
      final report = await relaunch().checkPreviousCrash();
      expect(report?.lastScreen, 'SettingsScreen');
    });

    test('the marker records the process id', () async {
      final d = CrashDetector(directory: tmp, processId: 4242);
      await d.markSessionStarted(sessionId: 's');
      final previous = await relaunch().readPrevious();
      expect(previous?.pid, 4242);
      expect(previous?.crash?.pid, 4242);
    });

    test('corrupted marker returns null and clears the marker', () async {
      await markerFile.writeAsString('{not json');
      final report = await detector.checkPreviousCrash();
      expect(report, isNull);
      expect(await markerFile.exists(), isFalse);
    });

    group('the previous process\'s files are not touched before they are '
        'read', () {
      test('a screen change before this session\'s marker keeps the '
          'previous marker as it was, and goes into the new one', () async {
        await detector.markSessionStarted(sessionId: 'old', screen: 'Crashed');
        final before = markerFile.readAsStringSync();

        final next = relaunch();
        await next.updateLastScreen('NewHome');
        await next.markSessionPaused();
        await next.markSessionResumed();
        expect(markerFile.readAsStringSync(), before);

        final report = await next.checkPreviousCrash();
        expect(report?.sessionId, 'old');
        expect(report?.lastScreen, 'Crashed');
        expect(report?.status, 'started');

        await next.markSessionStarted(sessionId: 'new');
        expect(marker()['session_id'], 'new');
        expect(marker()['last_screen'], 'NewHome');
        next.dispose();
      });

      test(
        'a pause before this session\'s marker is written into it',
        () async {
          final next = relaunch();
          await next.markSessionPaused();
          await next.markSessionStarted(sessionId: 'bg');
          expect(
            marker()['status'],
            'paused',
            reason: 'a kill while in the background is no crash',
          );
          next.dispose();
        },
      );

      test('breadcrumbs recorded before this session\'s marker do not '
          'replace the previous process\'s', () async {
        await detector.markSessionStarted(sessionId: 'old');
        await detector.persistBreadcrumbs('[{"message":"before crash"}]');

        final next = relaunch();
        await next.persistBreadcrumbs('[{"message":"new launch"}]');
        final report = await next.checkPreviousCrash();
        expect(report?.breadcrumbs, contains('before crash'));

        await next.markSessionStarted(sessionId: 'new');
        expect(
          breadcrumbFile.readAsStringSync(),
          contains('new launch'),
          reason: 'written with this session\'s marker',
        );
        next.dispose();
      });

      test('a released marker is not brought back by a late update', () async {
        await detector.markSessionStarted(sessionId: 'old');
        final next = relaunch();
        final updates = [
          for (var i = 0; i < 20; i++) next.updateLastScreen('Screen$i'),
        ];
        await next.checkPreviousCrash();
        await Future.wait(updates);
        expect(await markerFile.exists(), isFalse);
        expect(await relaunch().checkPreviousCrash(), isNull);
        next.dispose();
      });
    });

    test('overlapping updates leave a readable marker', () async {
      await detector.markSessionStarted(
        sessionId: 's',
        screen: 'WondersAppScaffold',
      );
      // Unawaited, as the SDK calls them: names of different lengths, so
      // interleaved writes would leave trailing bytes of a longer one.
      final writes = <Future<void>>[];
      for (var i = 0; i < 50; i++) {
        writes.add(
          detector.updateLastScreen(
            i.isEven ? 'ColoredBox' : 'WondersAppScaffold',
          ),
        );
        writes.add(detector.persistBreadcrumbs('[{"message":"$i"}]'));
        if (i % 7 == 0) writes.add(detector.markSessionPaused());
        if (i % 7 == 3) writes.add(detector.markSessionResumed());
      }
      final reading = relaunch().readPrevious();
      await Future.wait(writes);
      await reading;
      final m = marker();
      expect(m['session_id'], 's');
      expect(m['last_screen'], 'WondersAppScaffold');
      expect(json.decode(breadcrumbFile.readAsStringSync()), isList);
      expect(
        tmp.listSync().map((e) => e.path.split('/').last),
        unorderedEquals(['session_marker.json', 'breadcrumbs.json']),
        reason: 'no temporary file left behind',
      );
    });

    test('the heartbeat dates an unclean exit close to the death', () async {
      var now = DateTime.utc(2026, 12, 22, 10);
      final d = CrashDetector(
        directory: tmp,
        clock: () => now,
        heartbeatInterval: const Duration(milliseconds: 30),
      );
      await d.markSessionStarted(sessionId: 's');
      now = DateTime.utc(2026, 12, 22, 10, 2);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(
        marker()['last_seen_at'],
        now.millisecondsSinceEpoch,
        reason: 'the heartbeat records that the process is alive',
      );
      expect(
        marker()['last_active_at'],
        DateTime.utc(2026, 12, 22, 10).millisecondsSinceEpoch,
        reason: 'the last lifecycle change is unchanged',
      );
      final report = await relaunch().readPrevious();
      expect(report?.crash?.estimatedDeathTime, now);

      // Paused: no heartbeat (a paused marker reports no crash).
      await d.markSessionPaused();
      final paused = marker()['last_seen_at'];
      now = now.add(const Duration(minutes: 5));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(marker()['last_seen_at'], paused);

      // Ended: no heartbeat brings the marker back.
      await d.markSessionResumed();
      await d.markSessionEnded();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(await markerFile.exists(), isFalse);
      d.dispose();
    });

    test('estimatedDeathTime is the latest sign of life', () {
      final t0 = DateTime.utc(2026, 12, 22, 10);
      CrashReport report({DateTime? seen, String? crumbs}) => CrashReport(
        sessionId: 's',
        startedAt: t0,
        lastActiveAt: t0.add(const Duration(seconds: 5)),
        lastSeenAt: seen,
        status: 'started',
        breadcrumbs: crumbs,
      );
      expect(report().estimatedDeathTime, t0.add(const Duration(seconds: 5)));
      expect(
        report(seen: t0.add(const Duration(seconds: 70))).estimatedDeathTime,
        t0.add(const Duration(seconds: 70)),
      );
      expect(
        report(
          seen: t0.add(const Duration(seconds: 70)),
          crumbs: jsonEncode([
            {'time': '2026-12-22T10:01:30.000Z'},
          ]),
        ).estimatedDeathTime,
        DateTime.utc(2026, 12, 22, 10, 1, 30),
      );
      final fromCrumb =
          report(
            crumbs: jsonEncode([
              {'time': '2026-12-22T10:01:30.123456Z'},
            ]),
          ).estimatedDeathTime;
      expect(
        fromCrumb.toIso8601String(),
        '2026-12-22T10:01:30.123Z',
        reason: 'millisecond precision, like the other crash times',
      );
      expect(
        report(crumbs: '[{"time":"not a time"}]').estimatedDeathTime,
        t0.add(const Duration(seconds: 5)),
      );
    });
  });
}
