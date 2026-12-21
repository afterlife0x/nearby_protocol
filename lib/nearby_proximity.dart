/// Optional proximity hints for discovery and the touch step.
///
/// [NearbyProximity] turns signal-strength readings from the app's radio and
/// knocks from its accelerometer into a state for each nearby device: far,
/// near or touching. Use it to animate an approach and to decide when two
/// phones touched. It performs no input or output and keeps no timers. The app
/// passes every reading with a timestamp from one monotonic clock.
///
/// Proximity is a usability signal only. Signal strength can be spoofed or
/// relayed, and a knock can be faked or coincidental. It never replaces the
/// five-symbol comparison and must not be used as an authentication factor.
library;

import "dart:async";
import "dart:collection";

/// How near a candidate device is.
enum NearbyProximityState { far, near, touching }

/// Signal-strength thresholds in dBm for one measurement scale.
///
/// The defaults are starting points. Tune them on real devices: the reading at
/// touch varies by pair of phones, from about -33 to -51 dBm in the field
/// measurements cited in the README.
final class NearbyRssiThresholds {
  const NearbyRssiThresholds({
    this.enterNear = -60,
    this.leaveNear = -68,
    this.touchGate = -60,
  });

  /// A median at or above this counts toward entering near.
  final int enterNear;

  /// A median below this counts toward leaving near. A value below
  /// [enterNear] keeps a reading at the line from flickering.
  final int leaveNear;

  /// The median a candidate needs for a knock to count as a touch. It is
  /// lenient on purpose. The knock marks the moment of the touch; the gate
  /// only rules out a device across the room, so no table per phone model is
  /// needed.
  final int touchGate;
}

/// Tuning for [NearbyProximity]. Every default is a starting point to be
/// measured on real devices.
final class NearbyProximityConfig {
  const NearbyProximityConfig({
    this.advertisement = const NearbyRssiThresholds(),
    this.link = const NearbyRssiThresholds(),
    this.window = const Duration(seconds: 2),
    this.minSamples = 2,
    this.minSpan = const Duration(milliseconds: 350),
    this.enterRun = 2,
    this.leaveRun = 3,
    this.lostAfter = const Duration(seconds: 3),
    this.rivalMargin = 8,
    this.rivalHold = const Duration(seconds: 1),
    this.switchCooldown = const Duration(seconds: 3),
    this.touchWindow = const Duration(milliseconds: 1500),
    this.requirePeerKnock = false,
  });

  /// Thresholds for advertisement readings taken while scanning.
  final NearbyRssiThresholds advertisement;

  /// Thresholds for readings from an open connection. This is a separate
  /// scale: it is not a fixed offset from advertisement readings, so tune it
  /// separately.
  final NearbyRssiThresholds link;

  /// Readings older than this are dropped from the median.
  final Duration window;

  /// A median needs at least this many readings in the window...
  final int minSamples;

  /// ...spread over at least this much time.
  final Duration minSpan;

  /// Consecutive qualifying readings needed to enter near.
  final int enterRun;

  /// Consecutive qualifying readings needed to leave near.
  final int leaveRun;

  /// A scale with no reading for this long stops counting. A candidate with
  /// no counting scale is far and is then forgotten.
  final Duration lostAfter;

  /// Another near candidate can take over only when its advertisement median
  /// is more than this many dB stronger than the chosen candidate's.
  final int rivalMargin;

  /// How long the other candidate must stay stronger by more than
  /// [rivalMargin].
  final Duration rivalHold;

  /// The chosen candidate changes at most once in this period, except when it
  /// goes far, is removed or another candidate is touched.
  final Duration switchCooldown;

  /// A knock counts for this long, and a peer knock must be this close in
  /// time to the local knock.
  final Duration touchWindow;

  /// When true, a touch also needs the candidate's own knock within
  /// [touchWindow] of the local knock. Set it when the app relays the peer's
  /// knock. When false, a peer knock known at the moment of a local knock
  /// still selects between candidates.
  final bool requirePeerKnock;
}

/// A change in one candidate's state or in whether it is chosen.
final class NearbyProximityChange {
  const NearbyProximityChange(this.peer, this.state,
      {required this.chosen, required this.at});

  /// The candidate the change concerns.
  final String peer;

  /// Its state after the change.
  final NearbyProximityState state;

  /// Whether it is the chosen candidate after the change.
  final bool chosen;

  /// The time of the input that caused the change.
  final Duration at;

  @override
  String toString() => "NearbyProximityChange($peer, ${state.name}"
      "${chosen ? ", chosen" : ""}, $at)";
}

/// Estimates which nearby device is near or touching, from signal strength
/// and knocks.
///
/// Feed it advertisement readings ([addAdvertisement]), readings from an open
/// connection ([addLinkRssi]), local knocks ([addKnock]) and, when the app
/// relays them, the peer's knocks ([addPeerKnock]). Call [advance]
/// periodically, for example every 250 ms, so that time-based rules apply
/// between readings. All timestamps come from one monotonic clock, such as a
/// [Stopwatch]. Read the result with [stateOf] and [chosen], or listen to
/// [changes].
///
/// The rules:
///
/// * Each candidate keeps separate pools for advertisement and connection
///   readings. The two scales are never mixed in one median or compared with
///   each other. Advertisements decide while they arrive. When none has
///   arrived for [NearbyProximityConfig.lostAfter], connection readings decide,
///   starting from the current state.
/// * A median is the lower middle of the readings in the window. It needs
///   [NearbyProximityConfig.minSamples] readings spread over
///   [NearbyProximityConfig.minSpan]. A reading without a median breaks a run.
/// * Entering near takes [NearbyProximityConfig.enterRun] consecutive readings
///   at or above [NearbyRssiThresholds.enterNear]. Leaving takes
///   [NearbyProximityConfig.leaveRun] consecutive readings below
///   [NearbyRssiThresholds.leaveNear].
/// * The first candidate to become near is chosen. Another near candidate
///   takes over only when its advertisement median is stronger by more than
///   [NearbyProximityConfig.rivalMargin] for [NearbyProximityConfig.rivalHold],
///   and not within [NearbyProximityConfig.switchCooldown] of the last change.
/// * A local knock touches a candidate whose median reaches
///   [NearbyRssiThresholds.touchGate] within
///   [NearbyProximityConfig.touchWindow]. A matching peer knock narrows the
///   choice, and [NearbyProximityConfig.requirePeerKnock] makes it mandatory.
///   Otherwise the chosen candidate is preferred. The touched candidate
///   becomes chosen and stays touching until it leaves near or [resetTouch].
///
/// Readings outside -127 to 0 dBm are ignored; some platforms report 127 when
/// no reading is available. A reading older than the newest one in its pool,
/// or older than the window, is ignored. Time never runs backwards: an input
/// stamped before the latest one does not move the clock. At most 64
/// candidates and 128 readings per pool are kept; a new candidate replaces the
/// far one heard least recently.
///
/// Proximity is a usability signal only. Signal strength can be spoofed or
/// relayed, and a knock can be faked or coincidental. It never replaces the
/// five-symbol comparison and must not be used as an authentication factor.
class NearbyProximity {
  NearbyProximity([this.config = const NearbyProximityConfig()]) {
    _validate(config);
  }

  final NearbyProximityConfig config;

  static const _maxCandidates = 64;
  static const _maxKnocks = 8;

  final _candidates = <String, _Candidate>{};
  final _knocks = <Duration>[];
  final _peerKnocks = <String, List<Duration>>{};
  final _changes = StreamController<NearbyProximityChange>.broadcast();
  Duration? _now;
  String? _chosen;
  Duration _chosenAt = Duration.zero;
  String? _rival;
  Duration _rivalSince = Duration.zero;
  bool _closed = false;

  /// State changes, delivered asynchronously in order. Each event describes
  /// one candidate after an input. A change of the chosen candidate produces
  /// an event for each of the two candidates.
  Stream<NearbyProximityChange> get changes => _changes.stream;

  /// The candidate to connect to or show, or null when none is near.
  String? get chosen => _chosen;

  /// The candidates currently tracked, in the order they were first heard.
  List<String> get candidates => List.unmodifiable(_candidates.keys);

  /// The state of [peer]; far when it is unknown.
  NearbyProximityState stateOf(String peer) =>
      _candidates[peer]?.state ?? NearbyProximityState.far;

  /// Records the signal strength of an advertisement from [peer].
  void addAdvertisement(String peer, int rssi, Duration at) =>
      _sample(peer, rssi, at, link: false);

  /// Records the signal strength of the open connection to [peer]. Keep this
  /// separate from advertisements, even for the same device.
  void addLinkRssi(String peer, int rssi, Duration at) =>
      _sample(peer, rssi, at, link: true);

  /// Records a knock felt by this device, for example an accelerometer bump.
  void addKnock(Duration at) {
    if (_closed) return;
    _update(at, (now) {
      if (now - at > config.touchWindow) return null;
      _knocks
        ..add(at)
        ..sort();
      if (_knocks.length > _maxKnocks) _knocks.removeAt(0);
      return null;
    });
  }

  /// Records a knock reported by [peer], stamped on this device's clock, for
  /// example when its message arrived.
  void addPeerKnock(String peer, Duration at) {
    if (_closed) return;
    _update(at, (now) {
      if (now - at > config.touchWindow * 2) return null;
      if (!_peerKnocks.containsKey(peer) &&
          _peerKnocks.length >= _maxCandidates) {
        _peerKnocks.remove(_peerKnocks.keys.first);
      }
      final times = _peerKnocks.putIfAbsent(peer, () => [])
        ..add(at)
        ..sort();
      if (times.length > _maxKnocks) times.removeAt(0);
      return null;
    });
  }

  /// Applies time-based rules up to [now] without a new reading.
  void advance(Duration now) {
    if (_closed) return;
    final current = _now;
    if (current != null && now < current) return;
    _update(now, (_) => null);
  }

  /// Forgets [peer], for example when the radio reports it lost.
  void remove(String peer, Duration at) {
    if (_closed) return;
    _update(at, (_) {
      _candidates.remove(peer);
      _peerKnocks.remove(peer);
      if (_chosen == peer) _chosen = null;
      if (_rival == peer) _rival = null;
      return null;
    });
  }

  /// Returns a touching candidate to near and discards pending knocks, for
  /// example after a failed pairing, so that the users can touch again.
  void resetTouch(Duration at) {
    if (_closed) return;
    _update(at, (_) {
      for (final candidate in _candidates.values) {
        candidate.touched = false;
      }
      _knocks.clear();
      _peerKnocks.clear();
      return null;
    });
  }

  /// Stops [changes]. Later inputs are ignored.
  Future<void> close() {
    _closed = true;
    return _changes.close();
  }

  void _sample(String peer, int rssi, Duration at, {required bool link}) {
    if (_closed || rssi < -127 || rssi > 0) return;
    final current = _now;
    if (current != null && current - at > config.window) return;
    final existing = _candidates[peer];
    final pool = existing == null
        ? null
        : link
            ? existing.link
            : existing.advertisement;
    final newest = pool?.newest;
    if (newest != null && at < newest) return;
    if (existing == null && !_makeRoom()) return;
    _update(at, (_) {
      final candidate = _candidates.putIfAbsent(peer, () => _Candidate(config));
      return (link ? candidate.link : candidate.advertisement)..add(at, rssi);
    });
  }

  /// Applies one input, then the rules, then reports what changed. [apply]
  /// returns the pool that received a reading, if any.
  void _update(Duration at, _Pool? Function(Duration now) apply) {
    final before = _snapshot();
    final current = _now;
    final now = _now = current == null || at > current ? at : current;
    final reading = apply(now);
    _settle(now, reading);
    _emit(before, now);
  }

  Map<String, (NearbyProximityState, bool)> _snapshot() => {
        for (final MapEntry(:key, :value) in _candidates.entries)
          key: (value.state, key == _chosen),
      };

  void _emit(Map<String, (NearbyProximityState, bool)> before, Duration now) {
    final after = _snapshot();
    const absent = (NearbyProximityState.far, false);
    final events = <NearbyProximityChange>[
      for (final peer in {...before.keys, ...after.keys})
        if ((before[peer] ?? absent) != (after[peer] ?? absent))
          NearbyProximityChange(peer, (after[peer] ?? absent).$1,
              chosen: (after[peer] ?? absent).$2, at: now),
    ];
    // A candidate that stops being chosen is reported first.
    for (final event in [
      ...events.where((event) => !event.chosen),
      ...events.where((event) => event.chosen),
    ]) {
      _changes.add(event);
    }
  }

  void _settle(Duration now, _Pool? reading) {
    for (final candidate in _candidates.values) {
      candidate.advertisement.expire(now);
      candidate.link.expire(now);
      final deciding = candidate.advertisement.live(now)
          ? candidate.advertisement
          : candidate.link.live(now)
              ? candidate.link
              : null;
      if (!identical(deciding, candidate.deciding)) {
        // The scale that takes over starts from the current state and moves
        // it with its own thresholds and runs.
        deciding?.restart(near: candidate.state != NearbyProximityState.far);
        candidate.deciding = deciding;
      }
    }
    reading?.classify();
    for (final candidate in _candidates.values) {
      candidate.refresh();
    }
    _touch(now);
    _choose(now);
    _candidates.removeWhere((peer, candidate) =>
        peer != _chosen &&
        candidate.state == NearbyProximityState.far &&
        !candidate.advertisement.live(now) &&
        !candidate.link.live(now));
  }

  void _touch(Duration now) {
    _knocks.removeWhere((knock) => now - knock > config.touchWindow);
    for (final times in _peerKnocks.values) {
      times.removeWhere((knock) => now - knock > config.touchWindow * 2);
    }
    _peerKnocks.removeWhere((_, times) => times.isEmpty);
    if (_knocks.isEmpty) return;
    bool matches(String peer) =>
        _peerKnocks[peer]?.any((time) => _knocks
            .any((knock) => (time - knock).abs() <= config.touchWindow)) ??
        false;
    var eligible = [
      for (final MapEntry(:key, :value) in _candidates.entries)
        if (value.gateMargin() != null) key,
    ];
    final matched = eligible.where(matches).toList();
    if (config.requirePeerKnock || matched.isNotEmpty) eligible = matched;
    if (eligible.isEmpty) return;
    final target = eligible.contains(_chosen)
        ? _chosen!
        : eligible.reduce((best, peer) =>
            _candidates[peer]!.gateMargin()! > _candidates[best]!.gateMargin()!
                ? peer
                : best);
    _knocks.clear();
    _peerKnocks.remove(target);
    for (final MapEntry(:key, :value) in _candidates.entries) {
      if (key != target && value.touched) {
        value
          ..touched = false
          ..refresh();
      }
    }
    final candidate = _candidates[target]!;
    candidate.deciding!.restart(near: true);
    candidate
      ..touched = true
      ..refresh();
    if (_chosen != target) {
      _chosen = target;
      _chosenAt = now;
      _rival = null;
    }
  }

  void _choose(Duration now) {
    final current = _candidates[_chosen];
    if (current == null || current.state == NearbyProximityState.far) {
      final best = _best(except: null);
      if (best != _chosen) {
        _chosen = best;
        _chosenAt = now;
      }
      _rival = null;
      return;
    }
    if (current.state == NearbyProximityState.touching) {
      _rival = null;
      return;
    }
    // Only advertisement medians are compared between candidates.
    final mine = current.advertisement.median();
    final rival = _best(except: _chosen);
    final theirs =
        rival == null ? null : _candidates[rival]!.advertisement.median();
    if (mine == null || theirs == null || theirs <= mine + config.rivalMargin) {
      _rival = null;
      return;
    }
    if (_rival != rival) {
      _rival = rival;
      _rivalSince = now;
    }
    if (now - _rivalSince >= config.rivalHold &&
        now - _chosenAt >= config.switchCooldown) {
      _chosen = rival;
      _chosenAt = now;
      _rival = null;
    }
  }

  /// The near candidate with the strongest advertisement median. Candidates
  /// without one rank last; ties go to the one heard first.
  String? _best({required String? except}) {
    String? best;
    int? strongest;
    for (final MapEntry(:key, :value) in _candidates.entries) {
      if (key == except || value.state == NearbyProximityState.far) continue;
      final median = value.advertisement.median();
      if (best == null ||
          (median != null && (strongest == null || median > strongest))) {
        best = key;
        strongest = median;
      }
    }
    return best;
  }

  bool _makeRoom() {
    if (_candidates.length < _maxCandidates) return true;
    String? oldest;
    Duration? heard;
    for (final MapEntry(:key, :value) in _candidates.entries) {
      if (key == _chosen || value.state != NearbyProximityState.far) continue;
      final last = value.lastHeard;
      if (heard == null || last < heard) {
        oldest = key;
        heard = last;
      }
    }
    if (oldest == null) return false;
    _candidates.remove(oldest);
    return true;
  }

  static void _validate(NearbyProximityConfig config) {
    void check(bool ok, String name, Object? value) {
      if (!ok) throw ArgumentError.value(value, name);
    }

    for (final (name, scale) in [
      ("advertisement", config.advertisement),
      ("link", config.link),
    ]) {
      bool dbm(int value) => value >= -127 && value <= 0;
      check(dbm(scale.enterNear), "$name.enterNear", scale.enterNear);
      check(dbm(scale.leaveNear) && scale.leaveNear <= scale.enterNear,
          "$name.leaveNear", scale.leaveNear);
      check(dbm(scale.touchGate) && scale.touchGate >= scale.leaveNear,
          "$name.touchGate", scale.touchGate);
    }
    check(config.window > Duration.zero, "window", config.window);
    check(config.minSamples >= 1, "minSamples", config.minSamples);
    check(config.minSpan >= Duration.zero && config.minSpan < config.window,
        "minSpan", config.minSpan);
    check(config.enterRun >= 1, "enterRun", config.enterRun);
    check(config.leaveRun >= 1, "leaveRun", config.leaveRun);
    check(config.lostAfter > Duration.zero, "lostAfter", config.lostAfter);
    check(config.rivalMargin >= 0, "rivalMargin", config.rivalMargin);
    check(config.rivalHold >= Duration.zero, "rivalHold", config.rivalHold);
    check(config.switchCooldown >= Duration.zero, "switchCooldown",
        config.switchCooldown);
    check(
        config.touchWindow > Duration.zero, "touchWindow", config.touchWindow);
  }
}

final class _Candidate {
  _Candidate(NearbyProximityConfig config)
      : advertisement = _Pool(config, config.advertisement),
        link = _Pool(config, config.link);

  final _Pool advertisement;
  final _Pool link;
  _Pool? deciding;
  bool touched = false;
  NearbyProximityState state = NearbyProximityState.far;

  Duration get lastHeard {
    final a = advertisement.newest, b = link.newest;
    if (a == null) return b ?? Duration.zero;
    if (b == null) return a;
    return a > b ? a : b;
  }

  void refresh() {
    if (deciding?.near != true) {
      touched = false;
      state = NearbyProximityState.far;
    } else {
      state =
          touched ? NearbyProximityState.touching : NearbyProximityState.near;
    }
  }

  /// How far the deciding median is above its touch gate, or null when it is
  /// below the gate or there is no median.
  int? gateMargin() {
    final pool = deciding;
    final median = pool?.median();
    if (pool == null || median == null) return null;
    final margin = median - pool.thresholds.touchGate;
    return margin >= 0 ? margin : null;
  }
}

final class _Pool {
  _Pool(this.config, this.thresholds);

  final NearbyProximityConfig config;
  final NearbyRssiThresholds thresholds;
  static const _maxSamples = 128;
  final _samples = ListQueue<(Duration, int)>();
  Duration? newest;
  bool near = false;
  int _run = 0;
  int? _median;
  bool _stale = true;

  bool live(Duration now) {
    final last = newest;
    return last != null && now - last <= config.lostAfter;
  }

  void add(Duration at, int rssi) {
    _samples.add((at, rssi));
    if (_samples.length > _maxSamples) _samples.removeFirst();
    newest = at;
    _stale = true;
  }

  void expire(Duration now) {
    while (_samples.isNotEmpty && now - _samples.first.$1 > config.window) {
      _samples.removeFirst();
      _stale = true;
    }
    if (!live(now) && (near || _run != 0 || _samples.isNotEmpty)) {
      _samples.clear();
      near = false;
      _run = 0;
      _stale = true;
    }
  }

  void restart({required bool near}) {
    this.near = near;
    _run = 0;
  }

  /// The lower median, or null without enough readings over enough time.
  int? median() {
    if (_stale) {
      _stale = false;
      _median = null;
      if (_samples.length >= config.minSamples &&
          _samples.last.$1 - _samples.first.$1 >= config.minSpan) {
        final values = [for (final (_, rssi) in _samples) rssi]..sort();
        _median = values[(values.length - 1) ~/ 2];
      }
    }
    return _median;
  }

  /// Counts the newest reading toward a change of level.
  void classify() {
    final value = median();
    final toward = value != null &&
        (near ? value < thresholds.leaveNear : value >= thresholds.enterNear);
    if (!toward) {
      _run = 0;
      return;
    }
    if (++_run >= (near ? config.leaveRun : config.enterRun)) {
      near = !near;
      _run = 0;
    }
  }
}
