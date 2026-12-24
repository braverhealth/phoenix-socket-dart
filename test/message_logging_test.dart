import 'dart:collection';

import 'package:logging/logging.dart';
import 'package:phoenix_socket/phoenix_socket.dart';
import 'package:test/test.dart';

class _CountingMap extends MapView<String, dynamic> {
  _CountingMap() : super({'id': 42});
  int calls = 0;

  @override
  String toString() {
    calls++;
    return super.toString();
  }
}

void main() {
  setUp(() {
    final old = Logger.root.level;
    addTearDown(() => Logger.root.level = old);
  });

  test('frames skip payload formatting when finest logging is disabled', () {
    Logger.root.level = Level.INFO;
    final payload = _CountingMap();
    final frame = [null, null, 'user:test', 'message', payload];
    final message = Message.fromJson(frame);
    final encoded = message.encode();
    expect(payload.calls, 0);
    expect(encoded, frame);
    expect(message.payload, same(payload));
  });

  test('finest logs retain the existing frame detail', () {
    Logger.root.level = Level.FINEST;
    final lines = <String>[];
    final sub = Logger.root.onRecord
        .where((r) => r.loggerName == 'phoenix_socket.message')
        .listen((r) => lines.add(r.message));
    addTearDown(sub.cancel);
    final frame = [
      null,
      null,
      'user:test',
      'message',
      {'id': 42}
    ];
    Message.fromJson(frame).encode();
    expect(lines, ['Message decoded from $frame', 'Message encoded to $frame']);
  });

  test('finest logs retain MessagePack frame details', () {
    Logger.root.level = Level.FINEST;
    final lines = <String>[];
    final sub = Logger.root.onRecord
        .where((r) => r.loggerName == 'phoenix_socket.msgpack_serializer')
        .listen((r) => lines.add(r.message));
    addTearDown(sub.cancel);
    final frame = [
      null,
      null,
      'room',
      'event',
      {'id': 42}
    ];
    final bytes = MessagePackCodec.encodeBinary(frame);
    MessagePackCodec.decodeBinary(bytes);
    MessagePackCodec.decode(MessagePackCodec.encode(frame));
    expect(lines, [
      'Encoded MessagePack binary: ${bytes.length} bytes',
      'Decoded MessagePack binary: $frame',
      'Encoded MessagePack: ${bytes.length} bytes',
      'Decoded MessagePack: $frame',
    ]);
  });
}
