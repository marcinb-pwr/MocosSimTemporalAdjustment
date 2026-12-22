# MocosSimTemporalAdjustment

Fit MocosSim parameters to progressively longer day prefixes, keeping several
plausible candidates at each step. Uses a bounded candidate queue and invokes
MocosSimLauncher in separate Julia processes. Tested with Julia **1.7.0** and
launcher branch **`codex/reinfection-reports`**, revision
`6db698cfb93512e0224b2d802001a2baf994f117`.
Its manifest pins [MocosSim 0.4.2](https://github.com/marcinb-pwr/MocosSim/commit/ce086f61c621004caab0541fbfac9c60eaec69d6).

For iterative calibration on a **fixed first 240 days** see the
[WCSS stage 1 guide](docs/stage1-240.md). It uses the merged episode-aware
launcher, evaluates three prefixes per trajectory and stops before the longer fit.

## Run a small test locally first

Use a Julia 1.7.0 executable for every command below (`julia --version`).
The following commands assume sibling checkouts of both projects.
Use the [replay package](docs/dec14-calibration.md#replay-one-winner-without-optimization)
to move the source to a cluster without changing existing checkouts.

```sh
git -C MocosSimLauncher fetch --no-tags origin 6db698cfb93512e0224b2d802001a2baf994f117
git -C MocosSimLauncher switch --detach 6db698cfb93512e0224b2d802001a2baf994f117
# MocosSimTemporalAdjustment should contain this integration's changes.
julia --project=MocosSimLauncher -e 'using Pkg; Pkg.instantiate()'
julia --project=MocosSimTemporalAdjustment -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
julia --project=MocosSimTemporalAdjustment MocosSimTemporalAdjustment/scripts/smoke_launcher.jl ./MocosSimLauncher
```

The last command generates a **six-person synthetic population**, a seed JSON,
observations, and an editable `fit.toml`. It runs **four real launcher processes**
at horizons of 2 and 4 days, fitting school/class parameters. No production data
or environment variables are needed. The first invocation can take longer while
Julia compiles dependencies. Use the launcher's checked-in Manifest; its MocosSim
dependency is not a registered General package.

Expected last lines:

```text
PASS: real launcher integration; 4/4 runs completed; best score = ...
Editable profile: /.../fit.toml
Best launcher config: /.../runs/best_config.json
```

This tests wiring, not scientific parameter recovery. Synthetic detections are
zero and several parameter settings may fit equally well. Outputs are retained
in the temporary directory printed by the command. To choose a persistent
location, append a **new** directory:

```sh
julia --project=MocosSimTemporalAdjustment MocosSimTemporalAdjustment/scripts/smoke_launcher.jl ./MocosSimLauncher ./smoke-output
```

## Set up the bundled Saxony profiles

The [Dec14 calibration notes](docs/dec14-calibration.md) cover the Dec2 and
Dec3 run comparison, the autonomous 730-day fit with adaptive thresholds,
paired sensitivity screening, the [Slurm starting point search](docs/dec14-calibration.md#slurm-starting-point-search)
and seed validation.

From the optimizer repository root, use Julia 1.7.0 and Git LFS. Create a
dedicated launcher checkout so the model pin applies to its own Julia project.

```sh
git lfs install --local
git lfs pull --include='experiments/*.jld2' --exclude=''
git -C ../MocosSimLauncher fetch --no-tags origin 6db698cfb93512e0224b2d802001a2baf994f117
git -C ../MocosSimLauncher worktree add --detach ../MocosSimLauncher-saxony 6db698cfb93512e0224b2d802001a2baf994f117
julia --project=../MocosSimLauncher-saxony -e '
using Pkg
Pkg.instantiate()
using MocosSimLauncher
'
julia --project=. -e 'using Pkg; Pkg.instantiate()'

export MOCOSSIM_LAUNCHER_DIR="$(cd ../MocosSimLauncher-saxony && pwd)"
export MOCOSSIM_SEED_CONFIG="$PWD/experiments/config_baseline.json"
export MOCOSSIM_GT_DIR="$PWD/gt"
julia --project=. scripts/fit_launcher.jl experiments/saxony_temporal_fast.toml --check
```

The seed JSON resolves its three JLD2 inputs relative to `experiments/`. The
profiles use the bundled `daily_age_total_detections.csv` and
`daily_age_total_deaths.csv`. The pinned MocosSim revision includes the
[quarantine and tracing fixes](docs/saxony-reinfection-fix.md).
The launcher supports [optional hospitalization multipliers by age](docs/dec14-calibration.md#hospitalization-by-age)
and household attack rate reports. Keep its checked-in manifest when moving
the fit to a new launcher checkout.

## Fit your own data

If a smoke test reports that `MocosSim` is not installed, instantiate the
**launcher** project with the same Julia executable and `JULIA_DEPOT_PATH`:

```sh
julia --project=/absolute/path/to/MocosSimLauncher -e 'using Pkg; Pkg.instantiate(); using MocosSimLauncher'
```

Instantiating the optimizer does not install the launcher's separate dependencies.
The smoke test checks that the launcher loads before starting the search. Runtime
failures include the evaluation report path and launcher stderr in the error.
Run the relative commands below from the repository root, not `experiments/`.

From the MocosSimTemporalAdjustment repository:

```sh
export MOCOSSIM_LAUNCHER_DIR=/absolute/path/to/MocosSimLauncher
export MOCOSSIM_SEED_CONFIG=/absolute/path/to/working-launcher-config.json
export MOCOSSIM_GT_DIR=/absolute/path/to/observations

# Edit the metrics in experiments/saxony_baseline.toml for your observation filenames.
julia --project=. scripts/fit_launcher.jl experiments/saxony_baseline.toml --check
julia --project=. scripts/fit_launcher.jl experiments/saxony_baseline.toml
```

`--check` validates the profile, mappings, input paths and observations without
starting a simulation or creating output directories. It rejects Git LFS
pointers and checks that JLD2 containers can be opened. Launcher instantiation
and dataset schema checks are separate. In the TOML file,
`${VARIABLE}` placeholders are expanded in paths. Literal absolute paths work
too. Other paths are relative to that TOML file. The launcher Julia executable
defaults to the same executable running the optimizer; override `julia_bin` when
needed. Typographical errors in configuration keys fail preflight.

Input paths **inside the seed JSON** are resolved relative to the seed JSON's
directory. If the working seed was authored relative to the launcher checkout,
set `launcher.input_base_dir` to that checkout. Population, contact-matrix,
immunity-event and other `*_path` inputs must exist. Each simulation runs with
the launcher checkout as its working directory.

Observations are simple unquoted CSVs:

```csv
day,value
1,10
2,12
4,15
```

Days are one-based: day 1 represents simulation times `[0, 1)`. Gaps, blank
values, `NA`, `missing` and `-1` denote missing observations; they do not shift
later days and are never converted to zero. Other negative/nonfinite counts,
duplicate days and unordered days are errors. You must align the simulation's
day zero with the observations yourself. `daily_hospitalizations` is daily
**admissions**, not hospital occupancy.

## Configure day steps, tolerance and search effort

All of these settings go in `[search]`:

| Setting | Meaning | Example |
| --- | --- | --- |
| `optimizer` | `"bayesian"` for adaptive proposals or `"heuristic"` for survivor mutations | `"bayesian"` |
| `bayesian_batch_size` | Maximum new proposals per Bayesian update, independent of the worker limit | `8` |
| `start_day` | First prefix to fit | `14` |
| `step_days` | Number of days added at each stage | `14` |
| `end_day` | Last fitting day; always included | `84` |
| `horizons` | Explicit alternative to the three day settings | `[14, 21, 35, 49, 63, 77, 84]` |
| `include_base_candidate` | Evaluate the seed JSON's fitted values at the first stage | `true` |
| `refit_previous_intervals` | Number of preceding temporal intervals to fit jointly with the active interval | `1` |
| `score_tolerance` | Acceptable combined normalized error at each stage; omit to disable | `0.20` |
| `require_tolerance` | Stop after saving a checkpoint if the stage misses the tolerance | `true` |
| `max_rounds_per_horizon` | Maximum refinement rounds at each stage | `5` |
| `survivors` | Number of candidate parameter sets retained | `12` |
| `random_starts` | First-round proposal budget; later rounds use one quarter, at least one | `48` |
| `trials_per_survivor` | Additional proposals per parent in later rounds/stages | `8` |
| `repetitions` | Separate launcher invocations per candidate | `3` |
| `min_successful_replicates` | Minimum finite results per candidate. Launcher profiles default to all repetitions. | `2` |
| `initial_radius` | Gaussian mutation standard deviation in normalized parameter space | `0.20` |
| `radius_decay` | Multiplier applied after each completed stage | `0.75` |
| `min_separation` | Preferred Euclidean distance between survivors in normalized space | `0.03` |
| `seed` | Optimizer RNG seed | `42` |
| `checkpoint_dir` | Directory for stage checkpoints | `"../runs/fit/checkpoints"` |

For calibration, extend the fitting window by 7 to 14 days per stage. The
bundled Saxony profiles use 14-day steps.

A stage stops refining as soon as its **best candidate** meets
`score_tolerance`; otherwise it uses its round budget. With `require_tolerance =
true`, an unmet target stops the search before extending the horizon. Set it to
`false` to continue on budget exhaustion and record the unmet target. Tolerance
does not require every survivor or every metric to pass independently. Without
`score_tolerance`, all configured rounds run. The Julia API defaults to one
round per horizon, no score threshold, and one repetition.

The radius is a parameter step, **not a fit tolerance**. For linear bounds
`[0.05, 0.30]`, radius `0.20` gives a mutation standard deviation of `0.05` in
that parameter before boundary clipping. `scale = "log"` uses log-space bounds.
The radius decays once per stage, with a floor of `1e-4`. Set `radius_decay = 1.0`
for a constant search radius.

Each later round evaluates up to `survivors * (1 + trials_per_survivor) +
max(1, random_starts ÷ 4)` proposals, times `repetitions`. Start small when
checking your machine; the example's larger settings can launch thousands of
simulations. `execution.max_workers` controls concurrent candidate evaluations;
`launcher.threads` controls threads **inside each launcher process**.

### Fit with Bayesian proposals

The two temporal Saxony profiles use `optimizer = "bayesian"`. At each horizon,
the search re-scores inherited survivors on paired seeds and draws a small
random starting batch. A Matérn-5/2 Gaussian process then models the combined
score and chooses each new batch from feasible random and local proposals. The
model includes frozen past modulation values as context. Each new horizon
starts a new score history. The search keeps the best eligible candidates from
all rounds at that horizon and checks the tolerance after each batch.

The initial re-scoring and random starting points count toward the round
budget. When there are too few finite scores to fit the process, proposals come
from the feasible pool. Exact resume restores the optimizer and its batch size
from the checkpoint. To resume an older heuristic checkpoint with the same
algorithm, set `optimizer = "heuristic"` or omit the setting. Use the existing
warm-start command to switch optimizers between temporal stages.

From Julia, pass `optimizer=:bayesian` and optionally `bayesian_batch_size=8`
to `temporal_search`. Without an explicit method or checkpoint, the Julia API
and custom TOML profiles use the heuristic.

## Run candidates concurrently

For the 8-core Intel i9 / 64 GB local machine, start with this configuration:

```toml
[launcher]
# Other launcher paths/settings as before.
threads = 1
num_trajectories = 1

[execution]
max_workers = 4
progress = true
progress_interval_seconds = 30.0
```

At most four candidates are evaluated at once. Each worker runs its candidate's
three repetitions sequentially, then takes the next candidate. Simulations run
in independent processes and isolated output directories. Scoring runs in the
optimizer as each simulation finishes. Tasks share a single scheduler thread
for scoring/JLD2 I/O; no multithreaded access to JLD2 is introduced. This queue
overlaps external processes and waiting; custom CPU-only Julia evaluators do
not become CPU-parallel just by increasing the worker count.

The launcher parallelizes trajectories, not the event loop within a single
trajectory. With `num_trajectories = 1`, extra launcher threads allocate unused
simulation states. One thread per process plus several candidate workers uses
the machine more efficiently. Each worker still needs memory for its population,
simulation state and events; memory usage grows with the worker limit. The
default worker limit is one when `[execution]` is omitted. The supplied Saxony
profile explicitly uses four workers. No `julia --threads=4` flag is required
for the optimizer process.

You will see progress such as:

```text
day=42 round=2/5 workers=4 candidates=120 runs=360
day=42 round=2/5 completed=60/360 failed=0 elapsed_minutes=12.0 eta_minutes=60.0
```

Counts refer to individual evaluator calls (one launcher process per repetition),
including failed runs. ETA is an estimate for the current round. It updates on
completions, so a long run can leave the display unchanged. The queue preserves
proposal ordering and seed assignment; results are selected after the entire
round, using the same rules as sequential execution. It changes wall time, not
the number of candidate simulations. Every invocation still starts a fresh
launcher process, so Julia startup and compilation costs remain.

### Dispatch candidate evaluations with Slurm

The default backend remains local. To submit each candidate evaluation as a
Slurm array task, configure the fit profile:

```toml
[execution]
backend = "slurm"
max_workers = 8
progress = true

[execution.slurm]
cpus_per_task = 1
memory = "20G" # per array task; set this to the cluster's measured requirement
time_limit = "01:15:00"
poll_interval_seconds = 10.0
# Pass site-specific options as individual argv entries.
sbatch_args = ["--account=YOUR_ACCOUNT", "--partition=YOUR_PARTITION"]
# Optional controller-side deadline; omit it to wait for Slurm terminal status.
# wait_timeout_seconds = 7200.0
```

Run `fit_launcher.jl` from a controller job submitted to Slurm, rather than
from a login node unless local policy permits it. The controller submits one
array per candidate batch, throttled to `max_workers`; each task runs one
candidate/seed simulation. It reads the resulting JLD2 files and performs
scoring itself. `cpus_per_task`, `memory`, and `time_limit` apply to every array
task, so total requested resources scale with the array concurrency.

The controller and compute nodes must see the repository, launcher project,
candidate work directories, observations, and baseline input files at the same
paths. The worker requires `bash` and a Julia executable available at the
configured path. Instantiate both Julia project environments once before
submission; array tasks must not mutate a shared package depot. `sbatch`,
`squeue`, and `scancel` must be available to the controller. Slurm arrays and
outputs are isolated under a unique subdirectory of the configured
`launcher.output_dir`. Worker statuses are written atomically so the controller
can detect failed or interrupted tasks. Candidate logs and reports persist after
the controller exits.

Execution settings are separate from the serialized `SearchOptions`: existing
stage checkpoints remain readable, and the worker count may change on resume.
The current process cannot switch to the new queue live. To preserve a long
running fit, let the current stage complete, stop before running additional
stages if practical, and restart with `--resume` from its accepted checkpoint:

```sh
# From the repository root, after the current stage has saved its checkpoint.
git pull --ff-only
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=. scripts/fit_launcher.jl experiments/saxony_baseline.toml --resume runs/launcher-fit/checkpoints/stage_003_day_42.jls
```

Keep the existing `[search]`, parameters, observations, seed configuration and
model version unchanged when resuming. Preserve your own TOML edits when pulling
the updated sample profile. Mid-stage progress is not checkpointed; stopping
during day 42 requires repeating day 42 from the day-28 checkpoint. An unmet
mandatory-tolerance stage cannot be skipped via resume. Ctrl-C/error handling
stops scheduling new candidates and terminates active launcher children.

In the Julia API, pass `execution=ExecutionOptions(max_workers=4, progress=true)`
to `temporal_search`. The API is quiet by default; TOML-driven fits enable
progress by default.

`execution.batch_size` is an alias for `execution.max_workers`. Use either name,
not both. For example, `[execution] batch_size = 8` permits eight concurrent
candidate simulations. This setting belongs in the **fit TOML**, since the
optimizer owns the queue. `launcher.threads = 1` still controls each simulation.

## Fit only the current temporal interval

`experiments/saxony_temporal.toml` extends the scalar Saxony profile with all
three modulation vectors and eight candidate workers. The scalar-only profile
is retained so existing experiments can continue with exact resume.

```toml
[[temporal_parameters]]
path = "infection_modulation"
lower = 0.05
upper = 1.00

[[temporal_parameters]]
path = "mild_detection_modulation"
lower = 0.05
upper = 1.00

[[temporal_parameters]]
path = "tracing_modulation"
lower = 0.05
upper = 1.00
```

Bounds are editable search choices, not calibrated confidence intervals. All
baseline entries must be within their vector's bounds. The vectors and their
breakpoints come from the launcher's seed JSON; they are not replaced with a new
grid. The modulation must be `IntervalsModulations`, with `weight_days=1` and
both case/death weights zero, so that its input is the simulation day.

MocosSim selects an event's interval with `searchsortedlast(interval_times, time) + 1`.
Launcher output day `d` bins event times `[d-1,d)`, so a horizon `H` scores
`[0,H)`. The fitter selects the interval containing the end of that scored
prefix, using `searchsortedfirst(interval_times, H)` (one-based indexing):

| Horizon | Active interval with 30-day breakpoints | Fitted vector entry |
| --- | --- | --- |
| 14, 28, 30 | `[0,30)` | `interval_values[1]` |
| 42, 56, 60 | `[30,60)` | `interval_values[2]` |
| 70, 84, 90 | `[60,90)` | `interval_values[3]` |
| 120 | `[90,120)` | `interval_values[4]` |

Only the interval containing the **last scored event times** is changed, even if
a stage spans several intervals. At an exact boundary it is the interval ending
there: the interval starting there contributes to output day `H+1`. Earlier entries remain frozen within each survivor's
history; future entries retain baseline values until their interval becomes
active. A new random proposal inherits one survivor's history and randomizes
only its active temporal entries and scalar parameters. Mutations also change
only active entries and scalars. Retained parents are re-evaluated as before.
The three vectors can use different breakpoints. Diversity is measured over the
currently fitted entries and scalars. The score still covers the full prefix
from day zero, and each simulation reruns that prefix.

School, class, and age coupling keep their existing mutation/radius rules. They
are global parameters, so changing them can affect earlier days even when older
temporal entries are frozen.

Without temporal step constraints, re-evaluated parents are unchanged. After
warm start from a scalar checkpoint, retained candidates begin with baseline
temporal vectors; the 12 random candidates and 96 mutations can vary the active
entries. With `max_step` enabled, an inherited active entry outside its allowed
band is projected into that band before evaluation. Earlier entries stay frozen.
Each candidate has three repetitions, so a few early output directories with
identical temporal vectors are expected. The scalar-only
`saxony_baseline.toml --resume ...` command keeps temporal vectors fixed for
**every** candidate. Switch to the temporal profile with `--warm-start` to add
those parameters.

Normal progress identifies the loaded profile and whether temporal fitting is
enabled. For temporal rounds it also prints retained/random/mutated proposal
counts, each active interval, and its proposed minimum, maximum and number of
distinct values before simulations start. Each `evaluation.json` records
`fitted_parameters`; a scalar-only run lists just the three scalar values.

Start a fresh temporal experiment with:

```sh
julia --project=. scripts/fit_launcher.jl experiments/saxony_temporal.toml --check
julia --project=. scripts/fit_launcher.jl experiments/saxony_temporal.toml
```

To carry the uploaded scalar-only day-42 survivors into a **new experiment**:

```sh
# The new profile writes to runs/saxony-temporal, preserving the original fit.
julia --project=. scripts/fit_launcher.jl experiments/saxony_temporal.toml \
  --warm-start runs/launcher-fit/checkpoints/stage_003_day_42.jls
```

Warm start preserves scalar survivor values within the requested bounds, the optimizer RNG and next radius,
then starts at the next horizon (day 56 in this example). Temporal values begin
with the current seed JSON's baseline; earlier intervals were not retrospectively
fitted. Old scores are not reused for subsequent stages. Scalar names and scales
must match; scalar bounds may change, and inherited scalar values are clipped
to the new bounds before evaluation (the clipping count is printed). Search
settings must match for the retained search structure. A warm start can change
the repetition count, score tolerance, proposal and round budgets, radius
settings, output paths and remaining horizon schedule. The completed horizon
prefix must match. Use separate output/checkpoint directories to retain
the previous experiment. Changing the baseline also makes this a new experiment.

For later continuations of that temporal experiment, use `--resume`, not
`--warm-start`. Exact resume checks temporal definitions, baseline vector values
and breakpoints, constraints and penalty weights in addition to the existing
parameter/search checks. To change constraints on an existing temporal
experiment, use `--warm-start` with its accepted checkpoint and identical
temporal definitions. That preserves earlier fitted entries; it does not repair
old historical jumps retroactively. It assumes
the same launcher/model, observations and remaining seed configuration.

Temporal checkpoints now record `temporal_interval_policy = "scored_prefix_v2"`.
Older code selected the next interval when a horizon exactly matched a
breakpoint, although that interval was outside the scored prefix. Exact resume
rejects such old checkpoints when their schedule includes boundaries; start a
fresh experiment for consistent historical fitting, or explicitly warm start
with the understanding that previously frozen history is retained. Old schedules
without exact boundary hits, such as 14/28/42/56/70/84 on a 30-day grid, retain
their previous selection and can still resume with otherwise identical settings.

If warm starting a checkpoint that failed its original tolerance, the fitter
retries that same horizon with its survivors and original radius. It never skips
the failed horizon. Exact resume still rejects an unaccepted stage.

### Limit jumps and discourage reversals

The supplied temporal profile includes:

```toml
[temporal_constraints]
max_step = 0.15
smoothness_weight = 0.20
reversal_weight = 0.10
```

`max_step` is the main hard limit, in **absolute modulation-value units**.
If the preceding interval's value is `0.60`, the active value must stay in
`[0.45,0.75]`, intersected with its configured global bounds. This is relative
to each survivor's preceding interval, not to the last mutation or iteration;
successive rounds cannot drift beyond it. For entry 1, which has no preceding
interval, the seed entry is the anchor. Random proposals sample inside the band;
mutations and inherited active entries are clipped to it. Earlier and future
entries are untouched. Omit `max_step` to retain unrestricted global bounds.

With `refit_previous_intervals`, each fitted interval is bounded against the
preceding value as the proposal moves forward in time.

Soft penalties follow the approach in
[MocosSimCMAESOptimizer](https://github.com/marcinb-pwr/MocosSimCMAESOptimizer/blob/c07a1eb/src/MocosSimCMAESOptimizer.jl#L3325):

* Smoothness is the mean absolute adjacent difference plus the mean absolute
  change in those differences (curvature).
* Reversal is the fraction of nonzero adjacent differences that switch sign.
  Flat segments are skipped, so a plateau does not hide a reversal.

Both terms use only entries through the currently active interval and are
averaged across all configured temporal vectors. Future baseline values cannot
affect the current penalty. Unlike the reference optimizer's infection-only
extrema term, reversal control here applies to all three vectors and does not
penalize boundary hits. A genuine turning point remains possible when the data
fit improves enough; there is no permanent monotonicity constraint.

```text
candidate score = median(data replicate losses)
                + smoothness_weight * smoothness
                + reversal_weight * reversal
```

Selection and `score_tolerance` use this combined score. Per-run
`evaluation.json` and checkpoint `replicate_scores` remain data-only;
`fit_result.json` exposes `data_score` and `temporal_regularization` alongside
the combined `score`. Each weight defaults to zero when omitted; set both to
zero for only the hard step constraint. Omitting the entire section preserves
the old unconstrained behavior. These settings do not alter school/class/age
coupling mutation rules. Changing them requires a fresh fit or explicit warm
start, not exact resume. Preserve the previous experiment's output/checkpoints
in separate directories when making such changes.

### Fast exploration, then validate with more seeds

`experiments/saxony_temporal_fast.toml` retains the temporal profile's bounds,
step limits, penalty weights, eight workers and search population. It changes
`search.repetitions` to **1**, keeps the same **0.65** tolerance, and uses separate
output/checkpoint directories under `runs/saxony-temporal-fast`.

At later horizons the round budget is 120 candidates × 1 seed = **120
simulations**, versus 360 with three seeds. Bayesian fitting can stop after a
batch reaches the tolerance. A candidate's score on one seed can be sensitive
to simulation randomness.

```sh
julia --project=. scripts/fit_launcher.jl experiments/saxony_temporal_fast.toml --check
julia --project=. scripts/fit_launcher.jl experiments/saxony_temporal_fast.toml \
  --warm-start runs/launcher-fit/checkpoints/stage_003_day_42.jls
```

Changing an already running fit's TOML has no effect on that process. Restart
with `--warm-start`, since repetition count/tolerance changes are not exact
resume. Use the checkpoint matching the progress you want to retain. Rounds
within an unfinished stage are not checkpointed, so stopping such a stage means
repeating it from the previous checkpoint. A completed failed-stage checkpoint
can instead be warm-started to retry that horizon with its best survivors.

Validate the best three survivors of the fast experiment using five fresh seeds
and the same 0.65 tolerance (15 simulations, no parameter search):

```sh
julia --project=. scripts/validate_launcher.jl experiments/saxony_temporal_fast.toml \
  runs/saxony-temporal-fast/checkpoints/stage_006_day_84.jls 5 3 0.65
```

The positional options after the checkpoint are `SEEDS`, `TOP_N`, `TOLERANCE`,
with defaults `5`, `3` and `0.65` for standard profiles. An autonomous fit
uses the saved horizon's learned threshold. Any stage checkpoint may be checked. Use a profile
with the same parameter/temporal definitions, constraints, seed JSON, model and
observations; its exploration repetition count and threshold do not control
validation. Seeds are paired across candidates, distinct from that checkpoint's
training seeds, and reproducible with validation RNG seed 2026. The Julia API
`validate_launcher(...; seed=...)` allows another validation seed.

The command prints a new validation directory containing `validation_result.json`,
individual launcher reports and the best validated config. It re-ranks finalists
and reports all replicate losses, their standard deviation, the median data
score, penalties and whether each meets the validation threshold. Failed
replicates fail the candidate. It does not edit the checkpoint, retroactively
accept earlier stages, or advance the optimizer. A failed validation remains an
exploration result requiring further fitting. The standalone validation command
exits with status 1 when the best finite score misses the threshold. It writes
the report first and leaves the fit and checkpoint available for continued work.

Each candidate worker runs its seeds sequentially, so validating three finalists
uses up to three simultaneous launchers. Set `TOP_N` to 8 to use up to eight
workers (40 simulations at five seeds). The original temporal profile remains
available for three-seed, 0.65-threshold fitting throughout.

Single-trajectory runs of the refreshed baseline completed through days 550 and
600 on Julia 1.7.0, peaking at 2.26 and 3.00 GiB RSS. Reproduction details and
measured results are in [`experiments/omicron_smoke_results.json`](experiments/omicron_smoke_results.json).
These establish runtime stability for one seed, not a calibrated Omicron fit.
The historical smoke test used an exporter that retained at most one infection
and detection per person. The episode-aware launcher above records each event
at simulation time. Start a fresh fit or replay the selected seeds to compute
comparable scores. See [episode reporting and replay](docs/dec14-calibration.md#episode-reporting-and-replay).

### Measure memory for 4, 6 and 8 workers

Use a previously generated `config_candidate.json` containing absolute input
paths. The Python 3 helper needs no extra packages and works on macOS and Linux:

```sh
python3 scripts/benchmark_launcher_memory.py runs/launcher-fit/day_42_seed_EXAMPLE/config_candidate.json \
  --project ./MocosSimLauncher --workers 4 6 8 --days 42 \
  --limit-gib 48 --output runs/memory-benchmark
```

Replace the example candidate directory with an actual run directory. Run this
after stopping the fit so competing simulations do not distort the comparison.
The output directory must be new. Use `--julia /path/to/julia` if needed.
Each batch runs that many simulations with one thread and one trajectory per
process, preserving the candidate's parameters and using consecutive seeds.
JSON/CSV reports include peak aggregate RSS, peak individual RSS, elapsed time,
and exit codes. The total is the largest simultaneous sum sampled every 0.25 s,
not the sum of individual historical peaks. Shared pages are counted per process;
this can overestimate physical RAM. The optimizer, other applications and OS
memory are excluded. The default 48 GiB stop threshold leaves headroom on a
64 GB machine; it is a sampled guard, not a hard memory limit. A stopped/failed
batch is incomplete and prevents larger batches from starting. Longer horizons
and different epidemic trajectories can have higher peaks, so these results
are measurements for the tested inputs, not an upper bound for all fits.

## How mutations work

For each retained parent, every fitted parameter is perturbed independently:

```text
u = (value - lower) / (upper - lower)
u_new = clamp(u + radius * randn(), 0, 1)
value_new = lower + u_new * (upper - lower)
```

Log-scaled parameters use the corresponding normalization and inverse mapping in
log space. One mutation changes all fitted coordinates, rather than choosing one
coordinate. There is no crossover. The parent itself is also proposed again,
along with fresh random candidates. Each parent generates
`trials_per_survivor` mutations.

With `initial_radius=0.20` and `radius_decay=0.75`, the radius is `0.20`, `0.15`,
`0.1125`, ... at successive horizons. It is fixed across rounds within a stage.
The first round at the first horizon generates random proposals (and any
explicit initial guesses) without mutations. Clipping can produce identical
candidates at a boundary; the current implementation does not deduplicate them
or cache repeated parent evaluations.

## Score and parameter mappings

For each metric and trajectory, the built-in objective computes RMSE divided by
`max(mean(abs(observed)), 1)` over the observed days of the current prefix. An
explicit metric `scale` replaces that denominator. Metric scores are averaged
over trajectories and combined as `sum(weight * score) / sum(weight)`.

`[scoring].smoothing_days = 7` applies the same trailing average to observations
and predictions; `1` disables smoothing. Windows containing missing observations
are skipped as a whole, preserving day identity. No values after the stage's
horizon affect the score or normalization. A tolerance of `0.20` means combined
normalized RMSE at most 0.20; it is not a per-day 20% error bound. Changing
weights, smoothing or scales changes its interpretation. Keep a separate test
period outside `end_day` for evaluating generalization.

Each `[[parameters]]` maps a name and bounds to a numeric JSON `path`, e.g.
`transmission_probabilities.school`, `transmission_probabilities.class`, or
`infection_modulation.params.interval_values[1]`. Array indices are **one-based**.
Use `integer = true` for integer-valued launcher fields such as
`imported_cases[1].params.num_infections`. Only the optional school/class keys
are inserted automatically; other paths must already exist. Bound choices in
the example are illustrative, not recommended scientific priors.

This implementation optimizes a fixed parameter list. It does not automatically
unlock additional modulation intervals as time increases. Start with scalars;
explicitly indexed interval parameters are supported, but future-only intervals
are not identifiable from earlier horizons.

`[[metrics]]` can reference any daily output metric from this branch, including
`daily_student_detections` and `daily_age_05_14_detections`. Each selected metric
must exist in every trajectory and have usable observations. There are no
implicit CSV filename aliases: `file` always names the actual source.

## Outputs, failures and resume

For the Saxony `UnderObservation` quarantine assertion or `Healthy` forward
tracing assertion, see [the model regression fix](docs/saxony-reinfection-fix.md).
The fix must be installed in the launcher environment.

Each adapter invocation retains its effective `config_candidate.json`,
`output_daily.jld2`, `stdout.log`, `stderr.log` and
`evaluation.json`. The adapter sets `stop_simulation_time`, `params_seed`,
`num_trajectories` and a zero `window_start`; the seed JSON is never modified.
It starts from day zero for each candidate, without simulator-state reuse.

Daily output supplies trajectory validation and scoring. The optional
`launcher.write_summary` requires a launcher that supports the simulator's
infection forest. Older summary writers expect `state.forest.inedges`.

The bundled Dec14 profiles set `launcher.write_household_attack_rate = true`
for local and Slurm evaluations. The default CLI uses the launcher's
`extra_outputs` interface to calculate the rate from the in-memory
infection forest. Each candidate writes `household_attack_rate.json` and
includes it in `evaluation.json` under `household_attack_rate`. It contains
one summary per trajectory, with households and care units reported separately.
Pool across seeds or trajectories by dividing summed `secondary_cases` by
summed `contacts` within the same horizon and group. A zero denominator
yields `null`. The rate is a diagnostic outside the fit objective.

Previously saved starting-point results can still be reused. A legacy result
without the summary records `household_attack_rate: null` when reused with
this setting. New evaluations with the setting enabled require the summary.
See [setup on WCSS](docs/dec14-calibration.md#household-attack-rate-on-wcss).

Nonzero process exits, timeouts, missing/malformed output, missing trajectories,
short series and nonfinite/negative predictions fail the invocation. Short
series are not silently padded: this may reject a genuinely extinct epidemic,
which needs an explicit termination/padding policy before using this adapter
for that case. Candidates must meet the configured minimum number of successful
replicates to advance. Their score uses the median of successful repetitions. Candidates
at a stage share replicate seeds for paired comparisons; changing `params_seed`
does not by itself establish independence of all simulator RNG streams.

The adapter kills a timed-out launcher process and records the error. Its
`launcher.timeout_seconds` includes Julia startup and compilation time. The
launcher must already have its dependencies installed.

A successful fit writes `best_config.json` (directly runnable with the launcher)
and `fit_result.json`. The exported configuration uses the finalist's first
successful replicate seed. The result records that seed and uses `null` for
failed replicate scores.

Stage checkpoints include sorted survivors and `round_evaluations` with every
proposal in each round, including rejected proposals. Pair each proposal's
`replicate_scores` with the stage's `replicate_seeds` to inspect each attempt.
Resume restores the replicate minimum, RNG state and radius **after an
accepted stage** with identical search options and parameters:

```sh
julia --project=. scripts/fit_launcher.jl experiments/saxony_baseline.toml --resume runs/launcher-fit/checkpoints/stage_003_day_42.jls
```

Keep launcher version, seed JSON, observations and scoring settings unchanged
for equivalent results. Exact resume covers optimizer state between stages; an
interrupted stage is recomputed. Checkpoints from the earlier implementation
cannot be resumed exactly. A failed mandatory-tolerance stage cannot be skipped
via resume; adjust the configuration and start a fresh run instead.

## Custom evaluators

The original generic API remains available:

```julia
using MocosSimTemporalAdjustment
parameters = [Parameter(:rate, 0.01, 1.0; scale=:log)]
evaluator(values, horizon, seed) = (values[:rate] - 0.3)^2
options = SearchOptions(horizons=day_horizons(start_day=7, step_days=7, end_day=28),
    score_tolerance=0.01, max_rounds_per_horizon=5, checkpoint_dir="runs/custom")
finalists = temporal_search(evaluator, parameters; options=options)
```

Custom evaluator exceptions propagate; the launcher adapter converts operational
simulation failures into logged `Inf` results. For the Julia API, construct
`LauncherConfig`, `MetricTarget`, and `LauncherEvaluator` directly, or call
`load_fit_config` / `fit_launcher` with a TOML profile.

Custom searches default to a strict majority of successful replicates. Pass
`min_successful_replicates` to `temporal_search` to change it. With no
eligible survivors after refinement, the search saves a checkpoint and stops.
The Julia API resumes via `temporal_search(evaluator, parameters; options,
resume_from=checkpoint_path)`.

## Run a six-month synthetic recovery

From the repository root, run:

```sh
julia --project=. examples/recover_synthetic.jl
```

The script draws a hidden baseline, trend, and seasonal amplitude, then saves 180
daily observations to `target.csv`. It loads that file and fits from independent
random starts. The fitting window starts at 14 days and grows by 14 days at
each stage, with a final 12-day step to day 180. The script prints the true and
fitted parameters and fails if the full-period trajectory RMSE exceeds 0.02 or
any absolute parameter error exceeds 0.04. These bounds measure recovery
against the known target. The script prints the output location and writes stage
checkpoints beside the CSV.

The default seed makes the example repeatable. Pass an output root and a seed to
generate a different target, for example
`julia --project=. examples/recover_synthetic.jl /tmp 42`.

## Warm up the Saxony global parameters

After [setting up the bundled Saxony profiles](#set-up-the-bundled-saxony-profiles),
use the grid profile to compare global parameters over the same 180 days.

```sh
julia --project=. scripts/grid_warmup.jl experiments/saxony_grid.toml --check
julia --project=. scripts/grid_warmup.jl experiments/saxony_grid.toml
```

By default the first round evaluates all 81 combinations of the baseline and
±5% of the baseline for each of `contact_tracing.probability`,
`mild_detection_prob`, `transmission_probabilities.age_coupling_param`, and
`transmission_probabilities.household`. Every evaluation uses the profile's
same `seed = 42` and one trajectory. The detection delay, severity multipliers,
and temporal modulation vectors come from the baseline JSON.

Set the center configuration and run one round at ±10% with the following commands.

```sh
export MOCOSSIM_SEED_CONFIG="/absolute/path/to/center_config.json"
julia --project=. scripts/grid_warmup.jl experiments/saxony_grid.toml --step 0.10 --rounds 1
```

`--step` is a fraction of each parameter's center value and supports multiples
of 0.0125. All three initial levels must fit the parameter bounds. `--rounds`
overrides the profile's round limit. Add `--check` to print the levels and
evaluation budget before running.

The loss is the larger of the two absolute relative errors in cumulative
detections and deaths, scaled by the preferred tolerances of 25% and 30%,
respectively. The score adds `(distance_to_attack_rate_band / 0.02)^2` for
household attack rates outside 23–27%. A configuration meets the warmup
tolerances when its detection error is at most 40%, its death error is at most
50%, and its household attack rate is in the band. Complete observation
coverage is required. The dark figure, total infection episodes divided by
successful detections in the window, is reported against 2–4 as a diagnostic.
Death totals use the death times sampled by the model's disease progression
for each infection episode.

The attack rate pools multi-person households with exactly one introduction
in the window. An introduction is an infection with an outside source or an
imported infection. Every member except the index case enters the denominator,
including members of households where the infection never spreads. The numerator
counts each member's first infection in the chain, including direct transmission
from the index case and later generations transmitted by other household members.
For a day-180 run, a household qualifies only if every infection, including
reinfections, occurred at simulation time 166 days or earlier. Groups of at
least 10 people all aged 80 or older are reported separately as care units.
The report includes the numbers of households with no onward spread and those
excluded by the cutoff or by multiple introductions.

When a better point improves the loss by at least 1% at the edge of a grid,
the next round moves the center at the same step. Entering the warmup
tolerances also counts as an improvement. Otherwise the step shrinks toward
the minimum of 1.25% of the baseline. Each round can follow two distinct
centers and reuses any point already evaluated with the fixed seed. The search
reports convergence after two rounds with less than 1% improvement when the
neighborhoods at 1.25% are covered and the best point meets the warmup
tolerances. A plateau outside the tolerances, a failed evaluation in the final
neighborhoods, or reaching the configured round limit has its own stop reason.

`grid_result.json` is updated after each round. It records per-parameter
sensitivity from matched triples in the initial grid (`minus_step` and
`plus_step`), the scored points, and paths to up to four competing starting
JSON configurations. Competitors must
be in the same tolerance category, within 2% of the best loss, and differ by
at least 5% of the baseline in one parameter. Use a selected JSON as
`MOCOSSIM_SEED_CONFIG` for a new temporal run. The temporal profile determines
which parameters that run fits again.

## Compare optimization methods at a fixed horizon

After [setting up the bundled Saxony profiles](#set-up-the-bundled-saxony-profiles),
run the optimizer benchmark. The arguments after the profile are horizon,
training candidates per method, candidates per batch, and fresh validation seeds.

```sh
julia --project=. scripts/benchmark_optimizers.jl experiments/saxony_temporal_fast.toml 14 32 8 3
```

The benchmark compares survivor selection with Gaussian mutations, CMA-ES with
adaptive covariance and a global step size, and batched Bayesian optimization
with a Matérn-5/2 Gaussian process. They share the starting batch, fixed temporal
history, bounds, penalties, and training seeds. Each method evaluates the full
training budget. Its best finite candidate is then re-scored on the same fresh
seeds as the other finalists. The profile's worker limit also applies to the
benchmark. The JSON report records attempted launcher calls, training time,
scores, and replicate results.

The benchmark uses the baseline's values for intervals outside the active one.
Keep `death_multiplier` and `hospitalization_multiplier` fixed at the bundled
Saxony values. The benchmark rejects changes or parameter mappings for these
multipliers.

Launcher evaluation reports include an exported dark figure, computed as
the sum of `daily_infections` divided by the sum of `daily_detections` over the
requested prefix and all trajectories in that invocation. The working target
is 2.5–4. A missing series or zero detections makes the ratio unavailable.
The benchmark includes the ratio per fresh seed. Treat it as a diagnostic
because the current exporter can change historical counts after reinfections.
