import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/self_hosted_utils.dart';
import 'package:flutter_hbb/common/widgets/overlay.dart'
    show QualityMonitor, qualityDelayColor;
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

import '../support/property_check.dart';

final _qmSessionId = UuidValue('00000000-0000-4000-8000-000000000099');

class _FakeQmFFI implements FFI {
  @override
  UuidValue get sessionId => _qmSessionId;

  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _VisibleQualityMonitorModel extends QualityMonitorModel {
  _VisibleQualityMonitorModel(super.parent);

  @override
  bool get show => true;

  void refresh() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('sanitizeServerHost & sanitizeServerKey fixed-point properties (FL-CE2)', () {
    test('sanitizeServerHost and sanitizeServerKey are strictly idempotent for all inputs', () {
      final hostGen = Gen.oneOf<String>([
        Gen.adversarialString(maxLength: 48),
        Gen.choose([
          'https://desk.example.com/',
          '"https://desk.example.com/"',
          "'http://https://desk.example.com/path/extra/'",
          '`wss://[2001:db8::1]:21116/`',
          '  tcp://192.168.1.5:21116///  ',
          '**`https://relay.example.com:21117/`**',
          '',
          '///',
          '""',
        ]),
      ]);
      checkProperty<String>(
        'sanitizeServerHost idempotence f(f(x)) == f(x)',
        hostGen,
        (raw) {
          final once = sanitizeServerHost(raw);
          final twice = sanitizeServerHost(once);
          expect(twice, once);
          expect(once, once.trim());
          expect(once.endsWith('/'), isFalse);
          expect(
            RegExp(r'^(?:https?|wss?|tcp)://', caseSensitive: false)
                .hasMatch(once),
            isFalse,
          );
        },
        runs: 200,
      );

      checkProperty<String>(
        'sanitizeServerKey idempotence f(f(x)) == f(x)',
        hostGen,
        (raw) {
          final once = sanitizeServerKey(raw);
          final twice = sanitizeServerKey(once);
          expect(twice, once);
        },
        runs: 150,
      );
    });
  });

  group('parseServerConfigText multi-format equivalence & Markdown/banner resilience (FL-CE3)', () {
    test('4 formats (JSON, EN KV, ZH KV, legacy encoded) parse to identical ServerConfig', () {
      final gen = Gen.choose(['desk.example.com', '192.168.1.50:21116', '[2001:db8::1]:21116'])
          .flatMap(
        (host) => Gen.choose(['relay.example.com:21117', '192.168.1.50:21117', ''])
            .flatMap(
          (relay) => Gen.choose(['AbCdEfGh1234567890==', 'KeyWithUTF8🔑', ''])
              .map((key) => (host, relay, key)),
        ),
      );

      checkProperty<(String, String, String)>(
        'parseServerConfigText 4-format equivalence',
        gen,
        (sample) {
          final (host, relay, key) = sample;
          final jsonStr = jsonEncode({'host': host, 'relay': relay, 'key': key});
          final enKv = [
            '1. **ID Server**: `$host`',
            if (relay.isNotEmpty) '- **Relay Server**: `$relay`',
            if (key.isNotEmpty) '* **Key**: `$key`',
            // Trailing empty duplicate template line must NOT wipe already-parsed fields!
            'ID Server:',
          ].join('\n');
          final zhKv = [
            'RustDeskX 部署完成',
            'ID 服务器：$host',
            if (relay.isNotEmpty) '中继服务器：$relay',
            if (key.isNotEmpty) '公钥：$key',
          ].join('\n');
          final legacy = ServerConfig(idServer: host, relayServer: relay, key: key).encode();

          final rJson = parseServerConfigText(jsonStr);
          final rEn = parseServerConfigText(enKv);
          final rZh = parseServerConfigText(zhKv);
          final rLeg = parseServerConfigText(legacy);

          for (final r in [rJson, rEn, rZh, rLeg]) {
            expect(r.isOk, isTrue);
            expect(r.config!.idServer, host);
            expect(r.config!.relayServer, relay);
            expect(r.config!.key, key);
          }
        },
        runs: 100,
      );
    });

    test('bare single-line host:21116 is never misparsed as idServer == "21116"', () {
      for (final bare in ['host:21116', 'desk.example.com:21116', '192.168.1.5:21116']) {
        final res = parseServerConfigText(bare);
        expect(res.isOk, isTrue);
        expect(res.config!.idServer, bare);
      }
      expect(parseServerConfigText('   ').isOk, isFalse);
      expect(parseServerConfigText('ID Server:\nRelay Server:\nKey:').errorKey, 'empty_fields');
    });
  });

  group('Direct IP, Port validation, formatDirectEndpoint & PeerConnectionModeFilter (FL-CE4)', () {
    test('isValidPortString accepts strictly ASCII digits in 1..65535', () {
      checkProperty<int>(
        'valid port range',
        Gen.intRange(-1000, 100000),
        (p) {
          final s = '$p';
          expect(isValidPortString(s), p >= 1 && p <= 65535);
          if (p >= 1 && p <= 65535) {
            expect(isValidPortString('+$s'), isFalse);
          }
        },
        runs: 200,
      );
    });

    test('isDirectIpAddress and formatDirectEndpoint laws across IPv4, IPv6, and %zone', () {
      final ipGen = Gen.oneOf<String>([Gen.ipv4(), Gen.ipv6()]);
      checkProperty<(String, int)>(
        'direct IP & idempotent formatDirectEndpoint',
        ipGen.flatMap((ip) => Gen.intRange(1, 65535).map((port) => (ip, port))),
        (sample) {
          final (ip, port) = sample;
          expect(isDirectIpAddress(ip), isTrue);
          final ep = formatDirectEndpoint(ip, '$port');
          expect(isDirectIpAddress(ep), isTrue);
          // Idempotent when called again with empty or identical port.
          expect(formatDirectEndpoint(ep, ''), ep);
          expect(formatDirectEndpoint(ep, '$port'), ep);
        },
        runs: 200,
      );

      // %zone validation
      expect(isDirectIpAddress('fe80::1%en0'), isTrue);
      expect(isDirectIpAddress('[fe80::1%en0]:21118'), isTrue);
      expect(isDirectIpAddress('fe80::1%'), isFalse);
      expect(isDirectIpAddress('fe80::1%bad/zone'), isFalse);
      expect(isDirectIpAddress('[::1]:+21118'), isFalse);
      expect(isDirectIpAddress('[::1]:99999'), isFalse);
      expect(isDirectIpAddress('123 456 789'), isFalse);
    });

    test('PeerConnectionModeFilter partitions peers disjointly and exhaustively', () {
      final idGen = Gen.oneOf<String>([
        Gen.asciiDigits(minLength: 9, maxLength: 9),
        Gen.ipv4(),
        Gen.ipv6().map((v) => '[$v]:21118'),
      ]);
      checkProperty<List<String>>(
        'PeerConnectionModeFilter partition law',
        Gen.listOf(idGen, minLength: 0, maxLength: 20),
        (ids) {
          final peers = ids.map((id) => Peer.fromJson({'id': id})).toList();
          final all = filterPeersByConnectionMode(peers, PeerConnectionModeFilter.all);
          final onlyId = filterPeersByConnectionMode(peers, PeerConnectionModeFilter.id);
          final onlyLan = filterPeersByConnectionMode(peers, PeerConnectionModeFilter.lanIp);
          expect(all.length, peers.length);
          expect(onlyId.length + onlyLan.length, peers.length);
          expect(onlyId.every((p) => !isLanIpPeer(p)), isTrue);
          expect(onlyLan.every(isLanIpPeer), isTrue);
        },
        runs: 100,
      );
    });
  });

  group('PeerSortType.compareStatus strict weak ordering (FL-CE6) & QualityMonitor', () {
    test('PeerSortType.compareStatus satisfies irreflexivity, antisymmetry, and transitivity', () {
      const vals = [false, true];
      for (final a in vals) {
        expect(PeerSortType.compareStatus(a, a), 0);
        for (final b in vals) {
          expect(
            PeerSortType.compareStatus(a, b),
            -PeerSortType.compareStatus(b, a),
          );
          for (final c in vals) {
            if (PeerSortType.compareStatus(a, b) < 0 &&
                PeerSortType.compareStatus(b, c) < 0) {
              expect(PeerSortType.compareStatus(a, c), lessThan(0));
            }
          }
        }
      }
      // Verify sorting arbitrary online/offline lists never throws and places online first.
      checkProperty<List<bool>>(
        'sorting peers by status',
        Gen.listOf(Gen.boolGen(), minLength: 0, maxLength: 30),
        (flags) {
          final peers = [
            for (var i = 0; i < flags.length; i++)
              Peer.fromJson({'id': '$i'})..online = flags[i],
          ];
          peers.sort((p1, p2) => PeerSortType.compareStatus(p1.online, p2.online));
          final firstOffline = peers.indexWhere((p) => !p.online);
          if (firstOffline >= 0) {
            expect(peers.sublist(0, firstOffline).every((p) => p.online), isTrue);
            expect(peers.sublist(firstOffline).every((p) => !p.online), isTrue);
          }
        },
        runs: 100,
      );
    });

    test('formatSessionRoute & qualityDelayColor invariants', () {
      expect(formatSessionRoute(direct: null, streamType: 'TCP'), isNull);
      expect(formatSessionRoute(direct: true, streamType: 'TCP'), 'P2P Direct (TCP)');
      expect(formatSessionRoute(direct: false, streamType: 'Relay'), 'Relay (TCP)');
      expect(formatSessionRoute(direct: false, streamType: ''), 'Relay');
      expect(qualityDelayColor(null), Colors.white);
      expect(qualityDelayColor('4'), Colors.green);
      expect(qualityDelayColor('80'), Colors.orangeAccent);
      expect(qualityDelayColor('180'), Colors.redAccent);
    });

    testWidgets('QualityMonitor renders real delay at 0 fps and dash when null', (tester) async {
      final ffi = _FakeQmFFI();
      final model = _VisibleQualityMonitorModel(WeakReference(ffi));
      addTearDown(model.dispose);
      model.data.fps = '0';
      model.data.delay = '48';

      await tester.pumpWidget(MaterialApp(home: Scaffold(body: QualityMonitor(model))));
      expect(find.text('48ms'), findsOneWidget);
      model.data.delay = null;
      model.refresh();
      await tester.pump();
      expect(find.text('48ms'), findsNothing);
      expect(find.text('-'), findsAtLeastNWidgets(1));
      expect(find.text('-ms'), findsNothing);
      expectZeroFlutterErrors(tester);
    });
  });
}
