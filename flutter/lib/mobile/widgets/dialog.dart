import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/self_hosted_utils.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../models/platform_model.dart';

void _showSuccess() {
  showToast(translate("Successful"));
}

void setTemporaryPasswordLengthDialog(
    OverlayDialogManager dialogManager) async {
  List<String> lengths = ['6', '8', '10'];
  String length = await bind.mainGetOption(key: "temporary-password-length");
  var index = lengths.indexOf(length);
  if (index < 0) index = 0;
  length = lengths[index];
  dialogManager.show((setState, close, context) {
    setLength(newValue) {
      final oldValue = length;
      if (oldValue == newValue) return;
      setState(() {
        length = newValue;
      });
      bind.mainSetOption(key: "temporary-password-length", value: newValue);
      bind.mainUpdateTemporaryPassword();
      Future.delayed(Duration(milliseconds: 200), () {
        close();
        _showSuccess();
      });
    }

    return CustomAlertDialog(
      title: Text(translate("Set one-time password length")),
      content: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: lengths
              .map(
                (value) => Row(
                  children: [
                    Text(value),
                    Radio(
                        value: value, groupValue: length, onChanged: setLength),
                  ],
                ),
              )
              .toList()),
    );
  }, backDismiss: true, clickMaskDismiss: true);
}

void showServerSettings(OverlayDialogManager dialogManager,
    void Function(VoidCallback) setState) async {
  Map<String, dynamic> options = {};
  try {
    options = jsonDecode(await bind.mainGetOptions());
  } catch (e) {
    print("Invalid server config: $e");
  }
  showServerSettingsWithValue(
      ServerConfig.fromOptions(options), dialogManager, setState);
}

class ServerConfigPasteFeedback {
  final bool ok;
  final String message;

  const ServerConfigPasteFeedback({required this.ok, required this.message});
}

/// Applies clipboard text into the server settings controllers with auto-trim
/// and scheme stripping, returning localized feedback for the dialog.
ServerConfigPasteFeedback applyPastedServerConfig({
  required String? clipboardText,
  required TextEditingController idController,
  required TextEditingController relayController,
  required TextEditingController keyController,
  required RxString idServerMsg,
  required RxString relayServerMsg,
  bool allowRelay = true,
  String? appLang,
  String? systemLocale,
}) {
  final parsed = parseServerConfigText(clipboardText);
  if (parsed.errorKey == 'empty') {
    return ServerConfigPasteFeedback(
      ok: false,
      message: selfHostedText(
        'Clipboard is empty.',
        '剪贴板为空。',
        appLang: appLang,
        systemLocale: systemLocale,
      ),
    );
  }
  if (!parsed.isOk || parsed.config == null) {
    return ServerConfigPasteFeedback(
      ok: false,
      message: selfHostedText(
        'Unrecognized config format. Expected ID Server / Relay Server / Key or JSON.',
        '无法识别配置格式，请粘贴 ID 服务器 / 中继服务器 / Key 或 JSON。',
        appLang: appLang,
        systemLocale: systemLocale,
      ),
    );
  }
  final sc = parsed.config!;
  idServerMsg.value = '';
  relayServerMsg.value = '';
  idController.text = sc.idServer;
  if (allowRelay) {
    relayController.text = sc.relayServer;
  } else {
    relayController.text = '';
  }
  keyController.text = sc.key;
  if (sc.idServer.isEmpty) {
    idServerMsg.value = selfHostedText(
      'ID Server is required',
      '请填写 ID 服务器',
      appLang: appLang,
      systemLocale: systemLocale,
    );
    return ServerConfigPasteFeedback(
      ok: false,
      message: selfHostedText(
        'Parsed partial config, but ID Server is missing.',
        '已填入部分配置，但缺少 ID 服务器地址。',
        appLang: appLang,
        systemLocale: systemLocale,
      ),
    );
  }
  return ServerConfigPasteFeedback(
    ok: true,
    message: selfHostedText(
      'Config pasted. Review and click OK to save and reconnect.',
      '已自动填入配置，确认后点击确定保存并重连。',
      appLang: appLang,
      systemLocale: systemLocale,
    ),
  );
}

class ServerSettingsDialogView extends StatefulWidget {
  final ServerConfig initialConfig;
  final VoidCallback onClose;
  final Future<bool> Function(
    List<TextEditingController> controllers,
    List<RxString> errMsgs,
    ServerConfig config,
  ) onSave;
  final Future<String?> Function()? readClipboard;
  final void Function(String text)? writeClipboard;
  final VoidCallback? onSaved;
  final bool? allowRelay;
  final bool? desktopLayout;
  final String? appLang;

  const ServerSettingsDialogView({
    super.key,
    required this.initialConfig,
    required this.onClose,
    required this.onSave,
    this.readClipboard,
    this.writeClipboard,
    this.onSaved,
    this.allowRelay,
    this.desktopLayout,
    this.appLang,
  });

  @override
  State<ServerSettingsDialogView> createState() =>
      _ServerSettingsDialogViewState();
}

class _ServerSettingsDialogViewState extends State<ServerSettingsDialogView> {
  late final TextEditingController _idCtrl;
  late final TextEditingController _relayCtrl;
  late final TextEditingController _keyCtrl;
  final RxString _idServerMsg = ''.obs;
  final RxString _relayServerMsg = ''.obs;

  bool _isInProgress = false;
  ServerConfigPasteFeedback? _feedback;

  bool get _allowRelay => widget.allowRelay ?? (!isIOS && !isWeb);
  bool get _isDesktopLayout => widget.desktopLayout ?? (isDesktop || isWeb);

  @override
  void initState() {
    super.initState();
    _idCtrl = TextEditingController(
      text: sanitizeServerHost(widget.initialConfig.idServer),
    );
    _relayCtrl = TextEditingController(
      text: sanitizeServerHost(widget.initialConfig.relayServer),
    );
    _keyCtrl = TextEditingController(
      text: sanitizeServerKey(widget.initialConfig.key),
    );
  }

  @override
  void dispose() {
    _idCtrl.dispose();
    _relayCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  String _text(String en, String zh) =>
      selfHostedText(en, zh, appLang: widget.appLang);

  String _tr(String key, String fallbackEn, String fallbackZh) {
    try {
      return translate(key);
    } catch (_) {
      return _text(fallbackEn, fallbackZh);
    }
  }

  Future<void> _handlePasteConfig() async {
    String? raw;
    if (widget.readClipboard != null) {
      raw = await widget.readClipboard!();
    } else {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      raw = data?.text;
    }
    if (!mounted) return;
    final feedback = applyPastedServerConfig(
      clipboardText: raw,
      idController: _idCtrl,
      relayController: _relayCtrl,
      keyController: _keyCtrl,
      idServerMsg: _idServerMsg,
      relayServerMsg: _relayServerMsg,
      allowRelay: _allowRelay,
      appLang: widget.appLang,
    );
    setState(() {
      _feedback = feedback;
    });
  }

  void _handleExportConfig() {
    final encoded = ServerConfig(
      idServer: sanitizeServerHost(_idCtrl.text),
      relayServer: sanitizeServerHost(_relayCtrl.text),
      key: sanitizeServerKey(_keyCtrl.text),
    ).encode();
    if (widget.writeClipboard != null) {
      widget.writeClipboard!(encoded);
    } else {
      Clipboard.setData(ClipboardData(text: encoded));
      showToast(_tr(
        'Export server configuration successfully',
        'Export server configuration successfully',
        '导出服务器配置成功',
      ));
    }
    setState(() {
      _feedback = ServerConfigPasteFeedback(
        ok: true,
        message: _text(
          'Server config copied to clipboard.',
          '服务器配置已复制到剪贴板。',
        ),
      );
    });
  }

  Future<void> _submit() async {
    if (_isInProgress) return;
    final sanitizedId = sanitizeServerHost(_idCtrl.text);
    final sanitizedRelay =
        _allowRelay ? sanitizeServerHost(_relayCtrl.text) : '';
    final sanitizedKey = sanitizeServerKey(_keyCtrl.text);
    _idCtrl.text = sanitizedId;
    if (_allowRelay) {
      _relayCtrl.text = sanitizedRelay;
    }
    _keyCtrl.text = sanitizedKey;

    setState(() {
      _isInProgress = true;
      _feedback = null;
    });
    final ok = await widget.onSave(
      [_idCtrl, _relayCtrl, _keyCtrl],
      [_idServerMsg, _relayServerMsg],
      ServerConfig(
        idServer: sanitizedId,
        relayServer: sanitizedRelay,
        key: sanitizedKey,
      ),
    );
    if (!mounted) return;
    setState(() {
      _isInProgress = false;
      if (!ok &&
          _idServerMsg.value.isEmpty &&
          _relayServerMsg.value.isEmpty) {
        _feedback = ServerConfigPasteFeedback(
          ok: false,
          message: _text(
            'Failed to validate server configuration.',
            '服务器配置校验失败，请检查地址后重试。',
          ),
        );
      }
    });
    if (ok) {
      widget.onClose();
      widget.onSaved?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    return buildServerSettingsAlertDialog(
      context: context,
      idCtrl: _idCtrl,
      relayCtrl: _relayCtrl,
      keyCtrl: _keyCtrl,
      idServerMsg: _idServerMsg,
      relayServerMsg: _relayServerMsg,
      allowRelay: _allowRelay,
      desktopLayout: _isDesktopLayout,
      isInProgress: _isInProgress,
      feedback: _feedback,
      onPasteConfig: _handlePasteConfig,
      onExportConfig: _handleExportConfig,
      onCancel: widget.onClose,
      onSubmit: _submit,
      onFieldEdited: () {
        if (_feedback != null) {
          setState(() => _feedback = null);
        }
      },
      appLang: widget.appLang,
    );
  }
}

CustomAlertDialog buildServerSettingsAlertDialog({
  required BuildContext context,
  required TextEditingController idCtrl,
  required TextEditingController relayCtrl,
  required TextEditingController keyCtrl,
  required RxString idServerMsg,
  required RxString relayServerMsg,
  required bool allowRelay,
  required bool desktopLayout,
  required bool isInProgress,
  required ServerConfigPasteFeedback? feedback,
  required VoidCallback onPasteConfig,
  required VoidCallback onExportConfig,
  required VoidCallback onCancel,
  required VoidCallback onSubmit,
  required VoidCallback onFieldEdited,
  String? appLang,
}) {
  const double labelWidth = 112.0;
  const double labelSpacing = 10.0;
  final tokens = MacGlassTokens.of(context);
  final viewportWidth = MediaQuery.maybeSizeOf(context)?.width ?? 800.0;
  final availableContentWidth =
      (viewportWidth - 80.0 - MyTheme.dialogPadding * 2).clamp(0.0, 500.0);
  final minDialogWidth =
      (desktopLayout ? 500.0 : 280.0).clamp(0.0, availableContentWidth);
  final useInlineLabels = desktopLayout && availableContentWidth >= 340.0;
  final hintStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
    color: tokens.inkMuted,
    height: 1.35,
  );
  String text(String en, String zh) =>
      selfHostedText(en, zh, appLang: appLang);
  String tr(String key, String fallbackEn, String fallbackZh) {
    try {
      return translate(key);
    } catch (_) {
      return text(fallbackEn, fallbackZh);
    }
  }

  Widget buildField(
    String label,
    TextEditingController controller,
    String errorMsg, {
    String? hintText,
    bool autofocus = false,
    ValueChanged<String>? onChanged,
  }) {
    if (useInlineLabels) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: labelWidth,
            child: Text(label),
          ),
          const SizedBox(width: labelSpacing),
          Expanded(
            child: serverSettingsTextFormField(
              label: label,
              controller: controller,
              errorMsg: errorMsg,
              hintText: hintText,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
              showLabelText: false,
              autofocus: autofocus,
              onChanged: onChanged,
            ).workaroundFreezeLinuxMint(),
          ),
        ],
      );
    }

    return serverSettingsTextFormField(
      label: label,
      controller: controller,
      errorMsg: errorMsg,
      hintText: hintText,
      autofocus: autofocus,
      onChanged: onChanged,
    ).workaroundFreezeLinuxMint();
  }

  return CustomAlertDialog(
    title: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        Text(tr('ID/Relay Server', 'ID/Relay Server', 'ID/中继服务器')),
        Wrap(
          spacing: 4,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: isInProgress ? null : onPasteConfig,
              icon: const Icon(Icons.content_paste_rounded, size: 15),
              label: Text(text('Paste Config', '粘贴配置')),
              style: OutlinedButton.styleFrom(
                foregroundColor: MyTheme.accent,
                backgroundColor: tokens.recessedFill,
                disabledForegroundColor: tokens.inkMuted,
                side: BorderSide(color: tokens.hairlineStrong),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                minimumSize: const Size(0, 32),
                visualDensity: VisualDensity.compact,
              ),
            ),
            MacIconButton(
              icon: Icons.copy_rounded,
              tooltip: tr(
                'Export Server Config',
                'Export Server Config',
                '导出服务器配置',
              ),
              size: 30,
              iconSize: 16,
              color: tokens.inkSecondary,
              onPressed: isInProgress ? null : onExportConfig,
            ),
          ],
        ),
      ],
    ),
    content: ConstrainedBox(
      constraints: BoxConstraints(minWidth: minDialogWidth),
      child: Form(
        child: Obx(() => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                buildField(
                  tr('ID Server', 'ID Server', 'ID 服务器'),
                  idCtrl,
                  idServerMsg.value,
                  hintText: 'rd.example.com',
                  autofocus: true,
                  onChanged: (_) {
                    if (idServerMsg.value.isNotEmpty) {
                      idServerMsg.value = '';
                    }
                    onFieldEdited();
                  },
                ),
                const SizedBox(height: 10),
                if (allowRelay) ...[
                  buildField(
                    tr('Relay Server', 'Relay Server', '中继服务器'),
                    relayCtrl,
                    relayServerMsg.value,
                    hintText: 'rd.example.com',
                    onChanged: (_) {
                      if (relayServerMsg.value.isNotEmpty) {
                        relayServerMsg.value = '';
                      }
                      onFieldEdited();
                    },
                  ),
                  const SizedBox(height: 10),
                ],
                buildField(
                  'Key',
                  keyCtrl,
                  '',
                  hintText: text('Ed25519 public key', 'Ed25519 公钥'),
                  onChanged: (_) => onFieldEdited(),
                ),
                const SizedBox(height: 14),
                Text(
                  text(
                    'Paste 3-line config from deploy.sh or JSON. Spaces and http(s):// are stripped automatically.',
                    '支持粘贴 deploy.sh 输出的三行配置或 JSON，自动去除首尾空格与 http(s):// 前缀。',
                  ),
                  style: hintStyle,
                ),
                if (feedback != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: tokens.recessedFill,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: tokens.hairlineStrong),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          feedback.ok
                              ? Icons.check_circle_outline_rounded
                              : Icons.error_outline_rounded,
                          size: 15,
                          color: feedback.ok
                              ? kColorStatusReady
                              : kColorStatusError,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            feedback.message,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: feedback.ok
                                  ? FontWeight.w400
                                  : FontWeight.w500,
                              color: tokens.inkPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (isInProgress)
                  const Padding(
                    padding: EdgeInsets.only(top: 10),
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
              ],
            )),
      ),
    ),
    actions: [
      dialogButton(
        'Cancel',
        onPressed: isInProgress ? null : onCancel,
        isOutline: true,
      ),
      dialogButton(
        'OK',
        onPressed: isInProgress ? null : onSubmit,
      ),
    ],
    onSubmit: isInProgress ? null : onSubmit,
    onCancel: isInProgress ? null : onCancel,
  );
}

void showServerSettingsWithValue(
    ServerConfig serverConfig,
    OverlayDialogManager dialogManager,
    void Function(VoidCallback)? upSetState) {
  dialogManager.show((_, close, __) {
    return ServerSettingsDialogView(
      initialConfig: serverConfig,
      onClose: close,
      onSave: setServerConfig,
      onSaved: () {
        showToast(translate('Successful'));
        upSetState?.call(() {});
      },
    );
  });
}

TextFormField serverSettingsTextFormField({
  required String label,
  required TextEditingController controller,
  required String errorMsg,
  String? Function(String?)? validator,
  bool autofocus = false,
  bool showLabelText = true,
  String? hintText,
  EdgeInsetsGeometry? contentPadding,
  ValueChanged<String>? onChanged,
}) {
  return TextFormField(
    controller: controller,
    decoration: InputDecoration(
      labelText: showLabelText ? label : null,
      hintText: hintText,
      errorText: errorMsg.isEmpty ? null : errorMsg,
      contentPadding: contentPadding,
    ),
    validator: validator,
    autofocus: autofocus,
    onChanged: onChanged,
    keyboardType: TextInputType.visiblePassword,
    textCapitalization: TextCapitalization.none,
    autocorrect: false,
    enableSuggestions: false,
    smartDashesType: SmartDashesType.disabled,
    smartQuotesType: SmartQuotesType.disabled,
    enableIMEPersonalizedLearning: false,
    spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
  );
}

void setPrivacyModeDialog(
  OverlayDialogManager dialogManager,
  List<TToggleMenu> privacyModeList,
  RxString privacyModeState,
) async {
  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    return CustomAlertDialog(
      title: Text(translate('Privacy mode')),
      content: Column(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: privacyModeList
              .map((value) => CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                    title: value.child,
                    value: value.value,
                    onChanged: value.onChanged,
                  ))
              .toList()),
    );
  }, backDismiss: true, clickMaskDismiss: true);
}
