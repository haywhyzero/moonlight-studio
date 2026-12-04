import 'dart:io';

/// Reserves a free loopback TCP port for a Python worker.
///
/// Workers bind the port they are given. Fixed defaults (8800/8801/...) made
/// a second app instance or a leaked worker fail with a confusing socket
/// error, so engines ask the OS for a free port unless the config pins one.
///
/// There is a small race between closing the probe socket and the worker
/// binding it; on a desktop machine with no other listener on that ephemeral
/// port this is the standard, acceptable approach.
Future<int> allocateLoopbackPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}
