import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:rxdart/rxdart.dart';
import 'package:web_socket_channel/status.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../events.dart';
import '../exceptions.dart';
import '../message.dart';
import '../message_codec.dart';
import '../message_serializer.dart';
import '../socket_options.dart';
import '../transport/long_poll.dart';
import '../transport/session_store.dart';
import '../transport/session_store_stub.dart'
    if (dart.library.js_interop) '../transport/session_store_web.dart';
import '../transport/transport.dart';
import '../transport/websocket_available.dart'
    if (dart.library.js_interop) '../transport/websocket_available_web.dart';
import 'event.dart';
import 'state.dart';

Future<Uri> _buildMountPoint(
  Uri serverUri,
  PhoenixSocketOptions options,
) async {
  final params = await options.getParams();
  final queryParams = serverUri.queryParameters.entries.toList()
    ..addAll(params.entries.toList());
  return serverUri.replace(
    queryParameters: Map.fromEntries(queryParams),
  );
}

class ConnectionManager {
  ConnectionManager({
    required String serverUri,
    String loggerName = 'phoenix_socket.ConnectionManager',
    WebSocketChannel Function(Uri uri)? webSocketChannelFactory,
    http.Client Function()? httpClientFactory,
  })  : _logger = Logger(loggerName),
        _uri = Uri.parse(serverUri),
        _webSocketChannelFactory = webSocketChannelFactory,
        _httpClientFactory = httpClientFactory ?? http.Client.new {
    _openStream =
        _stateStreamController.stream.whereType<PhoenixSocketOpenEvent>();

    _closeStream =
        _stateStreamController.stream.whereType<PhoenixSocketCloseEvent>();

    _errorStream =
        _stateStreamController.stream.whereType<PhoenixSocketErrorEvent>();

    _eventSubject.stream.asyncMap(_handleEvent).listen((result) {
      final (event, newState, generation) = result;
      if (newState == null || !_isActive(generation)) {
        _logger.fine(() => 'Ignored event $event');
        return;
      }

      final previousState = currentState;
      onState(event, previousState, newState);
    });
  }

  final Logger _logger;
  final Uri _uri;
  Uri? _lastConnectionUri;

  String get endpoint => _uri.toString();
  Uri get mountPoint => _lastConnectionUri ?? _uri;

  PhoenixSocketOptions? _options;
  MessageCodec _serializer = const MessageSerializer();
  int _generation = 0;
  int _transportEpoch = 0;
  bool _disposed = false;
  final Set<Completer<dynamic>> _cancellations = {};
  Completer<void>? _pendingConnection;
  PhoenixTransport? _activeTransport;
  final Map<PhoenixTransport, StreamSubscription<dynamic>> _subscriptions = {};
  final Map<PhoenixTransport, Timer> _readyTimeouts = {};
  final Map<PhoenixTransport, Timer> _fallbackTimers = {};
  PhoenixSocketTransport _transport = PhoenixSocketTransport.webSocket;
  PhoenixSocketTransport get transport => _transport;
  PhoenixSocketSessionStore? _sessionStorage;
  bool _sessionReadable = false;
  bool _primaryPassedHealthCheck = false;
  bool _fellBack = false;
  bool _fallbackEstablished = false;
  bool _fallbackFromInstability = false;
  bool _fallbackFromOpeningFailures = false;
  int _consecutiveWebSocketOpeningFailures = 0;
  static const _openingFailureLimit = 3;
  int _unstableWebSocketConnections = 0;
  Timer? _stabilityTimer;
  bool _stabilityWindowElapsed = false;
  bool _webSocketHealthy = false;
  bool _webSocketStable = false;
  static const _fallbackSessionKey = 'phx:fallback:LongPoll';

  bool _isActive(int generation) => !_disposed && generation == _generation;

  final WebSocketChannel Function(Uri uri)? _webSocketChannelFactory;
  final http.Client Function() _httpClientFactory;
  final StreamController<(ConnectionEvent, int)> _eventSubject =
      StreamController();

  final StreamController<Message> _receiveStreamController =
      StreamController.broadcast();

  final BehaviorSubject<ConnectionState> _state =
      BehaviorSubject.seeded(DisconnectedState());

  final BehaviorSubject<PhoenixSocketEvent> _stateStreamController =
      BehaviorSubject();

  ConnectionState get currentState => _state.value;

  ValueStream<ConnectionState> get stateStream => _state.stream;

  late Stream<PhoenixSocketOpenEvent> _openStream;
  late Stream<PhoenixSocketCloseEvent> _closeStream;
  late Stream<PhoenixSocketErrorEvent> _errorStream;

  Stream<Message> get messageStream => _receiveStreamController.stream;
  Stream<Message> get topicStream => _receiveStreamController.stream
      .where((m) => m.topic != null && m.topic!.isNotEmpty);

  /// Stream of [PhoenixSocketOpenEvent] being produced whenever
  /// the connection is open.
  Stream<PhoenixSocketOpenEvent> get openStream => _openStream;

  /// Stream of [PhoenixSocketCloseEvent] being produced whenever
  /// the connection closes.
  Stream<PhoenixSocketCloseEvent> get closeStream => _closeStream;

  /// Stream of [PhoenixSocketErrorEvent] being produced in
  /// the lifetime of the [PhoenixSocket].
  Stream<PhoenixSocketErrorEvent> get errorStream => _errorStream;

  String get nextRef => switch (currentState) {
        ConnectedState(:final nextRef) ||
        ConnectingState(:final nextRef) ||
        ReconnectingState(:final nextRef) =>
          '$nextRef',
        _ => '0',
      };

  Future<void> connect(PhoenixSocketOptions options) {
    if (_disposed) {
      return Future.error(ConnectionManagerClosedError(
        message: 'ConnectionManager was disposed',
      ));
    }
    if (_pendingConnection case final pending?) {
      return pending.future;
    }
    final stability = options.webSocketStability;
    if (stability != null &&
        (stability.maxUnstableConnections <= 0 ||
            stability.minimumUptime <= Duration.zero)) {
      return Future.error(ArgumentError(
          'WebSocket stability requires a positive failure budget and minimum uptime'));
    }
    late Completer<void> returnedCompleter;

    switch (currentState) {
      case DisconnectedState():
        returnedCompleter = Completer<void>();
        _pendingConnection = returnedCompleter;
        _add(
          Connect(
            options: options,
            completer: returnedCompleter,
          ),
        );

      case ConnectingState(:final completer) ||
            ReconnectingState(:final completer):
        returnedCompleter = completer;

      case ConnectedState():
        return Future.value();
    }

    return returnedCompleter.future;
  }

  Future<Message> waitForMessage(Message message) {
    if (_disposed) {
      return Future.error(ConnectionManagerClosedError(
        message: 'ConnectionManager was disposed',
      ));
    }
    final completer = Completer<Message>();
    _add(
      WaitFor(
        messageRef: message.ref!,
        completer: completer,
      ),
    );
    return completer.future;
  }

  void sendMessage(Message message) {
    _add(Send(
      message: message,
    ));
  }

  Null _waitForMessage(
    String messageRef, {
    required Completer<Message> completer,
  }) {
    switch (currentState) {
      case ConnectedState(:final pendingMessages):
        final existingFuture = pendingMessages[messageRef];
        if (existingFuture == null) {
          pendingMessages[messageRef] = completer;
        } else {
          completer.complete(existingFuture.future);
        }
        break;

      case ConnectingState(:final queuedMessages) ||
            ReconnectingState(:final queuedMessages):
        for (final (i, (queuedMessage, existingCompleter))
            in queuedMessages.indexed) {
          if (queuedMessage.ref == messageRef) {
            if (existingCompleter != null) {
              completer.complete(existingCompleter.future);
            } else {
              queuedMessages
                  .replaceRange(i, i + 1, [(queuedMessage, completer)]);
            }
            return null;
          }
        }

        if (!completer.isCompleted) {
          completer.completeError(
            ArgumentError(
              "Message hasn't been sent using this socket.",
            ),
          );
        }
        break;

      default:
        completer.completeError(
          StateError(
            "Socket is closed so there is no message to wait for.",
          ),
        );
    }
    return null;
  }

  Null _sendMessage(
    Message message, {
    required Completer<Message>? completer,
    ConnectionState? state,
  }) {
    if (state != null && !identical(state, currentState)) {
      if (completer != null && !completer.isCompleted) {
        completer.completeError(SocketClosedError(
          message: 'Socket closed before its queued message was sent',
          socketClosed: PhoenixSocketCloseEvent(),
        ));
      }
      return null;
    }
    switch (state ?? currentState) {
      case ConnectedState(channel: final channel, :final pendingMessages):
        if (completer != null) {
          pendingMessages[message.ref!] = completer;
        }
        try {
          channel.send(_encodeMessage(message));
        } catch (error, stackTrace) {
          if (completer != null && !completer.isCompleted) {
            pendingMessages.remove(message.ref);
            completer.completeError(error, stackTrace);
          }
          _add(ChannelError(
              channel: channel, error: error, stackTrace: stackTrace));
        }
        break;

      case ConnectingState(:final queuedMessages) ||
            ReconnectingState(:final queuedMessages):
        queuedMessages.add((message, completer));
        break;

      default:
        completer?.completeError(
          PhoenixException(
            message: 'Cannot send message while disconnected',
            socketClosed: PhoenixSocketCloseEvent(),
          ),
        );
    }
    return null;
  }

  void close({
    int? code,
    String? reason,
  }) {
    if (_disposed) return;
    _unstableWebSocketConnections = 0;
    _consecutiveWebSocketOpeningFailures = 0;
    _stopStabilityTracking();
    _generation++;
    for (final cancellation in _cancellations) {
      cancellation.complete();
    }
    _cancellations.clear();
    final oldState = currentState;
    final channel = _activeTransport;
    onState(
      ChannelClosed(code: code, reason: reason, channel: channel),
      oldState,
      DisconnectedState(),
    );
    if (oldState case ConnectedState(:final heartbeatTimeout)) {
      heartbeatTimeout?.cancel();
    }
    if (channel != null) _closeChannel(channel, code, reason);
    final error = SocketClosedError(
      message: 'ConnectionManager was closed',
      socketClosed: PhoenixSocketCloseEvent(reason: reason, code: code),
    );
    final pendingConnection = _pendingConnection;
    _pendingConnection = null;
    if (pendingConnection != null && !pendingConnection.isCompleted) {
      pendingConnection.completeError(error);
    }

    final pendingCompleters = switch (oldState) {
      ConnectedState(:final pendingMessages) =>
        pendingMessages.entries.map((pair) => pair.value),
      ConnectingState(:final queuedMessages) ||
      ReconnectingState(:final queuedMessages) =>
        queuedMessages.map((pair) => pair.$2),
      _ => Iterable<Completer>.empty(),
    };

    for (final completer in pendingCompleters) {
      if (completer?.isCompleted ?? true) {
        continue;
      }
      completer?.completeError(error);
    }
    switch (oldState) {
      case ConnectedState(:final pendingMessages):
        pendingMessages.clear();
      case ConnectingState(:final queuedMessages):
        queuedMessages.clear();
      case DisconnectedState():
    }
  }

  void dispose() {
    if (_disposed) return;
    close();
    _disposed = true;

    _receiveStreamController.close();
    _stateStreamController.close();
    _eventSubject.close();
    _state.close();
  }

  bool isDisposed() => _disposed;

  void onEvent(ConnectionEvent event) {
    _logger.fine(() => 'Handling event $event');
  }

  @mustCallSuper
  void onState(
    ConnectionEvent? event,
    ConnectionState previous,
    ConnectionState next,
  ) {
    _logger.fine(() => 'Moving to state $next');
    if (!_state.isClosed) _state.add(next);

    switch (next) {
      case ConnectedState():
        _addStateEvent(
          PhoenixSocketOpenEvent(),
        );

      case DisconnectedState():
        if (event case ChannelError(:final error)) {
          _addStateEvent(
            PhoenixSocketCloseEvent(
              reason: error.toString(),
            ),
          );
        } else if (event case ChannelClosed(:final code, :final reason)) {
          _addStateEvent(
            PhoenixSocketCloseEvent(code: code, reason: reason),
          );
        }

      case _:
        if (event case ChannelError(:final error, :final stackTrace)) {
          _addStateEvent(
            PhoenixSocketErrorEvent(
              error: error,
              stacktrace: stackTrace,
            ),
          );
        }
    }
  }

  Future<(ConnectionEvent, ConnectionState?, int)> _handleEvent(
    (ConnectionEvent, int) queuedEvent,
  ) async {
    final (event, generation) = queuedEvent;
    if (!_isActive(generation)) {
      if (event case WaitFor(:final completer)) {
        completer.completeError(SocketClosedError(
          message:
              'ConnectionManager was closed before waiting for the message',
          socketClosed: PhoenixSocketCloseEvent(),
        ));
      }
      return (event, null, generation);
    }
    onEvent(event);

    return (
      event,
      switch (event) {
        Connect(options: final options, :final completer) =>
          await _connect(options, completer, generation),
        Disconnect(:final code, :final reason) => await _disconnect(
            PhoenixSocketCloseEvent(
              reason: reason,
              code: code,
            ),
          ),
        ChannelClosed(channel: final channel) => await _channelClosed(channel),
        ChannelError(:final channel, :final error, :final stackTrace) =>
          await _channelError(channel, error, stackTrace),
        ChannelReady(channel: final channel) => await _channelReady(channel),
        ReceiveMessage(:final payload, :final channel) =>
          _receiveMessage(channel, payload),
        Send(:final message) => _sendMessage(message, completer: null),
        WaitFor(:final messageRef, :final completer) =>
          _waitForMessage(messageRef, completer: completer),
        TransportFallback(:final channel) =>
          await _fallback(channel, generation),
      },
      generation,
    );
  }

  void _add(ConnectionEvent event) {
    if (!_eventSubject.isClosed) {
      _eventSubject.add((event, _generation));
    }
  }

  Future<PhoenixTransport?> _createChannel(int generation) async {
    final mountPoint = await _untilCancelled(
      _buildMountPoint(_uri, _options!),
      generation,
    );
    if (!_isActive(generation) || mountPoint == null) return null;
    _refreshTransport();
    final authToken = _options!.dynamicAuthToken?.call() ?? _options!.authToken;
    if (!_isActive(generation)) return null;
    String? encodedAuthToken;
    if (_transport == PhoenixSocketTransport.webSocket &&
        _webSocketChannelFactory == null &&
        authToken != null &&
        authToken.isNotEmpty) {
      encodedAuthToken =
          base64Encode(latin1.encode(authToken)).replaceAll('=', '');
      // Phoenix 1.8.15 decodes standard Base64 despite its base64url prefix.
      // '/' is forbidden in a WebSocket subprotocol; HTTP preserves the token.
      if (encodedAuthToken.contains('/')) {
        _transport = PhoenixSocketTransport.longPolling;
        _consecutiveWebSocketOpeningFailures = 0;
      }
    }
    PhoenixTransport channel;
    if (_transport == PhoenixSocketTransport.longPolling) {
      channel = _createLongPoll(mountPoint, authToken);
    } else {
      final protocols = encodedAuthToken == null
          ? null
          : [
              'phoenix',
              'base64url.bearer.phx.$encodedAuthToken',
            ];
      try {
        channel = WebSocketTransport(
            _webSocketChannelFactory?.call(mountPoint) ??
                WebSocketChannel.connect(mountPoint, protocols: protocols));
        _lastConnectionUri = mountPoint;
      } catch (_) {
        if (!_isActive(generation)) rethrow;
        _recordWebSocketOpeningFailure();
        if (!_fallbackEnabled || _primaryPassedHealthCheck) rethrow;
        _transport = PhoenixSocketTransport.longPolling;
        _fellBack = true;
        _fallbackEstablished = false;
        channel = _createLongPoll(mountPoint, authToken);
      }
    }
    _activeTransport = channel;
    _transportEpoch++;
    if (!_isActive(generation)) {
      _closeChannel(channel);
      return null;
    }
    try {
      _subscriptions[channel] = channel.stream.listen(
        (message) {
          if (!_isActive(generation)) return;
          _add(
            ReceiveMessage(
              channel: channel,
              payload: message,
            ),
          );
        },
        cancelOnError: false,
        onError: (error, stackTrace) {
          if (!_isActive(generation)) return;
          _add(
            ChannelError(
              channel: channel,
              error: error,
              stackTrace: stackTrace,
            ),
          );
        },
        onDone: () {
          if (!_isActive(generation)) return;
          _add(
            ChannelClosed(
              channel: channel,
              code: channel.closeCode,
              reason: channel.closeReason,
            ),
          );
        },
      );
      // Long polling has its own per-request timeout, just like the JS client.
      final readyTimeout = channel.skipHeartbeat ||
              (_fallbackEnabled && !_primaryPassedHealthCheck)
          ? null
          : Timer(_options!.timeout, () {
              if (!_isActive(generation)) return;
              _add(ChannelError(
                channel: channel,
                error: TimeoutException(
                    'WebSocket handshake timed out', _options!.timeout),
                stackTrace: StackTrace.current,
              ));
            });
      if (readyTimeout != null) _readyTimeouts[channel] = readyTimeout;
      _scheduleFallback(channel, generation);
      channel.ready.then((_) {
        readyTimeout?.cancel();
        _readyTimeouts.remove(channel);
        if (_isActive(generation) && identical(_activeTransport, channel)) {
          _add(ChannelReady(channel: channel));
        }
      }, onError: (Object error, StackTrace stackTrace) {
        readyTimeout?.cancel();
        _readyTimeouts.remove(channel);
        if (_isActive(generation) && identical(_activeTransport, channel)) {
          _add(ChannelError(
              channel: channel, error: error, stackTrace: stackTrace));
        }
      });
    } catch (_) {
      _closeChannel(channel);
      rethrow;
    }

    return channel;
  }

  PhoenixLongPoll _createLongPoll(Uri mountPoint, String? authToken) {
    final channel = PhoenixLongPoll(mountPoint,
        timeout: _options!.longPollTimeout == Duration.zero
            ? const Duration(seconds: 20)
            : _options!.longPollTimeout,
        authToken: authToken,
        client: _httpClientFactory());
    _lastConnectionUri = channel.endpoint;
    return channel;
  }

  void _recordWebSocketOpeningFailure() {
    if (!_fallbackEnabled || !_primaryPassedHealthCheck) return;
    if (++_consecutiveWebSocketOpeningFailures >= _openingFailureLimit) {
      _primaryPassedHealthCheck = false;
      _fallbackFromOpeningFailures = true;
    }
  }

  void _closeChannel(PhoenixTransport channel, [int? code, String? reason]) {
    final generation = _generation;
    final epoch = _transportEpoch;
    if (identical(_activeTransport, channel)) {
      _activeTransport = null;
      _stopStabilityTracking();
    }
    _readyTimeouts.remove(channel)?.cancel();
    _fallbackTimers.remove(channel)?.cancel();
    _subscriptions.remove(channel)?.cancel();
    Future.sync(() => channel.close(code, reason)).then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        if (!_isActive(generation) ||
            epoch != _transportEpoch ||
            _pendingConnection != null) {
          return;
        }
        _addStateEvent(
            PhoenixSocketErrorEvent(error: error, stacktrace: stackTrace));
      },
    );
  }

  bool get _fallbackEnabled =>
      (_options?.longPollFallbackAfter?.inMicroseconds ?? 0) != 0;

  String? _getSession() {
    try {
      final value = _sessionStorage?.getItem(_fallbackSessionKey);
      _sessionReadable = _sessionStorage != null;
      return value;
    } on Object {
      _sessionReadable = false;
      return null;
    }
  }

  void _storeSession() {
    try {
      _sessionStorage?.setItem(_fallbackSessionKey, 'true');
    } on Object {
      // Unavailable optional storage must not interrupt the live connection.
    }
  }

  void _scheduleFallback(PhoenixTransport channel, int generation) {
    _fallbackTimers.remove(channel)?.cancel();
    if (channel.skipHeartbeat ||
        !_fallbackEnabled ||
        _primaryPassedHealthCheck) {
      return;
    }
    _fallbackTimers[channel] = Timer(_options!.longPollFallbackAfter!, () {
      if (_isActive(generation) && identical(_activeTransport, channel)) {
        _add(TransportFallback(channel));
      }
    });
  }

  void _stopStabilityTracking() {
    _stabilityTimer?.cancel();
    _stabilityTimer = null;
    _stabilityWindowElapsed = false;
    _webSocketHealthy = false;
    _webSocketStable = false;
  }

  void _startStabilityTracking(PhoenixTransport channel, int generation) {
    _stopStabilityTracking();
    final policy = _options!.webSocketStability;
    if (channel.skipHeartbeat || policy == null) return;
    _stabilityTimer = Timer(policy.minimumUptime, () {
      _stabilityTimer = null;
      if (!_isActive(generation) || !identical(_activeTransport, channel)) {
        return;
      }
      _stabilityWindowElapsed = true;
      _confirmWebSocketStability(channel);
    });
  }

  void _confirmWebSocketStability(PhoenixTransport channel) {
    if (!identical(_activeTransport, channel) || channel.skipHeartbeat) return;
    if (_stabilityWindowElapsed && _webSocketHealthy) {
      _webSocketStable = true;
      _unstableWebSocketConnections = 0;
    }
  }

  bool _fallbackBeforeHealthCheck(PhoenixTransport channel) {
    if (!_fallbackEnabled ||
        _primaryPassedHealthCheck ||
        channel.skipHeartbeat ||
        !identical(_activeTransport, channel)) {
      return false;
    }
    return currentState is ConnectingState;
  }

  Future<ConnectionState?> _fallback(PhoenixTransport channel, int generation,
      {bool unstable = false}) async {
    if (!_isActive(generation) ||
        (!unstable && _primaryPassedHealthCheck) ||
        !identical(_activeTransport, channel) ||
        channel.skipHeartbeat) {
      return null;
    }
    final oldState = currentState;
    final Completer<void> completer;
    final int startingRef;
    final int reconnectionAttempts;
    final List<(Message, Completer<Message>?)> queuedMessages;
    switch (oldState) {
      case ConnectingState():
        completer = oldState.completer;
        startingRef = oldState.currentRef;
        reconnectionAttempts = oldState.reconnectionAttempts;
        queuedMessages = oldState.queuedMessages;
      case ConnectedState():
        oldState.heartbeatTimeout?.cancel();
        final closed = PhoenixSocketCloseEvent(reason: 'transport fallback');
        _addStateEvent(closed);
        for (final pending in oldState.pendingMessages.values) {
          if (!pending.isCompleted) {
            pending.completeError(SocketClosedError(
                message: 'WebSocket replaced by long polling',
                socketClosed: closed));
          }
        }
        oldState.pendingMessages.clear();
        completer = Completer<void>();
        completer.future.ignore();
        _pendingConnection = completer;
        startingRef = oldState.currentRef;
        reconnectionAttempts = 0;
        queuedMessages = [];
      case DisconnectedState():
        return null;
    }
    _closeChannel(channel);
    _transport = PhoenixSocketTransport.longPolling;
    _fellBack = true;
    _fallbackEstablished = false;
    _fallbackFromInstability = _fallbackFromInstability || unstable;
    onState(
        null,
        oldState,
        ReconnectingState(
            channel: channel,
            completer: completer,
            startingRef: startingRef,
            queuedMessages: queuedMessages));
    return _startConnection(
        generation: generation,
        completer: completer,
        startingRef: startingRef,
        reconnectionAttempts: reconnectionAttempts,
        queuedMessages: queuedMessages,
        reconnecting: true);
  }

  void _retryWebSocketAfterFailedPoll(PhoenixSocketCloseEvent closeEvent) {
    if (!_fellBack ||
        !_fallbackFromOpeningFailures ||
        _fallbackEstablished ||
        _options!.transport != PhoenixSocketTransport.webSocket ||
        (closeEvent.code != 1005 && closeEvent.code != 1011)) {
      return;
    }
    // Neither transport opened. Prefer the previously working WebSocket for
    // another normal retry window, preserving the overall attempt/backoff count.
    _transport = PhoenixSocketTransport.webSocket;
    _fellBack = false;
    _fallbackFromOpeningFailures = false;
    _primaryPassedHealthCheck = true;
    _consecutiveWebSocketOpeningFailures = 0;
  }

  Future<bool> _waitForRetry(int attempt, int generation) async {
    final delay = Completer<void>();
    final timer = Timer(
      _options!.getReconnectionDelay(attempt) ?? Duration.zero,
      delay.complete,
    );
    await _untilCancelled(delay.future, generation);
    timer.cancel();
    return _isActive(generation);
  }

  Future<T?> _untilCancelled<T>(Future<T> future, int generation) async {
    final cancellation = Completer<T?>();
    if (_isActive(generation)) {
      _cancellations.add(cancellation);
    } else {
      cancellation.complete();
    }
    try {
      return await Future.any<T?>([future, cancellation.future]);
    } finally {
      _cancellations.remove(cancellation);
    }
  }

  Future<ConnectionState?> _startConnection({
    required int generation,
    required Completer<void> completer,
    int reconnectionAttempts = 0,
    int startingRef = 0,
    List<(Message, Completer<Message>?)>? queuedMessages,
    bool reconnecting = false,
  }) async {
    while (_isActive(generation)) {
      try {
        final channel = await _createChannel(generation);
        if (channel == null || !_isActive(generation)) return null;
        return reconnecting
            ? ReconnectingState(
                channel: channel,
                completer: completer,
                startingRef: startingRef,
                queuedMessages: queuedMessages,
                reconnectionAttempts: reconnectionAttempts,
              )
            : ConnectingState(
                channel: channel,
                completer: completer,
                startingRef: startingRef,
                queuedMessages: queuedMessages,
                reconnectionAttempts: reconnectionAttempts,
              );
      } catch (error, stackTrace) {
        if (!_isActive(generation)) return null;
        _addStateEvent(
            PhoenixSocketErrorEvent(error: error, stacktrace: stackTrace));
        if (!_options!.shouldAttemptReconnection(reconnectionAttempts)) {
          onState(null, currentState, DisconnectedState());
          _failConnection(completer, queuedMessages ?? [], error, stackTrace);
          return null;
        }
        if (!await _waitForRetry(reconnectionAttempts++, generation)) {
          return null;
        }
        reconnecting = true;
      }
    }
    return null;
  }

  void _failConnection(
    Completer<void> completer,
    List<(Message, Completer<Message>?)> queuedMessages,
    Object error, [
    StackTrace? stackTrace,
  ]) {
    if (identical(_pendingConnection, completer)) _pendingConnection = null;
    if (!completer.isCompleted) completer.completeError(error, stackTrace);
    for (final (_, pending) in queuedMessages) {
      if (pending != null && !pending.isCompleted) {
        pending.completeError(error, stackTrace);
      }
    }
    queuedMessages.clear();
  }

  Null _receiveMessage(PhoenixTransport channel, dynamic payload) {
    if (currentState case ValidatingState validating
        when validating.channel == channel) {
      final Message message;
      try {
        message = _decodeMessage(payload);
      } catch (error, stackTrace) {
        _add(ChannelError(
            channel: channel, error: error, stackTrace: stackTrace));
        return null;
      }
      if (message.ref == validating.healthCheckRef) {
        _primaryPassedHealthCheck = true;
        _fallbackTimers.remove(channel)?.cancel();
        _finishConnection(validating, validated: true);
        if (currentState case ConnectedState connected
            when connected.channel == channel) {
          _receiveStreamController.add(message);
        }
      }
      return null;
    }
    if (currentState case ConnectedState connectedState
        when connectedState.channel == channel) {
      final Message message;
      try {
        message = _decodeMessage(payload);
      } catch (error, stackTrace) {
        _add(ChannelError(
            channel: channel, error: error, stackTrace: stackTrace));
        return null;
      }

      if (message.ref != null) {
        if (message.ref == connectedState.pendingHeartbeatRef) {
          connectedState.pendingHeartbeatRef = null;
          _webSocketHealthy = true;
          _confirmWebSocketStability(channel);
        }

        final completer = connectedState.pendingMessages.remove(message.ref);
        if (completer != null && !completer.isCompleted) {
          completer.complete(message);
        }
      }

      if (!_receiveStreamController.isClosed) {
        _receiveStreamController.add(message);
      }
    }
    return null;
  }

  Object _encodeMessage(Message message) {
    final frame = _serializer.encode(message);
    if (frame is! String && frame is! Uint8List) {
      throw const FormatException('Codec must encode String or Uint8List');
    }
    return frame;
  }

  Message _decodeMessage(dynamic payload) =>
      _serializer.decode(switch (payload) {
        String value => value,
        Uint8List value => value,
        ByteBuffer value => value.asUint8List(),
        List<int> value => Uint8List.fromList(value),
        _ => throw const FormatException('Unsupported Phoenix frame'),
      });

  void _refreshTransport({bool explicitConnect = false}) {
    final options = _options!;
    if (options.transport == PhoenixSocketTransport.longPolling) {
      _transport = PhoenixSocketTransport.longPolling;
      return;
    }
    final canFallBack = _fallbackEnabled || options.webSocketStability != null;
    final remembered = canFallBack && _getSession()?.isNotEmpty == true;
    if (_fellBack &&
        !remembered &&
        (explicitConnect ||
            (_fallbackEstablished &&
                (_sessionReadable || _fallbackFromOpeningFailures)))) {
      _fellBack = false;
      _fallbackEstablished = false;
      _fallbackFromInstability = false;
      _fallbackFromOpeningFailures = false;
      _consecutiveWebSocketOpeningFailures = 0;
      _primaryPassedHealthCheck = false;
      _unstableWebSocketConnections = 0;
    }
    if (!_fellBack) {
      _transport = options.transport;
      if (_transport == PhoenixSocketTransport.webSocket &&
          _webSocketChannelFactory == null &&
          !webSocketAvailable()) {
        _transport = PhoenixSocketTransport.longPolling;
      }
    }
    if (_transport == PhoenixSocketTransport.webSocket && remembered) {
      _transport = PhoenixSocketTransport.longPolling;
      _fellBack = true;
      _fallbackEstablished = true;
    }
  }

  Future<ConnectionState?> _connect(
    PhoenixSocketOptions options,
    Completer<void> completer,
    int generation,
  ) async {
    if (!_isActive(generation)) return null;
    switch (currentState) {
      case DisconnectedState():
        _options = options;
        _sessionStorage = options.sessionStorage ?? defaultSessionStore();
        _refreshTransport(explicitConnect: true);
        // The reference Socket constructor uses its default codec when the
        // initial transport is explicitly LongPoll. Automatic fallback keeps
        // the codec selected for the original WebSocket transport.
        _serializer = options.transport == PhoenixSocketTransport.longPolling ||
                (!_fellBack && _transport == PhoenixSocketTransport.longPolling)
            ? const MessageSerializer()
            : options.serializer;
        return _startConnection(
          generation: generation,
          completer: completer,
        );

      case ConnectingState(completer: final existingCompleter) ||
            ReconnectingState(completer: final existingCompleter):
        if (!identical(existingCompleter, completer) &&
            !completer.isCompleted) {
          completer.complete(existingCompleter.future);
        }
        return null;

      case ConnectedState():
        if (!completer.isCompleted) completer.complete();
        _logger.warning(
          () => 'Tried to connect while not being in the DisconnectedState',
        );
        return null;
    }
  }

  Future<ConnectionState?> _channelReady(PhoenixTransport channel) async {
    if (currentState case ConnectingState connecting
        when connecting.channel == channel && connecting is! ValidatingState) {
      if (!channel.skipHeartbeat &&
          _fallbackEnabled &&
          !_primaryPassedHealthCheck) {
        final probeRef = '${connecting.nextRef}';
        final validating = ValidatingState(
            channel: channel,
            completer: connecting.completer,
            reconnectionAttempts: connecting.reconnectionAttempts,
            healthCheckRef: probeRef,
            startingRef: connecting.currentRef,
            queuedMessages: connecting.queuedMessages);
        onState(ChannelReady(channel: channel), connecting, validating);
        if (!identical(currentState, validating)) return null;
        _scheduleFallback(channel, _generation);
        _sendHealthCheck(validating);
      } else {
        _finishConnection(connecting);
      }
    }
    return null;
  }

  void _finishConnection(ConnectingState connecting, {bool validated = false}) {
    if (!identical(currentState, connecting)) return;
    final channel = connecting.channel;
    if (!channel.skipHeartbeat) {
      _consecutiveWebSocketOpeningFailures = 0;
      _fallbackFromOpeningFailures = false;
    }
    final state =
        ConnectedState(channel: channel, startingRef: connecting.currentRef);
    _startStabilityTracking(channel, _generation);
    _webSocketHealthy = validated;
    onState(ChannelReady(channel: channel), connecting, state);
    final queued = List.of(connecting.queuedMessages);
    connecting.queuedMessages.clear();
    for (final (message, completer) in queued) {
      _sendMessage(message, state: state, completer: completer);
    }
    final completer = connecting.completer;
    if (identical(_pendingConnection, completer)) _pendingConnection = null;
    if (!completer.isCompleted) completer.complete();
    if (!identical(currentState, state)) return;
    if (_fellBack && channel.skipHeartbeat) {
      _fallbackEstablished = true;
      if (!_fallbackFromOpeningFailures &&
          (!_primaryPassedHealthCheck || _fallbackFromInstability)) {
        _storeSession();
      }
    }
    _scheduleHeartbeat(state, immediately: !validated);
  }

  Future<ConnectionState?> _disconnect(
    PhoenixSocketCloseEvent closeEvent, [
    PhoenixTransport? channel,
  ]) async {
    final generation = _generation;
    switch (currentState) {
      case ConnectedState(
            channel: final currentChannel,
            :final pendingMessages,
            :final heartbeatTimeout,
            :final currentRef,
          )
          when channel == null || channel == currentChannel:
        final stability = _options!.webSocketStability;
        var retryDelayAttempt = 0;
        if (!currentChannel.skipHeartbeat && stability != null) {
          if (!_webSocketStable) {
            _unstableWebSocketConnections++;
            if (_unstableWebSocketConnections >=
                stability.maxUnstableConnections) {
              return _fallback(currentChannel, generation, unstable: true);
            }
            retryDelayAttempt = _unstableWebSocketConnections - 1;
          }
        }
        heartbeatTimeout?.cancel();
        _closeChannel(currentChannel);
        _addStateEvent(closeEvent);

        for (final completer in pendingMessages.values) {
          if (!completer.isCompleted) {
            completer.completeError(
              SocketClosedError(
                message: 'Socket was closed'
                    ' (${currentChannel.closeReason}, ${currentChannel.closeCode})',
                socketClosed: closeEvent,
              ),
            );
          }
        }
        pendingMessages.clear();

        if (_options!.shouldAttemptReconnection(0)) {
          final completer = Completer<void>();
          // Automatic reconnects do not necessarily have a public caller.
          // Keep their terminal failure handled even when nobody calls connect.
          completer.future
              .then<void>((_) {}, onError: (Object _, StackTrace __) {});
          _pendingConnection = completer;
          final reconnecting = ReconnectingState(
            channel: currentChannel,
            completer: completer,
            startingRef: currentRef,
          );
          onState(null, currentState, reconnecting);
          if (!await _waitForRetry(retryDelayAttempt, generation)) return null;
          return _startConnection(
            generation: generation,
            completer: completer,
            startingRef: reconnecting.currentRef,
            queuedMessages: reconnecting.queuedMessages,
            reconnecting: true,
          );
        }

        return DisconnectedState();

      case ConnectingState(
                channel: final currentChannel,
                :final currentRef,
                :final queuedMessages,
                :final reconnectionAttempts,
                :final completer,
              ) ||
              ReconnectingState(
                channel: final currentChannel,
                :final currentRef,
                :final queuedMessages,
                :final reconnectionAttempts,
                :final completer,
              )
          when channel == null || channel == currentChannel:
        if (!currentChannel.skipHeartbeat) {
          _recordWebSocketOpeningFailure();
        }
        _closeChannel(currentChannel);
        if (currentChannel.skipHeartbeat) {
          _addStateEvent(closeEvent);
          _retryWebSocketAfterFailedPoll(closeEvent);
        }

        if (_options!.shouldAttemptReconnection(reconnectionAttempts)) {
          final reconnecting = ReconnectingState(
            channel: currentChannel,
            startingRef: currentRef,
            queuedMessages: queuedMessages,
            reconnectionAttempts: reconnectionAttempts + 1,
            completer: completer,
          );
          onState(null, currentState, reconnecting);
          if (!await _waitForRetry(reconnectionAttempts, generation)) {
            return null;
          }
          return _startConnection(
            generation: generation,
            completer: completer,
            startingRef: reconnecting.currentRef,
            queuedMessages: queuedMessages,
            reconnectionAttempts: reconnectionAttempts + 1,
            reconnecting: true,
          );
        }

        onState(null, currentState, DisconnectedState());
        _failConnection(
          completer,
          queuedMessages,
          SocketClosedError(
            message: 'Maximum connection attempt reached without a'
                ' successful connection',
            socketClosed: closeEvent,
          ),
        );
        return null;

      case DisconnectedState():
        _logger.info(
          () => 'Tried to disconnect while being in the DisconnectedState',
        );
        return null;

      case _:
        return null;
    }
  }

  Future<ConnectionState?> _channelClosed(
    PhoenixTransport? channel,
  ) async {
    if (channel != null && _fallbackBeforeHealthCheck(channel)) {
      return _fallback(channel, _generation);
    }
    return _disconnect(
      PhoenixSocketCloseEvent(
        reason: channel?.closeReason,
        code: channel?.closeCode,
      ),
      channel,
    );
  }

  Future<ConnectionState?> _channelError(
    PhoenixTransport affectedChannel,
    Object error,
    StackTrace stackTrace,
  ) async {
    switch (currentState) {
      case ConnectedState(:final channel) ||
              ConnectingState(:final channel) ||
              ReconnectingState(:final channel)
          when channel == affectedChannel:
        _addStateEvent(
          PhoenixSocketErrorEvent(
            error: error,
            stacktrace: stackTrace,
          ),
        );

        if (_fallbackBeforeHealthCheck(channel)) {
          return _fallback(channel, _generation);
        }

        return _disconnect(
          PhoenixSocketCloseEvent(
            reason: channel.closeReason ?? error.toString(),
            code: channel.closeCode,
          ),
          channel,
        );
      case _:
    }
    return null;
  }

  void _addStateEvent(PhoenixSocketEvent event) {
    if (!_stateStreamController.isClosed) {
      _stateStreamController.add(event);
    }
  }

  void _scheduleHeartbeat(
    ConnectedState state, {
    bool immediately = false,
  }) {
    if (!identical(currentState, state) ||
        state.channel.skipHeartbeat ||
        state.heartbeatTimeout != null) {
      return;
    }

    state.heartbeatTimeout = Timer(
      immediately ? Duration.zero : _options!.heartbeat,
      () {
        state.heartbeatTimeout = null;
        if (currentState == state) {
          _sendHeartbeat(state);
        }
      },
    );
  }

  void _sendHealthCheck(ValidatingState state) {
    final channel = state.channel;
    try {
      channel.send(_encodeMessage(Message.heartbeat(state.healthCheckRef)));
    } catch (error, stackTrace) {
      _add(
          ChannelError(channel: channel, error: error, stackTrace: stackTrace));
    }
  }

  Future<bool> _sendHeartbeat(ConnectedState state) async {
    try {
      final completer = Completer<Message>();
      _sendMessage(state.heartbeatMessage(), completer: completer);
      await completer.future.timeout(_options!.heartbeatTimeout);
      if (currentState == state) {
        _scheduleHeartbeat(state);
      }
      return true;
    } on TimeoutException catch (err, stackTrace) {
      _logger.severe(
        () => 'Heartbeat message timed out',
        err,
        stackTrace,
      );

      if (state == currentState) {
        _add(
          ChannelClosed(
            channel: state.channel,
            code: normalClosure,
            reason: 'heartbeat timeout',
          ),
        );
      }
      return false;
    } catch (err, stackTrace) {
      if (currentState == state && state.channel.closeCode != null) {
        _add(
          ChannelClosed(
            channel: state.channel,
            code: normalClosure,
            reason: 'heartbeat timeout',
          ),
        );

        _logger.severe(
          () => 'Heartbeat message failed and socket is closed,'
              ' thus issueing a disconnection',
          err,
          stackTrace,
        );

        return false;
      }

      _logger.severe(
        () => 'Heartbeat message failed',
        err,
        stackTrace,
      );
      return false;
    }
  }
}
