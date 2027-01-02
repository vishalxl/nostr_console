import 'dart:convert';

import 'package:format/format.dart';

import 'package:nostr_console/event_ds.dart';
import 'package:nostr_console/relay_isolate.dart';
import 'package:nostr_console/settings.dart';
import 'package:nostr_console/utils.dart';

/// Connection information kept on the main isolate. The actual
/// IOWebSocketChannel lives in the relay isolate (see relay_isolate.dart).
class Relay {
  String          url;
  Set<String>     users; // avoids duplicate requests for the same user on this relay
  int             numReceived;
  int             numRequestsSent;
  bool            connected;
  String?         lastError;

  Relay(this.url, this.users, this.numReceived, this.numRequestsSent,
      [this.connected = false, this.lastError]);

  void printInfo() {
    print('{url:45s}   {numReceived: 6d}   {numUsers: 14d}'.format(
        {#url: url, #numReceived: numReceived, #numUsers: users.length}));
  }
}

/*
 * @class Relays Contains connection info for all relays and the received events.
 *               Socket I/O is delegated to RelayIsolate, which runs on its own
 *               Dart isolate and hands raw EVENT messages back over a SendPort.
 */
class Relays {
  Map<String, Relay> relays;
  Set<Event>         rEvents = {}; // current events received; cleared after consumption
  Set<String>        uniqueIdsRecieved = {}; // ids of all events received, for dedup
  Set<String>        phaseSubscriptions = {}; // REQ subIds sent since beginEosePhase()

  Relays(this.relays, this.rEvents, this.uniqueIdsRecieved);

  /// Starts a new EOSE tracking phase before sending a batch of REQs.
  void beginEosePhase() {
    phaseSubscriptions.clear();
    _eoseReceivedKeys.clear();
  }

  /// Closes all relay sockets in the worker and drops connection bookkeeping
  /// (while retaining the per-relay set of already-requested users).
  void closeAll() {
    final Map<String, Set<String>> requestedUsers = <String, Set<String>>{
      for (final MapEntry<String, Relay> entry in relays.entries)
        entry.key: Set<String>.from(entry.value.users),
    };
    relays.clear();
    requestedUsers.forEach((String url, Set<String> users) {
      relays[url] = Relay(url, users, 0, 0);
    });
    _lastWarnAt.clear();
    phaseSubscriptions.clear();
    _eoseReceivedKeys.clear();
    relayIsolate.closeAll();
  }

  /// Alias used when subscriptions are reset before starting the live feed.
  void reset() => closeAll();

  /// Stops the relay isolate and closes its ReceivePort.
  Future<void> shutdown() => relayIsolate.shutdown();

  void printInfo() {
    printUnderlined('Server connection info');
    print('     Server Url                         <Num events received>   <Num users requested>');
    for (var key in relays.keys) {
      relays[key]?.printInfo();
    }
    final issues = relays.values
        .where((relay) => !relay.connected || relay.lastError != null)
        .toList();
    if (issues.isNotEmpty) {
      print('\nRelay issues:');
      for (final relay in issues) {
        print('  ${relay.url}: ${relay.lastError ?? 'not connected'}');
      }
    }
  }

  factory Relays.relay(String relayUrl) {
    return Relays({relayUrl: Relay(relayUrl, {}, 0, 0)}, {}, {});
  }

  void getKindEvents(List<int> kind, String relayUrl, int limit, int sinceWhen) {
    String subscriptionId = 'kind_${kind}_${relayUrl.substring(6)}';
    String request = getKindRequest(subscriptionId, kind, limit, sinceWhen);

    _sendToRelay(relayUrl, request);
  }

  /*
   * @connect Connect to given relay and get all events for the given publicKey
   */
  void getUserEvents(String relayUrl, String publicKey, int limit, int sinceWhen) {
    for (int i = 0; i < gBots.length; i++) {
      // ignore bots
      if (publicKey == gBots[i]) {
        return;
      }
    }

    String subscriptionId =
        'single_user${relays[relayUrl]?.numRequestsSent ?? ""}_${relayUrl.substring(6)}';
    // Register the relay before checking its user set, otherwise the very
    // first request for a user is never recorded and gets sent repeatedly.
    final relay =
        relays.putIfAbsent(relayUrl, () => Relay(relayUrl, <String>{}, 0, 0));
    // get a user only if it has not already been requested
    // following is too restrictive cause changed sinceWhen is not considered. TODO improve it
    if (relay.users.contains(publicKey)) {
      return;
    }
    relay.users.add(publicKey);

    String request = getUserRequest(subscriptionId, publicKey, limit, sinceWhen);
    _sendToRelay(relayUrl, request);
  }

  void getMentionEvents(
      String relayUrl, Set<String> ids, int limit, int sinceWhen, String tagToGet) {
    for (int i = 0; i < gBots.length; i++) {
      // ignore bots
      if (ids.contains(gBots[i])) {
        return;
      }
    }

    String subscriptionId =
        'mention${relays[relayUrl]?.numRequestsSent ?? ""}_${relayUrl.substring(6)}';

    String request = getMentionRequest(subscriptionId, ids, limit, sinceWhen, tagToGet);
    _sendToRelay(relayUrl, request);
  }

  void getIdAndMentionEvents(String relayUrl, Set<String> ids, int limit,
      int idSinceWhen, int mentionSinceWhen, String tagToGet, String idType) {
    String subscriptionId =
        'id_mention_tag${relays[relayUrl]?.numRequestsSent ?? ""}_${relayUrl.substring(6)}';
    String request = getIdAndMentionRequest(
        subscriptionId, ids, limit, idSinceWhen, mentionSinceWhen, tagToGet, idType);
    _sendToRelay(relayUrl, request);
  }

  /*
   * @connect Connect to given relay and get all events for multiple users/publicKeys
   */
  void getMultiUserEvents(String relayUrl, List<String> publicKeys, int limit,
      int sinceWhen, [Set<int>? kind]) {
    Set<String> setPublicKeys = publicKeys.toSet();
    final relay =
        relays.putIfAbsent(relayUrl, () => Relay(relayUrl, <String>{}, 0, 0));
    relay.users = relay.users.union(setPublicKeys);

    String subscriptionId =
        'multiple_user${relays[relayUrl]?.numRequestsSent ?? ""}_${relayUrl.substring(6)}';
    String request =
        getMultiUserRequest(subscriptionId, setPublicKeys, limit, sinceWhen, kind);
    _sendToRelay(relayUrl, request);
  }

  /// Sends a verbatim REQ/EVENT string to one relay via the worker isolate.
  void sendRequest(String relayUrl, String request) {
    _sendToRelay(relayUrl, request);
  }

  /// Sends a REQ or EVENT string to the worker isolate for this relay.
  void _sendToRelay(String relayUrl, String request) {
    if (relayUrl == '') {
      if (gDebug != 0) print('Invalid or empty relay given');
      return;
    }
    final relay =
        relays.putIfAbsent(relayUrl, () => Relay(relayUrl, <String>{}, 0, 0));
    relay.numRequestsSent++;
    if (request.startsWith('["REQ"')) {
      try {
        final dynamic decoded = jsonDecode(request);
        if (decoded is List && decoded.length > 1 && decoded[1] is String) {
          phaseSubscriptions.add(decoded[1] as String);
        }
      } catch (_) {}
    }
    relayIsolate.send(relayUrl, request);
  }

  void printStatus() {
    print('In Relays::printStatus. Number of relays = ${relays.length}');
    relays.forEach((key, value) {
      print('for relay: $key');
      print('${value.url} connected=${value.connected} received=${value.numReceived}'
          ' requests=${value.numRequestsSent}\n');
    });
  }
}

/// Called by [relayIsolate] for every EVENT frame received in the worker.
/// Event parsing and deduplication happen here, on the main isolate.
void _onRelayEventBatch(String relayUrl, List<String> rawEvents) {
  for (final String raw in rawEvents) {
    _onRelayEvent(relayUrl, raw);
  }
}

void _onRelayEvent(String relayUrl, String rawJson) {
  try {
    final Event event = Event.fromJson(rawJson, relayUrl);
    final relay =
        relays.relays.putIfAbsent(relayUrl, () => Relay(relayUrl, <String>{}, 0, 0));
    relay.numReceived++;
    if (relays.uniqueIdsRecieved.add(event.eventData.id)) {
      relays.rEvents.add(event);
    }
  } catch (e) {
    if (gDebug > 0) print('Could not create event from relay $relayUrl. $e');
  }
}

// Cooldown so a flapping relay (connect -> immediate close -> reconnect) cannot
// flood stdout or starve the menu loop with repeated failure messages.
final Map<String, DateTime> _lastWarnAt = <String, DateTime>{};

// Keys of the form "<relayUrl>|<subscriptionId>" for which EOSE was received.
final Set<String> _eoseReceivedKeys = <String>{};

void _onRelayEose(String relayUrl, String subscriptionId) {
  _eoseReceivedKeys.add('$relayUrl|$subscriptionId');
}

/// Waits until every (relay, REQ subscription) pair sent in the current phase
/// has reported EOSE ("end of stored events"), or [maxWait] elapses.
///
/// Relays that fail to connect or never send EOSE cannot block startup past
/// [maxWait]. Subscriptions created after beginEosePhase() are tracked too,
/// so callers can safely start sending before awaiting this function.
Future<void> waitForEosePhase(Duration maxWait, {Set<String>? relayUrls}) async {
  // Exclude relays that already reported a failed connection from the target set.
  final Set<String> targets = (relayUrls ?? gListRelayUrls)
      .where((String url) => relays.relays[url]?.connected ?? true)
      .toSet();
  if (targets.isEmpty) return;
  final DateTime deadline = DateTime.now().add(maxWait);
  while (DateTime.now().isBefore(deadline)) {
    final List<String> subs = relays.phaseSubscriptions.toList();
    if (subs.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      continue;
    }
    int donePairs = 0;
    final int totalPairs = subs.length * targets.length;
    for (final String url in targets) {
      for (final String sub in subs) {
        if (_eoseReceivedKeys.contains('$url|$sub')) donePairs++;
      }
    }
    // Don't let a couple of non-EOSE relays hold up startup until maxWait.
    if (donePairs >= (totalPairs * 0.60).ceil()) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void _warnOnce(String relayUrl, String message) {
  final DateTime now = DateTime.now();
  final DateTime? last = _lastWarnAt[relayUrl];
  if (last != null && now.difference(last).inSeconds < 60) return;
  _lastWarnAt[relayUrl] = now;
  printWarning('Relay $relayUrl: $message');
}

void _onRelayStatus(String relayUrl, bool connected, String? reason) {
  final relay =
      relays.relays.putIfAbsent(relayUrl, () => Relay(relayUrl, <String>{}, 0, 0));
  relay.connected = connected;
  if (connected) {
    relay.lastError = null;
  } else {
    final shortReason = (reason ?? 'not connected').replaceAll('\n', ' ');
    relay.lastError = shortReason;
    _warnOnce(relayUrl, 'connection failed ($shortReason)');
  }
}

void _onRelayNotice(String relayUrl, String rawFrame) {
  final relay =
      relays.relays.putIfAbsent(relayUrl, () => Relay(relayUrl, <String>{}, 0, 0));
  final shortMessage = rawFrame.length > 200
      ? '${rawFrame.substring(0, 200)}...'
      : rawFrame;
  relay.lastError = shortMessage;
  _warnOnce(relayUrl, shortMessage);
}

/// The single background relay fetcher shared by all [Relays] instances.
/// It is spawned lazily on the first request, so startup and offline runs
/// (e.g. --request="" with a cached events file) never open an isolate.
final RelayIsolate relayIsolate = RelayIsolate(
  onEvent: _onRelayEvent,
  onEventBatch: _onRelayEventBatch,
  onStatus: _onRelayStatus,
  onNotice: _onRelayNotice,
  onEose: _onRelayEose,
  debugProvider: () => gDebug,
);

Relays relays = Relays({}, {}, {});

void getContactFeed(Set<String> relayUrls, Set<String> setContacts, int numEventsToGet, int sinceWhen) {
  List<String> contacts = setContacts.toList();
  for (int i = 0; i < contacts.length; i += gMaxAuthorsInOneRequest) {
    int upperLimit = (i + gMaxAuthorsInOneRequest) > contacts.length
        ? (contacts.length - i)
        : gMaxAuthorsInOneRequest;

    List<String> groupContacts = [];
    for (int j = 0; j < upperLimit; j++) {
      groupContacts.add(contacts[i + j]);
    }

    for (var relayUrl in relayUrls) {
      relays.getMultiUserEvents(relayUrl, groupContacts, numEventsToGet, sinceWhen);
    }
  }
}

void getUserEvents(Set<String> serverUrls, String publicKey, int numUserEvents, int sinceWhen) {
  for (var serverUrl in serverUrls) {
    relays.getUserEvents(serverUrl, publicKey, numUserEvents, sinceWhen);
  }
}

void getMentionEvents(Set<String> serverUrls, Set<String> ids, int numUserEvents, int sinceWhen, String tagToGet) {
  for (var serverUrl in serverUrls) {
    relays.getMentionEvents(serverUrl, ids, numUserEvents, sinceWhen, tagToGet);
  }
}

void getIdAndMentionEvents(Set<String> serverUrls, Set<String> ids, int numUserEvents,
    int idSinceWhen, int mentionSinceWhen, String tagToGet, String idType) {
  for (var serverUrl in serverUrls) {
    relays.getIdAndMentionEvents(
        serverUrl, ids, numUserEvents, idSinceWhen, mentionSinceWhen, tagToGet, idType);
  }
}

void getKindEvents(List<int> kind, Set<String> serverUrls, int limit, int sinceWhen) {
  for (var serverUrl in serverUrls) {
    relays.getKindEvents(kind, serverUrl, limit, sinceWhen);
  }
}

void getMultiUserEvents(Set<String> serverUrls, Set<String> setPublicKeys,
    int numUserEvents, int sinceWhen, [Set<int>? kind]) {
  List<String> publicKeys = setPublicKeys.toList();
  if (gDebug > 0) print('Sending multi user request for ${publicKeys.length} users');

  for (var serverUrl in serverUrls) {
    for (int i = 0; i < publicKeys.length; i += gMaxAuthorsInOneRequest) {
      int getUserRequests = gMaxAuthorsInOneRequest;
      if (publicKeys.length - i <= gMaxAuthorsInOneRequest) {
        getUserRequests = publicKeys.length - i;
      }
      List<String> partialList = publicKeys.sublist(i, i + getUserRequests);
      relays.getMultiUserEvents(serverUrl, partialList, numUserEvents, sinceWhen, kind);
      if (gDebug > 0) print('   Sending multi user request for $getUserRequests users');
    }
  }
}

// send request for specific events whose ids are passed as list eventIds
void sendEventsRequest(Set<String> serverUrls, Set<String> eventIds) {
  if (eventIds.isEmpty) {
    return;
  }

  String eventIdsStr = getCommaSeparatedQuotedStrs(eventIds);

  String getEventRequest = '["REQ","event_${eventIds.length}",{"ids":[$eventIdsStr]}]';
  if (gDebug > 0) log.info('sending $getEventRequest');

  for (var url in serverUrls) {
    relays.sendRequest(url, getEventRequest);
  }
}

void sendRequest(Set<String> serverUrls, String request) {
  for (var url in serverUrls) {
    relays.sendRequest(url, request);
  }
}

Set<Event> getRecievedEvents() {
  return relays.rEvents;
}

void clearEvents() {
  relays.rEvents.clear();
  if (gDebug > 0) print('clearEvents(): returning');
}

void setRelaysIntialEvents(Set<Event> eventsFromFile) {
  for (var element in eventsFromFile) {
    relays.uniqueIdsRecieved.add(element.eventData.id);
  }
  relays.rEvents = eventsFromFile;
}
