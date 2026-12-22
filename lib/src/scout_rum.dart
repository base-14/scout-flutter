import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:battery_plus/battery_plus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart'
    show BatchSpanProcessorConfig;
import 'package:flutterrific_opentelemetry/flutterrific_opentelemetry.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'auto_name_navigator_observer.dart';
import 'cold_start_tracker.dart';
import 'fixed_http_metric_exporter.dart';
import 'fixed_http_log_exporter.dart';
import 'fixed_http_span_exporter.dart';
import 'frame_metrics_collector.dart';
import 'long_task_detector.dart';
import 'native_vitals_collector.dart';
import 'offline_queue.dart';
import 'scout_debug_logger.dart';
import 'scout_debug_span_exporter.dart';
import 'scout_dio_interceptor.dart';
import 'scout_enabled_gate.dart';
import 'scout_http_overrides.dart';
import 'scope.dart';
import 'scout_log_batcher.dart';
import 'scout_logger.dart' as scout_log;
import 'scout_platform_channel.dart';
import 'scout_rum_config.dart';
import 'scout_sample_gate.dart';
import 'scout_session_sampler.dart';
import 'session_manager.dart';
import 'breadcrumb_manager.dart';
import 'crash_detector.dart';
import 'crash_outbox.dart';
import 'report_ids.dart';
import 'global_tap_detector.dart';
import 'scroll_observer.dart';
import 'uuid.dart';
import 'bridge_span_exporter.dart';
import 'bridge_metric_exporter.dart';

/// Main entry point for Scout Flutter RUM.
///
/// Call [initialize] in your `main()` before `runApp()`.
/// That's it — taps, lifecycle, and errors are tracked automatically.
///
/// For navigation tracking, add [navigatorObserver] to your app:
/// ```dart
/// MaterialApp(
///   navigatorObservers: [ScoutFlutter.navigatorObserver],
/// )
/// ```
class ScoutFlutter {
  ScoutFlutter._();

  static ScoutFlutterConfig? _config;
  static final BreadcrumbManager _breadcrumbManager = BreadcrumbManager();
  static Map<String, Object> _userAttributes = {};
  static Map<String, Object> _sessionAttributes = {};
  static GlobalTapDetector? _tapDetector;
  static LongTaskDetector? _longTaskDetector;
  static AppLifecycleListener? _lifecycleListener;

  /// Mirror of the most recently entered screen, updated by any
  /// observer instance returned from `navigatorObserver`. Decoupled
  /// from a specific observer so apps with nested Navigators (e.g.
  /// CupertinoTabView per tab) can attach a fresh observer to each
  /// without Flutter's "observer already has a navigator" assertion.
  static String? _currentScreenName;
  static FrameMetricsCollector? _frameMetricsCollector;
  static NativeVitalsCollector? _nativeVitalsCollector;
  static ColdStartTracker? _coldStartTracker;
  static bool _delegating = false;
  static dynamic _meter;
  static String _connectivityType = 'unknown';
  static String _networkSubtype = '';
  static String _deviceOrientation = 'unknown';
  static WidgetsBindingObserver? _orientationObserver;
  static SessionManager? _sessionManager;

  /// The app-supplied per-user sampling value used at the next session start
  /// (`null` means no opinion). Persisted in [_userSamplingFile].
  static bool? _pendingUserSampling;
  static File? _userSamplingFile;

  /// Set once [setUserSampling] runs, so init-time hydration never overwrites
  /// a newer runtime value.
  static bool _userSamplingSetAtRuntime = false;

  /// RUM kill switch. Every emit path, the sampler, the span processor and
  /// the metric exporter read it, so flipping it stops all signals at once.
  /// Not persisted: each launch takes it from [ScoutFlutterConfig.enabled]
  /// unless [setEnabled] ran before [initialize].
  static bool _enabled = true;

  /// Set once [setEnabled] runs, so a pre-init call wins over the config.
  static bool _enabledSetAtRuntime = false;

  /// Set by [initialize]; before that [setEnabled] only records the value.
  static bool _initializeCalled = false;

  /// Set when the bootstrap has applied the launch state and built the
  /// pipeline; from then on [setEnabled] runs the full transition.
  static bool _coreReady = false;

  /// Transitions run one after another, in call order.
  static Future<void> _transitions = Future<void>.value();

  /// The launch started disabled, so the previous launch's crash marker and
  /// the native crash reports were left in place for the first enabled
  /// point of this process.
  static bool _crashChecksPending = false;

  /// Epoch ms at which RUM went disabled, persisted until the next enabled
  /// point (`scout_disabled_since`). Exit-info deaths at or after it
  /// happened while disabled and are never reported.
  static int? _disabledSinceMs;
  static File? _disabledSinceFile;
  static Directory? _docsDir;
  static EnabledGatedSpanProcessor? _spanProcessor;
  static EnabledGatedMetricExporter? _metricExporter;
  static MetricReader? _metricReader;
  // Fail-closed default so nothing can leak before initialize() wires
  // the real gate; error-class telemetry still bypasses it.
  static ScoutSampleGate _sampleGate = ScoutSampleGate(
    sessionResolver: () => null,
    alwaysCaptureErrors: true,
  );
  static scout_log.ScoutLogger? _logger;

  /// Logs emitted after [initialize] but before the bootstrap has built the
  /// logging pipeline. [isInitialized] turns true before the logger exists,
  /// so without this buffer an app's first log lines were silently dropped.
  /// Replayed through the normal path once the logger is ready.
  static List<scout_log.ScoutLogEntry>? _earlyLogs;
  static const _kEarlyLogCap = 500;
  static FixedHttpLogExporter? _logExporter;
  static ScoutLogBatcher? _logBatcher;
  static OfflineQueue? _offlineQueue;
  static Timer? _offlineFlushTimer;
  static ScoutDioInterceptor? _dioInterceptor;
  static DebugPrintCallback? _originalDebugPrint;
  static StreamSubscription? _connectivitySubscription;
  static HttpOverrides? _previousHttpOverrides;
  static bool _flushing = false;
  static String? _activeTraceId;
  static String? _activeSpanId;
  static CrashDetector? _crashDetector;
  static CrashOutbox? _crashOutbox;
  static ScoutDebugLogger _debugLogger = const ScoutDebugLogger(enabled: false);
  // Cross-session stable identifier — persisted to disk on first init,
  // hydrated on every subsequent launch. Attached as `user.anonymous_id`
  // on every span so backends can group sessions by user without
  // requiring an authenticated identity. Cleared by `clearUser()`.
  static String? _anonymousId;
  // Wall-clock when `initialize()` was called. Used for the
  // `error.time_since_app_start_ms` attribute so a backend can tell
  // crash-at-launch from crash-during-session at a glance.
  static int? _appStartedAtMs;
  // Most recent navigation. Fed into `view.referrer` on the next
  // screen_view emission. Reset on `clearUser()`-style scope flush.
  static String? _previousScreenName;
  static bool _hasNavigated = false;
  // Latest aggregated scroll metrics for the active screen. Decorated
  // onto the next emitted span via `_commonAttributes`. Reset on
  // navigation so each screen reports its own depth.
  static ScoutScrollMetrics? _latestScroll;
  // For INV (Interaction to Next View) vital — timestamp of the most
  // recent user_interaction and the screen it happened on. When a
  // screen_view fires soon after on a *different* screen, the delta
  // is the user-perceived navigation latency.
  static int? _lastInteractionAtMs;
  static String? _lastInteractionScreen;
  // Window after a tap during which a subsequent screen_view is
  // considered the navigation result of that tap. Anything later is
  // discarded — the user probably tapped, did something else, then
  // navigated by other means.
  static const int _invWindowMs = 5000;

  /// Current config, or null if not initialized.
  static ScoutFlutterConfig? get config => _config;

  /// Whether the SDK has been initialized.
  static bool get isInitialized => _config != null;

  /// Access the breadcrumb manager.
  static BreadcrumbManager get breadcrumbManager => _breadcrumbManager;

  /// Identity last reported by the native engine. Set only when an engine
  /// answered, i.e. when the native side is the exporter and its ids are
  /// the ones that reach the backend.
  static ({
    String sessionId,
    String anonymousId,
    bool? sampled,
    String? samplingSource,
  })?
  _nativeIdentity;

  static void _adoptNativeIdentity(
    ({
      String sessionId,
      String anonymousId,
      bool? sampled,
      String? samplingSource,
    })
    native,
  ) {
    _nativeIdentity = native;
    _sessionManager?.adoptExternalSampling(
      native.sampled,
      samplingSource: native.samplingSource,
    );
  }

  /// Completes once the bootstrap knows who exports: the native engine
  /// (its ids are authoritative) or the Dart SDK itself. Until then the
  /// Dart `SessionManager` id exists but may never reach the backend, so
  /// the public getters withhold it.
  static Completer<void>? _identityResolved;

  static bool get _isIdentityResolved =>
      _identityResolved?.isCompleted ?? false;

  static void _markIdentityResolved() {
    final c = _identityResolved;
    if (c != null && !c.isCompleted) c.complete();
  }

  /// Current session ID — the one stamped on exported telemetry.
  ///
  /// When the native engine is the exporter (Android/iOS since 0.2.0) it
  /// owns session rotation, so this returns the native id as of the last
  /// [refreshSessionIdentity] (init, app resume, WebView shim inject).
  /// Elsewhere it is the Dart `SessionManager` id. Null until
  /// [initialize]'s asynchronous bootstrap has settled which of the two
  /// applies — await [refreshSessionIdentity] to block on that.
  ///
  /// Null while RUM is disabled ([isEnabled] is false): there is no session
  /// then, and the next [setEnabled] `(true)` starts a new one.
  static String? get sessionId {
    if (!_enabled) return null;
    return _nativeIdentity?.sessionId ??
        (_isIdentityResolved ? _sessionManager?.sessionId : null);
  }

  /// Re-read the session and anonymous ids from the native engine and
  /// return the pair that exported telemetry carries. Waits (up to 5 s)
  /// for an in-flight [initialize] bootstrap to settle first, and falls
  /// back to the Dart-side ids when no engine is running.
  static Future<({String sessionId, String anonymousId})>
  refreshSessionIdentity() async {
    final pending = _identityResolved;
    if (pending != null && !pending.isCompleted) {
      try {
        await pending.future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    // While disabled there is no session to follow; the next enable reads
    // the owner's fresh one.
    if (_enabled) {
      final native = await ScoutPlatformChannel.getSessionIdentity();
      if (native != null && _enabled) _adoptNativeIdentity(native);
    }
    return (sessionId: sessionId ?? '', anonymousId: anonymousId ?? '');
  }

  /// Stable per-install anonymous identifier (UUID v4), persisted to
  /// the temp directory and reused across launches until the install
  /// is removed. Exposed for the WebView bridge so embedded web pages
  /// can adopt the native identity.
  ///
  /// Like [sessionId], reflects the native engine's id when it is the
  /// exporter.
  static String? get anonymousId =>
      _nativeIdentity?.anonymousId.isNotEmpty == true
          ? _nativeIdentity!.anonymousId
          : (_isIdentityResolved ? _anonymousId : null);

  /// Re-emit a span received from a bridged WebView. Used by
  /// `ScoutWebViewBridge`; not a stable public API for app code.
  ///
  /// Native common attributes (session_id, device.*, app.*, etc.) are
  /// merged on top so all spans share the native session even if the
  /// web payload carried its own. `span.source = "webview"` should be
  /// set by the caller.
  static void emitBridgedSpan(String type, Map<String, Object> attributes) {
    _emitSpan(type, {...attributes, ..._commonAttributes()});
  }

  /// Dio interceptor for custom Dio adapter users.
  static ScoutDioInterceptor get dioInterceptor {
    _dioInterceptor ??= ScoutDioInterceptor(
      firstPartyHosts: _config?.firstPartyHosts,
      onRequestCompleted: _onHttpRequestCompleted,
      onTraceContextCreated: (traceId, spanId) {
        _activeTraceId = traceId;
        _activeSpanId = spanId;
      },
    );
    return _dioInterceptor!;
  }

  /// Navigator observer for automatic screen tracking. Returns a
  /// fresh instance on every read so the same SDK can be attached to
  /// multiple `Navigator`s — root + per-tab CupertinoTabView, nested
  /// modal navigators, etc. All instances funnel events into shared
  /// static state so dashboards see one coherent screen timeline.
  static NavigatorObserver get navigatorObserver {
    return AutoNameNavigatorObserver(
      onScreenChanged: (screenName) {
        try {
          _currentScreenName = screenName;
          if (_delegating) ScoutPlatformChannel.setScreen(screenName);
          final isFirst = !_hasNavigated;
          _hasNavigated = true;
          _emitSpan('screen_view', {
            'screen.name': screenName,
            'view.id': uuidV4(),
            'view.loading_type': isFirst ? 'initial_load' : 'route_change',
            'view.is_active': true,
            if (_previousScreenName != null && !isFirst)
              'view.referrer': _previousScreenName!,
            ..._commonAttributes(),
          });
          // INV (Interaction to Next View) — if a tap happened on the
          // outgoing screen within the window, the elapsed time to
          // this new screen is the navigation latency the user felt.
          final tapAt = _lastInteractionAtMs;
          final tapScreen = _lastInteractionScreen;
          if (tapAt != null && tapScreen != null && tapScreen != screenName) {
            final invMs = DateTime.now().millisecondsSinceEpoch - tapAt;
            if (invMs >= 0 && invMs <= _invWindowMs) {
              _emitVital(
                'inv',
                durationMs: invMs,
                type: 'navigation',
                extra: {
                  'vital.from_screen': tapScreen,
                  'vital.to_screen': screenName,
                },
              );
            }
          }
          _lastInteractionAtMs = null;
          _lastInteractionScreen = null;

          _previousScreenName = screenName;
          _latestScroll = null;
          ScoutScrollObserver.resetGlobal();
          _crashDetector?.updateLastScreen(screenName);
          addBreadcrumb('navigation', 'screen: $screenName');
        } catch (_) {}
      },
      onScreenLoadTime: (screenName, loadTime) {
        try {
          _emitSpan('screen_load', {
            'screen.name': screenName,
            'screen.load_time': loadTime.inMilliseconds / 1000.0,
            ..._commonAttributes(),
          });
        } catch (_) {}
      },
      onScreenEnter: (screenName) {
        try {
          if (!isInitialized) return;
          addBreadcrumb('view_session', 'entered: $screenName');
        } catch (_) {}
      },
      onScreenExit: (screenName, timeSpent) {
        try {
          _emitSpan('view_session', {
            'screen.name': screenName,
            'view.time_spent': timeSpent.inMilliseconds / 1000.0,
            ..._commonAttributes(),
          });
          addBreadcrumb(
            'view_session',
            'exited: $screenName (${timeSpent.inMilliseconds}ms)',
          );
        } catch (_) {}
      },
    );
  }

  /// Initialize Scout Flutter RUM. Call this in `main()` before `runApp()`.
  ///
  /// This automatically sets up:
  /// - Tap detection (via global pointer route)
  /// - Lifecycle tracking
  /// - Error tracking
  ///
  /// For navigation tracking, add [navigatorObserver] to your app's
  /// navigatorObservers list.
  static Future<void> initialize({required ScoutFlutterConfig config}) async {
    _appStartedAtMs ??= DateTime.now().millisecondsSinceEpoch;
    // Decided before anything is wired, so even the first error handler
    // call honours it. A setEnabled() made before initialize wins.
    if (!_enabledSetAtRuntime) _enabled = config.enabled;
    _initializeCalled = true;
    WidgetsFlutterBinding.ensureInitialized();
    if (config.enableStartupTracking) {
      // Armed before runApp() so the post-frame callback lands on the
      // app's real first frame; the tracker's stopwatch (the fallback
      // anchor) starts here too, exactly where 0.2.x started it.
      _coldStartTracker ??= ColdStartTracker(onColdStart: _onColdStart);
      _coldStartTracker!.armFirstFrame();
    }
    if (config.enableErrorTracking) {
      _setupErrorHandlers();
    }
    _identityResolved ??= Completer<void>();
    if (config.enableLogging && _logger == null) _earlyLogs ??= [];
    unawaited(_bootstrap(config));
  }

  static Future<void> _bootstrap(ScoutFlutterConfig config) async {
    try {
      final tempDir = await getTemporaryDirectory();
      final crashDir = Directory('${tempDir.path}/scout_crash');
      _crashDetector = CrashDetector(directory: crashDir);
      _crashOutbox = CrashOutbox(directory: crashDir);
    } catch (_) {}
    if (config.enableErrorTracking) {
      _setupErrorHandlers();
    }
    var bootEnabled = _enabled;
    try {
      bootEnabled = await _initializeCore(
        config,
      ).timeout(const Duration(seconds: 30));
    } catch (e) {
      debugPrint('ScoutFlutter: initialization failed or timed out: $e');
      _debugLogger.error('initialization failed or timed out: $e');
    } finally {
      // A failed bootstrap still settles the question: nothing native is
      // exporting, so the Dart ids are the ones to report.
      _markIdentityResolved();
    }
    _coreReady = true;
    // setEnabled() calls that landed while the bootstrap ran only flipped
    // the gate; run the transition they asked for now.
    if (_enabled != bootEnabled) _scheduleTransition(_enabled);
  }

  /// Whether a `debugPrint` message may be captured as a log by
  /// `capturePrintStatements`. The SDK's own `[scout]` diagnostics
  /// (emitted by `debugLogging`) must never be re-ingested: every
  /// captured log prints another `[scout] log [...]` line, which
  /// would loop forever and flood the log exporter.
  @visibleForTesting
  static bool shouldCapturePrint(String message) =>
      !message.startsWith('[scout]');

  /// Builds the pipeline and returns the enabled state it applied (the
  /// session, the native engine and crash handling follow that state).
  static Future<bool> _initializeCore(ScoutFlutterConfig config) async {
    _debugLogger = ScoutDebugLogger(enabled: config.debugLogging);
    final tempDir = await getTemporaryDirectory();

    // Hydrate (or mint + persist) the cross-session anonymous user id.
    // Stored under the app's Documents dir so it survives cache wipes
    // and Flutter hot restarts. Failure is non-fatal — we just lose
    // cross-session correlation for this run.
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final anonFile = File('${docsDir.path}/scout_anonymous_id');
      if (await anonFile.exists()) {
        _anonymousId = (await anonFile.readAsString()).trim();
      }
      if (_anonymousId == null || _anonymousId!.isEmpty) {
        _anonymousId = uuidV4();
        await anonFile.writeAsString(_anonymousId!);
      }
    } catch (_) {
      // Storage failed — fall back to in-memory only for this session.
      _anonymousId ??= uuidV4();
    }

    // Per-user sampling must be in memory before the SessionManager below
    // decides the first session.
    await _hydrateUserSampling(config);

    try {
      _docsDir = await getApplicationDocumentsDirectory();
      _disabledSinceFile = File('${_docsDir!.path}/scout_disabled_since');
      if (await _disabledSinceFile!.exists()) {
        _disabledSinceMs = int.tryParse(
          (await _disabledSinceFile!.readAsString()).trim(),
        );
      }
    } catch (_) {}

    // The state this bootstrap applies. A setEnabled() landing later only
    // flips the gate; _bootstrap runs the transition once the pipeline is up.
    final bootEnabled = _enabled;
    _debugLogger.rumEnabled(bootEnabled, reason: 'init');

    // Session manager FIRST — before the tracer, meter, and every
    // detector. The sampling gates fail closed when no session exists,
    // so anything wired before this point would drop its telemetry;
    // creating the session up front means startup spans (long_task,
    // app_startup, early frames) are subject to the same per-session
    // sampling as everything else instead of leaking past it.
    //
    // Disabled at launch: no session at all. Nothing is minted, and the
    // persisted one is neither resumed nor touched, so a forced wake-up
    // outside working hours never counts as a session.
    if (bootEnabled) {
      _sessionManager = _newSessionManager(config);
      try {
        final docsDir = _docsDir ?? await getApplicationDocumentsDirectory();
        await _sessionManager!.start(directory: docsDir);
      } catch (_) {}
    }

    // Single sampling gate shared by every span/metric/log emit path.
    _sampleGate = ScoutSampleGate(
      sessionResolver: () => _sessionManager,
      alwaysCaptureErrors: config.alwaysCaptureErrors,
      enabledResolver: () => _enabled,
    );

    final resourceAttrs = <String, Object>{
      if (config.environment != null) 'environment': config.environment!,
      ...?config.resourceAttributes,
      ...await _collectDeviceAttributes(),
      'scout.flutter.version': kScopeVersion,
    };

    // Build the HTTP endpoint for export (both traces and metrics).
    String httpEndpoint = config.endpoint;
    if (!httpEndpoint.startsWith('http://') &&
        !httpEndpoint.startsWith('https://')) {
      httpEndpoint =
          config.secure ? 'https://$httpEndpoint' : 'http://$httpEndpoint';
    }

    // Keep-alive connections must outlive the gap between export ticks,
    // or every beacon pays a fresh TCP + TLS handshake (the server
    // re-sends its certificate chain each time).
    final spanLogIdleTimeout = Duration(
      seconds: config.exportIntervalSeconds + 35,
    );
    final metricIdleTimeout = Duration(
      seconds: config.effectiveMetricExportIntervalSeconds + 35,
    );

    _delegating = await ScoutPlatformChannel.initNativeDelegate({
      'serviceName': config.serviceName,
      'endpoint': httpEndpoint,
      'headers': config.headers,
      if (config.environment != null) 'environment': config.environment,
      'sessionSampleRate': config.sessionSampleRate,
      'scoutFlutterVersion': kScopeVersion,
      'exportIntervalSeconds': config.exportIntervalSeconds,
      'maxExportBatchSize': config.maxExportBatchSize,
      'maxQueueSize': config.maxQueueSize,
      'maxRetries': config.maxRetries,
      'vitalsCollectionIntervalSeconds': config.vitalsCollectionIntervalSeconds,
      'offlineBufferEnabled': config.offlineBufferEnabled,
      'maxOfflineStorageMb': config.maxOfflineStorageMb,
      'enableMemoryMetrics': config.enableMemoryMetrics,
      'enableCpuMetrics': config.enableCpuMetrics,
      'enableFrameMetrics': config.enableFrameMetrics,
      'metricExportIntervalSeconds': config.metricExportIntervalSeconds ?? -1,
      'debugLogging': config.debugLogging,
      'enabled': bootEnabled,
      if (_pendingUserSampling != null) 'userSampling': _pendingUserSampling,
      if (config.firstPartyHosts != null)
        'firstPartyHosts': config.firstPartyHosts,
    });
    // The engine now owns the session; pick up the ids it will stamp so
    // ScoutFlutter.sessionId / anonymousId describe what is exported.
    if (_delegating) {
      // A host app's native owner may have started its session before this
      // layer existed; forwarding hands it the value for its next session.
      // A runtime null (setUserSampling(null) / clearUser) is forwarded too,
      // so the owner drops a value it stored on an earlier launch.
      if (_pendingUserSampling != null || _userSamplingSetAtRuntime) {
        await ScoutPlatformChannel.setUserSampling(_pendingUserSampling);
      }
      // setUser calls made before delegation settled (apps restore the
      // signed-in user right after initialize) only reached this layer.
      // Hand the identity to the owner so its rotation rule sees it.
      final id = userId;
      if (id != null) {
        await ScoutPlatformChannel.setUser(
          id: id,
          attributes: {
            for (final e in _userAttributes.entries)
              if (e.key != 'user.id') e.key: e.value.toString(),
          },
        );
      }
      // Disabled: the owner has no session to report.
      if (bootEnabled) {
        final native = await ScoutPlatformChannel.getSessionIdentity();
        if (native != null) _adoptNativeIdentity(native);
      }
    }
    _markIdentityResolved();

    // Force HTTP for spans (FlutterOTel defaults to gRPC on mobile).
    // FixedHttpSpanExporter holds one keep-alive connection; the upstream
    // OtlpHttpSpanExporter opens a new connection per batch.
    final SpanExporter spanExporter =
        _delegating
            ? BridgeSpanExporter(kScopeName)
            : config.debugLogging
            ? ScoutDebugSpanExporter(
              FixedHttpSpanExporter(
                endpoint: httpEndpoint,
                headers: config.headers,
                maxRetries: config.maxRetries,
                idleTimeout: spanLogIdleTimeout,
                onExported: _onSpansExported,
              ),
              _debugLogger,
            )
            : FixedHttpSpanExporter(
              endpoint: httpEndpoint,
              headers: config.headers,
              maxRetries: config.maxRetries,
              idleTimeout: spanLogIdleTimeout,
              onExported: _onSpansExported,
            );

    final resolvedServiceVersion = await _resolveServiceVersion(
      config.serviceVersion,
    );

    // Use our fixed exporter to work around the frozen protobuf bug
    // in dartastic_opentelemetry's OtlpHttpMetricExporter.
    // See: https://github.com/MindfulSoftwareLLC/dartastic_opentelemetry/issues/1
    // The explicit reader overrides flutterrific's default 1-second
    // export interval — at 1s every metric stream re-exports each
    // second for the process lifetime, which is enormous fleet-wide.
    final MetricExporter? metricExporter =
        config.enablePerformanceMetrics
            ? (_delegating
                ? BridgeMetricExporter(kScopeName)
                : FixedHttpMetricExporter(
                  endpoint: httpEndpoint,
                  headers: config.headers,
                  maxRetries: config.maxRetries,
                  idleTimeout: metricIdleTimeout,
                  // flutter.frame.duration is recorded per frame by the
                  // upstream flutterrific layer; when Scout's frame metrics
                  // are disabled, drop the upstream one too.
                  dropMetricNames:
                      config.enableFrameMetrics
                          ? const {}
                          : const {'flutter.frame.duration'},
                ))
            : null;
    _metricExporter =
        metricExporter == null
            ? null
            : EnabledGatedMetricExporter(metricExporter, open: bootEnabled);
    final MetricReader? metricReader =
        _metricExporter == null
            ? null
            : PeriodicExportingMetricReader(
              _metricExporter!,
              interval: Duration(
                seconds: config.effectiveMetricExportIntervalSeconds,
              ),
            );
    _metricReader = metricReader;
    _spanProcessor = EnabledGatedSpanProcessor(
      BatchSpanProcessor(
        spanExporter,
        BatchSpanProcessorConfig(
          maxQueueSize: config.maxQueueSize,
          scheduleDelay: Duration(seconds: config.exportIntervalSeconds),
          maxExportBatchSize: config.maxExportBatchSize,
        ),
      ),
      isEnabled: () => _enabled,
    );

    await FlutterOTel.initialize(
      serviceName: config.serviceName,
      serviceVersion: resolvedServiceVersion,
      tracerName: kScopeName,
      tracerVersion: kScopeVersion,
      endpoint: httpEndpoint,
      secure: config.secure,
      enableMetrics: config.enablePerformanceMetrics,
      sampler: ScoutSessionSampler(
        sessionResolver: () => _sessionManager,
        alwaysCaptureErrors: config.alwaysCaptureErrors,
        logger: config.debugLogging ? _debugLogger : null,
        enabledResolver: () => _enabled,
      ),
      spanProcessor: _spanProcessor,
      metricExporter: _metricExporter,
      metricReader: metricReader,
      resourceAttributes:
          resourceAttrs.isEmpty ? null : resourceAttrs.toAttributes(),
    );

    _config = config;
    _debugLogger.init(
      serviceName: config.serviceName,
      endpoint: httpEndpoint,
      version: resolvedServiceVersion,
      sampleRate: config.sessionSampleRate,
      alwaysCaptureErrors: config.alwaysCaptureErrors,
    );

    if (config.enableAutoTapTracking) {
      _setupGlobalTapDetection(config);
    }

    if (config.enableLifecycleTracking) {
      _setupLifecycleTracking();
    }

    _setupOrientationTracking();

    if (config.enableLongTaskDetection) {
      _setupLongTaskDetection(config);
    }

    if (config.enableAnrDetection && !_delegating) {
      _setupAnrDetection(config);
    }

    if (config.enablePerformanceMetrics) {
      _meter = FlutterOTel.meter(name: kScopeName, version: kScopeVersion);
      _setupFrameMetrics(config);
      if (config.enableMemoryMetrics || config.enableCpuMetrics) {
        _setupNativeVitals(config);
      }
    }

    if (config.enableStartupTracking) {
      _coldStartTracker ??= ColdStartTracker(onColdStart: _onColdStart)
        ..armFirstFrame();
      unawaited(_coldStartTracker!.ready());
    }

    if (config.enableConnectivityTracking) {
      _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
        result,
      ) {
        try {
          if (result.isNotEmpty) {
            _connectivityType = normalizeConnectionType(result.first.name);
          }
          unawaited(_refreshNetworkSubtype());
          _flushOfflineQueue();
        } catch (_) {}
      });
    }

    // --- Phase 3: Logging, Network, Offline ---
    // (Session manager is created at the top of this method, before
    // the tracer and detectors, so sampling applies from the first
    // emitted event.)

    // Offline queue + crash detection
    final offlineDir = Directory('${tempDir.path}/scout_offline');
    _offlineQueue = OfflineQueue(
      directory: offlineDir,
      maxStorageMb: config.maxOfflineStorageMb,
      enabled: config.offlineBufferEnabled,
      maxItemsPerSignal: {
        'traces': config.offlineMaxTraceItems,
        'metrics': config.offlineMaxMetricItems,
        'logs': config.offlineMaxLogItems,
      },
    );

    // `_enabled` too: a setEnabled() during the bootstrap may have flipped
    // it, and a crash report emitted now would only be dropped.
    if (bootEnabled && _enabled) {
      await _runCrashChecks();
    } else {
      // Disabled at launch: leave the previous launch's marker and the
      // pending native reports alone until the first enabled point, and
      // write no marker, so a crash now is never reported later.
      _crashChecksPending = true;
      if (!bootEnabled) await _recordDisabledSince();
      // Delegated: the engine reports native crashes itself; the plugin's
      // copies are never used, so dropping them now loses nothing.
      if (_delegating) await _discardDelegatedCrashReports();
    }

    // Periodic offline flush (every 60 seconds)
    _offlineFlushTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      try {
        _flushOfflineQueue();
      } catch (_) {}
    });

    // Structured logging — batched like spans and metrics: one export
    // per interval (or per full batch) instead of one POST per log line.
    if (config.enableLogging) {
      _logExporter = FixedHttpLogExporter(
        endpoint: httpEndpoint,
        headers: config.headers,
        maxRetries: config.maxRetries,
        idleTimeout: spanLogIdleTimeout,
      );
      _logBatcher = ScoutLogBatcher(
        export: (batch) => _logExporter!.export(batch),
        onExportFailed: (batch) {
          // Nothing produced around a disable is buffered for later.
          if (!_enabled) return;
          _offlineQueue?.enqueue('logs', [
            for (final record in batch)
              {
                'severity_number': record.severityNumber,
                'severity_text': record.severityText,
                'body': record.body,
                'timestamp_nanos': record.timestampNanos.toString(),
                ...?record.attributes,
              },
          ]);
        },
        interval: Duration(seconds: config.exportIntervalSeconds),
        maxExportBatchSize: config.maxExportBatchSize,
        maxQueueSize: config.maxQueueSize,
      )..start();
      _logger = scout_log.ScoutLogger(onLog: _onLogEntry);
      final early = _earlyLogs;
      _earlyLogs = null;
      early?.forEach(_onLogEntry);

      // Capture debugPrint() as info-level logs
      if (config.capturePrintStatements) {
        _originalDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          _originalDebugPrint!(message, wrapWidth: wrapWidth);
          try {
            if (message != null && shouldCapturePrint(message)) {
              _logger?.logInfo(message);
            }
          } catch (_) {}
        };
      }
    }

    // HTTP tracking via HttpOverrides
    if (config.enableNetworkTracking) {
      _previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = ScoutHttpOverrides(
        existingOverrides: _previousHttpOverrides,
        exportEndpoint: httpEndpoint,
        ignorePatterns: config.ignoreUrlPatterns,
        firstPartyHosts: config.firstPartyHosts,
        onRequestCompleted: _onHttpRequestCompleted,
        onTraceContextCreated: (traceId, spanId) {
          _activeTraceId = traceId;
          _activeSpanId = spanId;
        },
      );
    }
    return bootEnabled;
  }

  /// The previous launch's unclean exit (`app_crash`) and every pending
  /// native crash report, then this session's crash marker. Runs at the
  /// first enabled point of the process: init when the launch is enabled,
  /// else the first `setEnabled(true)`.
  ///
  /// Standalone, each report is saved in the [CrashOutbox] before its
  /// source (crash file, exit-info watermark, marker) is deleted, and stays
  /// there until the upload carrying its span succeeds. Reports an earlier
  /// launch saved but couldn't get out are sent again, with the same
  /// attributes.
  static Future<void> _runCrashChecks() async {
    _crashChecksPending = false;
    final detector = _crashDetector;
    if (_delegating) {
      // The engine reports crashes itself; the plugin's copies and the
      // previous marker are never used.
      try {
        await detector?.releasePrevious();
        await _markCrashSessionStarted();
      } catch (_) {}
      await _discardDelegatedCrashReports();
      await _clearDisabledSince();
      return;
    }

    final outbox = _crashOutbox;
    var pending = const <PendingReport>[];
    try {
      pending = await outbox?.load() ?? const [];
    } catch (_) {}
    // The native crash reports are read first: a death one of them reports
    // must not also be counted as the previous session's unclean exit.
    // A failure there must not skip the unclean-exit check or the new marker.
    _DrainedReports? drained;
    try {
      drained = await _collectCrashReports();
    } catch (_) {}
    PreviousSession? previous;
    try {
      previous = await detector?.readPrevious();
    } catch (_) {}
    var fresh = const <PendingReport>[];
    try {
      fresh = await _newCrashReports(
        drained?.reports ?? const [],
        previous,
        skip: {for (final r in pending) r.id},
      );
    } catch (_) {}
    // Saved before their sources go, so a launch that dies from here on
    // still has them.
    try {
      await outbox?.addAll(fresh);
    } catch (_) {}
    try {
      if (drained != null) await _releaseCrashSources(drained);
      await detector?.releasePrevious();
      await _markCrashSessionStarted();
    } catch (_) {}
    await _sendCrashReports([...pending, ...fresh]);
    await _clearDisabledSince();
  }

  static Future<void> _markCrashSessionStarted() async {
    final sm = _sessionManager;
    if (_enabled && sm != null) {
      // Delegated, no launch reads this marker: no heartbeat writes.
      await _crashDetector?.markSessionStarted(
        sessionId: sm.sessionId,
        heartbeat: !_delegating,
      );
    }
  }

  /// The reports [drained] and [previous] hold, as they are to be sent,
  /// leaving out those whose id is in [skip] (already pending).
  ///
  /// Three orthogonal native sources feed the same `native_crash` span
  /// shape, so the backend doesn't need to branch on source:
  ///   1. The iOS crash reporter / JVM uncaught + JNI signal handler
  ///      (Android) — written at the moment of crash to disk in-process.
  ///   2. MetricKit (iOS 14+) — delayed payloads the OS attributes
  ///      asynchronously.
  ///   3. ApplicationExitInfo (Android API 30+) — every process death
  ///      the kernel knew about: ANR, OOM kill, native crash, etc.
  static Future<List<PendingReport>> _newCrashReports(
    List<List<Map<String, dynamic>>> drained,
    PreviousSession? previous, {
    required Set<String> skip,
  }) async {
    final drainStart = DateTime.now().toUtc();
    final out = <PendingReport>[];
    final installId = _anonymousId ?? '';
    final crash = previous?.crash;
    // A native crash, exit record or MetricKit report of that death is
    // sent below; this would count it twice. An exit with no report (an
    // OOM or watchdog kill the OS didn't record) is still sent.
    if (crash != null &&
        !crashReportsCoverDeath(
          crash,
          drained,
          mainProcessName: await _mainProcessName(),
        )) {
      final id = reportIdOf([
        'app_crash',
        installId,
        crash.sessionId,
        '${crash.startedAt.millisecondsSinceEpoch}',
      ]);
      if (!skip.contains(id)) {
        out.add(
          PendingReport(
            id: id,
            spanName: 'app_crash',
            attributes: _appCrashAttributes(crash, id),
          ),
        );
      }
    }

    final breadcrumbs = previous?.breadcrumbs;
    final drainUptimeSecs =
        DateTime.now().toUtc().difference(drainStart).inMilliseconds / 1000.0;
    final drainState = isInitialized ? 'initialized' : 'initializing';
    for (final list in drained) {
      for (final report in list) {
        try {
          final id = crashReportIdOf(report, installId: installId);
          if (skip.contains(id)) continue;
          report['crash_report_id'] = id;
          report['crash_drain_app_state'] = drainState;
          report['crash_drain_process_start_time'] =
              drainStart.toIso8601String();
          report['crash_drain_uptime_secs'] = drainUptimeSecs;
          // The crashed process's own screen, never this launch's.
          final pid = report['crash_pid'];
          final screen =
              pid is int && pid == previous?.pid ? previous?.lastScreen : null;
          out.add(
            PendingReport(
              id: id,
              spanName: 'native_crash',
              attributes: _crashAttributes(
                report,
                breadcrumbs: breadcrumbs,
                screen: screen,
              ),
            ),
          );
        } catch (_) {
          /* never crash the host while reporting a crash */
        }
      }
    }
    return out;
  }

  /// The `app_crash` attributes for the previous session's unclean exit.
  static Map<String, Object> _appCrashAttributes(CrashReport crash, String id) {
    // Extract error details from breadcrumbs for a self-contained crash span.
    String? lastErrorType;
    String? lastErrorMessage;
    if (crash.breadcrumbs != null) {
      try {
        final crumbs = json.decode(crash.breadcrumbs!) as List;
        for (var i = crumbs.length - 1; i >= 0; i--) {
          final c = crumbs[i] as Map<String, dynamic>;
          if (c['type'] == 'error') {
            final msg = c['message'] as String? ?? '';
            // Breadcrumb message format: "flutter_error: <exception>"
            final colonIdx = msg.indexOf(': ');
            if (colonIdx > 0) {
              lastErrorType = msg.substring(0, colonIdx);
              lastErrorMessage = msg.substring(colonIdx + 2);
            } else {
              lastErrorType = 'error';
              lastErrorMessage = msg;
            }
            break;
          }
        }
      } catch (_) {}
    }
    // Use the CRASHED session's ID and timestamp, not the new session.
    return {
      'session.id': crash.sessionId,
      'session.start_time': crash.startedAt.toUtc().toIso8601String(),
      'crash.previous_session_id': crash.sessionId,
      'crash.report_id': id,
      'crash.started_at': crash.startedAt.toUtc().toIso8601String(),
      'crash.timestamp': crash.estimatedDeathTime.toIso8601String(),
      'crash.status': crash.status,
      if (crash.lastScreen != null) ...{
        'crash.last_screen': crash.lastScreen!,
        'screen.name': crash.lastScreen!,
      },
      if (lastErrorType != null) 'error.type': lastErrorType,
      if (lastErrorMessage != null) 'error.message': lastErrorMessage,
      if (crash.breadcrumbs != null) 'breadcrumbs': crash.breadcrumbs!,
      ..._userAttributes,
      ..._sessionAttributes,
      if (_connectivityType != 'unknown')
        'network.connection.type': _connectivityType,
    };
  }

  /// A crash report's id, the same on every launch that reads it: its own
  /// `crash_report_id` (in-process reports), else one made from the
  /// installation, the process and its death time (exit records).
  @visibleForTesting
  static String crashReportIdOf(
    Map<String, dynamic> report, {
    required String installId,
  }) {
    final own = report['crash_report_id'];
    if (own is String && own.isNotEmpty) return own;
    final pid = report['crash_pid'];
    final death = report['crash_death_timestamp_ms'];
    if (death is int) {
      return reportIdOf(['exit', installId, '$pid', '$death']);
    }
    final file = report['scout_file'];
    if (file is String && file.isNotEmpty) {
      return reportIdOf(['file', installId, file]);
    }
    return reportIdOf([
      'report',
      installId,
      '${report['crash_type']}',
      '${report['crash_timestamp']}',
      '$pid',
    ]);
  }

  /// Deletes the sources [drained] was read from: the in-process crash
  /// files, and the exit-info history up to what was read.
  static Future<void> _releaseCrashSources(_DrainedReports drained) async {
    final files = <String>[
      for (final r in drained.inProcess)
        if (r['scout_file'] case final String f) f,
    ];
    await ScoutPlatformChannel.deleteNativeCrashReports(files);
    final watermark = drained.exitWatermark;
    if (watermark != null) await _writeExitInfoWatermark(watermark);
  }

  /// Sends [reports] and tracks their spans until their upload succeeds.
  /// A report that isn't sent (sampled out, dropped by beforeSend) is
  /// removed at once, as are reports sent [CrashOutbox.maxSends] times.
  static Future<void> _sendCrashReports(List<PendingReport> reports) async {
    if (reports.isEmpty) return;
    final outbox = _crashOutbox;
    var toSend = reports;
    if (outbox != null) {
      try {
        toSend = await outbox.beginSend(reports.map((r) => r.id));
      } catch (_) {}
    }
    final notSent = <String>[];
    for (final r in toSend) {
      // Disabled meanwhile: kept for the next enabled point.
      if (!_enabled) break;
      try {
        final spanId = _emitSpan(r.spanName, Map.of(r.attributes));
        if (spanId == null) {
          notSent.add(r.id);
        } else {
          outbox?.track(spanId, r.id);
        }
      } catch (_) {
        /* never crash the host while reporting a crash */
      }
    }
    try {
      await outbox?.remove(notSent);
    } catch (_) {}
    // Out now rather than at the next export tick: the sooner the upload,
    // the smaller the window in which a dying launch has to send them again.
    if (toSend.length > notSent.length) {
      unawaited(_spanProcessor?.forceFlush().catchError((_) {}));
    }
  }

  /// The span exporter's report of an accepted upload.
  static void _onSpansExported(List<Span> spans) {
    final outbox = _crashOutbox;
    if (outbox == null) return;
    unawaited(
      outbox
          .confirmSpans([
            for (final s in spans) s.spanContext.spanId.toString(),
          ])
          .catchError((_) {}),
    );
  }

  /// Applies the beforeSend callback. Returns the (possibly modified) attributes,
  /// or null if the event should be dropped.
  static Map<String, Object>? _applyBeforeSend(
    String type,
    String name,
    Map<String, Object> attributes,
  ) {
    if (_config?.beforeSend == null) return attributes;
    final event = <String, dynamic>{'type': type, 'name': name, ...attributes};
    final result = _config!.beforeSend!(event);
    if (result == null) return null;
    final filtered = <String, Object>{};
    for (final entry in result.entries) {
      if (entry.key != 'type' && entry.key != 'name') {
        final value = entry.value;
        if (value != null && value is Object) {
          filtered[entry.key] = value;
        }
      }
    }
    return filtered;
  }

  /// Creates and immediately ends a span, subject to sampling and beforeSend.
  /// Returns its span id, or null when it wasn't sent.
  static String? _emitSpan(String name, Map<String, Object> attributes) {
    if (!isInitialized) return null;
    if (!_sampleGate.shouldSampleSpan(name)) return null;

    final filtered = _applyBeforeSend('span', name, attributes);
    if (filtered == null) return null;

    final span = FlutterOTel.tracer.startSpan(
      name,
      attributes: filtered.isEmpty ? null : filtered.toAttributes(),
    );

    // Set active trace context so logs emitted around the same time
    // (e.g. debugPrint from error boundaries) get correlated.
    String? spanId;
    try {
      final ctx = span.spanContext;
      _activeTraceId = ctx.traceId.toString();
      spanId = _activeSpanId = ctx.spanId.toString();
    } catch (_) {}

    span.end();
    return spanId;
  }

  /// Emits a "vital" — a user-defined or framework-defined
  /// timing of interest (FBC, INV, custom feature-operation vitals).
  /// All vitals share the `app_vital` span type with `vital.name` so
  /// dashboards can chart any subset.
  static void _emitVital(
    String vitalName, {
    required int durationMs,
    String? type,
    Map<String, Object>? extra,
  }) {
    _emitSpan('app_vital', {
      'vital.name': vitalName,
      'vital.duration': durationMs / 1000.0,
      'vital.duration_ms': durationMs,
      if (type != null) 'vital.type': type,
      if (extra != null) ...extra,
      ..._commonAttributes(),
    });
  }

  static void _setupGlobalTapDetection(ScoutFlutterConfig config) {
    _tapDetector = GlobalTapDetector(
      customGestureDetector: config.customGestureDetector,
      onTapDetected: (details) {
        try {
          _emitSpan('user_interaction', {
            'user_interaction.id': uuidV4(),
            'user_interaction.type': 'tap',
            'user_interaction.target': details.elementDescription,
            'user_interaction.target.type': details.elementName,
            'user_interaction.target.name_source': details.nameSource,
            'user_interaction.target.permanent_id': details.permanentId,
            'user_interaction.target.x': details.position.dx.round(),
            'user_interaction.target.y': details.position.dy.round(),
            ..._commonAttributes(),
          });
          addBreadcrumb(
            'tap',
            '${details.elementName}: ${details.elementDescription}',
          );
          // Arm INV: if the next screen_view fires on a *different*
          // screen within _invWindowMs, that delta becomes the
          // Interaction-to-Next-View vital.
          _lastInteractionAtMs = DateTime.now().millisecondsSinceEpoch;
          _lastInteractionScreen = _previousScreenName;
        } catch (_) {}
      },
    );
    _tapDetector!.start();
  }

  /// Synchronously drain every in-flight exporter (trace + metric +
  /// log) to disk / network. Best-effort: each `forceFlush` call is
  /// wrapped in a try/catch so a misbehaving exporter can't block
  /// the AppLifecycleListener and freeze the host on background.
  static void _forceFlushAll() {
    try {
      FlutterOTel.forceFlush();
    } catch (_) {}
    try {
      _logBatcher?.flush();
    } catch (_) {}
  }

  static void _setupOrientationTracking() {
    try {
      _updateOrientation();
      final observer = _ScoutOrientationObserver();
      _orientationObserver = observer;
      WidgetsBinding.instance.addObserver(observer);
    } catch (_) {}
  }

  static void _updateOrientation() {
    try {
      final views = WidgetsBinding.instance.platformDispatcher.views;
      if (views.isEmpty) return;
      final size = views.first.physicalSize;
      if (size.width <= 0 || size.height <= 0) return;
      _deviceOrientation = size.width >= size.height ? 'landscape' : 'portrait';
    } catch (_) {}
  }

  static Map<String, Object> _anrThreadAttributes(Map<String, dynamic>? dump) {
    if (dump == null) return const {};
    final out = <String, Object>{};
    final mainStack = dump['main_thread_stack'];
    if (mainStack is String && mainStack.isNotEmpty) {
      out['anr.main_thread_stack'] = mainStack;
    }
    final threadsJson = dump['threads_json'];
    if (threadsJson is String && threadsJson.isNotEmpty) {
      out['anr.threads_json'] = threadsJson;
    }
    final threadCount = dump['thread_count'];
    if (threadCount is int) {
      out['anr.thread_count'] = threadCount;
    }
    return out;
  }

  static void _setupLifecycleTracking() {
    _lifecycleListener = AppLifecycleListener(
      onPause: () {
        // Disabled: no session to extend, and the crash marker (possibly a
        // previous launch's, kept for the next enabled point) stays as is.
        if (!_enabled) return;
        try {
          _sessionManager?.onBackground();
          _crashDetector?.markSessionPaused();
          addBreadcrumb('lifecycle', 'app_paused');
          // Flush every in-flight span / metric / log batch before
          // the OS suspends or kills us. Without this, taps emitted
          // in the last ~5s (the BatchSpanProcessor's default
          // scheduledDelayMillis) die with the process and are
          // missing from the next-launch replay.
          _forceFlushAll();
        } catch (_) {}
      },
      onResume: () {
        if (!_enabled) return;
        try {
          _sessionManager?.onForeground();
          _crashDetector?.markSessionResumed();
          addBreadcrumb('lifecycle', 'app_resumed');
          // A background timeout rotates the native session; re-sync
          // so sessionId and the WebView shim follow it.
          if (_delegating) unawaited(refreshSessionIdentity());
          if (_config?.enableStartupTracking == true) {
            _measureWarmStart();
          }
        } catch (_) {}
      },
      onExitRequested: () async {
        try {
          addBreadcrumb('lifecycle', 'app_exit_requested');
        } catch (_) {}
        return AppExitResponse.exit;
      },
    );
  }

  /// Cold start = OS process start → first rendered frame (see
  /// [ColdStartTracker]). Emitted once per process, through the same
  /// sampling gate as every other span.
  static void _onColdStart(ColdStartResult r) {
    try {
      _emitSpan('app_startup', coldStartAttributes(r));
      addBreadcrumb('startup', 'cold_start: ${r.durationMs}ms (${r.anchor})');
      // FBC (First Build Complete) — emitted as a vital so dashboards
      // can chart it alongside INV without joining on app_startup.
      // Same measurement as the cold start above.
      _emitVital('fbc', durationMs: r.durationMs, type: 'startup');
    } catch (_) {}
  }

  /// `app_startup.duration` stays in seconds (the contract every
  /// backend reader relies on); `app_startup.duration_ms` carries the
  /// unit in its name, mirroring `anr.duration_ms`; `app_startup.anchor`
  /// tells process-start-anchored values apart from stopwatch fallbacks.
  @visibleForTesting
  static Map<String, Object> coldStartAttributes(ColdStartResult r) => {
    'app_startup.type': 'cold',
    'app_startup.duration': r.durationSeconds,
    'app_startup.duration_ms': r.durationMs,
    'app_startup.anchor': r.anchor,
    ..._commonAttributes(),
  };

  static void _measureWarmStart() {
    final stopwatch = Stopwatch()..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final duration = stopwatch.elapsed;
      stopwatch.stop();
      _emitSpan('app_startup', {
        'app_startup.type': 'warm',
        'app_startup.duration': duration.inMilliseconds / 1000.0,
        'app_startup.duration_ms': duration.inMilliseconds,
        ..._commonAttributes(),
      });
      addBreadcrumb('startup', 'warm_start: ${duration.inMilliseconds}ms');
    });
  }

  static void _setupLongTaskDetection(ScoutFlutterConfig config) {
    _longTaskDetector = LongTaskDetector(
      threshold: Duration(milliseconds: config.longTaskThresholdMs),
      onLongTask: (duration) {
        try {
          String? currentScreen;
          if (_currentScreenName != null) {
            currentScreen = _currentScreenName;
          }
          _emitSpan('long_task', {
            'long_task.duration': duration.inMilliseconds / 1000.0,
            'long_task.threshold': config.longTaskThresholdMs / 1000.0,
            if (currentScreen != null) 'screen.name': currentScreen,
            ..._commonAttributes(),
          });
          addBreadcrumb('long_task', 'Long task: ${duration.inMilliseconds}ms');
        } catch (_) {}
      },
    );
    _longTaskDetector!.start();
  }

  static Future<void> _setupAnrDetection(ScoutFlutterConfig config) async {
    ScoutPlatformChannel.setAnrHandler((durationMs, dump) {
      try {
        String? currentScreen;
        if (_currentScreenName != null) {
          currentScreen = _currentScreenName;
        }
        _emitSpan('anr', {
          'anr.duration': durationMs / 1000.0,
          'anr.threshold': config.anrThresholdMs / 1000.0,
          if (currentScreen != null) 'screen.name': currentScreen,
          'breadcrumbs': _safeBreadcrumbsJson(),
          ..._anrThreadAttributes(dump),
          ..._commonAttributes(),
        });
        addBreadcrumb('anr', 'App not responding: ${durationMs}ms');
      } catch (_) {}
    });
    await ScoutPlatformChannel.startAnrDetection(
      thresholdMs: config.anrThresholdMs,
    );

    // iOS-only sub-ANR hang detector. Different threshold (250 ms vs
    // 5 s), different span type (`ui_hang`), runs as a second
    // watchdog. Skipped if user set iosHangThresholdMs to 0 or if we
    // aren't on iOS.
    if (Platform.isIOS && config.iosHangThresholdMs > 0) {
      ScoutPlatformChannel.setUiHangHandler((durationMs) {
        try {
          String? currentScreen;
          if (_currentScreenName != null) {
            currentScreen = _currentScreenName;
          }
          _emitSpan('ui_hang', {
            'ui_hang.duration': durationMs / 1000.0,
            'ui_hang.threshold': config.iosHangThresholdMs / 1000.0,
            if (currentScreen != null) 'screen.name': currentScreen,
            ..._commonAttributes(),
          });
          addBreadcrumb('ui_hang', 'UI hang: ${durationMs}ms');
        } catch (_) {}
      });
      await ScoutPlatformChannel.startUiHangDetection(
        thresholdMs: config.iosHangThresholdMs,
      );
    }
  }

  static void _setupFrameMetrics(ScoutFlutterConfig config) {
    final meter = _meter;

    // Frame histograms record on every rendered frame with one stream
    // per screen — the highest-volume metrics the SDK can produce —
    // so they are opt-in. Frozen-frame detection stays on regardless.
    final recordFrameHistograms = config.enableFrameMetrics;

    final buildHistogram =
        recordFrameHistograms
            ? meter.createHistogram<double>(
              name: 'flutter.frame.build_time',
              description: 'Flutter widget build duration',
              unit: 's',
            )
            : null;

    final rasterHistogram =
        recordFrameHistograms
            ? meter.createHistogram<double>(
              name: 'flutter.frame.raster_time',
              description: 'Flutter GPU raster duration',
              unit: 's',
            )
            : null;

    _frameMetricsCollector = FrameMetricsCollector(
      onFrameTiming: (buildTime, rasterTime) {
        try {
          if (buildHistogram == null || rasterHistogram == null) return;
          if (!_sampleGate.shouldSampleMetric()) return;
          final screenAttr =
              <String, Object>{
                if (_currentScreenName != null)
                  'screen.name': _currentScreenName!,
                if (_sessionManager != null)
                  'session.id': _sessionManager!.sessionId,
              }.toAttributes();

          buildHistogram.record(
            buildTime.inMicroseconds / 1000000.0,
            screenAttr,
          );
          rasterHistogram.record(
            rasterTime.inMicroseconds / 1000000.0,
            screenAttr,
          );
        } catch (_) {}
      },
      onFrozenFrame: (duration) {
        try {
          _emitSpan('frozen_frame', {
            'frozen_frame.duration': duration.inMilliseconds / 1000.0,
            if (_currentScreenName != null) 'screen.name': _currentScreenName!,
            ..._commonAttributes(),
          });
          addBreadcrumb(
            'frozen_frame',
            'Frozen frame: ${duration.inMilliseconds}ms',
          );
        } catch (_) {}
      },
    );
    _frameMetricsCollector!.start();
  }

  static void _setupNativeVitals(ScoutFlutterConfig config) {
    // Get the SDK Meter directly, bypassing UIMeter which has a broken
    // createGauge cast (UIMeter casts APIGauge as Gauge, which fails).
    final sdkMeter = FlutterOTel.meterProvider.delegate.getMeter(
      name: kScopeName,
      version: kScopeVersion,
    );

    final memoryGauge =
        config.enableMemoryMetrics
            ? sdkMeter.createGauge<double>(
              name: 'flutter.memory.usage',
              description: 'App memory usage',
              unit: 'By',
            )
            : null;

    final cpuGauge =
        config.enableCpuMetrics
            ? sdkMeter.createGauge<double>(
              name: 'flutter.cpu.usage',
              description: 'App CPU usage percentage',
              unit: '%',
            )
            : null;

    _nativeVitalsCollector = NativeVitalsCollector(
      interval: Duration(seconds: config.vitalsCollectionIntervalSeconds),
      onMemory:
          memoryGauge == null
              ? null
              : (usedBytes, maxBytes) {
                try {
                  if (!_sampleGate.shouldSampleMetric()) return;
                  final attrs =
                      <String, Object>{
                        if (_currentScreenName != null)
                          'screen.name': _currentScreenName!,
                        if (_sessionManager != null)
                          'session.id': _sessionManager!.sessionId,
                      }.toAttributes();
                  memoryGauge.record(usedBytes.toDouble(), attrs);
                } catch (_) {}
              },
      onCpu:
          cpuGauge == null
              ? null
              : (cpuPercent) {
                try {
                  if (!_sampleGate.shouldSampleMetric()) return;
                  final attrs =
                      <String, Object>{
                        if (_currentScreenName != null)
                          'screen.name': _currentScreenName!,
                        if (_sessionManager != null)
                          'session.id': _sessionManager!.sessionId,
                      }.toAttributes();
                  cpuGauge.record(cpuPercent, attrs);
                } catch (_) {}
              },
    );
    // Disabled: no polling at all; setEnabled(true) starts it.
    if (_enabled) _nativeVitalsCollector!.start();
  }

  static Future<String> _resolveServiceVersion(String? configured) async {
    if (configured != null && configured.isNotEmpty) {
      return configured;
    }
    try {
      final info = await PackageInfo.fromPlatform();
      final v = info.version;
      final b = info.buildNumber;
      if (v.isEmpty) return '1.0.0';
      return b.isEmpty ? v : '$v+$b';
    } catch (_) {
      return '1.0.0';
    }
  }

  static Future<Map<String, Object>> _collectDeviceAttributes() async {
    final attrs = <String, Object>{};

    try {
      final battery = Battery();
      final level = await battery.batteryLevel;
      final state = await battery.batteryState;
      attrs['device.battery.level'] = level;
      attrs['device.battery.state'] = state.name;
    } catch (_) {
      // Battery info unavailable (e.g. desktop)
    }

    try {
      final rate = await ScoutPlatformChannel.getBatteryDischargeRate();
      if (rate != null) attrs['device.battery.discharge_rate'] = rate;
    } catch (_) {}

    try {
      final deviceInfo = DeviceInfoPlugin();
      final info = await deviceInfo.deviceInfo;
      final data = info.data;
      if (data['model'] != null) {
        attrs['device.model.name'] = data['model'].toString();
      }
      if (data['manufacturer'] != null) {
        attrs['device.manufacturer'] = data['manufacturer'].toString();
      }
      if (data['brand'] != null) {
        attrs['device.brand'] = data['brand'].toString();
      }
      if (data['isPhysicalDevice'] != null) {
        attrs['device.is_physical'] = data['isPhysicalDevice'].toString();
      }
      if (Platform.isIOS) {
        attrs['os.name'] = 'iOS';
        final sysVer = data['systemVersion']?.toString();
        if (sysVer != null && sysVer.isNotEmpty) attrs['os.version'] = sysVer;
        final uts = data['utsname'];
        if (uts is Map) {
          final machine = uts['machine']?.toString();
          final isPhys = data['isPhysicalDevice'] == true;
          if (isPhys && machine != null && machine.isNotEmpty) {
            attrs['device.name'] = machine;
          }
        }
      } else if (Platform.isAndroid && info is AndroidDeviceInfo) {
        attrs['os.name'] = 'Android';
        final release = info.version.release;
        if (release.isNotEmpty) attrs['os.version'] = release;
        if (info.model.isNotEmpty) attrs['device.name'] = info.model;
        if (info.supportedAbis.isNotEmpty) {
          attrs['host.arch'] = _normalizeArch(info.supportedAbis.first);
        }
      }
    } catch (_) {
      // Device info unavailable
    }

    try {
      final view =
          WidgetsBinding.instance.platformDispatcher.views.isNotEmpty
              ? WidgetsBinding.instance.platformDispatcher.views.first
              : null;
      if (view != null) {
        final size = view.physicalSize / view.devicePixelRatio;
        final shortest = size.shortestSide;
        attrs['device.type'] = shortest >= 600 ? 'tablet' : 'mobile';
      }
    } catch (_) {}

    try {
      final connectivity = await Connectivity().checkConnectivity();
      if (connectivity.isNotEmpty) {
        _connectivityType = normalizeConnectionType(connectivity.first.name);
        attrs['network.connection.type'] = _connectivityType;
      }
    } catch (_) {}

    await _refreshNetworkSubtype();

    try {
      final raw = Platform.localeName;
      if (raw.isNotEmpty) {
        final base = raw.split('.').first;
        attrs['device.locale'] = base.replaceAll('_', '-');
      }
    } catch (_) {}

    try {
      final tz = await ScoutPlatformChannel.getTimezone();
      if (tz.isNotEmpty) attrs['device.timezone'] = tz;
    } catch (_) {}

    try {
      final build = await ScoutPlatformChannel.getOsBuild();
      if (build.isNotEmpty) attrs['os.build'] = build;
    } catch (_) {}

    if (Platform.isIOS) {
      try {
        final arch = await ScoutPlatformChannel.getCpuArch();
        if (arch.isNotEmpty) attrs['host.arch'] = arch;
      } catch (_) {}
    }

    try {
      final compromised = await ScoutPlatformChannel.isDeviceCompromised();
      attrs['device.is_jail_broken'] = compromised.toString();
    } catch (_) {}

    try {
      final info = await PackageInfo.fromPlatform();
      if (info.packageName.isNotEmpty) {
        attrs['app.bundle_id'] = info.packageName;
      }
      if (info.version.isNotEmpty) attrs['app.version'] = info.version;
      if (info.buildNumber.isNotEmpty) attrs['app.build'] = info.buildNumber;
    } catch (_) {}

    return attrs;
  }

  static String _normalizeArch(String raw) {
    final v = raw.toLowerCase();
    if (v.startsWith('arm64') || v == 'aarch64') return 'arm64';
    if (v == 'x86_64' || v == 'amd64') return 'amd64';
    if (v.startsWith('armeabi') || v == 'arm') return 'arm32';
    if (v == 'x86' || v == 'i386' || v == 'i686') return 'x86';
    return raw;
  }

  static FlutterExceptionHandler? _wrappedFlutterErrorHandler;
  static ErrorCallback? _wrappedPlatformErrorHandler;

  static void _setupErrorHandlers() {
    _wrapFlutterErrorHandler();
    _wrapPlatformErrorHandler();

    // Re-wrap once after the first frame. This catches overwrites from
    // widget initState() and service initialize() calls that run after
    // Scout but before the first frame renders. Zero ongoing cost.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _wrapFlutterErrorHandler();
      _wrapPlatformErrorHandler();
    });
  }

  /// Wraps [FlutterError.onError] so Scout's telemetry runs before the
  /// app's handler. Skips if already wrapped.
  static void _wrapFlutterErrorHandler() {
    final current = FlutterError.onError;
    if (current == null || current == _wrappedFlutterErrorHandler) return;

    final appHandler = current;
    _wrappedFlutterErrorHandler = (FlutterErrorDetails details) {
      try {
        _recordAndPersistBreadcrumb(
          'error',
          'flutter_error: ${details.exception.runtimeType}',
        );
        _emitSpan(
          'error',
          _errorAttributes(
            type: 'flutter_error',
            error: details.exception,
            stackTrace: details.stack,
            library: details.library,
            source: 'source',
            handling: 'handled',
          ),
        );
      } catch (_) {}
      appHandler(details);
    };
    FlutterError.onError = _wrappedFlutterErrorHandler;
  }

  /// Wraps [PlatformDispatcher.instance.onError] so Scout's telemetry runs
  /// before the app's handler. Skips if already wrapped.
  static void _wrapPlatformErrorHandler() {
    final current = PlatformDispatcher.instance.onError;
    if (current != null && current == _wrappedPlatformErrorHandler) return;

    final appHandler = current;
    _wrappedPlatformErrorHandler = (Object error, StackTrace stack) {
      try {
        _recordAndPersistBreadcrumb(
          'error',
          'uncaught_error: ${error.runtimeType}',
        );
        _emitSpan(
          'error',
          _errorAttributes(
            type: 'uncaught_error',
            error: error,
            stackTrace: stack,
            source: 'source',
            handling: 'unhandled',
          ),
        );
      } catch (_) {}
      if (appHandler != null) return appHandler(error, stack);
      return true;
    };
    PlatformDispatcher.instance.onError = _wrappedPlatformErrorHandler;
  }

  /// Get breadcrumbs JSON safely — never throws.
  static String _safeBreadcrumbsJson() {
    try {
      return _breadcrumbManager.toJsonString();
    } catch (_) {
      return '[]';
    }
  }

  /// Build the common `error.*` attribute bundle every emission site
  /// uses. Centralises fingerprint computation and causes-chain walking
  /// so the three call sites stay in lockstep.
  static final RegExp _dartBuildIdRegex = RegExp(
    r"build_id:\s*'?([0-9a-fA-F]+)'?",
  );

  static Map<String, Object> _errorAttributes({
    required String type,
    required Object error,
    StackTrace? stackTrace,
    String? library,
    required String source,
    required String handling,
  }) {
    final stack = stackTrace?.toString() ?? '';
    final buildId = _dartBuildIdRegex.firstMatch(stack)?.group(1);

    final firstFrame = stack
        .split('\n')
        .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '');
    final fingerprint = djb2Hash(
      '${error.runtimeType}|${error.toString()}|$firstFrame',
    );

    // Causes chain — Dart 3 `Error.cause` is rare in user code, but
    // some Flutter framework errors and `package:async`-wrapped
    // futures expose it. Walk up to 5 deep to bound payload size.
    final causes = _collectErrorCauses(error);

    return {
      'error.id': uuidV4(),
      'error.type': type,
      'error.message': error.toString(),
      'error.stack_trace': stack,
      'error.handled': handling == 'handled' ? 'true' : 'false',
      'error.handling': handling,
      'error.source': source,
      'error.source_type': 'flutter',
      'error.fingerprint': fingerprint,
      if (buildId != null && buildId.isNotEmpty) 'dart.build_id': buildId,
      if (library != null && library.isNotEmpty) 'error.library': library,
      if (causes.isNotEmpty) 'error.causes_json': jsonEncode(causes),
      if (_appStartedAtMs != null)
        'error.time_since_app_start_ms':
            DateTime.now().millisecondsSinceEpoch - _appStartedAtMs!,
      'breadcrumbs': _safeBreadcrumbsJson(),
      ..._commonAttributes(),
    };
  }

  static List<Map<String, String?>> _collectErrorCauses(Object error) {
    final out = <Map<String, String?>>[];
    Object? cur = error;
    var depth = 0;
    while (cur is Error && cur.toString().isNotEmpty && depth < 5) {
      final stack = cur.stackTrace?.toString();
      out.add({
        'message': cur.toString(),
        'type': cur.runtimeType.toString(),
        if (stack != null && stack.isNotEmpty)
          'stack': stack.length > 2000 ? stack.substring(0, 2000) : stack,
      });
      // Dart Error has no standard `cause` field; the chain stops here
      // unless the framework subclassed it. Loop guard keeps this safe.
      break; // placeholder until a richer chain extraction lands
    }
    if (depth == 0 && out.isEmpty) return const [];
    return out;
  }

  static Future<void> _refreshNetworkSubtype() async {
    if (_delegating) return;
    try {
      _networkSubtype = await ScoutPlatformChannel.getNetworkSubtype();
    } catch (_) {
      _networkSubtype = '';
    }
  }

  static const Map<String, String> _connectionTypeAliases = {
    'mobile': 'cellular',
  };

  @visibleForTesting
  static String normalizeConnectionType(String raw) =>
      _connectionTypeAliases[raw] ?? raw;

  /// ApplicationExitInfo reasons that represent an actual crash-class
  /// death worth a `native_crash` span. Everything else in the exit
  /// history is a normal way for a process to stop — `user_requested`
  /// (swiped from recents / "Close app" on the ANR dialog),
  /// `user_stopped` (Force Stop), `exit_self`, etc. — and must not be
  /// reported as a crash.
  @visibleForTesting
  static bool isCrashClassExitInfo(String? crashType) => const {
    'anr',
    'jvm_crash',
    'native_crash',
    'low_memory',
  }.contains(crashType);

  /// ApplicationExitInfo history is not consumed on read — the OS keeps
  /// up to 16 records for days — so each drain must only emit records
  /// newer than the last drained death timestamp, or every launch
  /// re-reports the same deaths.
  @visibleForTesting
  static List<Map<String, dynamic>> selectNewExitInfoRecords(
    List<Map<String, dynamic>> records,
    int? watermarkMs,
  ) {
    if (watermarkMs == null) return List.of(records);
    return records
        .where(
          (r) => ((r['crash_death_timestamp_ms'] as int?) ?? 0) > watermarkMs,
        )
        .toList();
  }

  /// Process deaths at or after [disabledSinceMs] happened while RUM was
  /// disabled and must never be reported, not even on a later enabled
  /// launch. Deaths before it come from an enabled run and are kept.
  @visibleForTesting
  static List<Map<String, dynamic>> dropDisabledPeriodExitInfo(
    List<Map<String, dynamic>> records,
    int? disabledSinceMs,
  ) {
    if (disabledSinceMs == null) return records;
    return records
        .where(
          (r) =>
              ((r['crash_death_timestamp_ms'] as int?) ?? 0) < disabledSinceMs,
        )
        .toList();
  }

  /// The exit records whose fields have the types the filters read; a
  /// malformed one is dropped alone, so it can't hide the others.
  @visibleForTesting
  static List<Map<String, dynamic>> wellFormedExitInfo(
    List<Map<String, dynamic>> records,
  ) =>
      records.where((r) {
        final ts = r['crash_death_timestamp_ms'];
        final type = r['crash_type'];
        return (ts == null || ts is int) && (type == null || type is String);
      }).toList();

  /// Highest death timestamp in [records]; 0 when none carry one.
  @visibleForTesting
  static int exitInfoWatermarkOf(List<Map<String, dynamic>> records) {
    var max = 0;
    for (final r in records) {
      final ts = r['crash_death_timestamp_ms'] as int? ?? 0;
      if (ts > max) max = ts;
    }
    return max;
  }

  static File? _exitInfoWatermarkFile;

  static Future<int?> _readExitInfoWatermark() async {
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      _exitInfoWatermarkFile = File('${docsDir.path}/scout_exitinfo_watermark');
      if (await _exitInfoWatermarkFile!.exists()) {
        return int.tryParse(
          (await _exitInfoWatermarkFile!.readAsString()).trim(),
        );
      }
    } catch (_) {}
    return null;
  }

  static Future<void> _writeExitInfoWatermark(int watermarkMs) async {
    try {
      await _exitInfoWatermarkFile?.writeAsString('$watermarkMs');
    } catch (_) {}
  }

  /// Delegated: the engine reports native crashes itself, so the plugin's
  /// own saved reports are deleted unread.
  static Future<void> _discardDelegatedCrashReports() async {
    try {
      await ScoutPlatformChannel.getNativeCrashReports();
    } catch (_) {}
  }

  /// True when one of the [drained] crash reports (see
  /// [_collectCrashReports]) is of the death that ended [previous]: one from
  /// the moment it started on. A report without a time counts only when it
  /// comes from the in-process crash reporter (the first list), whose files
  /// the crashing process itself writes. An exit record counts only when it
  /// is the main process's ([mainProcessName], else a name without the `:`
  /// of a secondary process): the session marker is the main process's, and
  /// a `:remote` process dying says nothing about it.
  @visibleForTesting
  static bool crashReportsCoverDeath(
    CrashReport previous,
    List<List<Map<String, dynamic>>> drained, {
    String? mainProcessName,
  }) {
    // A session can span relaunches (one resumed within the idle timeout),
    // but the marker's `started_at` is not the session's start: each process
    // writes it at its own first enabled point. So this bound is already the
    // dead process's start, and a late report of an earlier death in the
    // same session falls before it.
    final from = previous.startedAt.millisecondsSinceEpoch - _deathMatchSlackMs;
    for (var i = 0; i < drained.length; i++) {
      for (final report in drained[i]) {
        final process = report['crash_process_name'];
        if (process is String && process.isNotEmpty) {
          final main =
              mainProcessName != null && mainProcessName.isNotEmpty
                  ? process == mainProcessName
                  : !process.contains(':');
          if (!main) continue;
        }
        final at = crashReportMillis(report);
        if (at == null ? i == 0 : at >= from) return true;
      }
    }
    return false;
  }

  static const _deathMatchSlackMs = 1000;

  /// The app's main process name on Android: its package name.
  static Future<String?> _mainProcessName() async {
    if (!Platform.isAndroid) return null;
    try {
      final name = (await PackageInfo.fromPlatform()).packageName;
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// When the reported death happened, epoch ms; null when the report
  /// doesn't say.
  @visibleForTesting
  static int? crashReportMillis(Map<String, dynamic> report) {
    final death = report['crash_death_timestamp_ms'];
    if (death is int && death > 0) return death;
    final ts = report['crash_timestamp'];
    if (ts is String && ts.isNotEmpty) {
      return DateTime.tryParse(ts)?.millisecondsSinceEpoch;
    }
    if (ts is num && ts > 0) {
      // Seconds or milliseconds since the epoch.
      return ts > 1e11 ? ts.toInt() : (ts * 1000).toInt();
    }
    return null;
  }

  /// Reads every native-side crash pipeline (see [_newCrashReports]), one
  /// list per source, the in-process reporter's first. Nothing is deleted:
  /// in-process reports stay on disk and the exit-info watermark is not
  /// moved until [_releaseCrashSources].
  static Future<_DrainedReports> _collectCrashReports() async {
    final sources = <Future<List<Map<String, dynamic>>>>[
      ScoutPlatformChannel.getNativeCrashReports(keep: true),
      ScoutPlatformChannel.getMetricKitReports(),
      ScoutPlatformChannel.getExitInfoReports(
        maxTombstoneBytes: _config?.maxTombstoneBytes ?? 131072,
      ),
    ];
    final results = await Future.wait(
      sources.map((f) => f.catchError((_) => <Map<String, dynamic>>[])),
    );

    // Exit-info (last source) needs both filters: benign exit reasons
    // are not crashes, and already-drained records must not re-emit.
    // The other sources use their own type names, so they pass through
    // untouched. A malformed record is dropped alone; should the filters
    // still throw, the other sources are returned.
    final exitInfoAll = wellFormedExitInfo(results.removeLast());
    var exitInfoNew = <Map<String, dynamic>>[];
    int? exitWatermark;
    try {
      final watermark = await _readExitInfoWatermark();
      exitInfoNew =
          dropDisabledPeriodExitInfo(
                selectNewExitInfoRecords(exitInfoAll, watermark),
                _disabledSinceMs,
              )
              .where((r) => isCrashClassExitInfo(r['crash_type'] as String?))
              .toList();
      final newWatermark = exitInfoWatermarkOf(exitInfoAll);
      if (newWatermark > (watermark ?? 0)) exitWatermark = newWatermark;
    } catch (_) {
      exitInfoNew = [];
    }
    final inProcess = results.first;
    results.add(mergeExitRecordsIntoInProcess(inProcess, exitInfoNew));
    return _DrainedReports(
      reports: results,
      inProcess: inProcess,
      exitWatermark: exitWatermark,
    );
  }

  /// How far apart an in-process crash report and the OS exit record of
  /// the same process may be dated and still be taken for one death.
  static const _sameDeathWindowMs = 60000;

  /// The exit records that are not the same death as one of the
  /// [inProcess] crash reports. On Android 11+ a JVM or native crash is
  /// both an in-process report (with the stack) and an exit record (with
  /// the OS's view); the in-process report is kept, and the exit record's
  /// fields it doesn't have (the tombstone, importance, exit status,
  /// memory) are added to it. Same death: same pid, dated within a minute.
  @visibleForTesting
  static List<Map<String, dynamic>> mergeExitRecordsIntoInProcess(
    List<Map<String, dynamic>> inProcess,
    List<Map<String, dynamic>> exitRecords,
  ) {
    final kept = <Map<String, dynamic>>[];
    final taken = <Map<String, dynamic>>{};
    for (final exit in exitRecords) {
      final type = exit['crash_type'];
      final pid = exit['crash_pid'];
      final at = crashReportMillis(exit);
      Map<String, dynamic>? twin;
      if ((type == 'jvm_crash' || type == 'native_crash') &&
          pid is int &&
          at != null) {
        for (final r in inProcess) {
          if (taken.contains(r) || r['crash_pid'] != pid) continue;
          final rAt = crashReportMillis(r);
          if (rAt != null && (rAt - at).abs() <= _sameDeathWindowMs) {
            twin = r;
            break;
          }
        }
      }
      if (twin == null) {
        kept.add(exit);
        continue;
      }
      taken.add(twin);
      for (final e in exit.entries) {
        if (!twin.containsKey(e.key)) twin[e.key] = e.value;
      }
    }
    return kept;
  }

  /// Flatten one platform-side crash dict into the OTel attribute map
  /// we ship on `native_crash` spans. Snake_case → dotted, with
  /// platform-specific keys passed through untouched so a backend that
  /// understands the iOS Mach world doesn't lose `mach_exception` /
  /// `mach_code` data and an Android backend doesn't lose
  /// `subreason` / `tombstone`.
  static Map<String, Object> _crashAttributes(
    Map<String, dynamic> crash, {
    String? breadcrumbs,
    String? screen,
  }) {
    String? s(String k) {
      final x = crash[k];
      return x is String && x.isNotEmpty ? x : null;
    }

    final out = <String, Object>{
      'crash.type': s('crash_type') ?? 'unknown',
      'crash.reason': s('crash_reason') ?? 'unknown',
      'crash.timestamp': s('crash_timestamp') ?? '',
    };

    for (final entry in crash.entries) {
      final k = entry.key;
      if (!k.startsWith('crash_')) continue;
      if (k == 'crash_type' || k == 'crash_reason' || k == 'crash_timestamp') {
        continue;
      }
      final dotKey = 'crash.${k.substring(6)}';
      final value = entry.value;
      if (value == null) continue;
      if (value is String) {
        if (value.isEmpty) continue;
        out[dotKey] = value;
      } else if (value is num || value is bool) {
        out[dotKey] = value;
      } else {
        out[dotKey] = value.toString();
      }
    }

    // Per-report breadcrumbs (iOS): the crash reporter's user-info breadcrumbs are baked
    // into each crash report at crash time, so it always matches the crashed
    // session even when delayed reports surface multiple launches later.
    String? perReport;
    final userInfoRaw = crash['crash_user_info_json'];
    if (userInfoRaw is String && userInfoRaw.isNotEmpty) {
      try {
        final decoded = json.decode(userInfoRaw);
        if (decoded is Map && decoded['breadcrumbs'] is String) {
          final s = decoded['breadcrumbs'] as String;
          if (s.isNotEmpty) perReport = s;
        }
      } catch (_) {}
    }
    if (perReport != null) {
      out['breadcrumbs'] = perReport;
    } else if (breadcrumbs != null && breadcrumbs.isNotEmpty) {
      out['breadcrumbs'] = breadcrumbs;
    }

    out.addAll(_commonAttributes());
    if (screen != null) out['screen.name'] = screen;
    return out;
  }

  /// Record a breadcrumb and persist to disk for crash survival.
  static void _recordAndPersistBreadcrumb(String type, String message) {
    // Disabled: nothing is recorded, so a later crash report never carries
    // context from the disabled period.
    if (!_enabled) return;
    try {
      _breadcrumbManager.record(type, message);
      final json = _safeBreadcrumbsJson();
      _crashDetector?.persistBreadcrumbs(json);
      ScoutPlatformChannel.setBreadcrumbs(json);
    } catch (_) {
      // Never crash the app due to telemetry failure.
    }
  }

  /// Record a breadcrumb for error context.
  static void addBreadcrumb(String type, String message) {
    _recordAndPersistBreadcrumb(type, message);
  }

  /// Report an error manually.
  static void reportError(Object error, StackTrace? stackTrace) {
    try {
      _recordAndPersistBreadcrumb(
        'error',
        'manual_error: ${error.runtimeType}',
      );
      _emitSpan(
        'error',
        _errorAttributes(
          type: 'manual_error',
          error: error,
          stackTrace: stackTrace,
          source: 'custom',
          handling: 'handled',
        ),
      );
    } catch (_) {
      // Never crash the app due to telemetry failure.
    }
  }

  /// Set user identity. Attached to subsequent spans as `user.*` attributes.
  ///
  /// [id] is optional — pass null/empty to skip the `user.id` tag.
  /// Bare attribute keys are auto-prefixed with `user.`. Keys that already
  /// start with `user.` are passed through unchanged.
  ///
  /// While user sampling is in play, switching from one id to a different id
  /// starts a new session, so the new user never inherits the previous user's
  /// sampling decision. On an account switch, call [setUserSampling] with the
  /// new user's value *before* this.
  static void setUser({String? id, Map<String, Object>? attributes}) {
    final previous = userId;
    final out = <String, Object>{};
    if (id != null && id.isNotEmpty) {
      out['user.id'] = id;
    }
    attributes?.forEach((k, v) {
      final key = k.startsWith('user.') ? k : 'user.$k';
      out[key] = v;
    });
    _userAttributes = out;
    if (_delegating) {
      // The native owner holds the session, so it applies the rotation rule.
      unawaited(
        _forwardIdentityChange(
          () => ScoutPlatformChannel.setUser(
            id: userId,
            attributes: {
              for (final e in out.entries)
                if (e.key != 'user.id') e.key: e.value.toString(),
            },
          ),
        ),
      );
    } else {
      _rotateIfUserChanged(previous, userId);
    }
  }

  /// Clear user identity and the per-user sampling value. Starts a new
  /// session if user sampling was in play.
  static void clearUser() {
    final previous = userId;
    _userAttributes = {};
    _setPendingUserSampling(null);
    if (_delegating) {
      // Native clearUser also resets the owner's stored value.
      unawaited(_forwardIdentityChange(ScoutPlatformChannel.clearUser));
    } else {
      _rotateIfUserChanged(previous, null);
    }
  }

  /// Per-user sampling decided by your app, typically from your own remote
  /// config or feature flags. `true` keeps this user's sessions, `false`
  /// drops their spans (logs and metrics still flow), and `null` falls back
  /// to `sessionSampleRate`.
  ///
  /// The value applies from the next session start, never to the current
  /// session, and is persisted, so the next launch honours it even when
  /// nothing is passed at init. Safe to call before [initialize].
  static void setUserSampling(bool? value) {
    _setPendingUserSampling(value);
    _debugLogger.userSampling(value);
    if (_delegating) unawaited(ScoutPlatformChannel.setUserSampling(value));
  }

  /// Turns RUM on or off at runtime, for example from your own work-hours
  /// schedule. The launch state comes from [ScoutFlutterConfig.enabled];
  /// nothing is persisted.
  ///
  /// Turning it off flushes what was already recorded (best effort), then
  /// ends the session. From then on nothing leaves the device and nothing
  /// is buffered: no spans, logs, metrics or crash reports, errors included
  /// (it overrides `alwaysCaptureErrors`), and a crash while disabled is
  /// never reported later. Spans started before and ending after the
  /// switch are dropped. [sessionId] is null while disabled.
  ///
  /// Turning it on always starts a new session, sampled like any new
  /// session (the [userSampling] value if set, else `sessionSampleRate`).
  ///
  /// Calling it with the current state does nothing. Safe to call before
  /// [initialize]; that value then wins over the config. When the native
  /// engine owns the session, the call is forwarded and the engine starts
  /// or ends its session the same way. [setUser], [setUserSampling] and
  /// attribute calls made while disabled are kept and apply once enabled.
  static void setEnabled(bool value) {
    if (!_initializeCalled) {
      _enabled = value;
      _enabledSetAtRuntime = true;
      return;
    }
    if (value == _enabled) return;
    _enabled = value;
    _enabledSetAtRuntime = true;
    // The bootstrap is still running: the gate is already flipped, and
    // _bootstrap runs the transition once the pipeline exists.
    if (!_coreReady) return;
    _scheduleTransition(value);
  }

  /// Whether RUM is currently on. See [setEnabled].
  static bool get isEnabled => _enabled;

  /// Runs the synchronous half of a transition now (session, gates,
  /// collectors) and queues the asynchronous half (flush, native engine,
  /// crash bookkeeping) behind any transition still in flight.
  static void _scheduleTransition(bool value) {
    _debugLogger.rumEnabled(value, reason: 'setEnabled');
    if (value) {
      _enableNow();
      _transitions = _transitions.then((_) => _afterEnable());
    } else {
      final ending = _sessionManager;
      _disableNow();
      _transitions = _transitions.then((_) => _afterDisable(ending));
    }
  }

  static void _disableNow() {
    _sessionManager = null;
    _nativeIdentity = null;
    _nativeVitalsCollector?.stop();
  }

  static Future<void> _afterDisable(SessionManager? ending) async {
    try {
      // First, so a crash from here on is never reported later.
      await _crashDetector?.markSessionEnded();
      await _recordDisabledSince();
      // Standalone: the native side only needs this for its crash reporter.
      if (!_delegating) await ScoutPlatformChannel.setEnabled(false);
      // Best-effort flush of what was recorded while enabled. In delegated
      // mode it reaches the engine before the engine is told to stop.
      await _flushPipelines();
      if (!_enabled) _metricExporter?.open = false;
      if (_delegating) await ScoutPlatformChannel.setEnabled(false);
      await ending?.end();
    } catch (_) {}
  }

  static void _enableNow() {
    final config = _config;
    if (config != null) {
      // Always a fresh session: sampling resolves like any new session.
      final sm = _newSessionManager(config);
      _sessionManager = sm;
      final dir = _docsDir;
      if (dir != null) unawaited(sm.start(directory: dir, resume: false));
    }
    _metricExporter?.open = true;
    _nativeVitalsCollector?.start();
    if (_delegating) {
      // The engine starts its own new session; withhold ids until it
      // answers so sessionId never reports one that is not exported.
      _nativeIdentity = null;
      _identityResolved = Completer<void>();
    }
  }

  static Future<void> _afterEnable() async {
    try {
      // A later setEnabled(false) already superseded this one.
      if (!_enabled) return;
      await ScoutPlatformChannel.setEnabled(true);
      if (_delegating) {
        final native = await ScoutPlatformChannel.getSessionIdentity();
        if (native != null && _enabled) _adoptNativeIdentity(native);
      }
      _markIdentityResolved();
      if (!_enabled) return;
      if (_crashChecksPending) {
        await _runCrashChecks();
      } else {
        await _markCrashSessionStarted();
        await _clearDisabledSince();
      }
    } catch (_) {
    } finally {
      _markIdentityResolved();
    }
  }

  static Future<void> _flushPipelines() async {
    try {
      await _spanProcessor?.forceFlush();
    } catch (_) {}
    try {
      await _metricReader?.forceFlush();
    } catch (_) {}
    try {
      await _logBatcher?.flush();
    } catch (_) {}
  }

  static SessionManager _newSessionManager(ScoutFlutterConfig config) =>
      SessionManager(
        sampleRate: config.sessionSampleRate,
        timeoutMinutes: config.sessionTimeoutMinutes,
        maxDurationMinutes: config.maxSessionDurationMinutes,
        pendingUserSampling: () => _pendingUserSampling,
        onSessionChanged:
            (sessionId, sampled) => _debugLogger.session(
              sessionId: sessionId,
              sampled: sampled,
              source:
                  _sessionManager?.samplingSource ??
                  (_pendingUserSampling != null
                      ? kSamplingSourceUser
                      : kSamplingSourceFallback),
            ),
      );

  /// Persists the moment RUM went disabled. The earliest one is kept until
  /// the next enabled point, so exit-info deaths from every disabled launch
  /// in between are dropped.
  static Future<void> _recordDisabledSince() async {
    _disabledSinceMs ??= DateTime.now().millisecondsSinceEpoch;
    try {
      await _disabledSinceFile?.writeAsString('$_disabledSinceMs');
    } catch (_) {}
  }

  static Future<void> _clearDisabledSince() async {
    _disabledSinceMs = null;
    try {
      final f = _disabledSinceFile;
      if (f != null && await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// The latest app-supplied per-user sampling value; `null` means none.
  static bool? get userSampling => _pendingUserSampling;

  /// The current session's sampling decision and where it came from
  /// (`'user'` or `'fallback'`), as stamped on exported telemetry. When the
  /// native engine owns the session, this follows the engine's decision as
  /// of the last [refreshSessionIdentity]. Null before [initialize].
  static ({bool sampled, String source})? get sessionSamplingDecision {
    final sm = _sessionManager;
    if (sm == null) return null;
    return (sampled: sm.isSampled, source: sm.samplingSource);
  }

  static void _setPendingUserSampling(bool? value) {
    _pendingUserSampling = value;
    _userSamplingSetAtRuntime = true;
    unawaited(_persistUserSampling(value));
  }

  static Future<void> _hydrateUserSampling(ScoutFlutterConfig config) async {
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      _userSamplingFile = File('${docsDir.path}/scout_user_sampling');
    } catch (_) {}
    if (_userSamplingSetAtRuntime) {
      // A value set before initialize wins over both init and stored values.
      await _persistUserSampling(_pendingUserSampling);
      return;
    }
    final init = config.userSampling;
    if (init != null) {
      _pendingUserSampling = init;
      await _persistUserSampling(init);
      return;
    }
    try {
      final f = _userSamplingFile;
      if (f != null && await f.exists()) {
        final raw = (await f.readAsString()).trim();
        _pendingUserSampling =
            raw == 'true' ? true : (raw == 'false' ? false : null);
      }
    } catch (_) {}
  }

  static Future<void> _persistUserSampling(bool? value) async {
    final f = _userSamplingFile;
    if (f == null) return;
    try {
      if (value == null) {
        if (await f.exists()) await f.delete();
      } else {
        await f.writeAsString(value.toString());
      }
    } catch (_) {}
  }

  static void _rotateIfUserChanged(String? previous, String? next) {
    final sm = _sessionManager;
    if (sm == null) return;
    if (shouldRotateOnIdentityChange(
      previousUserId: previous,
      newUserId: next,
      currentSource: sm.samplingSource,
      pending: _pendingUserSampling,
    )) {
      sm.rotateSession();
    }
  }

  /// Forwards an identity change to the native owner, then re-reads its
  /// session so the Dart gate follows a rotation the owner made.
  static Future<void> _forwardIdentityChange(
    Future<void> Function() call,
  ) async {
    await call();
    await refreshSessionIdentity();
  }

  /// Set session-scoped attributes attached to every subsequent span,
  /// metric, and log for the rest of this session. Keys are passed
  /// through verbatim (no auto-prefix). Replaces any previously set
  /// session attributes. Call [clearSessionAttributes] to wipe.
  static void setSessionAttributes(Map<String, Object> attributes) {
    _sessionAttributes = Map<String, Object>.from(attributes);
  }

  /// Clear session-scoped attributes.
  static void clearSessionAttributes() {
    _sessionAttributes = {};
  }

  /// Current session-scoped attributes (read-only view).
  static Map<String, Object> get sessionAttributes =>
      Map.unmodifiable(_sessionAttributes);

  static Map<String, Object> _commonAttributes() {
    final m = _latestScroll;
    return {
      ..._userAttributes,
      ..._sessionAttributes,
      if (_anonymousId != null) 'user.anonymous_id': _anonymousId!,
      if (_connectivityType != 'unknown')
        'network.connection.type': _connectivityType,
      if (!_delegating &&
          _connectivityType == 'cellular' &&
          _networkSubtype.isNotEmpty)
        'network.connection.subtype': _networkSubtype,
      if (_deviceOrientation != 'unknown')
        'device.orientation': _deviceOrientation,
      if (_sessionManager != null) 'session.id': _sessionManager!.sessionId,
      if (_sessionManager != null)
        'session.sampling_source': _sessionManager!.samplingSource,
      if (_sessionManager != null)
        'session.start_time':
            _sessionManager!.sessionStartTime.toUtc().toIso8601String(),
      'session.type': 'user',
      if (m != null) ...{
        'display.scroll.max_depth': m.maxDepth.round(),
        'display.scroll.max_depth_scroll_top': m.maxDepthScrollTop.round(),
        'display.scroll.max_scroll_height': m.maxScrollHeight.round(),
        'display.scroll.max_scroll_height_time_ms': m.maxScrollHeightTimeMs,
      },
    };
  }

  /// Wrap your app's root widget to enable per-screen scroll-depth
  /// tracking. One line in the app's entry point:
  ///
  /// ```dart
  /// runApp(ScoutFlutter.observeScroll(child: MyApp()));
  /// ```
  ///
  /// Every scroll event decorates the next emitted span with
  /// `display.scroll.max_depth`, `max_depth_scroll_top`,
  /// `max_scroll_height`, `max_scroll_height_time_ms`. Accumulators
  /// reset on each navigation transition.
  static Widget observeScroll({required Widget child}) {
    return ScoutScrollObserver(
      child: child,
      onMetrics: (m) => _latestScroll = m,
    );
  }

  /// Current user ID, if set.
  static String? get userId => _userAttributes['user.id'] as String?;

  /// Current user attributes.
  static Map<String, Object> get userAttributes =>
      Map.unmodifiable(_userAttributes);

  /// Access the OTel tracer for custom spans.
  static dynamic get tracer => FlutterOTel.tracer;

  /// Log a custom business event as a span.
  static void logEvent(String name, {Map<String, dynamic>? attributes}) {
    final attrMap = <String, Object>{..._commonAttributes(), ...?attributes};
    _emitSpan(name, attrMap);
  }

  /// Log a structured message.
  static void log(
    scout_log.LogLevel level,
    String message, {
    Map<String, Object>? attributes,
  }) {
    if (!_enabled) return;
    final logger = _logger;
    if (logger != null) {
      logger.log(level, message, attributes: attributes);
      return;
    }
    final early = _earlyLogs;
    if (early != null && early.length < _kEarlyLogCap) {
      early.add(
        scout_log.ScoutLogEntry(
          level: level,
          message: message,
          timestamp: DateTime.now(),
          attributes: attributes,
        ),
      );
    }
  }

  static void logDebug(String message, {Map<String, Object>? attributes}) =>
      log(scout_log.LogLevel.debug, message, attributes: attributes);

  static void logInfo(String message, {Map<String, Object>? attributes}) =>
      log(scout_log.LogLevel.info, message, attributes: attributes);

  static void logWarning(String message, {Map<String, Object>? attributes}) =>
      log(scout_log.LogLevel.warning, message, attributes: attributes);

  static void logError(String message, {Map<String, Object>? attributes}) =>
      log(scout_log.LogLevel.error, message, attributes: attributes);

  static void _onHttpRequestCompleted(HttpRequestData data) {
    try {
      if (!isInitialized) return;
      if (!_sampleGate.shouldSampleSpan('http.request')) return;

      final attributes = _applyBeforeSend('span', 'http.request', {
        'http.request.method': data.method,
        'url.full': data.url.toString(),
        'http.response.status_code': data.statusCode,
        'http.response.body.size': data.responseSize,
        'http.duration_ms': data.durationMs,
        if (data.error != null) 'http.error': data.error!,
        ..._commonAttributes(),
      });
      if (attributes == null) return;

      final span = FlutterOTel.tracer.startSpan(
        'http.request',
        attributes: attributes.isEmpty ? null : attributes.toAttributes(),
      );
      if (data.error != null) {
        span.setStatus(SpanStatusCode.Error, data.error!);
      }
      span.end();

      // Clear trace context now that the request is complete.
      _activeTraceId = null;
      _activeSpanId = null;
    } catch (_) {}
  }

  static void _onLogEntry(scout_log.ScoutLogEntry entry) {
    try {
      // The kill switch holds in delegated mode too, errors included.
      if (!_enabled) return;
      if (!_delegating &&
          !_sampleGate.shouldSampleLog(
            isError: entry.level == scout_log.LogLevel.error,
          )) {
        return;
      }

      _debugLogger.log(
        level: entry.level.severityText.toLowerCase(),
        message: entry.message,
      );

      final logAttrs = <String, Object>{
        'session.id': _sessionManager?.sessionId ?? '',
        if (_sessionManager != null)
          'session.sampling_source': _sessionManager!.samplingSource,
        if (_sessionManager != null && !_sessionManager!.isSampled)
          'session.sampled': 'false',
        if (_currentScreenName != null) 'screen.name': _currentScreenName!,
        ..._userAttributes,
        ..._sessionAttributes,
        ...?entry.attributes,
      };

      // Apply beforeSend — user can modify message/attributes or drop the log.
      String body = entry.message;
      if (_config?.beforeSend != null) {
        final event = <String, dynamic>{
          'type': 'log',
          'severity': entry.level.severityText,
          'message': entry.message,
          ...logAttrs,
        };
        final result = _config!.beforeSend!(event);
        if (result == null) return;
        // Use possibly modified message
        body = (result['message'] as String?) ?? entry.message;
      }

      final logRecord = ScoutLogRecord(
        severityNumber: entry.level.severityNumber,
        severityText: entry.level.severityText,
        body: body,
        timestampNanos:
            BigInt.from(entry.timestamp.microsecondsSinceEpoch) *
            BigInt.from(1000),
        attributes: logAttrs,
        traceId: _activeTraceId,
        spanId: _activeSpanId,
      );
      if (_delegating) {
        ScoutPlatformChannel.ingestLogs(
          jsonEncode({
            'logs': [
              {
                'scope': kScopeName,
                'severity_number': logRecord.severityNumber,
                'severity_text': logRecord.severityText,
                'body': logRecord.body,
                'timestamp_unix_nano': logRecord.timestampNanos.toString(),
                'attributes':
                    logRecord.attributes?.map(
                      (k, v) => MapEntry(k, v.toString()),
                    ) ??
                    <String, String>{},
              },
            ],
          }),
        );
        return;
      }
      _logBatcher?.add(logRecord);
    } catch (_) {}
  }

  static Future<void> _flushOfflineQueue() async {
    if (!_enabled || _flushing || _offlineQueue == null) return;
    _flushing = true;
    try {
      final batches = await _offlineQueue!.dequeueAll();
      for (final batch in batches) {
        try {
          if (batch.signal == 'logs' && _logExporter != null) {
            final records =
                batch.events
                    .map(
                      (e) => ScoutLogRecord(
                        severityNumber: e['severity_number'] as int? ?? 9,
                        severityText: e['severity_text'] as String? ?? 'INFO',
                        body: e['body'] as String? ?? '',
                        timestampNanos: BigInt.parse(
                          e['timestamp_nanos'] as String? ?? '0',
                        ),
                        attributes: Map<String, Object>.from(
                          Map<String, dynamic>.from(e)..removeWhere(
                            (k, _) => const {
                              'severity_number',
                              'severity_text',
                              'body',
                              'timestamp_nanos',
                            }.contains(k),
                          ),
                        ),
                      ),
                    )
                    .toList();
            await _logExporter!.export(records);
          }
        } catch (_) {
          // Drop failed re-exports to avoid infinite loops
        }
      }
    } finally {
      _flushing = false;
    }
  }

  /// Reset all state for test isolation.
  @visibleForTesting
  static void resetForTesting() {
    _config = null;
    _breadcrumbManager.clear();
    _userAttributes = {};
    _sessionAttributes = {};
    _tapDetector?.stop();
    _tapDetector = null;
    _longTaskDetector?.stop();
    _longTaskDetector = null;
    _frameMetricsCollector?.stop();
    _frameMetricsCollector = null;
    _nativeVitalsCollector?.stop();
    _nativeVitalsCollector = null;
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
    if (_orientationObserver != null) {
      try {
        WidgetsBinding.instance.removeObserver(_orientationObserver!);
      } catch (_) {}
      _orientationObserver = null;
    }
    _deviceOrientation = 'unknown';
    _currentScreenName = null;
    _coldStartTracker = null;
    _connectivityType = 'unknown';
    _networkSubtype = '';
    _sessionManager = null;
    _pendingUserSampling = null;
    _userSamplingFile = null;
    _userSamplingSetAtRuntime = false;
    _enabled = true;
    _enabledSetAtRuntime = false;
    _initializeCalled = false;
    _coreReady = false;
    _transitions = Future<void>.value();
    _crashChecksPending = false;
    _disabledSinceMs = null;
    _disabledSinceFile = null;
    _docsDir = null;
    _spanProcessor = null;
    _metricExporter = null;
    _metricReader = null;
    _nativeIdentity = null;
    _identityResolved = null;
    _delegating = false;
    _sampleGate = ScoutSampleGate(
      sessionResolver: () => null,
      alwaysCaptureErrors: true,
    );
    _logger = null;
    _earlyLogs = null;
    _logBatcher?.stop();
    _logBatcher = null;
    _logExporter = null;
    _offlineQueue = null;
    _offlineFlushTimer?.cancel();
    _offlineFlushTimer = null;
    _dioInterceptor = null;
    if (_originalDebugPrint != null) {
      debugPrint = _originalDebugPrint!;
      _originalDebugPrint = null;
    }
    _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
    if (_previousHttpOverrides != null) {
      HttpOverrides.global = _previousHttpOverrides;
      _previousHttpOverrides = null;
    }
    _flushing = false;
    _activeTraceId = null;
    _activeSpanId = null;
    _crashDetector?.dispose();
    _crashDetector = null;
    _crashOutbox = null;
    _debugLogger = const ScoutDebugLogger(enabled: false);
  }
}

/// The crash reports [ScoutFlutter._collectCrashReports] read, one list per
/// source, and what deleting their sources takes.
class _DrainedReports {
  final List<List<Map<String, dynamic>>> reports;

  /// The in-process reports as read, each with its `scout_file`.
  final List<Map<String, dynamic>> inProcess;

  /// The exit-info watermark to save once the records are stored.
  final int? exitWatermark;

  _DrainedReports({
    required this.reports,
    required this.inProcess,
    required this.exitWatermark,
  });
}

class _ScoutOrientationObserver with WidgetsBindingObserver {
  @override
  void didChangeMetrics() {
    ScoutFlutter._updateOrientation();
  }
}
