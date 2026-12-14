module MocosSimTemporalAdjustment

using Random
using Serialization
using Statistics
using CodecZlib
using JSON
using JLD2
using LinearAlgebra
using TOML

export Parameter, TemporalParameter, TemporalControls, SearchOptions, ExecutionOptions, SlurmOptions, Candidate, temporal_search, load_checkpoint,
       day_horizons, LauncherConfig, MetricTarget, LauncherEvaluator, ScoringOptions,
       load_observations, score_daily, render_candidate, fit_launcher, load_fit_config, validate_launcher,
       benchmark_launcher, grid_warmup

"""A bounded simulation parameter. `scale` is `:linear` or `:log`."""
struct Parameter
    name::Symbol
    lower::Float64
    upper::Float64
    scale::Symbol
    function Parameter(name::Symbol, lower::Real, upper::Real; scale::Symbol=:linear)
        isfinite(lower) && isfinite(upper) && 0 <= lower < upper ||
            throw(ArgumentError("expected finite 0 <= lower < upper"))
        scale in (:linear, :log) || throw(ArgumentError("scale must be :linear or :log"))
        scale == :log && lower == 0 && throw(ArgumentError("a log-scaled lower bound must be positive"))
        new(name, Float64(lower), Float64(upper), scale)
    end
end

Base.@kwdef struct SearchOptions
    horizons::Vector{Int} = collect(14:14:84)
    survivors::Int = 12
    trials_per_survivor::Int = 8
    random_starts::Int = 48
    repetitions::Int = 1
    max_rounds_per_horizon::Int = 1
    score_tolerance::Union{Nothing,Float64} = nothing
    require_tolerance::Bool = true
    initial_radius::Float64 = 0.20
    radius_decay::Float64 = 0.75
    min_separation::Float64 = 0.03
    seed::Int = 1
    checkpoint_dir::String = "checkpoints"
end

"""Day prefixes, including `end_day` even when the increment does not divide it."""
function day_horizons(; start_day::Int=14, step_days::Int=14, end_day::Int=84)
    0 < start_day <= end_day || throw(ArgumentError("expected 0 < start_day <= end_day"))
    step_days > 0 || throw(ArgumentError("step_days must be positive"))
    days = collect(start_day:step_days:end_day)
    last(days) == end_day || push!(days, end_day)
    days
end

"""One evaluated parameter set. `score` includes temporal regularization;
`replicate_scores` retain the data-only losses, with `Inf` for failures."""
struct Candidate
    values::Dict{Symbol,Float64}
    score::Float64
    horizon::Int
    replicate_scores::Vector{Float64}
end

function _representative_replicate(candidate::Candidate)
    scores = candidate.replicate_scores
    data_score = median(filter(isfinite, scores))
    argmin(abs.(scores .- data_score))
end

function _validate(parameters, options)
    isempty(parameters) && throw(ArgumentError("at least one parameter is required"))
    isempty(options.horizons) && throw(ArgumentError("at least one horizon is required"))
    issorted(options.horizons) && all(>(0), options.horizons) &&
        allunique(options.horizons) ||
        throw(ArgumentError("horizons must be positive and strictly increasing"))
    allunique(p.name for p in parameters) || throw(ArgumentError("parameter names must be unique"))
    options.survivors > 0 || throw(ArgumentError("survivors must be positive"))
    options.trials_per_survivor >= 0 || throw(ArgumentError("trials_per_survivor cannot be negative"))
    options.random_starts > 0 || throw(ArgumentError("random_starts must be positive"))
    options.repetitions > 0 || throw(ArgumentError("repetitions must be positive"))
    options.max_rounds_per_horizon > 0 || throw(ArgumentError("max_rounds_per_horizon must be positive"))
    options.score_tolerance === nothing ||
        (isfinite(options.score_tolerance) && options.score_tolerance >= 0) ||
        throw(ArgumentError("score_tolerance must be finite and nonnegative"))
    isfinite(options.initial_radius) && options.initial_radius > 0 ||
        throw(ArgumentError("initial_radius must be finite and positive"))
    isfinite(options.min_separation) && options.min_separation >= 0 ||
        throw(ArgumentError("min_separation must be finite and nonnegative"))
    0 < options.radius_decay <= 1 || throw(ArgumentError("radius_decay must be in (0, 1]"))
end

_unit(p::Parameter, value) = p.scale == :log ?
    (log(value) - log(p.lower)) / (log(p.upper) - log(p.lower)) :
    (value - p.lower) / (p.upper - p.lower)

_value(p::Parameter, unit) = p.scale == :log ?
    exp(log(p.lower) + unit * (log(p.upper) - log(p.lower))) :
    p.lower + unit * (p.upper - p.lower)

function _random_values(rng, parameters)
    Dict(p.name => _value(p, rand(rng)) for p in parameters)
end

function _mutate(rng, values, parameters, radius)
    Dict(p.name => _value(p, clamp(_unit(p, values[p.name]) + radius * randn(rng), 0, 1))
         for p in parameters)
end

include("temporal.jl")

function _evaluate(evaluator, values, horizon, seeds; on_replicate=score -> nothing,
                   penalty::Real=0, min_successful_replicates::Int=length(seeds))
    scores = Float64[]
    for seed in seeds
        score = Float64(evaluator(copy(values), horizon, seed))
        push!(scores, isfinite(score) ? score : Inf)
        on_replicate(last(scores))
    end
    successful = filter(isfinite, scores)
    score = length(successful) >= min_successful_replicates ? median(successful) + penalty : Inf
    Candidate(copy(values), score, horizon, scores)
end

include("execution.jl")
include("bayesian_search.jl")

function _distance(a, b, parameters)
    sqrt(sum((_unit(p, a[p.name]) - _unit(p, b[p.name]))^2 for p in parameters))
end

function _select(candidates, n, separation, parameters)
    selected = Candidate[]
    for candidate in sort(candidates; by=c -> c.score)
        all(_distance(candidate.values, other.values, parameters) >= separation for other in selected) &&
            push!(selected, candidate)
        length(selected) == n && break
    end
    # Diversity is a preference, not a reason to return fewer than requested.
    for candidate in sort(candidates; by=c -> c.score)
        length(selected) >= min(n, length(candidates)) && break
        candidate in selected || push!(selected, candidate)
    end
    sort!(selected; by=c -> c.score)
end

function _save_checkpoint(path, state)
    path = abspath(path)
    directory = mkpath(dirname(path))
    mktemp(directory) do temporary, io
        serialize(io, state)
        close(io)
        Base.Filesystem.rename(temporary, path)
    end
end

"""Load a stage checkpoint produced by [`temporal_search`](@ref)."""
load_checkpoint(path::AbstractString) = open(deserialize, path)

# Adapters may provide actionable diagnostics without coupling the search to their I/O.
_evaluation_failure_hint(evaluator, horizon) = ""
_cancel_evaluations(evaluator) = nothing
_checkpoint_scoring(evaluator) = nothing

"""
    temporal_search(evaluator, parameters; options=SearchOptions(), initial=[],
                    resume_from=nothing, warm_start_from=nothing,
                    temporal=TemporalParameter[], temporal_controls=TemporalControls(),
                    execution=ExecutionOptions(), min_successful_replicates=nothing,
                    optimizer=nothing, bayesian_batch_size=nothing, refit_previous_intervals=0)

Fit progressively longer prefixes of a time series. `evaluator(values, horizon, seed)`
must run the simulator and return a finite loss (lower is better). At each horizon,
the prior stage's survivors are re-scored, locally perturbed, and combined with
fresh random candidates. Repeat up to `max_rounds_per_horizon` rounds, stopping
early when the best score reaches `score_tolerance` (when configured). If a
mandatory tolerance is missed, save the stage and stop before the next horizon.
A candidate needs a strict majority of finite replicates by default; pass
`min_successful_replicates` to change this. The candidate score is the median
finite loss plus temporal regularization. If no candidate qualifies after the
last round, save the stage and stop. By default only the active temporal interval
is fitted. Use `refit_previous_intervals` to fit preceding intervals jointly.
Temporal step limits apply in chronological order across all fitted intervals.

`optimizer=:bayesian` learns from the scores observed at the current horizon
and chooses the next batch from proposals that obey the temporal bounds.
`bayesian_batch_size` controls the adaptive batch size and defaults to 8. Fresh
searches default to `:heuristic` when `optimizer` is omitted.

Every completed stage is atomically serialized before the next stage begins. The
return value is the final stage's ranked survivor vector. `resume_from` restores
the optimizer, RNG, radius and minimum replicate count after an accepted stage;
search options (except the checkpoint directory) and parameter definitions must match.
`execution.max_workers` bounds concurrent candidate evaluations and may change
on resume. Proposal RNG generation and result ordering do not depend on scheduling.
"""
function temporal_search(evaluator, parameters::Vector{Parameter};
                         options::SearchOptions=SearchOptions(),
                         initial::Vector{Dict{Symbol,Float64}}=Dict{Symbol,Float64}[],
                         resume_from::Union{Nothing,AbstractString}=nothing,
                         warm_start_from::Union{Nothing,AbstractString}=nothing,
                         temporal::Vector{TemporalParameter}=TemporalParameter[],
                         temporal_controls::TemporalControls=TemporalControls(),
                         execution::ExecutionOptions=ExecutionOptions(),
                         min_successful_replicates::Union{Nothing,Int}=nothing,
                         optimizer::Union{Nothing,Symbol}=nothing,
                         bayesian_batch_size::Union{Nothing,Int}=nothing,
                         refit_previous_intervals::Int=0)
    resume_from !== nothing && warm_start_from !== nothing &&
        throw(ArgumentError("resume_from and warm_start_from are mutually exclusive"))
    isempty(temporal) && (temporal_controls.max_step !== nothing ||
        temporal_controls.smoothness_weight>0 || temporal_controls.reversal_weight>0) &&
        throw(ArgumentError("temporal constraints require temporal parameters"))
    isempty(temporal) || all(p -> p in parameters, _temporal_parameters(temporal)) ||
        throw(ArgumentError("parameters must include all expanded temporal entries"))
    refit_previous_intervals >= 0 || throw(ArgumentError("refit_previous_intervals must be nonnegative"))
    refit_previous_intervals == 0 || !isempty(temporal) ||
        throw(ArgumentError("refit_previous_intervals requires temporal parameters"))
    _validate(parameters, options)
    _validate_search_optimizer(optimizer, bayesian_batch_size)
    selected_optimizer = something(optimizer, :heuristic)
    adaptive_batch_size = something(bayesian_batch_size, 8)
    minimum_successes = something(min_successful_replicates, options.repetitions ÷ 2 + 1)
    1 <= minimum_successes <= options.repetitions ||
        throw(ArgumentError("min_successful_replicates must be between 1 and repetitions"))
    for guess in initial, parameter in parameters
        haskey(guess, parameter.name) ||
            throw(ArgumentError("initial guess is missing $(parameter.name)"))
        parameter.lower <= guess[parameter.name] <= parameter.upper ||
            throw(ArgumentError("initial $(parameter.name) is outside its bounds"))
    end
    rng = MersenneTwister(options.seed)
    parents = copy(initial)
    radius = options.initial_radius
    first_stage = 1
    survivors = Candidate[]
    retry_seeds = nothing
    scoring = _checkpoint_scoring(evaluator)
    checkpoint_path = resume_from === nothing ? warm_start_from : resume_from
    if checkpoint_path !== nothing
        isempty(initial) || throw(ArgumentError("initial and a checkpoint start are mutually exclusive"))
        saved = load_checkpoint(checkpoint_path)
        hasproperty(saved, :schema_version) && saved.schema_version == 1 ||
            throw(ArgumentError("checkpoint does not support exact resume"))
        saved_optimizer = get(saved, :optimizer, :heuristic)
        saved_batch_size = get(saved, :bayesian_batch_size, 8)
        selected_optimizer = something(optimizer, saved_optimizer)
        adaptive_batch_size = something(bayesian_batch_size, saved_batch_size)
        _validate_search_optimizer(selected_optimizer, adaptive_batch_size)
        if warm_start_from === nothing
            selected_optimizer == saved_optimizer ||
                throw(ArgumentError("resume optimizer differs; use warm_start_from to change it"))
            selected_optimizer === :bayesian && adaptive_batch_size != saved_batch_size &&
                throw(ArgumentError("resume Bayesian batch size differs"))
            minimum_successes = get(saved, :min_successful_replicates, saved.options.repetitions)
            (min_successful_replicates === nothing || min_successful_replicates == minimum_successes) ||
                throw(ArgumentError("resume minimum successful replicate count differs"))
            _check_temporal_interval_policy(saved,temporal,options.horizons)
            isequal(saved.parameters, parameters) || throw(ArgumentError("resume parameters differ; use warm_start_from to add temporal vectors"))
            isequal(get(saved, :temporal, TemporalParameter[]), temporal) ||
                throw(ArgumentError("resume temporal definitions differ"))
            isequal(get(saved,:temporal_controls,TemporalControls()),temporal_controls) ||
                throw(ArgumentError("resume temporal constraints differ; use warm_start_from for a changed experiment"))
            get(saved, :refit_previous_intervals, 0) == refit_previous_intervals ||
                throw(ArgumentError("resume interval refitting differs; use warm_start_from for a changed experiment"))
            saved_scoring = get(saved, :scoring, nothing)
            compatible_scoring = saved_scoring === nothing ?
                (scoring === nothing || scoring.recent.recent_days == 0) : isequal(saved_scoring, scoring)
            compatible_scoring ||
                throw(ArgumentError("resume scoring differs; use warm_start_from for a changed experiment"))
        else
            !isempty(temporal) || throw(ArgumentError("warm start requires temporal vectors"))
            previous_temporal = get(saved,:temporal,TemporalParameter[])
            isempty(previous_temporal) || isequal(previous_temporal,temporal) ||
                throw(ArgumentError("warm start temporal definitions differ"))
            temporal_names = Set(p.name for p in _temporal_parameters(temporal))
            old_scalars = [p for p in saved.parameters if !(p.name in temporal_names)]
            new_scalars = [p for p in parameters if !(p.name in temporal_names)]
            [(p.name,p.scale) for p in old_scalars] == [(p.name,p.scale) for p in new_scalars] ||
                throw(ArgumentError("warm start scalar names/scales differ"))
        end
        if warm_start_from !== nothing
            length(options.horizons) >= saved.stage &&
                options.horizons[1:saved.stage] == saved.options.horizons[1:saved.stage] ||
                throw(ArgumentError("warm start must preserve the completed horizon prefix"))
        end
        warm_start_options = (:horizons, :repetitions, :score_tolerance, :random_starts,
                              :trials_per_survivor, :max_rounds_per_horizon, :initial_radius, :radius_decay)
        all(isequal(getfield(saved.options, k), getfield(options, k))
            for k in fieldnames(SearchOptions)
            if k != :checkpoint_dir && !(warm_start_from !== nothing && k in warm_start_options)) ||
            throw(ArgumentError("resume search options differ"))
        saved.accepted || warm_start_from !== nothing ||
            throw(ArgumentError("cannot resume past an unaccepted stage"))
        rng = deepcopy(saved.rng)
        parents = [copy(c.values) for c in saved.survivors]
        if warm_start_from !== nothing
            if !saved.accepted && isempty(parents)
                parents = copy.(get(saved, :retry_parents, Dict{Symbol,Float64}[]))
                isempty(parents) && saved.stage > 1 &&
                    throw(ArgumentError("failed checkpoint has no candidate history; warm start from the preceding accepted stage"))
                if saved.options.repetitions == options.repetitions
                    retry_seeds = saved.replicate_seeds
                end
            end
            parents = [merge(_temporal_defaults(temporal), parent) for parent in parents]
            # A warm start may tighten scalar bounds; preserve temporal history.
            scalar_names = Set(p.name for p in new_scalars)
            clipped = 0
            for parent in parents, p in parameters
                p.name in scalar_names || continue
                value = clamp(parent[p.name],p.lower,p.upper)
                clipped += value != parent[p.name]
                parent[p.name] = value
            end
            execution.progress && println(stderr,"Warm start: scalar values clipped to new bounds=$clipped")
        end
        # A changed experiment may retry a failed stage; it must not skip it.
        radius = if warm_start_from !== nothing && options.initial_radius != saved.options.initial_radius
            options.initial_radius
        else
            saved.accepted ? saved.next_radius : saved.radius
        end
        first_stage = saved.stage + (saved.accepted ? 1 : 0)
        warm_start_from !== nothing && !saved.accepted && execution.progress &&
            println(stderr,"Warm start: retrying unaccepted horizon ",saved.horizon)
        survivors = saved.survivors
        warm_start_from !== nothing && first_stage > length(options.horizons) &&
            throw(ArgumentError("warm start needs at least one remaining horizon"))
    end

    execution.progress && println(stderr, "Optimizer: ", selected_optimizer,
        selected_optimizer === :bayesian ? " (adaptive batch size $adaptive_batch_size)" : "")
    for (stage, horizon) in enumerate(options.horizons)
        stage < first_stage && continue
        active_parameters = _active_parameters(parameters, temporal, horizon; refit_previous_intervals)
        parents = [_constrain_temporal!(copy(parent), temporal, horizon, temporal_controls;
                                       refit_previous_intervals) for parent in parents]
        stage_parents = parents
        # Paired seeds make comparisons fair across candidates and refinement rounds.
        seeds = retry_seeds === nothing ? rand(rng, 1:typemax(Int32), options.repetitions) : retry_seeds
        retry_seeds = nothing
        rounds = 0
        round_evaluations = Vector{Candidate}[]
        survivors = Candidate[]
        archive = Candidate[]
        encode = selected_optimizer === :bayesian ? _bayesian_encoder(parameters, active_parameters, temporal, horizon) : nothing
        regularizer = (values, day) -> _temporal_penalty(values, temporal, day, temporal_controls).total
        for round in 1:options.max_rounds_per_horizon
            rounds = round
            random_count = stage == 1 && round == 1 ? options.random_starts : max(1, options.random_starts ÷ 4)
            refine = stage > 1 || round > 1
            propose_random = () -> _random_proposal(rng, active_parameters, temporal, parents;
                horizon, controls=temporal_controls, refit_previous_intervals)
            propose_local = parent -> _mutate_proposal(rng, parent, active_parameters, radius, temporal;
                horizon, controls=temporal_controls, refit_previous_intervals)
            evaluate = proposals -> _evaluate_candidates(evaluator, proposals, horizon, seeds, execution;
                round, max_rounds=options.max_rounds_per_horizon,
                min_successful_replicates=minimum_successes, regularizer)
            candidates = if selected_optimizer === :bayesian
                budget = length(parents) + random_count
                refine && (budget += length(parents) * options.trials_per_survivor)
                _run_bayesian_round!(archive, evaluate, encode, propose_random, propose_local, rng, parents;
                    budget, random_count, batch_size=adaptive_batch_size, survivor_count=options.survivors,
                    tolerance=options.score_tolerance)
            else
                proposals = copy(parents)
                append!(proposals, (propose_random() for _ in 1:random_count))
                if refine
                    for parent in parents, _ in 1:options.trials_per_survivor
                        push!(proposals, propose_local(parent))
                    end
                end
                execution.progress && _report_temporal_proposals(stderr, temporal, proposals,
                    horizon, round, length(parents), random_count; refit_previous_intervals)
                evaluate(proposals)
            end
            push!(round_evaluations, candidates)
            eligible = filter(c -> isfinite(c.score), selected_optimizer === :bayesian ? archive : candidates)
            isempty(eligible) && continue
            survivors = _select(eligible, options.survivors, options.min_separation, active_parameters)
            parents = [copy(candidate.values) for candidate in survivors]
            options.score_tolerance !== nothing &&
                first(survivors).score <= options.score_tolerance && break
        end
        met = !isempty(survivors) &&
            (options.score_tolerance === nothing || first(survivors).score <= options.score_tolerance)
        accepted = !isempty(survivors) && (met || !options.require_tolerance)
        stage_status = if isempty(survivors)
            :all_evaluations_failed
        elseif options.score_tolerance === nothing
            :completed
        else
            met ? :tolerance_met : :above_tolerance
        end
        next_radius = max(radius * options.radius_decay, 1e-4)
        state = (schema_version=1, stage=stage, horizon=horizon, radius=radius,
                 next_radius=next_radius, rng=deepcopy(rng), rounds=rounds,
                 replicate_seeds=seeds, status=stage_status, tolerance_met=met, accepted=accepted,
                 min_successful_replicates=minimum_successes, round_evaluations=round_evaluations,
                 scoring=scoring, refit_previous_intervals=refit_previous_intervals,
                 optimizer=selected_optimizer, bayesian_batch_size=adaptive_batch_size,
                 survivors=survivors, options=options, parameters=parameters)
        isempty(survivors) && (state = merge(state, (; retry_parents=stage_parents)))
        isempty(temporal) || (state = merge(state, (temporal=temporal,temporal_controls=temporal_controls,
            temporal_interval_policy=TEMPORAL_INTERVAL_POLICY)))
        warm_start_from === nothing || (state = merge(state, (warm_start_from=abspath(warm_start_from),)))
        _save_checkpoint(joinpath(options.checkpoint_dir,
                                  "stage_$(lpad(stage, 3, '0'))_day_$(horizon).jls"), state)
        if execution.progress
            best_score = isempty(survivors) ? "unavailable" : string(first(survivors).score)
            println(stderr, "day=$horizon status=$stage_status accepted=$accepted best_score=$best_score")
        end
        if !accepted
            if isempty(survivors)
                hint = _evaluation_failure_hint(evaluator, horizon)
                isempty(hint) && (options.score_tolerance === nothing || !options.require_tolerance) && return survivors
                error("All candidate evaluations failed at day $horizon; checkpoint saved. " *
                      "No candidate met the minimum successful replicate count." * hint)
            end
            error("Score tolerance $(options.score_tolerance) not reached at day $horizon " *
                  "after $rounds rounds (best=$(first(survivors).score)); checkpoint saved")
        end
        radius = next_radius
    end

    survivors
end

include("launcher.jl")
include("fit_config.jl")
include("validation.jl")
include("optimizer_benchmark.jl")
include("household_attack_rate.jl")
include("grid_warmup.jl")

end
