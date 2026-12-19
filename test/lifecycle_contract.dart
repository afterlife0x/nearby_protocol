import 'dart:async';
import 'dart:typed_data';

import 'package:nearby_protocol/nearby_protocol.dart';

final class _Endpoint implements NearbyChannel {
  final input = StreamController<Uint8List>();
  late _Endpoint peer;
  final started = Completer<void>();
  Completer<void>? stalled;
  bool offline = false;
  int active = 0;
  int peak = 0;
  int sent = 0;

  @override
  Stream<Uint8List> get incoming => input.stream;

  @override
  Future<void> send(Uint8List message) async {
    sent++;
    if (offline) throw StateError('Transport unavailable');
    active++;
    if (active > peak) peak = active;
    try {
      final gate = stalled;
      if (gate != null) {
        if (!started.isCompleted) started.complete();
        await gate.future;
        return;
      }
      await Future<void>.delayed(Duration.zero);
      peer.input.add(message);
    } finally {
      active--;
    }
  }
}

void _check(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

Future<void> _expectFailure(
    Future<Object?> pending, NearbyFailure reason) async {
  try {
    await pending.timeout(const Duration(seconds: 3));
  } on NearbyException catch (error) {
    _check(error.failure == reason, 'Expected $reason, got $error');
    return;
  }
  throw StateError('Expected $reason');
}

Future<void> _session(
    Future<void> Function(
            NearbyVerifiedChannel, NearbyVerifiedChannel, _Endpoint, _Endpoint)
        body) async {
  final left = _Endpoint(), right = _Endpoint();
  left.peer = right;
  right.peer = left;
  final codes = [Completer<List<int>>(), Completer<List<int>>()];
  Future<NearbyVerifiedChannel> open(_Endpoint endpoint, int side) =>
      NearbyPairing.pair(
          channel: endpoint,
          role: side == 0 ? NearbyRole.initiator : NearbyRole.responder,
          purpose: 'example.contract/1',
          timeout: const Duration(seconds: 5),
          confirm: (code) async {
            _check(
                code.length == nearbyCodeLength &&
                    code.every(
                        (value) => value >= 0 && value < nearbySymbolCount),
                'Unexpected verification alphabet');
            codes[side].complete(code);
            return code.join(',') == (await codes[1 - side].future).join(',');
          });
  final pair = await Future.wait([open(left, 0), open(right, 1)]);
  try {
    await body(pair.first, pair.last, left, right);
  } finally {
    for (final endpoint in [left, right]) {
      final gate = endpoint.stalled;
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await Future.wait(pair.map((channel) => channel.close()));
    _check(
        !left.input.hasListener && !right.input.hasListener, 'Listener leak');
    await Future.wait([left.input.close(), right.input.close()]);
  }
}

Future<void> lifecycleContract() async {
  await _session((a, b, left, right) async {
    Future<void> transfer(NearbyVerifiedChannel from, NearbyVerifiedChannel to,
        String type) async {
      final sends = <Future<void>>[];
      final reads = <Future<Map<String, Object?>>>[];
      for (var i = 0; i < 128; i++) {
        final mutable = [i];
        sends.add(from.send({'t': type, 'index': mutable}));
        mutable[0] = -1;
        reads.add(to.receive(type));
      }
      final values = await Future.wait(reads);
      await Future.wait(sends);
      for (final (index, item) in values.indexed) {
        _check((item['index'] as List<Object?>).single == index, 'Ordering');
      }
    }

    await Future.wait([transfer(a, b, 'one'), transfer(b, a, 'two')]);
    _check(left.peak == 1 && right.peak == 1, 'Writes overlapped');
    await _expectFailure(
        a.send({'t': 'bad', 'value': Object()}), NearbyFailure.protocol);
    await a.send({'t': 'ok'});
    await b.receive('ok');
  });

  await _session((a, b, left, right) async {
    left.stalled = Completer<void>();
    final waiting = Future.wait([
      _expectFailure(a.send({'t': 'one'}), NearbyFailure.cancelled),
      _expectFailure(a.send({'t': 'two'}), NearbyFailure.cancelled),
      _expectFailure(a.receive(), NearbyFailure.cancelled),
      _expectFailure(a.receive(), NearbyFailure.cancelled),
    ]);
    await left.started.future;
    final before = left.sent;
    final close = a.close(abort: true);
    _check(identical(close, a.close()), 'Close must be idempotent');
    await waiting.timeout(const Duration(milliseconds: 900));
    await close.timeout(const Duration(seconds: 2));
    _check(left.sent == before + 1, 'Expected one best-effort abort');
    // A late driver failure must be handled without a second completion.
    left.stalled!.completeError(StateError('Driver stopped'));
    await Future<void>.delayed(Duration.zero);
    await _expectFailure(a.send({'t': 'late'}), NearbyFailure.cancelled);
  });

  await _session((a, b, left, right) async {
    await b.send({'t': 'receipt', 'value': 7});
    await left.input.close();
    final receipt = await a.receive('receipt');
    _check(receipt['value'] == 7, 'Last receipt lost on disconnect');
    await _expectFailure(a.receive(), NearbyFailure.disconnected);
  });

  await _session((a, b, left, right) async {
    left.offline = true;
    final before = left.sent;
    await Future.wait([
      _expectFailure(a.send({'t': 'first'}), NearbyFailure.operation),
      _expectFailure(a.send({'t': 'second'}), NearbyFailure.operation),
      _expectFailure(a.receive(), NearbyFailure.operation),
    ]);
    _check(left.sent == before + 1, 'Second write after uncertain delivery');
  });
  print(
      'PASS bidirectional ordering, cancellation, late errors and final receipt');
}
