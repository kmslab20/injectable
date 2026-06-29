// End-to-end build_runner benchmark for injectable PR #544.
//
// For each project size N it generates a synthetic target package, then runs a
// full `build_runner build` clean build under BOTH the old (pre-#544) and new
// (#544) HashedAllocator, timing the wall clock. This is the time a developer
// actually experiences when running code generation.
//
// Usage:
//   dart run run_e2e.dart <repoRoot> <dartBin> <reps> <N1> [N2 ...]
import 'dart:io';

const _allocatorRel =
    'injectable_generator/lib/code_builder/allocator.dart';

const _oldAllocator = r'''
import 'package:code_builder/code_builder.dart';

/// The reason to use this allocator is to avoid changing in the alias of the imports
/// With this allocator, we can hash the url of the import and use it as an alias
/// This will make sure that the alias is consistent across multiple runs avoiding conflicts
class HashedAllocator implements Allocator {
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
''';

void main(List<String> args) async {
  if (args.length < 4) {
    stderr.writeln(
        'usage: run_e2e.dart <repoRoot> <dartBin> <reps> <N1> [N2 ...]');
    exit(64);
  }
  final repoRoot = Directory(args[0]).absolute.path;
  final dart = args[1];
  final reps = int.parse(args[2]);
  final sizes = args.sublist(3).map(int.parse).toList();

  final allocatorFile = File('$repoRoot/$_allocatorRel');
  final newAllocator = allocatorFile.readAsStringSync(); // current = #544

  final target = '$repoRoot/benchmark/e2e/target';

  // Merge with any existing results so re-runs add sizes instead of clobbering.
  final outFile = File('$repoRoot/benchmark/results/e2e_bench.csv');
  final merged = <String, String>{}; // key "n|variant" -> full csv row
  if (outFile.existsSync()) {
    for (final line in outFile.readAsLinesSync().skip(1)) {
      if (line.trim().isEmpty) continue;
      final p = line.split(',');
      merged['${p[0]}|${p[1]}'] = line;
    }
  }

  try {
    for (final n in sizes) {
      _log('=== N = $n ===');
      _run(dart, ['run', 'gen_project.dart', '$n', target,
        '$repoRoot/injectable', '$repoRoot/injectable_generator'],
          workingDir: '$repoRoot/benchmark/e2e');

      // Resolve target deps once (allocator swap doesn't change pubspec).
      allocatorFile.writeAsStringSync(newAllocator);
      _run(dart, ['pub', 'get'], workingDir: target);

      for (final variant in ['old', 'new']) {
        allocatorFile.writeAsStringSync(
            variant == 'old' ? _oldAllocator : newAllocator);

        final times = <double>[];
        for (var r = 0; r < reps; r++) {
          // Full clean build so each rep regenerates from scratch.
          _run(dart, ['run', 'build_runner', 'clean'],
              workingDir: target, quiet: true);
          final sw = Stopwatch()..start();
          final res = Process.runSync(
              dart, ['run', 'build_runner', 'build'],
              workingDirectory: target);
          sw.stop();
          if (res.exitCode != 0) {
            stderr.writeln(res.stdout);
            stderr.writeln(res.stderr);
            throw 'build failed (N=$n, $variant, rep=$r)';
          }
          final s = sw.elapsedMilliseconds / 1000.0;
          times.add(s);
          _log('  $variant rep ${r + 1}/$reps: ${s.toStringAsFixed(2)}s');
        }
        times.sort();
        final median = times[times.length ~/ 2];
        merged['$n|$variant'] = '$n,$variant,${median.toStringAsFixed(3)},'
            '${times.map((t) => t.toStringAsFixed(2)).join('|')}';
        _log('  -> $variant median: ${median.toStringAsFixed(2)}s');
      }
    }
  } finally {
    // Always restore the working tree to the new (#544) implementation.
    allocatorFile.writeAsStringSync(newAllocator);
    _log('restored allocator.dart to #544 version');
  }

  final sorted = merged.values.toList()
    ..sort((a, b) {
      final na = int.parse(a.split(',')[0]);
      final nb = int.parse(b.split(',')[0]);
      if (na != nb) return na.compareTo(nb);
      return a.split(',')[1].compareTo(b.split(',')[1]);
    });
  final rows = ['n,variant,median_s,all_s', ...sorted];
  outFile.writeAsStringSync('${rows.join('\n')}\n');
  _log('\nwrote ${outFile.path}');
  stdout.writeln('\n${rows.join('\n')}');
}

void _run(String exe, List<String> args,
    {required String workingDir, bool quiet = false}) {
  final res = Process.runSync(exe, args, workingDirectory: workingDir);
  if (res.exitCode != 0) {
    stderr.writeln(res.stdout);
    stderr.writeln(res.stderr);
    throw '`$exe ${args.join(' ')}` failed in $workingDir';
  }
  if (!quiet && (res.stdout as String).trim().isNotEmpty) {
    _log((res.stdout as String).trim().split('\n').last);
  }
}

void _log(String m) => stdout.writeln(m);
