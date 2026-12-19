import 'dart:async';
import 'dart:typed_data';

import 'package:nearby_protocol/nearby_protocol.dart';

// Two endpoints in one process for demonstration only. Replace with a reliable
// ordered transport and have each user compare every symbol on both devices.
final class Pipe implements NearbyChannel {
  Pipe(this.input, this.output);
  final StreamController<Uint8List> input, output;
  @override
  Stream<Uint8List> get incoming => input.stream;
  @override
  Future<void> send(Uint8List message) async => output.add(message);
}

Future<void> main() => exchange();

Future<void> exchange(
    {Future<void> Function(NearbyVerifiedChannel sender)? beforeSend}) async {
  final a = StreamController<Uint8List>(), b = StreamController<Uint8List>();
  final left = Completer<List<int>>(), right = Completer<List<int>>();
  Future<NearbyVerifiedChannel> pair(Pipe pipe, NearbyRole role,
          Completer<List<int>> local, Completer<List<int>> remote) =>
      NearbyPairing.pair(
          channel: pipe,
          role: role,
          purpose: 'example.greeting/1',
          timeout: const Duration(seconds: 10),
          confirm: (code) async {
            local.complete(code);
            return code.join(',') == (await remote.future).join(',');
          });
  final channels = await Future.wait([
    pair(Pipe(a, b), NearbyRole.initiator, left, right),
    pair(Pipe(b, a), NearbyRole.responder, right, left),
  ]);
  try {
    await beforeSend?.call(channels.first);
    await channels.first.send({'t': 'greeting', 'text': 'hello'});
    final greeting = await channels.last.receive('greeting');
    if (greeting['text'] != 'hello') throw StateError('Unexpected greeting');
    await channels.last.send({'t': 'received'});
    await channels.first.receive('received');
  } finally {
    for (final channel in channels) {
      await channel.close();
    }
    await a.close();
    await b.close();
  }
}
