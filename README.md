# Scout Flutter

[![pub package](https://img.shields.io/pub/v/scout_flutter.svg)](https://pub.dev/packages/scout_flutter)
[![publisher](https://img.shields.io/pub/publisher/scout_flutter.svg)](https://pub.dev/publishers/base14.io)

Zero-config OpenTelemetry RUM (Real User Monitoring) for Flutter. One package, one `initialize()` call — and the SDK captures spans, metrics, and logs for taps, navigation, errors, lifecycle, crashes, performance, and network out of the box.

- **Package** — https://pub.dev/packages/scout_flutter
- **Publisher** — [base14.io](https://pub.dev/publishers/base14.io)

## What's Captured

### Auto-captured (zero code changes)

| Signal | Span/Metric | Details |
|--------|-------------|---------|
| Taps | `user_interaction` | Buttons, GestureDetectors, InkWells, Switches, Tabs |
| Lifecycle | `app_paused`, `app_resumed` | Background/foreground transitions |
| Errors | `error.count` metric | FlutterError + uncaught async exceptions |
| Device info | Resource attributes | Model, manufacturer, battery level, battery discharge rate, orientation, connectivity |
| App startup | `app_startup` | Cold start (OS process start → first frame) and warm start (resume → next frame); `app_startup.duration` seconds, `app_startup.duration_ms` milliseconds |
| Long tasks | `long_task` | Main isolate jank detection (configurable threshold) |
| ANR | `anr` | Native watchdog detects unresponsive main thread; captures the main-thread stack and breadcrumbs (Android 11+ also reports the OS ANR record with all threads) |
| Frame metrics | `flutter.frame.build_time`, `flutter.frame.raster_time` | Per-frame build and raster histograms — opt-in via `enableFrameMetrics` (default off; records every frame, one stream per screen) |
| Frozen frames | `frozen_frame` | Frames exceeding 700ms |
| Memory | `flutter.memory.usage` | Native memory gauge — opt-in via `enableMemoryMetrics` (default off; polled every `vitalsCollectionIntervalSeconds`, default 60s) |
| CPU | `flutter.cpu.usage` | CPU percentage gauge — opt-in via `enableCpuMetrics` (default off) |
| Crash detection | `app_crash` | Detects OOM/SIGKILL/exit crashes via session marker |
| Native crashes | `native_crash` | JVM exceptions, NDK signals (SIGSEGV, SIGABRT, etc.) with full stack trace, registers, memory map |

### With navigator observer

| Signal | Span | Details |
|--------|------|---------|
| Screen views | `screen_view` | Auto-named from route settings or widget type |
| Screen load time | `screen_load` | Time from push to first frame rendered |
| View sessions | `view_session` | Time spent on each screen |

### With network tracking (enabled by default)

| Signal | Span | Details |
|--------|------|---------|
| HTTP requests | `http.request` | Method, URL, status, duration, response size |
| Distributed tracing | W3C `traceparent` | Injected for first-party hosts |

### Structured logging

| Signal | Export | Details |
|--------|--------|---------|
| Logs | OTLP logs | Debug, info, warning, error severity levels |
| Print capture | OTLP logs | Optional `debugPrint()` capture as info-level logs |

## Crash Detection

Three categories of crashes:

- **Session marker** (`app_crash`) — OOM kills, `exit()` calls, and SIGKILL via persistent marker file. Reported on the next launch with the crashed session's breadcrumbs.
- **JVM / NSException** (`native_crash`) — uncaught Java/Kotlin exceptions on Android, NSExceptions on iOS. Written to disk before the process dies.
- **Native signals** (`native_crash`) — SIGSEGV, SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGTRAP. On Android, an in-process C signal handler captures stack trace via frame-pointer walk, register dump, signal code, pid/tid/uid, memory map, ABI, build fingerprint, kernel version, process uptime. On iOS, the native crash reporter captures POSIX signals, Mach exceptions, C++ exceptions, and main-thread deadlock, with MetricKit supplying OS-delivered crash/hang diagnostics.

Breadcrumbs are persisted to disk on every record, so they survive crashes and ship with both `app_crash` and `native_crash` spans.

Android `ApplicationExitInfo` post-mortems are filtered to crash-class reasons only (`anr`, `jvm_crash`, `native_crash`, `low_memory`) — normal exits like the user swiping the app away are never reported as crashes — and each record is reported exactly once via a persisted drain watermark. A crash the in-process handler also caught (same process, within a minute) is sent once: the in-process report (`jvm_exception` / `native_signal`, with the stack) gains the exit record's fields, such as `crash.tombstone`.

Crash reports drained at launch are kept on the device until the upload carrying them succeeds, so a launch that dies first sends them again on the next one, with the same `crash.report_id` and the context of the first send.

## SDK Crash Safety

Every telemetry callback, error handler, and export path is wrapped in `try/catch`. If any telemetry operation fails, it silently degrades — your app continues running normally.

## Sampling

By default Scout samples **1% of sessions** (`sessionSampleRate: 1.0`). The decision is made once per session and applies uniformly to **all three signals — spans, metrics, and logs**: a sampled session sends everything (coherent traces, matching metrics and logs); an unsampled session sends nothing.

Error- and crash-class spans (`error`, `native_crash`, `app_crash`, `anr`, `ui_hang`) and error-level logs bypass the session sample rate by default. Set `alwaysCaptureErrors: false` to subject them to the same gate. Sampling is enforced both at the OpenTelemetry layer (so it also covers direct `tracer.startSpan` calls) and in a single fail-closed gate shared by every emit path — telemetry produced before the session exists is dropped, never leaked.

### User-based sampling

Per-session sampling means one user ends up with some sessions kept and others dropped. To decide **per user** instead, for example by cohort, plan or geography, pass a value from your own remote config or feature-flag service. Scout makes no network call for this; the targeting is entirely yours.

```dart
// At startup: the last-fetched remote-config value, read synchronously from its cache.
ScoutFlutter.initialize(
  config: ScoutFlutterConfig(
    serviceName: 'my-app',
    endpoint: '…',
    userSampling: remoteConfig.getCachedBool('scout_user_sampling'),
  ),
);

// When the value arrives or changes (fetch completes, user logs in):
ScoutFlutter.setUserSampling(true);  // keep this user's sessions
ScoutFlutter.setUserSampling(false); // drop this user's spans; logs and metrics still flow
ScoutFlutter.setUserSampling(null);  // no opinion: fall back to sessionSampleRate
```

| Value at session start | Spans | Logs and metrics |
|---|---|---|
| `true` | all sent | sent |
| `false` | none, except error-class spans while `alwaysCaptureErrors` is on | **still sent** |
| `null` / never set | `sessionSampleRate` roll, as above | as above |

- **Applies at the next session start, never mid-session.** A new session starts after idle timeout, after max duration, on the next launch, or on a user switch. A resumed session keeps its decision.
- **Persisted.** The latest value is stored, so a launch that passes nothing still honours it. A non-null `userSampling` at init wins over the stored value, and a `setUserSampling` call before `initialize` wins over both.
- **User switches.** While user sampling is in play, `clearUser()` (which also resets the value), and `setUser()` with an id different from the previous one, start a new session. On an account switch, call `setUserSampling(newValue)` **before** `setUser(...)`. Going from anonymous to the first login keeps the current session.
- **Hybrid apps.** When the native engine owns the session (Android/iOS), the value, `setUser` and `clearUser` are forwarded to it, and Flutter follows its decision. In-app WebViews bound with `ScoutWebViewBridge.injectShim` receive the decision too. That requires scout-react ≥ 0.1.22 on the page.
- **Verify in Scout.** Spans and logs carry `session.sampling_source` = `user` | `fallback`. `ScoutFlutter.sessionSamplingDecision` returns the current decision in-app.
- **Not a kill switch.** The SDK keeps running for a "no" user; only their spans stop.

## Turning RUM off at runtime

`setUserSampling(false)` is not a kill switch: it applies from the next session and logs and metrics keep flowing. To turn RUM off completely, for example outside your users' working hours, pass `enabled` at init and flip it with `ScoutFlutter.setEnabled` when your schedule says so.

```dart
// Your app owns the schedule (cached from your backend). RUM runs from one
// hour before the shift starts until it ends.
bool rumWindow(DateTime now, Shift shift) =>
    now.isAfter(shift.start.subtract(const Duration(hours: 1))) &&
    now.isBefore(shift.end);

Future<void> main() async {
  final shift = await ShiftCache.read(); // local, no network
  ScoutFlutter.initialize(
    config: ScoutFlutterConfig(
      serviceName: 'my-app',
      endpoint: '…',
      // A WorkManager wake-up at 03:00 runs main() too: with enabled false it
      // sends nothing and counts no session.
      enabled: rumWindow(DateTime.now(), shift),
    ),
  );
  runApp(const MyApp());

  // The process may stay alive into the window (or out of it).
  Timer.periodic(const Duration(minutes: 1), (_) {
    ScoutFlutter.setEnabled(rumWindow(DateTime.now(), shift));
  });
}
```

While disabled (`ScoutFlutter.isEnabled == false`):

- **Nothing leaves the device.** No spans, logs, metrics or crash reports, errors included (`alwaysCaptureErrors` does not apply). No OTLP request is made, and the native engine stops too.
- **Nothing is buffered for later.** Telemetry produced while disabled is discarded, not queued or written to the offline buffer.
- **No session.** A launch that starts disabled does not create, resume or extend a session, and emits no app-start or lifecycle telemetry. `ScoutFlutter.sessionId` is `null`.
- **Crashes are never reported later.** A crash, ANR or native crash while disabled is not replayed on a later launch. A crash from an earlier *enabled* run is kept until the next enabled point (a later `setEnabled(true)` or an enabled launch) and reported then.

Transitions:

- **`setEnabled(false)`** flushes what was recorded while enabled (best effort), then ends the session. Spans still open at that moment are dropped.
- **`setEnabled(true)`** always starts a new session, sampled like any new session (`userSampling` if set, else `sessionSampleRate`). Startup metrics are not re-measured for that process.
- Calling it with the current state does nothing. A call before `initialize` wins over the config value. Nothing is persisted: each launch takes the value you pass.
- `setUser`, `setUserSampling` and session attributes set while disabled are kept and apply once enabled.
- **Hybrid apps.** The value is passed to the native engine and `setEnabled` is forwarded to it, so both layers go silent. Flutter follows the native owner's new session on enable.
- **Not yet covered:** pages in `ScoutWebViewBridge` WebViews keep their own state, and each Android process takes its own `enabled` from its own config.

## Export cadence

All three signals share one batching model, governed by four knobs:

- `exportIntervalSeconds` (default 30) — export cadence for spans, metrics, and logs. (`metricExportIntervalSeconds` remains as an optional metrics-only override.)
- `maxExportBatchSize` (default 512) — max items per batch.
- `maxQueueSize` (default 2048) — max items buffered; overflow is dropped.
- `maxRetries` (default 0) — delivery is at-most-once for every signal, so a batch is never duplicated on the backend. Failed exports are dropped unless offline buffering is enabled.

Offline buffering is **off by default** (`offlineBufferEnabled: false`, per-signal caps 0) — nothing is stored on disk. Opt in for durability at the cost of possible duplicate delivery on replay.

Each signal's exporter holds a single keep-alive HTTP connection (idle timeout sized to outlive the export interval), so TLS handshakes happen once per app session per signal — not once per export.

## Debug Logging

Set `debugLogging: true` to print a `[scout]` line for every init, session rotation, sampling decision, export batch, and log entry. Useful while integrating; noisy in production.

```
[scout] init ok (service=my-app endpoint=http://localhost:4318 v=1.0.0 sampleRate=1.0 alwaysCaptureErrors=true)
[scout] enabled=true (init)
[scout] session a1b2c3 sampled=true source=fallback
[scout] userSampling=false (applies at next session start)
[scout] span screen_view → recordAndSample
[scout] span http.request → drop
[scout] export batch: 8 spans (212ms) ok
[scout] log [warn] Retry attempt 2
```

## Public API surface

- `ScoutFlutter.initialize(config: ...)` — boot the SDK
- `ScoutFlutter.navigatorObserver` — navigation/screen tracking
- `ScoutFlutter.dioInterceptor` — Dio HTTP interceptor (apps using `dart:io` HttpClient are tracked automatically)
- `ScoutFlutter.observeScroll(child: ...)` — scroll-depth instrumentation
- `ScoutFlutter.logEvent(name, attributes: ...)` — custom business events
- `ScoutFlutter.logInfo/logWarning/logError/logDebug(...)` — structured logging
- `ScoutFlutter.addBreadcrumb(type, message)` — error context
- `ScoutFlutter.reportError(error, stackTrace)` — manual error reporting
- `ScoutFlutter.setUser(id: ..., attributes: ...)` / `clearUser()` — user identity
- `ScoutFlutter.setUserSampling(bool?)` / `userSampling` config — per-user sampling from your remote config (see [User-based sampling](#user-based-sampling))
- `ScoutFlutter.setEnabled(bool)` / `isEnabled` / `enabled` config — runtime RUM kill switch (see [Turning RUM off at runtime](#turning-rum-off-at-runtime))
- `ScoutFlutter.sessionSamplingDecision` — the current session's `sampled` flag and its source (`user` | `fallback`)
- `ScoutFlutter.setSessionAttributes({...})` / `clearSessionAttributes()` — session-scoped attributes
- `RumUserActionAnnotation` — custom tap labels for non-standard widgets
- `headers` config — OTLP auth headers sent with every export (e.g. `Authorization: Bearer …`)
- `beforeSend` config — filter or modify events before export
- `maxTombstoneBytes` config — cap on Android exit-info tombstone bytes captured for ANR/native post-mortems
- `enableFrameMetrics` config — opt into per-frame build/raster histograms (default off; highest-volume metrics)
- `enableMemoryMetrics` / `enableCpuMetrics` config — opt into the periodic vitals gauges (default off)
- `exportIntervalSeconds` / `maxExportBatchSize` / `maxQueueSize` / `maxRetries` config — unified batch/export tuning for spans, metrics, and logs (defaults 30 / 512 / 2048 / 0)
- `metricExportIntervalSeconds` config — optional metrics-only override of the unified export interval
- `vitalsCollectionIntervalSeconds` config — memory/CPU poll interval (default 60)

## Architecture

Telemetry is exported via OpenTelemetry Protocol (OTLP) over HTTP:
- **Traces** — spans for user interactions, navigation, crashes, HTTP requests
- **Metrics** — histograms and gauges for frame times, memory, CPU
- **Logs** — structured log records with severity levels

Data flows through a `beforeSend` filter, then to the OTLP collector. Failed exports are queued offline and retried when connectivity returns.

## Platform Support

| Platform | Taps | Lifecycle | Errors | Navigation | Crashes | ANR | Native Vitals |
|----------|------|-----------|--------|------------|---------|-----|---------------|
| Android  | Yes  | Yes       | Yes    | Yes        | Yes     | Yes | Yes           |
| iOS      | Yes  | Yes       | Yes    | Yes        | Yes     | Yes | Yes           |

Both platforms capture native crashes in-process. iOS covers POSIX signals (SIGSEGV/SIGABRT/…), Mach exceptions, C++ exceptions, NSException, and main-thread deadlock, complemented by MetricKit for OS-delivered crash and hang diagnostics. Android pairs an in-process C signal handler with `ApplicationExitInfo` post-mortems.

## License

MIT
