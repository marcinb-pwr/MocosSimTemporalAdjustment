const BENCHMARK_METHODS = ("heuristic", "cma_es", "bayesian")

struct BenchmarkCMAState
    mean::Vector{Float64}
    sigma::Float64
    covariance::Matrix{Float64}
    covariance_path::Vector{Float64}
    sigma_path::Vector{Float64}
    generation::Int
end

# Adapted from MocosSimCMAESOptimizer's sampling and rank updates (c07a1eb).
# This benchmark uses the standard global step size in normalized coordinates.
function _benchmark_cma_update(state, points, losses)
    ranked = sort(filter(i -> isfinite(losses[i]), eachindex(losses)); by=i -> losses[i])
    length(ranked) >= 2 || return state
    selected = ranked[1:min(length(ranked), max(1, length(points) ÷ 2))]
    n = length(state.mean)
    weights = log(length(selected) + 0.5) .- log.(1:length(selected))
    weights ./= sum(weights)
    effective = 1 / sum(abs2, weights)
    sigma_rate = (effective + 2) / (n + effective + 5)
    damping = 1 + 2 * max(0, sqrt((effective - 1) / (n + 1)) - 1) + sigma_rate
    path_rate = (4 + effective / n) / (n + 4 + 2 * effective / n)
    rank_one = 2 / ((n + sqrt(2))^2 + effective)
    rank_mu = min(1 - rank_one, 2 * (effective - 2 + 1 / effective) / ((n + 2)^2 + effective))

    steps = [(points[i] - state.mean) / state.sigma for i in selected]
    step = sum(weights .* steps)
    eig = eigen(Symmetric(state.covariance))
    inverse_root = eig.vectors * Diagonal(inv.(sqrt.(max.(eig.values, 1e-10)))) * eig.vectors'
    sigma_path = (1 - sigma_rate) * state.sigma_path +
                 sqrt(sigma_rate * (2 - sigma_rate) * effective) * (inverse_root * step)
    generation = state.generation + 1
    expected_norm = sqrt(n) * (1 - 1 / (4 * n) + 1 / (21 * n^2))
    path_is_short = norm(sigma_path) / sqrt(1 - (1 - sigma_rate)^(2 * generation)) <
                    (1.4 + 2 / (n + 1)) * expected_norm
    covariance_path = (1 - path_rate) * state.covariance_path +
                      path_is_short * sqrt(path_rate * (2 - path_rate) * effective) * step
    correction = (1 - path_is_short) * path_rate * (2 - path_rate)
    covariance = (1 - rank_one - rank_mu + rank_one * correction) * state.covariance +
                 rank_one * (covariance_path * covariance_path') +
                 rank_mu * sum(w * (s * s') for (w, s) in zip(weights, steps))
    sigma = state.sigma * exp(sigma_rate / damping * (norm(sigma_path) / expected_norm - 1))
    BenchmarkCMAState(state.mean + state.sigma * step, clamp(sigma, 1e-4, 1.0),
                      Matrix(Symmetric(covariance)) + 1e-10I, covariance_path, sigma_path, generation)
end

function _benchmark_cma_proposals(rng, state, count)
    root = cholesky(Symmetric(state.covariance)).L
    [clamp.(state.mean + state.sigma * (root * randn(rng, length(state.mean))), 0, 1) for _ in 1:count]
end

function _benchmark_kernel(a, b)
    distance = sqrt(5) * norm(a - b) / 0.35
    (1 + distance + distance^2 / 3) * exp(-distance)
end

# Matérn-5/2 Gaussian process with a standardized loss and a fixed nugget.
# For each point selected in the batch, condition on its predicted mean so the
# next point accounts for the information gained without using its actual loss.
function _benchmark_bayesian_proposals(rng, points, losses, count)
    n = length(first(points))
    valid = findall(isfinite, losses)
    length(valid) >= 2 || return [rand(rng, n) for _ in 1:count]
    x = points[valid]
    y = losses[valid]
    best = x[argmin(y)]
    pool_size = max(192, 2 * count)
    pool = [rand(rng, n) for _ in 1:pool_size]
    append!(pool, (clamp.(best + 0.18 * randn(rng, n), 0, 1) for _ in 1:pool_size))
    nugget = 0.01
    train_cov = Symmetric([_benchmark_kernel(a, b) for a in x, b in x] + nugget * I)
    factor = cholesky(train_cov)
    projected = factor.L \ [_benchmark_kernel(a, b) for a in x, b in pool]
    standardized = (y .- mean(y)) / max(std(y), eps(Float64))
    prediction = projected' * (factor.L \ standardized)
    uncertainty = [_benchmark_kernel(a, b) for a in pool, b in pool] - projected' * projected

    selected = Vector{Float64}[]
    while length(selected) < count
        index = argmin(prediction - 2 * sqrt.(max.(diag(uncertainty), 0)))
        push!(selected, pool[index])
        cross = uncertainty[:, index]
        uncertainty -= (cross * cross') / (max(uncertainty[index, index], 0) + nugget)
        prediction[findall(==(pool[index]), pool)] .= Inf
    end
    selected
end

function _benchmark_heuristic(rng, recent, parameters, count, radius, separation)
    ranked = filter(c -> isfinite(c.score), recent)
    isempty(ranked) && return [rand(rng, length(parameters)) for _ in 1:count]
    parents = _select(ranked, max(1, count ÷ 10), separation, parameters)
    coordinates = [[_unit(p, c.values[p.name]) for p in parameters] for c in parents]
    fresh = min(max(1, count ÷ 10), count - length(parents))
    append!(coordinates, (rand(rng, length(parameters)) for _ in 1:fresh))
    while length(coordinates) < count
        values = _mutate(rng, rand(rng, parents).values, parameters, radius)
        push!(coordinates, [_unit(p, values[p.name]) for p in parameters])
    end
    coordinates
end

function _compare_optimizers(evaluator_for, parameters, decode, horizon, budget, batch_size,
                             training_seeds, validation_seeds, execution;
                             seed, radius, separation, minimum_successes, regularizer)
    rng = MersenneTwister(seed)
    n = length(parameters)
    warmup = [rand(rng, n) for _ in 1:batch_size]
    proposal_seed = rand(rng, UInt)
    map(BENCHMARK_METHODS) do method
        method_rng = MersenneTwister(proposal_seed)
        evaluator = evaluator_for(method, "training")
        points = Vector{Float64}[]
        archive = Candidate[]
        recent = Candidate[]
        state = BenchmarkCMAState(fill(0.5, n), radius, Matrix{Float64}(I, n, n),
                                  zeros(n), zeros(n), 0)
        started = time()
        while length(archive) < budget
            count = min(batch_size, budget - length(archive))
            proposals = if isempty(archive)
                warmup
            elseif method == "heuristic"
                _benchmark_heuristic(method_rng, recent, parameters, count, radius, separation)
            elseif method == "cma_es"
                _benchmark_cma_proposals(method_rng, state, count)
            else
                _benchmark_bayesian_proposals(method_rng, points, getfield.(archive, :score), count)
            end
            recent = _evaluate_candidates(evaluator, decode.(proposals), horizon, training_seeds, execution;
                                          min_successful_replicates=minimum_successes, regularizer)
            method == "cma_es" && (state = _benchmark_cma_update(state, proposals, getfield.(recent, :score)))
            append!(points, proposals)
            append!(archive, recent)
        end
        training_seconds = time() - started
        best = archive[argmin(getfield.(archive, :score))]
        validated = if isfinite(best.score)
            only(_evaluate_candidates(evaluator_for(method, "validation"), [best.values],
                                      horizon, validation_seeds, execution; regularizer))
        end
        (; method, best, validated, training_seconds, archive)
    end
end

function _benchmark_multipliers(base, paths)
    reference = JSON.parsefile(joinpath(@__DIR__, "..", "experiments", "config_baseline.json"))
    baseline = reference["initial_conditions"]
    actual = base["initial_conditions"]
    multipliers = Dict{String,Union{Nothing,Float64}}()
    for name in ("death_multiplier", "hospitalization_multiplier")
        any(path -> last(_path_parts(path)) == name, values(paths)) &&
            throw(ArgumentError("$name cannot be optimized in the benchmark"))
        if haskey(actual, name)
            value = actual[name]
            value isa Real && !(value isa Bool) && value == baseline[name] ||
                throw(ArgumentError("benchmark requires $name = $(baseline[name]) from the bundled Saxony baseline"))
        end
        multipliers[name] = get(actual, name, nothing)
    end
    multipliers
end

function _benchmark_parameter_bounds(fit, horizon, history)
    temporal_bounds = Dict(_temporal_name(t, _temporal_index(t, horizon)) =>
        _temporal_bounds(t, history, horizon, fit.temporal_controls) for t in fit.temporal)
    active = _active_parameters(fit.parameters, fit.temporal, horizon)
    [Parameter(p.name, get(temporal_bounds, p.name, (p.lower, p.upper))...; scale=p.scale) for p in active]
end

function _benchmark_evaluation_reports(directory)
    isdir(directory) || return []
    [JSON.parsefile(joinpath(run, "evaluation.json")) for run in readdir(directory; join=true)
        if isfile(joinpath(run, "evaluation.json"))]
end

_benchmark_finite(value) = isfinite(value) ? value : nothing

"""
    benchmark_launcher(profile; horizon=nothing, candidates=32, batch_size=8, validation_repetitions=3)

Compare candidate proposals at one fixed horizon and temporal history. Each
method pays for the same common starting batch and total number of evaluations.
Re-score each method's best eligible candidate on the same fresh seeds.
"""
function benchmark_launcher(profile::AbstractString; horizon::Union{Nothing,Int}=nothing,
                            candidates::Int=32, batch_size::Int=8, validation_repetitions::Int=3)
    2 <= batch_size < candidates ||
        throw(ArgumentError("require 2 <= batch_size < candidates to compare adaptive proposals"))
    validation_repetitions > 0 || throw(ArgumentError("validation_repetitions must be positive"))
    fit = load_fit_config(profile)
    horizon = something(horizon, first(fit.options.horizons))
    horizon in fit.options.horizons || throw(ArgumentError("benchmark horizon must be in the fit profile"))
    evaluator = fit.evaluator
    fixed_multipliers = _benchmark_multipliers(evaluator.base, evaluator.parameter_paths)
    history = _temporal_defaults(fit.temporal)
    parameters = _benchmark_parameter_bounds(fit, horizon, history)
    decode = point -> merge(history, Dict(p.name => _value(p, x) for (p, x) in zip(parameters, point)))
    regularizer = (values, day) -> _temporal_penalty(values, fit.temporal, day, fit.temporal_controls).total

    seed_rng = MersenneTwister(fit.options.seed)
    seeds = Int[]
    while length(seeds) < fit.options.repetitions + validation_repetitions
        seed = rand(seed_rng, 1:typemax(Int32))
        seed in seeds || push!(seeds, seed)
    end
    training = seeds[1:fit.options.repetitions]
    validation = seeds[(fit.options.repetitions + 1):end]
    output = mktempdir(mkpath(joinpath(evaluator.config.output_dir, "optimizer-benchmarks"));
                       prefix="day_$(horizon)_", cleanup=false)
    function evaluator_for(method, phase)
        original = evaluator.config
        settings = (; (key => (key == :output_dir ? joinpath(output, method, phase) :
                               getfield(original, key)) for key in fieldnames(LauncherConfig))...)
        LauncherEvaluator(LauncherConfig(; settings...), evaluator.base, evaluator.parameter_paths,
                          evaluator.integer_parameters, evaluator.targets, evaluator.smoothing_days,
                          IdDict{Task,Any}())
    end

    results = _compare_optimizers(evaluator_for, parameters, decode, horizon, candidates, batch_size,
                                  training, validation, fit.execution;
                                  seed=rand(seed_rng, UInt), radius=fit.options.initial_radius,
                                  separation=fit.options.min_separation,
                                  minimum_successes=something(fit.min_successful_replicates, length(training)),
                                  regularizer)
    rows = map(results) do result
        reports = _benchmark_evaluation_reports(joinpath(output, result.method, "validation"))
        dark_figure_by_seed = Dict(report["seed"] => get(report, "dark_figure", nothing) for report in reports)
        (; method=result.method, training_launcher_calls=length(result.archive) * length(training),
           validation_launcher_calls=length(reports), training_seconds=result.training_seconds,
           training_score=_benchmark_finite(result.best.score),
           validation_score=isnothing(result.validated) ? nothing : _benchmark_finite(result.validated.score),
           best_parameters=isfinite(result.best.score) ? result.best.values : nothing,
           validation_replicates=[(; seed, loss=isnothing(result.validated) ? nothing :
               _benchmark_finite(result.validated.replicate_scores[i]),
               dark_figure=get(dark_figure_by_seed, seed, nothing)) for (i, seed) in enumerate(validation)])
    end
    report = joinpath(output, "benchmark_result.json")
    _write_json(report, (; horizon, candidates_per_method=candidates, candidate_batch_size=batch_size,
                         training_seeds=training, validation_seeds=validation,
                         active_parameters=getfield.(parameters, :name), frozen_history=history,
                         fixed_multipliers,
                         dark_figure_target=[2.5, 4.0], dark_figure_source="launcher exports (diagnostic only)",
                         methods=rows))
    (; report, methods=rows)
end
