import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scout_flutter/src/fixed_http_span_exporter.dart';
import 'package:scout_flutter/src/scout_debug_logger.dart';
import 'package:scout_flutter/src/scout_debug_span_exporter.dart';

/// The debug log reports what happened to each upload: the span exporter
/// never throws on a failed one, so it was always logged as ok.
void main() {
  late List<String> printed;
  late DebugPrintCallback originalPrint;

  setUpAll(() async {
    await OTel.initialize(
      serviceName: 'debug-exporter-test',
      endpoint: 'http://localhost:4318',
    );
  });

  tearDownAll(() async {
    // ignore: invalid_use_of_visible_for_testing_member
    await OTel.reset();
  });

  setUp(() {
    printed = [];
    originalPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) printed.add(message);
    };
  });

  tearDown(() => debugPrint = originalPrint);

  Span span() => OTel.tracer().startSpan('s')..end();

  Future<(String, List<List<Span>>)> exportWith(
    MockClientHandler handler,
  ) async {
    final delivered = <List<Span>>[];
    final exporter = ScoutDebugSpanExporter(
      FixedHttpSpanExporter(
        endpoint: 'http://collector.invalid',
        client: MockClient(handler),
        onExported: delivered.add,
      ),
      const ScoutDebugLogger(enabled: true),
    );
    await exporter.export([span(), span()]);
    return (printed.single, delivered);
  }

  test('an accepted upload is logged as ok', () async {
    final (line, delivered) = await exportWith(
      (_) async => http.Response('', 200),
    );
    expect(line, matches(r'export batch: 2 spans \(\d+ms\) ok$'));
    expect(delivered.single.length, 2);
  });

  test('a refused upload is logged as failed, with the status', () async {
    final (line, delivered) = await exportWith(
      (_) async => http.Response('', 503),
    );
    expect(
      line,
      matches(r'export batch: 2 spans \(\d+ms\) FAILED \(HTTP 503\)$'),
    );
    expect(delivered, isEmpty);
  });

  test('an unreachable collector is logged as failed', () async {
    final (line, delivered) = await exportWith(
      (_) async => throw http.ClientException('connection refused'),
    );
    expect(line, contains('FAILED (ClientException)'));
    expect(delivered, isEmpty);
  });

  test('export still never throws on a failure', () async {
    final exporter = FixedHttpSpanExporter(
      endpoint: 'http://collector.invalid',
      client: MockClient((_) async => throw http.ClientException('down')),
    );
    await expectLater(exporter.export([span()]), completes);
    expect(await exporter.exportWithOutcome([span()]), 'ClientException');
    expect(await exporter.exportWithOutcome([]), isNull);
  });
}
