// Browser extension bridge: wire format tests. The extension side is
// hostile by assumption, so most of these check that a bad frame is
// refused rather than half-accepted.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vaultify/core/extension/bridge_protocol.dart';

void main() {
  group('frames', () {
    test('a frame round-trips through the reader', () {
      final frames = FrameReader().addChunk(
        encodeFrame(<String, Object?>{'hello': 'world'}),
      );
      expect(frames, hasLength(1));
      expect(frames.first['hello'], 'world');
    });

    test('a frame split across chunks is reassembled', () {
      final bytes = encodeFrame(<String, Object?>{'v': 1, 'op': 'lookup'});
      final reader = FrameReader();
      expect(reader.addChunk(bytes.sublist(0, 2)), isEmpty);
      expect(reader.addChunk(bytes.sublist(2, 6)), isEmpty);
      final frames = reader.addChunk(bytes.sublist(6));
      expect(frames, hasLength(1));
      expect(frames.first['op'], 'lookup');
    });

    test('two frames in one chunk both come out, in order', () {
      final bytes = <int>[
        ...encodeFrame(<String, Object?>{'n': 1}),
        ...encodeFrame(<String, Object?>{'n': 2}),
      ];
      final frames = FrameReader().addChunk(bytes);
      expect(frames.map((frame) => frame['n']), <int>[1, 2]);
    });

    test('an over-long declared length is refused, not allocated', () {
      final header = Uint8List(4);
      ByteData.sublistView(header).setUint32(0, maxFrameBytes + 1, Endian.little);
      expect(
        () => FrameReader().addChunk(header),
        throwsA(isA<FormatException>()),
      );
    });

    test('a zero length is refused', () {
      expect(
        () => FrameReader().addChunk(Uint8List(4)),
        throwsA(isA<FormatException>()),
      );
    });

    test('a body that is not a JSON object is refused', () {
      final body = utf8.encode('["not", "an", "object"]');
      final header = Uint8List(4);
      ByteData.sublistView(header).setUint32(0, body.length, Endian.little);
      expect(
        () => FrameReader().addChunk(<int>[...header, ...body]),
        throwsA(isA<FormatException>()),
      );
    });

    test('encoding refuses a message past the size limit', () {
      expect(
        () => encodeFrame(<String, Object?>{'pad': 'x' * (maxFrameBytes + 1)}),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('requests', () {
    Map<String, Object?> frame({
      Object? version = bridgeVersion,
      Object? op = opLookup,
      Object? domain = 'example.com',
      Object? token,
    }) => <String, Object?>{
      'v': version,
      'op': op,
      'domain': domain,
      'token': ?token,
    };

    test('a lookup from the extension parses without a token', () {
      final request = BridgeRequest.fromJson(frame());
      expect(request.op, opLookup);
      expect(request.domain, 'example.com');
      expect(request.token, isNull);
    });

    test('the app leg requires the handshake token', () {
      expect(
        () => BridgeRequest.fromJson(frame(), requireToken: true),
        throwsA(isA<FormatException>()),
      );
      final request = BridgeRequest.fromJson(
        frame(token: 'abc'),
        requireToken: true,
      );
      expect(request.token, 'abc');
    });

    test('withToken keeps the site and adds the token', () {
      final request = BridgeRequest.fromJson(frame()).withToken('abc');
      expect(request.domain, 'example.com');
      expect(request.token, 'abc');
      expect(request.toJson()['token'], 'abc');
    });

    test('a wrong protocol version is refused', () {
      expect(
        () => BridgeRequest.fromJson(frame(version: 2)),
        throwsA(isA<FormatException>()),
      );
    });

    test('an unknown op is refused', () {
      expect(
        () => BridgeRequest.fromJson(frame(op: 'list_all')),
        throwsA(isA<FormatException>()),
      );
    });

    test('a URL or a path where a domain belongs is refused', () {
      for (final bad in <Object?>[
        'https://example.com/login',
        'example.com/login',
        'example.com?q=1',
        'EXAMPLE.com',
        'localhost',
        '',
        '.example.com',
        'example..com',
        '-example.com',
        42,
        null,
      ]) {
        expect(
          () => BridgeRequest.fromJson(frame(domain: bad)),
          throwsA(isA<FormatException>()),
          reason: 'should refuse $bad',
        );
      }
    });

    test('a punycode domain is accepted and passed through unchanged', () {
      final request = BridgeRequest.fromJson(frame(domain: 'xn--80ak6aa92e.com'));
      expect(request.domain, 'xn--80ak6aa92e.com');
    });

    test('an over-long token is refused', () {
      expect(
        () => BridgeRequest.fromJson(frame(token: 'x' * 129)),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('responses', () {
    test('a login round-trips', () {
      final response = BridgeResponse.fromJson(
        const BridgeResponse.login(
          username: 'ada',
          password: 'secret',
        ).toJson(),
      );
      expect(response.ok, isTrue);
      expect(response.username, 'ada');
      expect(response.password, 'secret');
    });

    test('a two-factor code round-trips with its countdown', () {
      final response = BridgeResponse.fromJson(
        const BridgeResponse.code(code: '123456', secondsLeft: 12).toJson(),
      );
      expect(response.code, '123456');
      expect(response.secondsLeft, 12);
      expect(response.password, isNull);
    });

    test('a failure round-trips its code', () {
      final response = BridgeResponse.fromJson(
        const BridgeResponse.failed(BridgeError.locked).toJson(),
      );
      expect(response.ok, isFalse);
      expect(response.error, BridgeError.locked);
    });

    test('no reply ever carries a two-factor secret or an entry id', () {
      final json = const BridgeResponse.code(
        code: '123456',
        secondsLeft: 5,
      ).toJson();
      expect(json.keys, isNot(contains('totp')));
      expect(json.keys, isNot(contains('secret')));
      expect(json.keys, isNot(contains('id')));
    });

    test('a failure without a code is refused', () {
      expect(
        () => BridgeResponse.fromJson(<String, Object?>{
          'v': bridgeVersion,
          'ok': false,
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('a success with neither a login nor a code is refused', () {
      expect(
        () => BridgeResponse.fromJson(<String, Object?>{
          'v': bridgeVersion,
          'ok': true,
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('a code without a countdown is refused', () {
      expect(
        () => BridgeResponse.fromJson(<String, Object?>{
          'v': bridgeVersion,
          'ok': true,
          'code': '123456',
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('handshake file location', () {
    test('Windows uses LOCALAPPDATA', () {
      final file = bridgeFile(
        environment: <String, String>{'LOCALAPPDATA': r'C:\Users\a\AppData\Local'},
        operatingSystem: 'windows',
      );
      expect(file.path, r'C:\Users\a\AppData\Local\Vaultify\bridge.json');
    });

    test('macOS uses the Application Support folder', () {
      final file = bridgeFile(
        environment: <String, String>{'HOME': '/Users/a'},
        operatingSystem: 'macos',
      );
      expect(
        file.path,
        '/Users/a/Library/Application Support/Vaultify/bridge.json',
      );
    });

    test('a missing environment variable is an error, not a guess', () {
      expect(
        () => bridgeFile(
          environment: <String, String>{},
          operatingSystem: 'windows',
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  // Clipboard copy op: the reply says "done" and carries no secret at all.
  group('clipboard copy op', () {
    test('the copy ops are accepted requests', () {
      for (final op in <String>[opCopyPassword, opCopyCode]) {
        final request = BridgeRequest.fromJson(
          BridgeRequest(op: op, domain: 'github.com').toJson(),
        );
        expect(request.op, op);
      }
    });

    test('a copied reply round-trips and holds nothing else', () {
      final json = const BridgeResponse.copied().toJson();
      expect(json['copied'], isTrue);
      expect(json.containsKey('password'), isFalse);
      expect(json.containsKey('username'), isFalse);
      expect(json.containsKey('code'), isFalse);
      final back = BridgeResponse.fromJson(json);
      expect(back.ok, isTrue);
      expect(back.copied, isTrue);
      expect(back.password, isNull);
      expect(back.code, isNull);
    });

    test('other replies are not copies', () {
      expect(
        const BridgeResponse.login(username: 'a', password: 'b').copied,
        isFalse,
      );
      expect(const BridgeResponse.failed(BridgeError.busy).copied, isFalse);
    });
  });
}
