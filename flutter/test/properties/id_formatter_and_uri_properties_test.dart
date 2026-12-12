import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/property_check.dart';

class _FakeUriBinding extends Fake implements RustdeskImpl {
  @override
  String mainUriPrefixSync({dynamic hint}) => 'rustdesk://';

  @override
  void mainSetEnv({
    required String key,
    String? value,
    dynamic hint,
  }) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('formatID & IDTextInputFormatter properties', () {
    test('numeric IDs (1..40 digits) roundtrip through trimID and formatID is idempotent', () {
      checkProperty<String>(
        'formatID roundtrip & idempotence',
        Gen.asciiDigits(minLength: 1, maxLength: 40),
        (digits) {
          final formatted = formatID(digits);
          expect(trimID(formatted), digits);
          expect(formatID(formatted), formatted);
          // Every non-space group after the first has length 3.
          final groups = formatted.split(' ');
          for (var i = 1; i < groups.length; i++) {
            expect(groups[i].length, 3);
          }
          expect(groups.first.length, inInclusiveRange(1, 3));
        },
        runs: 200,
      );
    });

    test('non-numeric, signed, hex, and IP inputs are never numerically reformatted and strip newlines', () {
      final nonNumericGen = Gen.oneOf<String>([
        Gen.constant('-123456789'),
        Gen.constant('+123456789'),
        Gen.constant('0x1234abcd'),
        Gen.constant('192.168.1.10:21118'),
        Gen.constant('[2001:db8::1]:21118'),
        Gen.constant('host.example.com\r\n'),
        Gen.constant('alice@lan\n'),
      ]);
      checkProperty<String>(
        'FL-CE5 non-numeric preservation and newline stripping',
        nonNumericGen,
        (raw) {
          final out = formatID(raw);
          expect(out.contains('\n'), isFalse);
          expect(out.contains('\r'), isFalse);
          expect(out, raw.replaceAll(RegExp(r'[\r\n]+'), ''));
        },
        runs: 80,
      );
    });

    test('IDTextInputFormatter always produces valid selection & composing bounds including extentOffset == -1', () {
      final formatter = IDTextInputFormatter();
      final gen = Gen.adversarialString(maxLength: 32).flatMap(
        (text) => Gen.intRange(-1, text.length + 4).flatMap(
          (extent) => Gen.intRange(-1, text.length + 2).flatMap(
            (compStart) => Gen.intRange(-1, text.length + 2).map(
              (compEnd) => (text, extent, compStart, compEnd),
            ),
          ),
        ),
      );
      checkProperty<(String, int, int, int)>(
        'IDTextInputFormatter total caret & composing safety',
        gen,
        (sample) {
          final (text, extent, compStart, compEnd) = sample;
          final oldVal = const TextEditingValue(text: '123');
          final newVal = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: extent),
            composing: compStart >= 0 && compEnd >= compStart
                ? TextRange(start: compStart, end: compEnd)
                : TextRange.empty,
          );
          final out = formatter.formatEditUpdate(oldVal, newVal);
          expect(out.selection.baseOffset, inInclusiveRange(-1, out.text.length));
          expect(out.selection.extentOffset, inInclusiveRange(-1, out.text.length));
          if (out.text.isNotEmpty) {
            expect(out.selection.extentOffset, inInclusiveRange(0, out.text.length));
          }
          if (out.composing.isValid) {
            expect(out.composing.start, inInclusiveRange(0, out.text.length));
            expect(out.composing.end, inInclusiveRange(out.composing.start, out.text.length));
          }
        },
        runs: 200,
      );
    });
  });

  group('URI link parsing & truncated CLI argument safety', () {
    test('urlLinkToCmdArgs preserves all connection types and strips password on request-approval', () {
      const types = [
        'connect',
        'play',
        'file-transfer',
        'view-camera',
        'port-forward',
        'rdp',
        'terminal',
        'terminal-admin',
      ];
      checkProperty<(String, String, String)>(
        'urlLinkToCmdArgs request-approval password scrubbing',
        Gen.choose(types).flatMap(
          (type) => Gen.asciiDigits(minLength: 6, maxLength: 12).flatMap(
            (id) => Gen.asciiDigits(minLength: 1, maxLength: 10)
                .map((pwd) => (type, id, pwd)),
          ),
        ),
        (sample) {
          final (type, id, pwd) = sample;
          for (final query in [
            'password=$pwd&request-approval=true',
            'request-approval=true&password=$pwd',
          ]) {
            final args = urlLinkToCmdArgs(Uri.parse('rustdesk://$type/$id?$query'));
            expect(args, ['--$type', id, '--request-approval']);
            expect(args!.contains('--password'), isFalse);
          }
          final autoArgs = urlLinkToCmdArgs(Uri.parse('rustdesk://$type/$id'));
          expect(autoArgs, ['--$type', id]);
        },
        runs: 80,
      );
    });

    test('handleUriLink never throws RangeError on truncated trailing valued flags (FL-CE7)', () {
      platformFFI.setBindingForTesting(_FakeUriBinding());
      const flags = [
        '--connect',
        '--play',
        '--file-transfer',
        '--view-camera',
        '--port-forward',
        '--rdp',
        '--terminal',
        '--terminal-admin',
        '--password',
        '--switch_uuid',
        '--relay',
        '--request-approval',
      ];
      checkProperty<List<String>>(
        'handleUriLink total safety on arbitrary truncated flags',
        Gen.listOf(Gen.choose(flags), minLength: 1, maxLength: 6),
        (args) {
          // Ensure we do not trigger actual FFI dispatch (no valid type+id pair at tail).
          final truncated = [...args];
          if (truncated.length >= 2 &&
              !truncated[truncated.length - 1].startsWith('--')) {
            truncated.add('--password');
          }
          expect(() => handleUriLink(cmdArgs: [truncated.last]), returnsNormally);
          // Trailing flag without value must never throw RangeError.
          expect(
            () => handleUriLink(cmdArgs: ['--password']),
            returnsNormally,
          );
          expect(
            () => handleUriLink(cmdArgs: ['--switch_uuid']),
            returnsNormally,
          );
          expect(
            () => handleUriLink(cmdArgs: ['--connect']),
            returnsNormally,
          );
          expect(
            () => handleUriLink(cmdArgs: ['--terminal-admin']),
            returnsNormally,
          );
        },
        runs: 60,
      );
    });

    test('ServerConfig UTF-8 encode/decode preserves arbitrary Unicode JSON payloads (FL-CE1)', () {
      checkProperty<(String, String, String)>(
        'ServerConfig UTF-8 encode/decode',
        Gen.choose(['desk.example.com', '[2001:db8::1]:21116', '服务器.example.com'])
            .flatMap(
          (host) => Gen.choose(['', 'relay.example.com:21117', '中继.local:21117'])
              .flatMap(
            (relay) => Gen.choose(['', 'AbCdEf1234567890==', '密钥-UTF8-🔑'])
                .map((key) => (host, relay, key)),
          ),
        ),
        (sample) {
          final (host, relay, key) = sample;
          final cfg = ServerConfig(idServer: host, relayServer: relay, key: key);
          final encoded = cfg.encode();
          expect(() => utf8.decode(base64Url.decode(base64Url.normalize(encoded.split('').reversed.join()))), returnsNormally);
          final decoded = ServerConfig.decode(encoded);
          expect(decoded.idServer, host);
          expect(decoded.relayServer, relay);
          expect(decoded.key, key);
        },
        runs: 60,
      );
    });
  });
}
