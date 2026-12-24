import 'dart:async';
import 'dart:convert';

import 'package:mockito/mockito.dart';
import 'package:phoenix_socket/phoenix_socket.dart';
import 'package:test/test.dart';

import 'mocks.dart';

void main() {
  late int opens;
  late StreamController<String> lastStream;

  MockWebSocketChannel transport(Uri uri) {
    opens++;
    final ws = MockWebSocketChannel();
    final sink = MockWebSocketSink();
    final incoming = StreamController<String>();
    lastStream = incoming;
    when(ws.sink).thenReturn(sink);
    when(ws.stream).thenAnswer((_) => incoming.stream);
    when(sink.add(any)).thenAnswer((call) {
      final frame = jsonDecode(call.positionalArguments.first);
      incoming.add(jsonEncode([null, frame[1], 'phoenix', 'phx_reply', {}]));
    });
    addTearDown(incoming.close);
    return ws;
  }

  PhoenixSocket create([PhoenixSocketOptions? options]) {
    final socket = PhoenixSocket(
      'ws://localhost/socket/websocket',
      webSocketChannelFactory: transport,
      socketOptions: options,
    );
    addTearDown(socket.dispose);
    return socket;
  }

  setUp(() => opens = 0);

  test('connect after dispose reports a state error', () async {
    final socket = create()..dispose();
    await expectLater(socket.connect(), throwsStateError);
    expect(opens, 0);
  });

  test('a parameter error reaches the caller and a later attempt can succeed',
      () async {
    final error = StateError('missing params');
    var calls = 0;
    final socket = create(PhoenixSocketOptions(dynamicParams: () async {
      if (++calls == 1) throw error;
      return {};
    }));
    await expectLater(socket.connect(), throwsA(same(error)));
    expect(opens, 0);
    expect(await socket.connect(), same(socket));
    expect(opens, 1);
  });

  test('disposal while awaiting params prevents a transport from opening',
      () async {
    final params = Completer<Map<String, String>>();
    final socket =
        create(PhoenixSocketOptions(dynamicParams: () => params.future));
    final connecting = socket.connect();
    socket.dispose();
    params.complete({});
    await Future<void>.delayed(Duration.zero);
    expect(opens, 0);
    expect(await connecting, isNull);
  });

  test('disposal settles callers even when params are still pending', () async {
    final params = Completer<Map<String, String>>();
    final socket =
        create(PhoenixSocketOptions(dynamicParams: () => params.future));
    final connecting = socket.connect();
    socket.dispose();
    await expectLater(connecting, completion(isNull));
    params.complete({});
    expect(opens, 0);
  });

  test('concurrent callers share the same handshake', () async {
    final socket = create();
    final connections = await Future.wait([socket.connect(), socket.connect()]);
    expect(connections, [socket, socket]);
    expect(opens, 1);
  });

  test('a disposed socket no longer reports a connection', () async {
    final socket = create();
    await socket.connect();
    socket.dispose();
    expect(socket.isConnected, isFalse);
    await expectLater(socket.connect(), throwsStateError);
  });

  test('failed params on automatic reconnect are sent to the error stream',
      () async {
    final error = StateError('unable to refresh');
    var calls = 0;
    final socket = create(PhoenixSocketOptions(
        reconnectDelays: const [Duration.zero],
        dynamicParams: () async {
          if (++calls > 1) throw error;
          return {};
        }));
    await socket.connect();
    final failure = socket.errorStream.first;
    await lastStream.close();
    expect((await failure).error, same(error));
    expect(opens, 1);
    expect(socket.isConnected, isFalse);
  });

  test('manual calls interrupt a retry delay and share the next connection',
      () async {
    final socket = create(
        PhoenixSocketOptions(reconnectDelays: const [Duration(minutes: 1)]));
    await socket.connect();
    final closed = socket.closeStream.first;
    await lastStream.close();
    await closed;

    final retry = Future.wait([socket.connect(), socket.connect()]);
    expect(await retry.timeout(const Duration(seconds: 2)), [socket, socket]);
    expect(opens, 2);
  });

  test('closing during the initial heartbeat releases it before retrying',
      () async {
    final sent = Completer<void>();
    final socket = PhoenixSocket(
      'ws://localhost/socket/websocket',
      socketOptions: PhoenixSocketOptions(
        heartbeatTimeout: const Duration(minutes: 1),
        reconnectDelays: const [Duration.zero],
      ),
      webSocketChannelFactory: (uri) {
        final ws = transport(uri);
        if (opens == 1) {
          final sink = ws.sink;
          when(sink.add(any)).thenAnswer((_) => sent.complete());
          when(sink.close(any, any)).thenAnswer((_) => lastStream.close());
        }
        return ws;
      },
    );
    addTearDown(socket.dispose);
    final attempt = socket.connect();
    await sent.future;
    socket.close(null, null, true);
    expect(await attempt.timeout(const Duration(seconds: 3)), same(socket));
    expect(opens, 2);
  });

  test('stalled dynamic parameters time out and allow a fresh attempt',
      () async {
    final stalled = Completer<Map<String, String>>();
    var calls = 0;
    final socket = create(PhoenixSocketOptions(
      dynamicParams: () async =>
          ++calls == 1 ? await stalled.future : <String, String>{},
      timeout: const Duration(milliseconds: 100),
    ));
    await expectLater(socket.connect(), throwsA(isA<TimeoutException>()));
    expect(await socket.connect(), same(socket));
    stalled.complete({});
    await Future<void>.delayed(Duration.zero);
    expect(opens, 1);
  });

  test('an explicit connect lets the previous socket finish closing', () async {
    final socket = create();
    await socket.connect();
    final old = lastStream;
    final order = <String>[];
    socket.closeStream.listen((_) => order.add('close'));
    socket.openStream.skip(1).listen((_) => order.add('open'));
    socket.close(null, null, true);
    await socket.connect();
    await old.close();
    expect(order, ['close', 'open']);
    expect(socket.isConnected, isTrue);
  });

  test('a slow parameter provider does not end automatic retries', () async {
    final stalled = Completer<Map<String, String>>();
    var calls = 0;
    final socket = create(PhoenixSocketOptions(
      dynamicParams: () async {
        if (++calls == 2) return stalled.future;
        return {};
      },
      timeout: const Duration(milliseconds: 100),
      reconnectDelays: const [Duration.zero],
    ));
    await socket.connect();
    final reopened = socket.openStream.skip(1).first;
    final failure = socket.errorStream.first;
    await lastStream.close();
    expect((await failure).error, isA<TimeoutException>());
    await reopened;
    stalled.complete({});
    expect(opens, 2);
    expect(calls, 3);
  });

  test('a failed initial heartbeat releases its reply and emits close',
      () async {
    final socket = PhoenixSocket(
      'ws://localhost/socket/websocket',
      socketOptions: PhoenixSocketOptions(
        heartbeatTimeout: const Duration(milliseconds: 20),
        reconnectDelays: const [],
      ),
      webSocketChannelFactory: (uri) {
        final ws = transport(uri);
        final sink = ws.sink;
        when(sink.add(any)).thenAnswer((_) {});
        return ws;
      },
    );
    addTearDown(socket.dispose);
    final closed = socket.closeStream.first;
    expect(await socket.connect(), isNull);
    await closed;
    await expectLater(
        socket.waitForMessage(Message.heartbeat('0')), throwsArgumentError);
  });

  for (final phase in [
    'retry delay',
    'transport readiness',
    'initial heartbeat'
  ]) {
    test('dispose cancels the timer during $phase', () async {
      final timers = <Timer>[];
      final started = Completer<void>();
      final ready = Completer<void>();
      addTearDown(ready.complete);
      final socket = PhoenixSocket(
        'ws://localhost/socket/websocket',
        socketOptions: PhoenixSocketOptions(
          heartbeatTimeout: const Duration(seconds: 5),
          reconnectDelays: const [Duration(minutes: 1)],
        ),
        webSocketChannelFactory: (uri) {
          final ws = transport(uri);
          switch (phase) {
            case 'retry delay':
              when(ws.ready)
                  .thenAnswer((_) async => throw StateError('failed'));
              break;
            case 'transport readiness':
              when(ws.ready).thenAnswer((_) => ready.future);
              break;
            case 'initial heartbeat':
              final sink = ws.sink;
              when(sink.add(any)).thenAnswer((_) {});
              break;
          }
          return ws;
        },
      );
      addTearDown(socket.dispose);
      final attempt =
          runZoned(socket.connect, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          timers.add(timer);
          if ((phase == 'transport readiness' && opens == 1) ||
              (phase == 'retry delay' &&
                  duration >= const Duration(minutes: 1)) ||
              (phase == 'initial heartbeat' &&
                  duration == const Duration(seconds: 5))) {
            started.complete();
          }
          return timer;
        },
      ));
      await started.future;
      socket.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(timers.where((t) => t.isActive), isEmpty);
      expect(await attempt, isNull);
    });
  }

  test('an empty retry schedule disables automatic reconnect', () async {
    final ws = MockWebSocketChannel();
    final sink = MockWebSocketSink();
    final incoming = StreamController<String>();
    addTearDown(incoming.close);
    when(ws.sink).thenReturn(sink);
    when(ws.stream).thenAnswer((_) => incoming.stream);
    when(ws.ready).thenAnswer((_) async => throw StateError('rejected'));
    final socket = PhoenixSocket(
      'ws://localhost/socket/websocket',
      socketOptions: PhoenixSocketOptions(reconnectDelays: const []),
      webSocketChannelFactory: (_) {
        opens++;
        return ws;
      },
    );
    addTearDown(socket.dispose);
    final error = socket.errorStream.first;
    expect(await socket.connect(), isNull);
    expect((await error).error, isA<StateError>());
    expect(opens, 1);
  });
}
