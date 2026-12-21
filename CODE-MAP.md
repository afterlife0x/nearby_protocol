# Code map

Repository layout of `nearby_protocol`, for a reviewer who wants to know what
each file holds before reading it. The SDK is one hand-written core library
plus two optional helper libraries; everything else is tests, an example,
tooling and metadata. There is no code generation: no `build_runner`, no
`part`/`part of`, no `*.g.dart`. All source and test files are hand-written.
The only generated artifacts are `pubspec.lock` (written by `dart pub get`,
committed) and the `.dart_tool/` resolution cache (generated, git-ignored); the
JavaScript and executable builds that `tool/verify.py` produces live in a
temporary directory and are never committed.

## What the SDK is and is not

* Transport-independent and Flutter-engine-independent. It runs on the Dart VM,
  as a compiled executable, and compiled to JavaScript on a Web Crypto runtime.
  It depends only on `crypto` and `cryptography`, not on `flutter`.
* The host supplies the transport. The host implements `NearbyChannel` (a
  reliable, ordered, untrusted bidirectional message link) and also provides the
  UI, the confirmation callback, the `purpose` string, and storage. The SDK
  provides pairing (`NearbyPairing.pair`) and, once the users agree, an ordered
  encrypted link (`NearbyVerifiedChannel`).
* The helpers are optional and imported separately. `nearby_large_message.dart`
  uses only the public API of the verified channel and adds no cryptography.
  `nearby_proximity.dart` is pure logic with no I/O, no timers and no
  dependency on the core; its output is a usability hint, never a security
  input.

## Tree

```
nearby_protocol/
  lib/
    nearby_protocol.dart    The core: pairing and the verified channel. Single
                            file (see below). Unchanged by the helpers.
    nearby_large_message.dart
                            Optional. One payload larger than a frame, sent as
                            a size header and parts over a verified channel,
                            with progress, a receiver limit and flow control.
    nearby_proximity.dart   Optional. Far/near/touching estimate from signal
                            strength and knocks. Pure logic; the app passes
                            readings with timestamps.
  example/
    exchange.dart           Runnable demo: two in-process endpoints over a
                            `Pipe` transport; pairs, exchanges one greeting and
                            a receipt. Compares codes in one process for
                            demonstration only. Also exposes `exchange(...)`
                            with a `beforeSend` hook reused by the test suite.
  test/
    sdk_test.dart           Entry test. Runs `lifecycleContract()`,
                            `largeMessageContract()` and `proximityContract()`,
                            drives the example with invalid-message injection,
                            and checks stalled-transport timeout/disconnect
                            failures. Prints `PASS nearby protocol contracts`.
    lifecycle_contract.dart Transport/lifecycle contract. Two in-memory
                            endpoints, real pairing, four scenarios: ordering +
                            write serialization, cancellation during a stalled
                            write, final-receipt preservation on disconnect,
                            uncertain delivery on transport failure. Prints
                            `PASS bidirectional ordering, ...`.
    large_message_contract.dart
                            Large-message contract over real pairings. Where a
                            misbehaving peer is needed, it speaks the wire
                            format by hand. Prints `PASS large messages: ...`.
    proximity_contract.dart Proximity contract with synthetic radio traces.
                            Prints `PASS proximity: ...`.
    interop_vm.dart         Cross-runtime test driver. Dart VM initiator; spawns
                            Node as the responder and runs 300 round trips.
                            Prints `PASS 300 Dart VM and Web Crypto round trips`.
    interop_web.dart        The responder endpoint, compiled to JavaScript and
                            run on Web Crypto. Mirrors the 300 round trips.
    interop_node.cjs        Minimal Node host for the compiled responder:
                            supplies Web Crypto and stdin/stdout line framing,
                            no DOM, no sockets.
  tool/
    verify.py               Single entry point for all checks. See AUDIT.md.
  .github/workflows/
    verify.yml              CI: runs `python3 tool/verify.py` on Ubuntu and
                            macOS with stable Dart and Node 24.
  analysis_options.yaml     Lints enforced by `dart analyze --fatal-infos`
                            (includes `cancel_subscriptions`, `unawaited_futures`).
  pubspec.yaml              Package metadata. `publish_to: none`. Deps: `crypto`,
                            `cryptography`. Dart SDK `>=3.5.0 <4.0.0`.
  pubspec.lock              Generated, committed. Resolved with `--enforce-lockfile`.
  README.md                 Integration and verification guide.
  SECURITY.md               Reporting guide; preview status.
  CONTRIBUTING.md           Local-check prerequisites and review checklist.
  CHANGELOG.md              Unreleased 0.1.0-dev.1 notes.
  LICENSE                   License.
  .dart_tool/               Generated resolution cache (git-ignored).
```

## Public surface of `lib/nearby_protocol.dart`

The library is a single file. Everything not prefixed with `_` is exported;
the private helpers listed last are not part of the API.

Exported:

* `NearbyChannel` — abstract interface the host implements: a `Stream<Uint8List>
  get incoming` and `Future<void> send(Uint8List message)`. One complete frame
  per stream event. This is the trust boundary with the transport.
* `NearbyRole` — enum `{ initiator, responder }`. The initiator starts the
  exchange and chooses the purpose; the responder must expect the same purpose.
* `NearbyPairing` — not constructible; exposes `static Future<NearbyVerifiedChannel>
  pair({channel, role, purpose, confirm, timeout})`. Runs the handshake and
  returns the verified channel only after both users confirm the code.
* `NearbyVerifiedChannel` — the authenticated encrypted link. Methods `send`,
  `receive([type])`, `close({abort})`, `fail(failure)`, `endAfterQueue(failure)`;
  field `purpose`.
* `NearbyException` implements `Exception`; carries a `NearbyFailure failure`
  and optional `String? detail`.
* `NearbyFailure` — enum `{ timeout, cancelled, mismatch, tampered, protocol,
  wrongPurpose, operation, disconnected }`.
* `nearbyCode(List<int> transcript)` — derives the comparison code from a
  transcript. Exposed for display/verification tooling.
* Constants: `nearbyCodeLength` (5), `nearbySymbolCount` (64),
  `nearbyMaxMessage` (6144), `nearbyMaxFramesPerDirection` (0x100000000 = 2^32).

Private (not exported, same file): `_Wire` (JSON-over-`NearbyChannel` framing
with single-failure state and the 256-frame inbound queue); the domain
constants `_version` (1), `_commitDomain` `"nearby-protocol/1/commit"`,
`_transcriptDomain` `"nearby-protocol/1/transcript"`, `_codeDomain`
`"nearby-protocol/1/code"`, `_keysInfo` `"nearby-protocol/1/keys"`; and the
helpers `_hash`, `_sha256`, `_equal`, `_text`, `_b64`.

## Public surface of `lib/nearby_large_message.dart`

Imports the core through `package:nearby_protocol/nearby_protocol.dart` and
uses only `NearbyVerifiedChannel.send`, `receive` and `fail`.

* `NearbyLargeMessage` — not constructible.
  * `static Future<void> send(NearbyVerifiedChannel channel, {required String
    kind, required Uint8List data, NearbyProgress? onProgress})`
  * `static Future<Uint8List> receive(NearbyVerifiedChannel channel, {required
    String kind, required int maxBytes, NearbyProgress? onProgress})`
* `NearbyProgress` — `typedef void Function(int done, int total)`.
* Constants: `nearbyLargePartBytes` (3072), `nearbyLargeMaxBytes`
  (16 MiB = 16777216).

Private: the message types `nearby-large/1/head`, `nearby-large/1/ack`,
`nearby-large/1/refuse`, `nearby-large/1/part`; `_ackEvery` (32, part of the
wire format) and `_window` (64, sender-local). The wire format is in the
README ("Large messages") and the library's doc comment. Failures the helper
detects are `NearbyFailure.protocol` with `detail` `tooLarge`, `wrongKind`,
`badHead`, `badPart` or `badAck`.

## Public surface of `lib/nearby_proximity.dart`

No imports beyond `dart:async` and `dart:collection`.

* `NearbyProximity([NearbyProximityConfig config])` — inputs
  `addAdvertisement(peer, rssi, at)`, `addLinkRssi(peer, rssi, at)`,
  `addKnock(at)`, `addPeerKnock(peer, at)`, `advance(now)`, `remove(peer, at)`,
  `resetTouch(at)`, `close()`; outputs `stateOf(peer)`, `chosen`,
  `candidates`, `changes` (a broadcast stream). `peer` is a `String`, `rssi` an
  `int` in dBm, `at` a `Duration` on one monotonic clock.
* `NearbyProximityState` — enum `{ far, near, touching }`.
* `NearbyProximityChange` — `peer`, `state`, `chosen`, `at`.
* `NearbyProximityConfig` — every threshold and duration, with defaults.
* `NearbyRssiThresholds` — `enterNear`, `leaveNear`, `touchGate` for one
  scale; the config holds one for advertisements and one for the connection.

Private: `_Candidate` (two pools, touched flag, state), `_Pool` (readings of
one scale for one candidate: window, lower median, run counter, level), and
the bounds `_maxCandidates` (64), `_maxKnocks` (8), `_maxSamples` (128).
