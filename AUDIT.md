# Audit guide

A numbered reading order for reviewing the security-critical paths of
`nearby_protocol`, with exact files and functions, and the test that exercises
each property. The core is one file, `lib/nearby_protocol.dart`; sections 1 to
3 cover it. Sections 4 and 5 cover the optional helpers in
`lib/nearby_large_message.dart` and `lib/nearby_proximity.dart`. References are
to functions, not line numbers, because the files change.

## Trust boundaries

* The host supplies the radio/transport (`NearbyChannel`), the UI, the
  confirmation callback, and the `purpose` string.
* The SDK supplies pairing and, after both users confirm, an ordered encrypted
  channel. It treats every inbound frame as untrusted until authenticated.
* What a matching code proves: both devices agree on this exchange, under the
  protocol assumptions (independent display comparison, a secure RNG, an intact
  AES-GCM/X25519/HKDF implementation). What it does **not** prove: it does not
  identify a wallet, does not authorize a payment, and does not establish
  physical proximity. The host layers those meanings on top. This matches the
  README ("Matching proves agreement for this exchange under the protocol
  assumptions. It does not identify a wallet, authorize a payment or establish
  physical proximity.").
* Proximity estimates (`NearbyProximity`) are not a trust input. Nothing in
  pairing or the verified channel reads them. Signal strength can be spoofed or
  relayed and a knock can be faked; the five-symbol comparison stays the only
  check that the users talk to each other.

## Reading order

### 1. Pairing handshake

Read in `lib/nearby_protocol.dart`:

* `NearbyPairing.pair` — argument validation (`purpose` nonempty and <= 64 code
  units; positive `timeout`), wires the deadline that covers setup and both
  users' decisions, and guarantees cleanup: on any failure it calls
  `wire.fail`, then `wire.close().ignore()` and `wire.abort().ignore()` so a
  stalled transport write cannot hold the caller past `timeout`.
* `NearbyPairing._pair` — the protocol itself. Confirm each step:
  * Ephemeral keys: `_x25519.newKeyPair()` per call (field `_x25519 = X25519()`),
    public key extracted with `extractPublicKey()`. A fresh 32-byte nonce is
    drawn from `Random.secure()` (local `nonce()`).
  * Commit-before-reveal ordering. Responder branch: reads `hello`, checks
    `v == _version` and the `purpose`, then sends `commit` = `_hash(_commitDomain,
    [purpose, ownKey, ownNonce])` before it has seen the initiator's key.
    Initiator branch: sends `hello`, receives the `commit`, sends its `key`
    (`k`,`n`), then receives the responder's `reveal` and checks that
    `_hash(_commitDomain, [purpose, responderKey, responderNonce])` equals the
    earlier commitment (`_equal`, constant-time) — mismatch fails `tampered`.
    This ordering limits a man-in-the-middle to a single guess at the 30-bit
    code.
  * Shared secret: `_x25519.sharedSecretKey(...)` then a low-order-point guard
    (`shared.every((b) => b == 0)` fails `tampered`).
  * Transcript binding: `transcript = _hash(_transcriptDomain, [purpose,
    initiatorKey, responderKey, initiatorNonce, responderNonce])`. The purpose
    and both sides' key+nonce are bound into everything derived from it.
  * Verification code: `nearbyCode(transcript)` = `_hash(_codeDomain,
    [transcript])`, taking the top 32 bits of the digest and emitting
    `nearbyCodeLength` (5) symbols of 6 bits each (`(bits >> (26 - 6*i)) & 0x3f`),
    i.e. 30 bits total, each symbol in `[0, nearbySymbolCount)` = `[0, 64)`.
  * Confirmation and readiness: the code is shown via the host `confirm`
    callback, raced against `wire.failed` so a peer that vanishes mid-decision
    resolves to "no". Only on a `true` result does each side send and receive
    an authenticated `ready` frame over the verified channel before `pair`
    returns. A `false`/mismatch fails `mismatch`.
* Key derivation: still inside `_pair`, `Hkdf(hmac: Hmac.sha256(),
  outputLength: 64)` with `secretKey = shared`, `nonce = transcript`,
  `info = _keysInfo` (`"nearby-protocol/1/keys"`) produces 64 bytes split into
  two 32-byte AES-256 keys: `toResponder` (bytes 0..32) and `toInitiator`
  (bytes 32..64). Each role keeps the two keys with opposite send/receive
  assignment and labels `i2r`/`r2i`.

Proven by: `test/lifecycle_contract.dart` `_session` / `open` — both endpoints
pair for real and their `confirm` callbacks assert the code has
`nearbyCodeLength` symbols, each in `[0, nearbySymbolCount)`, and that the two
sides derive the **same** code (`code.join(',') == other`). The same full
handshake, transcript, HKDF and `ready` exchange are run end-to-end 300 times
across runtimes by `test/interop_vm.dart` + `test/interop_web.dart`.
Purpose mismatch (`wrongPurpose`) and version mismatch (`protocol`) paths are
present in `_pair` but are not covered by a dedicated negative test (see
"Gaps").

### 2. The verified channel

Read `NearbyVerifiedChannel`:

* Construction `NearbyVerifiedChannel._` — per-direction AES-256-GCM:
  `_sendKey`/`_receiveKey` from HKDF above; associated data `_sendAad` =
  `"$purpose/$sendLabel"`, `_receiveAad` = `"$purpose/$receiveLabel"`, binding
  purpose and direction into every frame. `_aes = AesGcm.with256bits()`.
* Send path — `send` then `_sendNext`:
  * `send` requires a string `t`, encodes the JSON, rejects anything over
    `nearbyMaxMessage` (6144) as `protocol`, and chains onto `_sendTail` so
    sends run one at a time.
  * `_sendNext` refuses an oversize frame (accounting for the `box` envelope,
    the 16-byte GCM tag and Base64 rounding) **before** consuming a sequence
    number, then uses `nonceCounter = _sent++` as the nonce and emits
    `{"t":"box","n":nonceCounter,"d": base64(cipherText||mac)}`. Serial sends
    guarantee counter order on the wire and that no two frames reuse a nonce
    under one key. On an uncertain write it fails the session (`operation` or
    the inner failure); an orderly remote end (`_wire._ending`) is rethrown so
    queued inbound frames survive.
  * Nonce construction `_nonce(counter)` — 12 bytes, big-endian `uint32` counter
    in the last 4 bytes, left-padded with zeroes; rejects `counter < 0` or
    `>= nearbyMaxFramesPerDirection` as `operation`.
* Receive path — `receive([type])` then `_receiveNext`:
  * Reads are serialized on `_receiveTail`, independent of the send direction.
  * `_receiveNext` reads the next `box`, rejects a counter `>=
    nearbyMaxFramesPerDirection` (`operation`), then **rejects any frame whose
    `n` is not the expected `_received`** as `tampered` — this is what rejects
    reordered and replayed frames. It decrypts with `_nonce(_received)` and
    `_receiveAad`; any Base64, length (`< 16`), authentication or JSON failure
    is caught and fails `tampered` — this rejects modified frames. Only on
    success is `_received` incremented, after which the type is checked
    (`protocol` on mismatch).
* Frame cap and queue: `nearbyMaxMessage` = 6144 bytes per frame (including JSON,
  Base64 and the GCM tag); the inbound queue holds up to 256 frames
  (`_Wire._maxQueued`), and a peer that exceeds it is cut off (`protocol`, in
  `_Wire._receive`). Rekey limit: `nearbyMaxFramesPerDirection` = 2^32 frames
  per direction, counting the `ready` frame; both `_sendNext`/`_nonce` and
  `_receiveNext` enforce it.

Proven by:

* Ordering and write serialization — `test/lifecycle_contract.dart`, first
  `_session`: 128 concurrent sends per direction, each read back in order
  (`item['index'].single == index`), with `left.peak == 1 && right.peak == 1`
  asserting transport writes never overlap. A payload list is mutated right
  after `send` to prove the frame is captured before the buffer is reused.
  Round-trip integrity of the counter and the keys across runtimes —
  `test/interop_vm.dart` / `test/interop_web.dart`, 300 ordered `ping`/`pong`
  frames with non-ASCII payloads checked for exact `n` and text.
* Oversize and malformed sends — `test/sdk_test.dart` `beforeSend`: a 5000-byte
  payload and a map with no `t` are each refused as `protocol`, and the
  following greeting is still sent and received in order (the refusal did not
  advance the sequence number). `test/lifecycle_contract.dart` also refuses an
  unserializable value (`Object()`) as `protocol`, then continues on the same
  channel.
* Integrity against an adversarial transport — the `tampered` rejections
  (wrong `n`, failed GCM authentication, malformed ciphertext) and the
  256-frame flood cutoff are enforced by the code paths above but are **not**
  exercised by a dedicated negative test. See "Gaps".

### 3. Lifecycle

Read `_Wire` and `NearbyVerifiedChannel`:

* Overlapping reads/writes serialization — `_Wire.send` allows one in-flight
  write (`_writing`, `StateError` if a second overlaps); `NearbyVerifiedChannel`
  queues sends on `_sendTail` and reads on `_receiveTail`, independently.
* Cancellation during a stalled transport write — `_Wire.send` completes the
  local wait through `_finishWrite` and does not depend on the driver's future
  resolving; `_receive`/`next` resolve on `fail`. `NearbyVerifiedChannel.fail`
  forwards to `_wire.fail`.
* `fail`/`close` and best-effort abort — `close({abort})` calls
  `_wire.fail(NearbyFailure.cancelled)` to stop local waits immediately, is
  idempotent (`_closing ??=`), and `_dispose` cancels the inbound subscription
  (`_wire.close()` = `_subscription.cancel()`) and, only on the first call with
  `abort: true`, sends one best-effort `abort` frame with a one-second deadline
  (`_Wire.abort`).
* Orderly remote end — `_Wire.endAfterQueue` / `_ending`: a peer `abort` or
  stream `onDone` keeps already-queued authenticated frames readable in order;
  reads fail with the end reason only after the queue drains.
* Who releases the radio — the SDK cancels the subscription it created on
  `NearbyChannel.incoming`, but the host owns the transport and must release the
  underlying radio/socket (and close its own controllers). Per the README:
  "Transport subscription cancellation remains the responsibility of the driver.
  The host must also release the radio or socket."

Proven by `test/lifecycle_contract.dart`:

* Cancellation during a stalled write (second `_session`): with the transport
  gated mid-write, two sends and two receives all fail `cancelled`;
  `a.close(abort: true)` returns promptly; `identical(close, a.close())` proves
  idempotency; exactly one best-effort abort is attempted (`left.sent == before
  + 1`); a late driver error is absorbed with no second completion; a later send
  still fails `cancelled`.
* Final receipt preserved on disconnect (third `_session`): a queued `receipt`
  (value 7) is still delivered by `a.receive('receipt')` after
  `left.input.close()`, and only the following `a.receive()` fails
  `disconnected`.
* Uncertain delivery on transport failure (fourth `_session`): with the
  transport offline, two sends and one receive fail `operation`, and only one
  write is attempted (`left.sent == before + 1`) — delivery is uncertain and the
  session must be re-paired.
* No listener leak — every `_session` asserts `!left.input.hasListener &&
  !right.input.hasListener` after `close`, proving the SDK cancels its
  subscription. `test/sdk_test.dart` asserts the same (`!transport.input
  .hasListener`) for the stalled timeout and the errored (`disconnected`)
  transport, where it also confirms a stalled write does not outlive the
  deadline.

### 4. Large messages (optional helper)

Read `lib/nearby_large_message.dart`. It uses only the public
`NearbyVerifiedChannel.send`, `receive` and `fail`, and adds no keys, nonces or
MACs. Order, integrity, replay protection between frames and the binding of
purpose and direction come from the channel in section 2.

* `NearbyLargeMessage.send` — checks `kind` (1 to 64 code units) and the size
  (at most `nearbyLargeMaxBytes`, 16 MiB) before touching the channel. Copies
  `data` when called and overwrites the copy with zeroes in `finally`. Sends
  the head, waits for the acknowledgement of 0 parts (or a refusal, which fails
  as `tooLarge` or `wrongKind`), then sends parts in order with at most 64
  unacknowledged. It reads every scheduled acknowledgement, so it completes
  only after the receiver acknowledged the last part. Any error fails the
  channel.
* `NearbyLargeMessage.receive` — checks `kind` and `maxBytes` (1 to 16 MiB).
  Reads the head with `receive("nearby-large/1/head")`, so any other message
  type fails `protocol` in the core. Requires exactly the keys `t`, `kind`,
  `size` and a non-negative integer size (`badHead`). A different kind or a
  size above `maxBytes` is refused with an authenticated `refuse` message and
  fails before the buffer is allocated or any part is read. Each part must have
  exactly the keys `t`, `i`, `d`, the next index (rejects out-of-order and
  duplicate parts), and Base64 that decodes to exactly
  `min(3072, remaining)` bytes and re-encodes to the same text (rejects short,
  overlong and non-canonical parts) — all `badPart`. Decoded part bytes are
  overwritten after copying; on failure the partial buffer is overwritten and
  the channel fails.
* Scope of the checks: the channel already rejects reordered, replayed and
  modified frames from the transport as `tampered`. The index and length
  checks guard against a paired peer that is faulty or hostile.
* Flow control: the core cuts off a peer at 256 queued frames. The sender
  keeps at most 64 parts unacknowledged and the receiver acknowledges every 32,
  so a transfer never queues more than 64 parts at the receiver.
* Frame fit: the largest part (index 5461, 3072 bytes as 4096 Base64
  characters) is 4139 bytes of JSON and 5573 bytes once sealed with the largest
  counter, below `nearbyMaxMessage` (6144).
* Message types begin with `nearby-large/1/`; the version is part of the type.
  Applications must not use that prefix. A transfer occupies the channel in
  both directions until both calls return.

Proven by `test/large_message_contract.dart`:

* Frame fit — the first scenario computes the sealed size of the largest part
  with counter 2^32 - 1 and checks it against `nearbyMaxMessage`.
* Round trip — 200,000 bytes (66 parts, more than the window) with the exact
  progress list on both sides; the caller zeroes its buffer right after
  calling `send` and the payload still arrives intact (copy on call); then a
  transfer the other way and an ordinary message, showing the channel stays in
  step.
* Boundary sizes 0, 1, 3071, 3072, 3073 and 196,608 bytes on one channel, with
  progress.
* Receiver limit — exactly `maxBytes` passes; one byte more fails both sides
  with `tooLarge`, no progress is reported, the sender's transport carried only
  the head, and both channels refuse further sends. A head above 16 MiB with
  `maxBytes` at 16 MiB is refused with `why: "size"`.
* Wrong kind — both sides fail with `wrongKind`.
* Flow control — against a hand-written receiver, the sender stops at exactly
  64 unacknowledged parts (checked again after 100 ms), resumes on the
  acknowledgements of 32 and 64 parts, and completes only after the final one.
* Misbehaving sender, each on a fresh pairing, receiver fails `badPart`: out
  of order, duplicate, overlong, overlong last part, short part, unpadded
  Base64, non-zero padding bits, URL-safe alphabet, invalid Base64, extra key,
  missing index, index as text. An ordinary message instead of a part fails
  `protocol`.
* Malformed heads fail `badHead`: negative, text and fractional sizes, missing
  size, missing or non-text kind, extra key. A head where the application
  expects an ordinary message fails `protocol`.
* Misbehaving receiver, sender fails `badAck`: wrong count, ordinary message,
  extra key, unknown refusal reason, refusal after the first acknowledgement.
* Interruption — the transport ends mid-transfer: the part already received is
  processed, then `disconnected`. The receiving application closes with an
  abort: both sides fail `cancelled`. A sender that stops: the application's
  deadline (`fail(timeout)`) ends the wait.
* A progress callback that throws, on either side, stops the transfer,
  propagates the error and fails the channel with `operation`.
* Invalid arguments raise `ArgumentError` before anything is sent, and the
  channel stays usable.

### 5. Proximity hints (optional helper)

Read `lib/nearby_proximity.dart`. It performs no I/O, starts no timers and does
not import the core. Its worst outcome is a wrong hint: an animation at the
wrong time, or the application connecting to the wrong device, which the
five-symbol comparison then rejects. Anyone in radio range can spoof, relay or
jam signal strength; the library does not try to detect that.

* `_Pool` — the readings of one scale for one candidate. `expire` drops
  readings older than the window and resets a pool silent for `lostAfter`.
  `median` is the lower median and needs `minSamples` readings over `minSpan`.
  `classify` counts consecutive readings toward entering near (at or above
  `enterNear`) or leaving it (below `leaveNear`); a reading without a median
  breaks the run.
* `NearbyProximity._settle` — per candidate, advertisements decide while live,
  otherwise the connection pool decides. The pool that takes over starts from
  the current state. Then `_touch`, `_choose`, and forgetting far, silent
  candidates.
* `_touch` — a pending local knock (at most `touchWindow` old) touches a
  candidate whose deciding median is at or above `touchGate`. Matching peer
  knocks narrow the choice; `requirePeerKnock` makes them mandatory. The chosen
  candidate is preferred, then the largest margin over the gate. Knocks are
  consumed, and the touched candidate becomes chosen.
* `_choose` — when the chosen candidate goes far or is removed, the strongest
  near one is chosen. Otherwise a rival must read more than `rivalMargin`
  stronger on advertisement medians for `rivalHold`, outside `switchCooldown`.
  No switching while the chosen candidate is touching. Connection readings are
  never compared between candidates.
* Input hygiene — readings outside -127 to 0 dBm are ignored; readings older
  than the newest in their pool, or than the window, are ignored; time never
  moves backwards; at most 64 candidates (a new one replaces the far candidate
  heard least recently), 128 readings per pool and 8 knocks are kept.

Defaults, all in `NearbyProximityConfig`, are starting points derived from the
field measurements credited in the README. They have not been measured on
devices for this library.

| Setting | Default | Reason |
|---|---|---|
| `window`, `minSamples`, `minSpan` | 2 s, 2, 350 ms | Readings kept for 2 s; a device counts after two readings at least 0.35 s apart |
| Median | lower | A pair is read at its weaker reading; one strong reflection is not enough |
| `enterNear`, `leaveNear` | -60, -68 dBm | Weaker than every touching reading measured (-33 to -51 dBm), so the approach shows before contact; an 8 dB gap against flicker |
| `enterRun`, `leaveRun` | 2, 3 | Two readings in a row to show, three to hide |
| `lostAfter` | 3 s | No reading for 3 s ends the candidate |
| `touchGate` | -60 dBm | 9 dB below the weakest touching reading measured; rules out a device across the room |
| `rivalMargin`, `rivalHold`, `switchCooldown` | 8 dB, 1 s, 3 s | Phones side by side differed by up to 8 dB; a full second; at most once in three seconds |
| `touchWindow` | 1500 ms | The touch window of the reference integration |
| `link` thresholds | as advertisement | The scales differed by -10 to +15 dB with no fixed offset; tune separately |

Proven by `test/proximity_contract.dart` (synthetic traces, readings every
100 ms unless stated):

* Approach, touch and walk away — near only after the median reaches -60 dBm
  for two readings, touching exactly at the knock, back to far only after
  three readings below -68 dBm, with the event stream `near, touching, far`;
  the silent candidate is then forgotten.
* Proximity without a knock stays near; a knock without proximity does
  nothing and expires; a knock just before the readings reach the gate counts
  at 2100 ms; a double knock from a device at -72 dBm does not count.
* Peer knocks with `requirePeerKnock` — after the local knock, before it,
  missing, and outside the window.
* Flicker — fast noise around -60 dBm: at most one change, while a control
  configuration without window, runs or gap flips more than 40 times. A slow
  wander across -60 and then -68 dBm: exactly one change each, while the same
  trace without the gap flips at least four times.
* A pair of readings (-50 and -70 dBm) stays far; two readings 100 ms apart
  cannot carry a touch, a third 400 ms after the first can.
* Side by side — noise within 8 dB, and exactly 8 dB stronger: no switch.
* Rival switching — a stronger rival takes over at 3500 ms (bound by the
  cooldown from the first choice at 500 ms) and the first device takes back at
  7000 ms (bound by the hold); the event stream reports the old choice first.
  A rival burst shorter than the hold does not switch. A touched device keeps
  the choice against a rival 20 dB stronger until `resetTouch`.
* Scales — link readings at -40 dBm beside advertisements at -64 dBm stay far;
  the link takes over only after advertisements are silent for 3 s; link
  readings of -30 dBm on the weaker of two devices do not make it chosen,
  because only advertisement medians are compared; handover from
  advertisements to the link shows no far blip.
* Missing readings — a 1.5 s gap between readings holds near; a knock with too few readings in
  the window does not touch; silence over 3 s ends the candidate.
* Out of order — 40 late readings at -95 dBm are ignored; `advance` to an
  earlier time has no effect; a knock 500 ms late counts, one 1600 ms late does
  not; a reading older than the window creates no candidate.
* Invalid readings (127, 1, -128 dBm), removal events, the 64-candidate bound,
  configuration checks and `close`.

## Gaps (claims enforced by code but without a dedicated test)

Stated plainly so a reviewer reads the code for these rather than assuming a
test covers them:

* No test injects a tampered, replayed, or reordered `box` frame and asserts a
  `tampered` failure; the rejection lives in `_receiveNext` only.
* No test drives the `wrongPurpose`, version-`protocol`, commit-mismatch, or
  low-order-point branches of `_pair`.
* No test reaches the 256-frame queue cutoff or the 2^32 rekey limit; those
  bounds are enforced in code but not exercised.
* Large messages: overwriting the sender's copy, decoded parts and a partial
  receive buffer with zeroes is not observable from a test. JSON and Base64
  strings made inside the channel cannot be overwritten from Dart. There is no
  fuzzing of the framing.
* Proximity: the defaults are not validated on real radios for this library,
  and no recorded device trace is replayed. Android and iOS report signal
  strength differently. Events on `changes` are delivered asynchronously, so a
  listener can run after later inputs; each event carries its own state.

## Run all checks

```sh
python3 tool/verify.py
```

Add `--offline` when the pub cache is already populated (it passes `--offline`
to `dart pub get --enforce-lockfile`). `tool/verify.py` resolves the lockfile,
asserts a standalone Dart SDK (package present, `flutter` absent), then runs:
`dart analyze --fatal-infos`; `dart format --set-exit-if-changed` over `lib`,
`example`, `test`; `dart example/exchange.dart`; the contract suite
`test/sdk_test.dart` (lifecycle, large-message and proximity contracts, then
the example and stalled-transport checks) in the VM, compiled to a native
executable, and compiled to JavaScript run on Node's Web Crypto — each checked
for the `PASS nearby protocol contracts` marker; and the cross-runtime interop
(`interop_web.dart` compiled to JS, driven by `interop_vm.dart`) checked for
`PASS 300 Dart VM and Web Crypto round trips`. CI runs the same command on
Ubuntu and macOS (`.github/workflows/verify.yml`).
