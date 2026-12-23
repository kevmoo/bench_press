# Architecture & Statistical Methodology

This document details the compiler mechanics, statistical foundations, and
architectural design principles underpinning `package:bench_press`.

---

## 1. Motivation: Benchmarking in Modern Optimizing Runtimes

Historically, Dart benchmarking was designed for single-target VM JIT execution.
Today, Dart applications execute across four distinct compilation targets:

- **Native JIT** (`dart run`): Dynamic JIT with runtime profiling, tiered
  compilation, and runtime deoptimization.
- **Native AOT** (`dart compile exe`): Ahead-of-time whole-program compilation
  with global devirtualization, aggressive inlining, and type feedback
  specialization.
- **WebAssembly** (`dart compile wasm`): WasmGC bytecode execution with static
  dispatch, struct-based object layouts, and linear memory operations.
- **Web JavaScript** (`dart compile js`): Whole-program optimization with
  minification, tree-shaking, and JS engine JITs (V8, JavaScriptCore,
  SpiderMonkey).

In modern optimizing compilers, naive benchmark loops often measure 0 ns simply
because dead code elimination removes the computation entirely. `bench_press`
was engineered from first principles to provide robust compiler barriers,
adaptive warmup detection, and multi-target orchestration.

---

## 2. Core Primitives & Compiler Barriers

### `Blackhole` Dead Code Elimination (DCE) Barrier

Optimizing compilers track dataflow dependencies. If a function's return value
is not consumed or stored into an externally observable sink, the compiler's
optimization pipeline (e.g. LLVM, Binaryen, or V8 TurboFan) can eliminate the
loop body entirely:

```dart
// DCE Hazard: Compiler can eliminate the entire loop in AOT / Wasm
for (var i = 0; i < count; i++) {
  parser.parse(bytes);
}

// Protected: Blackhole forces the compiler to compute and retain the result
for (var i = 0; i < count; i++) {
  Blackhole.consume(parser.parse(bytes));
}
```

#### Mechanical Implementation

`Blackhole` implements an opaque, pre-allocated static sink that avoids
per-iteration heap allocations for object references and VM Smis (primitives
such as `double`, VM `Mint`, and `dart2wasm` `int` may still box when stored in
`List<Object?>`):

1. **8-Slot Cyclic Gray-Code Ring Buffer**: Values are written to an internal
   static array indexed via a 3-bit cyclic Gray code
   (`_sink[(index & 7) ^ ((index & 7) >> 1)] = value`). Because the non-linear
   index mutates across loop iterations without consecutive slot collisions,
   optimizing compilers cannot vectorize, unroll, or prove the sink writes
   redundant.
2. **Cross-Backend Inlining Pragmas**: Specialized pragmas ensure
   `Blackhole.consume(Object? value)` is inlined without call overhead:
   - `@pragma('vm:prefer-inline')` (VM JIT & AOT)
   - `@pragma('wasm:prefer-inline')` (WasmGC)
   - `@pragma('dart2js:prefer-inline')` (JavaScript)
3. **Universal Polymorphic Sink**: A single universal `consume(Object? value)`
   signature accepts any value across VM, AOT, and Web targets without requiring
   specialized primitive overloads or eager hash computations inside the hot
   loop.
4. **Terminal Drain**: `Blackhole.drain()` computes a position-coupled hash
   (`Object.hash(_sink[i], i)`) across all sink slots and clears each slot back
   to `null` between batches without resetting the internal ring index
   (`_index`).
5. **Retention Window & Large Object Graphs**: Up to 8 references written to
   `_sink` stay live simultaneously until `Blackhole.drain()` runs after
   `stopwatch.stop()` at the end of each batch. Passing or returning
   multi-megabyte object graphs directly can force Old-Space promotion and Major
   GC pauses inside the timed loop; prefer a cheap scalar summary (such as
   `result.length` or a checksum) for `no-retain` throughput, or store into a
   single escaping static field for `retain-one`. References written to `_sink`
   during calibration probes (`BenchmarkCalibrator`) — or by explicit
   `Blackhole.consume` calls during `BenchmarkVariant`'s initial async probe —
   are not drained immediately and remain live until the first
   `Blackhole.drain()` call. Likewise, `BenchmarkVariant` unconditionally passes
   `action()`'s return value (including `null` from `void` callbacks) to
   `Blackhole.consume`, so return the value directly rather than calling
   `Blackhole.consume` inside a `void` closure (which double-consumes and still
   pins up to 4 references).

---

## 3. Batch Timing & Timer Quantization

### Monomorphic Inner Batch Loops

Measuring microsecond or nanosecond operations with individual timestamp reads
introduces severe measurement distortion:

- **Timer Resolution & Spectre Mitigations**: Operating system and browser
  clocks are frequently quantized (e.g., to 1 ms in web browsers or 100 ns on
  desktop OSs) to mitigate hardware timing side-channels.
- **Timer Read Overhead**: A standard clock query (e.g. `Stopwatch.elapsedTicks`
  or `clock_gettime`) can take 15–30 ns—often longer than the operation being
  measured.

#### The `bench_press` Approach

1. **Automatic Calibration**: `bench_press` dynamically calibrates the inner
   batch size `N` during initial warmup so that each batch execution takes at
   least 100 ms. At 100 ms duration, a 1 µs timer resolution represents less
   than 0.001% measurement uncertainty.
2. **Single Monotonic Read**: The high-resolution monotonic clock is queried
   once before the batch and once after. Mean iteration latency is computed by
   dividing batch duration by `N`.
3. **Monomorphic Dispatch**: The inner batch loop executes directly against the
   concrete benchmark instance, preserving monomorphic inline caches (ICs) and
   eliminating polymorphic dispatch overhead.
4. **No Empty Loop Subtraction**: `bench_press` intentionally avoids subtracting
   empty loop baselines. On modern superscalar processors with out-of-order
   execution and multiple ALU ports, loop induction variables execute in
   parallel with payload instructions, making empty-loop arithmetic
   scientifically invalid.

---

## 4. Statistical Engine & Warmup Convergence

### Adaptive Steady-State Warmup Detection (RBF Kernel MMD + SEM Relative Error)

Fixed warmup iteration counts (e.g., "always run 10 warmup rounds") are
inherently unreliable: JIT compilers, runtime inline caches, and OS frequency
governors stabilize at different rates depending on machine load and payload
complexity.

`bench_press` implements an adaptive self-stopping detector:

1. **Sliding Window Sampling**: Collects measurement trials across consecutive
   sliding windows of size `W` (default: 10), evaluated at half-window strides
   (`windowSize ~/ 2`).
2. **Maximum Mean Discrepancy (MMD)**: Evaluates the statistical distance
   between consecutive sliding windows using a Gaussian Radial Basis Function
   (RBF) kernel:

   ```dart
   double rbfKernel(double x, double y, double sigma) =>
       math.exp(-((x - y) * (x - y)) / (2.0 * sigma * sigma));
   ```

   where bandwidth `sigma` is computed dynamically using the median pairwise
   distance heuristic (with mean absolute difference fallback on ties).

3. **Standard Error of the Mean (SEM) Relative Error Check**: Primary
   convergence condition requiring that sample uncertainty is sufficiently
   narrow relative to the mean:

   ```dart
   final converged = 1.96 * sem <= maxSemRelativeError * mean;
   ```

4. **Stationarity Verification**: Secondary check ensuring distribution shift
   between windows is bounded (`mmd <= 0.25`).
5. **Bounded Patience Budget**: Limits warmup exploration to a configurable
   budget (default: 200 trials). If convergence is not reached within budget,
   the runner selects the historically best MMD window and flags the benchmark
   as `isStable: false` for CI inspection.

---

### Ratio Confidence Intervals via Fieller's Theorem

When comparing two benchmark executions (Baseline `A` vs. Candidate `B`),
standard arithmetic error propagation fails because the ratio of two normally
distributed random variables follows a non-Gaussian distribution.

`bench_press` computes exact 95% confidence intervals on the speedup ratio
`r = meanA / meanB` using **Fieller's Theorem**:

```dart
final vA = varA / (nA * meanB * meanB);
final vB = varB / (nB * meanB * meanB);
final g = tCrit * tCrit * vB;
// If g >= 1.0, denominator variance is too high for a bounded interval.
final halfWidth = tCrit * math.sqrt((1.0 - g) * vA + r * r * vB);
final lowerBound = (r - halfWidth) / (1.0 - g);
final upperBound = (r + halfWidth) / (1.0 - g);
```

If `g >= 1.0` (denominator variance too high for a bounded ratio), fewer than 2
samples were recorded, or either cell's warmup phase failed to converge
(`warmup.is_stable == false`), `bench_press` gates the comparison as
`unresolved` (`❓ Unresolved`, overrideable via `--no-gate`). Sample dispersion
above 5% (`cv > 5%` and `robustCv > 5%`, evaluated on pairwise ratios when
paired via `PairingInfo` or per cell when unpaired) does not censor a bounded
interval; instead, `MarkdownReporter` publishes the 95% CI, lets the interval
and `--threshold` decide the verdict, and emits a `⚠️ High variance` footnote
when residual dispersion exceeds 5%.

A resolved interval that contains `1.00x` is reported as `➖ ⚪ Neutral`
whatever the point estimate, because the data cannot tell a speedup from a
slowdown.

When two sample vectors of equal length `n` are paired across a shared external
confounder (such as process round `p` in multi-process runs), passing
`paired: true` to `FiellerInterval.compute` includes the sample covariance term
`-2 * r * cov(A, B) / (n * meanB * meanB)` under the radical with `df = n - 1`
degrees of freedom. Within a single OS process, `ABBA BAAB` block visits already
decorrelate trial indices (`r = 0.01–0.04`), so single-process comparisons
default to Welch's unpaired formulation (`paired: false`) to preserve full
degrees of freedom.

When an explicit practical-significance / equivalence threshold `threshold > 0`
is configured (`--threshold <delta>` or `defaults.threshold`),
`MarkdownReporter` combines two Fieller intervals against
`upperEq = 1.0 + threshold` and `lowerEq = 1.0 / (1.0 + threshold)`:

```dart
if (interval95.lowerBound >= upperEq) {
  return isDelta ? '🚀 Faster' : '🚀 🥇 Peak';
}
if (interval95.upperBound <= lowerEq) {
  return isDelta ? '⚠️ Regression' : '⚠️ 🔴 Slow';
}
// Schuirmann's Two One-Sided Tests (TOST) at alpha = 0.05 per side:
if (interval90.lowerBound >= lowerEq && interval90.upperBound <= upperEq) {
  return '✅ Equivalent';
}
return '➖ ⚪ Inconclusive';
```

---

### `ABBA BAAB` Trial Interleaving in `BenchmarkGroup`

Running all `N` trials of variant `A` back-to-back before variant `B` starts
exposes group comparisons to time-varying host bias: a thermal ramp or a short
neighbor spike during `B`'s window shifts `B`'s mean while leaving each
variant's within-run dispersion tight.

`BenchmarkGroup.report` and `BenchmarkRunner.runVariants` decouple calibration
from measurement across the group:

1. **Per-Variant Preparation**: Each variant completes `setup`, provisional
   calibration, adaptive warmup, `warmupComplete`, and post-warmup batch
   recalibration before any measurement trial runs.
2. **Interleaved Measurement Rounds (`ABBA BAAB`)**: Measurement batches run in
   lockstep rounds `r = 0, 1, ...` across all variants in the group, reversing
   variant traversal order when `(r & 1) != ((r >> 1) & 1)` (`AB`, `BA`, `BA`,
   `AB`, ...). Every pair of rounds cancels linear drift and every four-round
   block cancels both linear and quadratic drift, while a transient host spike
   widens dispersion across the group instead of biasing a single variant. When
   `--max-trials` is set, lockstep rounds continue across all variants while any
   variant's CV exceeds 5%. When `--stop-at-ci` is set, rounds stop early once
   every variant has at least 8 trials and a 95% CI half-width
   (`t(0.975, n - 1) × SEM`, Student's t) within that fraction of its mean. The
   stop is only taken after an even number of rounds, so it always ends on a
   complete `ABBA` or `BAAB` block and linear drift still cancels; stopping
   after `AB BA BA` would not. Stopping on interval width rather than on the
   observed effect avoids the false-positive inflation of stop-on-significance;
   the 8-trial floor limits the slight under-coverage from favoring runs that
   look quiet early.
3. **Blocks and Discarded Batches on Every Switch**: The first batches after a
   change of variant carry engine state left by the previous variant (heap
   shape, caches, tiering) and are measurably slower and noisier: on Wasm the
   penalty decays over roughly two ~100 ms batches, and with every trial a
   switch, `0.4.0` roughly doubled per-cell `robust_cv`. So each visit records a
   block of trials per variant, sized so that four visits cover `trials`
   (keeping the four-visit drift cancellation), and whenever the variant changes
   two batches run and are thrown away before the measured ones. By default,
   `BenchmarkConfig.defaultTrials = 16` divides evenly across the four
   `ABBA BAAB` visits (`[4, 4, 4, 4]` trials per visit) so that no final visit
   receives a truncated block weight. On Wasm this brings the per-cell spread
   back to what sequential execution gives, at about +20% wall-clock over
   sequential.

---

## 5. Multi-Runtime Orchestration Architecture

```mermaid
flowchart TD
    CLI["CLI Command Runner<br><code>bench_press run / diff</code>"] --> Compiler["Target Compiler"]
    CLI --> Discovery["Discovery Manager"]

    Discovery -.->|"file paths"| Compiler

    Compiler --> JIT["JIT<br><code>dart run</code>"]
    Compiler --> AOT["AOT<br><code>dart compile exe</code>"]
    Compiler --> Wasm["WasmGC<br><code>dart compile wasm</code>"]
    Compiler --> JS["JS<br><code>dart compile js</code>"]

    JIT --> Runner["Process Runner<br><i>Subprocess Isolation & IPC</i>"]
    AOT --> Runner
    Wasm --> Runner
    JS --> Runner

    Runner --> Telemetry["Telemetry Schema<br><i>Versioned JSON & Markdown Reports</i>"]
```

1. **Discovery**: Scans designated benchmark directories or files matching
   `*_benchmark.dart` or `*_bench.dart`.
2. **Compilation**: Dispatches target files to the appropriate compiler backends
   in parallel, generating optimized standalone artifacts (`.exe`, `.wasm`,
   `.js`).
3. **Execution**: Executes each target in an isolated subprocess to guarantee
   clean heap state, capturing structured JSON streams enclosed within delimiter
   markers (`<<<BENCH_PRESS_JSON_START>>>`). When `--processes P` (`P > 1`) is
   configured, all `(coordinate, runtime)` artifacts are compiled once upfront
   and executed across `P` process rounds in `ABBA BAAB` coordinate order
   (`reverse = (p & 1) != ((p >> 1) & 1)`).
4. **Aggregation**: Deep-merges results into a canonical `BenchmarkSuiteResult`
   keyed by workload name, runtime target, and matrix coordinates. For
   multi-process runs (`P > 1`), `BenchmarkEntry.fromProcesses` and
   `BenchmarkMetrics.fromProcesses` aggregate the `P` process means for
   top-level Fieller confidence intervals and compute
   `ProcessVarianceComponents` (surfaced as `Processes` and
   `Between-Process Share` in `MarkdownReporter.renderSummaryTable` and
   serialized under `metrics.variance_components`) using the drift-immune
   first-difference within-process estimator:

   ```dart
   // 1. Within-process variance from consecutive trial differences
   //    (immune to slow intra-process thermal/frequency drift):
   final msWithin = 0.5 * mean([
     for (final trials in processTrialsNs)
       for (var t = 0; t < trials.length - 1; t++)
         (trials[t + 1] - trials[t]) * (trials[t + 1] - trials[t]),
   ]);
   final varWithin = msWithin;

   // 2. Between-process variance (ASLR, page placement, cache alignment shifts
   //    across OS process launches, weighted by Satterthwaite's k0):
   final varBetween = math.max(0.0, (msBetween - msWithin) / k0);

   // 3. Fraction of total variance caused by process launches (0.0 to 1.0):
   final betweenProcessShare = varBetween / (varBetween + varWithin);
   ```

   When `betweenProcessShare` is high (`>= 0.50`, or `>= 50%` in the Markdown
   summary table), process-launch layout shifts dominate trial-to-trial jitter:
   adding `--trials` inside one process will not tighten confidence intervals,
   whereas increasing `--processes` averages over fresh OS process layouts.

---

## 6. References & Prior Art

`bench_press` builds upon established statistical and virtual machine
benchmarking literature:

- **Warmup & Steady-State Convergence**:
  - Georges, Buytaert, & Eeckhout,
    [Statistically Rigorous Java Performance Evaluation](https://doi.org/10.1145/1297027.1297033)
    (OOPSLA 2007)
  - Kalibera & Jones,
    [Rigorous Benchmarking in Reasonable Time](https://doi.org/10.1145/2464157.2464160)
    (ISMM 2013)
  - Barrett et al.,
    [Virtual Machine Warmup Blows Hot and Cold](https://doi.org/10.1145/3133882)
    (OOPSLA 2017)
- **Kernel Two-Sample Testing (MMD)**:
  - Gretton, Borgwardt, Rasch, Schölkopf, & Smola,
    [A Kernel Two-Sample Test](https://jmlr.org/papers/v13/gretton12a.html)
    (JMLR 2012)
- **Ratio Confidence Intervals**:
  - Fieller, E. C.,
    [Some Problems in Interval Estimation](https://doi.org/10.1111/j.2517-6161.1954.tb00159.x)
    (JRSS 1954)
