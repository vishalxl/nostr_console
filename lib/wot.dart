import 'package:nostr_console/event_ds.dart';
import 'package:nostr_console/settings.dart';
import 'package:nostr_console/tree_ds.dart';
import 'package:nostr_console/user.dart';

/// One row of the "accounts followed by your follows" ranking.
class RankedAccount {
  RankedAccount(this.pubkey, this.score, this.lastPostAt, this.nip05Verified,
      this.followedByMe);

  final String pubkey;
  final int score; // how many of your follows list this account
  final int? lastPostAt; // latest kind 1 or kind 42 post timestamp, if loaded
  final bool nip05Verified;
  final bool followedByMe;
}

class WotResult {
  WotResult(this.top, this.totalCandidates, this.followsWithContactList);

  final List<RankedAccount> top;
  final int totalCandidates;
  final int followsWithContactList;
}

/// Network relationship between the logged-in user and one viewed profile.
class ProfileNetworkInfo {
  ProfileNetworkInfo(this.followedBy, this.totalMyFollows, this.iFollowThem,
      this.theyFollowMe, this.theirFollowCount, this.sharedFollows, this.lastPostAt);

  final int followedBy; // how many of my follows also follow this user
  final int totalMyFollows;
  final bool iFollowThem;
  final bool theyFollowMe;
  final int theirFollowCount;
  final int sharedFollows; // accounts both this user and I follow
  final int? lastPostAt;
}

ProfileNetworkInfo getProfileNetworkInfo(Store store, String profilePubkey) {
  final Set<String> myFollows = getFollows(userPublicKey);
  final Set<String> theirFollows = getFollows(profilePubkey);
  final int followedBy = computeFollowScores(myFollows)[profilePubkey] ?? 0;
  final int? lastPostAt =
      buildLatestPostIndex(store.allChildEventsMap)[profilePubkey];
  return ProfileNetworkInfo(
    followedBy,
    myFollows.length,
    myFollows.contains(profilePubkey),
    theirFollows.contains(userPublicKey),
    theirFollows.length,
    theirFollows.intersection(myFollows).length,
    lastPostAt,
  );
}

/// Counts, for every pubkey appearing in any of [myFollows]' kind 3 lists, how
/// many of [myFollows] follow them (2nd-degree Web-of-Trust in-degree).
Map<String, int> computeFollowScores(Set<String> myFollows) {
  final Map<String, int> scores = <String, int>{};
  for (final String follow in myFollows) {
    for (final String candidate in getFollows(follow)) {
      if (candidate == follow) continue;
      scores[candidate] = (scores[candidate] ?? 0) + 1;
    }
  }
  return scores;
}

/// Single pass over the store to find the most recent kind 1 or kind 42 post
/// timestamp for each author.
Map<String, int> buildLatestPostIndex(Map<String, Tree> allChildEventsMap) {
  final Map<String, int> latest = <String, int>{};
  for (final Tree tree in allChildEventsMap.values) {
    final EventData ed = tree.event.eventData;
    if (ed.kind != 1 && ed.kind != 42) continue;
    final int? prev = latest[ed.pubkey];
    if (prev == null || ed.createdAt > prev) {
      latest[ed.pubkey] = ed.createdAt;
    }
  }
  return latest;
}

/// Human-readable age of a post in seconds since epoch, or a clear placeholder
/// when no posts by that author are loaded.
String formatAge(int? createdAt) {
  if (createdAt == null || createdAt <= 0) return 'no posts loaded';
  final int seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000 - createdAt;
  if (seconds < 0) return 'just now';
  if (seconds < 60) return '${seconds}s ago';
  final int minutes = seconds ~/ 60;
  if (minutes < 60) return '${minutes}m ago';
  final int hours = minutes ~/ 60;
  if (hours < 24) return '${hours}h ago';
  final int days = hours ~/ 24;
  if (days < 365) return '${days}d ago';
  return '${days ~/ 365}y ago';
}

/// Computes the top [topN] accounts followed by your follows, sorted by the
/// number of your follows who follow them (tie-broken by NIP-05 verification,
/// recency of last post, then pubkey).
WotResult computeWot(Store store, {int topN = 100}) {
  final Set<String> myFollows = getFollows(userPublicKey);
  final int followsWithContactList = myFollows
      .where((String f) => gKindONames[f]?.latestContactEvent != null)
      .length;
  final Map<String, int> scores = computeFollowScores(myFollows);
  final Map<String, int> latestPost = buildLatestPostIndex(store.allChildEventsMap);

  final List<RankedAccount> ranked = <RankedAccount>[];
  scores.forEach((String pubkey, int score) {
    ranked.add(RankedAccount(
      pubkey,
      score,
      latestPost[pubkey],
      gKindONames[pubkey]?.nip05Verified ?? false,
      myFollows.contains(pubkey),
    ));
  });

  ranked.sort((RankedAccount a, RankedAccount b) {
    if (a.score != b.score) return b.score.compareTo(a.score);
    if (a.nip05Verified != b.nip05Verified) return a.nip05Verified ? -1 : 1;
    final int at = a.lastPostAt ?? 0;
    final int bt = b.lastPostAt ?? 0;
    if (at != bt) return bt.compareTo(at);
    return a.pubkey.compareTo(b.pubkey);
  });

  return WotResult(
    ranked.length > topN ? ranked.sublist(0, topN) : ranked,
    ranked.length,
    followsWithContactList,
  );
}
