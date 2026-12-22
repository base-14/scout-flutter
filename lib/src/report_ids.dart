import 'dart:convert';

import 'package:fixnum/fixnum.dart';

/// Report ids made from what identifies a report (the installation, the
/// process and when it died), so a report sent again on a later launch
/// carries the same id and the copies can be told apart from two reports.
///
/// UUID-shaped (version 8, RFC 9562), from two 64-bit FNV-1a hashes: the
/// same scheme as scout-core's `ReportIds`.
String reportIdOf(List<String> parts) {
  final bytes = utf8.encode(parts.join('\u0000'));
  final hi = _fnv1a(bytes, Int64.parseHex('cbf29ce484222325'));
  final lo = _fnv1a(bytes, Int64.parseHex('84222325cbf29ce4'));
  // Version 8 and the RFC 4122 variant, as UUID parsers expect.
  final h = (hi & Int64.parseHex('ffffffffffff0fff')) | Int64.parseHex('8000');
  final l =
      (lo & Int64.parseHex('3fffffffffffffff')) |
      Int64.parseHex('8000000000000000');
  final hex =
      h.toRadixStringUnsigned(16).padLeft(16, '0') +
      l.toRadixStringUnsigned(16).padLeft(16, '0');
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

Int64 _fnv1a(List<int> bytes, Int64 offset) {
  final prime = Int64.parseHex('100000001b3');
  var hash = offset;
  for (final b in bytes) {
    hash = (hash ^ b) * prime;
  }
  return hash;
}
