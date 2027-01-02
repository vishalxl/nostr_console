import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:web_socket_channel/io.dart';

/// Message protocol between the main (menu/UI) isolate and the relay isolate.
///
/// Isolates do not share memory, so no socket, Event object or global variable
/// can be passed between them. Only immutable/sendable messages go over the ports:
///
///   main -> worker : {type: 'send',    relayUrl: String, request: String}
///                    {type: 'ack'}
///                    {type: 'closeAll'}
///                    {type: 'shutdown'}
///   worker -> main : {type: 'ready',   sendPort: SendPort}
///                    {type: 'batch',   relayUrl: String, events: List<String>} (raw EVENT json)
///                    {type: 'event',   relayUrl: String, data: String}  (single-event fallback)
///                    {type: 'status',  relayUrl: String, connected: bool, reason: String?}
///                    {type: 'notice',  relayUrl: String, message: String}
///                    {type: 'ok',      relayUrl: String, eventId: String, accepted: bool, reason: String}
///                    {type: 'eose',    relayUrl: String, subscriptionId: String}
///                    {type: 'shutdown'}
///
/// The worker keeps every WebSocket connection and runs its own event loop, so
/// the main isolate never reads a relay socket directly. Raw JSON strings are
/// handed back to the main isolate, which reconstructs Event objects with the
/// existing Event.fromJson and merges them into the Store.
const String kRelayCmdSend = 'send';
const String kRelayCmdAck = 'ack';
const String kRelayCmdSeedIds = 'seedIds';
const String kRelayCmdCloseAll = 'closeAll';
const String kRelayCmdShutdown = 'shutdown';
const String kRelayMsgReady = 'ready';
const String kRelayMsgEvent = 'event';
const String kRelayMsgBatch = 'batch';
const String kRelayMsgStatus = 'status';
const String kRelayMsgNotice = 'notice';
const String kRelayMsgOk = 'ok';
const String kRelayMsgEose = 'eose';

// Backpressure limits: at most [kMaxInFlightBatches] batches of up to
// [kMaxBatchSize] events are handed to the main isolate before it acks them,
// and at most [kMaxQueuedBatches] batches are buffered in the worker.
const int kMaxBatchSize = 100;
const int kMaxInFlightBatches = 2;
const int kMaxQueuedBatches = 50;

typedef RelayEventCallback = void Function(String relayUrl, String rawJson);
typedef RelayEventBatchCallback = void Function(String relayUrl, List<String> rawEvents);
typedef RelayStatusCallback = void Function(String relayUrl, bool connected, String? reason);
typedef RelayNoticeCallback = void Function(String relayUrl, String rawFrame);
typedef RelayOkCallback = void Function(
    String relayUrl, String eventId, bool accepted, String reason);
typedef RelayEoseCallback = void Function(String relayUrl, String subscriptionId);

/// Main-isolate handle for the background relay isolate.
///
/// [send] and [closeAll] are synchronous so existing callers in relays.dart keep
/// working unchanged; commands issued before the worker has sent its command
/// port are queued and flushed as soon as it is ready.
class RelayIsolate {
  RelayIsolate({
    required this.onEvent,
    this.onEventBatch,
    this.onStatus,
    this.onNotice,
    this.onOk,
    this.onEose,
    this.debug = 0,
    int Function()? debugProvider,
  }) : _debugProvider = debugProvider;

  final RelayEventCallback onEvent;
  final RelayEventBatchCallback? onEventBatch;
  final RelayStatusCallback? onStatus;
  final RelayNoticeCallback? onNotice;
  final RelayOkCallback? onOk;
  final RelayEoseCallback? onEose;
  final int debug;
  final int Function()? _debugProvider;

  ReceivePort? _eventPort;
  StreamSubscription<dynamic>? _subscription;
  SendPort? _commandPort;
  Isolate? _isolate;
  Future<void>? _startFuture;
  final Completer<void> _readyCompleter = Completer<void>();
  final List<Map<String, dynamic>> _pendingCommands = <Map<String, dynamic>>[];

  /// Spawns the relay isolate (once) and completes when it is ready to accept commands.
  Future<void> start() {
    if (_commandPort != null) return Future<void>.value();
    if (_startFuture != null) return _readyCompleter.future;

    _eventPort ??= ReceivePort();
    _subscription ??= _eventPort!.listen(_handleMessage);

    final config = <String, dynamic>{
      'eventPort': _eventPort!.sendPort,
      'debug': _debugProvider?.call() ?? debug,
    };

    // The entry point must be a top-level (or static) function; closures are
    // not sendable across isolates.
    _startFuture = Isolate.spawn(_relayWorkerEntry, config)
        .then((Isolate isolate) {
          _isolate = isolate;
        })
        .catchError((Object error, StackTrace stackTrace) {
          _startFuture = null;
          final int currentDebug = _debugProvider?.call() ?? debug;
          if (currentDebug > 0) print('Could not start relay isolate: $error');
        });
    return _readyCompleter.future;
  }

  /// Sends a raw REQ/EVENT string to one relay via the worker isolate.
  void send(String relayUrl, String request) {
    if (relayUrl.isEmpty) return;
    _sendCommand(<String, dynamic>{
      'type': kRelayCmdSend,
      'relayUrl': relayUrl,
      'request': request,
    });
  }

  /// Seeds the worker's event-ID dedup set with IDs already loaded from the
  /// local events file, so relays don't resend events we already have.
  void seedEventIds(Set<String> ids) {
    if (ids.isEmpty) return;
    _sendCommand(<String, dynamic>{
      'type': kRelayCmdSeedIds,
      'ids': ids.toList(),
    });
  }

  /// Closes all relay sockets in the worker (used when resetting subscriptions).
  void closeAll() {
    _sendCommand(<String, dynamic>{'type': kRelayCmdCloseAll});
  }

  /// Stops the worker and releases the main-side ReceivePort.
  Future<void> shutdown() async {
    if (_startFuture != null) {
      await _startFuture;
      // Let the worker's 'ready' message land before sending shutdown.
      for (int i = 0; i < 5 && _commandPort == null; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    final port = _commandPort;
    if (port != null) {
      port.send(<String, dynamic>{'type': kRelayCmdShutdown});
    }
    _pendingCommands.clear();
    await _subscription?.cancel();
    _subscription = null;
    _eventPort?.close();
    _eventPort = null;
    _commandPort = null;
    _isolate?.kill();
    _isolate = null;
    _startFuture = null;
    if (!_readyCompleter.isCompleted) _readyCompleter.complete();
  }

  void _sendCommand(Map<String, dynamic> command) {
    start();
    final port = _commandPort;
    if (port != null) {
      port.send(command);
    } else {
      _pendingCommands.add(command);
    }
  }

  void _handleMessage(dynamic message) {
    if (message is! Map) return;
    switch (message['type']) {
      case kRelayMsgReady:
        _commandPort = message['sendPort'] as SendPort;
        for (final command in _pendingCommands) {
          _commandPort!.send(command);
        }
        _pendingCommands.clear();
        if (!_readyCompleter.isCompleted) _readyCompleter.complete();
        break;
      case kRelayMsgEvent:
        onEvent(message['relayUrl'] as String, message['data'] as String);
        break;
      case kRelayMsgBatch:
        final String relayUrl = message['relayUrl'] as String;
        final List<dynamic> rawEvents =
            (message['events'] as List<dynamic>?) ?? <dynamic>[];
        final List<String> events = <String>[];
        for (final dynamic raw in rawEvents) {
          if (raw is String) events.add(raw);
        }
        final RelayEventBatchCallback? batchHandler = onEventBatch;
        if (batchHandler != null) {
          batchHandler(relayUrl, events);
        } else {
          for (final String raw in events) {
            onEvent(relayUrl, raw);
          }
        }
        // Credit-based backpressure: allow the worker to send the next batch.
        _sendCommand(<String, dynamic>{'type': kRelayCmdAck, 'isEventBatch': true});
        break;
      case kRelayMsgStatus:
        onStatus?.call(
          message['relayUrl'] as String,
          message['connected'] as bool,
          message['reason'] as String?,
        );
        break;
      case kRelayMsgNotice:
        onNotice?.call(
          message['relayUrl'] as String,
          message['message'] as String,
        );
        break;
      case kRelayMsgOk:
        onOk?.call(
          message['relayUrl'] as String,
          message['eventId'] as String,
          message['accepted'] as bool,
          (message['reason'] as String?) ?? '',
        );
        break;
      case kRelayMsgEose:
        onEose?.call(
          message['relayUrl'] as String,
          message['subscriptionId'] as String,
        );
        break;
      case kRelayCmdShutdown:
        _eventPort?.close();
        break;
    }
  }
}

// ---------------------------------------------------------------------------
// Worker isolate: all WebSocket I/O happens here.
// ---------------------------------------------------------------------------

void _relayWorkerEntry(Map<String, dynamic> config) {
  final SendPort eventPort = config['eventPort'] as SendPort;
  final int debug = (config['debug'] as int?) ?? 0;
  final worker = _RelayWorker(eventPort: eventPort, debug: debug);

  final ReceivePort commandPort = ReceivePort();
  commandPort.listen((dynamic message) {
    if (message is Map<String, dynamic>) {
      worker.handleCommand(message);
    }
  });

  eventPort.send(<String, dynamic>{
    'type': kRelayMsgReady,
    'sendPort': commandPort.sendPort,
  });
}

class _WorkerRelay {
  _WorkerRelay(this.url, this.channel);

  final String url;
  final IOWebSocketChannel channel;
}

// Messages queued for delivery to the main isolate. Event batches consume a
// credit (acked by main); control frames (EOSE/OK/NOTICE) are queued in the
// same FIFO so EOSE can never overtake events from earlier batches.
class _QueuedMessage {
  _QueuedMessage(this.message, {this.isEventBatch = false});

  final Map<String, dynamic> message;
  final bool isEventBatch;
}

class _RelayWorker {
  _RelayWorker({required SendPort eventPort, required this.debug})
      : _eventPort = eventPort;

  final SendPort _eventPort;
  final int debug;
  final Map<String, _WorkerRelay> _relays = <String, _WorkerRelay>{};
  final Map<String, Future<bool>> _pendingConnections = <String, Future<bool>>{};
  final Set<String> _seenEventIds = <String>{};

  // Bounded batch queue for credit-based flow control to the main isolate.
  final Map<String, List<String>> _currentBatch = <String, List<String>>{};
  final List<_QueuedMessage> _batchQueue = <_QueuedMessage>[];
  Timer? _flushTimer;
  int _inFlightBatches = 0;
  int _droppedEvents = 0;

  /// Incremented on every reset/shutdown so in-flight connection attempts from
  /// an earlier subscription generation cannot open sockets afterwards.
  int _generation = 0;

  void handleCommand(Map<String, dynamic> command) {
    switch (command['type']) {
      case kRelayCmdSend:
        _send(command['relayUrl'] as String, command['request'] as String);
        break;
      case kRelayCmdAck:
        if ((command['isEventBatch'] as bool? ?? true) && _inFlightBatches > 0) {
          _inFlightBatches--;
        }
        _pumpBatches();
        break;
      case kRelayCmdSeedIds:
        final dynamic ids = command['ids'];
        if (ids is List<dynamic>) {
          for (final dynamic id in ids) {
            if (id is String) _seenEventIds.add(id);
          }
        }
        break;
      case kRelayCmdCloseAll:
        _closeAll();
        break;
      case kRelayCmdShutdown:
        _closeAll();
        Isolate.exit(_eventPort, <String, dynamic>{'type': kRelayCmdShutdown});
    }
  }

  void _send(String relayUrl, String request) {
    if (relayUrl.isEmpty) return;
    final existing = _relays[relayUrl];
    if (existing != null) {
      _write(existing, request);
      return;
    }

    // Several REQs are often sent to the same relay in quick succession; share
    // a single connection attempt instead of opening as many sockets as REQs.
    final generation = _generation;
    final connection = _pendingConnections.putIfAbsent(
      relayUrl,
      () => _connect(relayUrl, generation),
    );
    connection.then((bool ok) {
      if (_pendingConnections[relayUrl] == connection) {
        _pendingConnections.remove(relayUrl);
      }
      if (!ok || generation != _generation) return;
      final relay = _relays[relayUrl];
      if (relay != null) _write(relay, request);
    });
  }

  Future<bool> _connect(String relayUrl, int generation) async {
    IOWebSocketChannel channel;
    try {
      channel = IOWebSocketChannel.connect(relayUrl);
      await channel.ready;
    } catch (error) {
      if (generation == _generation) {
        _reportStatus(relayUrl, false, error.toString());
      }
      return false;
    }

    if (generation != _generation) {
      _closeChannel(channel);
      return false;
    }

    final relay = _WorkerRelay(relayUrl, channel);
    _relays[relayUrl] = relay;
    _reportStatus(relayUrl, true, null);

    channel.stream.listen(
      (dynamic data) => _onMessage(relayUrl, data),
      onError: (Object error, StackTrace stackTrace) {
        if (generation == _generation) {
          _reportStatus(relayUrl, false, error.toString());
          _drop(relayUrl);
        }
      },
      onDone: () {
        if (generation == _generation) {
          _reportStatus(relayUrl, false, 'connection closed');
          _drop(relayUrl);
        }
      },
      cancelOnError: true,
    );
    return true;
  }

  void _write(_WorkerRelay relay, String request) {
    try {
      relay.channel.sink.add(request);
    } catch (error) {
      if (debug > 0) print('Error sending to ${relay.url}: $error');
      _reportStatus(relay.url, false, error.toString());
      _drop(relay.url);
    }
  }

  void _onMessage(String relayUrl, dynamic data) {
    if (data is! String) return;
    dynamic json;
    try {
      json = jsonDecode(data);
    } catch (_) {
      return;
    }
    if (json is! List || json.isEmpty) return;
    final frameType = json[0];

    // Relays report rejected subscriptions (CLOSE), warnings (NOTICE) and
    // NIP-42 auth challenges (AUTH). Forward the first two so the UI can show
    // why a relay returned no events instead of silently looking empty.
    if (frameType == 'CLOSE' || frameType == 'NOTICE') {
      _enqueueControl(<String, dynamic>{
        'type': kRelayMsgNotice,
        'relayUrl': relayUrl,
        'message': data,
      });
      return;
    }
    if (frameType == 'EOSE' && json.length >= 2 && json[1] is String) {
      // Flush any partial event batch for this relay before queueing EOSE so
      // EOSE can never reach main before the events it concludes.
      _flushRelayBatch(relayUrl);
      _enqueueControl(<String, dynamic>{
        'type': kRelayMsgEose,
        'relayUrl': relayUrl,
        'subscriptionId': json[1],
      });
      return;
    }
    if (frameType == 'OK' && json.length >= 4) {
      _enqueueControl(<String, dynamic>{
        'type': kRelayMsgOk,
        'relayUrl': relayUrl,
        'eventId': json[1],
        'accepted': json[2] == true,
        'reason': json[3] is String ? json[3] : '',
      });
      return;
    }
    if (frameType != 'EVENT' || json.length < 3) return;
    final eventBody = json[2];
    if (eventBody is! Map || eventBody['id'] is! String) return;

    // Skip duplicates from other relays before crossing the isolate boundary.
    final eventId = eventBody['id'] as String;
    if (!_seenEventIds.add(eventId)) return;

    _enqueueEvent(relayUrl, data);
  }

  void _enqueueEvent(String relayUrl, String data) {
    final List<String> batch =
        _currentBatch.putIfAbsent(relayUrl, () => <String>[]);
    batch.add(data);
    if (batch.length >= kMaxBatchSize) {
      _flushRelayBatch(relayUrl);
    } else {
      // Flush partial batches promptly without spinning a timer per event.
      _flushTimer ??= Timer.periodic(
          const Duration(milliseconds: 50), (_) => _flushAllBatches());
    }
  }

  void _flushAllBatches() {
    for (final String url in _currentBatch.keys.toList()) {
      _flushRelayBatch(url);
    }
  }

  void _flushRelayBatch(String relayUrl) {
    final List<String>? events = _currentBatch.remove(relayUrl);
    if (events == null || events.isEmpty) return;
    if (_batchQueue.length >= kMaxQueuedBatches) {
      _batchQueue.removeAt(0);
      _droppedEvents += events.length;
      if (debug > 0) {
        print('Relay event backlog full; dropped $_droppedEvents events.');
      }
    }
    _batchQueue.add(_QueuedMessage(<String, dynamic>{
      'type': kRelayMsgBatch,
      'relayUrl': relayUrl,
      'events': events,
    }, isEventBatch: true));
    _pumpBatches();
  }

  void _enqueueControl(Map<String, dynamic> message) {
    if (_batchQueue.length >= kMaxQueuedBatches) {
      _batchQueue.removeAt(0);
    }
    _batchQueue.add(_QueuedMessage(message));
    _pumpBatches();
  }

  void _pumpBatches() {
    while (_inFlightBatches < kMaxInFlightBatches && _batchQueue.isNotEmpty) {
      final _QueuedMessage item = _batchQueue.removeAt(0);
      if (item.isEventBatch) _inFlightBatches++;
      _eventPort.send(item.message);
    }
  }

  void _reportStatus(String relayUrl, bool connected, String? reason) {
    _eventPort.send(<String, dynamic>{
      'type': kRelayMsgStatus,
      'relayUrl': relayUrl,
      'connected': connected,
      'reason': reason,
    });
  }

  void _drop(String relayUrl) {
    final relay = _relays.remove(relayUrl);
    if (relay != null) _closeChannel(relay.channel);
  }

  void _closeChannel(IOWebSocketChannel channel) {
    try {
      channel.sink.close().catchError((Object error, StackTrace stackTrace) {});
    } catch (_) {}
  }

  void _closeAll() {
    _generation++;
    _pendingConnections.clear();
    for (final relayUrl in _relays.keys.toList()) {
      _drop(relayUrl);
    }
    _seenEventIds.clear();
    _flushTimer?.cancel();
    _flushTimer = null;
    _currentBatch.clear();
    _batchQueue.clear();
    _inFlightBatches = 0;
  }
}
