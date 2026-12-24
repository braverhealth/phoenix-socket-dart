import 'dart:async';
import 'dart:convert';

import 'package:phoenix_socket/phoenix_socket.dart';
import 'package:test/test.dart';

void main() {
  late PhoenixSocket socket;

  void send(String topic, int id) {
    socket.onSocketDataCallback(jsonEncode([
      null,
      null,
      topic,
      'msg',
      {'id': id}
    ]));
  }

  setUp(() {
    socket = PhoenixSocket('ws://localhost');
    addTearDown(socket.dispose);
  });

  test('a topic still delivers after the last listener cancels', () async {
    final topic = socket.streamForTopic('room');
    final first = topic.first;
    send('room', 1);
    expect((await first).payload['id'], 1);

    final ids = <int>[];
    final sub = topic.listen((m) => ids.add(m.payload['id']));
    addTearDown(sub.cancel);
    final marker = socket.streamForTopic('other').first;
    send('room', 2);
    send('other', 3);
    await marker;
    expect(ids, [2]);
  });

  test('only live frames go to a newly subscribed topic', () async {
    final raw = socket.messageStream.first;
    send('room', 1);
    await raw;

    final next = socket.streamForTopic('room').first;
    send('room', 2);
    expect((await next).payload['id'], 2);
  });

  test('multiple listeners see only their own topic in order', () async {
    final a = socket.streamForTopic('a');
    final b = socket.streamForTopic('b');
    final received = Future.wait([
      a.map((m) => m.payload['id']).take(2).toList(),
      a.map((m) => m.payload['id']).take(2).toList(),
      b.map((m) => m.payload['id']).take(1).toList(),
    ]);
    send('a', 1);
    send('b', 2);
    send('a', 3);
    expect(await received, [
      [1, 3],
      [1, 3],
      [2]
    ]);
  });

  test('a reply reaches its waiter even if a close is already queued',
      () async {
    final channel = socket.addChannel(topic: 'room');
    final reply = channel.onPushReply(PhoenixChannelEvent.replyFor('1'));
    channel.trigger(Message(
      event: PhoenixChannelEvent.reply,
      ref: '1',
      payload: const {'status': 'ok'},
    ));
    channel.trigger(Message(event: PhoenixChannelEvent.close));
    expect((await reply).payload['status'], 'ok');
  });

  test('leaving offline releases the channel and lets the topic reopen',
      () async {
    final old = socket.addChannel(topic: 'room');
    final join = old.join().future;
    final closed = old.messages.drain<void>();
    expect((await old.leave().future).isOk, isTrue);
    expect((await join).isError, isTrue);
    expect(socket.channels, isEmpty);
    await closed;
    final next = socket.addChannel(topic: 'room');
    expect(next, isNot(same(old)));
    final received = next.messages.first;
    send('room', 1);
    expect((await received).payload['id'], 1);
  });

  test('disposing the socket closes even a channel that never joined',
      () async {
    final channel = socket.addChannel(topic: 'room');
    var closed = false;
    channel.messages.listen((_) {}, onDone: () => closed = true);
    final rawClosed = socket.messageStream.drain<void>();
    final topicClosed = socket.streamForTopic('other').drain<void>();
    socket.dispose();
    await Future.wait([rawClosed, topicClosed]);
    expect(closed, isTrue);
  });
}
