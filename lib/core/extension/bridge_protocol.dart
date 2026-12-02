/// Browser extension bridge: the wire format and the handshake-file location
/// shared by the Vaultify app and the native messaging host. Pure Dart with
/// no Flutter imports, so `dart compile exe` can build the host from it.
/// The security rules this format exists to serve are in
/// EXTENSION-SECURITY.md.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Browser extension bridge: protocol version. Both sides refuse a frame
/// that does not carry this exact number, so a stale host and a new app
/// fail loudly instead of guessing.
const int bridgeVersion = 1;

/// Browser extension bridge: largest frame accepted in either direction.
/// Requests and replies are a few hundred bytes; anything larger is a bug
/// or an attempt to make the app allocate.
const int maxFrameBytes = 64 * 1024;

/// Browser extension bridge: ask for the username and password of the one
/// entry matching a site.
const String opLookup = 'lookup';

/// Browser extension bridge: ask for the current six digits of a site's
/// two-factor code. Never returns the secret itself.
const String opTotp = 'totp';

/// Browser extension bridge: ask the app to put a site's password on the
/// clipboard itself. The password never crosses the wire: the app copies it
/// through its own ClipboardGuard, so it clears on the same timer as an
/// in-app copy and the extension is handed nothing to copy.
/// See EXTENSION-SECURITY.md section 4.
const String opCopyPassword = 'copy_password';

/// Browser extension bridge: the same, for the current two-factor code.
const String opCopyCode = 'copy_code';

/// Browser extension bridge: every op the wire accepts. One list, so the
/// app and the host agree on what is valid.
const Set<String> bridgeOps = <String>{
  opLookup,
  opTotp,
  opCopyPassword,
  opCopyCode,
};

/// Browser extension bridge: the only failure codes that cross the wire.
/// "No match" covers both "no entry for that site" and "the user said no",
/// on purpose: the extension must not be able to tell those apart, or it
/// could map the vault by asking.
abstract final class BridgeError {
  /// The app is running but the vault is locked.
  static const String locked = 'locked';

  /// The app is not running, or the bridge file is missing or stale.
  static const String unavailable = 'unavailable';

  /// No entry for that site, or the user declined. Deliberately the same.
  static const String noMatch = 'no_match';

  /// The frame did not parse, or carried a value outside its limits.
  static const String badRequest = 'bad_request';

  /// Another request is already in flight, or the rate limit was hit.
  static const String busy = 'busy';
}

/// Browser extension bridge: length-prefixed framing, the same shape
/// Chrome's native messaging uses on stdin and stdout — a 4-byte
/// little-endian length followed by that many bytes of UTF-8 JSON. The app's
/// own socket uses it too, so one reader serves both legs.
Uint8List encodeFrame(Map<String, Object?> message) {
  final body = utf8.encode(jsonEncode(message));
  if (body.length > maxFrameBytes) {
    throw ArgumentError.value(body.length, 'frame length', 'frame too large');
  }
  final out = Uint8List(4 + body.length);
  ByteData.sublistView(out, 0, 4).setUint32(0, body.length, Endian.little);
  out.setRange(4, out.length, body);
  return out;
}

/// Browser extension bridge: reassembles frames from a byte stream that
/// arrives in arbitrary chunks. Throws [FormatException] on a length or a
/// body it cannot trust; a caller that catches one must drop the connection,
/// because the stream is no longer in step.
class FrameReader {
  final List<int> _bytes = <int>[];

  /// Adds the next chunk and returns every complete frame it finished.
  List<Map<String, Object?>> addChunk(List<int> chunk) {
    _bytes.addAll(chunk);
    final frames = <Map<String, Object?>>[];
    while (_bytes.length >= 4) {
      final length = ByteData.sublistView(
        Uint8List.fromList(_bytes.sublist(0, 4)),
      ).getUint32(0, Endian.little);
      if (length == 0 || length > maxFrameBytes) {
        throw FormatException('bad frame length', length);
      }
      if (_bytes.length < 4 + length) break;
      final body = _bytes.sublist(4, 4 + length);
      _bytes.removeRange(0, 4 + length);
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('frame is not an object');
      }
      frames.add(decoded);
    }
    return frames;
  }
}

/// Browser extension bridge: a request from the extension. The extension
/// sends only the site; the host adds [token] from the handshake file on the
/// app-facing leg, because the extension never sees the token.
class BridgeRequest {
  const BridgeRequest({required this.op, required this.domain, this.token});

  /// [opLookup] or [opTotp].
  final String op;

  /// The registrable domain of the page, and nothing else — no path, no
  /// query, no full URL. See EXTENSION-SECURITY.md section 3.
  final String domain;

  /// Shared secret from the handshake file, present only host-to-app.
  final String? token;

  Map<String, Object?> toJson() => <String, Object?>{
    'v': bridgeVersion,
    'op': op,
    'domain': domain,
    if (token != null) 'token': token,
  };

  /// Same request with the handshake token attached, for the app-facing leg.
  BridgeRequest withToken(String token) =>
      BridgeRequest(op: op, domain: domain, token: token);

  /// Validates a frame at a trust boundary: the extension side is hostile by
  /// assumption, so every field is checked before anything looks at the
  /// vault. Throws [FormatException] on anything unexpected.
  factory BridgeRequest.fromJson(
    Map<String, Object?> json, {
    bool requireToken = false,
  }) {
    if (json['v'] != bridgeVersion) {
      throw FormatException('wrong protocol version', json['v']);
    }
    final op = json['op'];
    if (op is! String || !bridgeOps.contains(op)) {
      throw FormatException('unknown op', op);
    }
    final domain = json['domain'];
    if (domain is! String || !isPlausibleDomain(domain)) {
      throw FormatException('bad domain', domain);
    }
    final token = json['token'];
    if (requireToken && (token is! String || token.isEmpty)) {
      throw const FormatException('missing token');
    }
    if (token != null && (token is! String || token.length > 128)) {
      throw const FormatException('bad token');
    }
    return BridgeRequest(
      op: op,
      domain: domain,
      token: token as String?,
    );
  }
}

/// Browser extension bridge: a reply from the app. Either one entry's
/// details, or one current two-factor code, or a failure code — never a list
/// of entries, never a two-factor secret, never an entry id or date.
class BridgeResponse {
  /// The user approved a lookup.
  const BridgeResponse.login({
    required String this.username,
    required String this.password,
  }) : error = null,
       code = null,
       secondsLeft = null,
       copied = false;

  /// The user approved a clipboard copy and the app has already done it.
  /// Carries no secret at all — the point of the op.
  const BridgeResponse.copied()
    : error = null,
      username = null,
      password = null,
      code = null,
      secondsLeft = null,
      copied = true;

  /// The user approved a two-factor code. [secondsLeft] lets the extension
  /// show the same countdown the app shows.
  const BridgeResponse.code({
    required String this.code,
    required int this.secondsLeft,
  }) : error = null,
       username = null,
       password = null,
       copied = false;

  /// A failure, with one of the [BridgeError] codes.
  const BridgeResponse.failed(String this.error)
    : username = null,
      password = null,
      code = null,
      secondsLeft = null,
      copied = false;

  final String? error;
  final String? username;
  final String? password;
  final String? code;
  final int? secondsLeft;

  /// True when the app did the clipboard copy and sent back nothing else.
  final bool copied;

  bool get ok => error == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'v': bridgeVersion,
    'ok': ok,
    if (error != null) 'error': error,
    if (username != null) 'username': username,
    if (password != null) 'password': password,
    if (code != null) 'code': code,
    if (secondsLeft != null) 'secondsLeft': secondsLeft,
    if (copied) 'copied': true,
  };

  /// Parses a reply. The host checks replies too: the app is trusted, but a
  /// malformed reply must not be forwarded to the browser as if it were one.
  factory BridgeResponse.fromJson(Map<String, Object?> json) {
    if (json['v'] != bridgeVersion) {
      throw FormatException('wrong protocol version', json['v']);
    }
    if (json['ok'] != true) {
      final error = json['error'];
      if (error is! String || error.isEmpty) {
        throw const FormatException('failure without a code');
      }
      return BridgeResponse.failed(error);
    }
    if (json['copied'] == true) return const BridgeResponse.copied();
    final code = json['code'];
    if (code is String) {
      final secondsLeft = json['secondsLeft'];
      if (secondsLeft is! int) {
        throw const FormatException('code without a countdown');
      }
      return BridgeResponse.code(code: code, secondsLeft: secondsLeft);
    }
    final username = json['username'];
    final password = json['password'];
    if (username is! String || password is! String) {
      throw const FormatException('reply holds neither a login nor a code');
    }
    return BridgeResponse.login(username: username, password: password);
  }
}

/// Browser extension bridge: accepts only what a registrable domain can
/// look like — lower-case letters, digits, hyphens and dots, at least one
/// dot, no empty or over-long label. Punycode (`xn--`) passes as ordinary
/// letters and digits, and is shown in the approval prompt as it arrived.
bool isPlausibleDomain(String domain) {
  if (domain.isEmpty || domain.length > 253) return false;
  final labels = domain.split('.');
  if (labels.length < 2) return false;
  for (final label in labels) {
    if (label.isEmpty || label.length > 63) return false;
    if (label.startsWith('-') || label.endsWith('-')) return false;
    if (!RegExp(r'^[a-z0-9-]+$').hasMatch(label)) return false;
  }
  return true;
}

/// Browser extension bridge: the handshake file. The app writes it while the
/// vault is unlocked and deletes it on lock; it holds the loopback port and
/// the request token. Its folder is computed from environment variables on
/// both sides, because the host is a plain console binary and cannot use
/// Flutter's path_provider to ask where app data lives.
File bridgeFile({
  Map<String, String>? environment,
  String? operatingSystem,
}) {
  final env = environment ?? Platform.environment;
  final os = operatingSystem ?? Platform.operatingSystem;
  final String folder;
  if (os == 'windows') {
    final base = env['LOCALAPPDATA'];
    if (base == null || base.isEmpty) {
      throw StateError('LOCALAPPDATA is not set');
    }
    folder = '$base\\Vaultify';
  } else if (os == 'macos') {
    final home = env['HOME'];
    if (home == null || home.isEmpty) throw StateError('HOME is not set');
    folder = '$home/Library/Application Support/Vaultify';
  } else {
    // Linux is not a supported Vaultify platform; this branch only keeps
    // tests and local development runnable there.
    final home = env['HOME'];
    if (home == null || home.isEmpty) throw StateError('HOME is not set');
    folder = '$home/.vaultify';
  }
  final separator = os == 'windows' ? '\\' : '/';
  return File('$folder${separator}bridge.json');
}
