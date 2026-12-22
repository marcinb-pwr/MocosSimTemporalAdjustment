# Dec14 calibration

## What happened in the two runs

I reproduced all 1,320 completed evaluations using the repository's age-total
GT files and trailing seven-day means. Dec2 has 1,000 completed evaluations,
38 timeouts and 20 candidate directories without an evaluation report. Dec3
has 320 completed evaluations and 22 timeouts. [Dec2 archive](https://github.com/marcinb-pwr/dec2-from-best-offline/tree/71b1ba83f93904070100a5f5397b7cf07e3bc8dc) · [Dec3 archive](https://github.com/marcinb-pwr/dec3/tree/8323f1bfa9852e0ed8eedf0331047dd75cd2fe6a)

The Dec3 checkpoints used a tolerance of 0.40, a single seed and one round per
horizon. Both archives used `require_tolerance = false`. Dec3 accepted the
day-242 checkpoint at 0.514 and the day-284 checkpoint at 0.917. At day 298
all 22 launchers timed out after 3,600 seconds, so the checkpoint had zero
survivors. A replay of one timed-out configuration took 196 seconds on the
Linux runner and scored 0.860 before regularization, with a cumulative dark
figure of 3.53. The timeout's original cause was unavailable in the empty
logs. [Dec3 checkpoints](https://github.com/marcinb-pwr/dec3/tree/8323f1bfa9852e0ed8eedf0331047dd75cd2fe6a/checkpoints) · [Timed-out candidate](https://github.com/marcinb-pwr/dec3/blob/8323f1bfa9852e0ed8eedf0331047dd75cd2fe6a/day_298_seed_625881213_18s1f7/evaluation.json)

| Dec3 checkpoint | Selected run's data score | Score with regularization | Cumulative dark figure |
|---|---:|---:|---:|
| 228 | 0.308 | 0.449 | 3.75 |
| 242 | 0.363 | 0.514 | 3.76 |
| 256 | 0.605 | 0.734 | 3.78 |
| 270 | 0.692 | 0.850 | 3.61 |
| 284 | 0.768 | 0.917 | 3.53 |
| 298 | — | — | — |

The fit lost the decline around days 230–270. For days 271–284, the selected
day-284 run exported 24,265 detections and 620 deaths. GT recorded 1,301 and 20.
All 22 day-284 candidates had a cumulative dark figure in the 2.5–4 band. The
case and death residuals moved together, and the spring detection peak within
days 229–284 came 36 days late on the smoothed curves. [Day-284 candidate](https://github.com/marcinb-pwr/dec3/blob/8323f1bfa9852e0ed8eedf0331047dd75cd2fe6a/day_284_seed_813026117_UXGIsU/evaluation.json)

Dec3 started with 500 imported infections versus Dec2's 350, lower mild
detection and tracing probabilities, and a lower age-coupling coefficient.
The best day-60 data scores were 0.369 for Dec3 and 1.051 for Dec2. The early
cumulative dark figure exceeded 4 for all 46 Dec3 candidates through day 88.
The settings changed together, so those archives alone cannot identify the
effect of any single starting parameter. [Dec3 seed](https://github.com/marcinb-pwr/MocosSimTemporalAdjustment/blob/8236229646657a64fc8b061208b5d411ecf34b15/experiments/dec3.json) · [Dec2 seed](https://github.com/marcinb-pwr/MocosSimTemporalAdjustment/blob/8236229646657a64fc8b061208b5d411ecf34b15/experiments/config_best_offline.json)

Dec2's lowest day-690 data score was 1.031. The candidate had 7.1% fewer
cumulative detections and 20.2% more deaths than GT. During days 551–690 it
averaged 30.5 excess deaths per day after smoothing. Removing a single mean
offset over all 690 days would remove only 0.8% of the detections' squared
error and 2.6% of the deaths' squared error. The cumulative dark figure was
below 2.5 for all completed candidates from day 578 onward. The archive's
`best_config.json` is the exported day-450 candidate. [Day-690 candidate](https://github.com/marcinb-pwr/dec2-from-best-offline/blob/71b1ba83f93904070100a5f5397b7cf07e3bc8dc/day_690_seed_568684823_caa5fc/evaluation.json) · [Dec2 exported configuration](https://github.com/marcinb-pwr/dec2-from-best-offline/blob/71b1ba83f93904070100a5f5397b7cf07e3bc8dc/best_config.json)

Age groups give a test for the late Dec2 mortality bias. During days 551–690
the simulation produced 5,290 deaths versus 1,050 in GT, with ages 60 and up
accounting for 3,509 of the 4,240 excess deaths. Detections in those ages were
about 1.5 times GT. The progression sampler on the pinned model receives
strain and time since immunization, then uses age, sex and a binary immunity
flag to select severity. Compare late-wave severity and vaccine protection
against age-specific detections, deaths and independently aligned admissions
before fitting a mortality correction. The repository's hospitalization CSV
is a seven-day series. Match its aggregation and date origin before scoring
against simulated daily admissions. [Progression sampler](https://github.com/marcinb-pwr/MocosSim/blob/ad945c004763f544da4f80d7ea433625147c29d6/src/params/progression.jl#L42-L97)

## Fixes to use in Dec14

- The plotting script now reads the targets and smoothing from the fit
  profile. The previous default chart used the plain-name CSVs, while both
  fits used the age-total CSVs. The plain-name death file totals 97 through
  day 60 versus 455 in the age-total file. A checkpointed plot uses the
  winning candidate and the available replicate closest to its median. The
  plotted replicate represents one trajectory.
- The objective uses 75% prefix normalized RMSE plus 25% recent 28-day
  normalized RMSE and 0.35 times absolute recent normalized mean error, per
  metric. The recent denominator has a floor of 25% of the prefix scale and
  one count. The evaluation reports retain the original prefix score, the
  signed mean error and the net count difference on matched scored days.
  The dark figure is reported for the prefix and recent window.
- Start at day 60 with both elapsed 30-day intervals eligible. Refit the
  active and preceding interval at later checkpoints, with a 0.14 initial
  proposal radius and three paired seeds per candidate. Dec3's radius had
  already shrunk to 0.00356 at day 256. Dec14 learns the combined score
  threshold at each horizon and widens the search when the first round misses
  it. The original prefix-only score is still available for comparison to Dec3.
- Inspect the daily and cumulative residuals together. A flat cumulative
  difference points to earlier counts or initialization. A moving cumulative
  residual points to current rate bias. When cases and deaths drift together,
  test the timing of the change in community transmission and its lead time
  to deaths. When the streams disagree, check ascertainment, reporting dates,
  age mix and hospitalization or mortality calibration.

The pinned model applies `infection_modulation` to age-coupled and constant
community contacts. School, class and household contacts accounted for about
82% of exported infections in days 271–298 in the replay with the day-216
breakpoint. The same replay exported 688 school or class contacts during
the configured day-100 to day-158 closure. The kernels shorten the contact
window at holiday boundaries and then draw from the current simulation
time. Compare executed school contact timestamps with the fixed calendar
to check how the kernels handle those boundaries.
[Community modulation](https://github.com/marcinb-pwr/MocosSim/blob/ad945c004763f544da4f80d7ea433625147c29d6/src/params/modulations.jl#L125-L140) · [School and class kernels](https://github.com/marcinb-pwr/MocosSim/blob/ad945c004763f544da4f80d7ea433625147c29d6/src/infection_kernels.jl#L210-L329)

## Episode reporting and replay

The historical exporter changed 199 detection days and 267 infection days
in the first 284 days when a run was extended to day 298 with the same seed.
The old output retained only one detection per person and used each person's
last infection to assign the variant. Later infections could erase earlier
detections or change the apparent variant of a much earlier case.

The episode-aware launcher records each successful infection and executed
detection when it occurs. The age and variant totals must agree with the
daily totals. The controller checks this on local and Slurm outputs, including
recovered workers. It checks that first infections plus reinfections equal all
episodes and that cumulative detections and deaths for each variant never
exceed its cumulative infections. A day d covers times [d−1, d). Scores, the
overall dark figure and recent ratios now refer to episodes. The existing
household attack rate still uses the transmission forest and eligible contacts.

Old files lack the information required to recover all lost events. Use new
output and checkpoint directories. Exact resume rejects a different reporting
method. A warm start carries candidate values forward and repeats the saved
horizon under the new reporting method. It cannot certify earlier checkpoints.
Use a fresh fit when earlier parameters must change.

### Replay one winner without optimization

You can package a standalone copy from the three local Git checkouts.
The archive includes committed code, test-independent runtime files and GT.
It excludes simulation inputs and previous runs. Provide those on the cluster.

```bash
bash scripts/package_episode_replay.sh ../MocosSimLauncher ../MocosSimVisualizations episodes-v1.tar.gz
scp episodes-v1.tar.gz "$USER@ui.wcss.pl:~/1.7.0-school_class/"
```

On the cluster, use a fresh directory, preserving every existing checkout.

```bash
cd "$HOME/1.7.0-school_class"
bundle=$(mktemp -d "$PWD/episodes-v1-XXXXXX")
tar -xzf episodes-v1.tar.gz -C "$bundle"
export MOCOSSIM_LAUNCHER_DIR="$bundle/MocosSimLauncher"
export JULIA_DEPOT_PATH="$HOME/.julia-1.7.0:"
export DEC14_JULIA="$HOME/1.7.0-school_class/julia-1.7.0/bin/julia"
cd "$bundle/MocosSimTemporalAdjustment"
"$DEC14_JULIA" --startup-file=no --project="$MOCOSSIM_LAUNCHER_DIR" -e 'using Pkg; Pkg.instantiate(); using MocosSimLauncher'
"$DEC14_JULIA" --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); using MocosSimTemporalAdjustment'
```

Run from this directory or another updated TemporalAdjustment checkout.
FIT must contain the original fit.toml, fit_result.json and
best_config.json. Keep access to the original input data and GT paths. The
preflight checks every rendered input against the winner, allowing only the
seed to change. Select one seed index per Slurm task. This example assumes the
preflight lists two seeds. Use the actual seed count of your fit.

```bash
export JULIA_DEPOT_PATH="$HOME/.julia-1.7.0:"
export DEC14_JULIA="$HOME/1.7.0-school_class/julia-1.7.0/bin/julia"
export FIT=/path/to/completed-fit
export REPLAY="$(mktemp -d "$FIT/episodes_XXXXXX")"
"$DEC14_JULIA" --startup-file=no --project=. scripts/replay_episode_reports.jl \
  "$FIT" "$MOCOSSIM_LAUNCHER_DIR" "$REPLAY" --check
```

Check for `Daily reporting episodes-v1` before submitting. The replay uses
the existing Slurm allocation directly and writes a new directory per seed.

```bash
sbatch --export=ALL --chdir="$PWD" --job-name=episodes --array=1-2%2 \
  --cpus-per-task=1 --mem=8G --time=05:00:00 --output="$REPLAY/%A_%a.log" \
  --wrap='"$DEC14_JULIA" --startup-file=no --project=. scripts/replay_episode_reports.jl "$FIT" "$MOCOSSIM_LAUNCHER_DIR" "$REPLAY" "$SLURM_ARRAY_TASK_ID"'
```

Each task writes a daily trajectory, summary, household attack rate and
evaluation. A replay has no optimizer rounds. It leaves the original fit result
and acceptance decision unchanged. Use a fresh dashboard output directory.

To repeat the exporter check, run the launcher twice with the same candidate
and seed, changing only `stop_simulation_time`. Keep each candidate JSON and
daily output in its run directory. The audit prints the first changed day and
count totals. A changed prefix exits with status 1.

```bash
julia --project=. scripts/check_prefix_stability.jl SHORT_RUN_DIR LONG_RUN_DIR
```

## Starting point and replay results

`experiments/dec14.json` starts with the selected Dec3 day-284 configuration.
The baseline treats `household_params.holidays_start_stop` as a fixed
input. It matches `experiments/config_baseline.json` and every archived
candidate from Dec2 and Dec3. The community modulation values for
[180, 210), [210, 240), [240, 270) and [270, 300) are 0.56, 0.46, 0.24 and
0.184. The last two values were 0.30 and 0.23 in the initial Dec14 seed.
Reducing them by 20% improved the day-298 fit on both paired seeds.
The day-60 infection, detection, death and hospitalization series matched
exactly between the initial and current seeds on two paired replays.
The fixed-calendar replays used Julia 1.7.0, launcher revision
`af4f6cc`, model revision `ad945c0` and the downloaded LFS inputs. The table
reports data scores before temporal regularization.

| Day-298 replay | Paired seed | Prefix score | Dec14 data score | Latest 28 days, excess detections | Excess deaths |
|---|---:|---:|---:|---:|---:|
| Dec3 day-284 configuration | 813026117 | 0.831 | 4.045 | 41,454 | 1,071 |
| Initial Dec14 seed | 813026117 | 0.656 | 0.827 | 6,293 | 53 |
| Dec3 day-284 configuration | 941475719 | 0.834 | 4.192 | 42,481 | 1,127 |
| Initial Dec14 seed | 941475719 | 0.617 | 0.838 | 6,636 | 65 |
| Current Dec14 seed | 813026117 | 0.655 | 0.753 | 4,930 | 41 |
| Current Dec14 seed | 941475719 | 0.617 | 0.751 | 5,587 | 38 |
| Initial Dec14 seed with lower school and class parameters | 813026117 | 0.480 | 0.579 | 3,966 | 40 |
| Same lower school and class parameters on the second paired seed | 941475719 | 0.482 | 0.607 | 3,928 | 60 |
| Dec3 day-242 configuration with a day-216 breakpoint and a stronger decline | 717713257 | 0.356 | 0.807 | 8,130 | 111 |
| Same day-216 configuration with a further community reduction around day 251 | 717713257 | 0.351 | 0.671 | 6,629 | 69 |
| Same day-251 reduction with class transmission set to 0.23 | 717713257 | 0.467 | 0.630 | 4,371 | 57 |
| Same day-251 reduction with class transmission set to 0.17 | 717713257 | 0.534 | 0.593 | 2,242 | 57 |
| Same day-251 reduction with class transmission set to 0.14 | 717713257 | 0.546 | 0.556 | 1,622 | 53 |

The best fixed-calendar day-298 score was 0.576 including temporal
regularization, above the earlier 0.40 target. Lowering class transmission from
0.3065 to 0.14 after selecting the day-251 community schedule reduced the
latest 28 days' excess detections by 5,007 on the paired seed. The prefix
data score rose from 0.351 to 0.546. Dec14 fits the temporal modulation
vectors against both the prefix and the recent window.

## Sensitivity screen

The December replays use MocosSimLauncher `mbodych/class_and_school` at
`af4f6cc` and MocosSim `codex/preserve-quarantine-observation` at `ad945c0`.
The older model branch `saxony_classes_infection_mod_alternative` at `793ab54`
is its ancestor. The two later model commits preserve observation when
infection starts during quarantine and allow forward tracing of recovered
contacts. The launcher's `4c0149d` setup revision has the same source as
`af4f6cc`, with a different default model entry in its manifest. The model
pin in the setup selects the quarantine and tracing fixes. [Launcher revision](https://github.com/marcinb-pwr/MocosSimLauncher/tree/af4f6ccb020e9168825280d9583c947617f5d3d6) · [Model revisions](https://github.com/marcinb-pwr/MocosSim/compare/793ab542ca33705762f8d52481608a39749d1d5b...ad945c004763f544da4f80d7ea433625147c29d6)

The [current launcher setup](../README.md#set-up-the-bundled-saxony-profiles)
includes those fixes, the extra trajectory output hook and age-specific
hospitalization. Its manifest records the model commit and tree separately.
Check the environment used for candidate simulations with

```bash
git -C "$MOCOSSIM_LAUNCHER_DIR" rev-parse HEAD
julia --project="$MOCOSSIM_LAUNCHER_DIR" -e '
using Pkg
model = only(p for p in values(Pkg.dependencies()) if p.name == "MocosSim")
@show model.git_revision model.tree_hash
@assert model.git_revision == "ce086f61c621004caab0541fbfac9c60eaec69d6"
'
```

Adamik et al. varied an outside-household contact rate and mild case
ascertainment followed by household quarantine. They assumed a two-day
delay from symptoms to mild detection in that scenario. Bracher et al.
evaluated real-time case and death forecasts and interval coverage in
Germany and Poland. ForecastHub lists the `MOCOS-agent1` submission.
Krueger et al. studied contact restrictions, variants, vaccination and waning
in a VAP-SIRS model. These papers motivate the contact and testing hypotheses,
the forward validation and an independently supported variant schedule.
[Adamik et al. preprint](https://doi.org/10.1101/2020.03.25.20043109) · [Bracher et al.](https://doi.org/10.1038/s43856-022-00191-8) · [ForecastHub model listing](https://github.com/KITmetricslab/forecasthub-archive/blob/3e0b888118a6f98e29fb92b7f564389b5d00e884/src/app/models/contributors.ts) · [Krueger et al.](https://doi.org/10.1038/s43856-022-00084-w)

The Polish surveillance preprint used 16,115 records to bound undetected
infections jointly with age-specific severity and household secondary attack
rates. Its estimates assume household contacts of detected cases are tested
and severe cases are diagnosed. The earlier bounds preprint addresses the
same relationship. For Saxony, use local household and severity observations
to constrain ascertainment. In the Contreras et al. preprint, effective
household size explained about 41% of cross-country variation in first-year
cumulative incidence. Preserve the Saxony household-size distribution and
compare simulated secondary attack rates by household size and age before
retuning the household coefficient.
[Polish surveillance preprint](https://doi.org/10.1101/2020.10.29.20222513) · [Bounds preprint](https://doi.org/10.13140/RG.2.2.30750.77124) · [Contreras et al. preprint](https://arxiv.org/abs/2602.15447)

Sherratt et al. compared weekly case and death forecasts using predictive
interval coverage and the weighted interval score. For a held-out Saxony
window, freeze the fitted candidates and evaluate the distribution across
fresh seeds for both targets. The training score measures fit. A separate
forecast score and interval coverage measure generalization.
[Sherratt et al.](https://elifesciences.org/articles/81916)

| Setting | What to check in Dec14 |
|---|---|
| `transmission_probabilities.age_coupling_param`, `.household`, `.school`, `.class` | Compare cases and deaths together, then use age-specific residuals and contact-type counts. The community coefficient and `infection_modulation` both scale community contacts. The school calendar stays fixed. |
| `mild_detection_prob`, `mild_detection_delay` | The model starts the exponential delay when the person becomes infectious. Compare the resulting symptom-to-detection distribution with observed delays. Detection also triggers quarantine and tracing, so changing ascertainment can affect infections and later deaths. |
| `contact_tracing.probability`, `.detection_delay`, `.testing_time` | Separate the probability and wait for forward or backward tracing from the additional testing wait after a contact is traced. Compare with tracing logs where available. |
| `household_params.quarantine_prob`, `.trace_prob` | Compare quarantine and tracing of household members after a case is identified. These are separate from the household contact rate and from each other. |
| `imported_cases[1].params.num_infections` | Check the day-zero seeding count against the early-wave fit. Import times, other introductions and strain multipliers are fixed in the first screen. Delta and Omicron are introduced after day 298. |

Base mild detection and tracing probabilities are multiplied by their
temporal modulations. When freeing a base scalar in a joint fit, anchor its
modulation's reference interval or fix the scalar from independent data. The
same trade-off applies to the age-coupling coefficient and community
modulation. The two age-total targets give weak separation between these
effects. Age-specific detections and deaths, measured delays, household
secondary attack rates and independent ascertainment estimates add checks.
[Launcher parameter mapping](https://github.com/marcinb-pwr/MocosSimLauncher/blob/af4f6ccb020e9168825280d9583c947617f5d3d6/src/load_params.jl#L107-L125) · [Model modulation and delays](https://github.com/marcinb-pwr/MocosSim/blob/ad945c004763f544da4f80d7ea433625147c29d6/src/simparams.jl#L176-L182) · [Infectiousness event](https://github.com/marcinb-pwr/MocosSim/blob/ad945c004763f544da4f80d7ea433625147c29d6/src/event_execution.jl#L132-L177) · [Detection and test events](https://github.com/marcinb-pwr/MocosSim/blob/ad945c004763f544da4f80d7ea433625147c29d6/src/event_execution.jl#L327-L364)

Run the screen from the optimizer repository root. It launches each horizon
separately, keeping the school calendar and temporal vectors from `dec14.json`.
It runs a control and a 20% change in each direction per scalar on the same
three seeds per candidate. The bounds in the profile govern these trial
perturbations. The same data objective is used at every horizon.

```bash
julia --project=. scripts/screen_launcher.jl experiments/dec14_sensitivity.toml --check
julia --project=. scripts/screen_launcher.jl experiments/dec14_sensitivity.toml
```

The full screen schedules 150 launches in a single round (25 configurations,
three seeds and two horizons). Set `execution.backend = "slurm"`
in the sensitivity profile to use the same throttled arrays as the fit.
The screen saves a report per horizon under `runs/dec14_sensitivity/`, with
raw replicate scores and per-seed deltas from the control. A negative delta
lowers the data score. At least two successful pairs are needed for a median
delta. Each launch also saves `evaluation.json` with the signed case and
death residuals and the simulated dark figure. Compare the signed residuals
before interpreting a change. The starting point search below tests joint
changes and validates candidates separately.

### Pilot results

The first day-298 screen ran 12 individual perturbations from the initial
Dec14 configuration with seed `813026117`. The table shows the Dec14 data
objective before temporal regularization. The two rows for time-local
changes are separate paired replays.

| Day-298 change | Data score | Detections, days 271–298, sim − GT | Deaths, days 271–298, sim − GT |
|---|---:|---:|---:|
| Control | 0.827 | +6,293 | +53 |
| Mild detection probability −20% | 0.763 | +4,473 | +70 |
| Initial imports 500 → 400 | 0.975 | +8,943 | +98 |
| Household contact coefficient −20% | 1.028 | +12,378 | +100 |
| Age-coupling coefficient −20% throughout | 2.026 | +27,218 | +180 |
| Community modulation −20% in [240, 300) | 0.753 | +4,930 | +41 |
| Sustain the [210, 240) tracing modulation in [240, 300) | 0.828 | +6,621 | +44 |

On a second paired day-298 seed, lower mild detection improved the data score
from 0.838 to 0.765 and cut the late detection excess from 6,636 to 5,371.
It also increased the cumulative simulated dark figure on both seeds, from
3.43 to 3.75 and from 3.45 to 3.81. In the day-60 screen, the same change
raised the score on both paired seeds from 0.357 to 0.426 and from 0.322 to
0.402. Increasing mild detection by 20% lowered the day-60 scores to 0.240
and 0.262, and raised the day-298 score to 0.975 on the first seed. This
supports calibrating mild ascertainment by period with the case and death
series and independent testing data.

Increasing the household coefficient by 20% lowered the two day-60 scores
to 0.266 and 0.264. It also reduced both late residuals in the two day-298
replays. The earlier fit worsened enough to raise the data scores to 0.893
and 0.932. Lowering school and class together improved both day-298 tests and
gave day-60 data scores of 0.440 and 0.312. Adding stronger early detection
and weaker late detection to the late community change gave day-298 scores
of 0.720 and 0.832. The simpler late community change improved both seeds.

Sustaining tracing lowered the recent dark figure from 4.08 to 3.27 on the
first seed, with little change in the data score. The recent dark figure
mixes ascertainment, infection-to-detection lag and changing incidence.
The change in that ratio alone gives little evidence about fit quality.

## Slurm starting point search

The one-at-a-time screen measures the response at its specified steps. A
small response can reflect weak sensitivity at the baseline or a step that
misses a nonlinear response. The late Dec3 replays also show that a change
can improve detections while increasing the death residual. The Dec2
cumulative residuals motivate checking each outcome's count bias separately.

`experiments/dec14_start.toml` tests joint changes to community, household
and class transmission, mild detection and tracing. The default pilot has
16 alternatives. Use `--wide` to sample 99 alternatives. Both modes use
the same three simulation seeds. The pilot draws eight alternatives within 10% of the baseline
values and eight across the profile's bounds. The wide search draws 49
and 50 respectively. Within each set, a Latin hypercube samples different
parts of each parameter range. Both use the Saxony school calendar, import
schedule, severity settings and temporal modulation vectors from `dec14.json`.

| Phase | Pilot | Wide |
|---|---:|---:|
| Screen the control and alternatives at days 60 and 298 | 17 × 2 seeds × 2 horizons = 68 | 100 × 2 seeds × 2 horizons = 400 |
| Run the control and finalists on the third seed at days 60 and 298 | Up to 4 × 1 seed × 2 horizons = 8 | Up to 10 × 1 seed × 2 horizons = 20 |
| Check the control and finalists at day 360 on all three seeds | Up to 4 × 3 seeds = 12 | Up to 10 × 3 seeds = 30 |
| Total | Up to 88 | Up to 450 |

Each horizon is a separate launcher run. The Dec14 starting-point profiles
set `starting_point.objective = "cumulative_counts"`. For each target, the
loss is the absolute difference between the simulated and observed totals
from day 1 through the horizon, divided by the observed total with a floor
of one. The overall loss is the weighted mean of those relative errors.
The paired score differences in `screen_result.json` and
`starting_point_result.json` use this objective. Daily trajectory scores
in individual evaluation reports are available for inspection.

The screen prefers candidates within the cumulative count and score
margins. At days 60 and 298 validation reuses the screening reports and
adds a third seed. At day 360 it runs all three seeds and scores the totals
from day 1 through day 360. The later temporal fit uses its own daily and
recent-window scoring settings.

The validated starting point must reduce the paired median day-298 loss by
at least 0.02 and improve it on at least two of the three seeds, including
the third seed. Each validation horizon requires at least two successful
pairs, including the third seed. The median loss
increase at each horizon may be at most 0.03. For detections and deaths
separately, validation compares the absolute signed count bias on each
paired seed. The median added cumulative count error at each horizon may
be at most 5% of its observed total or the configured count floor,
whichever is larger. Dark figure estimates remain available in the
simulation reports as a diagnostic.

With the [bundled Saxony setup](../README.md#set-up-the-bundled-saxony-profiles)
and the [household attack rate launcher](#household-attack-rate-on-wcss)
in place, preflight from the optimizer repository root and submit the
controller. Omit `--wide` for the pilot. Add any cluster account and
partition options to both the controller command and
`execution.slurm.sbatch_args`.

```bash
julia --startup-file=no --project=. scripts/search_starting_point.jl experiments/dec14_start.toml --wide --check
sbatch --job-name=dec14-start --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --wrap='julia --startup-file=no --project=. scripts/search_starting_point.jl experiments/dec14_start.toml --wide'
```

The pilot allows six simultaneous array tasks. The wide search submits 200
tasks per screening horizon, up to 10 for each check on the third seed and
up to 30 for day 360. Slurm
limits concurrent tasks to 100, with one CPU and 6 GiB requested per task.
Edit `starting_point.wide.max_workers` to lower that limit. The wide search
saves its results under `runs/dec14-start/start_wide_*/`. Both modes store
daily outputs and logs. Each run
writes `screen_result.json` and `starting_point_result.json` with horizon,
seed and signed residual evidence. A validated winner produces
`starting_config.json` and `fit_from_start.toml` in the same directory.
Pass the latter to `scripts/fit_launcher.jl` to fit the 730 days with the
adaptive settings from `dec14.toml`. If no variant meets the criteria, the
report retains the original control. A result of `insufficient_pairs`
signals failed or missing evaluations and exits the controller with
status 1.

After an interruption, pass the previous run directory to `--resume`.
Use the same profile, mode, launcher and simulator inputs. The check lists
which screening horizons have complete batches of matching records and how
many new simulations may be needed.

```bash
julia --startup-file=no --project=. scripts/search_starting_point.jl \
  experiments/dec14_start.toml --wide --resume runs/dec14-start/PREVIOUS_RUN --check
```

Add the same `--resume` argument to the controller's Slurm command. It
reschedules incomplete batches in a new run directory. For complete
batches with some successful evaluations, it re-scores their saved daily
outputs and retains recorded failures. Reused reports reference the original
outputs. Keep the previous run directory for subsequent resumptions.

The controller retries transient `squeue` socket timeouts while collecting
worker reports. After five consecutive retries, a further timeout stops the
controller and triggers array cancellation.

For `insufficient_pairs`, add `--retry-missing` to `--resume`. This checks
the saved output against the configuration and seed, re-scores completed
workers whose status arrived late, and schedules the remaining
candidate-seed combinations. The new run writes its own reports. Keep
the original directory because it holds the reused simulation outputs.

```bash
julia --startup-file=no --project=. scripts/search_starting_point.jl \
  experiments/dec14_start.toml --wide --resume runs/dec14-start/PREVIOUS_RUN \
  --retry-missing --check
```

The check lists the screening work to retry. Once every screening result
is available, it also lists the validation retries. Submit the same
command without `--check` on Slurm. The retry keeps the comparison seeds
and acceptance rules. Updating the shortlist after a screening retry can
add validation tasks for newly shortlisted candidates.

## WCSS search for a severity adjustment from candidate 70

`experiments/dec14_severity_start.toml` reconstructs candidate 70 from
`dec14.json` and uses it as the paired control. The school calendar, import
schedule, initial temporal vectors and hospitalization multiplier come
from the baseline. The search varies age coupling, household and class
transmission, mild detection, and tracing. It retains the previous bounds
for those parameters with a lower class bound of 0.08 to explore below
candidate 70's value of 0.151.

The wide search makes 48 draws of those five settings. Each draw is
evaluated with `death_multiplier = 1.0` and at a sampled multiplier in
[0.40, 1.20], using the same two screening seeds in both cases. Three
additional trials change the multiplier alone at candidate 70's settings.
With the control this makes 100 configurations. The pilot has eight
matched draws and the same three severity-only trials, for 20 configurations.

Screening uses days 120 and 298. Validation reserves places for both fixed
and varied multipliers, adds a fresh seed at both screening horizons, and
checks cumulative totals through day 360 on all three seeds. The wide
search schedules up to 450 simulations, with up to 100 active array tasks.
The pilot schedules up to 105, with up to six active tasks. The outputs
contain daily counts and logs.

The score includes total detections and deaths and four age series.
Detections at ages 5–14 and 35–59 and deaths at ages 35–59 and 80+
each get weight 0.25, with weight 1.0 for each total. Validation compares
signed count errors for each target, using the 5% relative allowance
and the configured count floors. Lowering
middle-age mortality while adding a large deficit in deaths at 80+ fails
the age-specific count check.

Use a separate checkout on WCSS and point it to the existing Saxony data
with `MOCOSSIM_INPUT_DIR`. The two projects use the same Julia 1.7.0
depot already configured for the original run.

```bash
source_repo="$HOME/1.7.0-school_class/MocosSimTemporalAdjustment"
severity_checkout="$HOME/1.7.0-school_class/MocosSimTemporalAdjustment-severity"
git -C "$source_repo" fetch origin codex/dec14-severity-start
GIT_LFS_SKIP_SMUDGE=1 git -C "$source_repo" worktree add --detach "$severity_checkout" FETCH_HEAD
cd "$severity_checkout"

export DEC14_JULIA="$HOME/1.7.0-school_class/julia-1.7.0/bin/julia"
export JULIA_DEPOT_PATH="$HOME/.julia-1.7.0:"
export JULIA_LOAD_PATH="@:@stdlib"
export MOCOSSIM_LAUNCHER_DIR="$HOME/1.7.0-school_class/MocosSimLauncher"
export MOCOSSIM_INPUT_DIR="$source_repo/experiments"

"$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl \
  experiments/dec14_severity_start.toml --wide --check

sbatch --export=ALL --job-name=dec14-severity --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --output=dec14-severity-%j.log \
  --wrap='exec "$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl experiments/dec14_severity_start.toml --wide'
```

`Starting point reports in ...` in the controller log gives the directory
under `runs/dec14-severity-start/`. In `screen_result.json`, each entry in
`matched_pairs` compares the two multipliers with the other five parameters
and seeds held fixed. A negative `median_delta` favors the varied value.
In `starting_point_result.json`, `best_fixed_index` and
`best_varied_index` identify the best passing candidate in each group.
Compare their `values` with `control_values` to see which contact,
detection and tracing settings moved. A passing candidate at 1.0 takes
precedence for the fit handoff. If only a varied candidate passes, the
handoff uses its value. If none pass, the report retains candidate 70.

The generated `fit_from_start.toml` scores the same six targets through
day 730. It carries the validated scalar settings into the temporal fit,
uses three seeds and at most 32 concurrent Slurm workers, and retains the
adaptive count checks for the all-age totals from `dec14.toml`.

## Paired school and class contact search

`experiments/dec14_school_start.toml` uses the saved candidate 70
`starting_config.json` as its control. The experiment inherits the school
calendar, death multiplier of 1.0, import schedule and temporal settings.
`transmission_probabilities.class` controls the route through classmates.
`transmission_probabilities.school` controls the route through the whole
school membership, which can include classmates.

The pilot evaluates eight sets of class, household and mild detection
settings twice, at the control school coefficient and at a sampled
coefficient. The control and three additional trials form a two-by-two
comparison of school and class coefficients. The school range is 0.05
to 0.30 and the class range is 0.05 to 0.36. Household transmission and
mild detection vary within 0.18–0.27 and 0.105–0.20, respectively.

The screen uses cumulative totals through days 120, 240 and 298. Day 240
covers the spring wave. Validation adds a fresh seed and checks totals
through day 360. The profile uses
the same six outcomes and count allowances as the severity experiment.
It reports the two school coefficient groups separately and promotes the
best passing candidate by its paired day-298 loss improvement. The pilot
uses 20 configurations and up to 150 simulations. The optional wide
search uses 60 configurations and up to 420 simulations.

Use the WCSS environment from the severity experiment and point the
profile to the original validated candidate 70.

```bash
export MOCOSSIM_STARTING_CONFIG=/path/to/original_start_wide_run/starting_config.json

"$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl \
  experiments/dec14_school_start.toml --check

sbatch --export=ALL --job-name=dec14-school --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --output=dec14-school-%j.log \
  --wrap='exec "$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl experiments/dec14_school_start.toml'
```

In `runs/dec14-school-start/`, use `matched_pairs` in
`screen_result.json` to compare school coefficients at the same class,
household and mild detection settings. The evidence includes the
corresponding count errors for detections at ages 5–14 and 35–59.

### Re-score an existing school run on cumulative totals

Use the WCSS exports and simulation inputs from the original school run,
with `MOCOSSIM_LAUNCHER_DIR` set to the checkout described in
[Household attack rate on WCSS](#household-attack-rate-on-wcss).
The checkout below keeps those inputs and the original reports available
for `--resume`. `--retry-missing` reuses matching daily outputs and schedules
simulations for missing or unusable outputs and newly shortlisted cases
that lack validation data. Each new simulation records the household
diagnostic. Older evaluations without it report `null` when reused.

```bash
dec14_source="$HOME/1.7.0-school_class/MocosSimTemporalAdjustment"
dec14_cumulative="${dec14_source}-cumulative"
git -C "$dec14_source" fetch origin codex/dec14-cumulative-start &&
GIT_LFS_SKIP_SMUDGE=1 git -C "$dec14_source" worktree add --detach "$dec14_cumulative" FETCH_HEAD &&
cd "$dec14_cumulative"

export MOCOSSIM_STARTING_CONFIG="$dec14_source/runs/dec14-start/start_wide_ymcMJt/starting_config.json"
export DEC14_SCHOOL_RUN="$HOME/1.7.0-school_class/MocosSimTemporalAdjustment-severity/runs/dec14-school-start/start_MhCnK7"

"$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl \
  experiments/dec14_school_start.toml --resume "$DEC14_SCHOOL_RUN" --retry-missing --check &&
sbatch --export=ALL --job-name=dec14-school-cumulative --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --output=dec14-school-cumulative-%j.log \
  --wrap='exec "$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl experiments/dec14_school_start.toml --resume "$DEC14_SCHOOL_RUN" --retry-missing'
```

## Compare death multipliers 1.0, 1.2 and 1.5

`experiments/dec14_death_multiplier_levels.toml` uses the saved candidate
70 and five specified contact and detection settings. These include the
reduced school and class rates and candidates 62 and 63 from the severity
search. Each of the six settings runs all three exact multipliers with
shared seeds. The saved candidate supplies the school calendar and the
initial temporal settings. In MocosSim, the multiplier applies to the
critical branch of clinical progression. The simulated death totals also
depend on the timing and age distribution of infections.

Screening uses days 120, 240 and 298 with two seeds. All complete
configurations add a fresh seed at those horizons and use all three on
day 360. There are 18 configurations and up to 216 simulations with 32
concurrent Slurm tasks. The same six outcome series and validation
margins as in the severity search apply. The best passing configuration
at any multiplier can supply the 730-day fit.

Use the WCSS exports from the severity search and create a worktree for
this run. Point it to the saved candidate 70.

```bash
dec14_source="$HOME/1.7.0-school_class/MocosSimTemporalAdjustment"
dec14_levels="${dec14_source}-death-levels"
git -C "$dec14_source" fetch origin codex/dec14-death-multiplier-levels &&
GIT_LFS_SKIP_SMUDGE=1 git -C "$dec14_source" worktree add --detach "$dec14_levels" FETCH_HEAD &&
cd "$dec14_levels"
export MOCOSSIM_STARTING_CONFIG="$dec14_source/runs/dec14-start/start_wide_ymcMJt/starting_config.json"

"$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl \
  experiments/dec14_death_multiplier_levels.toml --check &&
sbatch --export=ALL --job-name=dec14-death-levels --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --output=dec14-death-levels-%j.log \
  --wrap='exec "$DEC14_JULIA" --startup-file=no --project=. scripts/search_starting_point.jl experiments/dec14_death_multiplier_levels.toml'
```

The reports are under `runs/dec14-death-multiplier-levels/`. In both result
files, `matched_pairs` compares each higher multiplier with 1.0 at the
same settings. Use the indices to find the signed count errors in
`candidates`, particularly deaths at ages 35–59 and 80+, and detections
through day 298. A negative `median_delta` favors the higher multiplier.

For an exact-value comparison in another profile, `paired_values` must
include the control value. Each trial table describes the remaining
settings once. The control and each trial use every value in the list.
`search.random_starts + 1` is the total configuration budget including
the control, so divide it by the number of values to get the number of
settings. Additional settings within that budget are sampled. Set
`search.survivors` to `search.random_starts` to validate all complete
configurations.

## Faster temporal fitting on WCSS

The fit keeps day 298 as a cumulative anchor and proceeds to day 312.
Days 298 and 300 both fit the interval ending at 300 and, with one
previous interval open for refitting, the interval ending at 270.
The first horizon that uses the next interval is day 312.

The fitted profile uses eight random starts and one trial per survivor.
Once six survivors are available, the Bayesian budget per later round is
14 candidates. With three seeds that is up to 42 simulations per round,
compared with up to 84 using 16 random starts and three trials per
survivor. The WCSS profile uses Bayesian batches of eight candidates
and allows up to three rounds when the adaptive checks call for another
attempt.

To carry an existing fit into the smaller search, use a saved checkpoint
with the profile that produced it. The preparation script creates a
separate profile and output directory, preserves the completed horizon
prefix, and removes day 300 only while it is a future horizon that
fits the same temporal intervals as day 298. It preserves the
checkpoint flags and the original scoring inputs for the warm start.
Use the WCSS checkout and environment from the preceding section.

```bash
existing_run=/path/to/the/existing/start_wide_run
DEC14_WARM_CHECKPOINT=$(find "$existing_run/fit/checkpoints" -maxdepth 1 -name 'stage_*.jls' -type f | sort | tail -n 1)
DEC14_WARM_PROFILE=$("$DEC14_JULIA" --startup-file=no --project=. scripts/prepare_dec14_fast_fit.jl \
  "$existing_run/fit_from_start.toml" "$DEC14_WARM_CHECKPOINT")
export DEC14_WARM_PROFILE DEC14_WARM_CHECKPOINT

sbatch --export=ALL --job-name=dec14-fast-fit --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --output=dec14-fast-fit-%j.log \
  --wrap='exec "$DEC14_JULIA" --startup-file=no --project=. scripts/fit_launcher.jl "$DEC14_WARM_PROFILE" --warm-start "$DEC14_WARM_CHECKPOINT"'
```

Submit the continuation after the original controller leaves the queue.
An accepted checkpoint advances to the next horizon. A checkpoint marked
for review can retry its last horizon. Each candidate simulation still
starts at simulation day zero.

## Hospitalization by age

The launcher configuration
accepts `initial_conditions.hospitalization_multiplier_by_age` in the base
JSON. An omitted group retains the global multiplier. Each named factor
multiplies the age- and sex-specific probability of hospitalization after
global scaling. Keep other initial conditions, including immunization, intact.
Use fresh output and checkpoint directories when changing these factors.

For a sensitivity test on candidate 46 with both global multipliers at 1.0,
apply the following change to a copy of the balanced control. The original
school calendar and transmission parameters stay in place.

```bash
jq '.initial_conditions.hospitalization_multiplier_by_age = {
  "00_14": 0.64, "15_34": 0.64, "35_59": 0.64, "60_79": 1.0, "80_plus": 1.0
}' control.json > under60.json
```

In a copy of `experiments/dec14.toml`, set `launcher.base_config` to the new
JSON and keep the original input directory for relative population paths.
Use the Dec14 bounds for candidate 46. Its tracing modulation drops below
the 0.05 minimum of `saxony_temporal_fast.toml`. The optimizer can vary
individual factors through dotted paths such as
`initial_conditions.hospitalization_multiplier_by_age.35_59` once the keys
exist. Check cumulative deaths and admissions together. Age groups 0–4 and
5–14 share a factor and remain separate in the daily outputs.

## Household attack rate on WCSS

The bundled Dec14 profiles set `write_household_attack_rate = true` in
`[launcher]`, including the template used for `fit_from_start.toml`.
The launcher computes the
single-introduction estimate from the infection forest on the compute node.
It uses the grid warmup's 14-day follow-up and saves counts and rates for
each trajectory. Care units are reported separately. At day 730, eligibility
is evaluated over the entire 730-day prefix.

Use the WCSS Julia and depot exports from the severity experiment. Create
separate checkouts so existing jobs can continue using their current sources.
The pinned launcher includes the [extra output hook](https://github.com/marcinb-pwr/MocosSimLauncher/pull/4).
Keep the new worktree's manifest. Copying an older manifest can replace
the model with a revision that lacks age-specific hospitalization.
Keep the new daily writer as well. Copying an older local writer would
restore the per-person aggregation bug. The original checkout stays intact.

```bash
dec14_wcss="$HOME/1.7.0-school_class"
dec14_source="$dec14_wcss/MocosSimTemporalAdjustment"
dec14_launcher="$dec14_wcss/MocosSimLauncher"
export MOCOSSIM_LAUNCHER_DIR="$dec14_launcher-episodes-6db698c"
export MOCOSSIM_INPUT_DIR="$dec14_source/experiments"

( set -e
revision=6db698cfb93512e0224b2d802001a2baf994f117
if [ ! -e "$MOCOSSIM_LAUNCHER_DIR/.git" ]; then
  if ! git -C "$dec14_launcher" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$dec14_launcher" fetch --no-tags origin "$revision"
  fi
  git -C "$dec14_launcher" worktree add --detach "$MOCOSSIM_LAUNCHER_DIR" "$revision"
fi
test "$(git -C "$MOCOSSIM_LAUNCHER_DIR" rev-parse HEAD)" = "$revision"
git -C "$MOCOSSIM_LAUNCHER_DIR" diff --exit-code HEAD -- src Project.toml Manifest.toml
"$DEC14_JULIA" --startup-file=no --project="$MOCOSSIM_LAUNCHER_DIR" -e '
  using Pkg
  Pkg.instantiate()
  using MocosSimLauncher
  model = only(p for p in values(Pkg.dependencies()) if p.name == "MocosSim")
  @assert model.git_revision == "ce086f61c621004caab0541fbfac9c60eaec69d6"
  @assert hasmethod(MocosSimLauncher.launch, Tuple{Vector{String}}, (:extra_outputs,))
'
)
```

In a copy of an existing `fit_from_start.toml`, update these keys inside
the existing `[launcher]` table and retain its seed and input paths.
Keep the copy beside the original if the profile uses relative paths.

```toml
project_dir = "${MOCOSSIM_LAUNCHER_DIR}"
advanced_cli = "${MOCOSSIM_LAUNCHER_DIR}/advanced_cli.jl"
write_household_attack_rate = true
```

Run the profile's usual preflight and Slurm command from the new checkout.
Only use `--resume` for an unchanged experiment. New evaluations
write `household_attack_rate.json` beside `output_daily.jld2` and include it
in `evaluation.json`. For example, `jq '.household_attack_rate' evaluation.json`
shows the numerator, denominator and exclusions for each trajectory.

## Cumulative checkpoints and adaptive tolerance

At each fit horizon, record the signed cumulative count error for cases and
deaths separately. At selected checkpoints, also score the change in each
cumulative error since the previous checkpoint and over the latest two
nonoverlapping 14-day blocks. Compute those differences within each current
replicate, using the same observed days for simulation and GT. Archived
checkpoint winners use different configurations and seeds, and the launcher
can rewrite the detection prefix when the horizon extends.

| Dec3 checkpoint | Selected score | Cumulative case error | Latest 14-day case error | Latest 14-day death error |
|---|---:|---:|---:|---:|
| 144 | 0.394 | +6,810 | +3,904 | +276 |
| 158 | 0.381 | −9,785 | +1,753 | +436 |
| 242 | 0.514 | −10,838 | +15,891 | +349 |

At day 158, each of the 16 completed candidates exported at least 256
excess deaths in the latest 14 days, against 402 observed deaths. A later
excess can cancel an early deficit in the cumulative count while worsening
the fit around a turning point. Use a separate limit for each target's new
bias as well as a limit on the carried cumulative error. Rank comparable
candidates by the size of their normalized phase errors. Recheck earlier
accepted anchor limits whenever a candidate refits those periods.
[Dec3 checkpoints](https://github.com/marcinb-pwr/dec3/tree/8323f1bfa9852e0ed8eedf0331047dd75cd2fe6a/checkpoints)

The two-year profile retains the early horizons through day 298, then
fits at roughly 14-day intervals through day 730. Cumulative anchors
at 120, 150, 210, 240 and 298 cover the first two waves and the low
period where Dec3 stalled. Later anchors at 396, 480, 508, 606, 634, 704
and 730 cover the late waves and troughs. Observed case peaks around
days 449, 566 and 687 and death peaks around 454, 563 and 691 guided the
placement. The baseline school calendar continues to come from `dec14.json`.

For each window and outcome, the gate compares the median absolute count
error across successful seeds with a count allowance. The starting allowance
is the largest of the configured fraction of the observed total, twice
its square root, and the absolute count floor scaled by the square root
of the window length relative to 14 days. The floor is at least 150 cases
or 20 deaths in the bundled profile. These are exploratory bands. The
hard limit is twice the allowance. Signed seed-level errors are reported
alongside the magnitude, so opposing errors cannot cancel across seeds.

Dec14 runs in `autonomous` mode. At each horizon it measures the best
incoming candidate's score on that horizon's paired seeds. With a hard count
breach or worsening recent bias, it sets the threshold 5% below that reference.
Otherwise it adds an allowance based on the median absolute deviation across
successful seed losses, capped at 15% of the reference score. It holds the
threshold fixed while comparing proposals and retrying the stage. If the
incoming candidates all fail evaluation, the first finite batch supplies the
reference.

- Confirm the stage when its learned score limit and all count allowances
  pass. A hard breach on either target or worsening same-sign bias across
  a majority of seeds still requires repair.
- After a miss, the second round widens the proposal radius by up to a
  factor of two and opens one more earlier temporal interval. When a whole
  batch fails, the controller retries that batch once on the same seeds
  with fewer workers, within the same horizon.
- A modest miss can advance provisionally by at most 14 days when
  cumulative and phase errors are within their allowances and recent bias
  is small or receding. Provisional advancement still requires another
  horizon. If the budget is spent with a finite candidate outside these
  rules, the run retains the best ranked candidates and advances marked
  `needs_review`. An exhausted stage with no finite candidate saves the
  failure checkpoint and stops.

Each `stage_*.json` records the reference, learned threshold, count errors
by seed and decision. An autonomous run resumes past a recorded review
stage. The final `fit_result.json` reports the status at day 730, its score
and threshold, and the earlier review horizons. A completed run can therefore
have unresolved discrepancies. Fresh-seed validation uses the saved threshold
at the validated horizon and checks the count allowances again.

The archive audit rescores completed trajectories with the Dec14 data
objective. It evaluates each candidate with its available archived seeds.
As the archive lacks a live reference batch for this policy, the audit picks
a reference by run path order, independently of its score. It checks the
decisions on saved outputs. In Dec3, the learned thresholds at days 116 and
158 were 0.359 and 0.534. All 16 day-158 candidates and all 22 day-242
candidates still needed refitting. The 22 day-298 timeouts stayed separate.
In Dec2, all 16 day-690 candidates needed refitting.

```bash
julia --project=. scripts/audit_checkpoints.jl experiments/dec14.toml /path/to/dec3 dec3-audit.json
julia --project=. scripts/audit_checkpoints.jl experiments/dec14.toml /path/to/dec2-from-best-offline dec2-audit.json
```

The simulated infection-to-detection ratio fell from 3.71 in days 89–112
to 2.94 in days 113–140 within the day-144 replay. Ascertainment depends on
the infection-to-detection lag during a decline. Compare detections from the
same infection cohort after follow-up, and constrain latent infection totals
using independent serology or age-specific admissions and severity data.
The launcher still uses its latest-per-person export. Episode-based exports
and fresh seeds would improve the interpretation of cumulative case errors
across horizons. The adaptive controller records such discrepancies without
certifying a stage with count errors outside its allowances.

## Run and validate

Use the [bundled Saxony setup](../README.md#set-up-the-bundled-saxony-profiles),
including Julia 1.7.0, downloaded LFS inputs and both package environments.
The profile ends at day 730. A reduced day-60 search on the initial Dec14
seed completed all nine launches and passed the nominal gate at 0.389, with
a median data score of 0.380 over three seeds.
In a two-seed Saxony pilot of autonomous mode, day 60 was confirmed with
a score of 0.411 against a learned threshold of 0.433. The controller
advanced to day 74 with a score of 0.264 against a learned threshold of
0.272. Its median recent detection excess was 3,751 against an allowance
of 3,230. The controller widened the search and then recorded the result
as `needs_review` when the count checks remained outside their allowances.
The day-730 adapter and fresh-seed validation pass with a launcher fixture.
One Saxony control replay completed day 690 in about 14 minutes. The day-730
control replay reached the 15-minute probe timeout. The bundled profile uses
a longer timeout for the fit.

```bash
julia --project=. scripts/fit_launcher.jl experiments/dec14.toml --check
julia --project=. scripts/fit_launcher.jl experiments/dec14.toml &&
julia --project=. scripts/validate_launcher.jl experiments/dec14.toml \
  runs/dec14-autonomous/checkpoints/stage_044_day_730.jls 5 3
```

Inspect recent signed bias across validation seeds and the reported review
horizons. Use `--resume` after interruption to continue from the last
completed stage. For a larger search budget, use `--warm-start` on a
review or failed checkpoint. An empty stage checkpoint records its incoming
candidates for a retry on the same seeds. Use separate output directories
for alternative profiles.

### Simulator state and storage

The fit checkpoint contains the optimizer's candidates and seeds. A simulator
checkpoint also contains the population state, event queue, RNG and callbacks.
One compressed state saved at day 45 occupied 1.33 GiB in the Saxony test.
The day-690 daily result occupied 0.41 MiB. Eight distinct histories at three
seeds would take about 32 GiB per saved boundary at the measured state size.

The pinned launcher restored the saved callback's day-60 stop time when
asked to resume that state through day 74. Updating the restored callback's
limits in a separate test checkout produced all 74 days. The infection,
detection, death and hospitalization series matched a fresh run exactly,
including when all three temporal modulations changed starting at day 60.
For that short test, the fresh run took about 108 seconds and the resumed run
about 125 seconds. This test did not measure the cost of saving or restoring
a late checkpoint. [Launcher resume path](https://github.com/marcinb-pwr/MocosSimLauncher/blob/af4f6ccb020e9168825280d9583c947617f5d3d6/src/MocosSimLauncher.jl#L84-L90) · [Callback restoration](https://github.com/marcinb-pwr/MocosSimLauncher/blob/af4f6ccb020e9168825280d9583c947617f5d3d6/src/MocosSimLauncher.jl#L204-L222)

Under a tight disk quota, keep daily results and consider reuse of completed
evaluations for an identical configuration, horizon and seed. If temporary
scratch space is available, a useful next measurement is one state shared by
suffix runs for a single seed. At day 704, a candidate that refits the previous
30-day interval may change parameters from day 660. The saved state must be
strictly earlier than the first actual parameter change. A different seed or
an earlier parameter change requires its own compatible state. Current fit
stages sample new paired seeds, so cross-stage reuse also requires a paired
training-seed policy with separate fresh-seed validation.

Measure the time to the common boundary, plus the time to save and load it.
If the state is already available, each suffix run gains only the time to the
boundary minus the load time. If the state is created on demand, the prefix
and write costs are paid once. For a wall-clock comparison, run the same
candidate batch at the same concurrency and include disk contention during
loads. Storage is useful only where the same prefix can serve several runs.

### Slurm

Set `execution.backend = "slurm"` in the Dec14 profile and add account or
partition options under `execution.slurm.sbatch_args` if required by the
cluster. The initial request is one CPU, 6 GiB and 4 hours 30 minutes per
simulation, with a launcher timeout of 4 hours. An array task evaluates one
candidate and seed, so three seeds can run concurrently. At most three
tasks run per array with the bundled settings. The fit, launcher, inputs, depot
and output paths must be shared between the controller and compute nodes.
Submit the controller from the optimizer repository root.

```bash
sbatch --job-name=dec14-controller --cpus-per-task=1 --mem=4G --time=1-00:00:00 \
  --wrap='julia --startup-file=no --project=. scripts/fit_launcher.jl experiments/dec14.toml'
```

The controller retains per-seed reports and logs after it exits. Julia records
the launcher runtime and termination signal. Use the cluster's job accounting
to measure elapsed time and peak RSS before scaling concurrency. Run the first
array with a small horizon and candidate budget to verify the site's nested
submission rules. The controller's wall time depends on the number of stages
it can complete in one allocation. Resume at the last completed stage after
an allocation ends, using the same profile settings.
