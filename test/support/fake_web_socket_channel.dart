// Shared in-memory `WebSocketChannel` double for the long-lived realtime
// client suites (Supabase telemetry, Supabase presence, Rust presence).
//
// The production clients touch exactly four things on a channel:
//   * `channel.stream.listen(..., onError:, onDone:, cancelOnError: true)`
//   * `channel.sink.add(<json string>)`
//   * `channel.sink.close()`
//   * `channel.ready` (consumed with `.then(..., onError:)`)
// Only those are implemented here. Every other `WebSocketChannel` /
// `WebSocketSink` member is forwarded to `noSuchMethod`, which keeps this file
// free of the wider `StreamChannel` surface (and of `package:stream_channel`,
// which is only a transitive dependency of this app). Touching an
// unimplemented member throws `NoSuchMethodError`, which is the desired
// outcome: it means the client grew a dependency this double does not model.
//
// Nothing here opens a socket; a test drives the "server" side by hand.
import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

/// The sink half of [FakeWebSocketChannel]. Records every frame written by the
/// client and remembers whether the client closed it.
class FakeWebSocketSink implements WebSocketSink {
  /// Raw frames the client wrote, in write order.
  final List<String> sent = <String>[];

  final Completer<void> _done = Completer<void>();

  /// True once the client called `sink.close()`.
  bool closed = false;

  /// Set to make the next write throw, exercising the clients' write-failure
  /// path (`catch (_) => _handleDisconnect()`).
  bool failWrites = false;

  int? lastCloseCode;
  String? lastCloseReason;

  @override
  void add(dynamic data) {
    if (closed) {
      throw StateError('fake web socket sink written after close');
    }
    if (failWrites) {
      throw StateError('fake web socket write failure');
    }
    sent.add(data as String);
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) {
    lastCloseCode = closeCode;
    lastCloseReason = closeReason;
    closed = true;
    if (!_done.isCompleted) {
      _done.complete();
    }
    return _done.future;
  }

  @override
  Future<void> get done => _done.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One simulated socket.
///
/// The test drives the server side with [emitJson] / [emitRaw] / [emitError] /
/// [emitDone] and with [completeReady] / [failReady], and inspects the client
/// side through [decodedFrames], [sinkClosed] and [hasListener].
class FakeWebSocketChannel implements WebSocketChannel {
  FakeWebSocketChannel(this.uri);

  /// The URI the client asked the factory for.
  final Uri uri;

  final StreamController<dynamic> _incoming = StreamController<dynamic>();
  final Completer<void> _readyCompleter = Completer<void>();
  final FakeWebSocketSink _sink = FakeWebSocketSink();

  /// Raw frames the client wrote, in write order.
  List<String> get sent => _sink.sent;

  /// [sent], JSON-decoded. Every frame these clients write is a JSON object.
  List<Map<String, dynamic>> get decodedFrames => <Map<String, dynamic>>[
    for (final raw in _sink.sent) jsonDecode(raw) as Map<String, dynamic>,
  ];

  /// True once the client closed the write half of this socket.
  bool get sinkClosed => _sink.closed;

  /// True while the client still holds a live subscription to this socket.
  /// Goes false as soon as the client cancels, which is what "no leaked
  /// stream subscription" means for these clients.
  bool get hasListener => _incoming.hasListener;

  /// True once the client's `ready` future has been settled by the test.
  bool get readyCompleted => _readyCompleter.isCompleted;

  set failWrites(bool value) => _sink.failWrites = value;

  /// Delivers a raw frame. Use a non-`String` value to exercise the clients'
  /// `if (raw is! String) return;` guard.
  void emitRaw(Object? frame) => _incoming.add(frame);

  /// Delivers `frame` as the JSON text a Realtime server would send.
  void emitJson(Map<String, Object?> frame) => _incoming.add(jsonEncode(frame));

  /// Delivers a transport error on the read half (drops the connection).
  void emitError([Object error = 'fake web socket transport failure']) =>
      _incoming.addError(error);

  /// Ends the read half cleanly (server hung up).
  void emitDone() {
    unawaited(_incoming.close());
  }

  /// Settles `channel.ready` successfully (handshake completed).
  void completeReady() {
    if (!_readyCompleter.isCompleted) {
      _readyCompleter.complete();
    }
  }

  /// Settles `channel.ready` with an error (handshake failed).
  ///
  /// Safe only for a channel the client actually opened: the clients always
  /// attach a `ready` error handler at open time, so the error is observed
  /// rather than surfacing as an unhandled asynchronous error.
  void failReady([Object error = 'fake web socket handshake failure']) {
    if (!_readyCompleter.isCompleted) {
      _readyCompleter.completeError(error);
    }
  }

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  FakeWebSocketSink get sink => _sink;

  @override
  Future<void> get ready => _readyCompleter.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A `*WebSocketFactory` stand-in that hands out [FakeWebSocketChannel]s and
/// records every connection attempt.
///
/// Pass [connect] straight to a client's `channelFactory` parameter.
class FakeWebSocketTransport {
  /// Every URI the client asked for, including attempts rejected by
  /// [connectError].
  final List<Uri> requestedUris = <Uri>[];

  /// Every channel actually handed to the client, in open order.
  final List<FakeWebSocketChannel> channels = <FakeWebSocketChannel>[];

  /// When non-null, the next [connect] throws this instead of returning a
  /// channel, exercising the clients' synchronous factory-failure path. It is
  /// cleared after one use.
  Object? connectError;

  /// Number of sockets the client actually opened.
  int get openCount => channels.length;

  /// The most recently opened socket.
  FakeWebSocketChannel get last => channels.last;

  FakeWebSocketChannel connect(Uri uri) {
    requestedUris.add(uri);
    final failure = connectError;
    if (failure != null) {
      connectError = null;
      throw failure;
    }
    final channel = FakeWebSocketChannel(uri);
    channels.add(channel);
    return channel;
  }
}
