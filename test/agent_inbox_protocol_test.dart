import 'package:flutter_test/flutter_test.dart';
import 'package:smart_wallet/services/agent_inbox_protocol.dart';

void main() {
  group('canonicalJson', () {
    test('sorts object keys recursively and emits no whitespace', () {
      final value = {
        'b': 1,
        'a': {
          'd': [3, 2],
          'c': 'x',
        },
      };
      expect(
        AgentInboxProtocol.canonicalJson(value),
        '{"a":{"c":"x","d":[3,2]},"b":1}',
      );
    });

    test('integral doubles canonicalise like ints', () {
      expect(AgentInboxProtocol.canonicalJson({'amount': 5000}), '{"amount":5000}');
      expect(
        AgentInboxProtocol.canonicalJson({'amount': 5000.0}),
        '{"amount":5000}',
      );
      expect(
        AgentInboxProtocol.canonicalJson({'amount': 12.5}),
        '{"amount":12.5}',
      );
    });

    test('strings are JSON-escaped, unicode kept', () {
      expect(
        AgentInboxProtocol.canonicalJson({'note': 'a"b\\c'}),
        '{"note":"a\\"b\\\\c"}',
      );
      expect(
        AgentInboxProtocol.canonicalJson({'name': 'Sreejaya'}),
        '{"name":"Sreejaya"}',
      );
    });
  });

  group('signing', () {
    const key = 'swk_example_key_do_not_use';
    final payload = <String, dynamic>{
      'direction': 'lent',
      'personName': 'Sreejaya',
      'amount': 5000,
      'startDate': '2027-01-01T00:00:00.000',
      'notes': 'via Muse',
    };

    test('matches the worked example in AGENT_INBOX.md', () {
      final signature = AgentInboxProtocol.signRecord(
        apiKey: key,
        id: 'example-0001',
        type: 'debt_credit',
        createdAt: '2027-01-01T21:40:00.000Z',
        payload: payload,
      );
      expect(
        signature,
        '8941f2db723fb98f68200c092389dce4c93af9cafa5f196998c8083ee0016cf7',
      );
      expect(
        AgentInboxProtocol.keyHash(key),
        '77407790262b22afb36b5ca4a21722b3d86bda4ee9938bc95e88ccb2ff805d49',
      );
    });

    test('verify accepts a correctly signed record', () {
      final record = AgentRecord(
        id: 'r1',
        type: 'debt_credit',
        createdAt: '2027-01-01T21:40:00.000Z',
        payload: payload,
        signature: AgentInboxProtocol.signRecord(
          apiKey: key,
          id: 'r1',
          type: 'debt_credit',
          createdAt: '2027-01-01T21:40:00.000Z',
          payload: payload,
        ),
      );
      expect(AgentInboxProtocol.verifyRecord(key, record), isTrue);
    });

    test('verify rejects tampered payload and wrong key', () {
      final signature = AgentInboxProtocol.signRecord(
        apiKey: key,
        id: 'r1',
        type: 'debt_credit',
        createdAt: '2027-01-01T21:40:00.000Z',
        payload: payload,
      );
      final tampered = AgentRecord(
        id: 'r1',
        type: 'debt_credit',
        createdAt: '2027-01-01T21:40:00.000Z',
        payload: {...payload, 'amount': 999999},
        signature: signature,
      );
      expect(AgentInboxProtocol.verifyRecord(key, tampered), isFalse);
      expect(
        AgentInboxProtocol.verifyRecord('swk_other_key', tampered),
        isFalse,
      );
    });
  });

  group('AgentRecord.parse', () {
    Map<String, dynamic> validDebt() => {
          'id': 'r1',
          'type': 'debt_credit',
          'createdAt': '2027-01-01T21:40:00.000Z',
          'payload': {
            'direction': 'lent',
            'personName': 'Nidal SJ',
            'amount': 200,
            'startDate': '2027-01-01T00:00:00.000',
          },
          'signature': 'a' * 64,
        };

    test('parses a valid debt_credit record', () {
      final record = AgentRecord.parse(validDebt());
      expect(record.id, 'r1');
      expect(record.type, 'debt_credit');
      expect(record.payload['personName'], 'Nidal SJ');
    });

    test('rejects unknown type, bad amount, missing fields', () {
      expect(
        () => AgentRecord.parse({...validDebt(), 'type': 'nope'}),
        throwsFormatException,
      );
      final badAmount = validDebt();
      (badAmount['payload'] as Map)['amount'] = -5;
      expect(() => AgentRecord.parse(badAmount), throwsFormatException);

      final missing = validDebt();
      (missing['payload'] as Map).remove('personName');
      expect(() => AgentRecord.parse(missing), throwsFormatException);
    });

    test('rejects bad signature shape and bad dates', () {
      expect(
        () => AgentRecord.parse({...validDebt(), 'signature': 'xyz'}),
        throwsFormatException,
      );
      expect(
        () => AgentRecord.parse({...validDebt(), 'createdAt': 'not-a-date'}),
        throwsFormatException,
      );
    });

    test('transfer requires toAccountId; recurring requires period', () {
      expect(
        () => AgentRecord.parse({
          'id': 't1',
          'type': 'transaction',
          'createdAt': '2027-01-01T00:00:00.000Z',
          'payload': {
            'type': 'transfer',
            'amount': 100,
            'accountId': 'acc1',
            'date': '2027-01-01T00:00:00.000',
          },
          'signature': 'b' * 64,
        }),
        throwsFormatException,
      );
      expect(
        () => AgentRecord.parse({
          'id': 'p1',
          'type': 'planned_payment',
          'createdAt': '2027-01-01T00:00:00.000Z',
          'payload': {
            'name': 'Gold SIP',
            'amount': 1000,
            'nextDueDate': '2027-02-01T00:00:00.000',
            'isRecurring': true,
          },
          'signature': 'c' * 64,
        }),
        throwsFormatException,
      );
    });

    test('parses valid transaction and planned_payment records', () {
      final txn = AgentRecord.parse({
        'id': 't2',
        'type': 'transaction',
        'createdAt': '2027-01-01T00:00:00.000Z',
        'payload': {
          'type': 'expense',
          'amount': 250.5,
          'accountId': 'acc1',
          'date': '2027-01-01T00:00:00.000',
          'note': 'Lunch',
        },
        'signature': 'd' * 64,
      });
      expect(txn.payload['amount'], 250.5);

      final planned = AgentRecord.parse({
        'id': 'p2',
        'type': 'planned_payment',
        'createdAt': '2027-01-01T00:00:00.000Z',
        'payload': {
          'name': 'Axio EMI',
          'amount': 1415,
          'nextDueDate': '2027-01-05T00:00:00.000',
          'isRecurring': true,
          'period': 'monthly',
        },
        'signature': 'e' * 64,
      });
      expect(planned.payload['period'], 'monthly');
    });
  });

  group('unprocessedRecords (idempotency)', () {
    AgentRecord rec(String id) => AgentRecord(
          id: id,
          type: 'debt_credit',
          createdAt: '2027-01-01T00:00:00.000Z',
          payload: const {},
          signature: 'f' * 64,
        );

    test('drops processed ids and in-inbox duplicates', () {
      final result = AgentInboxProtocol.unprocessedRecords(
        [rec('a'), rec('b'), rec('b'), rec('c')],
        {'a'},
      );
      expect(result.map((r) => r.id).toList(), ['b', 'c']);
    });

    test('empty when everything already processed', () {
      final result = AgentInboxProtocol.unprocessedRecords(
        [rec('a')],
        {'a'},
      );
      expect(result, isEmpty);
    });
  });

  group('protocol v2 unsigned records', () {
    const key = 'swk_example_key_do_not_use';
    Map<String, dynamic> unsignedDebt() => {
          'id': 'u1',
          'type': 'debt_credit',
          'createdAt': '2027-01-02T04:30:00.000Z',
          'payload': {
            'direction': 'lent',
            'personName': 'Nidal SJ',
            'amount': 200,
            'startDate': '2027-01-01T00:00:00.000',
          },
        };

    test('parses unsigned record and verify accepts it', () {
      final record = AgentRecord.parse(unsignedDebt());
      expect(record.signature, isNull);
      expect(AgentInboxProtocol.verifyRecord(key, record), isTrue);
      expect(record.toJson().containsKey('signature'), isFalse);
    });

    test('null/empty signature counts as unsigned', () {
      for (final sig in [null, '']) {
        final record = AgentRecord.parse({...unsignedDebt(), 'signature': sig});
        expect(record.signature, isNull);
        expect(AgentInboxProtocol.verifyRecord(key, record), isTrue);
      }
    });

    test('bad present signature is rejected by verify', () {
      final record = AgentRecord.parse(
        {...unsignedDebt(), 'signature': 'a' * 64},
      );
      expect(AgentInboxProtocol.verifyRecord(key, record), isFalse);
    });

    test('version is 2', () {
      expect(AgentInboxProtocol.version, 2);
    });
  });
}
