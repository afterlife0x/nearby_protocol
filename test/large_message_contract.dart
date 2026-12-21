// Large messages over a real verified channel between two in-memory
// endpoints. Where a scenario needs a misbehaving peer, that peer speaks the
// documented wire format by hand over its verified channel.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:nearby_protocol/nearby_large_message.dart';
import 'package:nearby_protocol/nearby_protocol.dart';

const _head = 'nearby-large/1/head';
const _part = 'nearby-large/1/part';
const _ack = 'nearby-large/1/ack';
const _refuse = 'nearby-large/1/refuse';
const _kind = 'example.blob';
const _partBytes = nearbyLargePartBytes;

final class _Endpoint implements NearbyChannel {
  final input = StreamController<Uint8List>();
  late _Endpoint peer;
  int sent = 0;

  @override
  Stream<Uint8List> get incoming => input.stream;

  @override
  Future<void> send(Uint8List message) async {
    sent++;
    await Future<void>.delayed(Duration.zero);
    if (peer.input.isClosed) throw StateError('Disconnected');
    peer.input.add(message);
  }
}

void _check(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

Future<void> _expectFailure(Future<Object?> pending, NearbyFailure reason,
    [String? detail]) async {
  try {
    await pending.timeout(const Duration(seconds: 5));
  } on NearbyException catch (error) {
    _check(error.failure == reason && error.detail == detail,
        'Expected $reason ${detail ?? ''}, got $error');
    return;
  }
  throw StateError('Expected $reason ${detail ?? ''}');
}

Future<void> _expectArgumentError(Future<Object?> Function() call) async {
  try {
    await call();
  } on ArgumentError {
    return;
  }
  throw StateError('Expected an ArgumentError');
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) throw StateError('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

Uint8List _bytes(int length, [int seed = 7]) => Uint8List.fromList(
    [for (var i = 0; i < length; i++) (i * 31 + seed) & 0xff]);

bool _same(List<int> a, List<int> b) =>
    a.length == b.length &&
    Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);

List<int> _progress(int size) => [
      0,
      for (var done = _partBytes; done < size; done += _partBytes) done,
      if (size > 0) size,
    ];

Map<String, Object?> _partOf(int index, List<int> bytes) =>
    {'t': _part, 'i': index, 'd': base64.encode(bytes)};

Future<void> _session(
    Future<void> Function(NearbyVerifiedChannel a, NearbyVerifiedChannel b,
            _Endpoint left, _Endpoint right)
        body) async {
  final left = _Endpoint(), right = _Endpoint();
  left.peer = right;
  right.peer = left;
  final codes = [Completer<List<int>>(), Completer<List<int>>()];
  Future<NearbyVerifiedChannel> open(_Endpoint endpoint, int side) =>
      NearbyPairing.pair(
          channel: endpoint,
          role: side == 0 ? NearbyRole.initiator : NearbyRole.responder,
          purpose: 'example.large/1',
          timeout: const Duration(seconds: 5),
          confirm: (code) async {
            codes[side].complete(code);
            return code.join(',') == (await codes[1 - side].future).join(',');
          });
  final pair = await Future.wait([open(left, 0), open(right, 1)]);
  try {
    await body(pair.first, pair.last, left, right);
  } finally {
    await Future.wait(pair.map((channel) => channel.close()));
    _check(
        !left.input.hasListener && !right.input.hasListener, 'Listener leak');
    await Future.wait([left.input.close(), right.input.close()]);
  }
}

/// A hand-written sender: a valid head, then [parts] as given. The real
/// receiver must fail with [reason] and [detail].
Future<void> _badParts(int size, List<Map<String, Object?>> parts,
    {NearbyFailure reason = NearbyFailure.protocol,
    String? detail = 'badPart'}) async {
  await _session((a, b, left, right) async {
    final receiving = _expectFailure(
        NearbyLargeMessage.receive(b, kind: _kind, maxBytes: 1 << 20),
        reason,
        detail);
    await a.send({'t': _head, 'kind': _kind, 'size': size});
    final accept = await a.receive(_ack);
    _check(accept.length == 2 && accept['n'] == 0, 'Accept: $accept');
    for (final part in parts) {
      await a.send(part);
    }
    await receiving;
  });
}

/// A hand-written receiver that reads the head and answers with [replies],
/// reading [partsBefore] parts first. The real sender must fail with
/// `badAck`.
Future<void> _badAcks(List<Map<String, Object?>> replies,
    {int partsBefore = 0, int size = 100}) async {
  await _session((a, b, left, right) async {
    final sending = _expectFailure(
        NearbyLargeMessage.send(a, kind: _kind, data: _bytes(size)),
        NearbyFailure.protocol,
        'badAck');
    await b.receive(_head);
    for (final (index, reply) in replies.indexed) {
      await b.send(reply);
      if (index == 0) {
        for (var i = 0; i < partsBefore; i++) {
          await b.receive(_part);
        }
      }
    }
    await sending;
  });
}

Future<void> largeMessageContract() async {
  var scenarios = 0;

  // The largest part, sealed with the largest counter, fits in one frame.
  {
    final largest = utf8.encode(jsonEncode(
        _partOf(nearbyLargeMaxBytes ~/ _partBytes, Uint8List(_partBytes))));
    final header =
        jsonEncode({'t': 'box', 'n': nearbyMaxFramesPerDirection - 1, 'd': ''})
            .length;
    final frame = header + (largest.length + 16 + 2) ~/ 3 * 4;
    _check(frame <= nearbyMaxMessage, 'Largest part frame: $frame bytes');
    scenarios++;
  }

  // A round trip with progress on both sides, more parts than the window,
  // then a reply the other way and an ordinary message: the channel stays in
  // step. The caller's buffer is copied when the call starts.
  await _session((a, b, left, right) async {
    const size = 200000;
    final data = _bytes(size);
    final sent = <int>[], read = <int>[];
    final receiving = NearbyLargeMessage.receive(b, kind: _kind, maxBytes: size,
        onProgress: (done, total) {
      _check(total == size, 'Receiver total');
      read.add(done);
    });
    final sending = NearbyLargeMessage.send(a, kind: _kind, data: data,
        onProgress: (done, total) {
      _check(total == size, 'Sender total');
      sent.add(done);
    });
    data.fillRange(0, data.length, 0);
    final result = await receiving;
    await sending;
    _check(_same(result, _bytes(size)), 'Payload changed');
    _check(_same(sent, _progress(size)), 'Sender progress: $sent');
    _check(_same(read, _progress(size)), 'Receiver progress: $read');
    final reply =
        NearbyLargeMessage.receive(a, kind: 'example.reply', maxBytes: 8);
    await NearbyLargeMessage.send(b,
        kind: 'example.reply', data: Uint8List.fromList([1, 2, 3]));
    _check(_same(await reply, [1, 2, 3]), 'Reply');
    await a.send({'t': 'done'});
    await b.receive('done');
  });
  scenarios++;

  // Boundary sizes, one after another on one channel.
  await _session((a, b, left, right) async {
    for (final size in [
      0,
      1,
      _partBytes - 1,
      _partBytes,
      _partBytes + 1,
      64 * _partBytes
    ]) {
      final sent = <int>[], read = <int>[];
      final receiving = NearbyLargeMessage.receive(b,
          kind: _kind,
          maxBytes: 64 * _partBytes,
          onProgress: (done, _) => read.add(done));
      await NearbyLargeMessage.send(a,
          kind: _kind,
          data: _bytes(size, size),
          onProgress: (done, _) => sent.add(done));
      _check(_same(await receiving, _bytes(size, size)), 'Size $size');
      _check(_same(sent, _progress(size)) && _same(read, _progress(size)),
          'Progress for $size: $sent $read');
    }
  });
  scenarios++;

  // The receiver's limit: exactly maxBytes passes; one byte more is refused
  // after the head alone, before any part is sent or read.
  await _session((a, b, left, right) async {
    final fits = NearbyLargeMessage.receive(b, kind: _kind, maxBytes: 10000);
    await NearbyLargeMessage.send(a, kind: _kind, data: _bytes(10000));
    _check((await fits).length == 10000, 'Size at the limit');
    final read = <int>[], sent = <int>[];
    final before = left.sent;
    final refused = NearbyLargeMessage.receive(b,
        kind: _kind, maxBytes: 10000, onProgress: (done, _) => read.add(done));
    await Future.wait([
      _expectFailure(refused, NearbyFailure.protocol, 'tooLarge'),
      _expectFailure(
          NearbyLargeMessage.send(a,
              kind: _kind,
              data: _bytes(10001),
              onProgress: (done, _) => sent.add(done)),
          NearbyFailure.protocol,
          'tooLarge'),
    ]);
    _check(read.isEmpty && sent.isEmpty, 'Progress after refusal');
    _check(left.sent == before + 1, 'Parts sent after refusal');
    await _expectFailure(a.send({'t': 'next'}), NearbyFailure.protocol);
    await _expectFailure(b.send({'t': 'next'}), NearbyFailure.protocol);
  });
  scenarios++;

  // A head above the absolute cap is refused without allocating it.
  await _session((a, b, left, right) async {
    final receiving = _expectFailure(
        NearbyLargeMessage.receive(b,
            kind: _kind, maxBytes: nearbyLargeMaxBytes),
        NearbyFailure.protocol,
        'tooLarge');
    await a.send({'t': _head, 'kind': _kind, 'size': nearbyLargeMaxBytes + 1});
    final refusal = await a.receive(_refuse);
    _check(refusal.length == 2 && refusal['why'] == 'size', 'Refusal');
    await receiving;
  });
  scenarios++;

  // A different kind is refused on both sides.
  await _session((a, b, left, right) async {
    await Future.wait([
      _expectFailure(
          NearbyLargeMessage.receive(b, kind: 'example.other', maxBytes: 100),
          NearbyFailure.protocol,
          'wrongKind'),
      _expectFailure(NearbyLargeMessage.send(a, kind: _kind, data: _bytes(10)),
          NearbyFailure.protocol, 'wrongKind'),
    ]);
  });
  scenarios++;

  // Flow control, against a hand-written receiver: the sender stops after 64
  // unacknowledged parts, resumes on each acknowledgement and completes only
  // after the last one.
  await _session((a, b, left, right) async {
    const parts = 70;
    const size = (parts - 1) * _partBytes + 100;
    final before = left.sent;
    var finished = false;
    final sending = NearbyLargeMessage.send(a, kind: _kind, data: _bytes(size))
        .whenComplete(() => finished = true);
    final head = await b.receive(_head);
    _check(head.length == 3 && head['kind'] == _kind && head['size'] == size,
        'Head: $head');
    await b.send({'t': _ack, 'n': 0});
    await _until(() => left.sent == before + 1 + 64);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    _check(left.sent == before + 1 + 64,
        'Window exceeded: ${left.sent - before - 1} parts');
    final out = BytesBuilder();
    Future<void> read(int from, int to) async {
      for (var i = from; i < to; i++) {
        final part = await b.receive(_part);
        _check(part.length == 3 && part['i'] == i, 'Part $i: ${part['i']}');
        out.add(base64.decode(part['d'] as String));
      }
    }

    await read(0, 32);
    await b.send({'t': _ack, 'n': 32});
    await read(32, 64);
    await b.send({'t': _ack, 'n': 64});
    await read(64, parts);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    _check(!finished, 'Sender finished before the last acknowledgement');
    await b.send({'t': _ack, 'n': parts});
    await sending.timeout(const Duration(seconds: 5));
    _check(_same(out.takeBytes(), _bytes(size)), 'Hand-read payload');
  });
  scenarios++;

  // Misbehaving senders. Each fails the receiver's channel.
  final full = _bytes(_partBytes);
  for (final (size, parts) in <(int, List<Map<String, Object?>>)>[
    (2 * _partBytes, [_partOf(1, full)]), // out of order
    (2 * _partBytes, [_partOf(0, full), _partOf(0, full)]), // duplicate
    (2 * _partBytes, [_partOf(0, _bytes(_partBytes + 1))]), // overlong
    (
      _partBytes + 10,
      [_partOf(0, full), _partOf(1, _bytes(11))]
    ), // overlong last
    (2 * _partBytes, [_partOf(0, _bytes(_partBytes - 1))]), // short
    (
      1,
      [
        {'t': _part, 'i': 0, 'd': 'AA'}
      ]
    ), // unpadded
    (
      1,
      [
        {'t': _part, 'i': 0, 'd': 'AB=='}
      ]
    ), // non-canonical bits
    (
      2,
      [
        {'t': _part, 'i': 0, 'd': '-_8='}
      ]
    ), // URL-safe alphabet
    (
      1,
      [
        {'t': _part, 'i': 0, 'd': '!!!='}
      ]
    ), // not Base64
    (
      1,
      [
        {
          ..._partOf(0, [1]),
          'x': 1
        }
      ]
    ), // extra key
    (
      1,
      [
        {
          't': _part,
          'd': base64.encode([1])
        }
      ]
    ), // missing index
    (
      1,
      [
        {
          't': _part,
          'i': '0',
          'd': base64.encode([1])
        }
      ]
    ), // index as text
  ]) {
    await _badParts(size, parts);
  }
  await _badParts(
      2 * _partBytes,
      [
        {'t': 'greeting'}
      ],
      detail: null); // an ordinary message where a part belongs
  scenarios++;

  // Malformed heads fail before anything is accepted.
  for (final head in <Map<String, Object?>>[
    {'t': _head, 'kind': _kind, 'size': -1},
    {'t': _head, 'kind': _kind, 'size': '10'},
    {'t': _head, 'kind': _kind, 'size': 1.5},
    {'t': _head, 'kind': _kind},
    {'t': _head, 'size': 10},
    {'t': _head, 'kind': 5, 'size': 10},
    {'t': _head, 'kind': _kind, 'size': 10, 'parts': 1},
  ]) {
    await _session((a, b, left, right) async {
      final receiving = _expectFailure(
          NearbyLargeMessage.receive(b, kind: _kind, maxBytes: 100),
          NearbyFailure.protocol,
          'badHead');
      await a.send(head);
      await receiving;
    });
  }
  scenarios++;

  // A large message cannot be read as an ordinary message.
  await _session((a, b, left, right) async {
    await a.send({'t': _head, 'kind': _kind, 'size': 10});
    await _expectFailure(b.receive('receipt'), NearbyFailure.protocol);
  });
  scenarios++;

  // Misbehaving receivers. Each fails the sender's channel.
  await _badAcks([
    {'t': _ack, 'n': 1}
  ]);
  await _badAcks([
    {'t': 'hello'}
  ]);
  await _badAcks([
    {'t': _ack, 'n': 0, 'x': 1}
  ]);
  await _badAcks([
    {'t': _refuse, 'why': 'mood'}
  ]);
  await _badAcks([
    {'t': _ack, 'n': 0},
    {'t': _refuse, 'why': 'size'},
  ], partsBefore: 1); // a refusal is only valid instead of the first ack
  scenarios++;

  // The transport ends mid-transfer: parts already received are processed,
  // then the receiver fails as disconnected.
  await _session((a, b, left, right) async {
    final read = <int>[];
    final receiving = _expectFailure(
        NearbyLargeMessage.receive(b,
            kind: _kind,
            maxBytes: 1 << 20,
            onProgress: (done, _) => read.add(done)),
        NearbyFailure.disconnected);
    await a.send({'t': _head, 'kind': _kind, 'size': 3 * _partBytes});
    await a.receive(_ack);
    await a.send(_partOf(0, full));
    await right.input.close();
    await receiving;
    _check(_same(read, [0, _partBytes]), 'Progress before disconnect: $read');
  });
  scenarios++;

  // The receiving app closes the channel mid-transfer with an abort: its
  // receive fails as cancelled, and so does the sender, through the abort.
  await _session((a, b, left, right) async {
    var closing = false;
    final receiving = NearbyLargeMessage.receive(b,
        kind: _kind, maxBytes: 1 << 20, onProgress: (done, _) {
      if (done >= _partBytes && !closing) {
        closing = true;
        unawaited(b.close(abort: true));
      }
    });
    final sending =
        NearbyLargeMessage.send(a, kind: _kind, data: _bytes(100 * _partBytes));
    await Future.wait([
      _expectFailure(receiving, NearbyFailure.cancelled),
      _expectFailure(sending, NearbyFailure.cancelled),
    ]);
  });
  scenarios++;

  // A sender that stops: the application's deadline ends the wait.
  await _session((a, b, left, right) async {
    final receiving =
        NearbyLargeMessage.receive(b, kind: _kind, maxBytes: 1 << 20);
    await a.send({'t': _head, 'kind': _kind, 'size': 2 * _partBytes});
    await a.receive(_ack);
    await a.send(_partOf(0, full));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    b.fail(NearbyFailure.timeout);
    await _expectFailure(receiving, NearbyFailure.timeout);
  });
  scenarios++;

  // A progress callback that throws stops the transfer and fails the channel.
  await _session((a, b, left, right) async {
    final receiving =
        NearbyLargeMessage.receive(b, kind: _kind, maxBytes: 1 << 20);
    try {
      await NearbyLargeMessage.send(a,
          kind: _kind, data: _bytes(4 * _partBytes), onProgress: (done, _) {
        if (done > 0) throw StateError('Interface gone');
      });
      throw StateError('Expected the callback error');
    } on StateError catch (error) {
      _check(error.message == 'Interface gone', 'Callback error: $error');
    }
    await _expectFailure(a.send({'t': 'next'}), NearbyFailure.operation);
    b.fail(NearbyFailure.timeout);
    await _expectFailure(receiving, NearbyFailure.timeout);
  });
  await _session((a, b, left, right) async {
    final receiving = NearbyLargeMessage.receive(b,
        kind: _kind, maxBytes: 1 << 20, onProgress: (done, _) {
      if (done > 0) throw StateError('Interface gone');
    });
    final sending =
        NearbyLargeMessage.send(a, kind: _kind, data: _bytes(4 * _partBytes));
    try {
      await receiving;
      throw StateError('Expected the callback error');
    } on StateError catch (error) {
      _check(error.message == 'Interface gone', 'Callback error: $error');
    }
    await _expectFailure(b.send({'t': 'next'}), NearbyFailure.operation);
    a.fail(NearbyFailure.timeout);
    await _expectFailure(sending, NearbyFailure.timeout);
  });
  scenarios++;

  // Invalid arguments are rejected before anything is sent, and the channel
  // stays usable.
  await _session((a, b, left, right) async {
    final before = left.sent;
    await _expectArgumentError(
        () => NearbyLargeMessage.send(a, kind: '', data: _bytes(1)));
    await _expectArgumentError(
        () => NearbyLargeMessage.send(a, kind: 'k' * 65, data: _bytes(1)));
    await _expectArgumentError(() => NearbyLargeMessage.send(a,
        kind: _kind, data: Uint8List(nearbyLargeMaxBytes + 1)));
    await _expectArgumentError(
        () => NearbyLargeMessage.receive(b, kind: _kind, maxBytes: 0));
    await _expectArgumentError(() => NearbyLargeMessage.receive(b,
        kind: _kind, maxBytes: nearbyLargeMaxBytes + 1));
    await _expectArgumentError(
        () => NearbyLargeMessage.receive(b, kind: '', maxBytes: 10));
    _check(left.sent == before, 'Sent after an invalid argument');
    await a.send({'t': 'still'});
    await b.receive('still');
  });
  scenarios++;

  print('PASS large messages: $scenarios scenarios');
}
