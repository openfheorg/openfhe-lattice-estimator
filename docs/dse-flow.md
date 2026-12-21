# The predict-then-verify flow (`dse.py`)

`binfhe_params.py` ([legacy-flow.md](legacy-flow.md)) answers "given a design,
what parameters?" by construction: it bisects on measured noise, one
configuration per gadget digit count. The `dse_*` modules answer a different
question by search: over the whole reachable parameter space, which candidates
meet a failure target, and which is cheapest? Then they hand you a measurement
plan to check the answer against the library rather than trusting the model.
The reasoning behind that split is in [methodology.md](methodology.md).

`dse.py` is the entry point. The individual modules each have their own
`--help` and are usable alone, but `dse.py` is how they compose. For one
parameter set end to end, `dse_wizard.py` asks the questions and runs the
pipeline below in order, printing each command as it goes
([getting-started.md](getting-started.md#the-guided-flow-phases-5-to-7-from-a-few-questions)).

## The pipeline

| step | command | needs the image? | produces |
|---|---|---|---|
| 1 | `dse.py doctor` | no | whether this checkout is usable |
| 2 | `dse.py search --level L --target T --save picks.json` | no | ranked candidates |
| 3 | `dse.py plan --picks picks.json --out plan.cmds` | no | a measurement plan |
| 4 | `bash scripts/run-plan.sh plan.cmds > plan.log` | **yes** | **the measurement** |
| 5 | `dse.py decide plan.log --target T -q Q` | no | pass / fail / more-keys / model-limited |
| 6 | `dse.py validate plan.log` | no | model against measurement |

Only step 4 produces evidence. Everything before it is a prediction and
everything after it is bookkeeping on a measurement, which is worth keeping in
mind when reading any number the search prints.

The round trip is deliberately not one command. Step 4 takes minutes to hours
per candidate, wants an idle machine if you also care about timing, and is
often run on a different box from the search. A single wrapper would hide both
the step that costs real time and the step that can silently produce numbers
from the wrong build.

Steps 2, 3, 5 and 6 are pure Python and run anywhere SciPy is available. Inside
the image use `sage -python`, because the container's bare `python3` has no
SciPy ([getting-started.md](getting-started.md#use-sage--python-never-python3)).

## Worked example

Every command below assumes the dev-compose alias from getting-started, so that
files written in one step survive to the next. It is a **host** alias, and each
line below is a host command that runs one thing in a container and exits:

```
alias est='docker compose -f docker-compose.yml -f docker-compose.dev.yml run --rm'
```

At a container prompt, drop the `est estimator` prefix and run the rest by
itself ([getting-started.md](getting-started.md#phase-4-first-run-and-where-your-files-live)).

```
# 1. is the checkout usable at all?
est estimator sage -python scripts/paramsestimator/dse.py doctor

# 2. search. --security estimator uses the priced lattice-estimator boundaries in
#    dse_security_cache.json; --security table uses paramstable's interpolated
#    rows, which are faster and are not the estimator's answer (security.md).
est estimator sage -python scripts/paramsestimator/dse.py search \
    --level STD128 --target -64 --security estimator --tolerance 1 \
    --save picks.json

# 3. emit a plan. One key per process on purpose: `-K k` pools its noise stream,
#    so per-key figures are not recoverable from a single pooled run.
est estimator sage -python scripts/paramsestimator/dse.py plan \
    --picks picks.json --keys 12 --samples 1250 --out plan.cmds

# 4. measure. run-plan.sh records the binary's own Failures: count as well as
#    sigma -- see the warning in its header for why that is not optional.
est estimator env JOBS=8 bash scripts/run-plan.sh plan.cmds > plan.log

# 5. decide. The verdict rests on the MEASUREMENT: the per-key 90th-percentile
#    log2Pf, with the per-key scatter assumed at its measured bound when the run
#    cannot resolve it. Leave --model-band at 0 for a measured plan.
est estimator sage -python scripts/paramsestimator/dse.py decide plan.log \
    --target -64 -q 2048 --samples 1250

# 6. score the model against what was measured, after a known-answer control
est estimator sage -python scripts/paramsestimator/dse.py validate plan.log
```

## Step 2: `search`

```
dse search --target T [--level STD128] [--method GINX|AP|LMKCDEY]
           [--key-dist UNIFORM_TERNARY|GAUSSIAN] [--word-size 32|64] [--inputs 2|3|4]
           [--multi-base] [--security table|estimator] [--tolerance BITS]
           [--limit N] [--explain] [--save FILE]
```

`search` enumerates the grid lazily (ring dimension, ring modulus, ciphertext
modulus, key-switching modulus and base, LWE dimension, gadget base, secret
distribution and word size), passes every point through the eleven gates
described in [methodology.md](methodology.md#the-eleven-gates), predicts noise,
failure probability, uncertainty and gate cost for the survivors, streams a
Pareto front over (gate time, key material, margin), and then refines every
frontier point with the two-base gadget maps adjacent to it
([methodology.md](methodology.md#refine-the-frontier-dont-enumerate-the-refinement)).
LMKCDEY's automorphism key count is fixed at the largest value the cost model
prices, since it improves noise and gate time together. The front is held
incrementally because a batch front over every survivor does not fit in memory
(56 million on one STD128 search).

- `--security estimator` reads certified boundaries from the cache, under the
  security model in force (`conservative` unless `ESTIMATOR_SECURITY_MODEL`
  says otherwise); a candidate the cache cannot decide is refused, not assumed
  fine. `--tolerance 1` admits a level that certifies one bit below nominal
  ([security.md](security.md#tolerance)).
- `--multi-base` sweeps two-base gadget maps in the grid itself instead of
  refining the frontier: 28x the enumeration for the same picks on every cell
  checked, kept for that check. A two-base map is how a candidate spends part
  of its margin: the coarse-base fraction is a partial step toward the next
  digit tier. `table plan` additionally takes `--no-refine`, `--no-boundary`
  and `--autokeys-grid`.
- `--word-size` pins the accumulator width. Left unset, the search offers both
  and holds 32-bit candidates to the library's own eligibility rule for the
  32-bit key forms.
- `--explain` prints a line per pruned candidate with the gate that refused it.
- `--save` writes the whole front, plus the policy pick, for `plan`.

A run at STD128 under the default security model (target -64, tolerance 1, on
the pinned commit's cells):

```
security: estimator, model conservative, tolerance 1
grid: 10565240 candidates enumerated
pruned in closed form, by reason:
  keyswitch saturated           1255568
  predicted saturated            386748
  security (estimator)          5354360
  security (unpriced)            966120
  below target                   715905
  SURVIVED                      1886539

refusals a command would fix:
  security (unpriced) (966120 candidates)
      the security cache cannot decide this (dimension, modulus) pair: it is outside what was priced. Extend it (needs Sage):
      sage -python scripts/paramsestimator/dse_security.py boundary --direct --level STD128 --dist ternary --tolerance 1
      sage -python scripts/paramsestimator/dse_security.py price --level STD128 --dist ternary --tolerance 1 --dims <ring dimension>

predicted Pareto frontier over (gate time, key material, margin): 1294 of 1886539
  gate us   keyMiB N     n      q     logQ  logqKS bKS  gadget    log2Pf       band  margin  flags
      17752    903  1024    570  8192    26     15  256 2^7:499,2^9:71     -69.6     4.1    -2.8  ks-misaligned g-misaligned margin-unspendable
      17752   1332  1024    570  8192    26     15  512 2^7:499,2^9:71     -69.6     4.1    -2.7  ks-misaligned g-misaligned margin-unspendable
      17782    904  1024    570  8192    26     15  256 2^7:508,2^9:62     -73.0     4.2     0.2  ks-misaligned g-misaligned margin-unspendable
      17782   1332  1024    570  8192    26     15  512 2^7:508,2^9:62     -73.0     4.2     0.3  ks-misaligned g-misaligned margin-unspendable
      17815    621  1024    570  8192    26     15  128 2^7:518,2^9:52     -72.7     4.0     0.2  ks-misaligned g-misaligned margin-unspendable
      17839    349  1024    570  8192    26     15   64 2^7:525,2^9:45     -72.5     3.9     0.1  ks-misaligned g-misaligned margin-unspendable
      17842    259  1024    570  8192    26     15   32 2^7:526,2^9:44     -72.3     3.9     0.0  g-misaligned margin-unspendable
      ...

policy (least key within 1% of the fastest whose margin exceeds its own uncertainty):
  N=1024 n=570 q=8192 logQ=26 q_KS=2^15 baseKS=32 gadget=2^7:526,2^9:44 word=32
  predicted sigma 72.569  log2Pf -72.3 +-3.9  certifiable -67.9 (quantile penalty 4.4)
  margin 0.0 bits over target, net of the model band
  gate 17842 us   keys 259 MiB   variance shares acc 63% ks 36% round 1%
  GATE_COST: 1348 timings describing OpenFHE f87b626a, clang-18 (libomp) (8 threads), multi, single-socket i7-9700, 8 cores, 1 NUMA node (2026-12-09)
  measured at: AP cb8bdcb6 (709 timings, 2026-12-09), GINX cb8bdcb6 (319 timings, 2026-12-09), LMKCDEY cb8bdcb6 (320 timings, 2026-12-09)
  carried to f87b626a: cb8bdcb6 -> v1.6.2 changes the parameter table, the custom-logQ constants, the functional bootstraps, four prime-search helpers and adds one modulus switch per gate input (q above 2N); the accumulator and key-switch loops and the NTT kernels are untouched; gate-time A/B on this box in COST_PIN_CONTAINS

  same speed, better failure probability (within 2.0% of the pick's gate time):
    log2Pf -110.2 against the pick's -72.3 (33.6 bits more margin), gate +0.84%, keys 1334 MiB (+414%)
    n=570 q=8192 logQ=26 q_KS=2^15 baseKS=512 gadget=2^6:1,2^7:569

saved 1294 frontier candidates to picks.json  (feed it to `dse.py plan`)
```

The pick is the seventh row, not the first: it is 0.5 percent slower than the
fastest and holds 259 MiB of keys against 903. It is not the library's STD128
row. The library keeps STD128 at q = 2048 with map `2^7:534,2^9:36`, the pick
of the same search with q held at 2N, because the table step times every new
pick against the row the library ships, on this machine, and replaces the row
only when the pick is at least 2 percent faster: this q = 8N candidate measured
18 000 µs against 17 369 for the shipped row, 3.6 percent slower, where the
model had them 0.1 percent apart. A two-input GINX gate gains nothing from the
finer rounding at q = 8N and pays the extra modulus switch; the three- and
four-input sets are where q = 8N wins ([noise-model.md](noise-model.md#inputs-above-2n)).
The same command under `ESTIMATOR_SECURITY_MODEL=standard` with
`--key-tie-band 0` picks n = 554, logQ = 27, q = 8N, `baseKS` 512 with map
`2^7:286,2^9:268` at 16 595 µs and 1288 MiB: the q = 8N counterpart of the
STD128 row `v1.6.1` ships (n = 554, logQ = 27, q = 2N, `2^7:303,2^9:251`).
With the tie-break left on it picks `baseKS` 32 with map `2^7:331,2^9:223`,
16 744 µs and 247 MiB.

### Reading the frontier table

- **gate us** is the predicted per-gate time on the active cost regime, whose
  provenance line closes every report. **keyMiB** is bootstrapping key plus
  switching key, resident.
- **gadget** is the per-coefficient gadget map, `base:count`. A single-base set
  is `2^7:570`; the two-base rows spend margin.
- **log2Pf** is the predicted failure probability for a two-input gate at this
  ciphertext modulus; **band** is its one-sigma model uncertainty, propagated
  through the candidate's own variance shares, so it differs per row.
- **margin** is `target - certifiable - band`, where certifiable is the
  predicted log2Pf plus the 0.9-quantile penalty certification will apply
  ([verification.md](verification.md#the-search-must-select-on-the-same-statistic)):
  how many bits the candidate clears the target by after its own uncertainty is
  charged. Negative means the model cannot promise it. The `search` policy pick
  is the row with the least key material among those within 1 percent of the
  fastest with positive margin (`--key-tie-band`); `table` applies the key cap
  on top
  ([methodology.md](methodology.md#key-material-is-free-up-to-a-cap-and-priced-beyond-it)).
- **flags.** `g-misaligned` and `ks-misaligned` say the gadget or key-switch
  decomposition does not fill its top digit, so a rounding bias term applies
  (it is modelled, not a warning). `margin-unspendable` says no discrete step
  exists (whole-map or one-split digit tier, key-switch tier) that this
  candidate's remaining margin could pay for. A flag that appears on every row
  A flag that fires on every row is telling you about itself rather than about
  the candidates, so treat that as a defect to investigate.
- The front is not a chain of winners. Rows below the pick are slower but
  smaller or safer; only you know which axis matters for the deployment. The
  policy is one replaceable function, `default_policy` in `dse_enumerate.py`.

### When a search refuses, it says what to run

Four of the gates refuse because the model does not know something, and they are
not equivalent. Three are coverage gaps that a measurement closes; one is a
region the noise model has never been calibrated over. A search prints the
distinction, with the command:

```
refusals a command would fix:
  security (unpriced) (244440 candidates)
      the security cache cannot decide this (dimension, modulus) pair: it is outside what was priced. Extend it (needs Sage):
      sage -python scripts/paramsestimator/dse_security.py boundary --direct --level STD256 --dist ternary --tolerance 1
      sage -python scripts/paramsestimator/dse_security.py price --level STD256 --dist ternary --tolerance 1 --dims <ring dimension>
```

`table` prints the same thing per empty cell, grouped, so a sweep tells you in
one place which curves to price or which cells to time. A refusal for genuine
insecurity says so instead, since there is nothing to run.

### Same speed, better failure probability

The policy ranks rows whose margin clears their own band on gate time, and gate
time is quantised by the cost model, so a row costing the same within the
model's own error may sit many bits safer. The report names it when one exists:

```
  same speed, better failure probability (within 2.0% of the pick's gate time):
    log2Pf -103.5 against the pick's -72.4 (27.7 bits more margin), gate +0.69%, keys 1334 MiB (+413%)
    n=570 q=2048 logQ=26 q_KS=2^15 baseKS=512 gadget=2^6:1,2^7:569
```

Twenty-eight bits of margin for 0.7 percent of gate time; the key column is
what it costs, five times the pick's, and it is printed beside it. The window is 2 percent because that is
smaller than the cost model's own out-of-sample error, so a difference inside
it is not one anybody can measure. Nothing about "fastest" implies preferring
the riskier of two indistinguishable configurations, and the front already
holds both.

### Frontier, beats, and target search

Three different questions, three tools:

- **Target search** (`dse.py search --target T`): the cheapest configuration
  that clears a failure target of your choosing. This is the tool for "what is
  the failure-probability budget worth?"
- **Beats** (`dse_beats.py LEVEL[:TOL] ...`): the Pareto front of
  configurations that beat a *shipped* set on gate time while being **no worse
  than that set on failure probability**, both sides banded. "Shipped" means the
  row in the library's table the image carries; at the current pin that table is
  this tool's own output, so point `BINFHECONTEXT_SRC` at
  `fixtures/binfhecontext-238153db.cpp` to compare against the table the library
  shipped before any re-selection.

  Read that criterion carefully, because it is stricter than a target and
  deliberately so. `beats` does **not** ask whether a candidate meets a target
  you chose; it asks whether it is a strict improvement on what ships. So a
  configuration that comfortably meets 2^-64 is rejected by `beats` if the
  shipped set happens to deliver 2^-131 -- not because the candidate is bad, but
  because adopting it would silently lower the set's failure probability by 67
  bits. That is the right default for "should we replace this row", and the
  wrong tool for "what does my failure budget buy". Use `search --target` or
  `table` for the latter. Tolerance is per level, set to the minimum at which the
  shipped set itself certifies under the security model in force. A table
  selected under `standard` does not certify under `conservative`; the tool
  says so and compares at tolerance 1, and `ESTIMATOR_SECURITY_MODEL=standard`
  gives the like-for-like comparison ([security.md](security.md#which-attacks-are-priced)).
  An illustrative run against the pre-re-selection table, multi/libomp regime,
  under `standard`, on the cells of an earlier pin:

  ```
  STD128 shipped: gate 17582 us, keys 261 MiB, log2Pf -130.9   (tol=1, w32)
     -> NOTHING beats STD128

  STD192 shipped: gate 89345 us, keys 822 MiB, log2Pf -85.2   (tol=1, w64)
     -> 160843 beat it; Pareto front on (time, keys) has 3 points:
        method   w    word  configuration                                      gate us   speedup  keys    log2Pf
        GINX     -    w32*  n=896 q=2048 lQ=28 {2^7:784,2^10:112} qKS=2^16 bKS=32  48269   1.851x   1.29x  -93.5 +-4.5
        GINX     -    w32*  n=832 q=4096 lQ=28 {2^6:832} qKS=2^15 bKS=32           50409   1.772x   1.01x  -93.2 +-3.8
        LMKCDEY  40   w32*  n=832 q=4096 lQ=28 {2^7:832} qKS=2^15 bKS=32           59133   1.511x   0.86x  -92.5 +-3.8

  STD256Q shipped: gate 75241 us, keys 2175 MiB, log2Pf -75.7   (tol=2, w32)
     -> NOTHING beats STD256Q
  ```

  The key ratios are against a baseline whose two keys are priced at their own
  word widths. That correction matters: a set at logQ 37 holds a **64-bit
  accumulator key and a 32-bit switching key**, and the switching key is the
  larger of the two there, so pricing both at one width overstated STD192's
  baseline as 1438 MiB against a measured 826. The starred candidates' own
  figures are unaffected, since both of their keys narrow.

  STD128 and STD256Q are unbeaten because those sets already run the 32-bit key
  forms on a default build; the STD192 and STD256 wins are the 32-bit path
  (moving Q down to 2^28), not margin.
- **The frontier itself** is what both report instead of a winner. A set that
  is 5 percent slower and 4 times smaller is often the one you want, and a
  single-axis rule cannot express that.

### `w32*`

A `w32*` row runs the 32-bit accumulator inside the ordinary 64-bit build,
which is the library default whenever the key fits: Q at most 2^28 and
`digitsG * gBits + 1 <= 32` for every base in the map. No flag, no rebuild. The
shipped set it is compared against does not fit (its modulus is too wide) and
stays 64-bit, which is why the row is starred. Gate time on that path is what
the w32 cells are measured on (a genuine 32-bit build agrees within 3.3 percent
on four matched configurations). The key column of a starred row is resident
memory, and since `12858277` the library serializes a key at the width it holds
it, so that column is also what a saved key occupies; the harnesses report the
resident form's bytes for the same reason. The tool prints this legend under
every front that contains a starred row.

### Every ranking names the build it was priced on

Gate-cost cells are measured against one specific OpenFHE commit under one
thread count and one OpenMP runtime, and a method-vs-method ordering is a
property of that build rather than of the algorithms. So `search` and
`dse_beats` print the pin their numbers came from, and a cross-method
comparison additionally prints the changes known to be pending that would move
it. Select the regime with `dse.py --threads single|multi --compiler clang|gcc`
or `DSE_COST_THREADS` / `DSE_COST_COMPILER`; a regime nobody measured holds no
cells and refuses every candidate ([cost-model.md](cost-model.md#regimes)).

## Step 3: `plan`

```
dse plan --picks picks.json [--keys K] [--samples S] [--order decision|frontier]
         [--model-limited] [--all] [--out plan.cmds]
```

`plan` turns saved candidates into a runner-ready command file: one
`boolean_noise_estimate_script` invocation per key, `-K 1` each, grouped under
a `# label:` line so the per-key rows can be regrouped by candidate.

- By default it emits the policy pick. `--all` emits every frontier point.
- `--order decision` (the default) sorts rows by **decision distance**: how
  many of its own bands a candidate's predicted margin sits from the target.
  Rows under one band are ones the model cannot decide and one measurement
  can; rows far above it only confirm what the model already says.
  `--model-limited` emits only the undecidable rows. This is the adaptive
  sampling rule made concrete: spend the expensive step where it changes a
  verdict ([methodology.md](methodology.md#directed-sampling)).
- `--keys` and `--samples` size the run. The header says how many keys
  `dse_verify.resolving_keys` would need to resolve the per-key scatter at
  that sample count; fewer keys still bound the pooled sigma, they just cannot
  separate scatter from sampling ([verification.md](verification.md#sizing-a-run)).
- Labels are `pick0_n570_lq26` for a policy pick and `cand0_n570_lq26` under
  `--all` or `--model-limited`; two rows with the same label would be merged by
  `decide`, so the plan checks they are distinct.

```
# Measurement plan from picks.json
# level STD128, target -64.0, 1 candidate(s)
#
# 12 keys x 1250 gates each. dse_verify.resolving_keys says 75 keys are
# needed at this sample count to RESOLVE the per-key scatter; ...
# label: pick0_n570_lq26
# key_mib: 260
#   decision distance 1.09 bands: predicted log2Pf -72.4, band 3.6, gate 17868 us, map 128:534,512:36
build/bin/boolean_noise_estimate_script -n 570 -q 2048 -N 1024 -Q 26 -k 32768 -G 128:534,512:36 -b 32 -r 64 -s 3.19 -d 1 -t 2 -I 2 -i 1250 -K 1 -Z
build/bin/boolean_noise_estimate_script -n 570 ... -K 1 -Z      (x 12)
```

Check a generated plan before launching it: `-s` must be the input noise
(3.19), not a predicted total; `-K` must be 1; the map counts must sum to `-n`.
The plan checks all three itself, because a plan that names the wrong
configuration would be measured perfectly and answer a different question. It
verifies the input noise is the input noise and not a predicted total, that the
key count is one per process, and that the map's counts sum to the dimension:
`-s` and would have verified a different configuration.

## Step 4: `run-plan.sh`

```
JOBS=8 bash scripts/run-plan.sh plan.cmds > plan.log
```

Runs each command line, reduces its noise stream to sigma, mean and count, and
emits one `record|` line per key carrying the full parameter vector, the label,
and the binary's own `FAILURES=` count. It ends with `PLAN DONE`, which is
the marker a chain should gate on rather than the absence of a process
([measurement-practice.md](measurement-practice.md#chains-and-markers)).
`JOBS=<n>` runs n keys at once, one OpenMP thread each, within a memory budget
the plan's `# key_mib` hints size (`MEM_GIB` overrides it); records then come
out in completion order, which is why every consumer groups them by label.
Without `JOBS` the plan runs serially.

The parameter vector names **every dimension the search is free to move**
(`set=`, `baseg=`, `baserk=`, `keydist=`, `autokeys=` among them), and its
consumers exclude a row that lacks one rather than substitute a default. The
secret distribution is the example that shows why: the two distributions'
rounding terms differ by 15x, so a Gaussian LMKCDEY row scored against
ternary's `Var(s)/12` reads as 25 to 41 percent model error where the model is
within 3 percent. `dse.py validate --manifest` recovers those two fields for a
log written by a runner that lacked them.

Never measure noise without the failure count. A gate can return a clean,
low-noise encryption of the wrong bit, and no sigma-based metric sees that: a
GINX set with a Gaussian secret hides 202 wrong gates in 400 behind a sigma only
25 percent above normal. Named-set runs (`-p STD128`) carry no geometry flags, so
the record's `set=` field is the only thing that identifies them.

Timing and noise want opposite setups. `run-plan.sh` measures noise (one
single-threaded process per key, `JOBS` of them in parallel); gate time comes from
`boolean_estimate_time` on an otherwise idle machine, which is what the cost
arm does. See [measurement-practice.md](measurement-practice.md).

## Step 5: `decide`

```
dse decide plan.log --target T -q Q [--inputs 2] [--samples S] [--model-band 0]
```

For each label, `decide` computes every key's own log2Pf from that key's sigma
and realised bias, certifies the 90th-percentile key, and returns one of four
verdicts:

- **pass**: even the pessimistic end of the interval clears the target.
- **fail**: even the optimistic end misses it.
- **more keys**: undecided, and measurement is what is blocking it.
- **model-limited**: undecided, and the model band is what is blocking it.
  More keys cannot decide such a candidate; tightening a model term can.

`--model-band` belongs to candidates that are still predictions. Once a
candidate is measured its uncertainty is the measurement's; adding the model's
prediction error on top double-counts and leaves every measured row
model-limited, undecidable by construction. Leave it at 0 for a measured plan. When the run cannot resolve the per-key scatter, the certified quantile
assumes it at the measured bound (1.38 percent of sigma) and the report says
so. The statistics are in [verification.md](verification.md).

The pick above, twelve keys of 1250 gates:

```
candidate              keys  mean      spread*   certified +-unc     margin   verdict
(* spread is DECONVOLVED: the harness's own sampling error removed)
pick0_n570_lq26        12    -72.11    1.96      -69.60   0.80      5.60     PASS
    SAMPLING-LIMITED: observed spread 1.99 bits, of which 2.84 is the
    harness's own sampling error, so the per-key scatter is not visible;
    the certified quantile assumes it at the measured bound (1.4% of sigma, 1.96 bits).
    at 1250 gates/key this needs K=75 (has 12). Cheaper in total gates: 6312 gates/key with K=10 (63120 vs 93750 gates).

  correctness: 0 wrong answer(s) over 12 measured key(s)
```

The other verdicts, from twelve keys of 1250 gates on four rows of an STD128
front searched under `standard` at OpenFHE `238153db`:

| row | map | bKS | gate | keys | predicted | certified (90th-pct key) | verdict |
|---|---|---|---|---|---|---|---|
| n=516 | 2^7:516 | 128 | 16 218 µs | 565 MiB | -64.8 ± 2.6 | -62.35 ± 1.23 | fail |
| n=516 | 2^6:129, 2^7:387 | 128 | 16 642 | 569 | -65.7 ± 2.7 | -63.00 ± 1.72 | more keys (~75) |
| n=554 (pick) | 2^7:277, 2^9:277 | 256 | 16 505 | 1 153 | -68.5 ± 3.8 | -64.92 ± 0.74 | **pass** |
| n=554 | 2^7:347, 2^9:207 | 32 | 16 735 | 254 | -71.2 ± 3.6 | -68.14 ± 1.88 | **pass** |

The last row is the practical recommendation: 4.8 percent faster than the
STD128 the library shipped before the re-selection (17 238 µs measured by the
legacy selector on the same image) at the same key material. The pick is 6.1
percent faster but its key-switching base of 256 buys margin with 4.4 times the
key bytes, which the `search` policy does not weigh except on ties; `table`'s
key cap does.

## Step 6: `validate`

```
dse validate plan.log
```

Scores the noise model against every record in the log and **runs a
known-answer control first**, against sets whose sigma is already recorded in
`dse_measured.py`. If that control fails, the numbers after it are not
trustworthy and it says so instead of reporting them. A parser that has drifted
produces a uniform error across every record, which reads as a physical result
rather than as a bug, and the control is what separates the two.

It then reports in two sections, because a log can hold two kinds of row.
Rows that name a shipped set (from a `-p NAME` run) are scored against that
set's parameters; rows that carry geometry instead (everything a `plan`
measurement produces) are scored as candidates, pooled per label:

```
MEASURED candidates, this run (model against measurement):
  label                  method  sk   N      n      measured  predicted err      fails
  pick0_n570_lq26        GINX    T    1024   570    18.340    18.536      +1.07% 0

  predicted/measured sigma over 1 scored candidate: median 1.011  min 1.011  max 1.011
```

That row is from twelve keys of 1250 gates; at four keys of 100 gates sampling
alone is about 3.5 percent, so read the error against the sample count. Rows at the wrap ceiling
or outside the model's domain are printed with a note and left out of the
summary, for the same reasons the fitter excludes them.

`scripts/paramsestimator/dse_lso.py LOG...` is the companion diagnostic: a
leave-region-out error map over every measured record you give it, by
alignment, digit count, ring dimension, word, method, key-switch share, map
shape and key-switching modulus ([noise-model.md](noise-model.md#validation)).

## Generating a whole table: `dse.py table`

The four-command pipeline is right for deciding one configuration and wrong for
regenerating a table. Six levels by three arities by three methods by two
targets is 108 sets, which is 432 commands driven by hand. `table` is the
search-based flow's equivalent of the selector's `--all`, and it collapses the
same job to three commands:

```
est estimator sage -python scripts/paramsestimator/dse.py table plan \
    --levels all --methods all --inputs all --targets=-64,-128 \
    --security estimator --tolerance 1 --jobs 8 --out-dir table
est estimator env JOBS=8 bash scripts/run-plan.sh table/plan.cmds > table/plan.log
est estimator sage -python scripts/paramsestimator/dse.py table finish \
    --dir table --emit-rows --emit-labels
```

Write `--targets` with an equals sign: a bare `-64,-128` is not a plain negative
number, so argparse reads it as an option.

`plan` searches every cell, selects under the key cap and the 1 percent key
tie-break
([methodology.md](methodology.md#key-material-is-free-up-to-a-cap-and-priced-beyond-it)),
reports each one, and writes **one** measurement plan plus a manifest that
records every selection rule in force (the security model, the quantile
budget, the map refinement, the cap levels, rate and rule, the key layout).
`finish` reads the log back,
certifies each cell on the per-key quantile, and emits a pastable parameter row
and a suggested enum label:

```
set                      predicted certifiable    pooled certified   +-unc  suggested  verdict  gate us
STD128                       -72.4       -68.0     -73.2     -70.7    3.58      2^-67     PASS  17868

{ STD128,                {   26,  2048,   570,  2048,   32768,  32,      128,  64,  10, UNIFORM_TERNARY, 3.19, {{128, 534}, {512, 36}} } },
    STD128,                // STD128 : 2^(-67)
```

`repick` re-selects every cell of an existing table from its stored frontier
under the current model and policy, in about thirteen minutes, and writes a manifest
marked `repicked_from` and a plan; a fresh `plan` remains the ground truth
([methodology.md](methodology.md#refine-the-frontier-dont-enumerate-the-refinement)).
It refuses a table that was searched under a different security model, whose
stored rows were never checked against the one in force.

Two options make a `repick` cheaper than starting over. `--log OLD.log` carries
the records of every cell whose pick did not change into `T2/carried.log` and
plans only the keys still missing; `finish` reads the carried records with the
new log, and ignores any record whose parameters are not the pick's. `--merge
DIR` offers each cell the stored frontier of the same cell in another table.

A cell that `finish` leaves at `MORE KEYS` first gets more keys: append the same
plan lines for that cell, run them, and hand `finish` both logs, since every
line is an independent key. A cell that stays short at 16 keys sits too close
to its target for more keys to settle it, and is re-selected with more margin
while every other cell keeps its pick and its records:

```
est estimator sage -python scripts/paramsestimator/dse.py table repick \
    --dir table --only STD128_3_LMKCDEY --extra-margin STD128_3_LMKCDEY=1.5 \
    --log table/plan.log --log table/topup.log --out-dir table2
```

`--extra-margin CELL=BITS` selects that cell against a target stricter by
`BITS`; the cell's own target, and the one `finish` judges it on, do not move.
Size it from how far the pessimistic end of the certified interval stood from
the target, plus about a bit.

That is how ring dimension 4096 enters a table. It is outside the range the
noise model was measured over, so a search does not offer it:

```
est estimator sage -python scripts/paramsestimator/dse.py table plan \
    --levels all --methods all --inputs all --targets=-64,-128 \
    --security estimator --tolerance 1 --jobs 8 \
    --extrapolate-n 4096 --extrapolate-only --out-dir table4096
est estimator sage -python scripts/paramsestimator/dse.py table repick \
    --dir table --merge table4096 --out-dir table2
```

The first command searches that dimension alone; the second joins the two
frontiers cell by cell. A 4096 set is taken only where its gate time is below
that of the cell's pick at 2048 or below, or where the cell has no such pick;
smaller keys alone do not earn it the cell.
That comparison is on predicted gate time, which resolves about ten percent
([cost-model.md](cost-model.md#the-form)). A 4096 pick that wins by less is
worth timing against the 2048 one before either is measured for noise:
`build/bin/boolean_estimate_time` with the flags of the two plan lines, less
`-I -i -K -Z`, interleaved. `repick --only CELL` without `--merge` re-selects
the cell at 2048 or below.
Such a pick is marked `n_extrapolated`: the model's prediction there is an
extrapolation, and the set stands on its measurement.

Four things worth knowing:

- **Cells are named the way OpenFHE names them** -- the level, then `_3`/`_4`
  above arity two, then `_LMKCDEY`/`_AP` for a non-GINX method, with `LPF_` for
  a target at or below -100. That reproduces the library's naming exactly (the
  41 names of the pre-re-selection table, and the 108 rows of the current one,
  which this tool produced), which is what makes the output pastable and
  diffable.
- **An empty cell is reported, not omitted**, with the gate that refused it. "No
  configuration reaches this target" is a result a table has to state, and the
  dominant refusal says what to do about it: measure a regime, price a curve, or
  accept that the target is out of reach there.
- **`--jobs` parallelises the searches**, which is safe because they are pure
  arithmetic. It does not parallelise the measurement, which still wants the
  machine to itself.
- **The suggested label is taken from the pessimistic end** of the certified
  interval (`certified + uncertainty`, `--label-from pessimistic`) and rounded
  toward zero, to a whole bit by default, so a label never claims more than the
  measurement supports and a set tuned to a target does not give away five bits
  of it. `--label-from point` labels from the point estimate; `--round 5` keeps
  the library's multiple-of-five style.

## `costfit`, and choosing a regime

```
dse costfit gatecost.log [--word-size 32|64] [--log-q N] [--weight relative|absolute] [--emit]
```

Fits the cost cells from a `gatecost-regime.sh` log and, with `--emit`, prints
a paste-ready block. The procedure, the guards, and what each coefficient means
are in [cost-model.md](cost-model.md).

## What to keep

The measurement logs are the only durable product of a run; searches are
reproducible from the code and the cache. Keep every `plan.log` and every
`gatecost` log with the pin and regime they were taken under, because the next
pin move will want them as a before/after.
