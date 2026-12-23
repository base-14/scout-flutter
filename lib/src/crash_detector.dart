import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Detects app crashes by persisting session state to disk and checking
/// on next launch whether the previous session exited cleanly.
///
/// One instance per process. Every file operation runs one after another
/// (the marker was rewritten by several unawaited callers at once, and
/// overlapping writes left a corrupt file), and every write goes to a
/// temporary file renamed over the marker, so a process killed mid-write
/// leaves the old marker or the new one, never a mix.
///
/// The marker and breadcrumbs on disk belong to the previous process until
/// [markSessionStarted]: screen, lifecycle and breadcrumb updates made
/// before then are kept in memory and written with this process's marker,
/// so they can't overwrite (or bring back) what the previous process left.
class CrashDetector {
  static const _markerFileName = 'session_marker.json';
  static const _breadcrumbFileName = 'breadcrumbs.json';

  /// How often a running session's marker records that the process is
  /// still alive ([CrashReport.lastSeenAt]), so an unclean exit is dated
  /// close to when the process died.
  static const heartbeatInterval = Duration(seconds: 30);

  final Directory _directory;
  final DateTime Function() _clock;
  final int? _pid;
  final Duration _heartbeatInterval;

  Future<void> _tail = Future<void>.value();

  /// This process's marker, while it is on disk.
  Map<String, dynamic>? _marker;
  String? _screen;
  bool _paused = false;
  String? _pendingBreadcrumbs;
  Timer? _heartbeat;
  bool _heartbeatOn = true;
  PreviousSession? _previous;
  bool _previousRead = false;

  CrashDetector({
    required Directory directory,
    DateTime Function()? clock,
    int? processId,
    Duration heartbeatInterval = CrashDetector.heartbeatInterval,
  }) : _directory = directory,
       _clock = clock ?? DateTime.now,
       _pid = processId ?? _currentPid(),
       _heartbeatInterval = heartbeatInterval;

  static int? _currentPid() {
    try {
      return pid;
    } catch (_) {
      return null;
    }
  }

  File get _markerFile => File('${_directory.path}/$_markerFileName');
  File get _breadcrumbFile => File('${_directory.path}/$_breadcrumbFileName');

  /// Runs [op] after every operation queued before it.
  Future<T> _serial<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// What the previous process left: its marker and breadcrumbs, read once.
  /// Nothing is deleted until [releasePrevious]. Null when it left nothing
  /// (or a marker that can't be read).
  Future<PreviousSession?> readPrevious() => _serial(() async {
    if (_previousRead) return _previous;
    _previousRead = true;
    String? breadcrumbs;
    try {
      if (await _breadcrumbFile.exists()) {
        final s = await _breadcrumbFile.readAsString();
        if (s.isNotEmpty) breadcrumbs = s;
      }
    } catch (_) {}
    Map<String, dynamic>? data;
    try {
      if (await _markerFile.exists()) {
        data =
            json.decode(await _markerFile.readAsString())
                as Map<String, dynamic>;
      }
    } catch (_) {
      // Corrupt marker: no crash report; releasePrevious deletes it.
    }
    if (data == null && breadcrumbs == null) return null;
    _previous = PreviousSession(
      crash: data == null ? null : _crashReport(data, breadcrumbs),
      breadcrumbs: breadcrumbs,
      lastScreen: data?['last_screen'] as String?,
      pid: data?['pid'] as int?,
    );
    return _previous;
  });

  static CrashReport? _crashReport(
    Map<String, dynamic> data,
    String? breadcrumbs,
  ) {
    final status = data['status'] as String?;
    // "paused" means the app went to background normally — not a crash
    // from the Dart side's perspective.
    if (status == 'paused') return null;
    DateTime? utc(Object? ms) =>
        ms is int ? DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true) : null;
    return CrashReport(
      sessionId: data['session_id'] as String? ?? 'unknown',
      // UTC, so their ISO strings carry a zone: a local time without one
      // reads as UTC downstream and shifts the crash by the device's offset.
      startedAt: utc(data['started_at']) ?? utc(0)!,
      lastActiveAt: utc(data['last_active_at']),
      lastSeenAt: utc(data['last_seen_at']),
      lastScreen: data['last_screen'] as String?,
      status: status ?? 'unknown',
      breadcrumbs: breadcrumbs,
      pid: data['pid'] as int?,
    );
  }

  /// Deletes what the previous process left, once whatever it reports has
  /// been saved for sending. Never deletes this process's own files.
  Future<void> releasePrevious() => _serial(() async {
    _previousRead = true;
    _previous = null;
    if (_marker != null) return;
    for (final f in [_markerFile, _breadcrumbFile]) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  });

  /// Checks for a crash from the previous session and clears what it left.
  ///
  /// Returns a [CrashReport] if the previous session did not exit cleanly,
  /// or `null` if the previous session ended normally (or no marker exists).
  Future<CrashReport?> checkPreviousCrash() async {
    final previous = await readPrevious();
    await releasePrevious();
    return previous?.crash;
  }

  /// Writes a new session marker indicating the app is running. Without
  /// [heartbeat] the marker is only written on lifecycle and screen changes
  /// (for a marker no launch reads, as when a native engine reports
  /// crashes).
  Future<void> markSessionStarted({
    required String sessionId,
    String? screen,
    bool heartbeat = true,
  }) => _serial(() async {
    final now = _clock().millisecondsSinceEpoch;
    if (screen != null) _screen = screen;
    _heartbeatOn = heartbeat;
    _previousRead = true;
    _previous = null;
    _marker = {
      'session_id': sessionId,
      'started_at': now,
      'last_active_at': now,
      'last_seen_at': now,
      'status': _paused ? 'paused' : 'started',
      if (_screen != null) 'last_screen': _screen,
      if (_pid != null) 'pid': _pid,
    };
    await _writeMarker();
    final crumbs = _pendingBreadcrumbs;
    _pendingBreadcrumbs = null;
    if (crumbs != null) await _writeBreadcrumbs(crumbs);
    _syncHeartbeat();
  });

  /// Removes the marker: the session ended on purpose (RUM was disabled),
  /// so whatever happens to the process next is never reported as a crash
  /// of this session on a later launch.
  Future<void> markSessionEnded() => _serial(() async {
    _marker = null;
    _syncHeartbeat();
    try {
      final file = _markerFile;
      if (await file.exists()) await file.delete();
    } catch (_) {}
  });

  /// Updates the marker to "paused" — indicates a clean background transition.
  Future<void> markSessionPaused() => _updateStatus(paused: true);

  /// Updates the marker back to "started" when returning to foreground.
  Future<void> markSessionResumed() => _updateStatus(paused: false);

  /// Persists breadcrumbs to disk so they survive a crash.
  /// Called periodically by the SDK.
  Future<void> persistBreadcrumbs(String breadcrumbsJson) => _serial(() async {
    if (_marker == null) {
      // The file on disk may still be the previous process's.
      _pendingBreadcrumbs = breadcrumbsJson;
      return;
    }
    await _writeBreadcrumbs(breadcrumbsJson);
  });

  /// Updates the last known screen in the marker.
  Future<void> updateLastScreen(String screen) => _serial(() async {
    _screen = screen;
    final marker = _marker;
    if (marker == null) return;
    marker['last_screen'] = screen;
    marker['last_seen_at'] = _clock().millisecondsSinceEpoch;
    await _writeMarker();
  });

  /// Stops the heartbeat. For tests and teardown.
  void dispose() {
    _heartbeat?.cancel();
    _heartbeat = null;
  }

  Future<void> _updateStatus({required bool paused}) => _serial(() async {
    _paused = paused;
    final marker = _marker;
    if (marker != null) {
      final now = _clock().millisecondsSinceEpoch;
      marker['status'] = paused ? 'paused' : 'started';
      marker['last_active_at'] = now;
      marker['last_seen_at'] = now;
      await _writeMarker();
    }
    _syncHeartbeat();
  });

  /// Runs the heartbeat while this process's marker says it is running.
  void _syncHeartbeat() {
    final run = _marker != null && !_paused && _heartbeatOn;
    if (!run) {
      _heartbeat?.cancel();
      _heartbeat = null;
    } else if (_heartbeat == null && _heartbeatInterval > Duration.zero) {
      _heartbeat = Timer.periodic(_heartbeatInterval, (_) {
        _serial(() async {
          final marker = _marker;
          if (marker == null || _paused) return;
          marker['last_seen_at'] = _clock().millisecondsSinceEpoch;
          await _writeMarker();
        });
      });
    }
  }

  Future<void> _writeMarker() async {
    final marker = _marker;
    if (marker == null) return;
    await _atomicWrite(_markerFile, json.encode(marker));
  }

  Future<void> _writeBreadcrumbs(String breadcrumbsJson) =>
      _atomicWrite(_breadcrumbFile, breadcrumbsJson);

  Future<void> _atomicWrite(File target, String contents) async {
    try {
      if (!await _directory.exists()) {
        await _directory.create(recursive: true);
      }
      final tmp = File('${target.path}.tmp');
      await tmp.writeAsString(contents);
      await tmp.rename(target.path);
    } catch (_) {}
  }
}

/// What the previous process left behind.
class PreviousSession {
  /// Its unclean exit, or null when it ended cleanly (went to background).
  final CrashReport? crash;

  /// Its breadcrumbs, for a crash report of its death drained on this
  /// launch, whether or not [crash] is set.
  final String? breadcrumbs;

  /// The screen it was on last.
  final String? lastScreen;

  /// Its process id, when it recorded one.
  final int? pid;

  PreviousSession({this.crash, this.breadcrumbs, this.lastScreen, this.pid});
}

/// Info about a crash detected from the previous session.
class CrashReport {
  final String sessionId;
  final DateTime startedAt;

  /// The last lifecycle change (start, pause, resume).
  final DateTime? lastActiveAt;

  /// The last time the process wrote its marker: a lifecycle change, a
  /// screen change or a heartbeat.
  final DateTime? lastSeenAt;
  final String? lastScreen;
  final String status;
  final String? breadcrumbs;
  final int? pid;

  CrashReport({
    required this.sessionId,
    required this.startedAt,
    this.lastActiveAt,
    this.lastSeenAt,
    this.lastScreen,
    required this.status,
    this.breadcrumbs,
    this.pid,
  });

  /// The best estimate of when the process died: the latest of when it
  /// started, its last lifecycle change, its last marker write and its
  /// last breadcrumb. The process was alive at each of them, so the death
  /// came at or after this.
  DateTime get estimatedDeathTime {
    var best = startedAt;
    for (final t in [lastActiveAt, lastSeenAt, _lastBreadcrumbTime()]) {
      if (t != null && t.isAfter(best)) best = t;
    }
    // Milliseconds, like the other crash times (breadcrumb times carry
    // microseconds).
    return DateTime.fromMillisecondsSinceEpoch(
      best.millisecondsSinceEpoch,
      isUtc: true,
    );
  }

  DateTime? _lastBreadcrumbTime() {
    final raw = breadcrumbs;
    if (raw == null) return null;
    try {
      final list = json.decode(raw);
      if (list is! List || list.isEmpty) return null;
      final last = list.last;
      if (last is! Map) return null;
      final time = last['time'];
      // Older releases wrote local time without a zone; parse reads it as
      // local, which is what it was.
      return time is String ? DateTime.tryParse(time) : null;
    } catch (_) {
      return null;
    }
  }
}
