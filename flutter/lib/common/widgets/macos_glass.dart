import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/main.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';

/// Calibrated Apple macOS 26 Tahoe continuous-curvature squircle geometry.
///
/// Uses Flutter's [ContinuousRectangleBorder] scaled by `2.1` so the visual
/// corner tangent matches AppKit's `CALayerCornerCurve.continuous` /
/// `NSGlassEffectView.cornerRadius`.
OutlinedBorder liquidSquircle(
  double radius, {
  BorderSide side = BorderSide.none,
}) {
  final effectiveRadius = radius <= 0 ? 0.0 : radius * 2.1;
  return ContinuousRectangleBorder(
    borderRadius: BorderRadius.circular(effectiveRadius),
    side: side,
  );
}

/// Returns true when the user has enabled accessibility modes that should
/// replace translucent Liquid Glass with clean opaque high-legibility surfaces.
bool shouldReduceGlassTransparency(BuildContext context) {
  final media = MediaQuery.maybeOf(context);
  if (media == null) return false;
  return media.accessibleNavigation || media.highContrast;
}

bool _shouldDisableGlassMotion(BuildContext context) {
  return MediaQuery.maybeOf(context)?.disableAnimations == true;
}

/// Design tokens for RustDeskX's Apple macOS 26 Tahoe Liquid Glass navigation
/// layer and crisp opaque Clean-White / Dark Content-Layer surfaces.
@immutable
class MacGlassTokens {
  const MacGlassTokens({
    required this.isDark,
    required this.windowTint,
    required this.sidebarFill,
    required this.workspaceFill,
    required this.cardFill,
    required this.cardSolid,
    required this.recessedFill,
    required this.studioFill,
    required this.hairline,
    required this.hairlineStrong,
    required this.specularTop,
    required this.inkPrimary,
    required this.inkSecondary,
    required this.inkMuted,
    required this.hoverFill,
    required this.cardShadows,
    required this.pillShadow,
    required this.dialogShadows,
    this.glassIslandFill = const Color(0xC2F7F9FC),
    this.glassIslandNativeVeil = const Color(0x3DFFFFFF),
    this.glassIslandOpaqueFill = const Color(0xFFF6F8FC),
    this.glassSidebarWellFill = const Color(0x78FFFFFF),
    this.glassBarFill = const Color(0xC8FFFFFF),
    this.glassPillFill = const Color(0xF5FFFFFF),
    this.glassTrackFill = const Color(0x140F172A),
    this.glassFloatingShadows = const [
      BoxShadow(
        color: Color(0x140F172A),
        blurRadius: 20,
        offset: Offset(0, 6),
      ),
      BoxShadow(
        color: Color(0x080F172A),
        blurRadius: 4,
        offset: Offset(0, 1),
      ),
    ],
  });

  final bool isDark;
  final Color windowTint;
  final Color sidebarFill;
  final Color workspaceFill;
  final Color cardFill;
  final Color cardSolid;
  final Color recessedFill;
  final Color studioFill;
  final Color hairline;
  final Color hairlineStrong;
  final Color specularTop;
  final Color inkPrimary;
  final Color inkSecondary;
  final Color inkMuted;
  final Color hoverFill;
  final List<BoxShadow> cardShadows;
  final List<BoxShadow> pillShadow;
  final List<BoxShadow> dialogShadows;
  final Color glassIslandFill;
  final Color glassIslandNativeVeil;
  final Color glassIslandOpaqueFill;
  final Color glassSidebarWellFill;
  final Color glassBarFill;
  final Color glassPillFill;
  final Color glassTrackFill;
  final List<BoxShadow> glassFloatingShadows;

  static const MacGlassTokens light = MacGlassTokens(
    isDark: false,
    windowTint: Color(0xD8F4F6FA),
    sidebarFill: Color(0xC2F7F9FC),
    workspaceFill: Color(0xF5FAFBFD),
    cardFill: Color(0xEBFFFFFF),
    cardSolid: Color(0xFFFFFFFF),
    recessedFill: Color(0xFFF1F4F9),
    studioFill: Color(0xFFF3F6FB),
    hairline: Color(0x120F172A),
    hairlineStrong: Color(0x1E0F172A),
    specularTop: Color(0xCCFFFFFF),
    inkPrimary: Color(0xFF0F172A),
    inkSecondary: Color(0xFF64748B),
    inkMuted: Color(0xFF94A3B8),
    hoverFill: Color(0x0B0F172A),
    cardShadows: [
      BoxShadow(
        color: Color(0x060F172A),
        blurRadius: 6,
        offset: Offset(0, 1),
      ),
    ],
    pillShadow: [
      BoxShadow(
        color: Color(0x140F172A),
        blurRadius: 6,
        offset: Offset(0, 1),
      ),
    ],
    dialogShadows: [
      BoxShadow(
        color: Color(0x1A0F172A),
        blurRadius: 32,
        offset: Offset(0, 12),
      ),
      BoxShadow(
        color: Color(0x0A0F172A),
        blurRadius: 8,
        offset: Offset(0, 2),
      ),
    ],
    glassIslandFill: Color(0xBDF7F9FC),
    glassIslandNativeVeil: Color(0x3DFFFFFF),
    glassIslandOpaqueFill: Color(0xFFF6F8FC),
    glassSidebarWellFill: Color(0x78FFFFFF),
    glassBarFill: Color(0xC6FFFFFF),
    glassPillFill: Color(0xF5FFFFFF),
    glassTrackFill: Color(0x120F172A),
    glassFloatingShadows: [
      BoxShadow(
        color: Color(0x140F172A),
        blurRadius: 20,
        offset: Offset(0, 6),
      ),
      BoxShadow(
        color: Color(0x080F172A),
        blurRadius: 4,
        offset: Offset(0, 1),
      ),
    ],
  );

  static const MacGlassTokens dark = MacGlassTokens(
    isDark: true,
    windowTint: Color(0xDC13161D),
    sidebarFill: Color(0xC2181B23),
    workspaceFill: Color(0xF51A1D25),
    cardFill: Color(0xE6222631),
    cardSolid: Color(0xFF222631),
    recessedFill: Color(0xFF14171F),
    studioFill: Color(0xFF1E222C),
    hairline: Color(0x18FFFFFF),
    hairlineStrong: Color(0x28FFFFFF),
    specularTop: Color(0x14FFFFFF),
    inkPrimary: Color(0xFFF1F5F9),
    inkSecondary: Color(0xFF94A3B8),
    inkMuted: Color(0xFF64748B),
    hoverFill: Color(0x12FFFFFF),
    cardShadows: [
      BoxShadow(
        color: Color(0x24000000),
        blurRadius: 6,
        offset: Offset(0, 1),
      ),
    ],
    pillShadow: [
      BoxShadow(
        color: Color(0x40000000),
        blurRadius: 8,
        offset: Offset(0, 2),
      ),
    ],
    dialogShadows: [
      BoxShadow(
        color: Color(0x5C000000),
        blurRadius: 36,
        offset: Offset(0, 14),
      ),
      BoxShadow(
        color: Color(0x2E000000),
        blurRadius: 8,
        offset: Offset(0, 2),
      ),
    ],
    glassIslandFill: Color(0xBA181C26),
    glassIslandNativeVeil: Color(0x2E181B24),
    glassIslandOpaqueFill: Color(0xFF1B1F29),
    glassSidebarWellFill: Color(0x52121620),
    glassBarFill: Color(0xBC1D212D),
    glassPillFill: Color(0xEB2A303E),
    glassTrackFill: Color(0x520D1018),
    glassFloatingShadows: [
      BoxShadow(
        color: Color(0x42000000),
        blurRadius: 22,
        offset: Offset(0, 8),
      ),
      BoxShadow(
        color: Color(0x24000000),
        blurRadius: 4,
        offset: Offset(0, 1),
      ),
    ],
  );

  static MacGlassTokens of(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }
}

/// Renders a crisp 135° optical directional specular rim along either a
/// [ContinuousRectangleBorder] or [StadiumBorder], plus an optional restrained
/// achromatic pointer-reactive sheen when animations and transparency are enabled.
class _LiquidSpecularRimPainter extends CustomPainter {
  const _LiquidSpecularRimPainter({
    required this.shape,
    required this.isDark,
    this.clearVariant = false,
    this.strokeWidth = 1.0,
    this.pointerLocal,
    this.enableSheen = true,
  });

  final ShapeBorder shape;
  final bool isDark;
  final bool clearVariant;
  final double strokeWidth;
  final Offset? pointerLocal;
  final bool enableSheen;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final rect = Offset.zero & size;
    final strokeRect = rect.deflate(strokeWidth * 0.5);
    if (strokeRect.isEmpty) return;

    final path = shape.getOuterPath(strokeRect);

    // Subtle structural hairline so edges stay crisp over light or dark surfaces.
    final baseHairlineColor = clearVariant
        ? const Color(0x29FFFFFF)
        : (isDark ? const Color(0x1EFFFFFF) : const Color(0x160F172A));
    final basePaint = Paint()
      ..color = baseHairlineColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawPath(path, basePaint);

    // 135° directional specular catchlight (top-left primary + subtle bottom-right bounce).
    final List<Color> rimColors;
    if (clearVariant) {
      rimColors = const [
        Color(0x66FFFFFF),
        Color(0x24FFFFFF),
        Color(0x12FFFFFF),
        Color(0x30FFFFFF),
      ];
    } else if (isDark) {
      rimColors = const [
        Color(0x4CFFFFFF),
        Color(0x1CFFFFFF),
        Color(0x0AFFFFFF),
        Color(0x24FFFFFF),
      ];
    } else {
      rimColors = const [
        Color(0xE0FFFFFF),
        Color(0x52FFFFFF),
        Color(0x0D0F172A),
        Color(0x38FFFFFF),
      ];
    }

    final rimPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: rimColors,
        stops: const [0.0, 0.28, 0.62, 1.0],
      ).createShader(strokeRect)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawPath(path, rimPaint);

    // Subtle pointer-reactive optical refraction sheen along the rim & glass surface.
    final pointer = pointerLocal;
    if (enableSheen && pointer != null) {
      final clipPath = shape.getOuterPath(rect);
      final sheenRadius = (size.shortestSide * 1.15).clamp(72.0, 156.0);
      final sheenRect = Rect.fromCircle(center: pointer, radius: sheenRadius);

      canvas.save();
      canvas.clipPath(clipPath);

      final surfaceAlpha = clearVariant ? 0.07 : (isDark ? 0.05 : 0.07);
      final surfaceSheen = Paint()
        ..shader = RadialGradient(
          colors: [
            Color.fromRGBO(255, 255, 255, surfaceAlpha),
            const Color(0x00FFFFFF),
          ],
          stops: const [0.0, 1.0],
        ).createShader(sheenRect)
        ..style = PaintingStyle.fill;
      canvas.drawRect(rect, surfaceSheen);

      final rimAlpha = clearVariant ? 0.42 : (isDark ? 0.30 : 0.62);
      final rimSheenRadius = (size.shortestSide * 0.85).clamp(56.0, 128.0);
      final rimSheenRect =
          Rect.fromCircle(center: pointer, radius: rimSheenRadius);
      final rimSheen = Paint()
        ..shader = RadialGradient(
          colors: [
            Color.fromRGBO(255, 255, 255, rimAlpha),
            const Color(0x00FFFFFF),
          ],
          stops: const [0.0, 1.0],
        ).createShader(rimSheenRect)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth + 0.25;
      canvas.drawPath(path, rimSheen);

      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _LiquidSpecularRimPainter oldDelegate) {
    return oldDelegate.shape != shape ||
        oldDelegate.isDark != isDark ||
        oldDelegate.clearVariant != clearVariant ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.pointerLocal != pointerLocal ||
        oldDelegate.enableSheen != enableSheen;
  }
}

/// Translucent macOS sidebar — supports both the legacy full-height rail and
/// the macOS 26 Tahoe detached floating Liquid Glass island (`floating: true`).
class MacGlassSidebar extends StatelessWidget {
  const MacGlassSidebar({
    Key? key,
    required this.child,
    this.width,
    this.padding,
    this.color,
    this.blurSigma = 24.0,
    this.showRightBorder = true,
    this.margin = EdgeInsets.zero,
    this.borderRadius = 0.0,
    this.floating = false,
  }) : super(key: key);

  final Widget child;
  final double? width;
  final EdgeInsetsGeometry? padding;
  final Color? color;
  final double blurSigma;
  final bool showRightBorder;
  final EdgeInsetsGeometry margin;
  final double borderRadius;
  final bool floating;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);

    if (floating) {
      final effectiveRadius = borderRadius > 0 ? borderRadius : 20.0;
      final shape = liquidSquircle(effectiveRadius);
      final paddedChild =
          padding != null ? Padding(padding: padding!, child: child) : child;

      Widget island;
      if (reduceTransparency) {
        island = DecoratedBox(
          decoration: ShapeDecoration(
            color: color ?? tokens.glassIslandOpaqueFill,
            shape: liquidSquircle(
              effectiveRadius,
              side: BorderSide(color: tokens.hairlineStrong, width: 1.0),
            ),
            shadows: tokens.glassFloatingShadows,
          ),
          child: ClipPath(
            clipper: ShapeBorderClipper(shape: shape),
            child: paddedChild,
          ),
        );
      } else if (isMacOS) {
        // Native NSGlassEffectView (macOS 26+) / .sidebar NSVisualEffectView
        // refracts behind this exact frame; apply only a light adaptive optical
        // veil + 135° specular rim + delicate ambient shadow.
        island = DecoratedBox(
          decoration: ShapeDecoration(
            shape: shape,
            shadows: tokens.glassFloatingShadows,
          ),
          child: ClipPath(
            clipper: ShapeBorderClipper(shape: shape),
            child: CustomPaint(
              foregroundPainter: _LiquidSpecularRimPainter(
                shape: shape,
                isDark: tokens.isDark,
                enableSheen: false,
              ),
              child: ColoredBox(
                color: color ?? tokens.glassIslandNativeVeil,
                child: paddedChild,
              ),
            ),
          ),
        );
      } else {
        island = DecoratedBox(
          decoration: ShapeDecoration(
            shape: shape,
            shadows: tokens.glassFloatingShadows,
          ),
          child: ClipPath(
            clipper: ShapeBorderClipper(shape: shape),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: CustomPaint(
                foregroundPainter: _LiquidSpecularRimPainter(
                  shape: shape,
                  isDark: tokens.isDark,
                  enableSheen: false,
                ),
                child: ColoredBox(
                  color: color ?? tokens.glassIslandFill,
                  child: paddedChild,
                ),
              ),
            ),
          ),
        );
      }

      Widget sized = width != null ? SizedBox(width: width, child: island) : island;
      if (margin != EdgeInsets.zero) {
        sized = Padding(padding: margin, child: sized);
      }
      return sized;
    }

    // Legacy docked full-height sidebar behavior (100% backward compatible).
    final Widget inner = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: reduceTransparency
            ? (color ?? tokens.glassIslandOpaqueFill)
            : (color ?? tokens.sidebarFill),
        border: showRightBorder
            ? Border(
                right: BorderSide(
                  color: tokens.hairline,
                  width: 1,
                ),
              )
            : null,
      ),
      child: child,
    );

    Widget surface = reduceTransparency
        ? inner
        : BackdropFilter(
            filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
            child: inner,
          );

    if (borderRadius > 0) {
      surface = ClipPath(
        clipper: ShapeBorderClipper(shape: liquidSquircle(borderRadius)),
        child: surface,
      );
    } else {
      surface = ClipRect(child: surface);
    }

    Widget result = SizedBox(width: width, child: surface);
    if (margin != EdgeInsets.zero) {
      result = Padding(padding: margin, child: result);
    }
    return result;
  }
}

/// Concentric `13px` continuous-squircle inset well for grouping controls inside
/// the floating Liquid Glass sidebar.
///
/// Strictly uses a subtle adaptive translucent well fill and `0.8px` hairline
/// border with **zero** [BackdropFilter] and **zero** [BoxShadow] to prevent
/// glass-on-glass stacking.
class LiquidSidebarSection extends StatelessWidget {
  const LiquidSidebarSection({
    Key? key,
    required this.child,
    this.padding = const EdgeInsets.all(12),
    this.margin,
    this.borderRadius = 13.0,
    this.backgroundColor,
    this.borderColor,
  }) : super(key: key);

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double borderRadius;
  final Color? backgroundColor;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final resolvedBg = backgroundColor ??
        (reduceTransparency ? tokens.cardSolid : tokens.glassSidebarWellFill);
    final resolvedBorder = borderColor ??
        (reduceTransparency
            ? tokens.hairlineStrong
            : (tokens.isDark
                ? const Color(0x16FFFFFF)
                : const Color(0x120F172A)));

    Widget section = DecoratedBox(
      decoration: ShapeDecoration(
        color: resolvedBg,
        shape: liquidSquircle(
          borderRadius,
          side: BorderSide(color: resolvedBorder, width: 0.8),
        ),
      ),
      child: padding != null ? Padding(padding: padding!, child: child) : child,
    );

    if (margin != null) {
      section = Padding(padding: margin!, child: section);
    }
    return section;
  }
}

/// Floating Apple Liquid Glass control bar / command dock / floating header /
/// media HUD with continuous-squircle or full-capsule geometry, 135° specular
/// rim, optional pointer-reactive optical sheen, and automatic opaque fallback.
class LiquidGlassBar extends StatefulWidget {
  const LiquidGlassBar({
    Key? key,
    required this.child,
    this.borderRadius = 22.0,
    this.capsule = false,
    this.clearVariant = false,
    this.enablePointerSheen = true,
    this.padding,
    this.margin,
    this.maxWidth,
    this.blurSigma = 24.0,
    this.backgroundColor,
    this.shadows,
    this.width,
    this.height,
  }) : super(key: key);

  final Widget child;
  final double borderRadius;
  final bool capsule;
  final bool clearVariant;
  final bool enablePointerSheen;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double? maxWidth;
  final double blurSigma;
  final Color? backgroundColor;
  final List<BoxShadow>? shadows;
  final double? width;
  final double? height;

  @override
  State<LiquidGlassBar> createState() => _LiquidGlassBarState();
}

class _LiquidGlassBarState extends State<LiquidGlassBar> {
  Offset? _pointerLocal;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final disableMotion = _shouldDisableGlassMotion(context);
    final allowSheen =
        widget.enablePointerSheen && !reduceTransparency && !disableMotion;

    final ShapeBorder shape = widget.capsule
        ? const StadiumBorder()
        : liquidSquircle(widget.borderRadius);

    final List<BoxShadow> resolvedShadows = widget.shadows ??
        (widget.clearVariant
            ? const [
                BoxShadow(
                  color: Color(0x42000000),
                  blurRadius: 20,
                  offset: Offset(0, 6),
                ),
              ]
            : tokens.glassFloatingShadows);

    final Widget paddedChild = widget.padding != null
        ? Padding(padding: widget.padding!, child: widget.child)
        : widget.child;

    Widget surface;
    if (reduceTransparency) {
      final opaqueBg = widget.backgroundColor ??
          (widget.clearVariant ? const Color(0xEB151821) : tokens.cardSolid);
      final opaqueBorder = widget.clearVariant
          ? const Color(0x36FFFFFF)
          : tokens.hairlineStrong;
      final ShapeBorder borderedShape = widget.capsule
          ? StadiumBorder(side: BorderSide(color: opaqueBorder, width: 1.0))
          : liquidSquircle(
              widget.borderRadius,
              side: BorderSide(color: opaqueBorder, width: 1.0),
            );
      surface = DecoratedBox(
        decoration: ShapeDecoration(
          color: opaqueBg,
          shape: borderedShape,
          shadows: resolvedShadows,
        ),
        child: ClipPath(
          clipper: ShapeBorderClipper(shape: shape),
          child: paddedChild,
        ),
      );
    } else {
      // Apple HIG Clear Liquid Glass uses higher transparency + 35% dark
      // dimming scrim (0x59 ≈ 35%) for guaranteed contrast over bright or dark
      // remote video.
      final Color resolvedTint = widget.backgroundColor ??
          (widget.clearVariant
              ? const Color(0x590B0E16)
              : tokens.glassBarFill);
      final double resolvedSigma =
          widget.clearVariant ? (widget.blurSigma * 0.75) : widget.blurSigma;

      surface = DecoratedBox(
        decoration: ShapeDecoration(
          shape: shape,
          shadows: resolvedShadows,
        ),
        child: ClipPath(
          clipper: ShapeBorderClipper(shape: shape),
          child: BackdropFilter(
            filter: ImageFilter.blur(
              sigmaX: resolvedSigma,
              sigmaY: resolvedSigma,
            ),
            child: CustomPaint(
              foregroundPainter: _LiquidSpecularRimPainter(
                shape: shape,
                isDark: widget.clearVariant ? true : tokens.isDark,
                clearVariant: widget.clearVariant,
                pointerLocal: allowSheen ? _pointerLocal : null,
                enableSheen: allowSheen,
              ),
              child: ColoredBox(
                color: resolvedTint,
                child: paddedChild,
              ),
            ),
          ),
        ),
      );

      if (allowSheen) {
        surface = MouseRegion(
          opaque: false,
          onHover: (event) {
            final next = event.localPosition;
            if (_pointerLocal == null || (next - _pointerLocal!).distance > 2) {
              setState(() => _pointerLocal = next);
            }
          },
          onExit: (_) {
            if (_pointerLocal != null) {
              setState(() => _pointerLocal = null);
            }
          },
          child: surface,
        );
      }
    }

    if (widget.width != null || widget.height != null) {
      surface = SizedBox(
        width: widget.width,
        height: widget.height,
        child: surface,
      );
    }

    if (widget.maxWidth != null) {
      surface = ConstrainedBox(
        constraints: BoxConstraints(maxWidth: widget.maxWidth!),
        child: surface,
      );
    }

    if (widget.margin != null) {
      surface = Padding(padding: widget.margin!, child: surface);
    }

    return surface;
  }
}

/// Full-capsule convenience wrapper over [LiquidGlassBar] for compact floating
/// action pills, command capsules, and media overlay badges.
class LiquidGlassCapsule extends StatelessWidget {
  const LiquidGlassCapsule({
    Key? key,
    required this.child,
    this.clearVariant = false,
    this.enablePointerSheen = true,
    this.padding,
    this.margin,
    this.maxWidth,
    this.blurSigma = 24.0,
    this.backgroundColor,
    this.shadows,
    this.width,
    this.height,
  }) : super(key: key);

  final Widget child;
  final bool clearVariant;
  final bool enablePointerSheen;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double? maxWidth;
  final double blurSigma;
  final Color? backgroundColor;
  final List<BoxShadow>? shadows;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    return LiquidGlassBar(
      capsule: true,
      clearVariant: clearVariant,
      enablePointerSheen: enablePointerSheen,
      padding: padding,
      margin: margin,
      maxWidth: maxWidth,
      blurSigma: blurSigma,
      backgroundColor: backgroundColor,
      shadows: shadows,
      width: width,
      height: height,
      child: child,
    );
  }
}

/// Crisp opaque Content-Layer card using continuous-squircle geometry, `1px`
/// hairline border, restrained micro-contact shadow, ZERO [BackdropFilter],
/// and zero vertical hover lift.
class MacGlassCard extends StatefulWidget {
  const MacGlassCard({
    Key? key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius = 14.0,
    this.hoverable = false,
    this.frosted = false,
    this.blurSigma = 18.0,
    this.backgroundColor,
    this.borderColor,
    this.hoverBorderColor,
    this.shadows,
    this.showSpecularTop = false,
    this.onTap,
    this.onDoubleTap,
    this.onSecondaryTap,
    this.onSecondaryTapDown,
    this.width,
    this.height,
    this.constraints,
  }) : super(key: key);

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double borderRadius;
  final bool hoverable;
  final bool frosted;
  final double blurSigma;
  final Color? backgroundColor;
  final Color? borderColor;
  final Color? hoverBorderColor;
  final List<BoxShadow>? shadows;
  final bool showSpecularTop;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onSecondaryTap;
  final GestureTapDownCallback? onSecondaryTapDown;
  final double? width;
  final double? height;
  final BoxConstraints? constraints;

  @override
  State<MacGlassCard> createState() => _MacGlassCardState();
}

class _MacGlassCardState extends State<MacGlassCard> {
  bool _hovered = false;

  bool get _hasTapHandlers =>
      widget.onTap != null ||
      widget.onDoubleTap != null ||
      widget.onSecondaryTap != null ||
      widget.onSecondaryTapDown != null;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final isHovered = widget.hoverable && _hovered;

    // Content-Layer surfaces stay crisp & opaque (never glass).
    final resolvedBg = widget.backgroundColor ?? tokens.cardSolid;
    final resolvedBorder = isHovered
        ? (widget.hoverBorderColor ?? tokens.hairlineStrong)
        : (widget.borderColor ?? tokens.hairline);

    final List<BoxShadow> resolvedShadows;
    if (widget.shadows != null) {
      resolvedShadows = widget.shadows!;
    } else if (isHovered) {
      resolvedShadows = tokens.isDark
          ? const [
              BoxShadow(
                color: Color(0x2E000000),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ]
          : const [
              BoxShadow(
                color: Color(0x0A0F172A),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ];
    } else {
      resolvedShadows = tokens.cardShadows;
    }

    Widget content = widget.padding != null
        ? Padding(padding: widget.padding!, child: widget.child)
        : widget.child;

    if (widget.showSpecularTop) {
      content = CustomPaint(
        foregroundPainter: _TopSpecularPainter(
          color: tokens.specularTop,
          borderRadius: widget.borderRadius,
        ),
        child: content,
      );
    }

    final shape = liquidSquircle(
      widget.borderRadius,
      side: BorderSide(color: resolvedBorder, width: 1.0),
    );

    Widget card = AnimatedContainer(
      duration: _shouldDisableGlassMotion(context)
          ? Duration.zero
          : const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      width: widget.width,
      height: widget.height,
      constraints: widget.constraints,
      margin: widget.margin,
      decoration: ShapeDecoration(
        color: resolvedBg,
        shape: shape,
        shadows: resolvedShadows,
      ),
      child: ClipPath(
        clipper: ShapeBorderClipper(shape: liquidSquircle(widget.borderRadius)),
        child: content,
      ),
    );

    if (_hasTapHandlers) {
      card = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        onSecondaryTap: widget.onSecondaryTap,
        onSecondaryTapDown: widget.onSecondaryTapDown,
        child: card,
      );
    }

    if (widget.hoverable || _hasTapHandlers) {
      card = MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : MouseCursor.defer,
        onEnter: widget.hoverable ? (_) => setState(() => _hovered = true) : null,
        onExit: widget.hoverable ? (_) => setState(() => _hovered = false) : null,
        child: card,
      );
    }

    return card;
  }
}

class _TopSpecularPainter extends CustomPainter {
  const _TopSpecularPainter({
    required this.color,
    required this.borderRadius,
  });

  final Color color;
  final double borderRadius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= borderRadius * 2 || size.height <= 2) return;
    final maxInset = math.max(4.0, size.width * 0.25);
    final inset = (borderRadius * 0.65).clamp(4.0, maxInset);
    final paint = Paint()
      ..shader = LinearGradient(
        colors: [
          color.withOpacity(0),
          color,
          color,
          color.withOpacity(0),
        ],
        stops: const [0.0, 0.14, 0.86, 1.0],
      ).createShader(Rect.fromLTWH(inset, 0.5, size.width - inset * 2, 1))
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;
    canvas.drawLine(
      Offset(inset, 1.0),
      Offset(size.width - inset, 1.0),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _TopSpecularPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.borderRadius != borderRadius;
  }
}

/// Option descriptor for [MacSegmentedControl].
@immutable
class MacSegmentedItem<T> {
  const MacSegmentedItem({
    required this.value,
    required this.label,
    this.icon,
    this.tooltip,
    this.trailing,
  });

  final T value;
  final String label;
  final IconData? icon;
  final String? tooltip;
  final Widget? trailing;
}

class _SegmentSpan {
  const _SegmentSpan({required this.left, required this.width});

  final double left;
  final double width;

  bool roughlyEquals(_SegmentSpan other) {
    return (left - other.left).abs() < 0.5 && (width - other.width).abs() < 0.5;
  }
}

/// Full-capsule Apple Liquid Glass segmented control with subtle recessed
/// `StadiumBorder` track and a fluidly sliding Liquid Glass active pill.
class MacSegmentedControl<T> extends StatefulWidget {
  const MacSegmentedControl({
    Key? key,
    required this.items,
    required this.selectedValue,
    required this.onChanged,
    this.expanded = false,
    this.height = 32.0,
    this.borderRadius = 10.0,
    this.padding = const EdgeInsets.all(3),
    this.itemPadding = const EdgeInsets.symmetric(horizontal: 12),
    this.fontSize = 12.5,
  }) : super(key: key);

  final List<MacSegmentedItem<T>> items;
  final T selectedValue;
  final ValueChanged<T> onChanged;
  final bool expanded;
  final double height;
  final double borderRadius;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry itemPadding;
  final double fontSize;

  @override
  State<MacSegmentedControl<T>> createState() => _MacSegmentedControlState<T>();
}

class _MacSegmentedControlState<T> extends State<MacSegmentedControl<T>> {
  final GlobalKey _stackKey = GlobalKey();
  List<GlobalKey> _itemKeys = const [];
  List<_SegmentSpan?> _measuredSpans = const [];
  bool _hasInitialMeasurement = false;
  bool _measureScheduled = false;

  @override
  void initState() {
    super.initState();
    _syncItemKeys();
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant MacSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final lengthChanged = widget.items.length != oldWidget.items.length;
    if (lengthChanged) {
      _syncItemKeys();
      _hasInitialMeasurement = false;
    }
    if (lengthChanged ||
        widget.expanded != oldWidget.expanded ||
        widget.fontSize != oldWidget.fontSize ||
        widget.itemPadding != oldWidget.itemPadding ||
        widget.selectedValue != oldWidget.selectedValue ||
        _labelsChanged(oldWidget.items, widget.items)) {
      _scheduleMeasure();
    }
  }

  bool _labelsChanged(
    List<MacSegmentedItem<T>> previous,
    List<MacSegmentedItem<T>> next,
  ) {
    if (previous.length != next.length) return true;
    for (var i = 0; i < next.length; i++) {
      if (previous[i].label != next[i].label ||
          previous[i].icon != next[i].icon) {
        return true;
      }
    }
    return false;
  }

  void _syncItemKeys() {
    _itemKeys = List<GlobalKey>.generate(
      widget.items.length,
      (_) => GlobalKey(),
      growable: false,
    );
    _measuredSpans = List<_SegmentSpan?>.filled(widget.items.length, null);
  }

  void _scheduleMeasure() {
    if (widget.expanded || _measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      _measureSegments();
    });
  }

  void _measureSegments() {
    final stackBox = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (stackBox == null || !stackBox.hasSize) return;

    final nextSpans = List<_SegmentSpan?>.filled(_itemKeys.length, null);
    var changed = !_hasInitialMeasurement ||
        nextSpans.length != _measuredSpans.length;

    for (var i = 0; i < _itemKeys.length; i++) {
      final box = _itemKeys[i].currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final offset = box.localToGlobal(Offset.zero, ancestor: stackBox);
      final span = _SegmentSpan(left: offset.dx, width: box.size.width);
      nextSpans[i] = span;
      final prev = i < _measuredSpans.length ? _measuredSpans[i] : null;
      if (prev == null || !prev.roughlyEquals(span)) {
        changed = true;
      }
    }

    if (changed) {
      setState(() {
        _measuredSpans = nextSpans;
        _hasInitialMeasurement = true;
      });
    }
  }

  Widget _buildActivePill(MacGlassTokens tokens, bool reduceTransparency) {
    const capsuleShape = StadiumBorder();
    if (reduceTransparency) {
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: tokens.cardSolid,
          shape: StadiumBorder(
            side: BorderSide(color: tokens.hairlineStrong, width: 1.0),
          ),
          shadows: tokens.pillShadow,
        ),
      );
    }

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: tokens.glassPillFill,
        shape: capsuleShape,
        shadows: tokens.pillShadow,
      ),
      child: CustomPaint(
        foregroundPainter: _LiquidSpecularRimPainter(
          shape: capsuleShape,
          isDark: tokens.isDark,
          strokeWidth: 0.9,
          enableSheen: false,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) {
      return SizedBox(height: widget.height);
    }

    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final disableMotion = _shouldDisableGlassMotion(context);
    final resolvedPadding = widget.padding.resolve(Directionality.of(context));
    final safeHeight = math.max(0.0, widget.height);
    final minInner = math.min(16.0, safeHeight);
    final innerHeight =
        (safeHeight - resolvedPadding.vertical - 2.0).clamp(minInner, safeHeight);

    final selectedIndex = widget.items
        .indexWhere((item) => item.value == widget.selectedValue);

    return Container(
      height: widget.height,
      padding: resolvedPadding,
      decoration: ShapeDecoration(
        color: reduceTransparency ? tokens.recessedFill : tokens.glassTrackFill,
        shape: StadiumBorder(
          side: BorderSide(
            color: reduceTransparency ? tokens.hairlineStrong : tokens.hairline,
            width: 1.0,
          ),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final useEqualWidth = widget.expanded && constraints.hasBoundedWidth;
          double? pillLeft;
          double? pillWidth;

          if (selectedIndex >= 0) {
            if (useEqualWidth) {
              final segWidth = constraints.maxWidth / widget.items.length;
              pillLeft = selectedIndex * segWidth;
              pillWidth = segWidth;
            } else if (_hasInitialMeasurement &&
                selectedIndex < _measuredSpans.length &&
                _measuredSpans[selectedIndex] != null) {
              final span = _measuredSpans[selectedIndex]!;
              pillLeft = span.left;
              pillWidth = span.width;
            }
          }

          final hasSlidingPill = pillLeft != null && pillWidth != null;
          final Duration slideDuration = (disableMotion ||
                  (!useEqualWidth && !_hasInitialMeasurement))
              ? Duration.zero
              : const Duration(milliseconds: 220);

          final rowChildren = <Widget>[
            for (var i = 0; i < widget.items.length; i++)
              if (useEqualWidth)
                Expanded(
                  child: _MacSegmentButton<T>(
                    key: _itemKeys[i],
                    item: widget.items[i],
                    selected: i == selectedIndex,
                    showFallbackPill: false,
                    height: innerHeight,
                    itemPadding: widget.itemPadding,
                    fontSize: widget.fontSize,
                    onTap: () => widget.onChanged(widget.items[i].value),
                  ),
                )
              else
                _MacSegmentButton<T>(
                  key: _itemKeys[i],
                  item: widget.items[i],
                  selected: i == selectedIndex,
                  showFallbackPill: !hasSlidingPill && i == selectedIndex,
                  height: innerHeight,
                  itemPadding: widget.itemPadding,
                  fontSize: widget.fontSize,
                  onTap: () => widget.onChanged(widget.items[i].value),
                ),
          ];

          final Widget buttonsRow = NotificationListener<SizeChangedLayoutNotification>(
            onNotification: (_) {
              _scheduleMeasure();
              return false;
            },
            child: SizeChangedLayoutNotifier(
              child: Row(
                mainAxisSize: useEqualWidth ? MainAxisSize.max : MainAxisSize.min,
                children: rowChildren,
              ),
            ),
          );

          return Stack(
            key: _stackKey,
            clipBehavior: Clip.none,
            children: [
              if (hasSlidingPill)
                AnimatedPositioned(
                  duration: slideDuration,
                  curve: Curves.easeOutCubic,
                  left: pillLeft,
                  width: pillWidth,
                  top: 0,
                  bottom: 0,
                  child: IgnorePointer(
                    child: _buildActivePill(tokens, reduceTransparency),
                  ),
                ),
              buttonsRow,
            ],
          );
        },
      ),
    );
  }
}

class _MacSegmentButton<T> extends StatefulWidget {
  const _MacSegmentButton({
    Key? key,
    required this.item,
    required this.selected,
    required this.showFallbackPill,
    required this.height,
    required this.itemPadding,
    required this.fontSize,
    required this.onTap,
  }) : super(key: key);

  final MacSegmentedItem<T> item;
  final bool selected;
  final bool showFallbackPill;
  final double height;
  final EdgeInsetsGeometry itemPadding;
  final double fontSize;
  final VoidCallback onTap;

  @override
  State<_MacSegmentButton<T>> createState() => _MacSegmentButtonState<T>();
}

class _MacSegmentButtonState<T> extends State<_MacSegmentButton<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final selected = widget.selected;
    final item = widget.item;

    final Color textColor = selected
        ? tokens.inkPrimary
        : (_hovered ? tokens.inkPrimary : tokens.inkSecondary);
    final Color iconColor = selected
        ? MyTheme.accent
        : (_hovered ? tokens.inkPrimary : tokens.inkSecondary);

    Decoration? decoration;
    if (widget.showFallbackPill) {
      decoration = ShapeDecoration(
        color: reduceTransparency ? tokens.cardSolid : tokens.glassPillFill,
        shape: StadiumBorder(
          side: BorderSide(color: tokens.hairline, width: 0.75),
        ),
        shadows: tokens.pillShadow,
      );
    } else if (!selected && _hovered) {
      decoration = ShapeDecoration(
        color: tokens.hoverFill,
        shape: const StadiumBorder(),
      );
    }

    Widget button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          height: widget.height,
          alignment: Alignment.center,
          padding: widget.itemPadding,
          decoration: decoration,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (item.icon != null) ...[
                Icon(item.icon, size: 14, color: iconColor),
                if (item.label.isNotEmpty) const SizedBox(width: 5),
              ],
              if (item.label.isNotEmpty)
                Flexible(
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: widget.fontSize,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: textColor,
                      height: 1.1,
                    ),
                  ),
                ),
              if (item.trailing != null) ...[
                const SizedBox(width: 5),
                item.trailing!,
              ],
            ],
          ),
        ),
      ),
    );

    final hasTooltip = item.tooltip != null && item.tooltip!.isNotEmpty;
    final useTooltipAsLabel = item.label.isEmpty && hasTooltip;
    if (hasTooltip) {
      button = Tooltip(
        message: item.tooltip!,
        excludeFromSemantics: useTooltipAsLabel || item.tooltip == item.label,
        child: button,
      );
    }

    return Semantics(
      button: true,
      enabled: true,
      selected: selected,
      label: useTooltipAsLabel ? item.tooltip : null,
      child: button,
    );
  }
}

/// Clean macOS sidebar navigation row with concentric `liquidSquircle(12)`
/// shape, zero-jitter constant `1px` border, constant `FontWeight.w500`
/// typography, and optional calm motionless `staticAppearance`.
class MacSidebarNavButton extends StatefulWidget {
  const MacSidebarNavButton({
    Key? key,
    required this.icon,
    this.selectedIcon,
    required this.label,
    this.selected = false,
    this.staticAppearance = false,
    this.trailing,
    this.onTap,
    this.tooltip,
    this.borderRadius = 12.0,
    this.height = 36.0,
    this.padding = const EdgeInsets.symmetric(horizontal: 10),
  }) : super(key: key);

  final IconData icon;
  final IconData? selectedIcon;
  final String label;
  final bool selected;
  final bool staticAppearance;
  final Widget? trailing;
  final VoidCallback? onTap;
  final String? tooltip;
  final double borderRadius;
  final double height;
  final EdgeInsetsGeometry padding;

  @override
  State<MacSidebarNavButton> createState() => _MacSidebarNavButtonState();
}

class _MacSidebarNavButtonState extends State<MacSidebarNavButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final enabled = widget.onTap != null;
    final isStatic = widget.staticAppearance;
    final selected = !isStatic && widget.selected;
    final hovered = !isStatic && _hovered && enabled;

    final Color selectedBg = reduceTransparency
        ? tokens.cardSolid
        : (tokens.isDark ? const Color(0x26FFFFFF) : const Color(0xCCFFFFFF));
    final Color bgColor = isStatic
        ? Colors.transparent
        : (selected
            ? selectedBg
            : (hovered ? tokens.hoverFill : Colors.transparent));
    final Color iconColor = isStatic
        ? tokens.inkSecondary
        : (selected
            ? MyTheme.accent
            : (hovered ? tokens.inkPrimary : tokens.inkSecondary));
    final Color textColor = isStatic
        ? tokens.inkPrimary
        : (selected
            ? tokens.inkPrimary
            : (hovered ? tokens.inkPrimary : tokens.inkSecondary));

    final squircleShape = liquidSquircle(widget.borderRadius);
    final squircleBorderShape = liquidSquircle(
      widget.borderRadius,
      side: BorderSide(
        color: selected ? tokens.hairline : Colors.transparent,
        width: 1.0,
      ),
    );

    Widget row = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter:
          !isStatic && enabled ? (_) => setState(() => _hovered = true) : null,
      onExit:
          !isStatic && enabled ? (_) => setState(() => _hovered = false) : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: ShapeDecoration(shape: squircleBorderShape),
          child: ClipPath(
            clipper: ShapeBorderClipper(shape: squircleShape),
            child: AnimatedContainer(
              duration: _shouldDisableGlassMotion(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 140),
              curve: Curves.easeOutCubic,
              height: widget.height,
              padding: widget.padding,
              decoration: BoxDecoration(
                color: bgColor,
                border: Border.all(
                  color: Colors.transparent,
                  width: 1.0,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    selected
                        ? (widget.selectedIcon ?? widget.icon)
                        : widget.icon,
                    size: 17,
                    color: iconColor,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: textColor,
                        height: 1.15,
                      ),
                    ),
                  ),
                  if (widget.trailing != null) ...[
                    const SizedBox(width: 6),
                    widget.trailing!,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      row = Tooltip(
        message: widget.tooltip!,
        excludeFromSemantics: widget.tooltip == widget.label,
        child: row,
      );
    }

    return Semantics(
      button: true,
      enabled: enabled,
      selected: widget.selected,
      child: row,
    );
  }
}

/// Apple macOS 26 Liquid Glass capsule toggle (`38x22`, `StadiumBorder` track,
/// crisp pill/capsule white thumb with subtle rim and shadow, `#3B66F5` active
/// tint).
class MacInlineSwitch extends StatefulWidget {
  const MacInlineSwitch({
    Key? key,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.tooltip,
    this.activeColor,
    this.width = 38.0,
    this.height = 22.0,
  }) : super(key: key);

  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool enabled;
  final String? tooltip;
  final Color? activeColor;
  final double width;
  final double height;

  @override
  State<MacInlineSwitch> createState() => _MacInlineSwitchState();
}

class _MacInlineSwitchState extends State<MacInlineSwitch> {
  bool _hovered = false;

  bool get _isInteractive => widget.enabled && widget.onChanged != null;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final disableMotion = _shouldDisableGlassMotion(context);
    final activeColor = widget.activeColor ?? MyTheme.accent;
    final offColor = tokens.isDark
        ? (_hovered && _isInteractive
            ? const Color(0xFF424A5F)
            : const Color(0xFF333949))
        : (_hovered && _isInteractive
            ? const Color(0xFFC2CCDE)
            : const Color(0xFFD5DCE8));
    final trackColor = widget.value ? activeColor : offColor;
    final trackBorderColor = widget.value
        ? const Color(0x18FFFFFF)
        : (tokens.isDark ? const Color(0x22FFFFFF) : const Color(0x140F172A));

    final safeHeight = math.max(0.0, widget.height);
    final safeWidth = math.max(0.0, widget.width);
    final minThumbHeight = math.min(10.0, safeHeight);
    final thumbHeight =
        (safeHeight - 4.0).clamp(minThumbHeight, safeHeight).toDouble();
    final maxThumbWidth = math.max(
        thumbHeight,
        (safeWidth - 8.0)
            .clamp(thumbHeight, math.max(thumbHeight, safeWidth))
            .toDouble());
    final thumbWidth =
        (thumbHeight * 1.28).clamp(thumbHeight, maxThumbWidth).toDouble();
    final animDuration =
        disableMotion ? Duration.zero : const Duration(milliseconds: 180);

    Widget control = Semantics(
      toggled: widget.value,
      enabled: _isInteractive,
      child: MouseRegion(
        cursor: _isInteractive ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: _isInteractive ? (_) => setState(() => _hovered = true) : null,
        onExit: _isInteractive ? (_) => setState(() => _hovered = false) : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _isInteractive ? () => widget.onChanged!(!widget.value) : null,
          child: Opacity(
            opacity: _isInteractive ? 1.0 : 0.45,
            child: AnimatedContainer(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              width: widget.width,
              height: widget.height,
              padding: const EdgeInsets.all(2),
              decoration: ShapeDecoration(
                color: trackColor,
                shape: StadiumBorder(
                  side: BorderSide(color: trackBorderColor, width: 0.75),
                ),
              ),
              child: AnimatedAlign(
                duration: animDuration,
                curve: Curves.easeOutCubic,
                alignment:
                    widget.value ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  width: thumbWidth,
                  height: thumbHeight,
                  decoration: const ShapeDecoration(
                    color: Color(0xFFFFFFFF),
                    shape: StadiumBorder(
                      side: BorderSide(color: Color(0x1A0F172A), width: 0.5),
                    ),
                    shadows: [
                      BoxShadow(
                        color: Color(0x260F172A),
                        blurRadius: 4,
                        offset: Offset(0, 1),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      control = Tooltip(message: widget.tooltip!, child: control);
    }

    return control;
  }
}

/// Clean solid status indicator dot with zero glow or halo.
class MacStatusDot extends StatelessWidget {
  const MacStatusDot({
    Key? key,
    required this.color,
    this.size = 7.5,
    this.borderColor,
    this.borderWidth = 0.0,
    this.semanticsLabel,
  }) : super(key: key);

  final Color color;
  final double size;
  final Color? borderColor;
  final double borderWidth;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final dot = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: borderColor != null && borderWidth > 0
            ? Border.all(color: borderColor!, width: borderWidth)
            : null,
      ),
    );

    if (semanticsLabel != null && semanticsLabel!.isNotEmpty) {
      return Semantics(label: semanticsLabel, child: dot);
    }
    return dot;
  }
}

/// Clean `28x28` continuous-squircle or capsule toolbar/card icon button with
/// tooltip and calm hover surface.
class MacIconButton extends StatefulWidget {
  const MacIconButton({
    Key? key,
    required this.icon,
    this.onPressed,
    this.tooltip,
    this.size = 28.0,
    this.iconSize = 16.0,
    this.borderRadius = 7.0,
    this.capsule = false,
    this.color,
    this.hoverColor,
    this.backgroundColor,
    this.selected = false,
    this.iconTurns,
  }) : super(key: key);

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final double size;
  final double iconSize;
  final double borderRadius;
  final bool capsule;
  final Color? color;
  final Color? hoverColor;
  final Color? backgroundColor;
  final bool selected;
  final double? iconTurns;

  @override
  State<MacIconButton> createState() => _MacIconButtonState();
}

class _MacIconButtonState extends State<MacIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final enabled = widget.onPressed != null;

    final Color restingBg = widget.backgroundColor ??
        (widget.selected
            ? MyTheme.accent.withOpacity(tokens.isDark ? 0.18 : 0.10)
            : Colors.transparent);
    final Color bg = (_hovered && enabled)
        ? (widget.hoverColor ?? tokens.hoverFill)
        : restingBg;

    final Color baseIconColor = widget.color ??
        (widget.selected
            ? MyTheme.accent
            : (_hovered && enabled ? tokens.inkPrimary : tokens.inkSecondary));
    final Color resolvedIconColor =
        enabled ? baseIconColor : baseIconColor.withOpacity(0.4);

    final ShapeBorder shape = widget.capsule
        ? const StadiumBorder()
        : liquidSquircle(widget.borderRadius);

    final disableMotion = _shouldDisableGlassMotion(context);
    Widget iconWidget = Icon(
      widget.icon,
      size: widget.iconSize,
      color: resolvedIconColor,
    );
    if (widget.iconTurns != null) {
      iconWidget = AnimatedRotation(
        turns: widget.iconTurns!,
        duration:
            disableMotion ? Duration.zero : const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        child: iconWidget,
      );
    }

    Widget button = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: enabled ? (_) => setState(() => _hovered = true) : null,
      onExit: enabled ? (_) => setState(() => _hovered = false) : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPressed,
        child: AnimatedContainer(
          duration:
              disableMotion ? Duration.zero : const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          width: widget.size,
          height: widget.size,
          alignment: Alignment.center,
          decoration: ShapeDecoration(
            color: bg,
            shape: shape,
          ),
          child: iconWidget,
        ),
      ),
    );

    final hasTooltip = widget.tooltip != null && widget.tooltip!.isNotEmpty;
    if (hasTooltip) {
      button = Tooltip(
        message: widget.tooltip!,
        excludeFromSemantics: true,
        child: button,
      );
    }

    return Semantics(
      button: true,
      enabled: enabled,
      selected: widget.selected,
      label: hasTooltip ? widget.tooltip : null,
      child: button,
    );
  }
}

/// Safe desktop window drag + double-click maximize header region.
///
/// Reuses [startDragging], [toggleMaximize], and [setMovable] across macOS,
/// Windows, and Linux while guarding against uninitialized platform channels
/// (e.g., in Flutter widget tests).
class MacWindowDragRegion extends StatefulWidget {
  const MacWindowDragRegion({
    Key? key,
    required this.child,
    this.isMainWindow = true,
    this.allowDoubleClickMaximize = true,
    this.behavior = HitTestBehavior.translucent,
  }) : super(key: key);

  final Widget child;
  final bool isMainWindow;
  final bool allowDoubleClickMaximize;
  final HitTestBehavior behavior;

  @override
  State<MacWindowDragRegion> createState() => _MacWindowDragRegionState();
}

class _MacWindowDragRegionState extends State<MacWindowDragRegion> {
  int _lastClickTime = 0;

  bool get _canControlWindow =>
      isDesktop && (widget.isMainWindow || kWindowId != null);

  int _doubleClickThresholdMs() {
    try {
      final ms = bind.getDoubleClickTime();
      if (ms > 0) return ms;
    } catch (_) {}
    return 500;
  }

  void _handleTap() {
    if (!widget.allowDoubleClickMaximize || !_canControlWindow) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed = now - _lastClickTime;
    _lastClickTime = now;
    if (elapsed > 0 && elapsed < _doubleClickThresholdMs()) {
      _lastClickTime = 0;
      runZonedGuarded(() {
        toggleMaximize(widget.isMainWindow).then((maximized) {
          stateGlobal.setMaximized(maximized);
        }).catchError((_) {});
      }, (_, __) {});
    }
  }

  void _handlePanStart(DragStartDetails _) {
    if (!_canControlWindow) return;
    runZonedGuarded(() {
      startDragging(widget.isMainWindow);
    }, (_, __) {});
  }

  void _handlePanFinish() {
    if (!isMacOS || !_canControlWindow) return;
    runZonedGuarded(() {
      setMovable(widget.isMainWindow, false);
    }, (_, __) {});
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: widget.behavior,
      onTap: widget.allowDoubleClickMaximize ? _handleTap : null,
      onPanStart: _handlePanStart,
      onPanCancel: _handlePanFinish,
      onPanEnd: (_) => _handlePanFinish(),
      child: widget.child,
    );
  }
}
