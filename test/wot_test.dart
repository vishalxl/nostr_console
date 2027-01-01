import 'package:nostr_console/event_ds.dart';
import 'package:nostr_console/settings.dart';
import 'package:nostr_console/tree_ds.dart';
import 'package:nostr_console/user.dart';
import 'package:nostr_console/wot.dart';
import 'package:test/test.dart';

Map<String, UserNameInfo> savedNames = <String, UserNameInfo>{};
String savedPubkey = '';

Event contactListEvent(String pubkey, List<String> contacts) {
  final List<Contact> list = contacts.map((String c) => Contact(c, '')).toList();
  final EventData data = EventData('ev_$pubkey', pubkey, 100, 3, '', [], [], list, [], {});
  return Event('EVENT', 'ev_$pubkey', data, <String>[''], '');
}

void addFollows(String pubkey, List<String> contacts, {bool verified = false}) {
  gKindONames[pubkey] = UserNameInfo(
      100, pubkey, null, null, null, null, null, null, null,
      contactListEvent(pubkey, contacts), 100, verified);
}

Tree postTree(String pubkey, int kind, int createdAt) {
  final EventData data = EventData(
      'ev_${pubkey}_$kind', pubkey, createdAt, kind, 'hello',
      [], [], [], [], {});
  return Tree.withoutStore(Event('EVENT', 'ev_${pubkey}_$kind', data, <String>[''], ''), <Tree>[]);
}

void main() {
  setUp(() {
    savedNames = Map<String, UserNameInfo>.from(gKindONames);
    savedPubkey = userPublicKey;
    gKindONames.clear();
    userPublicKey = 'me';
  });

  tearDown(() {
    gKindONames.clear();
    gKindONames.addAll(savedNames);
    userPublicKey = savedPubkey;
  });

  test('computeFollowScores counts second-degree follows', () {
    addFollows('me', <String>['a', 'b', 'c']);
    addFollows('a', <String>['x', 'y', 'b']);
    addFollows('b', <String>['x', 'z']);
    addFollows('c', <String>[]);

    final Map<String, int> scores = computeFollowScores(getFollows('me'));
    expect(scores['x'], 2);
    expect(scores['y'], 1);
    expect(scores['b'], 1);
    expect(scores['z'], 1);
    expect(scores.length, 4);
  });

  test('buildLatestPostIndex uses kind 1 and 42 only and formatAge formats ages', () {
    final int now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final Tree t1 = postTree('x', 1, now - 7200);
    final Tree t42 = postTree('x', 42, now - 3600);
    final Tree t3 = postTree('y', 3, now);
    final Store store = Store(<Tree>[t1], <String, Tree>{
      t1.event.eventData.id: t1,
      t42.event.eventData.id: t42,
      t3.event.eventData.id: t3,
    }, <String>[], <Channel>[], <Channel>[], <DirectMessageRoom>[], <String>{});

    final Map<String, int> latest = buildLatestPostIndex(store.allChildEventsMap);
    expect(latest['x'], now - 3600);
    expect(latest.containsKey('y'), isFalse);
    expect(formatAge(null), 'no posts loaded');
    expect(formatAge(now - 2 * 3600), '2h ago');
    expect(formatAge(now - 3 * 86400), '3d ago');
  });

  test('computeWot ranks by score, honours topN and followedByMe', () {
    addFollows('me', <String>['a', 'b', 'x']);
    addFollows('a', <String>['x', 'y']);
    addFollows('b', <String>['x']);
    addFollows('x', <String>[]);
    gKindONames['x'] = UserNameInfo(
        100, 'x', null, null, null, null, null, null, 'x@example.com',
        contactListEvent('x', <String>[]), 100, true);

    final Store store = Store(<Tree>[], <String, Tree>{}, <String>[], <Channel>[],
        <Channel>[], <DirectMessageRoom>[], <String>{});
    final WotResult result = computeWot(store, topN: 1);
    expect(result.totalCandidates, 2);
    expect(result.followsWithContactList, 3);
    expect(result.top.length, 1);
    expect(result.top.first.pubkey, 'x');
    expect(result.top.first.score, 2);
    expect(result.top.first.nip05Verified, isTrue);
    expect(result.top.first.followedByMe, isTrue);
    expect(result.top.first.lastPostAt, isNull);
  });

  test('getProfileNetworkInfo describes a viewed user relative to my network', () {
    addFollows('me', <String>['a', 'b']);
    addFollows('a', <String>['x', 'me']);
    addFollows('b', <String>['x']);
    addFollows('x', <String>['a', 'y']);

    final Store store = Store(<Tree>[], <String, Tree>{}, <String>[], <Channel>[],
        <Channel>[], <DirectMessageRoom>[], <String>{});
    final ProfileNetworkInfo info = getProfileNetworkInfo(store, 'x');
    expect(info.followedBy, 2);
    expect(info.totalMyFollows, 2);
    expect(info.iFollowThem, isFalse);
    expect(info.theyFollowMe, isFalse);
    expect(info.theirFollowCount, 2);
    expect(info.sharedFollows, 1);
    expect(info.lastPostAt, isNull);

    final ProfileNetworkInfo a = getProfileNetworkInfo(store, 'a');
    expect(a.iFollowThem, isTrue);
    expect(a.theyFollowMe, isTrue);
  });
}
