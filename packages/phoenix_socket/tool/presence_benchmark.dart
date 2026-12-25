import 'dart:async';
import 'dart:convert';

import 'package:phoenix_socket/phoenix_socket.dart';

import '../test/helpers/fake_transport.dart';

// Measure one incoming JSON diff through delivery of its per-key change.
Future<void> main() async {
  for (final users in [100, 1000, 5000]) {
    await _measure(users);
  }
}

Future<void> _measure(int users) async {
  const topic = 'presence:lobby';
  final transport = FakeTransport(readyImmediately: true);
  transport.onSend = transport.replyTo;
  final socket = PhoenixSocket('ws://benchmark.invalid/socket',
      webSocketChannelFactory: (_) => transport);
  final channel = socket.addChannel(topic: topic);
  final presence = PhoenixPresence<Map<String, Object?>>(channel: channel);
  final changes = StreamIterator(presence.changes);
  try {
    await socket.connect();
    await channel.join().future;
    String frame(String event, Object payload) =>
        jsonEncode([null, null, topic, event, payload]);
    const user = {
      'metas': [
        {'phx_ref': 'phone', 'status': 'online'}
      ]
    };
    transport.incoming.add(frame('presence_state', {
      for (var i = 0; i < users; i++) 'user:$i': user,
    }));
    await presence.snapshots.firstWhere((s) => s.isSynchronized);

    const extra = {'extra': user};
    final join = frame('presence_diff', {'joins': extra, 'leaves': {}});
    final leave = frame('presence_diff', {'joins': {}, 'leaves': extra});
    const iterations = 256;
    final watch = Stopwatch();
    for (var i = -32; i < iterations; i++) {
      if (i == 0) watch.start();
      final next = changes.moveNext();
      transport.incoming.add(i.isEven ? join : leave);
      if (!await next) throw StateError('Presence stream closed');
      final change = changes.current;
      if (change.key != 'extra' ||
          change.snapshot.presences.length != users + (i.isEven ? 1 : 0) ||
          !(i.isEven ? change.becamePresent : change.becameAbsent)) {
        throw StateError('Unexpected presence change at iteration $i');
      }
    }
    watch.stop();
    print(jsonEncode({
      'users': users,
      'iterations': iterations,
      'microseconds_per_diff': watch.elapsedMicroseconds / iterations,
    }));
  } finally {
    await changes.cancel();
    await presence.dispose();
    socket.dispose();
  }
}
