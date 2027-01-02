import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Pure protocol helpers for the Drive Agent Inbox.
///
/// This file intentionally has no Flutter, Hive, or Google Drive imports so
/// the canonicalisation, parsing, and idempotency rules can be unit tested
/// in isolation. See AGENT_INBOX.md for the full protocol (v2).
///
/// Protocol v2 authorization: write access to the inbox file in the
/// owner's Google Drive is the authorization boundary. A record signature
/// is OPTIONAL — unsigned records are accepted, and a signature, when
/// present, must verify against the pairing key or the record is rejected.
class AgentInboxProtocol {
  static const int version = 2;
  static const String inboxFileName = 'smartwallet_agent_inbox.json';
  static const String snapshotFileName = 'smartwallet_agent_snapshot.json';

  static const Set<String> recordTypes = {
    'debt_credit',
    'transaction',
    'planned_payment',
  };

  /// Deterministic JSON encoding used for signing.
  ///
  /// Rules:
  /// - Object keys are sorted lexicographically, recursively.
  /// - No whitespace is emitted.
  /// - Strings use standard JSON string encoding (jsonEncode).
  /// - Integral numbers are emitted without a decimal point, so a payload
  ///   written by an agent as `5000` and one decoded by Dart as `5000.0`
  ///   canonicalise identically.
  /// - Non-integral numbers use Dart's shortest round-trip representation.
  /// - Lists keep their order.
  static String canonicalJson(Object? value) {
    if (value == null) return 'null';
    if (value is bool) return value ? 'true' : 'false';
    if (value is num) return _canonicalNumber(value);
    if (value is String) return jsonEncode(value);
    if (value is List) {
      return '[${value.map(canonicalJson).join(',')}]';
    }
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      final entries = keys.map(
        (k) => '${jsonEncode(k)}:${canonicalJson(value[k])}',
      );
      return '{${entries.join(',')}}';
    }
    throw FormatException(
      'Value of type ${value.runtimeType} cannot be canonicalised',
    );
  }

  static String _canonicalNumber(num value) {
    if (value is int) return value.toString();
    final d = value.toDouble();
    if (!d.isFinite) {
      throw const FormatException('Non-finite numbers are not allowed');
    }
    if (d == d.truncateToDouble() && d.abs() < 1e15) {
      return d.toInt().toString();
    }
    return d.toString();
  }

  /// The exact string that is HMAC-signed for a record.
  static String signingString({
    required String id,
    required String type,
    required String createdAt,
    required Map<String, dynamic> payload,
  }) {
    return '$id|$type|$createdAt|${canonicalJson(payload)}';
  }

  static String signRecord({
    required String apiKey,
    required String id,
    required String type,
    required String createdAt,
    required Map<String, dynamic> payload,
  }) {
    final mac = Hmac(sha256, utf8.encode(apiKey));
    final digest = mac.convert(
      utf8.encode(
        signingString(
          id: id,
          type: type,
          createdAt: createdAt,
          payload: payload,
        ),
      ),
    );
    return digest.toString();
  }

  /// v2: unsigned records are accepted (Drive write access is the
  /// authorization). A present signature must verify.
  static bool verifyRecord(String apiKey, AgentRecord record) {
    final signature = record.signature;
    if (signature == null) return true;
    final expected = signRecord(
      apiKey: apiKey,
      id: record.id,
      type: record.type,
      createdAt: record.createdAt,
      payload: record.payload,
    );
    return constantTimeEquals(expected, signature.toLowerCase());
  }

  /// SHA-256 hex of the pairing key, stored in the inbox file to identify
  /// the current pairing without the inbox ever containing the key itself.
  /// In v2 the key is a pairing identifier, not a signing secret.
  static String keyHash(String apiKey) {
    return sha256.convert(utf8.encode(apiKey)).toString();
  }

  static bool constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Records that still need applying: drops ids already in [processedIds]
  /// and duplicate ids within the inbox itself (first occurrence wins).
  static List<AgentRecord> unprocessedRecords(
    List<AgentRecord> records,
    Set<String> processedIds,
  ) {
    final seen = <String>{};
    final result = <AgentRecord>[];
    for (final record in records) {
      if (processedIds.contains(record.id)) continue;
      if (!seen.add(record.id)) continue;
      result.add(record);
    }
    return result;
  }
}

/// A single record from the agent inbox (signature optional in v2).
class AgentRecord {
  final String id;
  final String type;
  final String createdAt;
  final Map<String, dynamic> payload;
  final String? signature;

  const AgentRecord({
    required this.id,
    required this.type,
    required this.createdAt,
    required this.payload,
    this.signature,
  });

  /// Parses and validates one raw inbox entry.
  ///
  /// Throws [FormatException] with a human-readable reason when the entry is
  /// malformed; callers keep such entries in the inbox as failed/pending
  /// instead of crashing the whole sync.
  factory AgentRecord.parse(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Record is not a JSON object');
    }
    final map = raw.map((k, v) => MapEntry(k.toString(), v));

    final id = _requiredString(map, 'id');
    final type = _requiredString(map, 'type');
    if (!AgentInboxProtocol.recordTypes.contains(type)) {
      throw FormatException('Unknown record type: $type');
    }
    final createdAt = _requiredString(map, 'createdAt');
    if (DateTime.tryParse(createdAt) == null) {
      throw const FormatException('createdAt is not a valid ISO-8601 date');
    }
    final rawPayload = map['payload'];
    if (rawPayload is! Map) {
      throw const FormatException('payload is missing or not an object');
    }
    final payload = rawPayload.map((k, v) => MapEntry(k.toString(), v));
    // v2: signature is optional. Absent/null/empty means unsigned (accepted
    // on Drive write-access authorization); present must be well-formed.
    final rawSignature = map['signature'];
    String? signature;
    if (rawSignature != null &&
        !(rawSignature is String && rawSignature.trim().isEmpty)) {
      if (rawSignature is! String ||
          !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(rawSignature)) {
        throw const FormatException('signature is not a SHA-256 hex digest');
      }
      signature = rawSignature;
    }

    _validatePayload(type, payload);

    return AgentRecord(
      id: id,
      type: type,
      createdAt: createdAt,
      payload: payload,
      signature: signature,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type,
        'createdAt': createdAt,
        'payload': payload,
        if (signature != null) 'signature': signature,
      };

  static void _validatePayload(String type, Map<String, dynamic> p) {
    switch (type) {
      case 'debt_credit':
        final direction = _requiredString(p, 'direction');
        if (direction != 'lent' && direction != 'borrowed') {
          throw const FormatException(
            'debt_credit.direction must be "lent" or "borrowed"',
          );
        }
        _requiredString(p, 'personName');
        _requiredPositiveAmount(p);
        _requiredDate(p, 'startDate');
        _optionalDate(p, 'dueDate');
        _optionalString(p, 'notes');
        _optionalString(p, 'accountId');
        _optionalString(p, 'categoryId');
        _optionalBool(p, 'affectsAccount');
        final status = _optionalString(p, 'status');
        if (status != null && status != 'active' && status != 'closed') {
          throw const FormatException(
            'debt_credit.status must be "active" or "closed"',
          );
        }
        break;
      case 'transaction':
        final txnType = _requiredString(p, 'type');
        if (!{'income', 'expense', 'transfer'}.contains(txnType)) {
          throw const FormatException(
            'transaction.type must be income, expense, or transfer',
          );
        }
        _requiredPositiveAmount(p);
        _requiredString(p, 'accountId');
        if (txnType == 'transfer') {
          _requiredString(p, 'toAccountId');
        }
        _optionalString(p, 'toAccountId');
        _optionalString(p, 'categoryId');
        _requiredDate(p, 'date');
        _optionalString(p, 'note');
        break;
      case 'planned_payment':
        _requiredString(p, 'name');
        _requiredPositiveAmount(p);
        _requiredDate(p, 'nextDueDate');
        _optionalString(p, 'accountId');
        _optionalString(p, 'categoryId');
        _optionalBool(p, 'isRecurring');
        final period = _optionalString(p, 'period');
        if (period != null &&
            !{'daily', 'weekly', 'monthly', 'yearly'}.contains(period)) {
          throw const FormatException(
            'planned_payment.period must be daily, weekly, monthly, or yearly',
          );
        }
        if (p['isRecurring'] == true && period == null) {
          throw const FormatException(
            'planned_payment.period is required when isRecurring is true',
          );
        }
        _optionalString(p, 'note');
        break;
    }
  }

  static String _requiredString(Map<String, dynamic> map, String field) {
    final value = map[field];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException('$field is required and must be a non-empty string');
    }
    return value;
  }

  static String? _optionalString(Map<String, dynamic> map, String field) {
    final value = map[field];
    if (value == null) return null;
    if (value is! String) {
      throw FormatException('$field must be a string');
    }
    return value;
  }

  static bool? _optionalBool(Map<String, dynamic> map, String field) {
    final value = map[field];
    if (value == null) return null;
    if (value is! bool) {
      throw FormatException('$field must be a boolean');
    }
    return value;
  }

  static double _requiredPositiveAmount(Map<String, dynamic> map) {
    final value = map['amount'];
    if (value is! num || !value.isFinite || value <= 0) {
      throw const FormatException('amount must be a positive number');
    }
    return value.toDouble();
  }

  static DateTime _requiredDate(Map<String, dynamic> map, String field) {
    final value = _requiredString(map, field);
    final parsed = DateTime.tryParse(value);
    if (parsed == null) {
      throw FormatException('$field is not a valid ISO-8601 date');
    }
    return parsed;
  }

  static DateTime? _optionalDate(Map<String, dynamic> map, String field) {
    final value = _optionalString(map, field);
    if (value == null) return null;
    final parsed = DateTime.tryParse(value);
    if (parsed == null) {
      throw FormatException('$field is not a valid ISO-8601 date');
    }
    return parsed;
  }
}
