import "dart:async";
import "dart:collection";
import "dart:convert";
import "dart:math";
import "dart:typed_data";

import "package:crypto/crypto.dart" as digest;
import "package:cryptography/cryptography.dart";

/// Why a nearby session stopped.
enum NearbyFailure {
  timeout,
  cancelled,
  mismatch,
  tampered,
  protocol,
  wrongPurpose,
  operation,
  disconnected,
}

class NearbyException implements Exception {
  const NearbyException(this.failure, {this.detail});
  final NearbyFailure failure;

  /// A reason defined by the feature, for example an error code that it
  /// reported to the other device over the verified channel.
  final String? detail;

  @override
  String toString() =>
      "NearbyException($failure${detail == null ? "" : ", $detail"})";
}

/// A reliable, ordered, untrusted message link between two devices.
abstract interface class NearbyChannel {
  Stream<Uint8List> get incoming;
  Future<void> send(Uint8List message);
}

/// The role of each device. The initiator starts the exchange; the purpose is
/// chosen by the initiator and must match what the responder expects.
enum NearbyRole { initiator, responder }

const nearbyCodeLength = 5;
const nearbySymbolCount = 64;
const nearbyMaxMessage = 6144;

/// Includes the encrypted readiness message. Pair again before exhaustion.
const nearbyMaxFramesPerDirection = 0x100000000;
const _version = 1;
const _commitDomain = "nearby-protocol/1/commit";
const _transcriptDomain = "nearby-protocol/1/transcript";
const _codeDomain = "nearby-protocol/1/code";
const _keysInfo = "nearby-protocol/1/keys";

/// JSON messages over a [NearbyChannel], with a single failure state.
class _Wire {
  _Wire(this._channel) {
    // The end of the incoming stream comes after everything received
    // before it, so messages that arrived before the other device left are
    // still read first.
    _subscription = _channel.incoming.listen(_receive,
        onError: (Object _) => fail(NearbyFailure.disconnected),
        onDone: () => endAfterQueue(NearbyFailure.disconnected));
  }

  final NearbyChannel _channel;
  late final StreamSubscription<Uint8List> _subscription;
  final _queue = Queue<Map<String, Object?>>();
  static const _maxQueued = 256;
  Completer<void>? _arrived;
  Completer<void>? _writing;
  final _failed = Completer<void>();
  NearbyException? failure;

  /// Completes when the session fails, for waits that are not reads.
  Future<void> get failed => _failed.future;

  /// Set when the other device ended the session while authenticated
  /// messages were still queued: they stay readable, in order, and reads fail
  /// with this reason after them. Local failures ([fail]) stop at once.
  NearbyFailure? _ending;

  /// The other device ended the session (abort or disconnection).
  void endAfterQueue(NearbyFailure reason) {
    if (failure != null || _ending != null) return;
    if (_queue.isEmpty) return fail(reason);
    _ending = reason;
    _finishWrite(NearbyException(reason));
    _arrived?.complete();
    _arrived = null;
  }

  void fail(NearbyFailure reason) {
    failure ??= NearbyException(reason);
    _queue.clear();
    _finishWrite(failure);
    if (!_failed.isCompleted) _failed.complete();
    _arrived?.complete();
    _arrived = null;
  }

  void check() {
    final current = failure;
    if (current != null) throw current;
  }

  void _receive(Uint8List data) {
    if (failure != null || _ending != null) return;
    try {
      if (data.length > nearbyMaxMessage) throw const FormatException();
      final value = jsonDecode(utf8.decode(data));
      if (value is! Map<String, Object?> || value["t"] is! String)
        throw const FormatException();
      if (value["t"] == "abort") return endAfterQueue(NearbyFailure.cancelled);
      // A peer that floods frames faster than the protocol reads them (or
      // before the codes are compared) is cut off.
      if (_queue.length >= _maxQueued) return fail(NearbyFailure.protocol);
      _queue.add(value);
      _arrived?.complete();
      _arrived = null;
    } on FormatException {
      fail(NearbyFailure.protocol);
    }
  }

  /// Nothing is sent once the session has failed.
  Future<void> send(Map<String, Object?> message) {
    check();
    final ending = _ending;
    if (ending != null) throw NearbyException(ending);
    // Pairing and the send queue each allow one in-flight write. Complete
    // the local wait immediately on cancellation even if the driver stalls.
    if (_writing != null) throw StateError("Write already pending");
    final pending = _writing = Completer<void>();
    Future.sync(() => raw(message))
        .then<void>(
          (_) => _finishWrite(null),
          onError: (Object error, StackTrace trace) =>
              _finishWrite(error, trace),
        )
        .ignore();
    return pending.future;
  }

  void _finishWrite(Object? error, [StackTrace? trace]) {
    final pending = _writing;
    if (pending == null) return;
    _writing = null;
    if (error == null) {
      pending.complete();
    } else {
      pending.completeError(error, trace);
    }
  }

  Future<void> raw(Map<String, Object?> message) {
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(message)));
    if (bytes.length > nearbyMaxMessage)
      throw const NearbyException(NearbyFailure.protocol);
    return _channel.send(bytes);
  }

  Future<Map<String, Object?>> next(String type) async {
    while (true) {
      check();
      if (_queue.isNotEmpty) {
        final message = _queue.removeFirst();
        if (message["t"] != type) {
          fail(NearbyFailure.protocol);
          check();
        }
        return message;
      }
      final ending = _ending;
      if (ending != null) {
        fail(ending);
        check();
      }
      _arrived = Completer<void>();
      await _arrived!.future;
    }
  }

  Future<void> abort() async {
    try {
      await raw({"t": "abort"}).timeout(const Duration(seconds: 1));
    } catch (_) {
      // The transport can have closed already.
    }
  }

  Future<void> close() => _subscription.cancel();
}

String _text(Map<String, Object?> message, String key, {int max = 256}) {
  final value = message[key];
  if (value is! String || value.isEmpty || value.length > max) {
    throw const NearbyException(NearbyFailure.protocol);
  }
  return value;
}

Uint8List _b64(Map<String, Object?> message, String key, int length) {
  try {
    final bytes = base64.decode(_text(message, key));
    if (bytes.length != length) throw const FormatException();
    return bytes;
  } on FormatException {
    throw const NearbyException(NearbyFailure.protocol);
  }
}

Uint8List _hash(String domain, List<List<int>> fields) {
  final out = BytesBuilder(copy: false)..add(utf8.encode(domain));
  for (final field in fields) {
    out
      ..add((ByteData(4)..setUint32(0, field.length)).buffer.asUint8List())
      ..add(field);
  }
  return Uint8List.fromList(_sha256(out.takeBytes()));
}

List<int> _sha256(List<int> data) => digest.sha256.convert(data).bytes;

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

/// The code both users compare, derived from the full pairing transcript.
List<int> nearbyCode(List<int> transcript) {
  final digest = _hash(_codeDomain, [transcript]);
  final bits =
      (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3];
  return [
    for (var i = 0; i < nearbyCodeLength; i++) (bits >> (26 - 6 * i)) & 0x3f
  ];
}

/// Pairs two devices over an untrusted [NearbyChannel].
///
/// Each side generates an ephemeral X25519 key. The responder commits to its
/// key and nonce before it sees the initiator's, and the initiator reveals
/// its key before it sees the responder's, so an attacker in the middle gets a
/// single guess at the 30-bit code. The users compare the code; only then is
/// a [NearbyVerifiedChannel] returned. Both directions use separate AES-256-GCM
/// keys derived with HKDF from the shared secret and the transcript, which
/// also binds the [purpose] (for example `com.example.custody/1`).
class NearbyPairing {
  NearbyPairing._();

  static final _x25519 = X25519();

  /// [timeout] covers setup and both users' decisions. The host owns the
  /// transport and must close it on failure, including a stalled write.
  static Future<NearbyVerifiedChannel> pair({
    required NearbyChannel channel,
    required NearbyRole role,
    required String purpose,
    required Future<bool> Function(List<int> code) confirm,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    if (purpose.isEmpty || purpose.length > 64)
      throw ArgumentError.value(purpose, "purpose");
    if (timeout <= Duration.zero) throw ArgumentError.value(timeout, "timeout");
    final _Wire wire;
    try {
      wire = _Wire(channel);
    } catch (_) {
      throw const NearbyException(NearbyFailure.disconnected);
    }
    try {
      final pairing = _pair(wire, role, purpose, confirm);
      return await pairing.timeout(timeout, onTimeout: () {
        wire.fail(NearbyFailure.timeout);
        throw const NearbyException(NearbyFailure.timeout);
      });
    } catch (error) {
      wire.fail(
          error is NearbyException ? error.failure : NearbyFailure.operation);
      // A stalled transport must not hold the caller past its deadline.
      wire.close().ignore();
      wire.abort().ignore();
      throw wire.failure!;
    }
  }

  static Future<NearbyVerifiedChannel> _pair(_Wire wire, NearbyRole role,
      String purpose, Future<bool> Function(List<int>) confirm) async {
    final rng = Random.secure();
    Uint8List nonce() =>
        Uint8List.fromList(List.generate(32, (_) => rng.nextInt(256)));
    final keyPair = await _x25519.newKeyPair();
    final ownKey = Uint8List.fromList((await keyPair.extractPublicKey()).bytes);
    final ownNonce = nonce();
    final Uint8List initiatorKey;
    final Uint8List responderKey;
    final Uint8List initiatorNonce;
    final Uint8List responderNonce;
    if (role == NearbyRole.initiator) {
      await wire.send({"t": "hello", "v": _version, "purpose": purpose});
      final commitment = _b64(await wire.next("commit"), "c", 32);
      await wire.send({
        "t": "key",
        "k": base64.encode(ownKey),
        "n": base64.encode(ownNonce)
      });
      final reveal = await wire.next("reveal");
      responderKey = _b64(reveal, "k", 32);
      responderNonce = _b64(reveal, "n", 32);
      if (!_equal(
        _hash(_commitDomain,
            [utf8.encode(purpose), responderKey, responderNonce]),
        commitment,
      )) {
        wire.fail(NearbyFailure.tampered);
        wire.check();
      }
      initiatorKey = ownKey;
      initiatorNonce = ownNonce;
    } else {
      final hello = await wire.next("hello");
      if (hello["v"] != _version) {
        wire.fail(NearbyFailure.protocol);
        wire.check();
      }
      if (_text(hello, "purpose", max: 64) != purpose) {
        wire.fail(NearbyFailure.wrongPurpose);
        wire.check();
      }
      await wire.send({
        "t": "commit",
        "c": base64.encode(
            _hash(_commitDomain, [utf8.encode(purpose), ownKey, ownNonce])),
      });
      final key = await wire.next("key");
      initiatorKey = _b64(key, "k", 32);
      initiatorNonce = _b64(key, "n", 32);
      await wire.send({
        "t": "reveal",
        "k": base64.encode(ownKey),
        "n": base64.encode(ownNonce)
      });
      responderKey = ownKey;
      responderNonce = ownNonce;
    }

    final remoteKey =
        role == NearbyRole.initiator ? responderKey : initiatorKey;
    final shared = await (await _x25519.sharedSecretKey(
      keyPair: keyPair,
      remotePublicKey: SimplePublicKey(remoteKey, type: KeyPairType.x25519),
    ))
        .extractBytes();
    if (shared.every((b) => b == 0)) {
      // Low-order point: the "shared" secret would be public.
      wire.fail(NearbyFailure.tampered);
      wire.check();
    }
    final transcript = _hash(_transcriptDomain, [
      utf8.encode(purpose),
      initiatorKey,
      responderKey,
      initiatorNonce,
      responderNonce,
    ]);
    final keys = await Hkdf(hmac: Hmac.sha256(), outputLength: 64).deriveKey(
      secretKey: SecretKey(shared),
      nonce: transcript,
      info: utf8.encode(_keysInfo),
    );
    final material = await keys.extractBytes();
    final toResponder = SecretKey(material.sublist(0, 32));
    final toInitiator = SecretKey(material.sublist(32, 64));
    final verified = NearbyVerifiedChannel._(
      wire,
      purpose,
      sendKey: role == NearbyRole.initiator ? toResponder : toInitiator,
      receiveKey: role == NearbyRole.initiator ? toInitiator : toResponder,
      sendLabel: role == NearbyRole.initiator ? "i2r" : "r2i",
      receiveLabel: role == NearbyRole.initiator ? "r2i" : "i2r",
    );

    wire.check();
    bool matches;
    try {
      // The other device may cancel or vanish while this user decides.
      matches = await Future.any([
        confirm(List.unmodifiable(nearbyCode(transcript))),
        wire.failed.then((_) => false)
      ]);
    } catch (_) {
      matches = false;
    }
    wire.check();
    if (!matches) {
      wire.fail(NearbyFailure.mismatch);
      wire.check();
    }
    // Each side proves it holds the keys and that its user confirmed.
    await verified.send({"t": "ready"});
    await verified.receive("ready");
    wire.check();
    return verified;
  }
}

/// An authenticated, encrypted channel returned by [NearbyPairing.pair].
///
/// Messages are JSON maps. Each direction has its own key and a strictly
/// increasing counter used as the AES-GCM nonce, so replayed, reordered or
/// modified messages are rejected. The purpose and direction are bound as
/// associated data.
class NearbyVerifiedChannel {
  NearbyVerifiedChannel._(
    this._wire,
    this.purpose, {
    required SecretKey sendKey,
    required SecretKey receiveKey,
    required String sendLabel,
    required String receiveLabel,
  })  : _sendKey = sendKey,
        _receiveKey = receiveKey,
        _sendAad = utf8.encode("$purpose/$sendLabel"),
        _receiveAad = utf8.encode("$purpose/$receiveLabel");

  final _Wire _wire;
  final String purpose;
  final SecretKey _sendKey;
  final SecretKey _receiveKey;
  final List<int> _sendAad;
  final List<int> _receiveAad;
  static final _aes = AesGcm.with256bits();
  int _sent = 0;
  int _received = 0;

  // Dart's JavaScript backend lacks ByteData.setUint64. V1 uses a big-endian
  // counter padded on the left with zeroes. Keep the low 32 bits and end the
  // session before wraparound on every backend.
  static List<int> _nonce(int counter) {
    if (counter < 0 || counter >= nearbyMaxFramesPerDirection) {
      throw const NearbyException(NearbyFailure.operation);
    }
    return (ByteData(12)..setUint32(8, counter, Endian.big))
        .buffer
        .asUint8List();
  }

  Future<void> _sendTail = Future.value();
  Future<void> _receiveTail = Future.value();

  /// Sends run one at a time, so frames leave in counter order (the receiver
  /// rejects any other order) and no two share a nonce under the same key.
  Future<void> send(Map<String, Object?> message) async {
    _wire.check();
    if (message["t"] is! String)
      throw const NearbyException(NearbyFailure.protocol);
    // Capture nested values before the caller can reuse its message buffer.
    final Uint8List payload;
    try {
      payload = utf8.encode(jsonEncode(message));
    } on JsonUnsupportedObjectError {
      throw const NearbyException(NearbyFailure.protocol);
    }
    if (payload.length > nearbyMaxMessage)
      throw const NearbyException(NearbyFailure.protocol);
    final sent = _sendTail.then((_) => _sendNext(payload));
    _sendTail = sent.then((_) {}, onError: (_) {});
    return sent;
  }

  Future<void> _sendNext(Uint8List payload) async {
    _wire.check();
    // Refuse oversize JSON before consuming a sequence number. The GCM tag
    // adds 16 bytes, then Base64 rounds the ciphertext up to triples.
    final header = jsonEncode({"t": "box", "n": _sent, "d": ""}).length;
    final encoded = ((payload.length + 16 + 2) ~/ 3) * 4;
    if (header + encoded > nearbyMaxMessage) {
      throw const NearbyException(NearbyFailure.protocol);
    }
    try {
      final nonceCounter = _sent++;
      final box = await _aes.encrypt(
        payload,
        secretKey: _sendKey,
        nonce: _nonce(nonceCounter),
        aad: _sendAad,
      );
      await _wire.send({
        "t": "box",
        "n": nonceCounter,
        "d": base64.encode([...box.cipherText, ...box.mac.bytes]),
      });
    } catch (error) {
      // Preserve already queued inbound messages after an orderly remote end.
      if (_wire._ending != null && error is NearbyException) rethrow;
      // Delivery is uncertain. Subsequent writes require a fresh session.
      _wire.fail(
          error is NearbyException ? error.failure : NearbyFailure.operation);
      throw _wire.failure!;
    }
  }

  /// Reads complete in call order. With [type], any other message type fails.
  Future<Map<String, Object?>> receive([String? type]) {
    // The wire has one pending reader. Keep decryption and the receive
    // counter in the same queue, independent of sends in the other direction.
    final read = _receiveTail.then((_) => _receiveNext(type));
    _receiveTail = read.then<void>((_) {}, onError: (Object _) {});
    return read;
  }

  Future<Map<String, Object?>> _receiveNext(String? type) async {
    final frame = await _wire.next("box");
    if (_received >= nearbyMaxFramesPerDirection) {
      _wire.fail(NearbyFailure.operation);
      _wire.check();
    }
    if (frame["n"] != _received) {
      _wire.fail(NearbyFailure.tampered);
      _wire.check();
    }
    final Map<String, Object?> message;
    try {
      final data = base64.decode(_text(frame, "d", max: nearbyMaxMessage));
      if (data.length < 16) throw const FormatException();
      final clear = await _aes.decrypt(
        SecretBox(
          data.sublist(0, data.length - 16),
          nonce: _nonce(_received),
          mac: Mac(data.sublist(data.length - 16)),
        ),
        secretKey: _receiveKey,
        aad: _receiveAad,
      );
      final value = jsonDecode(utf8.decode(clear));
      if (value is! Map<String, Object?> || value["t"] is! String)
        throw const FormatException();
      message = value;
    } catch (_) {
      _wire.fail(NearbyFailure.tampered);
      _wire.check();
      rethrow;
    }
    _received++;
    if (type != null && message["t"] != type) {
      _wire.fail(NearbyFailure.protocol);
      _wire.check();
    }
    return message;
  }

  Future<void>? _closing;

  /// Stops local waits immediately. The first call controls whether to send
  /// a best-effort abort. The host still owns the underlying transport.
  Future<void> close({bool abort = false}) {
    _wire.fail(NearbyFailure.cancelled);
    return _closing ??= _dispose(abort);
  }

  Future<void> _dispose(bool abort) async {
    await Future.wait([
      _wire.close(),
      if (abort) _wire.abort(),
    ]);
  }

  /// Stops waiting with [failure], for example on timeout.
  void fail(NearbyFailure failure) => _wire.fail(failure);

  /// The other device ended the session: what it sent before stays readable.
  void endAfterQueue(NearbyFailure failure) => _wire.endAfterQueue(failure);
}
