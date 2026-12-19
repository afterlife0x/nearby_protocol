// The control lines containing both simulated displays are test-only.
// In a real deployment people must compare the displays independently.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nearby_protocol/nearby_protocol.dart';

final class _VmLink implements NearbyChannel {
  _VmLink(this.output);
  final IOSink output;
  final input = StreamController<Uint8List>();
  final approval = Completer<String>();
  final finished = Completer<void>();
  @override
  Stream<Uint8List> get incoming => input.stream;
  @override
  Future<void> send(Uint8List message) async {
    output.writeln('frame ' + base64Encode(message));
    await output.flush();
  }

  void accept(String line) {
    if (line.startsWith('code ')) {
      approval.complete(line.substring(5));
    } else if (line.startsWith('frame ')) {
      input.add(base64Decode(line.substring(6)));
    } else if (line == 'finished') {
      finished.complete();
    } else {
      throw StateError('Unexpected endpoint output');
    }
  }
}

Future<void> main(List<String> args) async {
  final peer =
      await Process.start('node', ['test/interop_node.cjs', args.single]);
  final errors = stderr.addStream(peer.stderr);
  final link = _VmLink(peer.stdin);
  final lines = peer.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(link.accept, onDone: () => unawaited(link.input.close()));
  NearbyVerifiedChannel? channel;
  try {
    channel = await NearbyPairing.pair(
        channel: link,
        role: NearbyRole.initiator,
        purpose: 'example.interop/1',
        timeout: const Duration(seconds: 10),
        confirm: (code) async {
          final display = code.join(',');
          peer.stdin.writeln('code $display');
          return (await link.approval.future) == display;
        });
    for (var index = 0; index < 300; index++) {
      await channel.send({'t': 'ping', 'n': index, 'text': 'こんにちは'});
      final item =
          await channel.receive('pong').timeout(const Duration(seconds: 5));
      if (item['n'] != index || item['text'] != '¡Hola!') {
        throw StateError('Wrong response');
      }
    }
    await link.finished.future.timeout(const Duration(seconds: 5));
    await peer.stdin.close();
    if (await peer.exitCode.timeout(const Duration(seconds: 5)) != 0) {
      throw StateError('JS endpoint failed');
    }
    print('PASS 300 Dart VM and Web Crypto round trips');
  } finally {
    peer.kill();
    await channel?.close();
    await lines.cancel();
    await errors;
  }
}
