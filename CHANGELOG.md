## Unreleased

### Fixed
- **Android ANR watchdog no longer risks aborting the app.** It read every
  thread's stack with `Thread.getAllStackTraces()`, which makes ART suspend
  all threads; if one didn't suspend in time, ART aborted the process
  ("Thread suspension timed out"). The watchdog now reads only the main
  thread's stack. `anr.main_thread_stack` is unchanged; `anr.threads_json`
  holds just the main thread, and `anr.thread_count` is no longer sent. Full all-thread
  ANR dumps still come from `ApplicationExitInfo` (Android 11+), in
  `crash.tombstone`. This is the plugin's own watchdog, used when the app
  doesn't delegate to `io.base14:scout-android`. Most apps delegate, and get
  the same fix only once the scout-android pin in `android/build.gradle` is
  moved to a release that contains it (scout-kotlin-multiplatform#7, not
  released yet).
- **Android ANR watchdog no longer reports a pause of the whole app as an
  ANR.** It measured how long its ping went unanswered by the clock, so time
  in which nothing in the process ran (a debugger pause, Android's
  cached-apps freezer, an overloaded device) counted as a main-thread hang,
  and a healthy app reported an ANR as soon as it resumed. When a watchdog
  sleep overshoots by more than a second, the main thread now gets a second
  to answer before it is judged. A main thread still stuck after that is
  reported, with that first pause left out of how long it was stuck.
  `anr.duration` is still how long the main thread had been stuck when the
  ANR was detected (about the threshold), not the hang's full length as
  scout-android and scout-react report it.
- **One malformed Android exit record no longer stops crash reporting.**
  A record whose fields had unexpected types made the exit-info filters
  throw, which failed the whole start-up crash check (no `app_crash`, no
  `native_crash`, no new marker). Such a record is now dropped on its own;
  the other exit records, the in-process reports and the unclean-exit check
  still go out.
- **Crash times from the Dart crash marker are sent in UTC.**
  `crash.timestamp` and `crash.started_at` on `app_crash` were local times
  without a zone (`2026-12-17T18:30:00.000`), which read as UTC downstream
  and moved the crash by the device's UTC offset. They now end in `Z`.
  The Android JVM crash report's `crash.timestamp` had the same problem
  (local time with a `Z`) and is now UTC too.
- **A native crash is no longer also counted as an unclean exit.** When the
  previous session died in the foreground, an `app_crash` was sent for it
  even when a native crash, exit record or MetricKit report of the same
  death was sent too, so the crash counted twice. The crash reports are now
  read first, and the `app_crash` is skipped when one of them is from the
  time that session started on. An exit with no report (an OOM or watchdog
  kill the OS didn't record) still sends `app_crash`.
- **The Android watchdog's `anr.threads_json` marks a cut stack.** A stack
  longer than 64 frames now ends with a `"..."` entry, as scout-android's
  does.
- **The crash marker can no longer be corrupted or brought back.** Screen
  changes, lifecycle changes and the start-up crash check each rewrote
  `session_marker.json` without waiting for one another, so overlapping
  writes could leave a file that no longer parsed (the unclean exit was
  then lost), or put back a marker the check had just removed (a later
  `app_crash` then carried an old session's start time). The marker is now
  written one update at a time, to a temporary file renamed over it. The
  previous process's marker and breadcrumbs are read before anything of
  this process is written: a screen change, pause or breadcrumb that comes
  first is held and written with this session's marker. Before, it could
  overwrite the crashed session's last screen or breadcrumbs, or mark it
  paused, which hid the crash.
- **Crash reports are kept until their upload succeeds** (when the plugin
  exports itself, not when it delegates to scout-android / scout-ios). The
  next launch deleted a crash file, moved past an exit record and removed
  the marker as soon as it emitted their spans, which go out on the 30 s
  export schedule, so a launch that died first lost them. Each report is
  now saved with the attributes it is sent with (session, breadcrumbs,
  screen) before its source is deleted, and removed once the upload
  carrying it succeeds; a later launch sends it again unchanged. The
  upload is started right after the start-up crash check instead of at
  the next export tick. A report not sent (sampled out, dropped by
  `beforeSend`) is not kept; one still unconfirmed after 10 launches is
  given up.
  - `crash.report_id` is the same on every send. Exit records and
    `app_crash` get one too (new, additive): made from the installation,
    the process and when it died, or the session.
  - `native_crash` from the crashed process carries that process's last
    screen as `screen.name`; `app_crash` carries it as `screen.name` too,
    next to `crash.last_screen`.
  - The Android JVM crash report now carries `crash.pid`.
- **Android 11+: one `native_crash` per crash.** A JVM or native crash was
  sent twice, as the in-process report and as the OS exit record
  (`jvm_exception` + `jvm_crash`, `native_signal` + `native_crash`). An exit
  record of the same process dated within a minute of an in-process report
  is now folded into that report, which keeps its stack and id and gains
  the record's `crash.tombstone`, `crash.importance`, `crash.exit_status`,
  memory figures and `crash.death_timestamp_ms`.
- **`app_crash` `crash.timestamp` is closer to the time of death.** It was
  the session's last lifecycle change, which could be minutes before the
  process died. While the app is in the foreground the marker now records
  every 30 s that the process is alive (and on every screen change), and
  `crash.timestamp` is the latest of those, the last lifecycle change and
  the last breadcrumb. It is still the last moment the process was known
  to be alive, so the death came at or up to about 30 s after it.
- **Breadcrumb times are UTC** (`"time": "…Z"`). They were local time
  without a zone.
- **`session.start_time` always has millisecond precision.** A new
  session's had microseconds, a resumed one's milliseconds.
- **Android `crash.app_*_since_last_crash` counters reset after a crash.**
  They were never reset. A launch that finds a crash report from the
  previous process now starts them again.
- **Android NDK crash times have milliseconds.** The native signal handler
  read the clock with `time()`, so `crash.timestamp` on `native_signal`
  reports was always `…:SS.000Z`. It now reads `clock_gettime`
  (async-signal-safe); the format is unchanged.
- **`debugLogging`: a failed span upload is logged as failed.** The span
  exporter never throws on a failed upload, so `[scout] export batch: …`
  said `ok` for a refused or unreachable one. It now logs
  `FAILED (HTTP 503)` / `FAILED (ClientException)`. Export and retry
  behaviour are unchanged.
- **The plugin's Gradle buildscript declares AGP 8.2.2** instead of 8.1.0,
  which the pinned Kotlin Gradle plugin (2.3.21) rejects. Host apps use
  their own AGP; nothing else changes.
- **Android `compileSdk` 36.** The `*_plus` dependencies need it, and AGP 9
  failed `checkReleaseAarMetadata` with 35. The AAR still asks nothing of
  the app's `compileSdk` (`minCompileSdk=1`); `minSdk` is unchanged.

## 0.5.0

### Added
- **Runtime RUM kill switch: `enabled` / `ScoutFlutter.setEnabled()` /
  `ScoutFlutter.isEnabled`.** `ScoutFlutterConfig.enabled` (default `true`)
  sets the state for this launch, and `setEnabled(bool)` flips it in the same
  process, for example from your app's own work-hours schedule. Unlike
  `setUserSampling(false)`, which only applies at the next session and still
  sends logs and metrics, this stops everything at once.
  - While disabled nothing leaves the device and nothing is buffered: no
    spans, logs, metrics or crash reports, errors included (it overrides
    `alwaysCaptureErrors`). No OTLP request is made.
  - No session is created, resumed, extended or counted. A launch that starts
    disabled (say, a WorkManager wake-up at night) leaves the persisted
    session untouched and emits no lifecycle or startup telemetry.
    `sessionId` is `null` while disabled.
  - Disabling flushes what was already recorded (best effort), then ends the
    session. Enabling always starts a new session, sampled like any new one.
  - Crashes, ANRs and native crashes while disabled are never reported, not
    even on a later launch. A crash from an earlier enabled run is kept until
    the next enabled point and reported then.
  - Not persisted. A `setEnabled` call before `initialize` wins over the
    config. Calling it with the current state does nothing. `setUser`,
    `setUserSampling` and attribute calls made while disabled are kept.
  - The value is passed to the native engine at init and `setEnabled` is
    forwarded to it. In hybrid apps, Flutter forwards to the native owner and
    follows its session.
  - With `debugLogging`, the state is logged at init and on every transition
    (`[scout] enabled=false (init)`).
  - Needs scout-android / scout-ios with the native `enabled` API. Merge only
    after they are published.
- Follow-ups, not in this release: the WebView bridge does not pass the state
  to pages, and in multi-process Android apps each process takes its own
  `enabled` from its own config (no cross-process propagation).

## 0.4.0

### Added
- **User-based sampling: `userSampling` / `ScoutFlutter.setUserSampling()`.**
  Previously every session was sampled independently, so one user ended up
  with some sessions kept and others dropped. Your app can now decide per
  user, typically from its own remote config: `true` keeps all of that user's
  sessions, `false` drops their spans, and `null` (the default) keeps today's
  roll at `sessionSampleRate`.
  - The value is decided once per session, applies from the next session
    start, and is persisted.
  - A "no" user still sends logs and metrics, and error-class spans still
    pass while `alwaysCaptureErrors` is on.
  - `clearUser()` resets the value. While user sampling is in play,
    `clearUser()` and `setUser()` with a different id start a new session.
  - Spans and logs carry `session.sampling_source` (`user` | `fallback`).
    `ScoutFlutter.sessionSamplingDecision` exposes the current decision.
- **Hybrid apps forward user sampling and identity to the native owner.** In
  delegated mode, `setUserSampling`, `setUser` and `clearUser` reach the
  native engine, which owns the session and decides. Flutter then follows the
  engine's new decision. As a side effect, native spans now carry the Flutter
  layer's `user.id`.
- **WebView pages follow the host's sampling decision.**
  `ScoutWebViewBridge.injectShim` passes `sampled` and `samplingSource` to the
  page, so a user-"no" session also stops the page's spans in session-only
  mode (requires scout-react ≥ 0.1.22 on the page). The shim re-binds when the
  decision changes, not only when the session id does.

### Changed
- **Native pins: scout-android 0.1.12 and scout-ios 0.1.12,** which add the
  user-sampling API.

### Fixed
- **Logs emitted right after `initialize` are no longer dropped.**
  `initialize()` returns before the bootstrap has built the logging
  pipeline, and `isInitialized` turned true before the logger existed, so
  an app's first log lines were silently lost. They are now buffered (up to
  500) and exported once logging is ready.
- **A user set right after `initialize` now reaches the native owner.** In
  delegated mode, `setUser` called before the native bootstrap settled (the
  usual way to restore the signed-in user at launch) stayed in the Dart
  layer, so a later `clearUser()` did not start a new session. The identity,
  and a runtime `null` user-sampling value, are now forwarded once delegation
  is established.

## 0.3.3

### Fixed
- **Flutter telemetry is no longer sampled twice when the native engine
  exports it.** The Dart side rolled its own per-session decision and the
  native engine applied its own on top, so Flutter spans in a delegating app
  were kept at roughly `sessionSampleRate²` (0.01% at the default 1%) and
  Flutter logs and metrics landed in different sessions than native
  telemetry. The plugin now adopts the native engine's sampling decision, so
  Flutter and native telemetry share one decision per session at the
  configured rate.
- **`ScoutFlutter.sessionId` and `anonymousId` on iOS now return the ids the
  native engine exports.** The iOS plugin looked up the wrong keys in the
  engine's session context and always fell back to the Dart-side ids.

## 0.3.2

### Security
- **Android no longer ships the vulnerable OkHttp 4.12.0.** The native engine is
  now `io.base14:scout-android:0.1.11`, which pins OkHttp to 4.12.1 through
  `okhttp-bom`. Version 0.1.10 pulled in 4.12.0 through `ktor-client-okhttp`, so every
  app using the plugin shipped it on Android. Dart-side HTTP capture uses
  `dart:io` and was never affected.

## 0.3.1

### Added
- **Cellular generation on every span: `network.connection.subtype`.** `4g` / `5g`
  granularity that `network.connection.type` could never carry — it only names the
  transport. Values follow the OpenTelemetry vocabulary (`nr`, `nrnsa`, `lte_ca`,
  `lte`, `hspap`, `umts`, `edge`, …) and are emitted only while the active
  transport is cellular. Android reads `TelephonyCallback.DisplayInfoListener`
  (API 31+, no permission, distinguishes 5G NSA from its LTE anchor) and falls
  back to `TelephonyManager.getDataNetworkType()` only when the host app already
  holds `READ_PHONE_STATE`; the plugin declares no permissions. iOS reads
  `CTTelephonyNetworkInfo.serviceCurrentRadioAccessTechnology`. When the native
  engine is delegating, the attribute comes from it per span instead, so the value
  is never a stale Dart-side snapshot — including on spans relayed from a WebView.

### Changed
- **`network.connection.type` reports `cellular` instead of `mobile`.** The value
  came straight from `connectivity_plus`' enum name, which disagreed with the RUM
  semantics spec and with what scout-android and scout-ios emit for the same
  transport, so dashboards had to match both spellings. Other transports
  (`wifi`, `ethernet`, `none`, `vpn`, `bluetooth`) are unchanged.

## 0.3.0

### Changed
- **Cold start is now anchored at the OS process start.** `app_startup`
  (`app_startup.type: cold`) used to measure from `ScoutFlutter.initialize()` to
  the first post-frame callback the SDK registered *after* its async bootstrap —
  a few hundred milliseconds that excluded engine boot, Dart VM start and the
  splash, and could even land on a later frame. It now measures from the process
  start reported by the platform (Android `Process.getStartElapsedRealtime`,
  API 24+; iOS `kp_proc.p_starttime`) to the app's real first rendered frame,
  armed before `runApp()`. Values will rise to match what Play Console and
  Xcode Organizer report — re-baseline any alert on this attribute. Call
  `ScoutFlutter.initialize()` before `runApp()`.
- Where the process start is unavailable (web/desktop, Android < 24, iOS
  prewarmed launches, channel errors) or implausible (> 60 s, e.g. a process the
  OS pre-started for a push), the SDK falls back to the previous
  `initialize()` → first frame measurement. Debug hot restart reuses an old
  process, so debug values can look inflated.

### Added
- `app_startup.anchor` on cold-start spans: `process_start` or `sdk_init`, so
  dashboards can tell the two measurements apart while older builds are still in
  the field.
- `app_startup.duration_ms` (integer milliseconds) on cold and warm spans, next
  to the existing `app_startup.duration` (seconds) — the same pairing as
  `anr.duration_ms`. Backends read the `_ms` key with a seconds fallback.
- `getProcessStartTimeMillis` platform-channel method (Android, iOS).

### Fixed
- **iOS did not compile against scout-kotlin-multiplatform `ios-0.1.10`.**
  `ScoutFlutterPlugin.swift` passed `maxOfflineStorageMb:` before
  `enableMemoryMetrics:`, but `Scout.startBridge` declares it second to last;
  Swift rejects out-of-order labelled arguments
  (`Argument 'enableMemoryMetrics' must precede argument 'maxOfflineStorageMb'`).
  Present since the forwarding was added in 0.2.1, so 0.2.1 and 0.2.2 fail the
  same way on any Xcode. The argument now matches the declaration.
- **The WebView bridge bound pages to a session id the backend never sees.**
  `ScoutWebViewBridge.injectShim` handed the page the Dart `SessionManager`
  ids, but since 0.2.0 the native engine is the exporter on Android/iOS and
  stamps its own `session.id` / `user.anonymous_id` on every span — including
  the Dart-emitted ones — so in `sessionOnly` (and mirror) mode the page's
  spans and the host's spans carried different session ids and could not be
  joined. `relay` was unaffected because the host re-emits. The shim now asks
  the engine for the ids it stamps (new `getSessionIdentity` platform-channel
  method on both plugins), and `ScoutFlutter.sessionId` / `anonymousId` return
  the same ids when the engine is running; they are re-read at init, on app
  resume and on every shim inject. `ScoutFlutter.refreshSessionIdentity()`
  re-reads them on demand. Both getters are now `null` until the asynchronous
  bootstrap has settled which side exports — previously they handed out the
  Dart id during that window, which is how a host context captured right
  after `initialize()` ended up with an id the backend never sees.
- The integration guide said `app_startup.duration` was in milliseconds. It has
  always been seconds.

## 0.2.2

### Added
- **`flutter_inappwebview` support in the WebView bridge.** The injected shim
  posted only through `window.<channel>.postMessage`, which is `webview_flutter`'s
  channel shape. `flutter_inappwebview` routes JS→Dart through
  `window.flutter_inappwebview.callHandler(...)` instead, so the bridge silently
  delivered nothing on that plugin despite the docs claiming it "works the same
  way". The shim now detects either transport at runtime, and in relay mode waits
  for one to exist before binding — so the page is never told to stop exporting
  while it has nowhere to send.
- **`ScoutWebViewMode`** selects who delivers the embedded page's spans:
  - `sessionOnly` — the page adopts the native session and keeps exporting to the
    collector itself. One copy of every signal, and the page's logs, metrics and
    web vitals survive (the relay carries spans only). Recommended whenever the
    WebView can reach the collector.
  - `relay` (default, unchanged behaviour) — the page hands its spans to the
    native SDK. Requires `@base14/scout-react` 0.1.16+; older versions ignore the
    relay flag and export the span themselves *as well*, landing it in the backend
    twice.

### Fixed
- **Re-injecting the shim after a session rotation now re-syncs.** The sentinel
  was a bare boolean, so the first inject latched it and every later inject
  returned early — a page that outlived a native session rotation stayed pinned to
  the stale session id for the rest of its life. The sentinel now stores the
  session id it bound to, making re-injection idempotent per session rather than
  per page. `injectShim` is now cheap to call on app resume as well as page load.
- **The page's own event timestamp is no longer discarded.** Bridged spans are
  stamped when the message crosses the channel (the tracer offers no way to
  backdate a span), so the page's `timestamp_ms` is now carried through as
  `webview.timestamp_ms`. The gap between the two is bridge latency — milliseconds
  normally, seconds when a backgrounded WebView is throttled.
- **Corrected the bridge documentation.** It claimed `@base14/scout-react` v0.2.0+
  was required; no such version exists — `setWebViewBridge` has shipped since
  0.1.6. It also claimed the page "stops POSTing to its own OTLP endpoint" once
  bridged, which was never true: the page exported *and* forwarded, duplicating
  every bridged span. That is now accurate for `relay` mode against scout-react
  0.1.16+, and the tradeoffs of each mode are documented.

### Added — tests
- First test coverage for the WebView bridge (15 tests): shim shape per mode,
  transport detection for both WebView plugins, session-keyed re-injection, and
  malformed-payload resilience on the inbound channel.

## 0.2.1

### Fixed
- **`maxOfflineStorageMb` is now forwarded to the native SDK.** In hybrid/delegating
  mode the native engine owns the offline buffer, but the Flutter config value was
  never sent across the bridge, so a custom cap silently fell back to the native
  default (5 MB). It is now forwarded on both Android and iOS, matching the newly
  enforced FIFO eviction in the native SDKs.

### Changed
- Native SDK dependencies bumped to the latest published releases:
  `io.base14:scout-android:0.1.8` (Maven Central) on Android and the
  `scout-kotlin-multiplatform` Swift Package at `ios-0.1.10` on iOS. These ship
  engine-owned MetricKit diagnostics and enforced `maxOfflineStorageMb` (FIFO
  eviction of the offline buffer).

## 0.2.0

### Added — hybrid (native + Flutter) support via native delegation
- **`scout_flutter` can now delegate to the native Scout SDK** in an add-to-app
  hybrid — a native Android (Kotlin) or iOS (Swift) app that embeds Flutter.
  The Flutter SDK forwards its spans, logs, metrics, and breadcrumbs to the
  native side, which becomes the **single exporter**. Native and Flutter
  telemetry then share **one `session.id`**, appearing as two instrumentation
  scopes (`base14.scout.android` / `base14.scout.ios` + `base14.scout.flutter`)
  under one service. Session unification works both same-process and (on
  Android) in a separate `:flutter` process.
- **iOS crash / app-hang are delegated to the native engine** (`Scout.startBridge`),
  giving a hybrid iOS app native crash + ANR capture alongside Flutter instrumentation.
- Flutter configuration is forwarded to the native side through the bridge:
  batch/export settings (`exportIntervalSeconds`, `maxExportBatchSize`,
  `maxQueueSize`, `maxRetries`, `metricExportIntervalSeconds`),
  `firstPartyHosts`, `debugLogging`, and the `scout.flutter.version` resource
  attribute.

### Fixed
- **No duplicate crash reports in hybrid mode.** When delegating, `scout_flutter`
  now drains and discards its own crash files instead of exporting them — the
  native SDK owns crash reporting in bridge mode, so a crash is reported once.

### Changed
- Native SDK dependencies are pinned to published releases:
  `io.base14:scout-android:0.1.7` (Maven Central) on Android and the
  `scout-kotlin-multiplatform` Swift Package at `ios-0.1.9` on iOS.
  `mavenLocal()` and local-path references were removed.

### Note — effect on pure-Flutter apps
- The native delegation engine now initializes alongside the Flutter SDK on both
  platforms. In a **pure-Flutter** app this is additive: full Flutter telemetry
  is unchanged, and you additionally get native-level crash capture and
  CPU/memory vitals under a native scope (`base14.scout.android` /
  `base14.scout.ios`) next to `base14.scout.flutter`.

## 0.1.24

### Fixed
- **Android 16 KB page-size compliance.** `libscout_crash_handler.so` was linked with 4 KB ELF segment alignment, which fails to load on Android 15+ devices booted with 16 KB memory pages and blocks Google Play's 16 KB requirement. The NDK library is now linked with `-Wl,-z,max-page-size=16384` explicitly — the plugin is compiled by each consuming app with whatever NDK that app pins, so the flag cannot be left to NDK r27+ defaults. Verified: LOAD segment alignment is now `0x4000` on both `arm64-v8a` and `x86_64`.

## 0.1.23

### Changed — minimal-telemetry defaults
- **`enableMemoryMetrics` and `enableCpuMetrics` now default to `false`.** With `enableFrameMetrics` already off, the SDK ships **no metrics by default** — vitals gauges are opt-in per app.
- **Offline buffering is now fully disabled by default**: `offlineBufferEnabled: false` and `offlineMaxTraceItems` / `offlineMaxMetricItems` / `offlineMaxLogItems` all `0`. Nothing is stored on disk; a failed export is dropped (strict at-most-once). Set `offlineBufferEnabled: true` plus per-signal caps to restore the old durability behavior.

### Added — unified batch/export config (applies to spans, metrics, AND logs)
- `exportIntervalSeconds` (default 30, min 1) — one export cadence for all three signals. Spans previously batched on a hardcoded 5 s schedule; metrics on 60 s; logs not at all.
- `maxExportBatchSize` (default 512, min 1) — max items per export batch.
- `maxQueueSize` (default 2048, min 1) — max items buffered awaiting export; overflow is dropped.
- `maxRetries` (default 0, min 0) — delivery attempts after failure, now applied to the span, metric, **and log** exporters. Logs previously retried up to 3× on ambiguous failures and could be delivered twice; they are now at-most-once like spans.
- `metricExportIntervalSeconds` is now a nullable **metrics-specific override** — unset (default) means metrics follow `exportIntervalSeconds`.

### Fixed — connection reuse (egress cost)
- **Every export previously opened a fresh TCP + TLS connection.** All three exporters posted via `package:http`'s top-level `http.post`, which creates and closes a new client per call — so every beacon paid a full TLS handshake and the server re-sent its ~4–5 KB certificate chain each time (observed in production as ~5 KB of response-side egress per request and an ALB new-connections-dominated LCU bill). Each exporter now holds one keep-alive client for its lifetime, with the idle timeout sized to outlive the export interval — one handshake per app session per signal instead of one per beacon. The span exporter is now Scout's own `FixedHttpSpanExporter` (the upstream `OtlpHttpSpanExporter` cannot reuse connections), keeping at-most-once delivery.

### Added — log batching
- Logs are now batched like spans and metrics via a new internal batcher: buffered up to `maxQueueSize`, flushed every `exportIntervalSeconds` or as soon as `maxExportBatchSize` records accumulate, and force-flushed when the app is backgrounded. Previously **every log entry was its own HTTP POST**.

### Fixed
- The InstrumentationScope version on every span/metric/log now matches the package version (it had been stuck at `0.1.5` since that release, making SDK-version adoption invisible to backends). A guard test fails CI if `scope.dart` and `pubspec.yaml` ever drift again.

## 0.1.22

### Fixed
- **Duplicate spans (same span ID) eliminated.** The upstream OTLP HTTP span exporter retried failed batches up to 3 times, including on ambiguous outcomes (response timeout, connection reset, 429/503) where the collector had often already ingested the batch — so identical spans were delivered again and the backend stored 2–4 copies with the same span ID. Span export is now single-attempt (`maxRetries: 0`, at-most-once): a batch that fails transiently is dropped instead of risking duplicates.
- **Session sampling no longer leaks startup telemetry.** The `SessionManager` was created *after* the long-task detector, frame metrics, cold-start measurement, and the tracer — and every sampling gate defaulted open (`?? true`) while it was null, so everything emitted during that window (`long_task` spans from startup jank especially) bypassed `sessionSampleRate` entirely. The session manager is now constructed and hydrated before the tracer and all detectors, and every gate fails closed: no session decision means drop, never leak. Error-class spans and error-level logs still bypass via `alwaysCaptureErrors`, even before the session exists, so crashes during initialization are never lost.
- Sampling is now enforced through a single `ScoutSampleGate` shared by every span, metric, and log emit path (previously six scattered inline checks), so the per-session decision uniformly covers all three signals.
- **Android exit-info crash reports were re-emitted on every launch.** `ApplicationExitInfo` history (up to 16 records, retained by the OS for days) is not consumed on read, and no drain watermark was persisted — so every app start re-reported the same historical deaths as fresh `native_crash` spans, inflating crash counts multiplicatively. The SDK now persists the highest drained `crash_death_timestamp_ms` and emits each exit record exactly once.
- **Benign Android exits were reported as crashes.** Every `ApplicationExitInfo` reason shipped as a `native_crash` span — including `user_requested` (user swiped the app from recents or closed the ANR dialog), `user_stopped` (Force Stop), and `exit_self` (normal `exit()`). Only crash-class reasons (`anr`, `jvm_crash`, `native_crash`, `low_memory`) are emitted now. Note: `jvm_crash` exit-info spans inherently carry no stack trace (the OS retains traces only for ANR/native-crash exits) — the full stack for the same death arrives on the companion `jvm_exception` span from the in-process handler.
- **Android ANR detection was phase-dependent and missed most hangs barely over the threshold.** The watchdog posted a main-thread ping and then slept for the full threshold before checking, so a hang was only detected if the ping happened to land inside it — a 6 s hang against the default 5 s threshold was missed ~80 % of the time (the OS would show its ANR dialog while Scout recorded nothing). The watchdog now polls every 100 ms and measures how long the ping has been unanswered, detecting any hang ≥ threshold + ~0.6 s deterministically. Single-fire per hang and re-arm-on-recovery semantics are preserved; the callback still runs on the watchdog thread mid-hang so the live thread dump captures the wedged main-thread stack. Covered by new JVM unit tests (`AnrWatchdogTest`) via an injectable ping poster. iOS is unaffected — its `AppHangWatchdog` already polled at fine granularity.
- **Infinite log loop when `debugLogging` and `capturePrintStatements` were both enabled.** The print-capture hook re-ingested the SDK's own `[scout]` diagnostic lines, each captured log printed another `[scout] log [...]` line, and the cycle looped forever — flooding the console and the log exporter. SDK-prefixed messages are now excluded from print capture.

### Changed
- **Metric export interval: 1 s → 60 s default** (`metricExportIntervalSeconds`, min 1). The SDK previously inherited flutterrific's 1-second `PeriodicExportingMetricReader` — with cumulative temporality every metric stream (one per screen visited, per instrument) re-exported every second for the life of the process, which multiplied fleet-wide into billions of points/day. One export per minute cuts that 60×.
- **Native vitals poll: 500 ms → 60 s default** (`vitalsCollectionIntervalSeconds`, min 1). Memory/CPU gauges are last-value; polling faster than the export interval produced values that were never exported, at the cost of 4 platform-channel calls/second.
- **`flutter.frame.build_time` and `flutter.frame.raster_time` are now opt-in** (`enableFrameMetrics`, default `false`). They record on every rendered frame with one stream per screen — by far the highest-volume metrics the SDK produced. When frame metrics are disabled, the upstream flutterrific `flutter.frame.duration` (also recorded per frame) is dropped at the exporter as well. Frozen-frame detection (the `frozen_frame` span) is unaffected and stays on.
- **`flutter.lifecycle.state_change` is no longer exported.** It is emitted by the underlying flutterrific layer (not Scout), is fully redundant with the `app_paused`/`app_resumed` spans, and its cumulative streams re-exported on every batch forever. `FixedHttpMetricExporter` now drops it before the payload leaves the device.

### Added
- `enableMemoryMetrics` / `enableCpuMetrics` config switches (default `true`) — disable either gauge individually; when disabled the corresponding native platform-channel poll is skipped entirely.

## 0.1.21

### Changed
- Upgraded `battery_plus` (^6 → ^7), `connectivity_plus` (^6 → ^7), and `device_info_plus` (^11 → ^12) to their latest majors. No API or behaviour change in Scout — the captured resource attributes (`device.battery.*`, `device.model.*`, `device.manufacturer`, `network.connection.type`, etc.) are identical, and `device_info_plus` 12's only removal (`AndroidDeviceInfo.serialNumber`) is unused. **Consuming apps must build with Android Gradle Plugin ≥ 8.12.1, Gradle ≥ 8.13, and Kotlin 2.2.0** — the minimum Android toolchain these plugin majors require. No change to Scout's minimum Flutter (3.29) / Dart (3.7) or Android `minSdk` (21).

## 0.1.20

### Features
- Live ANR thread dump on the `anr` span — `anr.main_thread_stack` (the blocked main-thread stack), `anr.threads_json`, and `anr.thread_count`. Android captures every managed thread (name, state, priority, daemon, frames) via `Thread.getAllStackTraces()` from the watchdog thread while the main thread is wedged; iOS captures the hung main thread's backtrace by suspending its Mach thread, reading the registers, walking the frame-pointer chain, and symbolicating via `dladdr`. Each thread-dump JSON is capped at 32 KB. Lets a backend show exactly what the main thread was blocked on at the moment a freeze was detected — without waiting for the process to die.
- Breadcrumbs now ride the live `anr` span (`breadcrumbs` attribute, the last 20 recorded actions), matching `error` and `native_crash` spans, so an ANR shows the tap/navigation/lifecycle trail leading into the freeze. Intentionally not attached to the high-frequency `ui_hang`/`long_task` spans to keep their payload small.
- `device.orientation` resource attribute (`portrait` / `landscape`) on every span, metric, and log. Derived from the platform view's physical size and refreshed on rotation via a metrics observer.
- `device.battery.discharge_rate` resource attribute on Android (instantaneous current draw in microamps from `BatteryManager.BATTERY_PROPERTY_CURRENT_NOW`). Omitted on iOS, which exposes no equivalent.
- `maxTombstoneBytes` config option (default 131072, minimum 4096) controls how many bytes of the native ANR / crash tombstone — the OS all-thread dump with lock-ownership graph drained from `ApplicationExitInfo` — are read and shipped as `crash.tombstone` on the `native_crash` span. Raise it for thread-heavy apps whose tombstones exceed 128 KB; the OS trace is read up to the cap and truncated beyond it.

### Fixed
- Android ANR watchdog now fires once per hang and re-arms only after the main thread recovers, instead of firing on every threshold window. A sustained freeze previously emitted 2–3 duplicate `anr` spans (one per 5 s window), inflating occurrence counts and re-shipping the thread dump; it now emits exactly one, matching the iOS hang watchdog's single-fire behaviour.
- iOS main-thread backtrace capture now reads the main thread's Mach port inside the `startAnrDetection` handler (which method-channel dispatch guarantees runs on the main thread) rather than at plugin construction, which could run on a background thread and leave `anr.main_thread_stack` empty.

## 0.1.19

### Features
- `ScoutFlutter.setSessionAttributes(Map<String, Object>)` adds session-scoped attributes that ride on every subsequent span, metric, and log for the rest of the session. Keys pass through verbatim (no auto-prefix, unlike `setUser` which forces `user.*`). Replaces the previous map; clear with `ScoutFlutter.clearSessionAttributes()`. Use for feature flags, tenant IDs, experiment buckets, build channel — anything the consumer wants correlated across all signals in a session without abusing the `user.*` namespace. Merged into `_commonAttributes` so it also lands on `app_crash` spans drained from a previous session's marker and on every log emission.
- `device.is_jail_broken` resource attribute (`"true"` / `"false"` string) now ships on every span, metric, and log. Sourced at SDK init via a new `isDeviceCompromised` platform-channel call. iOS detection uses filesystem-existence checks for standard jailbreak markers (`/Applications/Cydia.app`, `/Library/MobileSubstrate/MobileSubstrate.dylib`, `/etc/apt`, Sileo, Zebra, sshd, sftp-server, bash), a `DYLD_INSERT_LIBRARIES` env-var check (the standard tweak-injection vector), and a sandbox-escape write probe to `/private/`. Always returns `false` on iOS simulator (compile-time gated via `targetEnvironment(simulator)`). Android detection uses standard root-detection heuristics: `Build.TAGS` "test-keys" probe, common su / Magisk file paths (`/system/bin/su`, `/system/xbin/su`, `/sbin/.magisk`, `/system/app/Superuser.apk`, and 9 more), a `Runtime.exec("/system/xbin/which su")` probe to catch su binaries not at the standard paths, and a `PackageManager.getPackageInfo()` probe across known root-cloaker and superuser apps (Magisk, SuperSU, koush superuser, RootCloak, etc.). Resource attribute means downstream queries can correlate compromise state with any signal — previously this was iOS-only and only appeared as `crash.jailbroken` on `native_crash` spans drained from the native crash reporter. Known limitation: dedicated cloakers (Magisk Hide / DenyList on Android, app-targeted jailbreak tweaks on iOS) can defeat heuristic detection; raw-syscall bypass of function hooks (a stronger anti-anti-detection technique) is intentionally not implemented — telemetry threat model does not require it

## 0.1.18

### Features
- Android NDK native-crash images now carry their ELF GNU build-id as `uuid` in `crash.binary_images_json`, enabling backend symbolication of `.so` frames (the analog of an iOS dSYM UUID). The signal handler stays async-signal-safe (it only captures each image's base + name); the build-id is recovered at report-assembly time on a normal thread by resolving the image name against the app's `nativeLibraryDir` and reading `NT_GNU_BUILD_ID` from the on-disk library (`ElfBuildId`). Images that can't be resolved — system libraries, or libs not extracted to disk — are left without a `uuid` and their frames stay raw. iOS dSYM images already carry a per-image `uuid` (from KSCrash) and are unchanged

## 0.1.17

### Removed
- `simulateCrash` and `simulateAnr` removed from the SDK surface end-to-end: Dart wrapper (`ScoutPlatformChannel`), Android Kotlin method-channel handlers (`ScoutFlutterPlugin.kt`), the `nativeSimulateCrash` JNIEXPORT in `scout_crash_handler.c`, the matching `external fun nativeSimulateCrash()` declaration in `CrashReporter.kt`, and the iOS Swift cases in `ScoutFlutterPlugin.swift`. A production SDK should not ship crash-induction primitives — any host code (or another plugin sharing the binary messenger) could previously invoke `MethodChannel('com.base14.scout_flutter').invokeMethod('simulateCrash')` and kill the user's app, even without importing the now-removed Dart helpers. Test harnesses that need to exercise the crash-capture pipeline should implement their own platform-level null-deref / main-thread-block locally in the example app or test target; the SDK's capture path (KSCrash, JVM uncaught handler, NDK signal handler, MetricKit, ApplicationExitInfo) is unchanged and continues to ingest real crashes the same way

## 0.1.16

### Features
- `session.start_time` added as a span attribute on every emitted span. ISO 8601 UTC string sourced from `SessionManager.sessionStartTime`, which is persisted to `<docs>/scout_session.json` and rehydrated on resume — so the attribute remains consistent across process restarts within the same session, and rotates with `session.id`. On `app_crash` spans (which retain the crashed session's `session.id`), `session.start_time` is set to the crashed session's `startedAt` so the pairing is preserved

## 0.1.15

### Features
- HTTP attribute names migrated to stable OTel semantic conventions on `http.request` spans: `http.method` → `http.request.method`, `http.url` → `url.full`, `http.status_code` → `http.response.status_code`, `http.response_content_length` → `http.response.body.size`. `http.duration_ms` and `http.error` kept as scout extensions (no semconv equivalent). Backends that previously queried the legacy keys must update; coalescing with the old names is not provided
- `app.bundle_id`, `app.version`, `app.build` added as resource attributes on every signal — sourced from `package_info_plus` (iOS `CFBundleIdentifier` / Android `applicationId`, semver version, build number). Supports backend symbolication artifact matching (`(app_identifier, app_version, build_number, platform, arch)` tuple) without parsing the combined `service.version` string
- `dart.build_id` extracted from the Dart VM crash header and stamped on `error` spans when present. Populated only in AOT builds with `--split-debug-info` (debug builds have no build_id and the attribute is omitted). Lets the backend symbolizer match Dart `dart_symbols` artifacts via an indexed column instead of full-text trace parsing

### Build
- Swift Package Manager support — ships `ios/scout_flutter/Package.swift` with KSCrash declared as an SPM dependency (`KSCrashRecording` module). iOS Swift sources moved from `ios/Classes/` to `ios/scout_flutter/Sources/scout_flutter/`. Imports use conditional `#if canImport(KSCrash) … #else import KSCrashRecording #endif` so both CocoaPods and SPM consumers work. The Flutter SPM warning "scout_flutter does not support Swift Package Manager" no longer fires; verified via `flutter build ios` with SPM mode enabled (`flutter config --enable-swift-package-manager`)

## 0.1.14

### Features
- `session.id` now persists across process launches (including crashes). On init, `SessionManager` hydrates `<docs>/scout_session.json` and resumes the prior session if it's within `sessionTimeoutMinutes` of `lastActiveAt` and within `maxSessionDurationMinutes` of `startedAt` — otherwise mints a new session. Matches scout-react's storage-backed semantics. Crash spans (`app_crash`, `native_crash`) and post-relaunch telemetry now land on the same `session.id` as the pre-crash events, so a single "show events for session X" query returns the complete arc. Persisted state is `{v, id, startedAt, lastActiveAt, sampled}`; `sampled` is preserved so resumed sessions don't re-roll the sampling decision. Persistence fires on `start`, `rotateSession`, `onBackground`, and `onForeground` — not on every span, to keep write cost bounded.

## 0.1.13

### Features
- `device.locale` and `device.timezone` added as resource attributes on every span, metric, and log. Locale comes from `Platform.localeName` normalized to BCP-47 (e.g. `en-US`); timezone is the IANA identifier (e.g. `Asia/Kolkata`) sourced from a new `getTimezone` platform-channel method backed by `TimeZone.current.identifier` (iOS) and `TimeZone.getDefault().id` (Android). No permission prompt, no new packages, ships on every signal including `native_crash` and error spans
- `device.type` (`mobile` / `tablet`, derived from logical screen shortest-side) added as a resource attribute on every signal
- `device.name` populated from the real hardware identifier — iOS `utsname.machine` (e.g. `iPhone15,2`) on physical devices, Android `Build.MODEL` (e.g. `Pixel 8a`)
- `os.name` normalized to `iOS` / `Android` (replacing the lowercase `host.os.name`/`os.type` defaults)
- `os.version` now ships as a clean version string (iOS `systemVersion` e.g. `26.3.1`, Android `Build.VERSION.RELEASE` e.g. `14`) — previously the iOS value was the raw `"Version 26.3.1 (Build 23D8133)"` blob
- `os.build` added — iOS `kern.osversion` sysctl (e.g. `23D8133`), Android `Build.DISPLAY`
- `host.arch` now reports the real CPU architecture (`arm64` / `amd64` / `arm32` / `x86`) — iOS via compile-time arch check, Android via `Build.SUPPORTED_ABIS[0]` normalized. Fixes a dartastic-otel default that was setting `host.arch` to the hostname

## 0.1.12

### Fixes
- `service.version` now auto-detected from `PackageInfo` (pubspec `version` field) when `ScoutFlutterConfig.serviceVersion` is not set. Previously defaulted to a hardcoded `1.0.0`, masking the integrator's real app version on every span. Explicitly setting `serviceVersion` still wins. `ScoutFlutterConfig.serviceVersion` is now `String?`
- `AutoNameNavigatorObserver` no longer surfaces `Instance of 'CupertinoPage<dynamic>'` as the screen name for go_router (and any other declarative router whose `Page` subclass relies on the default `Object.toString()`). The observer now falls through to the subtree walk and reports the user-defined page widget's class name

## 0.1.11

### Breaking changes
- User identity is now emitted under the `user.*` namespace instead of `enduser.*`. `setUser(id: 'u1', attributes: {'email': '...', 'phone': '...'})` produces `user.id`, `user.email`, `user.phone`. The auto-attached anonymous identifier is now `user.anonymous_id`. Dashboards / queries that filter on `enduser.*` must move to `user.*`
- `setUser` no longer requires `id` — `setUser(attributes: {'tenant': 'acme'})` is valid. Bare attribute keys are auto-prefixed with `user.`; keys already starting with `user.` pass through unchanged

### Breadcrumbs on crash spans
- iOS `native_crash` spans now carry per-report `breadcrumbs` baked into `KSCrash.userInfo` at crash time, so the trail matches the crashed session — including delayed MetricKit reports and multi-crash drains
- Android `native_crash` spans now also carry breadcrumbs in the backgrounded-then-killed case: when `ApplicationExitInfo` surfaces a crash with no live in-process marker, `_drainCrashReports` consumes the on-disk `breadcrumbs.json` left over from the paused session
- Dart-side `addBreadcrumb` forwards every breadcrumb to the native side via a new `setBreadcrumbs` method channel (no-op on Android)
- `CrashDetector` no longer deletes `breadcrumbs.json` on the `paused` shutdown path

### Android `native_crash` — iOS-parity overhaul
- Existing scout_crash_handler `.so` is now actually exercised: `simulateCrash` routes through a new `nativeSimulateCrash` JNI export that derefs NULL so real signal-handler coverage is testable end-to-end
- C handler bugs fixed: `crash.timestamp` is ISO 8601 (was raw Unix); `crash.kernel_version` reads via `uname()` (was failing /proc/version on newer Android); process uptime computed via `CLOCK_BOOTTIME` (was failing /proc parse under SELinux)
- Android key names aligned to iOS: `crash.abi → crash.cpu_arch`, `crash.registers → crash.registers_json`, `crash.kernel → crash.kernel_version`. Integer `crash.signal_code` (raw `si_code`) plus string `crash.signal_code_name` both emitted
- New attributes on Android `native_crash`: `machine`, `device_model`, `os_name`, `os_version`, `os_build`, `app_uuid` (per-install UUID), `bundle_id`, `bundle_version`, `app_version`, `app_name`, `process_name`, `app_executable`, `executable_path`, `device_app_hash`, `idfv`, `build_type`, `environment`, `build_configuration`, `time_zone`, `system_boot_time_iso`, `app_start_time`, `translated`, `gid`, `signal` (string), `signal_number` (raw signum), `fault_address`, `exception_register`, `thread_count`, `thread_index`, `app_active`, `app_active_time_secs`, `app_background_time_secs`, `app_active_time_since_last_crash_secs`, `app_background_time_since_last_crash_secs`, `app_launches_since_last_crash`, `app_sessions_since_launch`, `app_sessions_since_last_crash`, `memory_free_bytes`, `memory_size_bytes`, `storage_size_bytes`, `storage_free_bytes`, `time_since_boot_secs`, `binary_images_json` (structured /proc/self/maps), `binary_images_count`, `report_id` (per-crash UUID), `report_type`, `report_version`, `parent_proc_name`, `parent_pid`
- Drain context attached at Dart-side drain time: `crash.drain_app_state`, `crash.drain_process_start_time`, `crash.drain_uptime_secs`

## 0.1.10

### Changes
- New `ScoutFlutterConfig.maxSessionDurationMinutes` (default 60, set 0 to disable) — caps total session lifetime; the next read of `sessionId` after the cap elapses rotates the session inline

## 0.1.9

### Changes
- iOS native crash reports now capture full device, OS, memory, app-state, and process context (sysctl-derived parent process, IDFV, boot time, foreground state at drain time)
- Crashed-thread registers expose FAR / ESR / exception registers as flat attrs; full per-thread callstack tree and binary images are no longer truncated
- KSCrash monitors expanded to include `userReported`, `system`, and `applicationState`
- Previous session's breadcrumbs are attached to the `native_crash` span via a `breadcrumbs` attribute
- Crash attribute forwarding switched to a generic `crash_*` → `crash.*` pass-through so new native fields surface without Dart changes
- Dropped Dart-side stack-trace truncation and the `error.was_truncated` flag

## 0.1.8

### Fixes
- Warm start measurement no longer depends on the `onInactive` lifecycle callback; `_measureWarmStart()` starts its own stopwatch on resume

## 0.1.7

### Docs
- README rewritten to focus on capabilities; install/usage instructions moved to the integration guide
- Integration guide updated to install from pub.dev (was git URL)
- pub.dev publisher badge wired to base14.io

## 0.1.6

### Changes
- `sessionSampleRate` default changed from `100.0` to `1.0` (1% of sessions)
- New `alwaysCaptureErrors` flag (default `true`) — errors and crashes (`error`, `native_crash`, `app_crash`, `anr`, `ui_hang`) bypass `sessionSampleRate` and are always exported
- Sampling now enforced at the OpenTelemetry layer via a custom `Sampler`, so it also applies to spans from auto-instrumentation and direct `tracer.startSpan` calls
- New `debugLogging` flag (default `false`) — emits per-event `[scout]` diagnostics via `debugPrint` for init, session rotation, sampling decisions, export batches, and log entries

## 0.1.5

### Features
- iOS: deep crash reports via KSCrash, MetricKit, and ExitInfo
- UI hang detector for main-thread freezes
- FBC and INV vitals
- WebView bridge for capturing telemetry from embedded web content

## 0.1.4

### Changes
- All spans, metrics, and logs are now emitted under a single InstrumentationScope `base14.scout.flutter` (previously varied by signal type)

## 0.1.3

### Fixes
- Crash span now uses the crashed session's ID, not the new session
- Crash timestamp set to last known active time before crash
- Error details (type, message) extracted from breadcrumbs into crash span
- `error.handled` flag distinguishes framework-caught vs uncaught errors
- `last_active_at` persisted on every lifecycle status change for crash timing

## 0.1.2

### Changes
- `setUser` now accepts arbitrary attributes via `Map<String, Object>` instead of only `id` and `email`

## 0.1.1

### Fixes
- Bump CMake version to 3.18.1+ for AGP 8.9.1 compatibility (File API requirement)

## 0.1.0

### Crash Detection & SDK Hardening
- Three-layer crash detection: session marker (OOM/SIGKILL), native exception handlers (JVM/NSException), signal handlers (SIGSEGV, SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGTRAP)
- Native signal handler captures full crash context: stack trace via frame pointer walk, register dump, signal code, pid/tid/uid, memory map, ABI, build fingerprint, kernel version, process uptime
- Breadcrumb persistence to disk — breadcrumbs survive crashes and are included in crash spans
- Early error handler installation catches initialization failures
- SDK crash safety — all telemetry callbacks wrapped in try/catch, telemetry failure never crashes the host app
- Graceful fallback for unsupported CPU architectures in native crash handler
- Android: JVM uncaught exception handler + NDK signal handler via JNI
- iOS: NSException crash reporter

### Network, Sessions, Logging & Offline Queue
- HTTP request auto-tracking via `HttpOverrides` — method, URL, status, duration, response size
- Distributed tracing with W3C `traceparent` header injection for first-party hosts
- Dio interceptor for apps using Dio (`ScoutFlutter.dioInterceptor`)
- Session management with configurable sample rate and inactivity timeout
- Structured logging with OTLP export (debug, info, warning, error levels)
- Optional `debugPrint()` capture as info-level logs
- Offline queue for failed exports with configurable storage cap
- `beforeSend` callback for event filtering and modification
- Ignore URL patterns for network tracking

### Performance Monitoring
- Long task (jank) detection with configurable threshold
- Native ANR detection via platform-specific watchdog threads
- Cold start and warm start measurement
- Frame metrics: build time and raster time histograms
- Frozen frame detection (>700ms)
- Native memory and CPU usage gauges via platform channels
- View session tracking — time spent on each screen
- Screen load time measurement

### Core
- Auto tap detection via global pointer route (zero widget changes required)
- Auto lifecycle tracking (pause, resume, exit)
- Auto error tracking (FlutterError + uncaught errors)
- Optional navigation tracking via `ScoutFlutter.navigatorObserver`
- Device info and battery level collection
- Breadcrumb manager for error context
- Custom event logging via `ScoutFlutter.logEvent()`
- User identity tracking via `ScoutFlutter.setUser()`
- `RumUserActionAnnotation` widget for custom action labels
- OpenTelemetry export via `flutterrific_opentelemetry`
