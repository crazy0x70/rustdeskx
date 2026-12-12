import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

/// Default deterministic seed for property-based and stateful behavioral tests.
/// Override via `--dart-define=PROP_SEED=<int>`.
const int kDefaultPropSeed =
    int.fromEnvironment('PROP_SEED', defaultValue: 0x5244585F);

/// Value paired with lazy shrink candidates produced by a [Gen].
class Shrunk<T> {
  final T value;
  final Iterable<Shrunk<T>> Function()? _shrinks;

  const Shrunk(this.value, [Iterable<Shrunk<T>> Function()? shrinks])
      : _shrinks = shrinks;

  Iterable<Shrunk<T>> Function() get shrinks =>
      _shrinks ?? (() => <Shrunk<T>>[]);

  Shrunk<R> map<R>(R Function(T) f) => Shrunk<R>(
        f(value),
        () => shrinks().map((child) => child.map(f)),
      );
}

/// Pure-Dart seeded generator with deterministic counterexample shrinking.
class Gen<T> {
  final Shrunk<T> Function(math.Random rng, int size) _generate;

  const Gen(this._generate);

  Shrunk<T> generate(math.Random rng, int size) => _generate(rng, size);

  Gen<R> map<R>(R Function(T) f) =>
      Gen<R>((rng, size) => _generate(rng, size).map(f));

  Gen<R> flatMap<R>(Gen<R> Function(T) f) => Gen<R>((rng, size) {
        final a = _generate(rng, size);
        return f(a.value).generate(rng, size);
      });

  static Gen<T> constant<T>(T value) => Gen<T>((_, __) => Shrunk<T>(value));

  static Gen<bool> boolGen() => Gen<bool>(
        (rng, _) {
          final v = rng.nextBool();
          return Shrunk<bool>(v, () => v ? [const Shrunk<bool>(false)] : const []);
        },
      );

  static Gen<int> intRange(int min, int max) {
    assert(min <= max);
    return Gen<int>((rng, _) {
      final span = max - min + 1;
      final v = span <= 0x7FFFFFFF
          ? min + rng.nextInt(span)
          : min + ((rng.nextDouble() * span).floor().clamp(0, span - 1));
      return _shrinkInt(v, min);
    });
  }

  static Shrunk<int> _shrinkInt(int value, int min) {
    final target = min <= 0 ? 0 : min;
    if (value == target) return Shrunk<int>(value);
    return Shrunk<int>(value, () sync* {
      yield _shrinkInt(target, min);
      final half = target + ((value - target) ~/ 2);
      if (half != value && half != target) {
        yield _shrinkInt(half, min);
      }
      final step = value > target ? value - 1 : value + 1;
      if (step != value && step != target && step != half) {
        yield _shrinkInt(step, min);
      }
    });
  }

  static Gen<double> doubleWithSpecials({
    double min = -500.0,
    double max = 500.0,
  }) =>
      Gen<double>((rng, _) {
        final pick = rng.nextInt(16);
        if (pick == 0) return const Shrunk<double>(double.nan);
        if (pick == 1) return const Shrunk<double>(double.infinity);
        if (pick == 2) return const Shrunk<double>(double.negativeInfinity);
        if (pick == 3) return const Shrunk<double>(0.0);
        if (pick == 4) return const Shrunk<double>(-0.0);
        final v = min + rng.nextDouble() * (max - min);
        return Shrunk<double>(v, () => const [Shrunk<double>(0.0)]);
      });

  static Gen<T> choose<T>(List<T> items) {
    assert(items.isNotEmpty);
    return Gen<T>((rng, _) {
      final idx = rng.nextInt(items.length);
      return Shrunk<T>(
        items[idx],
        () => idx > 0 ? [Shrunk<T>(items.first)] : const [],
      );
    });
  }

  static Gen<T> oneOf<T>(List<Gen<T>> generators) {
    assert(generators.isNotEmpty);
    return Gen<T>((rng, size) {
      final g = generators[rng.nextInt(generators.length)];
      return g.generate(rng, size);
    });
  }

  static Gen<List<T>> listOf<T>(
    Gen<T> elem, {
    int minLength = 0,
    int maxLength = 16,
  }) =>
      Gen<List<T>>((rng, size) {
        final len = minLength + rng.nextInt(maxLength - minLength + 1);
        final items = List<Shrunk<T>>.generate(
          len,
          (_) => elem.generate(rng, size),
        );
        return _shrinkList(items, minLength);
      });

  static Shrunk<List<T>> _shrinkList<T>(List<Shrunk<T>> items, int minLength) {
    final values = items.map((e) => e.value).toList(growable: false);
    return Shrunk<List<T>>(values, () sync* {
      if (items.length > minLength) {
        final half = math.max(minLength, items.length ~/ 2);
        if (half < items.length) {
          yield _shrinkList(items.sublist(0, half), minLength);
        }
        yield _shrinkList(items.sublist(0, items.length - 1), minLength);
      }
    });
  }

  static Gen<String> asciiDigits({int minLength = 1, int maxLength = 40}) =>
      Gen<String>((rng, _) {
        final len = minLength + rng.nextInt(maxLength - minLength + 1);
        final buf = StringBuffer();
        for (var i = 0; i < len; i++) {
          buf.writeCharCode(0x30 + rng.nextInt(10));
        }
        final s = buf.toString();
        return Shrunk<String>(
          s,
          () => s.length > minLength
              ? [Shrunk<String>(s.substring(0, math.max(minLength, s.length ~/ 2)))]
              : const [],
        );
      });

  static Gen<String> adversarialString({int maxLength = 48}) {
    const alphabet =
        'abcXYZ0123456789.:/\\[]%_-+*"\'` \t\r\n#@?&=中服务器😀';
    return Gen<String>((rng, _) {
      final len = rng.nextInt(maxLength + 1);
      final units = <String>[];
      final chars = alphabet.runes.toList(growable: false);
      for (var i = 0; i < len; i++) {
        units.add(String.fromCharCode(chars[rng.nextInt(chars.length)]));
      }
      final s = units.join();
      return Shrunk<String>(
        s,
        () => s.isNotEmpty
            ? [
                const Shrunk<String>(''),
                Shrunk<String>(s.substring(0, s.length ~/ 2)),
              ]
            : const [],
      );
    });
  }

  static Gen<String> ipv4() => Gen<String>((rng, _) {
        final ip =
            '${rng.nextInt(256)}.${rng.nextInt(256)}.${rng.nextInt(256)}.${rng.nextInt(256)}';
        return Shrunk<String>(ip);
      });

  static Gen<String> ipv6() => Gen<String>((rng, _) {
        final mode = rng.nextInt(5);
        switch (mode) {
          case 0:
            return const Shrunk<String>('::1');
          case 1:
            return Shrunk<String>('fe80::${rng.nextInt(0xFFFF).toRadixString(16)}');
          case 2:
            return Shrunk<String>(
                '2001:db8:${rng.nextInt(0xFFFF).toRadixString(16)}::${(1 + rng.nextInt(0xFFFE)).toRadixString(16)}');
          case 3:
            return Shrunk<String>(
                '::ffff:192.168.${rng.nextInt(256)}.${rng.nextInt(256)}');
          default:
            final groups = List<String>.generate(
              8,
              (_) => rng.nextInt(0x10000).toRadixString(16),
            );
            return Shrunk<String>(groups.join(':'));
        }
      });
}

/// Runs [prop] across [runs] deterministic generated cases, shrinking any failure.
void checkProperty<T>(
  String description,
  Gen<T> generator,
  void Function(T value) prop, {
  int runs = 120,
  int seed = kDefaultPropSeed,
}) {
  final rng = math.Random(seed);
  for (var i = 0; i < runs; i++) {
    final sample = generator.generate(rng, i);
    try {
      prop(sample.value);
    } catch (err, st) {
      var minimal = sample;
      var minimalErr = err;
      var steps = 0;
      var improved = true;
      while (improved && steps < 64) {
        improved = false;
        for (final candidate in minimal.shrinks()) {
          steps++;
          try {
            prop(candidate.value);
          } catch (candidateErr) {
            minimal = candidate;
            minimalErr = candidateErr;
            improved = true;
            break;
          }
        }
      }
      fail(
        'Property "$description" failed on run #$i (seed=0x${seed.toRadixString(16)}).\n'
        'Shrunk counterexample: ${minimal.value}\n'
        'Original failure: $minimalErr\n'
        '$st',
      );
    }
  }
}

/// Runs randomized command sequences against a system-under-test [S] and model [M].
void checkStateMachine<S, M, C>({
  required String description,
  required S Function() initSut,
  required M Function() initModel,
  required Gen<List<C>> commandsGen,
  required void Function(S sut, M model, C cmd) step,
  void Function(S sut, M model)? verifyFinal,
  int runs = 40,
  int seed = kDefaultPropSeed,
}) {
  checkProperty<List<C>>(
    description,
    commandsGen,
    (commands) {
      final sut = initSut();
      final model = initModel();
      for (final cmd in commands) {
        step(sut, model, cmd);
      }
      verifyFinal?.call(sut, model);
    },
    runs: runs,
    seed: seed,
  );
}

/// Deterministic queue of pending [Completer]s for testing out-of-order async
/// completion, cancellation, and post-dispose widget safety.
class ControlledAsyncQueue<T> {
  final List<Completer<T>> _pending = <Completer<T>>[];

  Future<T> enqueue() {
    final c = Completer<T>();
    _pending.add(c);
    return c.future;
  }

  int get pendingCount => _pending.length;

  void completeAt(int index, T value) {
    final c = _pending.removeAt(index);
    if (!c.isCompleted) c.complete(value);
  }

  void completeErrorAt(int index, Object error) {
    final c = _pending.removeAt(index);
    if (!c.isCompleted) c.completeError(error);
  }

  void completeFifo(T value) => completeAt(0, value);
  void completeLifo(T value) => completeAt(_pending.length - 1, value);

  void completeAllWith(T value) {
    while (_pending.isNotEmpty) {
      completeFifo(value);
    }
  }
}

/// Asserts that no uncaught Flutter framework or layout overflow exception occurred.
void expectZeroFlutterErrors(WidgetTester tester) {
  final ex = tester.takeException();
  expect(ex, isNull, reason: 'Unexpected Flutter exception: $ex');
}
