function _config_path(base, raw)
    value = replace(String(raw), r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}" => match -> begin
        name = match[3:end-1]
        haskey(ENV, name) || throw(ArgumentError("environment variable $name is not set"))
        ENV[name]
    end)
    isabspath(value) ? normpath(value) : normpath(joinpath(base, value))
end

function _reject_unknown(section, allowed, label)
    unknown = setdiff(Set(keys(section)), Set(String.(allowed)))
    isempty(unknown) || throw(ArgumentError("unknown $label settings: $(join(sort!(collect(unknown)), ", "))"))
end

function _load_adaptive_checkpoints(section)
    section === nothing && return nothing
    section isa AbstractDict || throw(ArgumentError("adaptive_checkpoints must be a table"))
    _reject_unknown(section, fieldnames(AdaptiveCheckpoints), "adaptive_checkpoints")
    settings = copy(section)
    raw_limits = pop!(settings, "limits", Dict{String,Any}())
    raw_limits isa AbstractDict || throw(ArgumentError("adaptive checkpoint limits must be tables by metric"))
    limits = Dict{String,CountLimit}()
    for (name, raw) in raw_limits
        raw isa AbstractDict || throw(ArgumentError("adaptive checkpoint limit for $name must be a table"))
        _reject_unknown(raw, fieldnames(CountLimit), "adaptive checkpoint limit for $name")
        limits[name] = CountLimit(; (Symbol(k) => v for (k,v) in raw)...)
    end
    AdaptiveCheckpoints(; limits, (Symbol(k) => v for (k,v) in settings)...)
end

"""Load and preflight a TOML fit profile without creating output or launching Julia."""
function load_fit_config(path::AbstractString)
    _load_fit_config(path, TOML.parsefile(path))
end

function _load_fit_config(path, raw)
    base = dirname(abspath(path))
    _reject_unknown(raw, ["launcher", "search", "parameters", "temporal_parameters", "temporal_constraints",
                          "metrics", "scoring", "execution", "adaptive_checkpoints"], "top-level")
    launcher = copy(raw["launcher"])
    _reject_unknown(launcher, fieldnames(LauncherConfig), "launcher")
    for key in ("project_dir", "base_config", "advanced_cli", "output_dir", "input_base_dir")
        haskey(launcher, key) && (launcher[key] = _config_path(base, launcher[key]))
    end
    if haskey(launcher, "julia_bin")
        value = String(launcher["julia_bin"])
        # A bare command is resolved via PATH; paths and environment placeholders are config-relative.
        launcher["julia_bin"] = occursin(r"[/\\$]", value) ? _config_path(base, value) : value
    end
    haskey(launcher, "output_dir") || (launcher["output_dir"] = joinpath(base, "runs", "launcher"))
    config = LauncherConfig(; (Symbol(k) => v for (k,v) in launcher)...)
    search = copy(get(raw, "search", Dict{String,Any}()))
    _reject_unknown(search, vcat(collect(String.(fieldnames(SearchOptions))),
        ["start_day", "step_days", "end_day", "min_successful_replicates",
         "optimizer", "bayesian_batch_size", "include_base_candidate", "refit_previous_intervals"]), "search")
    if haskey(search, "horizons")
        any(haskey(search, k) for k in ("start_day", "step_days", "end_day")) &&
            throw(ArgumentError("use horizons OR start_day/step_days/end_day"))
    else
        search["horizons"] = day_horizons(; (Symbol(k) => pop!(search, k)
            for k in ("start_day", "step_days", "end_day") if haskey(search, k))...)
    end
    search["checkpoint_dir"] = haskey(search, "checkpoint_dir") ?
        _config_path(base, search["checkpoint_dir"]) : joinpath(config.output_dir, "checkpoints")
    min_successful_replicates = pop!(search, "min_successful_replicates", nothing)
    optimizer = pop!(search, "optimizer", nothing)
    optimizer === nothing || optimizer isa AbstractString ||
        throw(ArgumentError("search.optimizer must be a string"))
    optimizer = optimizer === nothing ? nothing : Symbol(optimizer)
    bayesian_batch_size = pop!(search, "bayesian_batch_size", nothing)
    include_base_candidate = pop!(search, "include_base_candidate", false)
    include_base_candidate isa Bool || throw(ArgumentError("search.include_base_candidate must be a boolean"))
    refit_previous_intervals = pop!(search, "refit_previous_intervals", 0)
    refit_previous_intervals isa Int && refit_previous_intervals >= 0 ||
        throw(ArgumentError("search.refit_previous_intervals must be a nonnegative integer"))
    _validate_search_optimizer(optimizer, bayesian_batch_size)
    options = SearchOptions(; (Symbol(k) => v for (k,v) in search)...)
    if min_successful_replicates !== nothing
        min_successful_replicates isa Int && 1 <= min_successful_replicates <= options.repetitions ||
            throw(ArgumentError("search.min_successful_replicates must be an integer between 1 and repetitions"))
    end
    execution_config = copy(get(raw, "execution", Dict{String,Any}()))
    if haskey(execution_config, "batch_size")
        haskey(execution_config, "max_workers") &&
            throw(ArgumentError("use execution.batch_size OR execution.max_workers, not both"))
        execution_config["max_workers"] = pop!(execution_config, "batch_size")
    end
    slurm_config = pop!(execution_config, "slurm", Dict{String,Any}())
    slurm_config isa AbstractDict ||
        throw(ArgumentError("execution.slurm must be a table"))
    _reject_unknown(slurm_config, fieldnames(SlurmOptions), "execution.slurm")
    slurm = SlurmOptions(; (Symbol(k) => v for (k,v) in slurm_config)...)
    backend = pop!(execution_config, "backend", "local")
    backend isa AbstractString ||
        throw(ArgumentError("execution.backend must be \"local\" or \"slurm\""))
    execution_config["backend"] = Symbol(backend)
    execution_config["slurm"] = slurm
    _reject_unknown(execution_config, fieldnames(ExecutionOptions), "execution")
    get!(execution_config, "progress", true)
    execution = ExecutionOptions(; (Symbol(k) => v for (k,v) in execution_config)...)
    parameters = Parameter[]
    paths = Dict{Symbol,String}()
    integers = Symbol[]
    for item in raw["parameters"]
        _reject_unknown(item, ["name", "path", "lower", "upper", "scale", "integer"], "parameter")
        name = Symbol(get(item, "name", item["path"]))
        push!(parameters, Parameter(name, item["lower"], item["upper"]; scale=Symbol(get(item, "scale", "linear"))))
        paths[name] = String(item["path"])
        get(item, "integer", false) && push!(integers, name)
    end
    temporal = TemporalParameter[]
    baseline = JSON.parsefile(config.base_config)
    for item in get(raw, "temporal_parameters", [])
        _reject_unknown(item, ["name", "path", "lower", "upper", "scale"], "temporal parameter")
        root = String(item["path"])
        root in ("infection_modulation", "mild_detection_modulation", "tracing_modulation") ||
            throw(ArgumentError("unsupported temporal modulation: $root"))
        modulation = get(baseline, root, nothing)
        modulation isa AbstractDict && get(modulation, "function", nothing) == "IntervalsModulations" ||
            throw(ArgumentError("$root must use IntervalsModulations"))
        params = modulation["params"]
        get(params, "weight_days", 0) == 1 && get(params, "weight_detected", 0) == 0 &&
            get(params, "weight_deaths", 0) == 0 ||
            throw(ArgumentError("$root must be day-based: weight_days=1, weight_detected=weight_deaths=0"))
        t = TemporalParameter(Symbol(get(item, "name", root)), "$root.params.interval_values",
            item["lower"], item["upper"], params["interval_times"], params["interval_values"];
            scale=Symbol(get(item, "scale", "linear")))
        push!(temporal, t)
        append!(parameters, _temporal_parameters([t]))
        for i in eachindex(t.values)
            paths[_temporal_name(t, i)] = "$(t.path)[$i]"
        end
    end
    _validate(parameters, options)
    checkpoint_policy = _load_adaptive_checkpoints(get(raw, "adaptive_checkpoints", nothing))
    _check_adaptive_options(checkpoint_policy, options)
    constraints = get(raw,"temporal_constraints",Dict{String,Any}())
    _reject_unknown(constraints,fieldnames(TemporalControls),"temporal constraint")
    temporal_controls = TemporalControls(; (Symbol(k)=>v for (k,v) in constraints)...)
    isempty(temporal) && (temporal_controls.max_step !== nothing ||
        temporal_controls.smoothness_weight>0 || temporal_controls.reversal_weight>0) &&
        throw(ArgumentError("temporal constraints require [[temporal_parameters]] entries"))
    refit_previous_intervals == 0 || !isempty(temporal) ||
        throw(ArgumentError("search.refit_previous_intervals requires [[temporal_parameters]] entries"))
    targets = MetricTarget[]
    for item in raw["metrics"]
        _reject_unknown(item, ["name", "file", "weight", "scale"], "metric")
        push!(targets, MetricTarget(item["name"], load_observations(_config_path(base, item["file"]));
                                   weight=get(item, "weight", 1), scale=get(item, "scale", nothing)))
    end
    scoring = copy(get(raw, "scoring", Dict{String,Any}()))
    _reject_unknown(scoring, (:smoothing_days, fieldnames(ScoringOptions)...), "scoring")
    smoothing_days = pop!(scoring, "smoothing_days", 7)
    scoring_options = ScoringOptions(; (Symbol(k) => v for (k,v) in scoring)...)
    evaluator = LauncherEvaluator(config, paths, targets;
        smoothing_days, scoring=scoring_options, integer_parameters=integers, checkpoint_policy)
    checkpoint_policy === nothing || _check_adaptive_observations(checkpoint_policy, options.horizons, targets)
    initial = Dict{Symbol,Float64}[]
    if include_base_candidate
        base = Dict(p.name => Float64(_get_path(evaluator.base, paths[p.name])) for p in parameters)
        for p in parameters
            p.lower <= base[p.name] <= p.upper ||
                throw(ArgumentError("base value for $(p.name) is outside the configured bounds"))
        end
        push!(initial, base)
    end
    # Detect unusable observation windows before launching any candidates.
    recent_days = scoring_options.recent_days
    horizons_to_check = recent_days == 0 ? options.horizons[1:1] : options.horizons
    for target in targets, horizon in horizons_to_check
        start = recent_days == 0 ? 1 : max(1, horizon - recent_days + 1)
        any(!ismissing(_smooth_at(target.observed, day, evaluator.smoothing_days))
            for day in start:min(horizon, length(target.observed))) ||
            throw(ArgumentError("$(target.name) has no usable observations for the scoring window at day $horizon"))
    end
    (evaluator=evaluator, parameters=parameters, options=options, execution=execution,
     min_successful_replicates=min_successful_replicates,
     optimizer=optimizer, bayesian_batch_size=bayesian_batch_size,
     temporal=temporal, temporal_controls=temporal_controls, initial=initial,
     refit_previous_intervals=refit_previous_intervals, checkpoint_policy=checkpoint_policy)
end

function _relocate_fit_paths!(raw, source_profile, config, output_dir)
    launcher = raw["launcher"]
    for key in ("project_dir", "base_config", "input_base_dir", "advanced_cli", "julia_bin")
        launcher[key] = getfield(config, Symbol(key))
    end
    launcher["output_dir"] = output_dir
    search = get!(raw, "search", Dict{String,Any}())
    search["checkpoint_dir"] = joinpath(output_dir, "checkpoints")
    for metric in raw["metrics"]
        metric["file"] = _config_path(dirname(abspath(source_profile)), metric["file"])
    end
    raw
end

"""Fit a launcher TOML profile and export the best full-horizon JSON configuration."""
function fit_launcher(path::AbstractString; resume_from::Union{Nothing,AbstractString}=nothing,
                      warm_start_from::Union{Nothing,AbstractString}=nothing)
    fit = load_fit_config(path)
    if fit.execution.progress
        println(stderr, "Fit profile: ", abspath(path))
        println(stderr, "Daily reporting ", something(_daily_reporting(fit.evaluator), "unspecified"))
        tolerance = fit.checkpoint_policy !== nothing && fit.checkpoint_policy.mode === :autonomous ?
                    "learned at each horizon" : fit.options.score_tolerance
        println(stderr,"Simulation seeds per candidate: ",fit.options.repetitions,
                "; score tolerance: ",tolerance)
        println(stderr, "Temporal fitting: ", isempty(fit.temporal) ?
            "disabled (no [[temporal_parameters]] entries)" :
            join(string.(getfield.(fit.temporal, :name)), ", "))
        isempty(fit.temporal) || println(stderr,"Temporal constraints: ",fit.temporal_controls)
        isempty(fit.temporal) || println(stderr,"Temporal interval policy: ",TEMPORAL_INTERVAL_POLICY)
        println(stderr, "Earlier intervals refitted per modulation: ", fit.refit_previous_intervals)
        println(stderr, "Recent scoring days: ", fit.evaluator.scoring.recent_days)
        fit.checkpoint_policy === nothing || println(stderr, "Adaptive checkpoints: ",
            fit.checkpoint_policy.mode, ", anchors=", fit.checkpoint_policy.anchors)
    end
    minimum_successes = fit.min_successful_replicates
    if resume_from === nothing
        minimum_successes = something(minimum_successes, fit.options.repetitions)
    end
    initial = resume_from === nothing && warm_start_from === nothing ? fit.initial : Dict{Symbol,Float64}[]
    finalists = temporal_search(fit.evaluator, fit.parameters; options=fit.options,
                               initial, resume_from=resume_from, warm_start_from=warm_start_from,
                               temporal=fit.temporal,temporal_controls=fit.temporal_controls,
                               execution=fit.execution, min_successful_replicates=minimum_successes,
                               optimizer=fit.optimizer, bayesian_batch_size=fit.bayesian_batch_size,
                               refit_previous_intervals=fit.refit_previous_intervals)
    isempty(finalists) && error("No candidate met the minimum successful replicate count. " *
                               "See checkpoints in $(fit.options.checkpoint_dir).")
    best = first(finalists)
    isfinite(best.score) || error("All final candidates failed." *
                                 _evaluation_failure_hint(fit.evaluator, best.horizon))
    stage_path = joinpath(fit.options.checkpoint_dir,
        "stage_$(lpad(length(fit.options.horizons), 3, '0'))_day_$(best.horizon).jls")
    resumed = resume_from === nothing ? nothing : load_checkpoint(resume_from)
    # Resuming a completed fit returns its saved survivors without writing a new checkpoint.
    checkpoint = resumed !== nothing && resumed.stage == length(fit.options.horizons) ?
        resumed : load_checkpoint(stage_path)
    reference = get(checkpoint, :adaptive_reference, nothing)
    tolerance = reference === nothing ? fit.options.score_tolerance : reference.threshold
    best_config_seed = checkpoint.replicate_seeds[_representative_replicate(best)]
    candidate = render_candidate(fit.evaluator, best.values, best.horizon, best_config_seed)
    mkpath(fit.evaluator.config.output_dir)
    _write_json(joinpath(fit.evaluator.config.output_dir, "best_config.json"), candidate)
    _write_json(joinpath(fit.evaluator.config.output_dir, "fit_result.json"),
        Dict("score" => best.score, "horizon" => best.horizon,
             "daily_reporting" => get(checkpoint, :daily_reporting, nothing),
             "optimizer" => String(get(checkpoint, :optimizer, :heuristic)),
             "bayesian_batch_size" => get(checkpoint, :optimizer, :heuristic) === :bayesian ?
                 get(checkpoint, :bayesian_batch_size, 8) : nothing,
             "data_score" => median(filter(isfinite, best.replicate_scores)),
             "temporal_regularization" => Dict(String(k)=>v for (k,v) in
                 pairs(_temporal_penalty(best.values,fit.temporal,best.horizon,fit.temporal_controls))),
             "values" => Dict(String(k) => v for (k,v) in best.values),
             "replicate_scores" => [isfinite(score) ? score : nothing for score in best.replicate_scores],
             "replicate_seeds" => checkpoint.replicate_seeds,
             "min_successful_replicates" => get(checkpoint, :min_successful_replicates, fit.options.repetitions),
             "tolerance_met" => checkpoint.tolerance_met,
             "status" => checkpoint.status,
             "calibration_accepted" => checkpoint.accepted,
             "adaptive_assessment" => get(checkpoint, :adaptive_assessment, nothing),
             "adaptive_reference" => reference,
             "review_horizons" => get(checkpoint, :review_horizons, Int[]),
             "score_tolerance" => tolerance,
             "best_config_seed" => best_config_seed))
    finalists
end
