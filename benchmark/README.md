# PR #544 Benchmark — `HashedAllocator` collision fix

Measures the performance impact of [injectable PR #544](https://github.com/Milad-Akarie/injectable/pull/544),
which makes `HashedAllocator` collision-safe when assigning import aliases in the
generated `*.config.dart`.

> **TL;DR** — At realistic project sizes (≈1k distinct imports in one generated
> file) the new logic adds **~76 µs of allocation work** and eliminates **339
> broken imports** that the old code would have emitted. In a real
> `build_runner` run — dominated by analysis and the build-script bootstrap —
> the change is **below run-to-run noise**, i.e. practically free.
>
> The benchmark also surfaces a scaling caveat worth recording: the hash space
> is only ~1,074 buckets wide, so above that the linear-probe degrades to
> O(n²). See [Scaling caveat](#scaling-caveat).

---

## 1. What PR #544 changed

`HashedAllocator` turns each import URL into a numeric alias `_i<n>`. Before the
fix, two different URLs whose hashes landed in the same bucket received the
**same** alias — producing duplicate `import ... as _iX` lines that don't
compile.

```dart
// before — collision-prone
int _hashedUrl() => _url.hashCode / 1000000 ~/ 1;

// after (#544) — collision-safe via linear probe
int _hashedUrl() {
  var alias = _url.hashCode / 1000000 ~/ 1;
  while (!_usedAliases.add(alias)) {
    alias++;
  }
  return alias;
}
```

The cost added is one `Set<int>` insertion per **unique import URL** (the
function runs once per URL via `putIfAbsent`), plus a linear probe only when a
bucket is already taken.

## 2. Root cause / why collisions are common

`_url.hashCode / 1000000 ~/ 1` truncates the hash into a bucket index. On the
Dart VM `String.hashCode` is bounded to roughly `1.07e9`, so dividing by
1,000,000 yields only **~1,074 distinct buckets (0..1073)**.

Consequences (measured, not assumed — see the `buckets` column):
- Collisions begin around ~33 imports (birthday bound on 1,074 buckets).
- Beyond ~1,074 imports, **every** further import collides (pigeonhole).

This is why the old code broke in real projects, and why the new probe loop does
real work at scale.

---

## 3. Micro-benchmark — allocator in isolation

Old and new implementations run over N synthetic import references. Timing is
the median of repeated runs; collision stats are exact.

Source: [`bin/allocator_bench.dart`](bin/allocator_bench.dart) ·
raw output: [`results/micro_bench.txt`](results/micro_bench.txt) ·
[`results/micro_bench.csv`](results/micro_bench.csv)

| N (imports) | old | new | overhead | distinct buckets | **old duplicate aliases (broken)** | new probes | longest probe chain |
|------------:|----:|----:|---------:|-----------------:|-----------------:|-----------:|--------------------:|
| 1,000   | 76 µs    | 152 µs       | +100 %       | 661   | **339 (33.9 %)** | 3,537         | 81     |
| 10,000  | 1.09 ms  | 195 ms       | +17,887 %    | 1,074 | **8,926 (89.3 %)** | 44,654,688    | 9,962  |
| 100,000 | 18.6 ms  | 22,309 ms    | +119,699 %   | 1,074 | **98,926 (98.9 %)** | 4,946,311,385 | 99,927 |

Reading the table:
- **Practical scale (1,000):** the absolute cost is 76 µs and the fix removes
  339 would-be-broken imports. The relative "+100 %" is on a sub-millisecond
  base — irrelevant against a multi-second build.
- **Extreme scale (10k / 100k):** once the 1,074 buckets saturate, the probe
  chain length grows with N and total work becomes O(n²).

> Run on Dart 3.9.2 (stable), macOS arm64.

---

## 4. End-to-end `build_runner` benchmark

Generates a synthetic injectable package with N services (each in its own file →
N distinct imports in the generated config), then times a full clean
`build_runner build` under the old and new allocator. This is the time a
developer actually waits for code generation.

Source: [`e2e/gen_project.dart`](e2e/gen_project.dart),
[`e2e/run_e2e.dart`](e2e/run_e2e.dart) ·
raw output: [`results/e2e_run.log`](results/e2e_run.log) ·
[`results/e2e_bench.csv`](results/e2e_bench.csv)

| N (services) | old build (median) | new build (median) | Δ |
|-------------:|-------------------:|-------------------:|--:|
| 500    | 13.16 s | 13.31 s | +0.15 s (+1.1 %) |
| 1,000  | 14.42 s | 13.60 s | **−0.82 s (−5.7 %)** |
| 3,000  | 15.58 s | 16.12 s | +0.54 s (+3.5 %) |
| 5,000  | 19.14 s  | 19.76 s  | +0.62 s (+3.2 %) |
| 10,000 | 33.33 s  | 33.36 s  | +0.04 s (+0.1 %) |
| 50,000 | 663.69 s | 665.18 s | +1.49 s (+0.22 %) |

Median of 3 clean builds (1 build for N = 50,000 — an ~11-minute build each).
The delta is within run-to-run variance — at N = 1,000 the "new" build is even
*faster* than "old", which is impossible from a microsecond-scale allocation
change and only happens because the signal is far below the noise floor of a
build dominated by the build-script bootstrap and source analysis.

The instructive case is the largest one. The micro-benchmark shows the new
allocator doing ~195 ms (10k) and several seconds (extrapolated for 50k) of
extra O(n²) probing — yet the end-to-end deltas stay at +0.04 s and +0.22 %.
The reason: `build_runner`'s own per-file analysis cost grows so steeply
(10k → 33 s, 50k → 664 s) that it completely dwarfs the allocator. The O(n²)
probe is real in isolation but never surfaces in an actual codegen run.
**No measurable codegen regression at any tested scale.**

> Run on Flutter 3.44.4 / Dart 3.12.2, macOS arm64.

---

## 5. Conclusion

**The fix is practical.** At realistic sizes the added allocation work is in the
tens of microseconds and is invisible inside a real `build_runner` invocation,
whose wall time is dominated by source analysis and the build-script bootstrap.
In exchange it removes a correctness bug that produced uncompilable output for
any project with more than a few dozen imports.

### Scaling caveat

The benchmark records one honest limitation: because the hash space is fixed at
~1,074 buckets, projects with thousands of distinct imports in a single
generated file push the linear probe into O(n²) territory. This is far beyond
typical usage, but a fully robust version could keep the O(1)-per-import
property — e.g. assign the next alias from a monotonic counter on collision
instead of probing upward from the bucket, or widen the hash so the bucket space
scales with project size.

---

## 6. Reproduce

```bash
# Micro-benchmark (any Dart 3.x)
cd benchmark
dart pub get
dart run bin/allocator_bench.dart          # human-readable
dart run bin/allocator_bench.dart --csv     # CSV

# End-to-end (needs the SDK injectable_generator targets, e.g. Dart 3.12+)
cd benchmark/e2e
dart pub get
# args: <repoRoot> <dartBin> <reps> <N...>
dart run run_e2e.dart ../.. $(which dart) 3 500 1000 3000
```

The e2e runner swaps `injectable_generator/lib/code_builder/allocator.dart`
between the old and new implementations and always restores the #544 version on
exit.
