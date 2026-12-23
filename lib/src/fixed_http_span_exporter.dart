import 'dart:typed_data';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:http/http.dart' as http;

import 'scout_http_client.dart';

/// OTLP HTTP span exporter with a persistent keep-alive connection.
///
/// Replaces the upstream `OtlpHttpSpanExporter`, which posts every batch
/// through the top-level `http.post` — a new TCP + TLS handshake per
/// export. This exporter holds one client for the exporter's lifetime,
/// so the handshake happens once per app session instead of per beacon.
///
/// Delivery is at-most-once by default (`maxRetries: 0`): retrying an
/// ambiguous failure (a timeout whose request the collector may already
/// have ingested) delivers duplicate spans with identical span IDs.
///
/// [onExported] is told which spans each accepted (2xx) upload carried.
class FixedHttpSpanExporter implements SpanExporter {
  final String _endpoint;
  final Map<String, String> _headers;
  final Duration _timeout;
  final int _maxRetries;
  final http.Client _client;
  final void Function(List<Span> spans)? _onExported;
  bool _isShutdown = false;

  FixedHttpSpanExporter({
    required String endpoint,
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 10),
    int maxRetries = 0,
    Duration idleTimeout = const Duration(seconds: 65),
    http.Client? client,
    void Function(List<Span> spans)? onExported,
  }) : _onExported = onExported,
       _endpoint =
           endpoint.endsWith('/v1/traces')
               ? endpoint
               : '${endpoint.endsWith('/') ? endpoint.substring(0, endpoint.length - 1) : endpoint}/v1/traces',
       _headers = headers ?? {},
       _timeout = timeout,
       _maxRetries = maxRetries,
       _client = client ?? buildScoutHttpClient(idleTimeout: idleTimeout);

  @override
  Future<void> export(List<Span> spans) => exportWithOutcome(spans);

  /// [export], returning why the upload failed (after the retries), or null
  /// when it was accepted or there was nothing to send. Failures are still
  /// never thrown; the outcome is for the debug log.
  Future<String?> exportWithOutcome(List<Span> spans) async {
    if (_isShutdown || spans.isEmpty) return null;

    String? failure;
    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      failure = await _tryExport(spans);
      if (failure == null) {
        try {
          _onExported?.call(spans);
        } catch (_) {}
        return null;
      }
      if (attempt >= _maxRetries) break;
    }
    return failure;
  }

  /// Null when the collector accepted the batch, else why not.
  Future<String?> _tryExport(List<Span> spans) async {
    try {
      final request = OtlpSpanTransformer.transformSpans(spans);
      final headers = Map<String, String>.from(_headers);
      headers['Content-Type'] = 'application/x-protobuf';
      final Uint8List bodyBytes = request.writeToBuffer();

      final response = await _client
          .post(Uri.parse(_endpoint), headers: headers, body: bodyBytes)
          .timeout(_timeout);
      final code = response.statusCode;
      return code >= 200 && code < 300 ? null : 'HTTP $code';
    } catch (e) {
      return e.runtimeType.toString();
    }
  }

  @override
  Future<void> forceFlush() async {}

  @override
  Future<void> shutdown() async {
    _isShutdown = true;
    _client.close();
  }
}
