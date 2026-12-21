# Nearby Protocol

Nearby Protocol is a Dart library for pairing two peers and exchanging ordered messages over a bidirectional transport. The app supplies discovery, transport, the comparison screen and storage. The library works without Flutter. This is a development preview.

The [Cake Wallet walkthrough](docs/cake-wallet.md) follows a Guardian handoff from the integrated [afterlife0x fork](https://github.com/afterlife0x/cake_wallet/tree/main) to Cupcake.

For a reviewer's reading order, see the [code map](CODE-MAP.md) and the [audit guide](AUDIT.md).

## First run

```sh
dart pub get
dart example/exchange.dart
dart test/sdk_test.dart
```

[The example](example/exchange.dart) connects two endpoints in memory. It compares codes in one process to demonstrate the protocol. On real devices each user must compare the complete code on both displays before confirming. Reject any discrepancy, cancellation or loss of the peer. Keep the comparison independent of the transport.

## Integration

Import `package:nearby_protocol/nearby_protocol.dart`. Implement `NearbyChannel` with an ordered incoming stream and an asynchronous send operation. Deliver one complete frame per event, including frames that arrive before the first listener. A byte stream requires framing in the adapter. Forward transport errors and close the stream on disconnection.

Call `NearbyPairing.pair` on both endpoints with complementary roles, a common purpose such as `example.greeting/1`, a confirmation callback and a time limit. A purpose is a nonempty string of up to 64 Dart code units. Use a different purpose for each incompatible application protocol. The default pairing deadline is two minutes. Dismiss any pending confirmation prompt and shut down the underlying transport on failure. A stalled transport write cannot be undone by a Dart timer.

The callback receives five indices in the range 0 through 63. Both devices must use the same alphabet, order and presentation. Matching proves agreement for this exchange under the protocol assumptions. It does not identify a wallet, authorize a payment or establish physical proximity.

## Messaging and lifecycle

* Send JSON maps containing a string `t`. Use `receive(type)` to check the expected message kind. Validate the rest of each application payload.
* Frames are limited to 6144 bytes including JSON, Base64 and authentication overhead. The input queue accepts up to 256 frames. Pair again before 2³² encrypted frames in either direction, including the readiness message. Apply backpressure by awaiting each write. An oversized local message is refused before advancing its sequence number.
* Callers may overlap reads and writes. Each direction has its own queue. A successful send means the transport accepted the frame. Require an authenticated application receipt to signal persistence.
* Apply a deadline to the application exchange. Call `fail` to stop waiting and `close` in a finally block. The first call to `close` controls whether a best-effort abort is sent. The abort has a one-second deadline. Transport subscription cancellation remains the responsibility of the driver. The host must also release the radio or socket. Treat failed delivery as uncertain and pair again on a fresh transport. Define idempotency at the application layer.

Pairing v1 retains the existing commit and transcript domains, ephemeral X25519 exchange, HKDF and direction-specific AES-GCM keys. The five-symbol user comparison has 30 bits. Protocol version and SDK version evolve separately. An interrupted or malicious transport can prevent completion. Independent protocol review and physical radio tests remain pending.

## Large messages

The optional library `package:nearby_protocol/nearby_large_message.dart` sends one payload larger than a frame over a verified channel, with progress on both sides. It adds no cryptography. The payload travels as ordinary messages of the channel, each sealed and ordered by the channel's counter.

```dart
// Receiver: anything above 1 MiB is refused before a part is read.
final backup = await NearbyLargeMessage.receive(channel,
    kind: 'example.backup',
    maxBytes: 1 << 20,
    onProgress: (done, total) => showProgress(done, total));

// Sender.
await NearbyLargeMessage.send(channel,
    kind: 'example.backup',
    data: bytes,
    onProgress: (done, total) => showProgress(done, total));
```

* A transfer occupies the channel in both directions until both calls return. Send and receive nothing else meanwhile.
* The receiver sets a hard limit, up to 16 MiB. A larger size or a different kind is refused after the size header, before any part.
* Sending completes when the receiver has acknowledged every part. The receiver has then read and authenticated the payload. Require an application receipt to signal persistence.
* Any failure fails the channel. Close it and pair again. Apply a deadline and call `fail` when it expires.
* The sender's copy of the payload and a partly filled receive buffer are overwritten with zeroes. Copies inside the channel, such as JSON and Base64 text, cannot be overwritten from Dart.

Wire format, as JSON maps inside the verified channel:

| Message | From | Meaning |
|---|---|---|
| `{"t":"nearby-large/1/head","kind":K,"size":N}` | sender | K is 1 to 64 code units; N is the payload length in bytes |
| `{"t":"nearby-large/1/ack","n":0}` | receiver | accepts the head |
| `{"t":"nearby-large/1/refuse","why":"size"}` or `"kind"` | receiver | refuses the head; the transfer fails on both sides |
| `{"t":"nearby-large/1/part","i":I,"d":B}` | sender | I counts from 0; B is padded standard Base64 of 3072 bytes, fewer in the last part, none when N is 0 |
| `{"t":"nearby-large/1/ack","n":C}` | receiver | C parts read, after every 32 parts and after the last |

Each message has exactly these keys. The sender keeps at most 64 parts unacknowledged, so the receiver's queue stays below 256 frames. Do not use message types beginning with `nearby-large/` for anything else.

## Proximity hints

The optional library `package:nearby_protocol/nearby_proximity.dart` estimates whether a discovered device is far, near or touching. Use it to animate an approach and to decide when two phones touched. It performs no input or output and keeps no timers. The app passes radio readings and knocks with timestamps from one monotonic clock.

Proximity is a usability signal only. Signal strength can be spoofed or relayed, and a knock can be faked or coincidental. It never replaces the five-symbol comparison and must not be used as an authentication factor.

```dart
final proximity = NearbyProximity();
final clock = Stopwatch()..start();
proximity.changes.listen((change) {
  if (change.state == NearbyProximityState.touching) connect(change.peer);
});
// From the radio and the accelerometer.
proximity.addAdvertisement(peerId, rssi, clock.elapsed);
proximity.addKnock(clock.elapsed);
// About every 250 ms, so that time-based rules apply between readings.
proximity.advance(clock.elapsed);
```

The rules adapt ideas and field measurements from the tap-to-pay notes of [Foxy](https://github.com/getfoxy/iOS) (MIT license).

* Advertisement readings and readings from an open connection are separate scales. In those measurements they differed by -10 to +15 dB, with no fixed offset. Each scale has its own pool and thresholds and they are never mixed or compared. Advertisements decide while they arrive.
* A median uses the last 2 s and needs 2 readings spread over 350 ms. For an even count it takes the weaker middle reading.
* Near starts at -60 dBm after 2 readings in a row and ends below -68 dBm after 3 in a row. The gap and the runs stop flicker at a line.
* Another near device takes over the choice only when it reads more than 8 dB stronger for 1 s, and at most once in 3 s. Phones side by side can differ by 8 dB.
* A local knock counts as a touch if the device's median reaches -60 dBm within 1500 ms. The knock marks the moment. The lenient signal gate only rules out a device across the room, so no table per phone model is needed. A peer knock within 1500 ms picks between phones side by side, and `requirePeerKnock` makes it mandatory.

Every number is a starting point in `NearbyProximityConfig`. Tune them on real devices. In those measurements the reading at touch varied by pair of phones from about -33 to -51 dBm.

## Verify a checkout

```sh
python3 tool/verify.py
```

The [verification script](tool/verify.py) resolves the lockfile and runs analysis, formatting, examples and contracts in the Dart VM and as compiled executables. Node with Web Crypto runs the JavaScript build. This test host is separate from a real browser. See [contributing](CONTRIBUTING.md) for prerequisites. Use `--offline` with populated caches.

## Use in another project

For a local checkout next to your app, add this to its `pubspec.yaml`.

```yaml
dependencies:
  nearby_protocol:
    path: ../nearby_protocol
```

Run `dart pub get`. Follow [Integration](#integration) to implement your transport and confirmation UI. The library runs without Flutter.

For a shared checkout, use a Git dependency pinned to the reviewed commit. Publication to pub.dev is disabled.
