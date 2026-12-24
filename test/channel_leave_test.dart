import 'dart:async';

import 'package:mockito/mockito.dart';
import 'package:phoenix_socket/phoenix_socket.dart';
import 'package:test/test.dart';

import 'mocks.dart';

void main() {
  late MockPhoenixSocket socket;
  late PhoenixChannel channel;
  late Completer<Message> ack;
  late List<Message> sent;

  setUp(() {
    socket = MockPhoenixSocket();
    ack = Completer<Message>();
    sent = [];
    var ref = 0;
    when(socket.isConnected).thenReturn(true);
    when(socket.nextRef).thenAnswer((_) => (++ref).toString());
    when(socket.sendMessage(any)).thenAnswer((invocation) {
      final message = invocation.positionalArguments.single as Message;
      sent.add(message);
      if (message.event == PhoenixChannelEvent.leave) return ack.future;
      return Future.value(message);
    });
    channel = PhoenixChannel.fromSocket(socket,
        topic: 'room', timeout: const Duration(seconds: 5));
    addTearDown(channel.close);
    channel.join();
  });

  test('losing the connection finishes a pending leave', () async {
    final left = channel.leave().future;
    when(socket.isConnected).thenReturn(false);
    ack.completeError(
        PhoenixException(socketClosed: PhoenixSocketCloseEvent()));
    expect((await left).isOk, isTrue);
    expect(channel.state, PhoenixChannelState.closed);
    verify(socket.removeChannel(channel)).called(1);
  });

  test('retrying a buffered push on cancellation does not queue more work',
      () async {
    late Push retry;
    channel.push('message', {}).onReply('error', (_) {
      retry = channel.push('message', {});
    });
    channel.leave();
    expect((await retry.future).isError, isTrue);
    expect(channel.pushBuffer, isEmpty);
    expect(sent.map((m) => m.event),
        [PhoenixChannelEvent.join, PhoenixChannelEvent.leave]);
    expect(sent.last.joinRef, sent.first.ref);
  });

  test('a second leave waits for the same acknowledgement', () async {
    final first = channel.leave();
    expect(channel.leave(), same(first));
    expect(channel.state, PhoenixChannelState.leaving);
    expect(sent, hasLength(2));
    channel.trigger(Message(
        event: PhoenixChannelEvent.reply,
        ref: first.ref,
        payload: const {'status': 'ok'}));
    expect((await first.future).isOk, isTrue);
    expect(channel.state, PhoenixChannelState.closed);
  });

  for (final event in [PhoenixChannelEvent.error, PhoenixChannelEvent.close]) {
    test('$event finishes a pending leave without rejoining', () async {
      final left = channel.leave();
      channel.trigger(Message(event: event));
      expect((await left.future).isOk, isTrue);
      expect(channel.state, PhoenixChannelState.closed);
      expect(sent, hasLength(2));
    });
  }
}
