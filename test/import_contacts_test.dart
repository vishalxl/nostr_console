import 'dart:io';

import 'package:test/test.dart';

import '../bin/import_contacts.dart';

void main() {
  group('import_contacts file format', () {
    test('accepts canonical one-key-per-line with npub, relay hint and comments', () {
      final File file = File('${Directory.systemTemp.path}/nc_canonical_test.txt');
      file.writeAsStringSync('''
# comment line
npub1xg6sx67sj47lkf7vmgpdg5khca3musxfrgdvpq46dxpmy53c8zxqqy7kwr wss://nos.lol # inline

3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d
''');
      addTearDown(() => file.deleteSync());

      final ParsedContacts result =
          parseContactsFile(file.path, maxContacts: 100);
      expect(result.errors, isEmpty);
      expect(result.contacts.length, 2);
      expect(
        result.contacts['3235036bd0957dfb27ccda02d452d7c763be40c91a1ac082ba6983b25238388c'],
        'wss://nos.lol',
      );
      expect(
        result.contacts['3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d'],
        '',
      );
    });

    test('accepts legacy quoted comma-separated lines and skips duplicates', () {
      final File file = File('${Directory.systemTemp.path}/nc_legacy_test.txt');
      file.writeAsStringSync('''
"82341f882b6eabcd2ba7f1ef90aad961cf074af15b9ef44a09f9d2a8fbfbe6a2",
"82341f882b6eabcd2ba7f1ef90aad961cf074af15b9ef44a09f9d2a8fbfbe6a2",
"3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d"
''');
      addTearDown(() => file.deleteSync());

      final ParsedContacts result =
          parseContactsFile(file.path, maxContacts: 100);
      expect(result.errors, isEmpty);
      expect(result.duplicates, 1);
      expect(result.contacts.length, 2);
    });

    test('reports invalid pubkeys and relay hints with line numbers', () {
      final File file = File('${Directory.systemTemp.path}/nc_invalid_test.txt');
      file.writeAsStringSync('''
82341f882b6eabcd2ba7f1ef90aad961cf074af15b9ef44a09f9d2a8fbfbe6a2
not_a_key
3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d not-a-relay
''');
      addTearDown(() => file.deleteSync());

      final ParsedContacts result =
          parseContactsFile(file.path, maxContacts: 100);
      expect(result.contacts.length, 2);
      expect(result.errors.length, 2);
      expect(result.errors[0], contains('line 2'));
      expect(result.errors[1], contains('line 3'));
    });

    test('enforces maxContacts and exports canonical format', () {
      final File file = File('${Directory.systemTemp.path}/nc_limit_test.txt');
      file.writeAsStringSync('''
"82341f882b6eabcd2ba7f1ef90aad961cf074af15b9ef44a09f9d2a8fbfbe6a2",
"3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d",
"32e1827635450ebb3c5a7d12c1f8e7b2b514439ac10a67eef3d9fd9c5c68e245",
''');
      addTearDown(() => file.deleteSync());

      final ParsedContacts result =
          parseContactsFile(file.path, maxContacts: 2);
      expect(result.contacts.length, 2);
      expect(result.errors.length, 1);
      expect(result.errors.first, contains('contact limit'));

      final String exported = formatCanonicalContacts(result.contacts);
      expect(exported, contains('# Nostr contacts'));
      expect(exported.contains('3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d\n'),
          isTrue);
    });
  });
}
