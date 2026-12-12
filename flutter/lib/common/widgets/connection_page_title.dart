import 'package:auto_size_text/auto_size_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';

import '../../common.dart';

Widget getConnectionPageTitle(BuildContext context, bool isWeb) {
  final tokens = MacGlassTokens.of(context);
  return Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      Flexible(
        child: AutoSizeText(
          translate('Control Remote Desktop'),
          maxLines: 1,
          minFontSize: 13,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
            height: 1.2,
            color: tokens.inkPrimary,
          ),
        ),
      ),
      const SizedBox(width: 6),
      Tooltip(
        waitDuration: const Duration(milliseconds: 300),
        message: translate(isWeb ? "web_id_input_tip" : "id_input_tip"),
        child: Icon(
          Icons.help_outline_rounded,
          size: 15,
          color: tokens.inkMuted,
        ),
      ),
    ],
  );
}
