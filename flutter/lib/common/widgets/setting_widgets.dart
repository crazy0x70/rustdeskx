import 'package:debounce_throttle/debounce_throttle.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

/// Apple macOS 26 Tahoe horizontal white Liquid Glass capsule slider thumb.
class _LiquidCapsuleSliderThumbShape extends SliderComponentShape {
  const _LiquidCapsuleSliderThumbShape({required this.isDark});

  static const double _baseWidth = 22.0;
  static const double _baseHeight = 14.0;

  final bool isDark;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) {
    return const Size(_baseWidth, _baseHeight);
  }

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final canvas = context.canvas;
    final enabledT = enableAnimation.value.clamp(0.0, 1.0);
    final activeT = activationAnimation.value.clamp(0.0, 1.0);
    final thumbWidth = _baseWidth + 2.0 * activeT;
    final rect = Rect.fromCenter(
      center: center,
      width: thumbWidth,
      height: _baseHeight,
    );
    final rrect = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(_baseHeight * 0.5),
    );

    // Subtle ambient contact shadow underneath the white capsule thumb.
    if (enabledT > 0.01) {
      final shadowPaint = Paint()
        ..color = (isDark ? const Color(0xFF000000) : const Color(0xFF0F172A))
            .withOpacity((isDark ? 0.32 : 0.16) * enabledT)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5);
      canvas.drawRRect(rrect.shift(const Offset(0, 1.0)), shadowPaint);
    }

    // Crisp white Liquid Glass capsule fill.
    final fillColor = Color.lerp(
      sliderTheme.disabledThumbColor ?? const Color(0x99FFFFFF),
      sliderTheme.thumbColor ?? const Color(0xFFFFFFFF),
      enabledT,
    )!;
    canvas.drawRRect(rrect, Paint()..color = fillColor);

    // Structural hairline rim so the white pill stays crisp on Clean-White cards.
    final rimColor = (isDark
            ? const Color(0xFF000000)
            : const Color(0xFF0F172A))
        .withOpacity((isDark ? 0.22 : 0.14) * (0.45 + 0.55 * enabledT));
    canvas.drawRRect(
      rrect.deflate(0.375),
      Paint()
        ..color = rimColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.75,
    );
  }
}

SliderThemeData _macSliderTheme(BuildContext context) {
  final tokens = MacGlassTokens.of(context);
  final reduceTransparency = shouldReduceGlassTransparency(context);
  return SliderTheme.of(context).copyWith(
    trackHeight: 4.0,
    trackShape: const RoundedRectSliderTrackShape(),
    activeTrackColor: MyTheme.accent,
    inactiveTrackColor:
        reduceTransparency ? tokens.hairlineStrong : tokens.glassTrackFill,
    disabledActiveTrackColor: MyTheme.accent.withOpacity(0.35),
    disabledInactiveTrackColor: tokens.hairline,
    thumbColor: const Color(0xFFFFFFFF),
    disabledThumbColor: tokens.cardSolid.withOpacity(0.65),
    thumbShape: _LiquidCapsuleSliderThumbShape(isDark: tokens.isDark),
    overlayColor: MyTheme.accent.withOpacity(0.10),
    overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
    tickMarkShape: SliderTickMarkShape.noTickMark,
  );
}

customImageQualityWidget(
    {required double initQuality,
    required double initFps,
    required Function(double)? setQuality,
    required Function(double)? setFps,
    required bool showFps,
    required bool showMoreQuality,
    Function(double)? onQualitySlide,
    Function(double)? onFpsSlide}) {
  if (initQuality < kMinQuality ||
      initQuality > (showMoreQuality ? kMaxMoreQuality : kMaxQuality)) {
    initQuality = kDefaultQuality;
  }
  if (initFps < kMinFps || initFps > kMaxFps) {
    initFps = kDefaultFps;
  }
  final qualityValue = initQuality.obs;
  final fpsValue = initFps.obs;

  final RxBool moreQualityChecked = RxBool(qualityValue.value > kMaxQuality);
  final debouncerQuality = Debouncer<double>(
    const Duration(milliseconds: 300),
    onChanged: setQuality,
    initialValue: qualityValue.value,
  );
  final debouncerFps = Debouncer<double>(
    const Duration(milliseconds: 300),
    onChanged: setFps,
    initialValue: fpsValue.value,
  );

  onMoreChanged(bool? value) {
    if (value == null) return;
    moreQualityChecked.value = value;
    if (!value && qualityValue.value > 100) {
      qualityValue.value = 100;
      onQualitySlide?.call(qualityValue.value);
    }
    debouncerQuality.value = qualityValue.value;
  }

  return Builder(builder: (context) {
    final tokens = MacGlassTokens.of(context);
    final valueStyle = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w600,
      color: tokens.inkPrimary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final labelStyle = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w500,
      color: tokens.inkSecondary,
    );

    return SliderTheme(
      data: _macSliderTheme(context),
      child: Column(
        children: [
          Obx(() => Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: Slider(
                      value: qualityValue.value,
                      min: kMinQuality,
                      max: moreQualityChecked.value
                          ? kMaxMoreQuality
                          : kMaxQuality,
                      divisions: moreQualityChecked.value
                          ? ((kMaxMoreQuality - kMinQuality) / 10).round()
                          : ((kMaxQuality - kMinQuality) / 5).round(),
                      onChanged: setQuality == null
                          ? null
                          : (double value) async {
                              qualityValue.value = value;
                              onQualitySlide?.call(qualityValue.value);
                              debouncerQuality.value = value;
                            },
                    ),
                  ),
                  Expanded(
                    flex: 1,
                    child: Text(
                      '${qualityValue.value.round()}%',
                      style: valueStyle,
                    ),
                  ),
                  Expanded(
                    flex: isMobile ? 2 : 1,
                    child: Text(
                      translate('Bitrate'),
                      style: labelStyle,
                    ),
                  ),
                  // mobile doesn't have enough space
                  if (showMoreQuality && !isMobile)
                    Expanded(
                      flex: 1,
                      child: Row(
                        children: [
                          Checkbox(
                            value: moreQualityChecked.value,
                            onChanged: onMoreChanged,
                          ),
                          Expanded(
                            child: Text(
                              translate('More'),
                              style: labelStyle,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              )),
          if (showMoreQuality && isMobile)
            Obx(() => Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Checkbox(
                          value: moreQualityChecked.value,
                          onChanged: onMoreChanged,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        translate('More'),
                        style: labelStyle,
                      ),
                    ),
                  ],
                )),
          if (showFps)
            Obx(() => Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: Slider(
                        value: fpsValue.value,
                        min: kMinFps,
                        max: kMaxFps,
                        divisions: ((kMaxFps - kMinFps) / 5).round(),
                        onChanged: setFps == null
                            ? null
                            : (double value) async {
                                fpsValue.value = value;
                                onFpsSlide?.call(fpsValue.value);
                                debouncerFps.value = value;
                              },
                      ),
                    ),
                    Expanded(
                      flex: 1,
                      child: Text(
                        '${fpsValue.value.round()}',
                        style: valueStyle,
                      ),
                    ),
                    Expanded(
                      flex: 2,
                      child: Text(
                        translate('FPS'),
                        style: labelStyle,
                      ),
                    ),
                  ],
                )),
        ],
      ),
    );
  });
}

customImageQualitySetting() {
  final qualityKey = 'custom_image_quality';
  final fpsKey = 'custom-fps';

  final initQuality =
      (double.tryParse(bind.mainGetUserDefaultOption(key: qualityKey)) ??
          kDefaultQuality);
  final isQuanlityFixed = isOptionFixed(qualityKey);
  final initFps =
      (double.tryParse(bind.mainGetUserDefaultOption(key: fpsKey)) ??
          kDefaultFps);
  final isFpsFixed = isOptionFixed(fpsKey);

  return customImageQualityWidget(
      initQuality: initQuality,
      initFps: initFps,
      setQuality: isQuanlityFixed
          ? null
          : (v) {
              bind.mainSetUserDefaultOption(
                  key: qualityKey, value: v.toString());
            },
      setFps: isFpsFixed
          ? null
          : (v) {
              bind.mainSetUserDefaultOption(key: fpsKey, value: v.toString());
            },
      showFps: true,
      showMoreQuality: true);
}

List<(String, String)> otherDefaultSettings() {
  List<(String, String)> v = [
    ('View Mode', kOptionViewOnly),
    if ((isDesktop || isWebDesktop))
      ('show_monitors_tip', kKeyShowMonitorsToolbar),
    if ((isDesktop || isWebDesktop))
      ('Collapse toolbar', kOptionCollapseToolbar),
    ('Show remote cursor', kOptionShowRemoteCursor),
    ('Follow remote cursor', kOptionFollowRemoteCursor),
    ('Follow remote window focus', kOptionFollowRemoteWindow),
    if ((isDesktop || isWebDesktop)) ('Zoom cursor', kOptionZoomCursor),
    ('Show quality monitor', kOptionShowQualityMonitor),
    ('Mute', kOptionDisableAudio),
    if (isDesktop) ('Enable file copy and paste', kOptionEnableFileCopyPaste),
    ('Disable clipboard', kOptionDisableClipboard),
    ('Lock after session end', kOptionLockAfterSessionEnd),
    ('Privacy mode', kOptionPrivacyMode),
    ('True color (4:4:4)', kOptionI444),
    ('Reverse mouse wheel', kKeyReverseMouseWheel),
    ('swap-left-right-mouse', kOptionSwapLeftRightMouse),
    if (isDesktop)
      (
        'Show displays as individual windows',
        kKeyShowDisplaysAsIndividualWindows
      ),
    if (isDesktop)
      (
        'Use all my displays for the remote session',
        kKeyUseAllMyDisplaysForTheRemoteSession
      ),
    ('Keep terminal sessions on disconnect', kOptionTerminalPersistent),
    (
      'Allow terminal apps to copy to clipboard',
      kOptionAllowTerminalClipboardWrite
    ),
  ];

  return v;
}

String getOtherDefaultSettingOption(String key) {
  if (key == kOptionAllowTerminalClipboardWrite) {
    return bind.mainGetLocalOption(key: key);
  }
  return bind.mainGetUserDefaultOption(key: key);
}

Future<void> setOtherDefaultSettingOption(String key, String value) {
  if (key == kOptionAllowTerminalClipboardWrite) {
    return bind.mainSetLocalOption(
      key: key,
      value: value == kTerminalClipboardWriteAllowed
          ? kTerminalClipboardWriteAllowed
          : kTerminalClipboardWriteDenied,
    );
  }
  return bind.mainSetUserDefaultOption(key: key, value: value);
}

bool isOtherDefaultSettingReadOnly(String key) =>
    isOptionFixed(key) ||
    (key == kOptionAllowTerminalClipboardWrite && bind.isDisableSettings());

class TrackpadSpeedWidget extends StatefulWidget {
  final SimpleWrapper<int> value;
  // If null, no debouncer will be applied.
  final Function(int)? onDebouncer;
  final ValueChanged<String>? onTextChanged;
  // IME actions call TextField.onSubmitted without reaching the dialog's
  // raw Enter handler, so the dialog needs a separate submission callback.
  final ValueChanged<String>? onTextSubmitted;

  TrackpadSpeedWidget({
    Key? key,
    required this.value,
    this.onDebouncer,
    this.onTextChanged,
    this.onTextSubmitted,
  }) : super(key: key);

  @override
  TrackpadSpeedWidgetState createState() => TrackpadSpeedWidgetState();
}

class TrackpadSpeedWidgetState extends State<TrackpadSpeedWidget> {
  final TextEditingController _controller = TextEditingController();
  late final Debouncer<int> debouncerSpeed;

  set value(int v) => widget.value.value = v;
  int get value => widget.value.value;

  void updateValue(int newValue) {
    setState(() {
      value = newValue.clamp(kMinTrackpadSpeed, kMaxTrackpadSpeed);
      // Scale the trackpad speed value to a percentage for display purposes.
      _controller.text = value.toString();
      if (widget.onDebouncer != null) {
        debouncerSpeed.setValue(value);
      }
    });
    widget.onTextChanged?.call(_controller.text);
  }

  void updateTextValue(String text) {
    widget.onTextChanged?.call(text);
    final newValue = int.tryParse(text);
    if (newValue == null ||
        newValue < kMinTrackpadSpeed ||
        newValue > kMaxTrackpadSpeed) {
      return;
    }
    setState(() => value = newValue);
  }

  void submitTextValue(String text) {
    final onTextSubmitted = widget.onTextSubmitted;
    if (onTextSubmitted != null) {
      onTextSubmitted(text);
      return;
    }
    if (widget.onTextChanged != null) {
      return;
    }
    final newValue = int.tryParse(text);
    if (newValue == null) {
      return;
    }
    updateValue(newValue);
  }

  @override
  void initState() {
    super.initState();
    debouncerSpeed = Debouncer<int>(
      const Duration(milliseconds: 1000),
      onChanged: widget.onDebouncer,
      initialValue: widget.value.value,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    if (_controller.text.isEmpty) {
      _controller.text = value.toString();
    }
    return SliderTheme(
      data: _macSliderTheme(context),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Slider(
              value: value.toDouble(),
              min: kMinTrackpadSpeed.toDouble(),
              max: kMaxTrackpadSpeed.toDouble(),
              divisions:
                  ((kMaxTrackpadSpeed - kMinTrackpadSpeed) / 10).round(),
              onChanged: (double v) => updateValue(v.round()),
            ),
          ),
          Expanded(
            flex: 1,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 60),
                    child: TextField(
                      controller: _controller,
                      keyboardType: TextInputType.number,
                      textAlign: TextAlign.center,
                      onChanged: updateTextValue,
                      onSubmitted: submitTextValue,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: tokens.inkPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: tokens.recessedFill,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 7.0,
                          horizontal: 8.0,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(9),
                          borderSide: BorderSide(color: tokens.hairlineStrong),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(9),
                          borderSide: BorderSide(color: tokens.hairlineStrong),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(9),
                          borderSide: const BorderSide(
                            color: MyTheme.accent,
                            width: 1.4,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '%',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: tokens.inkSecondary,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
