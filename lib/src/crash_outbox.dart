import 'dart:convert';
import 'dart:io';

/// Crash reports waiting for their export to be confirmed.
///
/// A crash report the next launch drains (the marker's unclean exit, an
/// in-process crash file, an exit record) is saved here, with every
/// attribute its span is sent with, before its source is deleted. It is
/// removed once the upload carrying its span succeeds. A launch that dies
/// before that sends the same report again on the next launch: same
/// `crash.report_id`, same session, screen and breadcrumbs as the first
/// send.
///
/// One instance per process; file operations run one after another, and
/// each write replaces the file atomically.
class CrashOutbox {
  static const _fileName = 'pending_reports.json';

  /// Reports kept at most; the oldest go first.
  static const maxReports = 32;

  /// Launches that send a report before it is given up on (an endpoint
  /// that keeps refusing it would otherwise keep it forever).
  static const maxSends = 10;

  final Directory _directory;
  Future<void> _tail = Future<void>.value();

  /// Span id → report id, for spans sent by this process.
  final _inFlight = <String, String>{};

  CrashOutbox({required Directory directory}) : _directory = directory;

  File get _file => File('${_directory.path}/$_fileName');

  Future<T> _serial<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Every pending report.
  Future<List<PendingReport>> load() => _serial(_read);

  /// Adds [reports] (a report whose id is already pending is skipped).
  Future<void> addAll(List<PendingReport> reports) => _serial(() async {
    if (reports.isEmpty) return;
    final all = await _read();
    final ids = {for (final r in all) r.id};
    for (final r in reports) {
      if (ids.add(r.id)) all.add(r);
    }
    await _write(all);
  });

  /// Counts one more send of each of [ids] and drops the reports that
  /// reached [maxSends] before this one. Returns the reports to send now.
  Future<List<PendingReport>> beginSend(Iterable<String> ids) =>
      _serial(() async {
        final wanted = ids.toSet();
        final all = await _read();
        final kept = <PendingReport>[];
        final send = <PendingReport>[];
        for (final r in all) {
          if (!wanted.contains(r.id)) {
            kept.add(r);
          } else if (r.sends < maxSends) {
            final next = r.copyWith(sends: r.sends + 1);
            kept.add(next);
            send.add(next);
          }
        }
        await _write(kept);
        return send;
      });

  /// Remembers that the span [spanId] carries report [reportId].
  void track(String spanId, String reportId) => _inFlight[spanId] = reportId;

  /// The upload carrying [spanIds] succeeded: their reports are removed.
  Future<void> confirmSpans(Iterable<String> spanIds) {
    final ids = <String>{};
    for (final s in spanIds) {
      final id = _inFlight.remove(s);
      if (id != null) ids.add(id);
    }
    if (ids.isEmpty) return Future<void>.value();
    return remove(ids);
  }

  /// Removes the reports [ids].
  Future<void> remove(Iterable<String> ids) => _serial(() async {
    final drop = ids.toSet();
    if (drop.isEmpty) return;
    final all = await _read();
    final kept = all.where((r) => !drop.contains(r.id)).toList();
    if (kept.length != all.length) await _write(kept);
  });

  Future<List<PendingReport>> _read() async {
    try {
      if (!await _file.exists()) return [];
      final list = json.decode(await _file.readAsString());
      if (list is! List) return [];
      return [
        for (final e in list)
          if (PendingReport.fromJson(e) case final r?) r,
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _write(List<PendingReport> reports) async {
    try {
      final keep =
          reports.length > maxReports
              ? reports.sublist(reports.length - maxReports)
              : reports;
      if (keep.isEmpty) {
        if (await _file.exists()) await _file.delete();
        return;
      }
      if (!await _directory.exists()) {
        await _directory.create(recursive: true);
      }
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString(json.encode([for (final r in keep) r.toJson()]));
      await tmp.rename(_file.path);
    } catch (_) {}
  }
}

/// A crash report waiting for its export: the span it is sent as, with
/// the attributes of its first send.
class PendingReport {
  final String id;
  final String spanName;
  final Map<String, Object> attributes;

  /// Launches that have sent it so far.
  final int sends;

  PendingReport({
    required this.id,
    required this.spanName,
    required this.attributes,
    this.sends = 0,
  });

  PendingReport copyWith({int? sends}) => PendingReport(
    id: id,
    spanName: spanName,
    attributes: attributes,
    sends: sends ?? this.sends,
  );

  Map<String, Object> toJson() => {
    'id': id,
    'span': spanName,
    'attributes': attributes,
    'sends': sends,
  };

  static PendingReport? fromJson(Object? e) {
    if (e is! Map) return null;
    final id = e['id'];
    final span = e['span'];
    final attrs = e['attributes'];
    if (id is! String || span is! String || attrs is! Map) return null;
    final out = <String, Object>{};
    for (final entry in attrs.entries) {
      final v = entry.value;
      if (entry.key is String && (v is String || v is num || v is bool)) {
        out[entry.key as String] = v as Object;
      }
    }
    final sends = e['sends'];
    return PendingReport(
      id: id,
      spanName: span,
      attributes: out,
      sends: sends is int ? sends : 0,
    );
  }
}
