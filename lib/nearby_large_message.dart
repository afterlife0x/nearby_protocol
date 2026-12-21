/// Optional helper that sends one payload larger than a frame over a
/// [NearbyVerifiedChannel], with progress on both sides.
///
/// The payload travels as ordinary messages of the verified channel, so each
/// part is sealed and ordered by the channel's existing AES-GCM counter. The
/// helper adds no cryptography. It defines its own message types, all
/// beginning with `nearby-large/1/`, which applications must not use for
/// their own messages.
///
/// Wire format, as JSON maps inside the verified channel:
///
/// ```text
/// sender   -> receiver  {"t":"nearby-large/1/head","kind":K,"size":N}
/// receiver -> sender    {"t":"nearby-large/1/ack","n":0}            accept
///                   or  {"t":"nearby-large/1/refuse","why":"size"|"kind"}
/// sender   -> receiver  {"t":"nearby-large/1/part","i":I,"d":BASE64}  I = 0, 1, ...
/// receiver -> sender    {"t":"nearby-large/1/ack","n":C}
/// ```
///
/// `K` names what the payload is and must equal the receiver's expected kind.
/// `N` is the payload length in bytes. Part `I` carries bytes
/// `I * nearbyLargePartBytes` up to the next part, as padded standard Base64:
/// every part but the last holds exactly [nearbyLargePartBytes] bytes, and
/// there are no parts when `N` is 0. The receiver acknowledges with `C` parts
/// read after every 32 parts and after the last part. The sender keeps at
/// most 64 parts unacknowledged, which keeps the receiver's queue below the
/// channel's 256-frame limit. Each message has exactly the keys shown.
library;

import "dart:convert";
import "dart:math";
import "dart:typed_data";

import "package:nearby_protocol/nearby_protocol.dart";

/// Payload bytes in each part. Every part but the last holds exactly this
/// many. The largest part, sealed, stays below [nearbyMaxMessage].
const nearbyLargePartBytes = 3072;

/// The largest payload the helper sends or accepts: 16 MiB.
const nearbyLargeMaxBytes = 16 * 1024 * 1024;

/// Reports [done] of [total] payload bytes.
typedef NearbyProgress = void Function(int done, int total);

const _head = "nearby-large/1/head";
const _part = "nearby-large/1/part";
const _ack = "nearby-large/1/ack";
const _refuse = "nearby-large/1/refuse";
const _ackEvery = 32;
const _window = 64;

/// Sends and receives one payload larger than a frame over a verified channel.
///
/// A transfer occupies the channel in both directions until both calls
/// return: do not send or receive other messages on either side meanwhile.
/// Any failure fails the channel, after which the application should close it
/// and pair again. Failures that the helper detects are
/// [NearbyFailure.protocol] with one of these details: `tooLarge` (the size
/// is above the receiver's limit), `wrongKind` (the kind is not the expected
/// one), `badHead`, `badPart` or `badAck` (a malformed, missing, duplicate,
/// out-of-order or wrongly sized message). Failures of the channel itself,
/// such as [NearbyFailure.disconnected] or [NearbyFailure.cancelled], pass
/// through unchanged.
///
/// Apply a deadline to the whole transfer and call
/// [NearbyVerifiedChannel.fail] when it expires, as for any exchange.
class NearbyLargeMessage {
  NearbyLargeMessage._();

  /// Sends [data] as one payload of the given [kind].
  ///
  /// [data] is copied when the call starts, and the copy is overwritten with
  /// zeroes when the call ends. [onProgress] reports bytes accepted by the
  /// transport, after the receiver accepted the size. The call completes
  /// when the receiver has acknowledged every part. That means the receiver
  /// read and authenticated the payload, not that its application stored it:
  /// require an application receipt for that. If [onProgress] throws, the
  /// transfer stops, the channel fails with [NearbyFailure.operation] and
  /// the error propagates.
  static Future<void> send(
    NearbyVerifiedChannel channel, {
    required String kind,
    required Uint8List data,
    NearbyProgress? onProgress,
  }) async {
    _checkKind(kind);
    if (data.length > nearbyLargeMaxBytes) {
      throw ArgumentError.value(data.length, "data.length");
    }
    final copy = Uint8List.fromList(data);
    final total = copy.length;
    final parts = _parts(total);
    try {
      await channel.send({"t": _head, "kind": kind, "size": total});
      await _expectAck(channel, 0);
      onProgress?.call(0, total);
      var acknowledged = 0;
      for (var index = 0; index < parts; index++) {
        while (index - acknowledged >= _window) {
          acknowledged = min(acknowledged + _ackEvery, parts);
          await _expectAck(channel, acknowledged);
        }
        final start = index * nearbyLargePartBytes;
        final end = min(start + nearbyLargePartBytes, total);
        await channel.send({
          "t": _part,
          "i": index,
          "d": base64.encode(Uint8List.sublistView(copy, start, end)),
        });
        onProgress?.call(end, total);
      }
      while (acknowledged < parts) {
        acknowledged = min(acknowledged + _ackEvery, parts);
        await _expectAck(channel, acknowledged);
      }
    } catch (error) {
      channel.fail(
          error is NearbyException ? error.failure : NearbyFailure.operation);
      rethrow;
    } finally {
      copy.fillRange(0, copy.length, 0);
    }
  }

  /// Receives one payload of the given [kind], of at most [maxBytes] bytes.
  ///
  /// A size above [maxBytes] or a different kind is refused before any part
  /// is read, and the sender is told why. [onProgress] reports bytes read and
  /// authenticated. On failure, the partly filled buffer is overwritten with
  /// zeroes. On success, the caller owns the returned bytes and should
  /// overwrite them when they hold a secret and are no longer needed. Copies
  /// made inside the channel, such as decoded JSON and Base64 text, cannot be
  /// overwritten from Dart and remain until garbage collection. If
  /// [onProgress] throws, the transfer stops, the channel fails with
  /// [NearbyFailure.operation] and the error propagates.
  static Future<Uint8List> receive(
    NearbyVerifiedChannel channel, {
    required String kind,
    required int maxBytes,
    NearbyProgress? onProgress,
  }) async {
    _checkKind(kind);
    if (maxBytes < 1 || maxBytes > nearbyLargeMaxBytes) {
      throw ArgumentError.value(maxBytes, "maxBytes");
    }
    Uint8List? buffer;
    try {
      final head = await channel.receive(_head);
      final size = head["size"];
      if (!_hasKeys(head, const ["t", "kind", "size"]) ||
          head["kind"] is! String ||
          size is! int ||
          size < 0) {
        throw _fail(channel, "badHead");
      }
      if (head["kind"] != kind) {
        await _refuseWith(channel, "kind");
        throw _fail(channel, "wrongKind");
      }
      if (size > maxBytes) {
        await _refuseWith(channel, "size");
        throw _fail(channel, "tooLarge");
      }
      final received = buffer = Uint8List(size);
      await channel.send({"t": _ack, "n": 0});
      onProgress?.call(0, size);
      final parts = _parts(size);
      var offset = 0;
      for (var index = 0; index < parts; index++) {
        final part = await channel.receive(_part);
        final length = min(nearbyLargePartBytes, size - offset);
        final text = part["d"];
        if (!_hasKeys(part, const ["t", "i", "d"]) ||
            part["i"] is! int ||
            part["i"] != index ||
            text is! String) {
          throw _fail(channel, "badPart");
        }
        final Uint8List bytes;
        try {
          bytes = base64.decode(text);
        } on FormatException {
          throw _fail(channel, "badPart");
        }
        try {
          // Accept only the canonical encoding of exactly this many bytes.
          if (bytes.length != length || base64.encode(bytes) != text) {
            throw _fail(channel, "badPart");
          }
          received.setRange(offset, offset + length, bytes);
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
        offset += length;
        onProgress?.call(offset, size);
        final count = index + 1;
        if (count % _ackEvery == 0 || count == parts) {
          await channel.send({"t": _ack, "n": count});
        }
      }
      return received;
    } catch (error) {
      buffer?.fillRange(0, buffer.length, 0);
      channel.fail(
          error is NearbyException ? error.failure : NearbyFailure.operation);
      rethrow;
    }
  }

  static void _checkKind(String kind) {
    if (kind.isEmpty || kind.length > 64) {
      throw ArgumentError.value(kind, "kind");
    }
  }

  static int _parts(int size) =>
      (size + nearbyLargePartBytes - 1) ~/ nearbyLargePartBytes;

  static bool _hasKeys(Map<String, Object?> message, List<String> keys) =>
      message.length == keys.length && keys.every(message.containsKey);

  static NearbyException _fail(NearbyVerifiedChannel channel, String detail) {
    channel.fail(NearbyFailure.protocol);
    return NearbyException(NearbyFailure.protocol, detail: detail);
  }

  static Future<void> _refuseWith(
      NearbyVerifiedChannel channel, String why) async {
    try {
      await channel.send({"t": _refuse, "why": why});
    } on NearbyException {
      // The refusal is best effort; the local failure below still applies.
    }
  }

  static Future<void> _expectAck(
      NearbyVerifiedChannel channel, int count) async {
    final message = await channel.receive();
    if (count == 0 &&
        message["t"] == _refuse &&
        _hasKeys(message, const ["t", "why"])) {
      switch (message["why"]) {
        case "size":
          throw _fail(channel, "tooLarge");
        case "kind":
          throw _fail(channel, "wrongKind");
      }
    }
    if (message["t"] != _ack ||
        !_hasKeys(message, const ["t", "n"]) ||
        message["n"] is! int ||
        message["n"] != count) {
      throw _fail(channel, "badAck");
    }
  }
}
