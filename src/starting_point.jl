function _starting_design(rng, parameters, center, integers, count, radius)
    points = [Dict{Symbol,Float64}() for _ in 1:count]
    for p in parameters
        nominal = center[p.name]
        width = radius * (nominal > 0 ? nominal : p.upper - p.lower)
        lower = max(p.lower, nominal - width)
        upper = min(p.upper, nominal + width)
        low, high = _unit(p, lower), _unit(p, upper)
        for (i, stratum) in enumerate(randperm(rng, count))
            unit = low + (high - low) * ((stratum - 0.5) / count)
            value = clamp(_value(p, unit), p.lower, p.upper)
            points[i][p.name] = p.name in integers ?
                clamp(round(value), ceil(p.lower), floor(p.upper)) : value
        end
    end
    points
end

function _starting_values(parameters, integers, defaults, overrides, label)
    overrides isa AbstractDict || throw(ArgumentError("$label must be a table of parameter values"))
    _reject_unknown(overrides, getfield.(parameters, :name), label)
    values = Dict{Symbol,Float64}()
    for p in parameters
        value = get(overrides, String(p.name), defaults[p.name])
        value isa Real && p.lower <= value <= p.upper &&
            (!(p.name in integers) || isinteger(value)) ||
            throw(ArgumentError("$label value for $(p.name) is outside the search bounds or nonintegral"))
        values[p.name] = Float64(value)
    end
    values
end

function _starting_fit_template(path, settings, metrics, baseline::LauncherConfig)
    use_starting_metrics = get(settings, "fit_use_starting_metrics", false)
    use_starting_metrics isa Bool ||
        throw(ArgumentError("starting_point.fit_use_starting_metrics must be a boolean"))
    overrides = get(settings, "fit_overrides", Dict{String,Any}())
    overrides isa AbstractDict || throw(ArgumentError("starting_point.fit_overrides must be a table"))
    if !haskey(settings, "fit_profile")
        !use_starting_metrics && isempty(overrides) ||
            throw(ArgumentError("fit metric or setting overrides require starting_point.fit_profile"))
        return nothing
    end

    base = dirname(abspath(path))
    next_path = _config_path(base, settings["fit_profile"])
    raw = TOML.parsefile(next_path)
    _reject_unknown(overrides, ("launcher", "search", "execution"), "starting_point.fit_overrides")
    for (section, changes) in overrides
        changes isa AbstractDict || throw(ArgumentError("fit_overrides.$section must be a table"))
        merge!(get!(raw, section, Dict{String,Any}()), changes)
    end
    baseline.write_household_attack_rate && get!(raw["launcher"], "write_household_attack_rate", true)
    if use_starting_metrics
        raw["metrics"] = [merge(metric, Dict("file" => _config_path(base, metric["file"])))
                          for metric in metrics]
    end
    next_fit = _load_fit_config(next_path, raw)
    next_fit.evaluator.config.base_config == baseline.base_config ||
        throw(ArgumentError("fit_profile must use the same baseline as the starting point search"))
    (; path=next_path, config=next_fit.evaluator.config, raw)
end

function _starting_point_plan(path; wide::Bool=false)
    raw = TOML.parsefile(path)
    settings = pop!(raw, "starting_point", nothing)
    settings isa AbstractDict || throw(ArgumentError("provide a [starting_point] table"))
    wide_settings = pop!(settings, "wide", nothing)
    if wide
        wide_settings isa AbstractDict ||
            throw(ArgumentError("--wide requires a [starting_point.wide] table"))
        search_keys = ("random_starts", "survivors", "repetitions", "min_successful_replicates", "seed")
        _reject_unknown(wide_settings, (search_keys..., "max_workers", "validation_repetitions",
            "validation_min_pairs"), "starting_point.wide")
        search = get!(raw, "search", Dict{String,Any}())
        execution = get!(raw, "execution", Dict{String,Any}())
        for (key, value) in wide_settings
            section = key in search_keys ? search : key == "max_workers" ? execution : settings
            section[key] = value
        end
    end
    _reject_unknown(settings, ("validation_repetitions", "validation_min_pairs", "minimum_improvement",
        "max_score_regression", "relative_count_allowance", "count_floors", "control", "trials",
        "paired_parameter", "paired_values", "prefer_control_value",
        "fit_profile", "fit_use_starting_metrics", "fit_overrides", "objective"),
        "starting_point")
    objective = get(settings, "objective", "trajectory")
    objective in ("trajectory", "cumulative_counts") ||
        throw(ArgumentError("starting_point.objective must be trajectory or cumulative_counts"))
    objective = Symbol(objective)
    fit = _load_fit_config(path, raw)
    evaluator, options = fit.evaluator, fit.options
    isempty(fit.temporal) && fit.checkpoint_policy === nothing ||
        throw(ArgumentError("starting point search needs fixed temporal modulations and scalar parameters"))
    for mapping in values(evaluator.parameter_paths)
        first(_path_parts(mapping)) in ("infection_modulation", "mild_detection_modulation",
            "tracing_modulation") && throw(ArgumentError("starting point search keeps $mapping fixed"))
        startswith(mapping, "household_params.holidays_start_stop[") &&
            throw(ArgumentError("starting point search keeps the school calendar fixed"))
    end
    length(options.horizons) >= 3 ||
        throw(ArgumentError("provide at least two screening horizons and a later validation horizon"))
    recent = evaluator.scoring.recent_days
    if objective === :trajectory
        recent > 0 && first(options.horizons) >= recent ||
            throw(ArgumentError("each starting point horizon needs a complete recent scoring window"))
        options.horizons[end] - options.horizons[end-1] >= recent + evaluator.smoothing_days - 1 ||
            throw(ArgumentError("validation window, including smoothing, must follow the screening horizons"))
    end
    for target in evaluator.targets, day in options.horizons
        first_needed = objective === :cumulative_counts ? 1 : max(1, day - recent - evaluator.smoothing_days + 2)
        day <= length(target.observed) && all(!ismissing, view(target.observed, first_needed:day)) ||
            throw(ArgumentError("$(target.name) needs observed days $first_needed to $day"))
    end
    fresh_repetitions = get(settings, "validation_repetitions", 1)
    fresh_repetitions isa Int && 1 <= fresh_repetitions <= 3 - options.repetitions ||
        throw(ArgumentError("the starting point search allows at most three seeds, " *
                            "including at least one fresh validation seed"))
    total_repetitions = options.repetitions + fresh_repetitions
    validation_majority = total_repetitions ÷ 2 + 1
    validation_pairs = get(settings, "validation_min_pairs", validation_majority)
    validation_pairs isa Int && validation_majority <= validation_pairs <= total_repetitions ||
        throw(ArgumentError("validation_min_pairs must be between $validation_majority and $total_repetitions"))
    minimum_improvement = get(settings, "minimum_improvement", 0.02)
    max_score_regression = get(settings, "max_score_regression", 0.03)
    relative_count_allowance = get(settings, "relative_count_allowance", 0.05)
    all(x -> x isa Real && isfinite(x) && x >= 0,
        (minimum_improvement, max_score_regression, relative_count_allowance)) ||
        throw(ArgumentError("starting point margins must be finite and nonnegative"))
    minimum_improvement > 0 || throw(ArgumentError("minimum_improvement must be positive"))
    floors = get(settings, "count_floors", Dict{String,Float64}())
    floors isa AbstractDict || throw(ArgumentError("count_floors must be a table by metric"))
    _reject_unknown(floors, getfield.(evaluator.targets, :name), "starting_point.count_floors")
    all(x -> x isa Real && isfinite(x) && x >= 0, values(floors)) ||
        throw(ArgumentError("count floors must be finite and nonnegative"))
    baseline_values = Dict(p.name => _get_path(evaluator.base, evaluator.parameter_paths[p.name])
                           for p in fit.parameters)
    integers = evaluator.integer_parameters
    center = _starting_values(fit.parameters, integers, baseline_values,
        get(settings, "control", Dict{String,Any}()), "starting_point.control")
    trials = get(settings, "trials", [])
    trials isa AbstractVector || throw(ArgumentError("starting_point.trials must be an array of tables"))
    length(trials) <= options.random_starts ||
        throw(ArgumentError("starting_point.trials count exceeds search.random_starts"))
    fixed = [_starting_values(fit.parameters, integers, center, values, "starting_point.trials[$i]")
             for (i, values) in enumerate(trials)]
    nrandom = options.random_starts - length(fixed)
    paired_parameter = get(settings, "paired_parameter", nothing)
    paired_values = get(settings, "paired_values", nothing)
    prefer_control_value = get(settings, "prefer_control_value", true)
    prefer_control_value isa Bool ||
        throw(ArgumentError("starting_point.prefer_control_value must be a boolean"))
    if paired_parameter !== nothing
        paired_parameter isa AbstractString && haskey(center, Symbol(paired_parameter)) ||
            throw(ArgumentError("starting_point.paired_parameter must name a searched parameter"))
        paired_parameter = Symbol(paired_parameter)
    end
    if paired_values !== nothing
        paired_parameter !== nothing ||
            throw(ArgumentError("starting_point.paired_values requires paired_parameter"))
        paired_values isa AbstractVector && length(paired_values) >= 2 ||
            throw(ArgumentError("starting_point.paired_values needs at least two values"))
        control_value = center[paired_parameter]
        levels = [_starting_values(fit.parameters, integers, center,
                      Dict(String(paired_parameter) => value), "starting_point.paired_values")[paired_parameter]
                  for value in paired_values]
        allunique(levels) && control_value in levels ||
            throw(ArgumentError("starting_point.paired_values must be distinct and include the control value"))
        all(values -> values[paired_parameter] == control_value, fixed) ||
            throw(ArgumentError("starting_point.trials must leave the paired parameter at the control value when using paired_values"))
        paired_values = vcat(control_value, filter(!=(control_value), levels))
        contexts, remainder = divrem(options.random_starts + 1, length(paired_values))
        nrandom = contexts - 1 - length(fixed)
        remainder == 0 && nrandom >= 0 ||
            throw(ArgumentError("search.random_starts + 1 must cover the control and trial contexts at every paired value"))
    elseif paired_parameter !== nothing
        nrandom >= 2 && iseven(nrandom) && options.survivors >= 2 ||
            throw(ArgumentError("paired search needs an even number of random trial slots and at least two finalists"))
        nrandom ÷= 2
    end

    rng = MersenneTwister(options.seed)
    seeds = Int[]
    while length(seeds) < total_repetitions
        seed = rand(rng, 1:typemax(Int32))
        seed in seeds || push!(seeds, seed)
    end
    nlocal = nrandom ÷ 2
    sampled = paired_values === nothing ? fit.parameters : filter(p -> p.name != paired_parameter, fit.parameters)
    near = _starting_design(rng, sampled, center, integers, nlocal, options.initial_radius)
    broad = _starting_design(rng, sampled, center, integers, nrandom - nlocal, Inf)
    proposals = vcat([center], fixed, near, broad)
    if paired_values !== nothing
        proposals = [merge(values, Dict(paired_parameter => level))
                     for values in proposals for level in paired_values]
    elseif paired_parameter !== nothing
        control_value = center[paired_parameter]
        any(values -> values[paired_parameter] != control_value, proposals) ||
            throw(ArgumentError("the design produced no alternative value for $paired_parameter"))
        append!(proposals, [merge(values, Dict(paired_parameter => control_value))
                            for values in vcat(near, broad)])
    end
    unique!(proposals)
    length(proposals) > 1 || throw(ArgumentError("the design produced no alternative to the baseline"))
    screen_seeds = seeds[1:options.repetitions]
    fresh_seeds = seeds[options.repetitions+1:end]
    validation_seeds = seeds
    screen_horizons = options.horizons[1:end-1]
    validation_horizons = options.horizons
    screen_pairs = something(fit.min_successful_replicates, length(screen_seeds))
    max_finalists = min(options.survivors, length(proposals) - 1)
    screen_tasks = length(proposals) * length(screen_seeds)
    validation_tasks = (1 + max_finalists) * length(validation_seeds)
    validation_runs_per_candidate = length(screen_horizons) * length(fresh_seeds) + length(validation_seeds)
    max_screen = screen_tasks * length(screen_horizons)
    max_validation = (1 + max_finalists) * validation_runs_per_candidate

    next_profile = _starting_fit_template(path, settings, raw["metrics"], evaluator.config)
    (; fit, objective, proposals, paired_parameter, paired_values, prefer_control_value,
       screen_seeds, fresh_seeds, validation_seeds,
       screen_horizons, validation_horizons,
       screen_pairs, validation_pairs, validation_majority, minimum_improvement, max_score_regression,
       relative_count_allowance, floors, max_finalists, screen_tasks, validation_tasks,
       validation_runs_per_candidate, max_screen, max_validation, next_profile)
end

function _starting_holdout_score(report, evaluator)
    sum(evaluator.targets) do target
        metric = report["metrics"][target.name]["recent"]
        target.weight * (metric["score"] +
            evaluator.scoring.bias_weight * abs(metric["normalized_signed_bias"]))
    end / sum(t.weight for t in evaluator.targets)
end

function _starting_cumulative_score(report, targets, horizon)
    sum(targets) do target
        observed = sum(view(target.observed, 1:horizon))
        count_error = report["metrics"][target.name]["cumulative_count_error"]
        target.weight * abs(count_error) / max(observed, 1.0)
    end / sum(t.weight for t in targets)
end

function _starting_count_comparison(plan, target, paired, window)
    component(report) = report["metrics"][target.name]
    period(report) = window === :recent ? component(report)["recent"] : component(report)
    observed = sum(Float64(target.observed[d]) for d in period(first(first(paired)))["days"])
    control = [period(c)["cumulative_count_error"] for (c, _) in paired]
    trial = [period(t)["cumulative_count_error"] for (_, t) in paired]
    added_error = median(abs.(trial) .- abs.(control))
    allowance = max(plan.relative_count_allowance * observed, get(plan.floors, target.name, 1.0))
    (; metric=target.name, window, observed, control_signed_error=median(control),
       candidate_signed_error=median(trial), added_error, allowance)
end

function _starting_comparison(plan, reports, values, seeds, horizon, minimum_pairs;
                              required_seeds=Int[])
    evaluator = plan.fit.evaluator
    if plan.objective === :cumulative_counts
        score = report -> _starting_cumulative_score(report, evaluator.targets, horizon)
        windows = (:prefix,)
    elseif horizon == last(plan.validation_horizons)
        score = report -> _starting_holdout_score(report, evaluator)
        windows = (:recent,)
    else
        score = report -> report["score"]
        windows = (:prefix, :recent)
    end
    control = first(plan.proposals)
    pairs = [get(reports, (seed, control), nothing) => get(reports, (seed, values), nothing)
             for seed in seeds]
    deltas = [c === nothing || t === nothing ? nothing : score(t) - score(c) for (c,t) in pairs]
    paired = filter(p -> first(p) !== nothing && last(p) !== nothing, pairs)
    paired_seeds = seeds[findall(!isnothing, deltas)]
    enough_pairs = length(paired_seeds) >= minimum_pairs && all(in(paired_seeds), required_seeds)
    count_errors = if enough_pairs
        [_starting_count_comparison(plan, target, paired, window)
         for target in evaluator.targets for window in windows]
    else
        []
    end
    (; horizon, paired_seeds, deltas, enough_pairs,
       median_delta=enough_pairs ? median(filter(!isnothing, deltas)) : nothing, count_errors)
end

_starting_report_values(report) =
    Dict(Symbol(k) => Float64(v) for (k,v) in report["fitted_parameters"])

function _starting_reports(directory)
    reports = Dict{Tuple{Int,Dict{Symbol,Float64}},Dict{String,Any}}()
    for (root, _, files) in walkdir(directory)
        "evaluation.json" in files || continue
        report = JSON.parsefile(joinpath(root, "evaluation.json"))
        report["status"] == "completed" || continue
        values = _starting_report_values(report)
        reports[(report["seed"], values)] = report
    end
    reports
end

function _starting_saved_json(path)
    isfile(path) || return nothing
    try
        data = JSON.parsefile(path)
        data isa AbstractDict ? data : nothing
    catch err
        err isa InterruptException && rethrow()
        @debug "Could not read saved startup report" path exception=err
        nothing
    end
end

function _starting_saved_runs(evaluator, directory, proposals, day, seeds; retry_missing=false)
    pending = Set((seed, values) for values in proposals for seed in seeds)
    saved = NamedTuple[]
    directory !== nothing && isdir(directory) || return saved
    for (root, _, files) in walkdir(directory)
        ("evaluation.json" in files || (retry_missing && "worker_status.json" in files)) || continue
        report = _starting_saved_json(joinpath(root, "evaluation.json"))
        source = report === nothing ? root : get(report, "reused_from", root)
        config = _starting_saved_json(joinpath(source, "config_candidate.json"))
        config === nothing && continue
        seed = get(config, "params_seed", nothing)
        seed isa Int && seed in seeds && get(config, "stop_simulation_time", nothing) == day || continue
        values = try
            Dict(name => Float64(_get_path(config, path)) for (name, path) in evaluator.parameter_paths)
        catch err
            err isa InterruptException && rethrow()
            continue
        end
        key = (seed, values)
        key in pending || continue
        config == render_candidate(evaluator, values, day, seed) || continue
        matches_report = report !== nothing && get(report, "horizon", nothing) == day &&
            get(report, "seed", nothing) == seed &&
            get(report, "fitted_parameters", nothing) == Dict(String(k) => v for (k,v) in values)
        daily = joinpath(source, "output_daily.jld2")
        recovered = false
        if retry_missing
            isfile(daily) || continue
            if !matches_report || get(report, "status", nothing) != "completed"
                worker = _read_slurm_worker_status(source)
                worker !== nothing && get(worker, "status", nothing) == "completed" &&
                    get(worker, "exit_code", nothing) == 0 || continue
                report = merge(worker, Dict("horizon" => day, "seed" => seed,
                    "fitted_parameters" => Dict(String(k) => v for (k,v) in values),
                    "stdout" => joinpath(source, "stdout.log"), "stderr" => joinpath(source, "stderr.log")))
                recovered = true
            end
            score = try
                _score_launcher_output(evaluator, report, daily, day, values, seed; reused=true)
            catch err
                err isa InterruptException && rethrow()
                @debug "Could not score saved startup result" daily exception=err
                continue
            end
            isfinite(score) || continue
            report["score"] = score
        else
            matches_report && get(report, "status", nothing) in ("completed", "failed") || continue
            report["status"] == "completed" && !isfile(daily) && continue
        end
        push!(saved, (; report, source, values, seed, recovered))
        delete!(pending, key)
    end
    saved
end

function _starting_saved_batch(evaluator, directory, proposals, day, seeds)
    saved = _starting_saved_runs(evaluator, directory, proposals, day, seeds)
    length(saved) == length(proposals) * length(seeds) &&
        any(run -> run.report["status"] == "completed", saved) ? saved : nothing
end

function _write_reused_starting_reports(evaluator, output, saved, day; rescore=true)
    for (index, run) in enumerate(saved)
        report = run.report
        if rescore && report["status"] == "completed"
            daily = joinpath(run.source, "output_daily.jld2")
            score = _score_launcher_output(evaluator, report, daily, day, run.values, run.seed; reused=true)
            isfinite(score) || error("Nonfinite score while reading saved result $daily")
            report["score"] = score
        end
        report["reused_from"] = run.source
        directory = mkpath(joinpath(output, "reused", string(index)))
        _write_json(joinpath(directory, "evaluation.json"), report)
    end
end

function _retry_starting_batch(evaluator, proposals, day, seeds, execution, minimum_pairs, saved)
    reused = Set((run.seed, run.values) for run in saved)
    groups = Dict{Tuple{Vararg{Int}},Vector{Dict{Symbol,Float64}}}()
    for values in proposals
        missing = Tuple(seed for seed in seeds if (seed, values) ∉ reused)
        isempty(missing) && continue
        push!(get!(groups, missing, Dict{Symbol,Float64}[]), values)
    end
    for (missing, group) in groups
        _evaluate_candidates(evaluator, group, day, collect(missing), execution;
                             min_successful_replicates=min(minimum_pairs, length(missing)))
    end
end

function _starting_stage(plan, indices, horizons, seeds, minimum_pairs, directory;
                         screen_directory=nothing, previous_directory=nothing, retry_missing=false)
    proposals = plan.proposals[indices]
    base = plan.fit.evaluator
    by_day = map(horizons) do day
        original = base.config
        output = joinpath(directory, "day_$day")
        config = LauncherConfig(; (k => (k === :output_dir ? output : getfield(original, k))
                                    for k in fieldnames(LauncherConfig))...)
        evaluator = _with_launcher_config(base, config)
        reuse_screen = screen_directory !== nothing && day in plan.screen_horizons
        run_seeds = reuse_screen ? plan.fresh_seeds : seeds
        previous_day = previous_directory === nothing ? nothing : joinpath(previous_directory, "day_$day")
        if retry_missing
            saved = _starting_saved_runs(evaluator, previous_day, proposals, day, run_seeds; retry_missing)
            recovered = count(run -> run.recovered, saved)
            missing = length(proposals) * length(run_seeds) - length(saved)
            println("day=$day reused=$(length(saved)) recovered=$recovered retry=$missing")
            _write_reused_starting_reports(evaluator, output, saved, day; rescore=false)
            _retry_starting_batch(evaluator, proposals, day, run_seeds, plan.fit.execution, minimum_pairs, saved)
        else
            saved = previous_day === nothing ? nothing :
                _starting_saved_batch(evaluator, previous_day, proposals, day, run_seeds)
            if saved === nothing
                _evaluate_candidates(evaluator, proposals, day, run_seeds, plan.fit.execution;
                                     min_successful_replicates=min(minimum_pairs, length(run_seeds)))
            else
                completed = count(run -> run.report["status"] == "completed", saved)
                println("day=$day reused=$(length(saved)) completed=$completed failed=$(length(saved)-completed)")
                _write_reused_starting_reports(evaluator, output, saved, day)
            end
            recovered = 0
        end
        reports = _starting_reports(output)
        if reuse_screen
            merge!(reports, _starting_reports(joinpath(screen_directory, "day_$day")))
        end
        required_seeds = screen_directory === nothing ? Int[] : plan.fresh_seeds
        evidence = [_starting_comparison(plan, reports, values, seeds, day, minimum_pairs; required_seeds)
                    for values in proposals]
        (; evidence, reused=saved === nothing ? 0 : length(saved), recovered)
    end
    (; candidates=_starting_candidate_rows(proposals, indices, by_day),
       reused=sum(d -> d.reused, by_day), recovered=sum(d -> d.recovered, by_day))
end

function _starting_candidate_rows(proposals, indices, by_day)
    [begin
        evidence = [day.evidence[i] for day in by_day]
        complete = all(e -> e.enough_pairs, evidence)
        (; index, values=proposals[i], evidence, complete,
           average_delta=complete ? mean(e.median_delta for e in evidence) : nothing)
     end for (i, index) in enumerate(indices)]
end

_starting_regression(plan, evidence) =
    evidence.median_delta > plan.max_score_regression ||
    any(c -> c.added_error > c.allowance, evidence.count_errors)

_starting_at_control(plan, row) =
    row.values[plan.paired_parameter] == first(plan.proposals)[plan.paired_parameter]

function _starting_shortlist(plan, candidates)
    ranked = filter(r -> r.complete, candidates[2:end])
    sort!(ranked; by=r -> (any(e -> _starting_regression(plan, e), r.evidence), r.average_delta))
    n = min(length(ranked), plan.max_finalists)
    plan.paired_parameter === nothing && return first(ranked, n)
    fixed = filter(r -> _starting_at_control(plan, r), ranked)
    varied = filter(r -> !_starting_at_control(plan, r), ranked)
    reserved = vcat(first(fixed, min(length(fixed), cld(n, 2))),
                    first(varied, min(length(varied), fld(n, 2))))
    selected = Set(getfield.(reserved, :index))
    remaining = first([r.index for r in ranked if r.index ∉ selected], n - length(reserved))
    union!(selected, remaining)
    filter(r -> r.index in selected, ranked)
end

function _starting_matched_pairs(plan, candidates)
    parameter = plan.paired_parameter
    parameter === nothing && return []
    center = first(plan.proposals)[parameter]
    control_value = Dict(parameter => center)
    fixed = Dict(r.values => r for r in candidates if r.values[parameter] == center)
    pairs = []
    for r in candidates
        r.values[parameter] == center && continue
        counterpart = get(fixed, merge(r.values, control_value), nothing)
        counterpart === nothing && continue
        evidence = [begin
            deltas = [fixed_delta === nothing || varied_delta === nothing ? nothing : varied_delta - fixed_delta
                      for (fixed_delta, varied_delta) in zip(fixed_run.deltas, varied_run.deltas)]
            (; horizon=fixed_run.horizon, deltas,
               median_delta=all(!isnothing, deltas) ? median(deltas) : nothing)
        end for (fixed_run, varied_run) in zip(counterpart.evidence, r.evidence)]
        push!(pairs, (; fixed_index=counterpart.index, varied_index=r.index, evidence))
    end
    pairs
end

function _starting_validated(plan, row)
    row.complete || return false
    main = row.evidence[end-1]
    improved = plan.validation_seeds[findall(d -> d !== nothing && d < 0, main.deltas)]
    main.median_delta <= -plan.minimum_improvement &&
        length(improved) >= plan.validation_majority &&
        all(in(improved), plan.fresh_seeds) &&
        all(e -> !_starting_regression(plan, e), row.evidence)
end

function _starting_fit_profile(plan, directory, seed_path)
    next = plan.next_profile
    next === nothing && return nothing
    raw = _relocate_fit_paths!(deepcopy(next.raw), next.path, next.config, joinpath(directory, "fit"))
    raw["launcher"]["base_config"] = seed_path
    execution = get!(raw, "execution", Dict{String,Any}())
    execution["backend"] = String(plan.fit.execution.backend)
    if plan.fit.execution.backend === :slurm
        slurm = get!(execution, "slurm", Dict{String,Any}())
        source = plan.fit.execution.slurm
        for key in ("submit_command", "queue_command", "cancel_command", "sbatch_args")
            slurm[key] = getfield(source, Symbol(key))
        end
        get!(slurm, "memory", source.memory)
        get!(slurm, "time_limit", source.time_limit)
    end
    path = joinpath(directory, "fit_from_start.toml")
    open(io -> TOML.print(io, raw), path, "w")
    path
end

function _check_starting_repair(plan, previous_screen, previous_validation)
    evaluator = plan.fit.evaluator
    function inspect_batch(stage, directory, proposals, day, seeds)
        saved = _starting_saved_runs(evaluator, joinpath(directory, "day_$day"),
                                     proposals, day, seeds; retry_missing=true)
        missing = length(proposals) * length(seeds) - length(saved)
        recovered = count(run -> run.recovered, saved)
        println("$stage day=$day reused=$(length(saved)) recovered=$recovered retry=$missing")
        (saved, missing)
    end
    screen = [inspect_batch("screen", previous_screen, plan.proposals, day, plan.screen_seeds)
              for day in plan.screen_horizons]
    missing_screen = sum(last, screen)
    if missing_screen > 0
        println("Screen will retry $missing_screen simulations. Validation retries depend on the resulting shortlist.")
        return
    end
    by_day = [begin
        reports = Dict((run.seed, run.values) => run.report for run in saved)
        evidence = [_starting_comparison(plan, reports, values, plan.screen_seeds, day, plan.screen_pairs)
                    for values in plan.proposals]
        (; evidence)
    end for ((saved, _), day) in zip(screen, plan.screen_horizons)]
    candidates = _starting_candidate_rows(plan.proposals, eachindex(plan.proposals), by_day)
    shortlist = _starting_shortlist(plan, candidates)
    proposals = plan.proposals[vcat(1, getfield.(shortlist, :index))]
    missing_validation = sum(plan.validation_horizons) do day
        seeds = day in plan.screen_horizons ? plan.fresh_seeds : plan.validation_seeds
        _, missing = inspect_batch("validation", previous_validation, proposals, day, seeds)
        missing
    end
    println("Will schedule $missing_validation simulations across validation horizons.")
end

"""Screen joint scalar changes and validate shortlisted starting points with at most three seeds.

Use `wide=true` to apply the sampling and resource overrides in `[starting_point.wide]`.
Use `resume_from` to reuse fully recorded batches from a previous run with
matching candidate configurations. With `retry_missing=true`, recover completed
workers and retry only simulations without usable saved results.
"""
function search_starting_point(path::AbstractString; check::Bool=false, wide::Bool=false,
                               resume_from::Union{Nothing,AbstractString}=nothing,
                               retry_missing::Bool=false)
    retry_missing && resume_from === nothing &&
        throw(ArgumentError("retry_missing requires resume_from"))
    plan = _starting_point_plan(path; wide)
    fit = plan.fit
    previous_screen = nothing
    previous_validation = nothing
    if resume_from !== nothing
        resume_from = abspath(resume_from)
        previous_screen = joinpath(resume_from, "screen")
        isdir(previous_screen) || throw(ArgumentError("missing screen directory in $resume_from"))
        previous_validation = joinpath(resume_from, "validation")
    end
    println("Screen evaluates $(length(plan.proposals)) configurations including control × ",
        "$(length(plan.screen_seeds)) paired seeds × $(length(plan.screen_horizons)) horizons ",
        "$(plan.screen_horizons) = $(plan.max_screen) simulations")
    if plan.paired_parameter !== nothing
        parameter = plan.paired_parameter
        if plan.paired_values === nothing
            center = first(plan.proposals)[parameter]
            fixed_count = count(values -> values[parameter] == center, plan.proposals)
            println("Comparison for $parameter: $fixed_count configurations at $center ",
                    "(including control), $(length(plan.proposals) - fixed_count) with varied values")
        else
            groups = ["$(count(values -> values[parameter] == level, plan.proposals)) at $level"
                      for level in plan.paired_values]
            println("Comparison for $parameter: ", join(groups, ", "), " (including control)")
        end
    end
    println("Validation reuses screening results and adds $(length(plan.fresh_seeds)) fresh seed(s) ",
        "at $(plan.screen_horizons). It runs all $(length(plan.validation_seeds)) seeds at day ",
        "$(last(plan.validation_horizons)) for up to $(plan.max_finalists) finalists and control. ",
        "Up to $(plan.max_validation) new simulations.")
    if fit.execution.backend === :slurm
        workers = min(fit.execution.max_workers, max(plan.screen_tasks, plan.validation_tasks))
        println("Slurm submits $(plan.screen_tasks) tasks per screening horizon and up to ",
            "$(plan.validation_tasks) per validation horizon, with at most $workers active tasks")
    end
    println("Maximum $(plan.max_screen + plan.max_validation) simulations on the ", fit.execution.backend, " backend")
    plan.objective === :cumulative_counts && println("Starting point scoring and validation use cumulative counts through each horizon")
    fit.evaluator.config.write_household_attack_rate && println("Household attack rate summaries enabled")
    daily_reporting = _daily_reporting(fit.evaluator)
    println("Daily reporting ", something(daily_reporting, "unspecified"))
    if check
        if retry_missing
            _check_starting_repair(plan, previous_screen, previous_validation)
        elseif previous_screen !== nothing
            reused_screen = 0
            for day in plan.screen_horizons
                saved = _starting_saved_batch(fit.evaluator, joinpath(previous_screen, "day_$day"),
                                             plan.proposals, day, plan.screen_seeds)
                if saved === nothing
                    println("day=$day will run $(plan.screen_tasks) screening simulations")
                else
                    println("day=$day will reuse $(length(saved)) screening results")
                    reused_screen += length(saved)
                end
            end
            println("Up to $(plan.max_screen + plan.max_validation - reused_screen) new simulations after screening reuse")
        end
        return plan
    end

    prefix = wide ? "start_wide_" : "start_"
    directory = mktempdir(mkpath(fit.evaluator.config.output_dir); prefix, cleanup=false)
    println("Starting point reports in ", directory)
    screen_directory = joinpath(directory, "screen")
    screen = _starting_stage(plan, collect(eachindex(plan.proposals)), plan.screen_horizons,
        plan.screen_seeds, plan.screen_pairs, screen_directory; previous_directory=previous_screen, retry_missing)
    shortlist = _starting_shortlist(plan, screen.candidates)
    _write_json(joinpath(directory, "screen_result.json"),
        (; daily_reporting, objective=plan.objective, seeds=plan.screen_seeds, minimum_pairs=plan.screen_pairs, candidates=screen.candidates,
           finalists=getfield.(shortlist, :index), paired_parameter=plan.paired_parameter,
           paired_values=plan.paired_values, matched_pairs=_starting_matched_pairs(plan, screen.candidates)))

    validation_stage = isempty(shortlist) ? (; candidates=[], reused=0, recovered=0) :
        _starting_stage(plan, vcat(1, getfield.(shortlist, :index)), plan.validation_horizons,
            plan.validation_seeds, plan.validation_pairs, joinpath(directory, "validation");
            screen_directory, previous_directory=previous_validation, retry_missing)
    validation = validation_stage.candidates
    reused_simulations = screen.reused + validation_stage.reused
    winners = filter(r -> r.index != 1 && _starting_validated(plan, r), validation)
    sort!(winners; by=r -> (r.evidence[end-1].median_delta, r.average_delta))
    fixed_winner = plan.paired_parameter === nothing ? nothing :
        findfirst(r -> _starting_at_control(plan, r), winners)
    varied_winner = plan.paired_parameter === nothing ? nothing :
        findfirst(r -> !_starting_at_control(plan, r), winners)
    preferred_winner = plan.prefer_control_value ? something(fixed_winner, 1) : 1
    winner = isempty(winners) ? nothing : winners[preferred_winner]
    status = if winner !== nothing
        "validated"
    elseif isempty(validation) || any(r -> !r.complete, validation)
        "insufficient_pairs"
    else
        "control_retained"
    end
    seed_path = nothing
    fit_profile = nothing
    if winner !== nothing
        seed_path = joinpath(directory, "starting_config.json")
        _write_json(seed_path, _config_with_parameters(fit.evaluator, winner.values))
        fit_profile = _starting_fit_profile(plan, directory, seed_path)
    end
    _write_json(joinpath(directory, "starting_point_result.json"),
        (; status, daily_reporting, objective=plan.objective, profile=abspath(path), wide, resume_from, baseline=fit.evaluator.config.base_config,
           control_values=first(plan.proposals),
           paired_parameter=plan.paired_parameter,
           paired_values=plan.paired_values,
           prefer_control_value=plan.prefer_control_value,
           best_fixed_index=fixed_winner === nothing ? nothing : winners[fixed_winner].index,
           best_varied_index=varied_winner === nothing ? nothing : winners[varied_winner].index,
           selected_index=winner === nothing ? 1 : winner.index, seed_path, fit_profile,
           planned_simulations=plan.max_screen + plan.max_validation,
           scheduled_simulations=plan.max_screen + length(validation) * plan.validation_runs_per_candidate -
               reused_simulations,
           reused_simulations, recovered_simulations=screen.recovered + validation_stage.recovered,
           seeds=plan.validation_seeds, screen_seeds=plan.screen_seeds, fresh_seeds=plan.fresh_seeds,
           minimum_pairs=plan.validation_pairs,
           minimum_improving_seeds=plan.validation_majority,
           plan.minimum_improvement, plan.max_score_regression, candidates=validation,
           matched_pairs=_starting_matched_pairs(plan, validation),
           passing_candidates=getfield.(winners, :index)))
    (; status, directory, seed_path, fit_profile)
end
