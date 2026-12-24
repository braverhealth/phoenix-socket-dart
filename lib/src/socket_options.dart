import 'message_serializer.dart';

/// Options for the open Phoenix socket.
///
/// Provided durations are all in milliseconds.
class PhoenixSocketOptions {
  /// Create a PhoenixSocketOptions
  PhoenixSocketOptions({
    /// The duration after which a connection attempt
    /// is considered failed
    Duration? timeout,

    /// The interval between heartbeat roundtrips
    Duration? heartbeat,

    /// The duration after which a heartbeat request
    /// is considered timed out
    Duration? heartbeatTimeout,

    /// Function to decode binary payloads
    PayloadDecoderCallback? payloadDecoder,

    /// The list of delays between reconnection attempts.
    ///
    /// The last duration is repeated until the connection succeeds.
    /// Pass an empty list to disable automatic retries.
    this.reconnectDelays = const [
      Duration.zero,
      Duration(milliseconds: 1000),
      Duration(milliseconds: 2000),
      Duration(milliseconds: 4000),
      Duration(milliseconds: 8000),
      Duration(milliseconds: 16000),
      Duration(milliseconds: 32000),
    ],

    /// Parameters passed to the connection string as query string.
    ///
    /// Either this or [dynamicParams] can to be provided, but not both.
    this.params,

    /// A function that will be used lazily to retrieve parameters
    /// to pass to the connection string as query string.
    ///
    /// Either this or [params] car to be provided, but not both.
    this.dynamicParams,
    MessageSerializer? serializer,
  })  : _timeout = timeout ?? const Duration(seconds: 10),
        serializer =
            serializer ?? MessageSerializer(payloadDecoder: payloadDecoder),
        _heartbeat = heartbeat ?? const Duration(seconds: 30),
        _heartbeatTimeout = heartbeatTimeout ?? const Duration(seconds: 10),
        assert(!(params != null && dynamicParams != null),
            "Can't set both params and dynamicParams");

  /// The serializer used to serialize and deserialize messages on
  /// applicable sockets.
  final MessageSerializer serializer;

  final Duration _timeout;
  final Duration _heartbeat;
  final Duration _heartbeatTimeout;

  /// Timeout applied separately to parameter loading and WebSocket readiness.
  /// Also the default timeout for channel requests.
  Duration get timeout => _timeout;

  /// Duration between heartbeats
  Duration get heartbeat => _heartbeat;

  /// Duration after which a heartbeat request is considered timed out.
  /// If the server does not respond to a heartbeat request within this
  /// duration, the connection is considered lost.
  Duration get heartbeatTimeout => _heartbeatTimeout;

  /// Delays between reconnect attempts. An empty list disables retries.
  final List<Duration> reconnectDelays;

  /// Parameters sent to your Phoenix backend on connection.
  /// Use [dynamicParams] if your params are dynamic.
  final Map<String, String>? params;

  /// Will be called to get fresh params before each connection attempt.
  final Future<Map<String, String>> Function()? dynamicParams;

  /// Get connection params.
  Future<Map<String, String>> getParams() async {
    final res = dynamicParams != null ? await dynamicParams!() : params ?? {};
    return {
      ...res,
      'vsn': '2.0.0',
    };
  }
}
