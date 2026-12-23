import 'package:flutter/services.dart';

class ScoutPlatformChannel {
  static const _channel = MethodChannel('com.base14.scout_flutter');

  // Multi-method dispatch — earlier `setAnrHandler` overwrote the
  // single channel handler; with `onUiHangDetected` (and future
  // bridges) sharing the same channel we route to per-method
  // listeners instead.
  static final Map<String, void Function(dynamic)> _listeners = {};
  static bool _routerInstalled = false;

  static void _ensureRouter() {
    if (_routerInstalled) return;
    _routerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      final h = _listeners[call.method];
      if (h == null) return;
      try {
        h(call.arguments);
      } catch (_) {
        // Listener errors must never propagate back across the
        // method channel — Flutter would log them as unhandled.
      }
    });
  }

  static Future<void> startAnrDetection({required int thresholdMs}) async {
    await _channel.invokeMethod('startAnrDetection', {
      'thresholdMs': thresholdMs,
    });
  }

  static Future<void> stopAnrDetection() async {
    await _channel.invokeMethod('stopAnrDetection');
  }

  /// iOS only — start the UI-hang detector (separate from ANR).
  /// Fires `onUiHangDetected` every time the main thread blocks for
  /// at least `thresholdMs`. No-op on Android (Choreographer-based
  /// detection runs there instead).
  static Future<void> startUiHangDetection({required int thresholdMs}) async {
    try {
      await _channel.invokeMethod('startUiHangDetection', {
        'thresholdMs': thresholdMs,
      });
    } catch (_) {
      // MethodNotImplemented on Android — expected, ignore.
    }
  }

  static Future<void> stopUiHangDetection() async {
    try {
      await _channel.invokeMethod('stopUiHangDetection');
    } catch (_) {
      // ignore
    }
  }

  static Future<String> getTimezone() async {
    try {
      final result = await _channel.invokeMethod<String>('getTimezone');
      return result ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<String> getOsBuild() async {
    try {
      final result = await _channel.invokeMethod<String>('getOsBuild');
      return result ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<bool> isDeviceCompromised() async {
    try {
      final result = await _channel.invokeMethod<bool>('isDeviceCompromised');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<int?> getBatteryDischargeRate() async {
    try {
      return await _channel.invokeMethod<int>('getBatteryDischargeRate');
    } catch (_) {
      return null;
    }
  }

  /// Epoch milliseconds at which the OS started this process, or null
  /// when unavailable: web/desktop (MissingPluginException), Android
  /// below API 24, iOS prewarmed launches, or any channel error. Callers
  /// must fall back — never substitute "now", which would read as ~0.
  static Future<int?> getProcessStartTimeMillis() async {
    try {
      final v = await _channel.invokeMethod<num>('getProcessStartTimeMillis');
      if (v == null) return null;
      final ms = v.toInt();
      return ms > 0 ? ms : null;
    } catch (_) {
      return null;
    }
  }

  static Future<String> getNetworkSubtype() async {
    try {
      final result = await _channel.invokeMethod<String>('getNetworkSubtype');
      return result ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<String> getCpuArch() async {
    try {
      final result = await _channel.invokeMethod<String>('getCpuArch');
      return result ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<Map<String, dynamic>> getMemoryUsage() async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'getMemoryUsage',
    );
    return result ?? {};
  }

  static Future<Map<String, dynamic>> getCpuUsage() async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'getCpuUsage',
    );
    return result ?? {};
  }

  /// Retrieve pending native crash reports from the previous session.
  ///
  /// Returns a list of crash report maps, each with keys:
  /// - `crash_type`: "jvm_exception", "native_signal", "mach", "signal", etc.
  /// - `crash_reason`: exception message or signal name
  /// - `crash_timestamp`: ISO 8601 timestamp
  /// - `crash_thread_name`: thread that crashed
  /// - `crash_stack_trace`: stack trace string
  ///
  /// Each report is deleted as it is read, unless [keep] is set (Android):
  /// then each carries its file name under `scout_file` and stays until
  /// [deleteNativeCrashReports] removes it.
  static Future<List<Map<String, dynamic>>> getNativeCrashReports({
    bool keep = false,
  }) async {
    final result = await _channel.invokeListMethod<Map>(
      'getNativeCrashReports',
      keep ? {'keep': true} : null,
    );
    if (result == null) return [];
    return result.map((r) => Map<String, dynamic>.from(r)).toList();
  }

  /// Android only — deletes the crash reports [files] (their `scout_file`
  /// names) that [getNativeCrashReports] handed out with `keep`.
  static Future<void> deleteNativeCrashReports(List<String> files) async {
    if (files.isEmpty) return;
    try {
      await _channel.invokeMethod('deleteNativeCrashReports', {'files': files});
    } catch (_) {}
  }

  /// iOS only — drain MetricKit crash + hang diagnostic payloads that
  /// the OS delivered asynchronously since the last call. Returns an
  /// empty list on Android.
  static Future<List<Map<String, dynamic>>> getMetricKitReports() async {
    try {
      final result = await _channel.invokeListMethod<Map>(
        'getMetricKitReports',
      );
      if (result == null) return [];
      return result.map((r) => Map<String, dynamic>.from(r)).toList();
    } catch (_) {
      // Method not implemented on Android — that's expected.
      return [];
    }
  }

  /// Android only — drain `ApplicationExitInfo` records (API 30+).
  /// Captures ANRs, OOM kills, native crashes, JVM crashes the OS knew
  /// about even when the in-process handlers couldn't write to disk.
  /// Returns an empty list on iOS and on Android API < 30.
  static Future<List<Map<String, dynamic>>> getExitInfoReports({
    int maxTombstoneBytes = 131072,
  }) async {
    try {
      final result = await _channel.invokeListMethod<Map>(
        'getExitInfoReports',
        {'maxTombstoneBytes': maxTombstoneBytes},
      );
      if (result == null) return [];
      return result.map((r) => Map<String, dynamic>.from(r)).toList();
    } catch (_) {
      // Method not implemented on iOS — that's expected.
      return [];
    }
  }

  /// Set up handler for ANR events from native side.
  static void setAnrHandler(
    void Function(int durationMs, Map<String, dynamic>? dump) onAnr,
  ) {
    _ensureRouter();
    _listeners['onAnrDetected'] = (args) {
      if (args is int) {
        onAnr(args, null);
      } else if (args is Map) {
        final duration = args['duration'];
        if (duration is int) {
          onAnr(duration, Map<String, dynamic>.from(args));
        }
      }
    };
  }

  /// Push the latest breadcrumb buffer to the native side so each native
  /// crash report carries the breadcrumbs current at crash time. On iOS
  /// this lands in the native crash reporter's user info and rides into
  /// the crash report.
  /// On Android the call is a no-op — the on-disk file (kept across
  /// launches by [CrashDetector]) is the authoritative source there.
  static Future<void> setBreadcrumbs(String json) async {
    try {
      await _channel.invokeMethod('setBreadcrumbs', {'json': json});
    } catch (_) {
      // MissingPluginException on platforms without an impl — expected.
    }
  }

  /// iOS only — handler for sub-ANR UI hangs (≥ `iosHangThresholdMs`).
  static void setUiHangHandler(void Function(int durationMs) onHang) {
    _ensureRouter();
    _listeners['onUiHangDetected'] = (args) {
      if (args is int) onHang(args);
    };
  }

  /// The session id and anonymous id the native engine stamps on every
  /// exported span, or null when no engine is running (web/desktop, or
  /// native delegation failed). In delegating mode these — not the
  /// Dart-side `SessionManager` ids — are what the backend sees.
  static Future<
    ({
      String sessionId,
      String anonymousId,
      bool? sampled,
      String? samplingSource,
    })?
  >
  getSessionIdentity() async {
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>(
        'getSessionIdentity',
      );
      final sessionId = r?['sessionId'];
      if (sessionId is! String || sessionId.isEmpty) return null;
      final anonymousId = r?['anonymousId'];
      final sampled = r?['sampled'];
      final source = r?['samplingSource'];
      return (
        sessionId: sessionId,
        anonymousId: anonymousId is String ? anonymousId : '',
        sampled: sampled is bool ? sampled : null,
        samplingSource: source is String && source.isNotEmpty ? source : null,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<bool> initNativeDelegate(Map<String, dynamic> args) async {
    try {
      final r = await _channel.invokeMethod<bool>('initNativeDelegate', args);
      return r ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<String?> readOwner() async {
    try {
      return await _channel.invokeMethod<String>('readOwner');
    } catch (_) {
      return null;
    }
  }

  static Future<void> setScreen(String name) async {
    try {
      await _channel.invokeMethod('setScreen', {'name': name});
    } catch (_) {}
  }

  /// Forwards the app's per-user sampling value to the native session owner,
  /// which applies it from its next session start.
  static Future<void> setUserSampling(bool? value) async {
    try {
      await _channel.invokeMethod('setUserSampling', {'value': value});
    } catch (_) {}
  }

  /// Forwards the RUM kill switch to the native engine (which flushes and
  /// ends its session on disable, and starts a fresh one on enable) and to
  /// the plugin's crash reporter, so crashes while disabled are never
  /// replayed.
  static Future<void> setEnabled(bool value) async {
    try {
      await _channel.invokeMethod('setEnabled', {'value': value});
    } catch (_) {}
  }

  /// Forwards the user to the native owner, which rotates its session on a
  /// user switch while user sampling is in play.
  static Future<void> setUser({
    required String? id,
    Map<String, String> attributes = const {},
  }) async {
    try {
      await _channel.invokeMethod('setUser', {
        'id': id,
        'attributes': attributes,
      });
    } catch (_) {}
  }

  static Future<void> clearUser() async {
    try {
      await _channel.invokeMethod('clearUser');
    } catch (_) {}
  }

  static Future<void> ingestSpans(String json) async {
    try {
      await _channel.invokeMethod('ingestSpans', {'json': json});
    } catch (_) {}
  }

  static Future<void> ingestLogs(String json) async {
    try {
      await _channel.invokeMethod('ingestLogs', {'json': json});
    } catch (_) {}
  }

  static Future<void> ingestMetrics(String json) async {
    try {
      await _channel.invokeMethod('ingestMetrics', {'json': json});
    } catch (_) {}
  }

  static Future<void> pushForwardedBreadcrumbs(String json) async {
    try {
      await _channel.invokeMethod('pushBreadcrumbs', {'json': json});
    } catch (_) {}
  }
}
