import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/ipc/port_allocator.dart';

void main() {
  test('allocates a loopback port that can be bound immediately', () async {
    final port = await allocateLoopbackPort();
    expect(port, greaterThan(0));

    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    expect(socket.port, port);
    await socket.close();
  });

  test('consecutive allocations do not all return the same port', () async {
    final ports = <int>{};
    for (var i = 0; i < 5; i++) {
      ports.add(await allocateLoopbackPort());
    }
    expect(ports.length, greaterThan(1));
  });
}
