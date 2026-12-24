import 'dart:async';

import 'package:mockito/mockito.dart';
import 'package:phoenix_socket/phoenix_socket.dart';
import 'package:test/test.dart';

import 'mocks.dart';

void main() {
  late MockPhoenixChannel channel;
  late StreamController<Message> events;
  late PhoenixPresence presence;
  late int syncs;

  Map<String, dynamic> user(String ref) => {
        'metas': [
          {'phx_ref': ref, 'status': 'online'}
        ],
      };

  void send(String event, Map<String, dynamic> payload) {
    events.add(Message(
      event: PhoenixChannelEvent.custom(event),
      payload: payload,
    ));
  }

  setUp(() {
    events = StreamController<Message>.broadcast(sync: true);
    channel = MockPhoenixChannel();
    when(channel.messages).thenAnswer((_) => events.stream);
    when(channel.joinRef).thenReturn('first');
    syncs = 0;
    presence = PhoenixPresence(channel: channel)..onSync = () => syncs++;
    addTearDown(events.close);
    addTearDown(() => presence.dispose());
  });

  test('applies every join and leave in a single diff', () {
    send('presence_state', {'a': user('1'), 'b': user('2')});
    final before = presence.state;
    final joins = <String>[];
    final leaves = <String>[];
    presence.onJoin = (key, current, joined) => joins.add(key);
    presence.onLeave = (key, current, left) => leaves.add(key);

    send('presence_diff', {
      'joins': {'c': user('3'), 'd': user('4')},
      'leaves': {'a': user('1'), 'b': user('2')},
    });

    expect(presence.state.keys, unorderedEquals(['c', 'd']));
    expect(joins, ['c', 'd']);
    expect(leaves, ['a', 'b']);
    expect(before['a']!.metas.single.phxRef, '1');
    expect(syncs, 2);
  });

  test('reports only new devices to onJoin and retains existing devices', () {
    send('presence_state', {'a': user('phone')});
    final before = presence.state;
    final joined = <String>[];
    presence.onJoin = (_, current, added) {
      joined.addAll((added as Presence).metas.map((m) => m.phxRef));
    };
    send('presence_diff', {
      'joins': {'a': user('desktop')},
      'leaves': <String, dynamic>{},
    });

    expect(joined, ['desktop']);
    expect(
        presence.state['a']!.metas.map((m) => m.phxRef), ['phone', 'desktop']);
    send('presence_diff', {
      'leaves': {'a': user('phone')}
    });
    expect(presence.state['a']!.metas.single.phxRef, 'desktop');
    expect(before['a']!.metas.single.phxRef, 'phone');
  });

  test('queues batches until the state for the current join arrives', () {
    send('presence_state', {'a': user('1')});
    when(channel.joinRef).thenReturn('second');
    send('presence_diff', {
      'joins': {'b': user('2'), 'c': user('3')}
    });
    send('presence_diff', {
      'leaves': {'b': user('2')}
    });
    expect(syncs, 1);
    expect(presence.state.keys, ['a']);

    send('presence_state', {'d': user('4')});
    expect(presence.state.keys, unorderedEquals(['c', 'd']));
    expect(presence.pendingDiffs, isEmpty);
    expect(syncs, 2);
  });

  test('a custom diff name still uses the default state event', () {
    presence.dispose();
    presence = PhoenixPresence(
        channel: channel, eventNames: const {'diff': 'updates'});
    send('presence_state', {'a': user('1')});
    send('updates', {
      'joins': {'b': user('2')}
    });
    expect(presence.state.keys, unorderedEquals(['a', 'b']));
  });
}
