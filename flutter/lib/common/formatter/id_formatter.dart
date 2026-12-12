import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class IDTextEditingController extends TextEditingController {
  IDTextEditingController({String? text}) : super(text: text);

  String get id => trimID(value.text);

  set id(String newID) => text = formatID(newID);
}

class IDTextInputFormatter extends TextInputFormatter {
  static TextEditingValue _clampEditingValue(TextEditingValue v) {
    final len = v.text.length;
    final sel = v.selection;
    final TextSelection safeSelection;
    if (!sel.isValid) {
      safeSelection = len == 0
          ? const TextSelection.collapsed(offset: -1)
          : const TextSelection.collapsed(offset: 0);
    } else {
      safeSelection = TextSelection(
        baseOffset: sel.baseOffset.clamp(0, len),
        extentOffset: sel.extentOffset.clamp(0, len),
        affinity: sel.affinity,
        isDirectional: sel.isDirectional,
      );
    }
    final comp = v.composing;
    final TextRange safeComposing;
    if (!comp.isValid || len == 0) {
      safeComposing = TextRange.empty;
    } else {
      final start = comp.start.clamp(0, len);
      final end = comp.end.clamp(start, len);
      safeComposing =
          start == end ? TextRange.empty : TextRange(start: start, end: end);
    }
    return TextEditingValue(
      text: v.text,
      selection: safeSelection,
      composing: safeComposing,
    );
  }

  @override
  TextEditingValue formatEditUpdate(
      TextEditingValue oldValue, TextEditingValue newValue) {
    if (newValue.text.isEmpty) {
      return _clampEditingValue(newValue.copyWith(text: ''));
    } else if (newValue.text.compareTo(oldValue.text) == 0) {
      return _clampEditingValue(newValue);
    } else {
      final safeExtent =
          newValue.selection.extentOffset.clamp(0, newValue.text.length);
      int selectionIndexFromTheRight = newValue.text.length - safeExtent;
      String newID = formatID(newValue.text);
      final composing = newValue.composing;
      final clampedComposingStart = composing.start.clamp(0, newID.length);
      final clampedComposingEnd =
          composing.end.clamp(clampedComposingStart, newID.length);
      return TextEditingValue(
        text: newID,
        selection: TextSelection.collapsed(
          offset: (newID.length - selectionIndexFromTheRight)
              .clamp(0, newID.length),
        ),
        // https://github.com/flutter/flutter/issues/78066#issuecomment-797869906
        composing: composing.isValid
            ? TextRange(
                start: clampedComposingStart,
                end: clampedComposingEnd,
              )
            : TextRange.empty,
      );
    }
  }
}

// Pasted IDs can carry a trailing newline or tab (e.g. copied from a
// spreadsheet cell) or non-breaking spaces, so strip all whitespace, not only
// plain spaces.
final _whitespace = RegExp(r'\s');
final _digitsOnly = RegExp(r'^\d+$');

String formatID(String id) {
  String id2 = id.replaceAll(_whitespace, '');
  String suffix = '';
  if (id2.endsWith(r'\r') || id2.endsWith(r'/r')) {
    suffix = id2.substring(id2.length - 2, id2.length);
    id2 = id2.substring(0, id2.length - 2);
  }
  if (!_digitsOnly.hasMatch(id2)) {
    return id.replaceAll(RegExp(r'[\r\n]+'), '');
  }
  String newID = '';
  if (id2.length <= 3) {
    newID = id2;
  } else {
    var n = id2.length;
    var a = n % 3 != 0 ? n % 3 : 3;
    newID = id2.substring(0, a);
    for (var i = a; i < n; i += 3) {
      newID += " ${id2.substring(i, i + 3)}";
    }
  }
  return newID + suffix;
}

String trimID(String id) {
  return id.replaceAll(_whitespace, '');
}
