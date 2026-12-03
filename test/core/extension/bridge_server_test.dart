import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vaultify/core/extension/bridge_protocol.dart';
import 'package:vaultify/core/extension/bridge_server.dart';

/// Browser extension bridge: app-side server tests. They drive the real
/// loopback listener the way the host does — read the handshake file,
/// connect, send one framed request, read one framed reply.
void main() {
  late Directory dir;
  late File handshake;
  final requests = <BridgeRequest>[];
  BridgeServer? server;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('vaultify_bridge');
    handshake = File('${dir.path}${Platform.pathSeparator}bridge.json');
    requests.clear();
  });

  tearDown(() async {
    await server?.stop();
    server = null;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<BridgeServer> started({
    BridgeHandler? handler,
    DateTime Function()? clock,
    Duration? idleDeadline,
  }) async {
    final made = BridgeServer(
      handler ??
          (request) async {
            requests.add(request);
            return const BridgeResponse.login(
              username: 'ada',
              password: 'hunter2',
            );
          },
      handshakeFile: handshake,
      clock: clock,
      idleDeadline: idleDeadline,
    );
    server = made;
    await made.start();
    return made;
  }

  Map<String, Object?> readHandshake() =>
      jsonDecode(handshake.readAsStringSync()) as Map<String, Object?>;

  /// One request over a fresh connection, like the host makes.
  Future<BridgeResponse> ask(
    BridgeServer server, {
    String op = opLookup,
    String domain = 'github.com',
    String? token,
    List<int>? raw,
  }) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port!,
    );
    final reader = FrameReader();
    final frames = <Map<String, Object?>>[];
    final done = socket.listen((chunk) {
      frames.addAll(reader.addChunk(chunk));
    }).asFuture<void>();
    socket.add(
      raw ??
          encodeFrame(
            BridgeRequest(
              op: op,
              domain: domain,
              token: token ?? readHandshake()['token'] as String,
            ).toJson(),
          ),
    );
    await socket.flush();
    await Future.delayed(const Duration(milliseconds: 150));
    socket.destroy();
    await done.catchError((Object _) {});
    expect(frames, isNotEmpty, reason: 'no reply frame');
    return BridgeResponse.fromJson(frames.first);
  }

  test('publishes a port and a token while unlocked', () async {
    final s = await started();
    final file = readHandshake();
    expect(file['port'], s.port);
    expect(file['token'], isA<String>());
    expect((file['token'] as String).length, 64);
  });

  test('a new unlock publishes a new token', () async {
    await started();
    final first = readHandshake()['token'];
    await server!.stop();
    await started();
    expect(readHandshake()['token'], isNot(first));
  });

  test('answers a valid request through the handler', () async {
    final s = await started();
    final reply = await ask(s);
    expect(reply.ok, isTrue);
    expect(reply.username, 'ada');
    expect(reply.password, 'hunter2');
    expect(requests.single.domain, 'github.com');
  });

  test('refuses a wrong token and never calls the handler', () async {
    final s = await started();
    final reply = await ask(s, token: 'x' * 64);
    expect(reply.error, BridgeError.badRequest);
    expect(requests, isEmpty);
  });

  test('refuses a request with no token', () async {
    final s = await started();
    final reply = await ask(
      s,
      raw: encodeFrame(<String, Object?>{
        'v': bridgeVersion,
        'op': opLookup,
        'domain': 'github.com',
      }),
    );
    expect(reply.error, BridgeError.badRequest);
    expect(requests, isEmpty);
  });

  test('refuses a frame it cannot parse', () async {
    final s = await started();
    final reply = await ask(
      s,
      raw: <int>[2, 0, 0, 0, 0x7b, 0x7b], // length 2, body "{{"
    );
    expect(reply.error, BridgeError.badRequest);
  });

  test('an internal failure answers unavailable, not the detail', () async {
    final s = await started(
      handler: (_) async => throw StateError('vault went away'),
    );
    final reply = await ask(s);
    expect(reply.error, BridgeError.unavailable);
  });

  test('stops answering after ten requests in a minute', () async {
    var now = DateTime.utc(2026, 12, 1, 9);
    final s = await started(clock: () => now);
    for (var i = 0; i < 10; i++) {
      expect((await ask(s)).ok, isTrue, reason: 'request ${i + 1}');
    }
    expect((await ask(s)).error, BridgeError.busy);
    // Still silent 30 seconds into the penalty, answering again after it.
    now = now.add(const Duration(seconds: 30));
    expect((await ask(s)).error, BridgeError.busy);
    now = now.add(const Duration(minutes: 2));
    expect((await ask(s)).ok, isTrue);
  });

  // Browser extension bridge: silent-connection deadline. One connection is
  // served at a time, so a local process that connects and says nothing must
  // not hold the channel shut.
  test('drops a connection that never sends a request', () async {
    final s = await started(idleDeadline: const Duration(milliseconds: 100));
    final silent = await Socket.connect(
      InternetAddress.loopbackIPv4,
      s.port!,
    );
    silent.listen((_) {}, onError: (Object _) {});
    await Future.delayed(const Duration(milliseconds: 300));
    // The channel is free again: this answers instead of coming back busy.
    final reply = await ask(s);
    expect(reply.error, isNull);
    expect(reply.username, 'ada');
    silent.destroy();
  });

  test('the deadline does not cut off a request being approved', () async {
    final s = await started(
      idleDeadline: const Duration(milliseconds: 50),
      handler: (request) async {
        // Stands in for the user taking their time over the approval prompt.
        await Future.delayed(const Duration(milliseconds: 200));
        return const BridgeResponse.login(username: 'ada', password: 'x');
      },
    );
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, s.port!);
    final reader = FrameReader();
    final frames = <Map<String, Object?>>[];
    final done = socket.listen((chunk) {
      frames.addAll(reader.addChunk(chunk));
    }).asFuture<void>();
    socket.add(
      encodeFrame(
        BridgeRequest(
          op: opLookup,
          domain: 'github.com',
          token: readHandshake()['token'] as String,
        ).toJson(),
      ),
    );
    await socket.flush();
    await Future.delayed(const Duration(milliseconds: 400));
    socket.destroy();
    await done.catchError((Object _) {});
    expect(frames, isNotEmpty, reason: 'the deadline cut the reply off');
    expect(BridgeResponse.fromJson(frames.first).username, 'ada');
  });

  test('lock removes the handshake file and the listener', () async {
    final s = await started();
    final port = s.port!;
    await s.stop();
    expect(handshake.existsSync(), isFalse);
    expect(s.port, isNull);
    await expectLater(
      Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(seconds: 2),
      ),
      throwsA(isA<SocketException>()),
    );
  });

  group('entry name matching', () {
    test('matches the domain and its first label', () {
      expect(bridgeNameMatches('GitHub', 'github.com'), isTrue);
      expect(bridgeNameMatches('example.co.uk', 'example.co.uk'), isTrue);
      expect(bridgeNameMatches('My Bank', 'mybank.com'), isTrue);
    });

    test('matches nothing fuzzier', () {
      expect(bridgeNameMatches('GitHub', 'githab.com'), isFalse);
      expect(bridgeNameMatches('hub', 'github.com'), isFalse);
      expect(bridgeNameMatches('github account', 'github.com'), isFalse);
      expect(bridgeNameMatches('', 'github.com'), isFalse);
    });
  });
}
