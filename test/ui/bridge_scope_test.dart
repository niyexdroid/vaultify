import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vaultify/core/extension/bridge_protocol.dart';
import 'package:vaultify/core/totp/totp.dart';
import 'package:vaultify/core/vault/entry.dart';

import 'fakes.dart';

/// Browser extension bridge: the wired feature, driven the way the native
/// messaging host drives it — read the handshake file, connect to the
/// loopback port, send one framed request, answer the prompt, read the
/// reply. Nothing here imports the host; it speaks the same wire format.
/// Real sockets and real files only move while the test lets the event loop
/// run, so every step that crosses one needs a turn of this.
Future<void> settle(WidgetTester tester, {int turns = 8}) async {
  for (var i = 0; i < turns; i++) {
    await tester.runAsync(
      () => Future.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
  }
}

void main() {
  const pin = '12345678';
  final now = DateTime.utc(2026, 12, 1, 9, 0, 20);

  late Directory dir;
  late File handshake;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('vaultify_bridge_ui');
    handshake = File('${dir.path}${Platform.pathSeparator}bridge.json');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Entry entry(String name, {TotpSecret? totp}) => Entry.create(
    name: name,
    username: 'ada@example.com',
    password: 'hunter2',
    now: now,
    totp: totp,
  );

  // Opens the app unlocked with the bridge listening on a temp handshake.
  Future<FakeVaultRepository> openUnlocked(
    WidgetTester tester, {
    List<Entry> entries = const [],
  }) async {
    tester.view.physicalSize = const Size(420, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = FakeVaultRepository(secret: pin)..saved.addAll(entries);
    await pumpVaultify(
      tester,
      repo: repo,
      clock: () => now,
      bridgeFile: handshake,
    );
    await tester.enterText(find.byType(TextField).first, pin);
    await tester.tap(find.widgetWithText(FilledButton, 'Unlock'));
    await tester.pumpAndSettle();
    await settle(tester);
    return repo;
  }

  // Clipboard: records what the app copies, so a copy done by the app is
  // visible to the test.
  List<String> watchClipboard(WidgetTester tester) {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    return copied;
  }

  Map<String, Object?> readHandshake() =>
      jsonDecode(handshake.readAsStringSync()) as Map<String, Object?>;

  /// Sends one request like the host does, pumps the app so the prompt can
  /// appear, runs [answer] (which taps it), then waits for the reply.
  Future<BridgeResponse> ask(
    WidgetTester tester, {
    String op = opLookup,
    String domain = 'github.com',
    Future<void> Function()? answer,
  }) async {
    final file = readHandshake();
    final reader = FrameReader();
    final frames = <Map<String, Object?>>[];
    Socket? socket;
    // Real socket work only runs inside runAsync; awaiting it in the test
    // body would wait on an event loop the widget test has frozen.
    await tester.runAsync(() async {
      socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        file['port'] as int,
      );
      socket!.listen((chunk) => frames.addAll(reader.addChunk(chunk)));
      socket!.add(
        encodeFrame(
          BridgeRequest(
            op: op,
            domain: domain,
            token: file['token'] as String,
          ).toJson(),
        ),
      );
      await socket!.flush();
    });
    await settle(tester);
    if (answer != null) await answer();
    for (var i = 0; i < 20 && frames.isEmpty; i++) {
      await settle(tester, turns: 2);
    }
    socket?.destroy();
    expect(frames, isNotEmpty, reason: 'no reply frame');
    return BridgeResponse.fromJson(frames.first);
  }

  testWidgets('an approved lookup sends one entry and nothing else', (
    tester,
  ) async {
    await openUnlocked(tester, entries: [entry('GitHub'), entry('Gmail')]);
    final reply = await ask(
      tester,
      answer: () async {
        expect(find.text('Fill this login?'), findsOneWidget);
        expect(find.text('github.com'), findsOneWidget);
        expect(find.textContaining('"GitHub"'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Fill'));
        await tester.pumpAndSettle();
      },
    );
    expect(reply.ok, isTrue);
    expect(reply.username, 'ada@example.com');
    expect(reply.password, 'hunter2');
    expect(reply.toJson().containsKey('code'), isFalse);
  });

  testWidgets('"Not now" answers the same as no entry at all', (tester) async {
    await openUnlocked(tester, entries: [entry('GitHub')]);
    final declined = await ask(
      tester,
      answer: () async {
        await tester.tap(find.widgetWithText(TextButton, 'Not now'));
        await tester.pumpAndSettle();
      },
    );
    expect(declined.error, BridgeError.noMatch);

    // No entry for the domain: no prompt is raised at all, and the answer
    // the extension gets is identical.
    final missing = await ask(tester, domain: 'githab.com');
    expect(missing.error, BridgeError.noMatch);
    expect(find.text('Fill this login?'), findsNothing);
  });

  testWidgets('an approved code request sends digits, not the secret', (
    tester,
  ) async {
    final secret = TotpSecret(key: List<int>.filled(20, 7));
    await openUnlocked(tester, entries: [entry('GitHub', totp: secret)]);
    final reply = await ask(
      tester,
      op: opTotp,
      answer: () async {
        expect(find.text('Send a code?'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Send code'));
        await tester.pumpAndSettle();
      },
    );
    expect(reply.ok, isTrue);
    expect(reply.code, await totpCode(secret, now));
    expect(reply.secondsLeft, totpSecondsLeft(secret, now));
    expect(reply.toJson().toString(), isNot(contains(base32Encode(secret.key))));
  });

  // Clipboard copy from the extension: the app does the copy, so the value
  // lands on the clipboard here and nothing of it crosses the wire.
  testWidgets('an approved copy puts the password on the app clipboard', (
    tester,
  ) async {
    await openUnlocked(tester, entries: [entry('GitHub')]);
    final copied = watchClipboard(tester);
    final reply = await ask(
      tester,
      op: opCopyPassword,
      answer: () async {
        expect(find.text('Copy this password?'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
        await tester.pumpAndSettle();
      },
    );
    expect(reply.ok, isTrue);
    expect(reply.copied, isTrue);
    expect(reply.toJson().toString(), isNot(contains('hunter2')));
    expect(copied, ['hunter2']);
  });

  testWidgets('an approved copy puts the current code on the clipboard', (
    tester,
  ) async {
    final secret = TotpSecret(key: List<int>.filled(20, 7));
    await openUnlocked(tester, entries: [entry('GitHub', totp: secret)]);
    final copied = watchClipboard(tester);
    final reply = await ask(
      tester,
      op: opCopyCode,
      answer: () async {
        expect(find.text('Copy a code?'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Copy code'));
        await tester.pumpAndSettle();
      },
    );
    expect(reply.copied, isTrue);
    expect(copied, [await totpCode(secret, now)]);
  });

  testWidgets('a declined copy copies nothing', (tester) async {
    await openUnlocked(tester, entries: [entry('GitHub')]);
    final copied = watchClipboard(tester);
    final reply = await ask(
      tester,
      op: opCopyPassword,
      answer: () async {
        await tester.tap(find.widgetWithText(TextButton, 'Not now'));
        await tester.pumpAndSettle();
      },
    );
    expect(reply.error, BridgeError.noMatch);
    expect(copied, isEmpty);
  });

  testWidgets('a code is refused when the entry has no two-factor secret', (
    tester,
  ) async {
    await openUnlocked(tester, entries: [entry('GitHub')]);
    final reply = await ask(tester, op: opTotp);
    expect(reply.error, BridgeError.noMatch);
    expect(find.text('Send a code?'), findsNothing);
  });

  testWidgets('locking stops the listener and removes the handshake', (
    tester,
  ) async {
    await openUnlocked(tester, entries: [entry('GitHub')]);
    expect(handshake.existsSync(), isTrue);
    await tester.tap(find.byTooltip('Lock'));
    await tester.pumpAndSettle();
    await settle(tester);
    expect(handshake.existsSync(), isFalse);
  });

  testWidgets('a locked app runs no listener to ask', (tester) async {
    final repo = FakeVaultRepository(secret: pin);
    await pumpVaultify(tester, repo: repo, bridgeFile: handshake);
    await settle(tester);
    expect(handshake.existsSync(), isFalse);
  });
}
