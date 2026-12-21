// Synthetic radio traces for NearbyProximity. Readings arrive every 100 ms
// unless a scenario says otherwise; times are milliseconds on one clock.
import 'dart:async';
import 'dart:math';

import 'package:nearby_protocol/nearby_proximity.dart';

const _far = NearbyProximityState.far;
const _near = NearbyProximityState.near;
const _touching = NearbyProximityState.touching;

void _check(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

Duration _ms(int value) => Duration(milliseconds: value);

/// Feeds advertisement readings for each peer from [from] to [to] inclusive.
/// A function that returns null sends nothing for that peer at that time.
/// [after] runs after each step, for knocks and checks.
void _trace(NearbyProximity p, int from, int to,
    Map<String, int? Function(int t)> peers,
    {int every = 100, void Function(int t)? after}) {
  for (var t = from; t <= to; t += every) {
    for (final MapEntry(:key, :value) in peers.entries) {
      final rssi = value(t);
      if (rssi != null) p.addAdvertisement(key, rssi, _ms(t));
    }
    after?.call(t);
  }
}

/// Counts state changes of [peer] over a trace.
int _transitions(NearbyProximity p, String peer, int from, int to,
    int? Function(int t) rssi) {
  var count = 0;
  var last = p.stateOf(peer);
  _trace(p, from, to, {peer: rssi}, after: (_) {
    if (p.stateOf(peer) != last) count++;
    last = p.stateOf(peer);
  });
  return count;
}

Future<List<NearbyProximityChange>> _drain(
    List<NearbyProximityChange> events) async {
  await Future<void>.delayed(Duration.zero);
  final copy = [...events];
  events.clear();
  return copy;
}

String _describe(List<NearbyProximityChange> events) => [
      for (final e in events) '${e.peer}:${e.state.name}${e.chosen ? '*' : ''}'
    ].join(' ');

Future<void> proximityContract() async {
  var scenarios = 0;

  // Approach, touch, walk away; the event stream drives the animation.
  {
    final p = NearbyProximity();
    final events = <NearbyProximityChange>[];
    final subscription = p.changes.listen(events.add);
    int? nearAt;
    _trace(p, 0, 3000, {'A': (t) => -85 + 45 * t ~/ 3000}, after: (t) {
      if (nearAt == null && p.stateOf('A') == _near) nearAt = t;
      _check(p.stateOf('A') != _touching, 'Touching without a knock');
    });
    _check(nearAt != null && nearAt! > 2000, 'Approach: near at $nearAt');
    _check(p.chosen == 'A', 'Approach: first near candidate is chosen');
    _trace(p, 3100, 4000, {'A': (_) => -40}, after: (t) {
      if (t == 3500) p.addKnock(_ms(t));
      _check(p.stateOf('A') == (t < 3500 ? _near : _touching),
          'Touch at $t: ${p.stateOf('A')}');
    });
    int? farAt;
    _trace(p, 4100, 7600, {'A': (t) => -40 - 45 * min(t - 4100, 3000) ~/ 3000},
        after: (t) {
      final state = p.stateOf('A');
      if (farAt == null && state == _far) farAt = t;
      _check(farAt != null || state == _touching, 'Walk away: $state at $t');
    });
    _check(farAt != null && p.chosen == null, 'Walk away: still $farAt');
    _check(_describe(await _drain(events)) == 'A:near* A:touching* A:far',
        'Approach events');
    p.advance(_ms(7600 + 3001));
    _check(p.candidates.isEmpty, 'A silent candidate is forgotten');
    await subscription.cancel();
    await p.close();
    scenarios++;
  }

  // Proximity without a knock never becomes a touch.
  {
    final p = NearbyProximity();
    _trace(p, 0, 10000, {'A': (_) => -38});
    _check(p.stateOf('A') == _near && p.chosen == 'A', 'Near without knock');
    scenarios++;
  }

  // A knock without proximity does nothing, and it expires.
  {
    final p = NearbyProximity();
    _trace(p, 0, 2900, {'A': (_) => -75}, after: (t) {
      if (t == 1500) p.addKnock(_ms(t));
    });
    _check(p.stateOf('A') == _far, 'Knock from across the room');
    _trace(p, 3000, 6000, {'A': (_) => -40});
    _check(p.stateOf('A') == _near, 'Expired knock: ${p.stateOf('A')}');
    scenarios++;
  }

  // A knock just before the readings catch up still counts within the
  // touch window: the median reaches the gate at 2100 ms.
  {
    final p = NearbyProximity();
    int? touchedAt;
    _trace(p, 0, 3000, {'A': (t) => t <= 1000 ? -75 : -40}, after: (t) {
      if (t == 1000) p.addKnock(_ms(t));
      if (touchedAt == null && p.stateOf('A') == _touching) touchedAt = t;
    });
    _check(touchedAt == 2100, 'Late gate: touched at $touchedAt');
    scenarios++;
  }

  // Both knocks agree but the peer reads across the room: no touch.
  {
    final p =
        NearbyProximity(const NearbyProximityConfig(requirePeerKnock: true));
    _trace(p, 0, 3000, {'A': (_) => -72}, after: (t) {
      if (t == 1000) p.addKnock(_ms(t));
      if (t == 1100) p.addPeerKnock('A', _ms(t));
    });
    _check(p.stateOf('A') == _far, 'Distant double knock');
    scenarios++;
  }

  // With requirePeerKnock, the peer's knock must fall within the window of
  // the local knock, before or after it.
  {
    for (final (local, peer, expected) in [
      (2000, 2400, _touching),
      (2200, 1000, _touching),
      (2000, null, _near),
      (2000, 3600, _near),
    ]) {
      final p =
          NearbyProximity(const NearbyProximityConfig(requirePeerKnock: true));
      _trace(p, 0, 4000, {'A': (_) => -45}, after: (t) {
        if (t == local) p.addKnock(_ms(t));
        if (t == peer) p.addPeerKnock('A', _ms(t));
      });
      _check(p.stateOf('A') == expected,
          'Peer knock $peer for knock $local: ${p.stateOf('A')}');
    }
    scenarios++;
  }

  // Flicker at the thresholds. Fast noise around a line is absorbed by the
  // window and the runs: without them the same trace flips on almost every
  // reading.
  {
    const pattern = [-57, -63, -58, -64, -59, -62];
    int noise(int t) => pattern[t ~/ 100 % pattern.length];
    final bare = NearbyProximity(const NearbyProximityConfig(
        advertisement: NearbyRssiThresholds(leaveNear: -60),
        window: Duration(milliseconds: 200),
        minSamples: 1,
        minSpan: Duration.zero,
        enterRun: 1,
        leaveRun: 1));
    final flips = _transitions(bare, 'A', 0, 10000, noise);
    _check(flips > 40, 'Control trace should flicker: $flips');
    final p = NearbyProximity();
    final noisy = _transitions(p, 'A', 0, 10000, noise);
    _check(noisy <= 1, 'Noise around enterNear: $noisy');
    scenarios++;
  }

  // A slow wander across a line outlasts the window and the runs. Only the
  // gap between enterNear and leaveNear holds the state.
  {
    int wander(int t, int high, int low) => (t ~/ 1500).isEven ? high : low;
    final level = NearbyProximity(const NearbyProximityConfig(
        advertisement: NearbyRssiThresholds(leaveNear: -60)));
    final flips =
        _transitions(level, 'A', 0, 12000, (t) => wander(t, -57, -63));
    _check(flips >= 4, 'Control trace without hysteresis: $flips');
    final p = NearbyProximity();
    final entering = _transitions(p, 'A', 0, 12000, (t) => wander(t, -57, -63));
    _check(entering == 1 && p.stateOf('A') == _near,
        'Wander around enterNear: $entering');
    final leaving =
        _transitions(p, 'A', 12100, 24000, (t) => wander(t, -65, -71));
    _check(leaving == 1 && p.stateOf('A') == _far,
        'Wander around leaveNear: $leaving');
    scenarios++;
  }

  // A pair of readings is judged at the weaker one: one strong reading
  // beside one weak reading stays far. Readings 1.1 s apart leave two in
  // the window.
  {
    final p = NearbyProximity();
    _trace(p, 0, 11000, {'A': (t) => (t ~/ 1100).isEven ? -50 : -70},
        every: 1100,
        after: (t) => _check(p.stateOf('A') == _far, 'Pair at $t'));
    scenarios++;
  }

  // A median needs readings spread over minSpan: two readings 100 ms apart
  // cannot carry a touch, a third one 400 ms after the first can.
  {
    final p = NearbyProximity();
    p
      ..addAdvertisement('A', -40, _ms(0))
      ..addAdvertisement('A', -40, _ms(100))
      ..addKnock(_ms(100));
    _check(p.stateOf('A') == _far, 'Touch from a burst of readings');
    p.addAdvertisement('A', -40, _ms(400));
    _check(p.stateOf('A') == _touching, 'Touch once the span is reached');
    scenarios++;
  }

  // Two candidates side by side within the margin: the first stays chosen,
  // with noise and with the second exactly rivalMargin stronger.
  {
    for (final (a, b) in <(int Function(int), int Function(int))>[
      (
        (t) => (t ~/ 100).isEven ? -48 : -52,
        (t) => (t ~/ 100).isEven ? -44 : -46
      ),
      ((_) => -52, (_) => -44),
    ]) {
      final p = NearbyProximity();
      _trace(p, 0, 10000, {'A': a, 'B': (t) => t < 500 ? null : b(t)},
          after: (t) {
        if (t >= 600) _check(p.chosen == 'A', 'Side by side switched at $t');
      });
      _check(p.stateOf('A') == _near && p.stateOf('B') == _near,
          'Both side-by-side candidates are near');
    }
    scenarios++;
  }

  // A touched candidate keeps the choice against a much stronger rival
  // until the touch is reset. The rival's hold starts at the reset.
  {
    final p = NearbyProximity();
    int? switchedAt;
    _trace(p, 0, 9000, {
      'A': (_) => -55,
      'B': (t) => t < 1000 ? null : -35,
    }, after: (t) {
      if (t == 800) p.addKnock(_ms(t));
      if (t == 6000) p.resetTouch(_ms(t));
      if (t > 800 && t < 6000) {
        _check(p.chosen == 'A' && p.stateOf('A') == _touching,
            'Touch lost to a rival at $t');
      }
      if (switchedAt == null && p.chosen == 'B') switchedAt = t;
    });
    _check(switchedAt == 7000, 'Rival after resetTouch at $switchedAt');
    scenarios++;
  }

  // Rival switching: bound by the cooldown first, then by the hold.
  {
    final p = NearbyProximity();
    final events = <NearbyProximityChange>[];
    final subscription = p.changes.listen(events.add);
    final switches = <int, String?>{};
    String? last;
    _trace(p, 0, 9000, {
      'A': (t) => t < 5000 ? -58 : -40,
      'B': (t) => t < 1000 ? null : (t < 5000 ? -45 : -55),
    }, after: (t) {
      if (p.chosen != last) switches[t] = last = p.chosen;
    });
    _check(switches.toString() == '{500: A, 3500: B, 7000: A}',
        'Rival switches: $switches');
    final described = _describe(await _drain(events));
    _check(described == 'A:near* B:near A:near B:near* B:near A:near*',
        'Rival events: $described');
    await subscription.cancel();
    scenarios++;
  }

  // A rival must stay clearly nearer for the whole hold.
  {
    final p = NearbyProximity(const NearbyProximityConfig(
        window: Duration(milliseconds: 400),
        minSpan: Duration(milliseconds: 100),
        switchCooldown: Duration.zero));
    _trace(p, 0, 1000, {'A': (_) => -58});
    _trace(p, 1100, 4000, {
      'A': (_) => -58,
      'B': (t) => t < 1500 || t > 2300 ? -57 : -45,
    });
    _check(p.chosen == 'A', 'Short rival burst switched');
    int? switchedAt;
    _trace(p, 4100, 7000, {
      'A': (_) => -58,
      'B': (t) => t < 4500 ? -57 : -45,
    }, after: (t) {
      if (switchedAt == null && p.chosen == 'B') switchedAt = t;
    });
    _check(switchedAt != null && switchedAt! >= 5500 && switchedAt! <= 5900,
        'Held rival switched at $switchedAt');
    scenarios++;
  }

  // The two scales are pooled separately and never mixed or compared.
  {
    final p = NearbyProximity();
    for (var t = 0; t <= 4000; t += 100) {
      if (t % 400 == 0) p.addAdvertisement('A', -64, _ms(t));
      p.addLinkRssi('A', -40, _ms(t));
      _check(p.stateOf('A') == _far, 'Scales mixed at $t');
    }
    int? nearAt;
    for (var t = 4100; t <= 8000; t += 100) {
      p.addLinkRssi('A', -40, _ms(t));
      if (nearAt == null && p.stateOf('A') == _near) nearAt = t;
    }
    _check(nearAt == 7200, 'Link takes over after lostAfter: $nearAt');

    final q = NearbyProximity();
    _trace(q, 0, 3000, {'A': (_) => -55, 'B': (_) => -58});
    for (var t = 3100; t <= 9000; t += 100) {
      q
        ..addAdvertisement('A', -55, _ms(t))
        ..addAdvertisement('B', -58, _ms(t))
        ..addLinkRssi('B', -30, _ms(t));
    }
    _check(q.chosen == 'A', 'A link reading was compared with advertisements');

    // Handover keeps the state: no far blip when advertisements stop.
    final r = NearbyProximity();
    for (var t = 0; t <= 8000; t += 100) {
      if (t <= 3000) r.addAdvertisement('A', -45, _ms(t));
      if (t >= 2000) r.addLinkRssi('A', -55, _ms(t));
      if (t >= 600) _check(r.stateOf('A') == _near, 'Handover blip at $t');
    }
    scenarios++;
  }

  // Missing readings: a short gap holds the state, a long one loses it.
  {
    final p = NearbyProximity();
    _trace(p, 0, 3000, {'A': (_) => -45});
    for (var t = 3100; t <= 4400; t += 100) {
      p.advance(_ms(t));
      _check(p.stateOf('A') == _near, 'Short gap at $t');
    }
    _trace(p, 4500, 6000, {'A': (_) => -45},
        after: (t) => _check(p.stateOf('A') == _near, 'Resume at $t'));
    p
      ..advance(_ms(8000))
      ..addKnock(_ms(8000));
    _check(p.stateOf('A') == _near, 'A knock needs a median, not a memory');
    p.advance(_ms(8900));
    _check(p.stateOf('A') == _near, 'Within lostAfter');
    p.advance(_ms(9100));
    _check(p.stateOf('A') == _far && p.chosen == null, 'Lost after silence');
    _check(p.candidates.isEmpty, 'Lost candidate is forgotten');
    scenarios++;
  }

  // Out-of-order timestamps.
  {
    final p = NearbyProximity();
    _trace(p, 0, 3000, {'A': (_) => -45});
    for (var i = 0; i < 40; i++) {
      p.addAdvertisement('A', -95, _ms(2950));
    }
    _check(p.stateOf('A') == _near, 'Late readings were accepted');
    p.advance(_ms(1000));
    p.addAdvertisement('A', -45, _ms(3000));
    _check(p.stateOf('A') == _near, 'Equal timestamp');
    p.addAdvertisement('A', -45, _ms(3100));
    p.addKnock(_ms(2600));
    _check(p.stateOf('A') == _touching, 'A slightly late knock counts');
    p.resetTouch(_ms(3200));
    _check(p.stateOf('A') == _near, 'resetTouch');
    p
      ..addAdvertisement('A', -45, _ms(3300))
      ..addKnock(_ms(1700));
    _check(p.stateOf('A') == _near, 'A stale knock counted');
    p.addAdvertisement('Z', -40, _ms(1200));
    _check(p.candidates.length == 1, 'A reading older than the window');
    scenarios++;
  }

  // Readings outside -127..0 dBm are ignored.
  {
    final p = NearbyProximity();
    for (final rssi in [127, 1, -128]) {
      p.addAdvertisement('A', rssi, _ms(0));
    }
    _check(p.candidates.isEmpty, 'Invalid reading created a candidate');
    scenarios++;
  }

  // Peer knocks resolve phones side by side, even against the cooldown.
  {
    final p = NearbyProximity();
    _trace(p, 0, 3000, {'A': (_) => -45, 'B': (_) => -43}, after: (t) {
      if (t == 2000) p.addPeerKnock('B', _ms(t));
      if (t == 2100) p.addKnock(_ms(t));
    });
    _check(p.stateOf('B') == _touching && p.chosen == 'B',
        'Peer knock should pick B: ${p.stateOf('B')}, ${p.chosen}');
    _check(p.stateOf('A') == _near, 'A stays near');
    final q = NearbyProximity();
    _trace(q, 0, 3000, {'A': (_) => -45, 'B': (_) => -43}, after: (t) {
      if (t == 2100) q.addKnock(_ms(t));
    });
    _check(q.stateOf('A') == _touching && q.chosen == 'A',
        'Without peer knocks the chosen candidate is touched');
    scenarios++;
  }

  // Removal hands the choice to the next near candidate.
  {
    final p = NearbyProximity();
    final events = <NearbyProximityChange>[];
    final subscription = p.changes.listen(events.add);
    _trace(p, 0, 2000, {'A': (_) => -45, 'B': (_) => -50});
    await _drain(events);
    p.remove('A', _ms(2050));
    _check(p.chosen == 'B' && p.stateOf('A') == _far, 'Removal');
    _check(
        _describe(await _drain(events)) == 'A:far B:near*', 'Removal events');
    await subscription.cancel();
    scenarios++;
  }

  // Memory bounds: at most 64 candidates; far ones are evicted oldest first.
  {
    final p = NearbyProximity();
    for (var i = 0; i < 70; i++) {
      p.addAdvertisement('peer$i', -80, _ms(i));
    }
    _check(p.candidates.length == 64 && p.candidates.last == 'peer69',
        'Candidate bound: ${p.candidates.length}');
    scenarios++;
  }

  // Configuration checks.
  {
    for (final bad in <NearbyProximityConfig Function()>[
      () => const NearbyProximityConfig(
          advertisement: NearbyRssiThresholds(leaveNear: -50)),
      () => const NearbyProximityConfig(
          link: NearbyRssiThresholds(touchGate: -70)),
      () => const NearbyProximityConfig(
          advertisement: NearbyRssiThresholds(enterNear: 5)),
      () => const NearbyProximityConfig(window: Duration.zero),
      () => const NearbyProximityConfig(minSamples: 0),
      () => const NearbyProximityConfig(minSpan: Duration(seconds: 2)),
      () => const NearbyProximityConfig(enterRun: 0),
      () => const NearbyProximityConfig(leaveRun: 0),
      () => const NearbyProximityConfig(lostAfter: Duration.zero),
      () => const NearbyProximityConfig(rivalMargin: -1),
      () => const NearbyProximityConfig(touchWindow: Duration.zero),
    ]) {
      try {
        NearbyProximity(bad());
        throw StateError('Accepted an invalid configuration');
      } on ArgumentError {
        // Expected.
      }
    }
    scenarios++;
  }

  // After close, inputs are ignored and the stream is done.
  {
    final p = NearbyProximity();
    final done = Completer<void>();
    p.changes.listen(null, onDone: done.complete);
    await p.close();
    await done.future.timeout(const Duration(seconds: 1));
    p.addAdvertisement('A', -40, _ms(0));
    _check(p.candidates.isEmpty, 'Input after close');
    scenarios++;
  }

  print('PASS proximity: $scenarios scenarios');
}
