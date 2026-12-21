# Security

Two LWE instances have to meet the level, and every tool here checks both:

```
LWE    log2(q_KS) <= boundary(n)      the switching key encrypts the secret at q_KS, not at q
RLWE   logQ       <= boundary(N)      N = cyclOrder / 2
```

The boundary is the largest integer `log2(modulus)` at which the
lattice-estimator still certifies the level for that dimension and secret
distribution. Security falls monotonically in the modulus at fixed dimension,
which is what makes the boundary well defined and lets a bisection find it in
about six estimator calls.

## Tables versus the estimator

`scripts/paramsestimator/paramstable.py` transcribes OpenFHE's own
`StandardLatticeParmSets` (from `src/core/lib/lattice/stdlatticeparms.cpp`),
which holds two generations of HomomorphicEncryption.org tables:

- **`HEStd_*`**, the 2018 standard: uniform, error and ternary secrets at each
  level, classical and quantum rows. These are the `STD128` ... `STD256Q` tables
  here.
- **`HEORG24_*`**, Table 5.2 of the 2024 Security Guidelines: ternary and error
  secrets, one table per level for classical and quantum alike, estimated with
  the MATZOV cost model. OpenFHE recommends these for new applications. They
  are one bit below the `HEStd` classical rows at N = 1024 and 2048 (two at
  256 bits) and at or above the `HEStd` quantum rows everywhere.

`max_logq` reads the table that goes with the security model in force:
`HEORG24` for a classical level under `conservative`, `HEStd` otherwise. It
interpolates between the tabulated dimensions, so it is exact at every
dimension OpenFHE tabulates. The tables hold power-of-two ring dimensions
from 1024 up (2048 up for `HEORG24` at 192 and 256 bits); 26 of the 54 quantum
shipped sets have an LWE dimension below
1024 that the table cannot index, and the fractional "table" values below
1024 are this repo's linear extrapolation off the first row.

The tables are a starting point only. Measured against the estimator at the
table's own boundary moduli (2026-09-01, estimator `53da5982`, model
`standard`):

| dim | level | dist | table logq | estimator bits | target | gap |
|---|---|---|---|---|---|---|
| 556 | STD128 | ternary | 14.66 | 137 | 128 | +9 |
| 601 | STD128 | ternary | 15.85 | 138 | 128 | +10 |
| 821 | STD192 | ternary | 15.23 | 191 | 192 | -1 |
| 1024 | STD192 | ternary | 19.00 | 188 | 192 | -4 |
| 1299 | STD256 | ternary | 18.03 | 258 | 256 | +2 |
| 716 | STD192 | error | 14.68 | 208 | 192 | +16 |

The disagreement runs in both directions. Conservative entries cost the search
candidates it could have used, and 9 to 10 bits of `q_KS` is not marginal
when key switching is the dominant noise term at the 128 family. The STD192
n = 1024 entry is optimistic by 4 bits: the table permits a modulus the
estimator says is short of the level. Both directions are reasons not to prune
on the table alone. `dse.py search --security table` still exists for a fast
first pass; `--security estimator` is the one to trust.

Under `conservative` the two are closer. At the 108 priced boundary dimensions
(twelve curves, `q_KS` 2^13 to 2^21) the table's interpolated `log2(q)` is
within 0.7 of the certified one for ternary secrets, on the optimistic side by
up to 0.6 at STD192, STD256 and the quantum levels, and 0 to 1.8 below it for
Gaussian secrets.

`generate_std_tables.py` recomputes a table cell from the estimator and is the
tool for a table update: run for (ternary, STD128) under `standard` it
reproduces OpenFHE's `HEStd` rows exactly at both N = 1024 (27) and N = 2048
(54), which is what shows those tables were derived in the same pre-hybrid,
pre-MATZOV era. It is interactive-only.

## Which attacks are priced

`ESTIMATOR_SECURITY_MODEL` selects the cost model and the deny list, and every
run prints the model it used next to its results:

| value | reduction cost model | denied attacks | STD128 keyswitch pair (n=558, q_KS=2^15, ternary) |
|---|---|---|---|
| `conservative` (default) | `MATZOV` | `bkw`, `arora-gb` only | **124 bits**, a minute or more |
| `standard` | `BDGL16` | the hybrid families, `bkw`, `arora-gb` | **128 bits**, about 1 s |

Each model reproduces one generation of OpenFHE's tables. `standard`
reproduces the `HEStd` rows (27 and 54 bits for ternary STD128 at N = 1024 and
2048). `conservative` reproduces the `HEORG24` rows: at tolerance 1 its
boundary equals the table at nine of the ten cells both hold (ternary and
error secrets, N = 1024 to 4096, estimator `53da5982`) and is one bit above at
the tenth (error, 256 bits, N = 4096: 59 against 58).

`conservative` is the default. It is the model of the tables OpenFHE
recommends for new applications, and it admits `dual_hybrid`, which is the
strongest attack at every base set of the library's BinFHE table. That table
is selected under `conservative` at tolerance 1: `dse.py search --level STD128
--target -64 --security estimator --tolerance 1` returns its STD128 row. The
table `v1.6.1` ships was selected under `standard`; what that one delivers
under each model is below. To reproduce it, or to compare against it on its
own terms, select the model it was chosen under:

```
ESTIMATOR_SECURITY_MODEL=standard docker compose run --rm estimator \
    sage -python scripts/paramsestimator/dse.py search \
    --level STD128 --target -64 --security estimator --tolerance 1 \
    --key-tie-band 0
```

`--key-tie-band 0` turns off the 1 percent key tie-break, which that table was
also selected without; the search then returns its STD128 row exactly
(n = 554, logQ = 27).

The model is part of every result. `search`, `table plan` and `doctor` print
the one in force, a table's manifest records it, and `table repick` refuses a
table that was searched under a different one, because a stored row passed the
security gate of its own model and is not re-checked.

The gap is **level-dependent**; do not carry one level's number to another. A
trailing `Q` selects the quantum path (`LaaMosPol14`), and both models use the
same quantum cost model, differing only in the deny list, so the quantum gap is
a different quantity. Measured at two keyswitch pairs of the pre-re-selection
table (ternary, 2026-08-31):

| set | classical: standard to conservative | quantum: standard to conservative |
|---|---|---|
| STD128Q (n=601, q_KS=2^15) | 138 to 134 (4 bits) | 127 to 127 (0) |
| STD192Q (n=890, q_KS=2^15) | 208 to 197 (11 bits) | 191 to 187 (4) |

Both pairs price about a bit below their nominal level even under `standard`
(127 against 128, 191 against 192).

What the base sets of the `v1.6.1` table deliver under each model, in bits, on
both instances (ternary; `dual_hybrid` is the binding attack under
`conservative` in every row; the boundary is the smallest n that certifies at
tolerance 1; measured 2026-12-09):

| set | LWE `(n, q_KS)` | standard | conservative | boundary n under conservative | ring `(N, logQ)` | standard | conservative |
|---|---|---|---|---|---|---|---|
| STD128 | 554, 2^15 | 127.0 | 124.0 | 570 (+2.9%) | 1024, 27 | 129.0 | 126.2 |
| STD192 | 820, 2^15 | 191.1 | 181.7 | 864 (+5.4%) | 2048, 28 | 265.9 | 251.8 |
| STD256 | 1077, 2^15 | 255.2 | 239.1 | 1147 (+6.5%) | 2048, 28 | 265.9 | 251.8 |
| STD128Q | 598, 2^15 | 127.0 | 127.0 | 598 (0) | 1024, 25 | 129.8 | 129.6 |
| STD192Q | 889, 2^15 | 191.2 | 187.3 | 909 (+2.2%) | 2048, 28 | not measured | not measured |
| STD256Q | 1169, 2^15 | 255.1 | 247.4 | 1206 (+3.2%) | 2048, 26 | 264.3 | 257.6 |

Under `conservative` those classical sets fall 3, 9 and 16 bits short on the
LWE side, and two rings are a bit over: STD128's needs logQ 26 at N = 1024
(131.3 bits there) and STD256's needs logQ 27 at N = 2048 (261.7). The
library's current base sets sit on the boundary column, n = 570, 864, 1147,
598, 909 and 1206 at `q_KS = 2^15`, with those two rings at logQ 26 and 27. A
search for STD128 under `conservative` (target 2^-64, tolerance 1) picks
n = 570, logQ = 26 with gadget map `{128: 534, 512: 36}` at a predicted
17 868 µs and 260 MiB of keys, which is the library's row. The same search
under `standard` picks n = 554, logQ = 27 at 16 800 µs and 247 MiB, so at this
level the model costs 6.4 percent of gate time and 5 percent of key material.
One estimator call costs 60 to 230 seconds under `conservative` against about
one under `standard`.

The estimator call takes its minimum over every attack the model prices, not
over a fixed list: with the hybrids admitted, a fixed list of three reports 128
bits at the STD128 pair where the true minimum is 126.

## Tolerance

A strict `bits >= target` test on the estimator's integer output rejects most
of what OpenFHE ships, by exactly one bit. Measured at the parameters of the
pre-re-selection table, `standard`, classical:

```
STD128   n=556  q_KS=2^15   127 against 128      STD128   n=559  128
STD128_3 n=595  q_KS=2^16   127 against 128      STD128_4 n=635  128
STD192   n=821  q_KS=2^15   191 against 192      STD192_LMKCDEY  192
STD192_3 n=876  q_KS=2^16   191 against 192      STD256   n=1299 258
STD256   N=2048 logQ=29     255 against 256      STD256_3 n=1241 261
```

Over the 41 sets of the table the library shipped before the re-selection
(`fixtures/binfhecontext-238153db.cpp`), checked on both LWE instances: 10 clear
both at tolerance 0, 29 are one bit short on the LWE side, 6 (every STD256
classical) one bit short on the RLWE side, none short by more than a bit, none
over-provisioned. The RLWE modulus equals the certified boundary exactly in 35
of 41. That is what parameters pinned to a boundary that has since moved about
a bit look like. The library's current table was searched at tolerance 1 under
`conservative` and certifies there by construction: all 108 selected rows are
one bit below nominal on the LWE side (127, 191, 255), and on the ring side 98
are at or above nominal and 10 one bit below.

So tolerance is a policy input, not a constant. `DEFAULT_TOLERANCE_BITS` is 0:
whether 127 bits satisfies "STD128" is not a question a module should answer
silently. The searches take `--tolerance 1` to admit exactly what ships and
still reject anything genuinely weaker; `dse_beats` uses the minimum tolerance
at which the shipped set itself certifies under the model in force, because
holding a candidate to a stricter bar than the incumbent is not a comparison.
Where the shipped set does not certify within 3 bits, which is every base set
but STD128Q of the `v1.6.1` table under `conservative`, it says so and compares
at tolerance 1. The
legacy selector certifies at tolerance 0, as it always did. Tolerance is part
of the cache key: a boundary at one tolerance is not the boundary at another.

## The cache

`scripts/paramsestimator/dse_security_cache.json` is read by the enumerator
with no Sage dependency, and written by `dse_security.py` under Sage. For each
key `(level, secret_dist, model, quantum, tolerance)` it stores, per dimension,
the largest integer `log2(modulus)` the estimator certifies; this collapses a
two-dimensional lookup to one number per dimension, and the enumerator's
question "is `(dim, q)` secure?" becomes `log2(q) <= boundary`. It is priced
**once per distinct instance**, not per candidate: the grid has hundreds of
millions of candidates but only a few hundred distinct `(dimension, level,
distribution)` triples.

It holds 2 335 priced dimensions over 50 keys and 385 boundaries on 37 of
them, all against lattice-estimator `53da5982`, whose sha is recorded in the
file and printed by `doctor`. The two models are priced differently, because
an estimate costs about a second under `standard` and one to four minutes
under `conservative`:

- **`standard`**, 26 keys (six levels, two distributions, tolerances 0 and 1,
  and 2 for STD256Q): every dimension on the 32-step grid, plus the boundaries
  of the ternary curves at `q_KS` 2^12 to 2^24.
- **`conservative`**, 24 keys (six levels, two distributions, tolerances 0
  and 1): the ring dimensions 512 to 4096 and the boundary `n` at `q_KS` 2^13
  to 2^21, and nothing else.

The search reads a dimension that has no entry through the boundaries around
it (`dse_security.certified_bounds`): at or above the boundary of 2^L it
certifies 2^L, and below it it does not. That rests on security rising with
`n` at fixed modulus, which is what the boundary bisection already assumes. A
pair the boundaries cannot decide, which is a `q_KS` outside the priced range,
is refused as unpriced, and the refusal prints the command that extends the
range. The legacy selector reads a dimension between two adjacent boundaries
the same way, at tolerance 0 (`certified_exact`), and prices one only where
the boundaries do not fix its modulus.

The cache is keyed by the estimator revision and the security model, **not** by
the OpenFHE pin: an OpenFHE repin leaves it valid, a lattice-estimator repin
does not, and a lookup under a different model misses rather than silently
answering.

```
sage -python scripts/paramsestimator/dse_security.py price --level STD128 [--dist ternary] [--quantum] [--dims 32:2048:32] [--tolerance 1] [--threads 4]
sage -python scripts/paramsestimator/dse_security.py boundary --level STD128 --tolerance 1 [--logqks 12:24] [--direct]
python3      scripts/paramsestimator/dse_security.py coverage [--level STD128]
sage -python scripts/paramsestimator/dse_security.py compare --level STD192
sage -python scripts/paramsestimator/dse_security.py --cache part.json boundary ...
python3      scripts/paramsestimator/dse_security.py merge part1.json part2.json ...
```

`price` fills a dimension grid (default every 32 from 32 to 2048), saving
incrementally. `coverage` lists which dimensions are priced per key, so a gap
is visible rather than inferred. `compare` puts the certified boundary next to
the closed-form table. All of them price under the model in force.

`--cache` points one process at a file of its own, and `merge` unions such
files into the repo cache. That is how to price on several cores: one process
per curve and modulus, each with its own file, merged at the end.

## Boundary dimensions

A fixed-step grid in `n` straddles the cheapest secure dimension by
construction. At STD192Q and `q_KS = 2^15` the boundary is n = 909 at tolerance
1, where a 32-step grid offers 896 (insecure there, so a grid-only search falls
back to 2^14 and worse noise) or 928 (19 wasted coefficients, about 2 percent
of the gate). The legacy selector, run as a control, is what exposes the gap:
under `standard` its bisection lands on n = 558 for STD128 at 2^15, the
tolerance-0 boundary, where the grid has 544 and 576
([legacy-flow.md](legacy-flow.md#as-a-control-for-the-search-based-flow)).

`dse_security.py boundary` bisects `n` at each `q_KS = 2^k` on the search grid
(k 12..24) with single estimator calls, about five per boundary, prices the
boundary dimension fully, and records it under `boundaries[curve][k]`. It
straddles from the priced grid, which under `standard` makes a level about 20
minutes of Sage. `--direct` needs no priced grid: it seeds the straddle from
the table row and records the boundary as soon as the next modulus up fails
there. That is how the `conservative` boundaries are priced, at several
minutes to half an hour each: twelve curves at nine moduli took 4 hours 17
minutes on eight cores. Boundaries already recorded are skipped, so extending the range prices
only the new moduli. Either way it is once per estimator revision.

The search enumerates every priced off-grid `n` for its level (boundaries and
the shipped sets' own dimensions) alongside the 32-step grid, via
`dse_security.extra_dims`.

## Shared with the legacy selector

`binfhe_params_helper.optimize_params_security` maps its bit count onto a
cache curve and reads the certified modulus at tolerance 0: from a priced
entry, or from the two boundaries a dimension lies between. On a miss it prices
that one dimension into the cache, so a dimension priced once by either tool is
free to both afterwards. The cache on a remote machine gains entries from any
run there; copy it back before syncing over it.

The cache holds the tolerance-0 boundaries at `q_KS` 2^13 to 2^21 for every
curve under `conservative` and for the ternary curves under `standard`, so a
selector run inside that range answers from the cache. A miss is a `q_KS`
outside it, or under `standard` an off-grid dimension of an error-secret curve.
It costs about 5 s under `standard` and six estimates of one to four minutes
each under `conservative`.

## What each shipped set delivers

For the table the library shipped before the re-selection: all 20 quantum sets
at their exact `(n, q_KS)`, quantum, `standard`: 4 at or
above nominal, 13 exactly one bit below (127 / 191 / 255), 2 two bits below
(STD256Q and STD256Q_LMKCDEY at n = 1242, delivering 254), and one
over-provisioned by 8 (STD128Q_LMKCDEY delivers 136 at n = 640 where STD128Q
reaches 127 at n = 601 with the same `q_KS`). The named parameter sets are
hardcoded in OpenFHE and never security-checked there: `FindRingDim` is
consulted only in the custom-logQ constructor and only for the ring dimension.

The custom-logQ constructor (`GenerateBinFHEContext(set, arbFunc, logQ, ...)`,
behind large-precision sign, floor, digit decomposition and CKKS-to-FHEW
switching) carries its own constants: n = 1347 at `q_KS = 2^35`, and a 53-bit
ring modulus at N = 2048 (26 bits at N = 1024), with the ring dimension read
from the `HEORG24_128` table. Under `conservative` those deliver 128 bits on
the LWE side, 128 on the N = 2048 ring and 131 on the N = 1024 ring. n = 1347
is the tolerance-0 boundary at `q_KS = 2^35` (`dse_security.py boundary --level
STD128 --logqks 35:35 --direct`; 1336 at tolerance 1). Through `v1.6.1` the
constants are n = 1305 with 54- and 27-bit moduli, which deliver 124 bits on
the LWE side and 126 on either ring. The path's error is set by modulus-switch
rounding (rms about 8.6 entering each stage, against a bound of 128; 6 keys,
10 800 floor evaluations, 0 wrong, measured 2026-12-11), and the larger n
costs about 3 percent of run time.
