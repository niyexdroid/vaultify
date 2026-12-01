/// Browser extension bridge: the app side of the channel. Listens on
/// `127.0.0.1` on an ephemeral port while the vault is unlocked, publishes
/// that port and a fresh token in the handshake file, and answers one
/// request at a time. It owns the socket, the token check and the rate
/// limit; it knows nothing about entries, approval or TOTP — the app passes
/// those in as [BridgeHandler]. See EXTENSION-SECURITY.md sections 2 and 4.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../crypto/secure_random.dart';
import 'bridge_protocol.dart';

/// Browser extension bridge: what the app does with one validated request —
/// match an entry, raise the approval prompt, and return a reply. It must
/// never throw; anything it does throw is answered with `unavailable` so no
/// internal detail reaches the extension.
typedef BridgeHandler =
    Future<BridgeResponse> Function(BridgeRequest request);

/// Browser extension bridge: requests allowed inside [_rateWindow] before
/// the app stops answering for [_penalty]. Keeps a hostile host from
/// grinding through entry names.
const int _maxRequestsPerWindow = 10;
const Duration _rateWindow = Duration(minutes: 1);
const Duration _penalty = Duration(minutes: 1);

/// Browser extension bridge: the loopback listener and handshake file.
class BridgeServer {
  BridgeServer(this._handler, {File? handshakeFile, DateTime Function()? clock})
    : _file = handshakeFile ?? bridgeFile(),
      _now = clock ?? DateTime.now;

  final BridgeHandler _handler;
  final File _file;
  final DateTime Function() _now;

  ServerSocket? _socket;
  String? _token;
  Socket? _current;
  final List<DateTime> _recent = <DateTime>[];
  DateTime? _blockedUntil;

  /// The port in the handshake file, for tests. Null while stopped.
  int? get port => _socket?.port;

  /// Browser extension bridge: starts listening and publishes the handshake
  /// file. Called on unlock. Calling it twice is a no-op.
  Future<void> start() async {
    if (_socket != null) return;
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _socket = socket;
    // A new token on every unlock, so a token read from an earlier session
    // buys nothing.
    _token = randomHex(32);
    await _file.parent.create(recursive: true);
    await _file.writeAsString(
      jsonEncode(<String, Object?>{'port': socket.port, 'token': _token}),
      flush: true,
    );
    socket.listen(_accept, onError: (Object _) {});
  }

  /// Browser extension bridge: stops listening and removes the handshake
  /// file. Called on lock and on app exit, so a locked app is unreachable.
  Future<void> stop() async {
    _current?.destroy();
    _current = null;
    await _socket?.close();
    _socket = null;
    _token = null;
    _recent.clear();
    _blockedUntil = null;
    try {
      if (_file.existsSync()) await _file.delete();
    } on FileSystemException {
      // Nothing useful to do: the app is locking either way.
    }
  }

  /// Browser extension bridge: one connection. Only one is served at a time;
  /// a second is told `busy` and dropped.
  void _accept(Socket socket) {
    if (_current != null) {
      _send(socket, const BridgeResponse.failed(BridgeError.busy));
      socket.destroy();
      return;
    }
    _current = socket;
    final reader = FrameReader();
    socket.listen(
      (chunk) async {
        List<Map<String, Object?>> frames;
        try {
          frames = reader.addChunk(chunk);
        } on FormatException {
          // Out of step with the stream; nothing after this can be trusted.
          _send(socket, const BridgeResponse.failed(BridgeError.badRequest));
          _close(socket);
          return;
        }
        for (final frame in frames) {
          _send(socket, await _answer(frame));
        }
      },
      onError: (Object _) => _close(socket),
      onDone: () => _close(socket),
      cancelOnError: true,
    );
  }

  /// Browser extension bridge: validates one frame and hands it on.
  Future<BridgeResponse> _answer(Map<String, Object?> frame) async {
    final BridgeRequest request;
    try {
      request = BridgeRequest.fromJson(frame, requireToken: true);
    } on FormatException {
      return const BridgeResponse.failed(BridgeError.badRequest);
    }
    final token = _token;
    if (token == null || !_sameToken(token, request.token!)) {
      return const BridgeResponse.failed(BridgeError.badRequest);
    }
    if (!_withinRateLimit()) {
      return const BridgeResponse.failed(BridgeError.busy);
    }
    try {
      return await _handler(request);
    } on Object {
      // Never let an internal failure describe itself to the extension.
      return const BridgeResponse.failed(BridgeError.unavailable);
    }
  }

  /// Browser extension bridge: ten requests a minute, then a minute of
  /// silence. Counted per server, not per connection.
  bool _withinRateLimit() {
    final now = _now();
    final blocked = _blockedUntil;
    if (blocked != null) {
      if (now.isBefore(blocked)) return false;
      _blockedUntil = null;
    }
    _recent.removeWhere((at) => now.difference(at) >= _rateWindow);
    if (_recent.length >= _maxRequestsPerWindow) {
      _blockedUntil = now.add(_penalty);
      _recent.clear();
      return false;
    }
    _recent.add(now);
    return true;
  }

  void _send(Socket socket, BridgeResponse response) {
    try {
      socket.add(encodeFrame(response.toJson()));
    } on SocketException {
      // The host went away mid-reply; nothing to recover.
    }
  }

  void _close(Socket socket) {
    socket.destroy();
    if (_current == socket) _current = null;
  }
}

/// Browser extension bridge: constant-time comparison of the handshake
/// token, so a wrong token cannot be found one character at a time.
bool _sameToken(String expected, String given) {
  // Length is not secret: the token is always the same length.
  if (expected.length != given.length) return false;
  var diff = 0;
  for (var i = 0; i < expected.length; i++) {
    diff |= expected.codeUnitAt(i) ^ given.codeUnitAt(i);
  }
  return diff == 0;
}

/// Browser extension bridge: the entry-name match rule from
/// EXTENSION-SECURITY.md section 3 — an entry matches when its name,
/// lowercased and stripped of spaces, equals the registrable domain or the
/// domain's first label, so "GitHub" matches `github.com`. Nothing fuzzier,
/// and no site field is added to the vault format.
bool bridgeNameMatches(String entryName, String domain) {
  final name = entryName.toLowerCase().replaceAll(' ', '');
  if (name.isEmpty) return false;
  return name == domain || name == domain.split('.').first;
}
