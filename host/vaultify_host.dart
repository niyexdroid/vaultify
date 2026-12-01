/// Browser extension bridge: the native messaging host. Chrome and Edge
/// spawn this binary themselves and talk to it on stdin and stdout with
/// length-prefixed JSON; it forwards one request at a time to the running
/// Vaultify app and forwards the reply back.
///
/// It holds no vault, no key and no crypto: it cannot read `vault.vfy` and
/// would not know how. Its only secret is the handshake token it reads from
/// the bridge file, which buys it nothing but the right to raise an approval
/// prompt in the app. See EXTENSION-SECURITY.md.
///
/// Build: `dart compile exe host/vaultify_host.dart -o vaultify_host.exe`
/// (console subsystem, so Chrome's `start_hidden` applies and no window
/// flashes on connect).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vaultify/core/extension/bridge_protocol.dart';

/// Browser extension bridge: how long the host waits for the app's reply.
/// Long, because the user has to read an approval prompt and decide.
const Duration _replyTimeout = Duration(seconds: 120);

/// Browser extension bridge: how long the host waits to reach the app.
/// Short, because the app is either listening on loopback or it is not.
const Duration _connectTimeout = Duration(seconds: 2);

Future<void> main() async {
  // stdout carries framed messages only. Anything else written there would
  // corrupt the protocol, so diagnostics go to stderr and nothing in this
  // binary ever calls print().
  final reader = FrameReader();
  try {
    await for (final chunk in stdin) {
      final List<Map<String, Object?>> frames;
      try {
        frames = reader.addChunk(chunk);
      } on FormatException catch (error) {
        // The stream is out of step; nothing after this point can be
        // trusted, so stop rather than guess where the next frame starts.
        stderr.writeln('vaultify_host: bad frame ($error)');
        exitCode = 1;
        return;
      }
      for (final frame in frames) {
        await _handle(frame);
      }
    }
  } on StdinException catch (error) {
    stderr.writeln('vaultify_host: stdin closed ($error)');
  }
}

/// Browser extension bridge: one request, start to finish.
Future<void> _handle(Map<String, Object?> frame) async {
  final BridgeRequest request;
  try {
    request = BridgeRequest.fromJson(frame);
  } on FormatException catch (error) {
    stderr.writeln('vaultify_host: rejected request ($error)');
    _reply(const BridgeResponse.failed(BridgeError.badRequest));
    return;
  }

  final handshake = await _readHandshake();
  if (handshake == null) {
    _reply(const BridgeResponse.failed(BridgeError.unavailable));
    return;
  }

  Socket? socket;
  try {
    socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      handshake.port,
      timeout: _connectTimeout,
    );
    _reply(await _ask(socket, request.withToken(handshake.token)));
  } on SocketException catch (error) {
    // App not running, or it locked and stopped listening between the
    // handshake file being read and this connect.
    stderr.writeln('vaultify_host: app unreachable ($error)');
    _reply(const BridgeResponse.failed(BridgeError.unavailable));
  } on TimeoutException {
    stderr.writeln('vaultify_host: app did not reply in time');
    _reply(const BridgeResponse.failed(BridgeError.unavailable));
  } on FormatException catch (error) {
    stderr.writeln('vaultify_host: bad reply from app ($error)');
    _reply(const BridgeResponse.failed(BridgeError.unavailable));
  } finally {
    socket?.destroy();
  }
}

/// Browser extension bridge: sends one request to the app and waits for the
/// first frame back.
Future<BridgeResponse> _ask(Socket socket, BridgeRequest request) async {
  socket.add(encodeFrame(request.toJson()));
  await socket.flush();
  final reader = FrameReader();
  final completer = Completer<Map<String, Object?>>();
  final subscription = socket.listen(
    (chunk) {
      if (completer.isCompleted) return;
      try {
        final frames = reader.addChunk(chunk);
        if (frames.isNotEmpty) completer.complete(frames.first);
      } on FormatException catch (error) {
        completer.completeError(error);
      }
    },
    onError: completer.completeError,
    onDone: () {
      if (!completer.isCompleted) {
        completer.completeError(
          const SocketException('app closed the connection'),
        );
      }
    },
    cancelOnError: true,
  );
  try {
    return BridgeResponse.fromJson(
      await completer.future.timeout(_replyTimeout),
    );
  } finally {
    await subscription.cancel();
  }
}

/// Browser extension bridge: writes one framed reply to the browser.
void _reply(BridgeResponse response) {
  stdout.add(encodeFrame(response.toJson()));
}

/// Browser extension bridge: the loopback port and token the app published
/// while it is unlocked. Returns null when the file is missing (app not
/// running, or locked) or unreadable.
Future<_Handshake?> _readHandshake() async {
  try {
    final file = bridgeFile();
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) return null;
    final port = decoded['port'];
    final token = decoded['token'];
    if (port is! int || port < 1 || port > 65535) return null;
    if (token is! String || token.isEmpty || token.length > 128) return null;
    return _Handshake(port, token);
  } on Object catch (error) {
    stderr.writeln('vaultify_host: no usable bridge file ($error)');
    return null;
  }
}

class _Handshake {
  const _Handshake(this.port, this.token);
  final int port;
  final String token;
}
