const GRID_PATHS = ("contact_tracing.probability", "mild_detection_prob",
                    "transmission_probabilities.age_coupling_param", "transmission_probabilities.household")
const GRID_PREFERRED = (detections=0.25, deaths=0.30)
const GRID_MAX_ERROR = (detections=0.40, deaths=0.50)
const GRID_ATTACK_BAND = (0.23, 0.27)
const GRID_DARK_FIGURE_BAND = (2.0, 4.0)
const GRID_IMPROVEMENT = 0.01
const GRID_COMPETITOR_MARGIN = 0.02
const GRID_STABLE_ROUNDS = 2
const GRID_MAX_CENTERS = 2

# Integer coordinates in units of 1.25% of each baseline value let overlapping
# grids refer to exactly the same configuration, including across resolutions.
const GridPoint = NTuple{4,Int}
const GRID_ORIGIN = (0, 0, 0, 0)
const GRID_INITIAL_STEP = 4
const GRID_MIN_RELATIVE_STEP = 0.0125
_grid_value(baseline, coordinate) = baseline * (1 + coordinate * GRID_MIN_RELATIVE_STEP)
_grid_distance(a, b) = maximum(abs.(a .- b))

function _grid_points(centers, step)
    offsets = Iterators.product(-1:1, -1:1, -1:1, -1:1)
    unique(GridPoint[center .+ step .* offset for center in centers for offset in offsets])
end

function _grid_step_units(relative_step::Real)
    isfinite(relative_step) && GRID_MIN_RELATIVE_STEP <= relative_step < 1 ||
        throw(ArgumentError("initial grid step must be at least 1.25% and less than 100%"))
    units = round(Int, relative_step / GRID_MIN_RELATIVE_STEP)
    effective_step = units * GRID_MIN_RELATIVE_STEP
    effective_step < 1 && isapprox(relative_step, effective_step; atol=1e-12, rtol=0) ||
        throw(ArgumentError("initial grid step must be a multiple of 1.25% below 100%"))
    units
end

function _grid_observed(targets, horizon)
    counts = Dict(t.name => t.observed for t in targets)
    Set(keys(counts)) == Set(("daily_detections", "daily_deaths")) ||
        throw(ArgumentError("grid warmup requires daily_detections and daily_deaths observations"))
    for (name, observed) in counts
        length(observed) >= horizon && all(!ismissing, view(observed, 1:horizon)) ||
            throw(ArgumentError("$name must cover every day from 1 to $horizon"))
        total = sum(view(observed, 1:horizon))
        isfinite(total) && total > 0 || throw(ArgumentError("$name must have a finite positive cumulative count"))
    end
    (; detections=sum(counts["daily_detections"][1:horizon]), deaths=sum(counts["daily_deaths"][1:horizon]))
end

function _grid_score(raw, horizon, observed)
    raw["horizon"] == horizon || error("grid metrics have an unexpected horizon")
    counts = map(("detections", "deaths")) do metric
        days = raw[metric]
        days isa AbstractVector && length(days) == horizon && all(x -> x isa Int && x >= 0, days) ||
            error("grid metrics require $horizon nonnegative daily $metric counts")
        sum(days)
    end
    cumulative = NamedTuple{(:detections,:deaths)}(counts)
    infections = raw["infections"]
    infections isa Int && infections >= 0 || error("invalid grid infections count")
    relative_error = map((predicted, actual) -> abs(predicted - actual) / actual, cumulative, observed)
    household = raw["household"]
    get(household, "method", nothing) == HOUSEHOLD_ATTACK_RATE_METHOD ||
        error("grid household results must use the single-introduction attack rate")
    household["followup_days"] == HOUSEHOLD_FOLLOWUP_DAYS &&
        household["last_infection_cutoff"] == horizon - HOUSEHOLD_FOLLOWUP_DAYS ||
        error("grid household results use an unexpected follow-up or cutoff")
    contacts = household["households"]["contacts"]
    secondary = household["households"]["secondary_cases"]
    contacts isa Int && secondary isa Int && 0 <= secondary <= contacts || error("invalid grid household counts")
    attack_rate = contacts > 0 ? secondary / contacts : nothing
    lower, upper = GRID_ATTACK_BAND
    penalty = attack_rate === nothing ? nothing : (max(0.0, lower - attack_rate, attack_rate - upper) / 0.02)^2
    data_score = maximum(map(/, relative_error, GRID_PREFERRED))
    score = penalty === nothing ? nothing : data_score + penalty
    preferred = penalty == 0 && all(map(<=, relative_error, GRID_PREFERRED))
    acceptable = penalty == 0 && all(map(<=, relative_error, GRID_MAX_ERROR))
    dark_figure = cumulative.detections > 0 ? infections / cumulative.detections : nothing
    (; score, data_score, cumulative, relative_error, infections, dark_figure,
       dark_figure_in_band=dark_figure !== nothing && first(GRID_DARK_FIGURE_BAND) <= dark_figure <= last(GRID_DARK_FIGURE_BAND),
       death_times_source=raw["death_times_source"], household, attack_rate, attack_penalty=penalty,
       preferred, acceptable)
end

struct _GridEvaluator
    launcher::LauncherEvaluator
    observed::NamedTuple
    results::Dict{Dict{Symbol,Float64},NamedTuple}
end

_cancel_evaluations(evaluator::_GridEvaluator) = _cancel_evaluations(evaluator.launcher)

function (evaluator::_GridEvaluator)(values, horizon, seed)
    _run_launcher(evaluator.launcher, values, horizon, seed) do report, daily_path
        directory = dirname(daily_path)
        metrics = _grid_score(JSON.parsefile(joinpath(directory, "grid_metrics.json")), horizon, evaluator.observed)
        report["grid"] = metrics
        evaluator.results[values] = (; metrics, config_path=joinpath(directory, "config_candidate.json"))
        metrics.score === nothing && error("no eligible household contacts for the attack rate")
        metrics.score
    end
end

function _grid_competitors(ranked, count)
    isempty(ranked) && return ranked
    best = first(ranked)
    selected = [best]
    for row in Iterators.drop(ranked, 1)
        length(selected) >= count && break
        row.acceptable == best.acceptable || break
        row.score <= best.score * (1 + GRID_COMPETITOR_MARGIN) || break
        all(other -> _grid_distance(row.point, other.point) >= GRID_INITIAL_STEP, selected) && push!(selected, row)
    end
    selected
end

function _grid_rounds(evaluate, allowed, max_rounds, survivors;
                      initial_step=GRID_INITIAL_STEP, on_round=(args...) -> nothing)
    archive = Dict{GridPoint,NamedTuple}()
    rounds = NamedTuple[]
    selected = NamedTuple[]
    centers = [GRID_ORIGIN]
    step = initial_step
    stable_rounds = 0
    previous_best = nothing
    stop_reason = "round_limit"
    for round in 1:max_rounds
        points = filter(allowed, _grid_points(centers, step))
        fresh = filter(point -> !haskey(archive, point), points)
        evaluated = evaluate(fresh, round)
        for (point, result) in zip(fresh, evaluated)
            archive[point] = merge(result, (; point, round))
        end
        ranked = sort!([row for row in values(archive) if isfinite(row.score)];
                       by=row -> (!row.acceptable, row.score, sum(abs, row.point), row.point))
        selected = _grid_competitors(ranked, max(survivors, GRID_MAX_CENTERS))
        best = isempty(selected) ? nothing : first(selected)
        round == 1 && (previous_best = archive[GRID_ORIGIN])
        comparable = best !== nothing && isfinite(previous_best.score) && best.acceptable == previous_best.acceptable
        improvement = comparable ? (previous_best.score - best.score) / max(previous_best.score, eps()) : nothing
        significant = best !== nothing && (!comparable || improvement >= GRID_IMPROVEMENT)
        failed = count(row -> !isfinite(row.score), evaluated)
        stable_rounds = round > 1 && !significant && (isempty(evaluated) || failed < length(evaluated)) ? stable_rounds + 1 : 0
        next_centers = GridPoint[row.point for row in Iterators.take(selected, GRID_MAX_CENTERS)]
        nearby = filter(allowed, _grid_points(next_centers, step))
        if best === nothing
            stop_reason = "all_evaluations_failed"
        elseif step == 1 && stable_rounds >= GRID_STABLE_ROUNDS && all(p -> haskey(archive, p), nearby)
            stop_reason = if any(p -> !isfinite(archive[p].score), nearby)
                "incomplete_grid"
            elseif best.acceptable
                "converged"
            else
                "plateau_outside_targets"
            end
        end
        push!(rounds, (; round, centers, relative_step=step * GRID_MIN_RELATIVE_STEP, new_evaluations=length(fresh),
                        cached_evaluations=length(points) - length(fresh), failed, best_point=best === nothing ? nothing : best.point,
                        best_score=best === nothing ? nothing : best.score, relative_improvement=improvement, stable_rounds))
        on_round(archive, rounds, first(selected, min(survivors, length(selected))),
                 stop_reason == "round_limit" && round < max_rounds ? "in_progress" : stop_reason)
        stop_reason == "round_limit" || break
        at_edge = all(center -> _grid_distance(best.point, center) >= step, centers)
        significant && at_edge || (step = max(1, step ÷ 2))
        previous_best = best
        centers = next_centers
    end
    (; archive, rounds, selected=first(selected, min(survivors, length(selected))), stop_reason)
end

function _grid_sensitivity(archive, parameters; initial_step=GRID_INITIAL_STEP)
    measures = (score=row -> row.score, detections=row -> row.metrics.cumulative.detections,
                deaths=row -> row.metrics.cumulative.deaths, attack_rate=row -> row.metrics.attack_rate,
                dark_figure=row -> row.metrics.dark_figure)
    map(eachindex(parameters)) do axis
        low_points = [point for point in _grid_points([GRID_ORIGIN], initial_step) if point[axis] == -initial_step]
        triples = [ntuple(level -> archive[Base.setindex(point, initial_step * (level - 2), axis)], 3)
                   for point in low_points]
        changes = map(measures) do measure
            matched = [measure.(triple) for triple in triples if all(row -> isfinite(row.score), triple)]
            filter!(triple -> all(!isnothing, triple), matched)
            minus_step = isempty(matched) ? nothing : mean(lo - mid for (lo, mid, _) in matched)
            plus_step = isempty(matched) ? nothing : mean(hi - mid for (_, mid, hi) in matched)
            result = (; matched_triples=length(matched), minus_step, plus_step)
            initial_step == GRID_INITIAL_STEP ?
                merge(result, (; minus_5_percent=minus_step, plus_5_percent=plus_step)) : result
        end
        (; name=parameters[axis].name, changes)
    end
end

function _grid_report_row(row)
    merge(row, (; score=isfinite(row.score) ? row.score : nothing))
end

"""Run adaptive three-level grids on four Saxony scalars with one fixed seed.

Use `initial_relative_step` to change the spacing around the baseline and
`round_limit` to override the profile's round budget. Set `check=true` to
validate inputs and return the search settings without launching simulations.
The full run writes a report after each completed grid.
"""
function grid_warmup(profile::AbstractString; check::Bool=false,
                      initial_relative_step::Union{Nothing,Real}=nothing,
                      round_limit::Union{Nothing,Int}=nothing)
    fit = load_fit_config(profile)
    evaluator, parameters, options = fit.evaluator, fit.parameters, fit.options
    config = evaluator.config
    Set(values(evaluator.parameter_paths)) == Set(GRID_PATHS) && isempty(fit.temporal) &&
        isempty(evaluator.integer_parameters) || throw(ArgumentError("grid warmup requires the four continuous Saxony scalars"))
    length(options.horizons) == options.repetitions == config.num_trajectories == 1 ||
        throw(ArgumentError("grid warmup requires one horizon, seed and trajectory"))
    config.write_summary && throw(ArgumentError("grid warmup requires launcher.write_summary = false"))
    horizon, seed = only(options.horizons), options.seed
    horizon > HOUSEHOLD_FOLLOWUP_DAYS || throw(ArgumentError("grid horizon must exceed the 14-day household follow-up"))
    seed >= 0 || throw(ArgumentError("grid seed must be nonnegative"))
    observed = _grid_observed(evaluator.targets, horizon)
    fixed_multipliers = _saxony_baseline_multipliers(evaluator.base, "grid warmup")
    baseline = [_get_path(evaluator.base, evaluator.parameter_paths[p.name]) for p in parameters]
    initial_step = initial_relative_step === nothing ? GRID_INITIAL_STEP : _grid_step_units(initial_relative_step)
    relative_step = initial_step * GRID_MIN_RELATIVE_STEP
    initial_levels = [[_grid_value(b, x) for x in (-initial_step, 0, initial_step)] for b in baseline]
    for (p, (lower, center, upper)) in zip(parameters, initial_levels)
        evaluator.parameter_paths[p.name] == GRID_PATHS[3] || p.upper <= 1 ||
            throw(ArgumentError("$(p.name) is a probability and its upper bound must be ≤ 1"))
        center > 0 && p.lower <= lower < center < upper <= p.upper ||
            throw(ArgumentError("$(p.name) bounds must contain its baseline and both grid levels at step $relative_step"))
    end
    max_rounds = something(round_limit, options.max_rounds_per_horizon)
    max_rounds > 0 || throw(ArgumentError("grid round limit must be positive"))
    settings = (; horizon, seed, observed, fixed_multipliers,
                 mild_detection_delay=get(evaluator.base, "mild_detection_delay", nothing),
                 parameters=[(; name=p.name, path=evaluator.parameter_paths[p.name], p.lower, p.upper, levels)
                     for (p, levels) in zip(parameters, initial_levels)],
                 initial_relative_step=relative_step,
                 preferred_relative_errors=GRID_PREFERRED, maximum_relative_errors=GRID_MAX_ERROR,
                 household_attack_target=0.25, household_attack_band=GRID_ATTACK_BAND,
                 household_attack_rate_method=HOUSEHOLD_ATTACK_RATE_METHOD,
                 household_followup_days=HOUSEHOLD_FOLLOWUP_DAYS,
                 last_infection_cutoff=horizon - HOUSEHOLD_FOLLOWUP_DAYS,
                 dark_figure_band=GRID_DARK_FIGURE_BAND, max_rounds, initial_grid_size=3^4,
                 max_workers=fit.execution.max_workers,
                 max_launcher_calls=3^4 * (1 + GRID_MAX_CENTERS * (max_rounds - 1)),
                 minimum_relative_step=GRID_MIN_RELATIVE_STEP, improvement_threshold=GRID_IMPROVEMENT,
                 plateau_rounds=GRID_STABLE_ROUNDS, competitor_margin=GRID_COMPETITOR_MARGIN)
    check && return settings

    output = mktempdir(mkpath(config.output_dir); prefix="day_$(horizon)_seed_$(seed)_", cleanup=false)
    launcher_settings = (; (key => (key == :output_dir ? joinpath(output, "evaluations") :
                                     getfield(config, key)) for key in fieldnames(LauncherConfig))...)
    launcher = LauncherEvaluator(LauncherConfig(; launcher_settings...), evaluator.base, evaluator.parameter_paths,
                                 evaluator.integer_parameters, evaluator.targets, evaluator.smoothing_days,
                                 IdDict{Task,Any}())
    grid = _GridEvaluator(launcher, observed, Dict{Dict{Symbol,Float64},NamedTuple}())
    decode = point -> [_grid_value(b, x) for (b, x) in zip(baseline, point)]
    allowed = point -> all(p.lower <= x <= p.upper for (p, x) in zip(parameters, decode(point)))
    function evaluate(points, round)
        proposals = [Dict(p.name => x for (p, x) in zip(parameters, decode(point))) for point in points]
        candidates = _evaluate_candidates(grid, proposals, horizon, [seed], fit.execution;
                                          round, max_rounds)
        map(candidates) do candidate
            result = get(grid.results, candidate.values, (; metrics=nothing, config_path=nothing))
            (; values=candidate.values, candidate.score, result.metrics, result.config_path,
               acceptable=isfinite(candidate.score) && result.metrics.acceptable)
        end
    end
    report = joinpath(output, "grid_result.json")
    fit.execution.progress && println(stderr, "Grid warmup day=$horizon seed=$seed report=$report")
    sensitivity = Ref{Any}(nothing)
    function on_round(archive, rounds, selected, stop_reason)
        sensitivity[] === nothing && (sensitivity[] = _grid_sensitivity(archive, parameters; initial_step))
        rows = sort!(collect(values(archive)); by=row -> (row.round, row.point))
        mktemp(output) do temporary, io
            JSON.print(io, (; settings..., stop_reason, launcher_calls=length(rows), rounds,
                            sensitivity=sensitivity[], selected=_grid_report_row.(selected),
                            evaluations=_grid_report_row.(rows)), 2)
            println(io)
            close(io)
            Base.Filesystem.rename(temporary, report)
        end
    end
    result = _grid_rounds(evaluate, allowed, max_rounds, options.survivors; initial_step, on_round)
    starts = [row.config_path for row in result.selected]
    (; report, result.stop_reason, rounds=length(result.rounds), launcher_calls=length(result.archive),
       starts, acceptable_starts=count(row -> row.acceptable, result.selected),
       failure_hint=isempty(starts) ? _evaluation_failure_hint(launcher, horizon) : "")
end
