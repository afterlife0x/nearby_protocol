// JavaScript endpoint for the cross-runtime test. Synthetic payloads only.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:nearby_protocol/nearby_protocol.dart';

@JS('registerInput')
external void _register(JSFunction callback);
@JS('sendLine')
external void _write(JSString line);

final class _WebLink implements NearbyChannel {
  final input = StreamController<Uint8List>();
  final approval = Completer<String>();
  @override
  Stream<Uint8List> get incoming => input.stream;
  @override
  Future<void> send(Uint8List message) async =>
      _write(('frame ' + base64Encode(message)).toJS);

  void accept(JSString raw) {
    final line = raw.toDart;
    if (line.startsWith('code ')) {
      approval.complete(line.substring(5));
    } else if (line.startsWith('frame ')) {
      input.add(base64Decode(line.substring(6)));
    } else {
      throw StateError('Unknown test command');
    }
  }
}

Future<void> main() async {
  final link = _WebLink();
  _register(link.accept.toJS);
  final channel = await NearbyPairing.pair(
      channel: link,
      role: NearbyRole.responder,
      purpose: 'example.interop/1',
      timeout: const Duration(seconds: 10),
      confirm: (code) async {
        final display = code.join(',');
        _write('code $display'.toJS);
        return (await link.approval.future) == display;
      });
  try {
    for (var index = 0; index < 300; index++) {
      final item = await channel.receive('ping');
      if (item['n'] != index || item['text'] != 'こんにちは') {
        throw StateError('Wrong request');
      }
      await channel.send({'t': 'pong', 'n': index, 'text': '¡Hola!'});
    }
    _write('finished'.toJS);
  } finally {
    await channel.close();
    await link.input.close();
  }
}
