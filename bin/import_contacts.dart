import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:bip340/bip340.dart';
import 'package:nostr_console/event_ds.dart' show getRandomPrivKey, getShaId, myGetPublicKey;
import 'package:nostr_console/nip_019.dart' show Nip19, bech32Decode, bech32Encode;
import 'package:nostr_console/relay_isolate.dart';
import 'package:nostr_console/settings.dart' show gListRelayUrls, version;
import 'package:nostr_console/utils.dart' show readConfigFile;

/// One-shot importer for Nostr kind 3 contact lists.
///
/// Canonical file format (one contact per line):
///
///   # comments and blank lines are ignored
///   <64-hex-pubkey or npub1...>
///   <key> <wss://relay.hint>   # optional relay hint and inline comment
///
/// Legacy quoted/comma-separated lists (one `"<hex>",` per line) are also
/// accepted without any reformatting.
///
/// A kind 3 event replaces the whole follow list, so by default contacts from
/// the file are MERGED with your current kind 3 fetched from relays; use
/// --replace to publish only the imported contacts.

const int kDefaultMaxContacts = 10000;
final RegExp kHex64 = RegExp(r'^[0-9a-fA-F]{64}$');

const String kUsage = '''
usage: dart run bin/import_contacts.dart [OPTIONS] [contacts-file]

Imports contacts into your Nostr kind 3 contact list by publishing ONE signed
kind 3 event to the configured relays. Your private key is read from
%APPDATA%/nostr-commander-rs/data/credentials.json (secret_key_bech32) unless
--prikey is given.

OPTIONS
  -f, --file <path>            Contacts file (required; or pass the path as the first argument).
  -k, --prikey <key>           nsec1... or 64-char hex private key (overrides config file).
  -r, --relay <urls>           Comma-separated ws:// or wss:// relays (default: working relays).
      --default-relay <url>    Relay hint for imported contacts without one (default: "", empty).
      --replace                Publish ONLY the imported contacts (default: merge with current follows).
      --dry-run                Validate/merge and print summary; do not sign or publish.
      --strict                 Treat invalid lines as a fatal error.
      --export <path>          Write your current follows to <path> in canonical format and exit.
      --max-contacts <n>       Safety cap on contacts (default: $kDefaultMaxContacts).
      --fetch-timeout <secs>   Seconds to wait for current kind 3 (default: 6).
      --timeout <secs>         Seconds to wait for relay OK replies (default: 8).
  -h, --help                   Print this help and exit.
  -v, --version                Print version and exit.

FILE FORMAT (canonical: one key per line)
  <64-hex-or-npub1...> [<wss://relay.hint>]   # optional inline comment
  Lines starting with # and blank lines are ignored. Quoted, comma-separated
  hex strings are accepted as legacy input.
''';

class ParsedContacts {
  ParsedContacts(this.contacts, this.totalLines, this.duplicates, this.errors);

  /// Lowercase hex pubkey -> relay hint ('' when none).
  final Map<String, String> contacts;
  final int totalLines;
  final int duplicates;
  final List<String> errors;
}

String? normalizePubkey(String token) {
  if (kHex64.hasMatch(token)) return token.toLowerCase();
  if (token.startsWith('npub1') || token.startsWith('nprofile1')) {
    try {
      final Map<String, String> decoded = bech32Decode(token);
      final String? data = decoded['data'];
      if (decoded['prefix'] == 'npub' && data != null && kHex64.hasMatch(data)) {
        return data.toLowerCase();
      }
      if (decoded['prefix'] == 'nprofile' && data != null) {
        final Map<String, Object> profile = Nip19.decodeNevent(data);
        final Object? id = profile['id'];
        if (id is String && kHex64.hasMatch(id)) return id.toLowerCase();
      }
    } catch (_) {}
  }
  return null;
}

String normalizeSecretKey(String key) {
  final String trimmed = key.trim();
  if (kHex64.hasMatch(trimmed)) return trimmed.toLowerCase();
  if (trimmed.startsWith('nsec1')) {
    final Map<String, String> decoded = bech32Decode(trimmed);
    final String? data = decoded['data'];
    if (decoded['prefix'] == 'nsec' && data != null && kHex64.hasMatch(data)) {
      return data.toLowerCase();
    }
  }
  throw FormatException('Private key must be a 64-char hex key or an nsec1... bech32 key');
}

String cleanLine(String raw) {
  String line = raw.trim();
  while (line.startsWith('[') || line.startsWith('"') || line.startsWith("'")) {
    line = line.substring(1).trimLeft();
  }
  while (line.endsWith(']') || line.endsWith(',') || line.endsWith('"') || line.endsWith("'")) {
    line = line.substring(0, line.length - 1).trimRight();
  }
  return line;
}

ParsedContacts parseContactsFile(String filePath, {required int maxContacts}) {
  final File file = File(filePath);
  if (!file.existsSync()) {
    throw FormatException('Contacts file not found: $filePath');
  }
  final List<String> lines = file.readAsLinesSync();
  final Map<String, String> contacts = <String, String>{};
  final List<String> errors = <String>[];
  int duplicates = 0;

  for (int i = 0; i < lines.length; i++) {
    String line = lines[i];
    final int commentAt = line.indexOf('#');
    if (commentAt >= 0) line = line.substring(0, commentAt);
    line = cleanLine(line);
    if (line.isEmpty) continue;

    final List<String> parts = line.split(RegExp(r'\s+'));
    final String? pubkey = normalizePubkey(parts[0]);
    if (pubkey == null) {
      errors.add('line ${i + 1}: invalid pubkey "${parts[0]}"');
      continue;
    }

    String relay = '';
    if (parts.length > 1) {
      final String candidate = parts[1];
      if (candidate.startsWith('ws://') || candidate.startsWith('wss://')) {
        relay = candidate;
      } else {
        errors.add('line ${i + 1}: ignoring invalid relay "$candidate"');
      }
    }

    if (contacts.containsKey(pubkey)) {
      duplicates++;
      if (relay.isNotEmpty && contacts[pubkey]!.isEmpty) {
        contacts[pubkey] = relay;
      }
      continue;
    }
    if (contacts.length >= maxContacts) {
      errors.add('line ${i + 1}: contact limit ($maxContacts) reached, skipping the rest');
      break;
    }
    contacts[pubkey] = relay;
  }
  return ParsedContacts(contacts, lines.length, duplicates, errors);
}

String formatCanonicalContacts(Map<String, String> contacts) {
  final StringBuffer out = StringBuffer()
    ..writeln('# Nostr contacts - one key per line: <64-hex or npub1...> [<wss://relay.hint>]')
    ..writeln('# Exported by import_contacts on ${DateTime.now().toIso8601String()}');
  final List<String> keys = contacts.keys.toList()..sort();
  for (final String key in keys) {
    final String relay = contacts[key] ?? '';
    out.writeln(relay.isEmpty ? key : '$key $relay');
  }
  return out.toString();
}

/// Drives the relay isolate for one import session: fetches the current kind 3,
/// then publishes the replacement kind 3 and collects relay OK replies.
class ContactImporter {
  ContactImporter(this.myPubkey, this.relayUrls) {
    isolate = RelayIsolate(
      onEvent: _onEvent,
      onOk: _onOk,
      onNotice: _onNotice,
      onStatus: _onStatus,
    );
  }

  final String myPubkey;
  final Set<String> relayUrls;
  late final RelayIsolate isolate;

  Map<String, String>? currentContacts;
  int _currentCreatedAt = 0;
  DateTime? _firstFoundAt;
  final Map<String, bool> okByRelay = <String, bool>{};
  final Map<String, String> okReasonByRelay = <String, String>{};
  final Set<String> _warned = <String>{};

  void _onEvent(String relayUrl, String rawJson) {
    try {
      final dynamic frame = jsonDecode(rawJson);
      if (frame is! List || frame.length < 3 || frame[0] != 'EVENT') return;
      final dynamic ev = frame[2];
      if (ev is! Map || ev['kind'] != 3 || ev['pubkey'] != myPubkey) return;
      final int createdAt = (ev['created_at'] as num?)?.toInt() ?? 0;
      if (createdAt <= _currentCreatedAt) return;

      final Map<String, String> found = <String, String>{};
      final dynamic tags = ev['tags'];
      if (tags is List) {
        for (final dynamic tag in tags) {
          if (tag is List && tag.length >= 2 && tag[0] == 'p' && tag[1] is String) {
            final String pk = (tag[1] as String).toLowerCase();
            if (!kHex64.hasMatch(pk)) continue;
            final String relay =
                tag.length >= 3 && tag[2] is String ? (tag[2] as String) : '';
            found[pk] = relay;
          }
        }
      }
      _currentCreatedAt = createdAt;
      currentContacts = found;
      _firstFoundAt ??= DateTime.now();
    } catch (_) {}
  }

  void _onOk(String relayUrl, String eventId, bool accepted, String reason) {
    if (eventId != _publishedEventId) return;
    okByRelay[relayUrl] = accepted;
    okReasonByRelay[relayUrl] = reason;
  }

  void _onNotice(String relayUrl, String rawFrame) {
    final String short = rawFrame.length > 160
        ? '${rawFrame.substring(0, 160)}...'
        : rawFrame;
    if (_warned.add('notice:$relayUrl:$short')) {
      stdout.writeln('Notice from $relayUrl: $short');
    }
  }

  void _onStatus(String relayUrl, bool connected, String? reason) {
    if (!connected && _warned.add('fail:$relayUrl')) {
      stdout.writeln('Relay $relayUrl: connection failed (${reason ?? 'unknown'})');
    }
  }

  String? _publishedEventId;

  Future<Map<String, String>> fetchCurrentContacts(Duration timeout) async {
    await isolate.start();
    final String subId = 'import_current_${myPubkey.substring(0, 8)}';
    final String req =
        '["REQ",${jsonEncode(subId)},{"authors":[${jsonEncode(myPubkey)}],"kinds":[3],"limit":10}]';
    for (final String url in relayUrls) {
      isolate.send(url, req);
    }
    final DateTime deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final DateTime? foundAt = _firstFoundAt;
      if (foundAt != null && DateTime.now().difference(foundAt).inMilliseconds >= 800) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return currentContacts ?? <String, String>{};
  }

  Future<void> publish(String eventId, String eventJson, Duration timeout) async {
    _publishedEventId = eventId;
    okByRelay.clear();
    okReasonByRelay.clear();
    for (final String url in relayUrls) {
      isolate.send(url, eventJson);
    }
    final DateTime deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (okByRelay.length >= relayUrls.length) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> close() => isolate.shutdown();
}

Future<String> readKeyFromConfig() async {
  final dynamic credentials = await readConfigFile();
  if (credentials is Map) {
    final dynamic nsec = credentials['secret_key_bech32'];
    if (nsec is String && nsec.isNotEmpty) return nsec;
    final dynamic hex = credentials['secret_key'];
    if (hex is String && hex.isNotEmpty) return hex;
  }
  return '';
}

Future<void> main(List<String> arguments) async {
  final ArgParser parser = ArgParser()
    ..addOption('file', abbr: 'f')
    ..addOption('prikey', abbr: 'k')
    ..addOption('relay', abbr: 'r')
    ..addOption('default-relay', defaultsTo: '')
    ..addOption('export')
    ..addOption('max-contacts', defaultsTo: '$kDefaultMaxContacts')
    ..addOption('fetch-timeout', defaultsTo: '6')
    ..addOption('timeout', defaultsTo: '8')
    ..addFlag('replace', defaultsTo: false)
    ..addFlag('dry-run', defaultsTo: false)
    ..addFlag('strict', defaultsTo: false)
    ..addFlag('help', abbr: 'h', defaultsTo: false)
    ..addFlag('version', abbr: 'v', defaultsTo: false);

  ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('Error: ${e.message}');
    exit(2);
  }

  if (args['help'] as bool) {
    stdout.write(kUsage);
    return;
  }
  if (args['version'] as bool) {
    stdout.writeln('import_contacts $version');
    return;
  }

  final String? exportPath = args['export'] as String?;
  final String? filePath = (args['file'] as String?) ??
      (args.rest.isNotEmpty ? args.rest.first : null);
  if (filePath == null && exportPath == null) {
    stderr.writeln('Error: no contacts file given. Pass --file=<path> or a positional path.');
    stderr.write(kUsage);
    exit(2);
  }
  final int maxContacts = int.tryParse(args['max-contacts'] as String) ?? kDefaultMaxContacts;
  final int fetchSeconds = int.tryParse(args['fetch-timeout'] as String) ?? 6;
  final int publishSeconds = int.tryParse(args['timeout'] as String) ?? 8;
  final bool replace = args['replace'] as bool;
  final bool dryRun = args['dry-run'] as bool;
  final bool strict = args['strict'] as bool;
  final String defaultRelay = (args['default-relay'] as String).trim();

  Set<String> relayUrls = Set<String>.from(gListRelayUrls);
  final String? relayArg = args['relay'] as String?;
  if (relayArg != null && relayArg.isNotEmpty) {
    final Set<String> parsed = <String>{};
    for (final String url in relayArg.split(',')) {
      final String trimmed = url.trim();
      if (trimmed.startsWith('ws://') || trimmed.startsWith('wss://')) {
        parsed.add(trimmed);
      } else {
        stderr.writeln('Ignoring invalid relay: "$trimmed"');
      }
    }
    if (parsed.isEmpty) {
      stderr.writeln('No valid relays given; using default relays.');
    } else {
      relayUrls = parsed;
    }
  }
  stdout.writeln('Relays: ${relayUrls.join(', ')}');

  final String rawPrikey =
      (args['prikey'] as String?) ?? await readKeyFromConfig();
  if (rawPrikey.isEmpty) {
    stderr.writeln('No private key found. Pass --prikey or create'
        ' %APPDATA%/nostr-commander-rs/data/credentials.json with secret_key_bech32.');
    exit(2);
  }

  String prikeyHex;
  try {
    prikeyHex = normalizeSecretKey(rawPrikey);
  } catch (e) {
    stderr.writeln('Error: $e');
    exit(2);
  }
  final String pubkeyHex = myGetPublicKey(prikeyHex);
  stdout.writeln('Your pubkey: $pubkeyHex (${bech32Encode('npub', pubkeyHex)})');

  ParsedContacts? parsed;
  if (filePath != null) {
    try {
      parsed = parseContactsFile(filePath, maxContacts: maxContacts);
    } catch (e) {
      stderr.writeln('Error: $e');
      exit(2);
    }
    stdout.writeln('Parsed $filePath: ${parsed.contacts.length} unique valid contacts'
        ' from ${parsed.totalLines} lines, ${parsed.duplicates} duplicates skipped.');
    if (parsed.errors.isNotEmpty) {
      final int shown = parsed.errors.length > 20 ? 20 : parsed.errors.length;
      for (int i = 0; i < shown; i++) {
        stdout.writeln('  ${parsed.errors[i]}');
      }
      if (parsed.errors.length > shown) {
        stdout.writeln('  ... and ${parsed.errors.length - shown} more issues.');
      }
      if (strict) {
        stderr.writeln('Aborting due to --strict.');
        exit(2);
      }
    }
  }

  final ContactImporter importer = ContactImporter(pubkeyHex, relayUrls);
  try {
    final Map<String, String> current =
        await importer.fetchCurrentContacts(Duration(seconds: fetchSeconds));
    stdout.writeln('Current on-relay kind 3 contacts: ${current.length}'
        '${current.isEmpty ? ' (none found yet)' : ''}');

    if (exportPath != null) {
      File(exportPath).writeAsStringSync(formatCanonicalContacts(current));
      stdout.writeln('Exported ${current.length} contacts to $exportPath');
      return;
    }

    if (parsed == null || parsed.contacts.isEmpty) {
      stderr.writeln('No valid contacts to import.');
      exit(2);
    }

    final Map<String, String> merged = <String, String>{};
    if (!replace) merged.addAll(current);
    parsed.contacts.forEach((String pk, String hint) {
      final String chosen = hint.isNotEmpty ? hint : defaultRelay;
      final String existing = merged[pk] ?? '';
      merged[pk] = chosen.isNotEmpty ? chosen : existing;
    });
    final List<String> sortedKeys = merged.keys.toList()..sort();

    stdout.writeln('Contacts to publish in the new kind 3 event: ${sortedKeys.length}'
        ' (${replace ? 'replace' : 'merge'})');

    if (dryRun) {
      stdout.writeln('Dry run: nothing was signed or published.');
      return;
    }

    final String strTags = sortedKeys.map((String pk) {
      final String relay = merged[pk] ?? '';
      return '[${jsonEncode('p')},${jsonEncode(pk)},${jsonEncode(relay)}]';
    }).join(',');

    final int createdAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final String eventId = getShaId(pubkeyHex, '$createdAt', '3', strTags, '');
    final String aux = getRandomPrivKey().substring(0, 32);
    final String sig = sign(prikeyHex, eventId, aux);
    final String eventJson = '["EVENT",{"id":${jsonEncode(eventId)},'
        '"pubkey":${jsonEncode(pubkeyHex)},"created_at":$createdAt,"kind":3,'
        '"tags":[$strTags],"content":"","sig":${jsonEncode(sig)}}]';
    stdout.writeln('Signed kind 3 event $eventId (${eventJson.length} bytes,'
        ' ${sortedKeys.length} p-tags).');

    await importer.publish(eventId, eventJson, Duration(seconds: publishSeconds));

    int accepted = 0;
    int rejected = 0;
    for (final String url in relayUrls) {
      final bool? ok = importer.okByRelay[url];
      if (ok == null) {
        stdout.writeln('  $url : no OK response (connection failed or timed out)');
      } else if (ok) {
        accepted++;
        stdout.writeln('  $url : accepted');
      } else {
        rejected++;
        stdout.writeln('  $url : rejected (${importer.okReasonByRelay[url] ?? 'no reason'})');
      }
    }
    final String rejectedText = rejected == 0 ? '' : ', $rejected rejected';
    stdout.writeln('Done: $accepted/${relayUrls.length} relays accepted the new'
        ' contact list$rejectedText');
    if (accepted == 0) exit(1);
  } finally {
    await importer.close();
  }
}
