// Micro-benchmark for injectable PR #544.
//
// Compares the OLD (collision-prone) HashedAllocator against the NEW
// (collision-safe, linear-probing) implementation.
//
// It measures two things:
//   1. Throughput  -- nanoseconds per allocate() call, old vs new.
//   2. Correctness -- how many duplicate aliases the OLD code would have
//                     emitted (each duplicate == a broken/uncompilable import
//                     in the generated file), and how much probing work the
//                     NEW code does to avoid them.
//
// Run:  dart run bin/allocator_bench.dart [--csv]
import 'dart:io';

import 'package:code_builder/code_builder.dart';

// ---------------------------------------------------------------------------
// OLD implementation -- exactly as it was before PR #544.
// ---------------------------------------------------------------------------
class OldHashedAllocator implements Allocator {
  static const _doNotPrefix = ['dart:core'];
  final _imports = <String, int>{};
  String? _url;

  @override
  String allocate(Reference reference) {
    final symbol = reference.symbol;
    _url = reference.url;
    if (_url == null || _doNotPrefix.contains(_url)) {
      return symbol!;
    }
    return '_i${_imports.putIfAbsent(_url!, _hashedUrl)}.$symbol';
  }

  int _hashedUrl() => _url.hashCode / 1000000 ~/ 1;

  @override
  Iterable<Directive> get imports =>
      _imports.keys.map((u) => Directive.import(u, as: '_i${_imports[u]}'));
}

// ---------------------------------------------------------------------------
// NEW implementation -- as merged in PR #544.
// ---------------------------------------------------------------------------
class NewHashedAllocator implements Allocator {
  static const _doNotPrefix = ['dart:core'];
  final _imports = <String, int>{};
  final _usedAliases = <int>{};
  String? _url;

  // Instrumentation (not part of the shipped code; ignored in timing math).
  int probes = 0;
  int maxChain = 0;

  @override
  String allocate(Reference reference) {
    final symbol = reference.symbol;
    _url = reference.url;
    if (_url == null || _doNotPrefix.contains(_url)) {
      return symbol!;
    }
    return '_i${_imports.putIfAbsent(_url!, _hashedUrl)}.$symbol';
  }

  int _hashedUrl() {
    var alias = _url.hashCode / 1000000 ~/ 1;
    var chain = 0;
    while (!_usedAliases.add(alias)) {
      alias++;
      probes++;
      chain++;
    }
    if (chain > maxChain) maxChain = chain;
    return alias;
  }

  @override
  Iterable<Directive> get imports =>
      _imports.keys.map((u) => Directive.import(u, as: '_i${_imports[u]}'));
}

// ---------------------------------------------------------------------------
// Synthetic input.
// ---------------------------------------------------------------------------

/// Builds [n] distinct, realistic-looking package import references.
List<Reference> buildRefs(int n) {
  return List<Reference>.generate(n, (i) {
    final url = 'package:app/feature_${i ~/ 50}/service_$i.dart';
    return refer('Service$i', url);
  }, growable: false);
}

int bucketOf(String url) => url.hashCode / 1000000 ~/ 1;

// ---------------------------------------------------------------------------
// Timing helpers.
// ---------------------------------------------------------------------------

/// Median wall-clock (microseconds) of [reps] runs of [body], after [warmup].
double medianMicros(int warmup, int reps, void Function() body) {
  for (var i = 0; i < warmup; i++) {
    body();
  }
  final samples = <double>[];
  for (var i = 0; i < reps; i++) {
    final sw = Stopwatch()..start();
    body();
    sw.stop();
    samples.add(sw.elapsedMicroseconds.toDouble());
  }
  samples.sort();
  return samples[samples.length ~/ 2];
}

void main(List<String> args) {
  final csv = args.contains('--csv');
  final sizes = [1000, 10000, 100000];

  // Calibrate timing effort by size so 100k stays quick but stable.
  int repsFor(int n) => n >= 100000 ? 9 : (n >= 10000 ? 15 : 31);
  int warmupFor(int n) => n >= 100000 ? 2 : 5;

  if (csv) {
    stdout.writeln('n,old_us,new_us,overhead_pct,buckets,old_dup_aliases,'
        'new_probes,new_max_chain');
  } else {
    stdout.writeln('injectable PR #544 -- HashedAllocator micro-benchmark');
    stdout.writeln('Dart ${Platform.version}');
    stdout.writeln('=' * 78);
  }

  for (final n in sizes) {
    final refs = buildRefs(n);
    final reps = repsFor(n);
    final warmup = warmupFor(n);

    // --- timing: OLD ---
    final oldUs = medianMicros(warmup, reps, () {
      final a = OldHashedAllocator();
      for (final r in refs) {
        a.allocate(r);
      }
    });

    // --- timing: NEW ---
    final newUs = medianMicros(warmup, reps, () {
      final a = NewHashedAllocator();
      for (final r in refs) {
        a.allocate(r);
      }
    });

    // --- correctness / collision analysis (untimed) ---
    final usedBuckets = <int>{};
    var oldDupAliases = 0; // imports the OLD code would alias-collide
    for (final r in refs) {
      if (!usedBuckets.add(bucketOf(r.url!))) {
        oldDupAliases++;
      }
    }
    final analysisNew = NewHashedAllocator();
    for (final r in refs) {
      analysisNew.allocate(r);
    }

    final overhead = (newUs - oldUs) / oldUs * 100;

    if (csv) {
      stdout.writeln('$n,${oldUs.toStringAsFixed(1)},'
          '${newUs.toStringAsFixed(1)},${overhead.toStringAsFixed(1)},'
          '${usedBuckets.length},$oldDupAliases,'
          '${analysisNew.probes},${analysisNew.maxChain}');
    } else {
      stdout.writeln('\nN = $n imports   ($reps reps, median)');
      stdout.writeln('  old (pre-#544) : ${oldUs.toStringAsFixed(1)} us'
          '  (${(oldUs * 1000 / n).toStringAsFixed(1)} ns/import)');
      stdout.writeln('  new (#544)     : ${newUs.toStringAsFixed(1)} us'
          '  (${(newUs * 1000 / n).toStringAsFixed(1)} ns/import)');
      stdout.writeln('  overhead       : '
          '${overhead >= 0 ? '+' : ''}${overhead.toStringAsFixed(1)} %'
          '  (${(newUs - oldUs).toStringAsFixed(1)} us total)');
      stdout.writeln('  --- collisions ---');
      stdout.writeln('  distinct hash buckets available : ${usedBuckets.length}');
      stdout.writeln('  OLD duplicate aliases (broken)  : $oldDupAliases'
          '  (${(oldDupAliases / n * 100).toStringAsFixed(1)} % of imports)');
      stdout.writeln('  NEW total linear probes         : ${analysisNew.probes}');
      stdout.writeln('  NEW longest probe chain         : ${analysisNew.maxChain}');
    }
  }

  if (!csv) {
    stdout.writeln('\n${'=' * 78}');
    stdout.writeln('Note: "OLD duplicate aliases" are imports that the '
        'pre-#544 code would have\nemitted with a colliding `_iXXX` prefix '
        '-- each one is a broken generated import.');
  }
}
