# Selecting initial parameters on WCSS through day 240

This run chooses a parameter configuration. Random seeds are paired across
configurations. It always starts at simulation time zero, scores observation
days 1–240, and stops there. Each simulation supplies the three cumulative
prefixes ending on days 120, 180 and 240. The temporal fit beyond day 240 is a
separate experiment.

## Launch

Keep the existing Julia 1.7.0 installation and the two old checkouts in
`$HOME/1.7.0-school_class`. The inputs are a private candidate 46 JSON and a
historical fit JSON with eight 30-day intervals ending at 240. Set the two
paths below to those files. Supply the original population, event and COVIMOD
JLD2 files in the old TemporalAdjustment experiments directory or set
`STAGE1_DATA` to their directory.

```bash
export STAGE1_CONTROL=/path/to/candidate46-hospitalization-1.json
export STAGE1_TIMING=/path/to/old-fit/best_config.json
root="$HOME/1.7.0-school_class"
work=$(mktemp -d "$root/stage1-240-XXXXXX")
(
  set -eu
  export GIT_LFS_SKIP_SMUDGE=1
  old="$root/MocosSimTemporalAdjustment"
  git -C "$old" fetch --no-tags origin refs/heads/codex/stage1-240
  git -C "$old" worktree add --detach "$work/MocosSimTemporalAdjustment" FETCH_HEAD
  bash "$work/MocosSimTemporalAdjustment/scripts/stage1_wcss.sh" submit
)
```

Use `check` in place of `submit` for preflight only. To submit after checking,
call the same script with `submit` in that work directory. The script creates
private worktrees, copies the two JSON inputs and links the large data files.
It checks SHA-256 digests on subsequent starts. Keep linked data unchanged.
The old working files, manifests and local edits stay in place.

Launcher is pinned to master commit `bd1bdaddef39a2039eb236e87d19bd64e6bb8a47`.
Its manifest pins MocosSim `ce086f61c621004caab0541fbfac9c60eaec69d6`.
The controller requests 1 CPU, 6G and 24 hours. Each simulation requests
1 CPU, 8G and 135 minutes, with a launcher timeout of 120 minutes.
Both levels of sbatch export the environment.

The WCSS script sets `JULIA_PKG_USE_CLI_GIT=true` before instantiating the
launcher so that Julia 1.7.0 uses the same Git client as the worktree fetches.
If an older checkout failed in LibGit2 while fetching MocosSim, use the
existing work directory. When `submission-attempted` is absent, run

```bash
JULIA_PKG_USE_CLI_GIT=true bash "$work/MocosSimTemporalAdjustment/scripts/stage1_wcss.sh" submit
```

If Git also fails, check `git ls-remote https://github.com/marcinb-pwr/MocosSim HEAD`
on the login node. The pinned manifest and the local package cache can stay in place.

## Design

The [profile](../experiments/stage1_240.toml) sets the ranges and budget.
The control is candidate 46 with both global severity multipliers fixed at 1
and neutral age factors. It is the only point outside the search box. Three
pilot settings reduce school and class to 0.05 and 0.10, set age coupling to
0.55062 and set the three under-60 hospitalization factors to 0.64. They use
the control timing, the historical infection curve alone and all three
historical curves respectively. Further configurations vary all eleven static
parameters with class greater than school. The two older age factors stay at 1.

Each of infection, mild detection and tracing modulation has one interpolation
weight between the two supplied curves and three small offsets for intervals
1–4, 5–6 and 7–8. Offsets are bounded by 0.04 and steps within the fitted prefix
by 0.25 for new proposals. Only the first eight values are updated. The school
calendar, imported cases, variant multipliers and remaining values come from
the control. Historical curves are design inputs, so these dates do not form
an independent time holdout.

* Round 1 has 50 configurations including the control and three pilot settings.
* Up to six more rounds each add 20 proposals selected by a Matérn Gaussian
  process near the eight leading challengers and 5 wider draws.
* Two common seeds score every round. Stop after three consecutive rounds
  without an improvement greater than 1% in the lowest penalized challenger
  objective relative to the last significant improvement.
* Nine challengers and the control receive the third seed held out from these
  rounds. Reuse the two earlier trajectories. The cap is 410 distinct
  simulations, plus at most ten automatic replacement tasks across the run.
  Manual resume can retry further incomplete pairs.

## Score and acceptance

For each random seed, four channels have equal weight within each error
component. They are total detections, total deaths, detections at ages 5–14
and deaths at ages 15–59. The first priority age group is a proxy for
school-age case counts. Model infections in that age group are reported
separately. The age counts alone cannot identify where transmission happened.

| Component | Weight | Calculation |
| --- | ---: | --- |
| Cumulative | 40% | Mean absolute relative count error across four channels and three endpoints |
| Temporal | 40% | Mean across channels of the sum of absolute weekly count errors divided by the full observed channel total, including the last two days |
| Age | 20% | Mean total variation distance between cumulative shares in the six age bands, for both outcomes at all endpoints |

Average losses across seeds after scoring. Apply limits to the mean counts.
At days 120 and 180 totals must be within 25%. At day 240 the limits are
10% for total detections, 15% for total deaths, 10% for each priority group
and 20% for deaths at ages 80+. The dark figure is cumulative infection
episodes divided by cumulative detections pooled across seeds. Use the
existing 2.5–4 band at all three endpoints. These adjustable calibration
limits have no confidence level attached. For zero observed deaths the report gives
an absolute difference and a null relative error.

The objective adds the largest positive excess beyond a limit to the loss.
Count excess is expressed as a fraction of observed counts. Dark-figure
excess is the distance outside the band divided by 4, or 1 for no detections.
The shortlist prefers candidates meeting all limits, then lower objective.
For validation require every limit on the three-seed aggregate, lower
cumulative, temporal and combined losses than control, and lower combined
loss on the third seed alone. This is a paired sensitivity check with little
power to estimate uncertainty. It does not establish a global optimum.

The single-introduction household attack rate is measured only at day 240
with 14 days of follow-up and a day-226 cutoff. Pool secondary cases and
eligible contacts separately for ordinary households and care units.
HAR is diagnostic and has no imposed target.

## Hart follow-up

The [Hart profile](../experiments/stage1_240_hart.toml) uses a completed
Hart experiment with control candidate 176 in `results/best_unvalidated.json`
and timing reference 126 in `results/screen_result.json`. Both indices
refer to the previous experiment. The new control has index 1. Select the
profile by linking the previous directory as `hart-source` in a fresh
work directory. Set `previous` to the actual path before running this block.

```bash
root="$HOME/1.7.0-school_class"
previous="$root/stage1-hart-XXXXXX"
work=$(mktemp -d "$root/stage1-240-XXXXXX")
(
  set -eu
  test -s "$previous/results/best_unvalidated.json"
  export GIT_LFS_SKIP_SMUDGE=1
  old="$root/MocosSimTemporalAdjustment"
  git -C "$old" fetch --no-tags origin refs/heads/codex/stage1-240
  git -C "$old" worktree add --detach "$work/MocosSimTemporalAdjustment" FETCH_HEAD
  ln -s "$previous" "$work/hart-source"
  bash "$work/MocosSimTemporalAdjustment/scripts/stage1_wcss.sh" check
)
```

The launcher and its local PR 5 model are reused in place. Keep that
environment and the linked data available and unchanged. Check for
`Hart gamma timing verified` and `Profile stage1_240_hart.toml`. Once
preflight succeeds, submit from the same shell with

```bash
bash "$work/MocosSimTemporalAdjustment/scripts/stage1_wcss.sh" submit
```

The budget stays at 200 configurations and 410 distinct trajectories
plus up to 10 repair tasks. The first seven points include the control,
a household-only change, an additional mild detection change and four
paired settings with the same lower school and class parameters. These
last four use age coupling changes of 0%, +0.5%, +2% and +4% relative to
the control. Points 8 and 9 use the same +0.5% age correction, a 10%
relative reduction in mild detection probability and the same offsets
to the control's infection modulation. The only difference between the
two points is the school/class pair, set first to 0.005/0.015 and then to
the lower bounds 0/0.005. All nine points count toward the first 50.

For further proposals, if both school and class decrease relative to the
control, the search increases age coupling by up to 1.5% times the smaller
fractional decrease, subject to the static bounds. For example, an 80%
drop in school and 70% in class permit up to +1.05%. The search scores
the resulting counts at all three endpoints. This rule proposes a range
of compensating values and does not guarantee unchanged totals.

Only infection and mild detection modulation interpolate between the
two references. Offsets of up to 0.04 apply to the 30-day bins grouped
as 1, 2–3, 4–6, 7 and 8. Tracing modulation, the school calendar,
both global severity factors and the two senior age factors stay fixed.
The dark figure band is 2.5–4.8 at each endpoint. Day-240 ordinary
household HAR adds the absolute distance outside 0.24–0.26 to the objective
(0.04 at HAR 0.20). It creates no acceptance blocker. Care units remain
separate. All count limits, the paired comparison and the loss weights
from the original design still apply. The three seeds have been used
in the previous experiment, so the third checks within-run stability only.

## Monitoring and recovery

```bash
squeue -u "$USER"
tail -n 40 "$work"/controller-*.log
jq '{round,configurations,leader,stale,loss:.stats.loss,excess:.stats.excess}' "$work/results/progress.json"
jq '{status,selected_index,distinct_simulations,blockers,file,day240:.selected_stats.diagnostics["240"],har:.selected_stats.har_240}' "$work/results/starting_point_result.json"
```

Progress appears after the first complete round. The outer `round_XX` line
identifies the search round. Each individual worker array logs its own
`round=1/1`. Standard per-worker `evaluation.json` scores are launcher
diagnostics. Use `screen_result.json` and `starting_point_result.json` for
this experiment. The final report includes weekly signed residuals
(simulation minus observations) for the selected configuration.

A successful comparison exports `starting_config.json`. If no candidate
passes, the status is `needs_review` and the top-ranked fallback
is recorded as `best_unvalidated.json`. The control can be the fallback.
Neither status automatically starts a longer simulation.

If sbatch times out, check both controller and workers in squeue first.
An array may still be running. When they are gone, reuse **the same directory**.

```bash
bash "$work/MocosSimTemporalAdjustment/scripts/stage1_wcss.sh" resume
```

Immutable plans and completed round reports are saved under `results`.
A partial round checks full rendered parameters, seed, episode identities
and HAR before reusing completed worker outputs. Only missing pairs are
submitted. This saves small reports and daily trajectories without simulator
state snapshots. Inspect worker logs if a pair fails repeatedly.

Run the standalone tests with
`julia --startup-file=no --project=. test/stage1_240.jl` from the repository root.
