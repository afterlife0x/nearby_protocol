import 'dart:async';
import 'dart:typed_data';

import 'package:nearby_protocol/nearby_protocol.dart';

import '../example/exchange.dart' as demo;
import 'large_message_contract.dart';
import 'lifecycle_contract.dart';
import 'proximity_contract.dart';

final class Stalled implements NearbyChannel {
  final input = StreamController<Uint8List>();
  final pending = Completer<void>();
  @override
  Stream<Uint8List> get incoming => input.stream;
  @override
  Future<void> send(Uint8List message) => pending.future;
}

Future<void> main() async {
  await lifecycleContract();
  await largeMessageContract();
  await proximityContract();
  await demo.exchange(beforeSend: (sender) async {
    for (final invalid in <Map<String, Object?>>[
      {'t': 'data', 'payload': 'x' * 5000},
      {'payload': 'no type'},
    ]) {
      try {
        await sender.send(invalid);
        throw StateError('Expected protocol refusal');
      } on NearbyException catch (e) {
        if (e.failure != NearbyFailure.protocol) rethrow;
      }
    }
    // The following greeting must still be correctly sequenced.
  });
  for (final failure in [NearbyFailure.timeout, NearbyFailure.disconnected]) {
    final transport = Stalled();
    final pending = NearbyPairing.pair(
        channel: transport,
        role: failure == NearbyFailure.timeout
            ? NearbyRole.initiator
            : NearbyRole.responder,
        purpose: 'example/1',
        confirm: (_) async => throw StateError('Unexpected confirmation'),
        timeout: const Duration(milliseconds: 200));
    if (failure == NearbyFailure.disconnected)
      transport.input.addError(StateError('Closed'));
    try {
      await pending.timeout(const Duration(seconds: 2));
      throw StateError('Unexpected connection');
    } on NearbyException catch (e) {
      if (e.failure != failure || transport.input.hasListener) rethrow;
    } finally {
      transport.pending.complete();
      await transport.input.close();
    }
  }
  print('PASS nearby protocol contracts');
}
