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
       benchmark_launcher, grid_warmup, search_starting_point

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

include("adaptive_checkpoints.jl")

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

function _select(candidates, n, separation, parameters; by=c -> c.score)
    selected = Candidate[]
    ranked = sort(candidates; by)
    for candidate in ranked
        all(_distance(candidate.values, other.values, parameters) >= separation for other in selected) &&
            push!(selected, candidate)
        length(selected) == n && break
    end
    # Diversity is a preference, not a reason to return fewer than requested.
    for candidate in ranked
        length(selected) >= min(n, length(candidates)) && break
        candidate in selected || push!(selected, candidate)
    end
    sort!(selected; by)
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
_daily_reporting(evaluator) = nothing

function _run_stage_batch(evaluator, proposals, horizon, seeds, execution, submission_errors; kwargs...)
    try
        _evaluate_candidates(evaluator, proposals, horizon, seeds, execution; kwargs...)
    catch err
        submission_errors !== nothing && execution.backend === :slurm &&
            err isa Union{ProcessFailedException,Base.IOError} || rethrow()
        push!(submission_errors, sprint(showerror, err))
        [Candidate(copy(values), Inf, horizon, fill(Inf, length(seeds))) for values in proposals]
    end
end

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

A launcher with an adaptive checkpoint policy also checks per-target count error.
Autonomous mode learns a threshold at each horizon, retries failures with the
same seeds and can advance an evaluated stage marked for review. The checkpoint
distinguishes confirmed, provisional and review stages.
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
    policy = _checkpoint_policy(evaluator)
    _check_adaptive_options(policy, options)
    policy_key = _checkpoint_policy_key(policy)
    autonomous = policy !== nothing && policy.mode === :autonomous
    enforce = policy !== nothing && policy.mode in (:enforce, :autonomous)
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
    previous_provisional = false
    last_confirmed = nothing
    review_horizons = Int[]
    scoring = _checkpoint_scoring(evaluator)
    daily_reporting = _daily_reporting(evaluator)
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
        same_policy = isequal(get(saved, :checkpoint_policy, nothing), policy_key)
        same_reporting = isequal(get(saved, :daily_reporting, nothing), daily_reporting)
        if warm_start_from === nothing
            same_reporting || throw(ArgumentError("daily reporting changed; use a fresh fit or warm_start_from to re-evaluate the saved horizon"))
            same_policy || throw(ArgumentError("resume adaptive checkpoint policy differs; use warm_start_from"))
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
                              :trials_per_survivor, :max_rounds_per_horizon, :initial_radius, :radius_decay,
                              :require_tolerance)
        all(isequal(getfield(saved.options, k), getfield(options, k))
            for k in fieldnames(SearchOptions)
            if k != :checkpoint_dir && !(warm_start_from !== nothing && k in warm_start_options)) ||
            throw(ArgumentError("resume search options differ"))
        saved_provisional = get(saved, :provisional, false)
        saved_review = autonomous && same_policy && get(saved, :needs_review, false)
        saved.accepted || saved_provisional || saved_review || warm_start_from !== nothing ||
            throw(ArgumentError("cannot resume past an unaccepted stage"))
        # A previous exporter's scores and gate decisions cannot certify this stage.
        same_policy &= same_reporting
        advance_saved = same_reporting && ((saved.accepted && !(enforce && !same_policy)) ||
                        ((saved_provisional || saved_review) && warm_start_from === nothing))
        previous_provisional = same_reporting && (advance_saved ? (saved_provisional || saved_review) :
                                               get(saved, :previous_provisional, false))
        same_policy && (last_confirmed = get(saved, :last_confirmed, nothing))
        rng = deepcopy(saved.rng)
        parents = [copy(c.values) for c in saved.survivors]
        if warm_start_from !== nothing
            if !advance_saved && isempty(parents)
                parents = copy.(get(saved, :retry_parents, Dict{Symbol,Float64}[]))
                isempty(parents) && saved.stage > 1 &&
                    throw(ArgumentError("failed checkpoint has no candidate history; warm start from the preceding accepted stage"))
            end
            if !advance_saved && (enforce || isempty(saved.survivors)) && saved.options.repetitions == options.repetitions
                retry_seeds = saved.replicate_seeds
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
            advance_saved ? saved.next_radius : saved.radius
        end
        first_stage = saved.stage + (advance_saved ? 1 : 0)
        if autonomous && same_policy
            review_horizons = copy(get(saved, :review_horizons, Int[]))
            advance_saved || filter!(day -> day < saved.horizon, review_horizons)
        end
        warm_start_from !== nothing && !advance_saved && execution.progress &&
            println(stderr,"Warm start: re-evaluating horizon ",saved.horizon)
        survivors = saved.survivors
        warm_start_from !== nothing && first_stage > length(options.horizons) &&
            throw(ArgumentError("warm start needs at least one remaining horizon"))
    end

    execution.progress && println(stderr, "Optimizer: ", selected_optimizer,
        selected_optimizer === :bayesian ? " (adaptive batch size $adaptive_batch_size)" : "")
    for (stage, horizon) in enumerate(options.horizons)
        stage < first_stage && continue
        _reset_checkpoint_counts!(evaluator)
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
        stage_reference = nothing
        nominal = options.score_tolerance
        stage_execution = execution
        failed_batches = Vector{Candidate}[]
        submission_errors = autonomous ? String[] : nothing
        assessments = IdDict{Candidate,NamedTuple}()
        allow_provisional = policy !== nothing && !previous_provisional && stage < length(options.horizons) &&
                            options.horizons[stage+1] - horizon <= policy.max_provisional_days
        assessment(candidate) = get!(assessments, candidate) do
            _candidate_checkpoint(evaluator, candidate, seeds, nominal; allow_provisional)
        end
        rank = enforce ? (c -> _checkpoint_rank(assessment(c))) : (c -> c.score)
        confirmed(c) = enforce ? isfinite(c.score) && assessment(c).decision === :confirmed :
                                 options.score_tolerance !== nothing && c.score <= options.score_tolerance
        incoming(c) = c.values in stage_parents
        batch_confirmed(c) = confirmed(c) && (!autonomous || !incoming(c))
        regularizer = (values, day) -> _temporal_penalty(values, temporal, day, temporal_controls).total
        function evaluate_batch(proposals, round)
            run_batch() = _run_stage_batch(evaluator, proposals, horizon, seeds, stage_execution, submission_errors;
                round, max_rounds=options.max_rounds_per_horizon,
                min_successful_replicates=minimum_successes, regularizer)
            candidates = run_batch()
            if autonomous && !isempty(candidates) && all(c -> !isfinite(c.score), candidates) && isempty(failed_batches)
                push!(failed_batches, candidates)
                stage_execution = ExecutionOptions(; backend=execution.backend, slurm=execution.slurm,
                    max_workers=max(1, execution.max_workers ÷ 2), progress=execution.progress,
                    progress_interval_seconds=execution.progress_interval_seconds)
                execution.progress && println(stderr, "day=$horizon retrying failed batch on the same seeds ",
                                               "with $(stage_execution.max_workers) workers")
                candidates = run_batch()
            end
            if autonomous && stage_reference === nothing
                finite = filter(c -> isfinite(c.score), candidates)
                if !isempty(finite)
                    inherited = filter(incoming, finite)
                    reference = argmin(c -> c.score, isempty(inherited) ? finite : inherited)
                    evidence = _candidate_checkpoint(evaluator, reference, seeds, reference.score; allow_provisional=false)
                    stage_reference = merge(_reference_threshold(policy, reference.score, reference.replicate_scores, evidence),
                        (; source=isempty(inherited) ? :first_finite_batch : :incoming,
                           values=reference.values))
                    nominal = stage_reference.threshold
                    execution.progress && println(stderr, "day=$horizon adaptive threshold=$nominal ",
                        "reference=$(reference.score) source=$(stage_reference.source)")
                end
            end
            candidates
        end
        active_parameters = _active_parameters(parameters, temporal, horizon; refit_previous_intervals)
        for round in 1:options.max_rounds_per_horizon
            rounds = round
            repair = autonomous && round > 1
            lookback = refit_previous_intervals + (repair && !isempty(temporal) ? 1 : 0)
            proposal_radius = repair ? max(radius, min(1.0, 2 * radius)) : radius
            active_parameters = _active_parameters(parameters, temporal, horizon; refit_previous_intervals=lookback)
            encode = selected_optimizer === :bayesian ? _bayesian_encoder(parameters, active_parameters, temporal, horizon) : nothing
            if repair && execution.progress
                println(stderr, "day=$horizon repair round=$round radius=$proposal_radius previous_intervals=$lookback")
            end
            random_count = stage == 1 && round == 1 ? options.random_starts : max(1, options.random_starts ÷ 4)
            refine = stage > 1 || round > 1
            propose_random = () -> _random_proposal(rng, active_parameters, temporal, parents;
                horizon, controls=temporal_controls, refit_previous_intervals=lookback)
            propose_local = parent -> _mutate_proposal(rng, parent, active_parameters, proposal_radius, temporal;
                horizon, controls=temporal_controls, refit_previous_intervals=lookback)
            evaluate = proposals -> evaluate_batch(proposals, round)
            candidates = if selected_optimizer === :bayesian
                budget = length(parents) + random_count
                refine && (budget += length(parents) * options.trials_per_survivor)
                _run_bayesian_round!(archive, evaluate, encode, propose_random, propose_local, rng, parents;
                    budget, random_count, batch_size=adaptive_batch_size, survivor_count=options.survivors,
                    tolerance=options.score_tolerance, stop_when=batch_confirmed)
            else
                proposals = copy(parents)
                append!(proposals, (propose_random() for _ in 1:random_count))
                if refine
                    for parent in parents, _ in 1:options.trials_per_survivor
                        push!(proposals, propose_local(parent))
                    end
                end
                execution.progress && _report_temporal_proposals(stderr, temporal, proposals,
                    horizon, round, length(parents), random_count; refit_previous_intervals=lookback)
                if autonomous
                    evaluated = Set(c.values for c in archive if isfinite(c.score))
                    proposals = unique(filter(v -> v ∉ evaluated, proposals))
                end
                evaluate(proposals)
            end
            push!(round_evaluations, candidates)
            enforce && selected_optimizer !== :bayesian && append!(archive, candidates)
            eligible = filter(c -> isfinite(c.score), enforce || selected_optimizer === :bayesian ? archive : candidates)
            isempty(eligible) && continue
            if enforce
                best_decision = assessment(argmin(rank, eligible)).decision
                eligible = unique(c -> c.values, filter(c -> assessment(c).decision === best_decision, eligible))
            end
            survivors = _select(eligible, options.survivors, options.min_separation, active_parameters; by=rank)
            parents = [copy(candidate.values) for candidate in survivors]
            confirmed(first(survivors)) && break
        end
        met = !isempty(survivors) &&
            (nominal === nothing || first(survivors).score <= nominal)
        best_assessment = policy === nothing || isempty(survivors) ? nothing : assessment(first(survivors))
        accepted = enforce ? best_assessment !== nothing && best_assessment.decision === :confirmed :
                             !isempty(survivors) && (met || !options.require_tolerance)
        provisional = enforce && best_assessment !== nothing && best_assessment.decision === :provisional
        needs_review = autonomous && !isempty(survivors) && !accepted && !provisional
        advance = accepted || provisional || needs_review
        stage_status = if isempty(survivors)
            :all_evaluations_failed
        elseif needs_review
            :needs_review
        elseif enforce
            best_assessment.decision
        elseif options.score_tolerance === nothing
            :completed
        else
            met ? :tolerance_met : :above_tolerance
        end
        next_radius = max(radius * options.radius_decay, 1e-4)
        checkpoint_name = "stage_$(lpad(stage, 3, '0'))_day_$(horizon)"
        state = (schema_version=1, stage=stage, horizon=horizon, radius=radius,
                 next_radius=next_radius, rng=deepcopy(rng), rounds=rounds,
                 replicate_seeds=seeds, status=stage_status, tolerance_met=met, accepted=accepted,
                 min_successful_replicates=minimum_successes, round_evaluations=round_evaluations,
                 scoring=scoring, refit_previous_intervals=refit_previous_intervals,
                 optimizer=selected_optimizer, bayesian_batch_size=adaptive_batch_size,
                 survivors=survivors, options=options, parameters=parameters)
        isnothing(daily_reporting) || (state = merge(state, (; daily_reporting)))
        if policy !== nothing
            enforce && accepted && (last_confirmed = checkpoint_name * ".jls")
            state = merge(state, (; checkpoint_policy=policy_key, adaptive_assessment=best_assessment,
                                   provisional, previous_provisional, last_confirmed))
        end
        if autonomous
            needs_review && push!(review_horizons, horizon)
            state = merge(state, (; adaptive_reference=stage_reference, needs_review,
                                   review_horizons=copy(review_horizons), failed_batches, submission_errors))
        end
        isempty(survivors) && (state = merge(state, (; retry_parents=stage_parents)))
        isempty(temporal) || (state = merge(state, (temporal=temporal,temporal_controls=temporal_controls,
            temporal_interval_policy=TEMPORAL_INTERVAL_POLICY)))
        warm_start_from === nothing || (state = merge(state, (warm_start_from=abspath(warm_start_from),)))
        _save_checkpoint(joinpath(options.checkpoint_dir, checkpoint_name * ".jls"), state)
        if policy !== nothing
            finite_candidates = [c for candidates in round_evaluations for c in candidates if isfinite(c.score)]
            decisions = [assessment(c).decision for c in finite_candidates]
            _write_json(joinpath(options.checkpoint_dir, checkpoint_name * ".json"),
                (; horizon, daily_reporting, policy=policy_key, status=stage_status, accepted, provisional, last_confirmed,
                   adaptive_reference=stage_reference, needs_review, failed_batch_retries=length(failed_batches),
                   submission_errors,
                   finite_candidates=length(finite_candidates),
                   decisions=Dict(String(d) => count(==(d), decisions) for d in (:confirmed, :provisional, :refit)),
                   selected=best_assessment))
        end
        if execution.progress
            best_score = isempty(survivors) ? "unavailable" : string(first(survivors).score)
            println(stderr, "day=$horizon status=$stage_status advance=$advance best_score=$best_score")
        end
        if !advance
            if isempty(survivors)
                hint = _evaluation_failure_hint(evaluator, horizon)
                autonomous && !isempty(submission_errors) && (hint *= "\nSlurm error: " * last(submission_errors))
                !enforce && isempty(hint) && (options.score_tolerance === nothing || !options.require_tolerance) && return survivors
                error("All candidate evaluations failed at day $horizon; checkpoint saved. " *
                      "No candidate met the minimum successful replicate count." * hint)
            end
            if enforce
                recovery = last_confirmed === nothing ? "No earlier stage was confirmed." :
                           "Last confirmed checkpoint: $last_confirmed."
                error("Adaptive checkpoint requires refitting at day $horizon after $rounds rounds. " *
                      "See $checkpoint_name.json. $recovery")
            end
            error("Score tolerance $(options.score_tolerance) not reached at day $horizon " *
                  "after $rounds rounds (best=$(first(survivors).score)); checkpoint saved")
        end
        previous_provisional = provisional || needs_review
        radius = next_radius
    end

    survivors
end

include("launcher_command.jl")
include("episode_checks.jl")
include("launcher.jl")
include("fit_config.jl")
include("validation.jl")
include("optimizer_benchmark.jl")
include("household_attack_rate.jl")
include("grid_warmup.jl")
include("starting_point.jl")

end
