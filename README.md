# Nearby Protocol

Dart SDK preview 0.1.0-dev.1. Establish a verified channel on a reliable bidirectional message transport. The host chooses the radio, discovery mechanism, UI and storage. The protocol works without a Flutter engine.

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

## Verify a checkout

```sh
python3 tool/verify.py
```

The [verification script](tool/verify.py) resolves the lockfile and runs analysis, formatting, examples and contracts in the Dart VM and as compiled executables. Node with Web Crypto runs the JavaScript build. This test host is separate from a real browser. See [contributing](CONTRIBUTING.md) for prerequisites. Use `--offline` with populated caches.

## Reference apps

[Cake Wallet adapter](https://github.com/afterlife0x/cake_wallet/tree/integration/all/packages/cake_nearby) · [Cupcake Nearby example](https://github.com/afterlife0x/cupcake/tree/feature/guardian-nearby) · [Combined demo](https://github.com/afterlife0x/cake_wallet/tree/integration/all)

These are community reference integrations. Each app supplies its own user consent, storage and device lifecycle. The SDK runs without either checkout. For development, point a path dependency at this directory or pin the reviewed Git commit. Publication to pub.dev is disabled.
