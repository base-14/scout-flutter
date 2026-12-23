import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';

import 'fixed_http_span_exporter.dart';
import 'scout_debug_logger.dart';

class ScoutDebugSpanExporter implements SpanExporter {
  final SpanExporter _inner;
  final ScoutDebugLogger _logger;

  ScoutDebugSpanExporter(this._inner, this._logger);

  @override
  Future<void> export(List<Span> spans) async {
    final sw = Stopwatch()..start();
    try {
      final inner = _inner;
      // FixedHttpSpanExporter never throws on a failed upload; ask it for
      // the outcome so a refused or unreachable upload isn't logged as ok.
      final failure =
          inner is FixedHttpSpanExporter
              ? await inner.exportWithOutcome(spans)
              : await inner.export(spans).then((_) => null);
      _logger.exportBatch(
        spans: spans.length,
        durationMs: sw.elapsedMilliseconds,
        ok: failure == null,
        error: failure,
      );
    } catch (e) {
      _logger.exportBatch(
        spans: spans.length,
        durationMs: sw.elapsedMilliseconds,
        ok: false,
        error: e.toString(),
      );
      rethrow;
    }
  }

  @override
  Future<void> forceFlush() => _inner.forceFlush();

  @override
  Future<void> shutdown() => _inner.shutdown();
}
