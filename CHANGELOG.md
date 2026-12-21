# Changelog

## Unreleased · 0.1.0-dev.1

* Separate ordered pairing and messaging from the iOS transport and presentation.
* Serialize reads and writes, surface cancellation during stalled writes and preserve queued receipts.
* Verify interoperability between the Dart VM and Web Crypto with a test-only pipe.
* Update the preview protocol context labels. Both peers must use the same SDK revision. Pairing with builds from before this change is outside the compatibility guarantee.
* Add the optional `nearby_large_message.dart` library: one payload larger than a frame, sent as a size header and parts over the verified channel, with progress, a receiver limit and flow control. No new cryptography. Pairing v1 and the frame format are unchanged.
* Add the optional `nearby_proximity.dart` library: far, near and touching states from separate advertisement and connection signal pools and from knocks. It is a usability signal only and never an authentication factor.
