import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/mobile/widgets/dialog.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('server settings text fields preserve literal input',
      (tester) async {
    final controller = TextEditingController(text: 'AbCdR1c1E=');
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: serverSettingsTextFormField(
          label: 'Key',
          controller: controller,
          errorMsg: '',
          autofocus: true,
        ),
      ),
    ));

    final textField = tester.widget<TextField>(find.byType(TextField));

    expect(textField.controller, controller);
    expect(textField.autofocus, isTrue);
    expect(textField.keyboardType, TextInputType.visiblePassword);
    expect(textField.textCapitalization, TextCapitalization.none);
    expect(textField.autocorrect, isFalse);
    expect(textField.enableSuggestions, isFalse);
    expect(textField.smartDashesType, SmartDashesType.disabled);
    expect(textField.smartQuotesType, SmartQuotesType.disabled);
    expect(textField.enableIMEPersonalizedLearning, isFalse);
    expect(
      textField.spellCheckConfiguration,
      const SpellCheckConfiguration.disabled(),
    );
  });

  test('ServerConfig encodes and decodes host/relay/key without api field', () {
    final config = ServerConfig(
      idServer: '1.2.3.4',
      relayServer: '1.2.3.4',
      key: 'pub-key',
    );
    final encoded = config.encode();
    final rawJson = utf8.decode(
      base64Url.decode(base64Url.normalize(encoded.split('').reversed.join())),
    );
    final decodedMap = jsonDecode(rawJson) as Map<String, dynamic>;
    expect(decodedMap, {
      'host': '1.2.3.4',
      'relay': '1.2.3.4',
      'key': 'pub-key',
    });
    expect(decodedMap.containsKey('api'), isFalse);

    final decoded = ServerConfig.decode(encoded);
    expect(decoded.idServer, '1.2.3.4');
    expect(decoded.relayServer, '1.2.3.4');
    expect(decoded.key, 'pub-key');

    final fromOptions = ServerConfig.fromOptions({
      'custom-rendezvous-server': '1.2.3.4',
      'relay-server': '1.2.3.4',
      'key': 'pub-key',
    });
    expect(fromOptions.idServer, '1.2.3.4');
    expect(fromOptions.relayServer, '1.2.3.4');
    expect(fromOptions.key, 'pub-key');
  });

  test('PeerTabIndex only exposes self-hosted tabs', () {
    expect(
      PeerTabIndex.values,
      const [PeerTabIndex.recent, PeerTabIndex.fav, PeerTabIndex.lan],
    );
  });
}
