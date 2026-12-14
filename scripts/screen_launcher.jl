using MocosSimTemporalAdjustment
using Random
using Statistics

const MTA = MocosSimTemporalAdjustment

1 <= length(ARGS) <= 2 && (length(ARGS) == 1 || ARGS[2] == "--check") || error(
    "Usage: julia --project=. scripts/screen_launcher.jl SCREEN.toml [--check]")
fit = load_fit_config(ARGS[1])
isempty(fit.temporal) || error("Use scalar [[parameters]] for the sensitivity screen")
base = fit.evaluator
options = fit.options
center = Dict(p.name => Float64(MTA._get_path(base.base, base.parameter_paths[p.name]))
              for p in fit.parameters)
step = options.initial_radius
minimum_pairs = something(fit.min_successful_replicates, options.repetitions)

proposals = [center]
changes = [Dict{String,Any}("path" => nothing, "value" => nothing, "base_value" => nothing)]
for p in fit.parameters
    nominal = center[p.name]
    path = base.parameter_paths[p.name]
    integer = p.name in base.integer_parameters
    lower, upper = integer ? (ceil(p.lower), floor(p.upper)) : (p.lower, p.upper)
    0 < nominal && lower <= nominal <= upper && (!integer || isinteger(nominal)) ||
        error("Expected a positive baseline value within bounds for $path")
    for direction in (-1, 1)
        value = clamp(nominal * (1 + direction * step), lower, upper)
        integer && (value = round(value))
        value == nominal && continue
        proposal = copy(center)
        proposal[p.name] = value
        push!(proposals, proposal)
        push!(changes, Dict("path" => path, "value" => value, "base_value" => nominal))
    end
end
length(proposals) > 1 || error("All perturbations round or clip to the baseline")

rng = MersenneTwister(options.seed)
seeds = Int[]
while length(seeds) < options.repetitions
    seed = rand(rng, 1:typemax(Int32))
    seed in seeds || push!(seeds, seed)
end
calls = length(options.horizons) * length(seeds) * length(proposals)
println("$(length(proposals)) candidates × $(length(seeds)) paired seeds × ",
        "$(length(options.horizons)) horizons = $calls launcher calls")
println("Horizons ", options.horizons, " · Backend ", fit.execution.backend)
if length(ARGS) == 2
    for change in changes[2:end]
        println(change["path"], "  ", change["base_value"], " → ", change["value"])
    end
    exit()
end

original = base.config
mkpath(original.output_dir)
directory = mktempdir(original.output_dir; prefix="screen_", cleanup=false)
config = LauncherConfig(; (key => (key == :output_dir ? joinpath(directory, "runs") :
    getfield(original, key)) for key in fieldnames(LauncherConfig))...)
evaluator = MTA._with_launcher_config(base, config)
println("Sensitivity reports in ", directory)

incomplete_horizons = Int[]
for day in options.horizons
    evaluated = MTA._evaluate_candidates(evaluator, proposals, day, seeds, fit.execution;
        min_successful_replicates=minimum_pairs)
    control = first(evaluated).replicate_scores
    rows = map(changes, evaluated) do change, trial
        scores = trial.replicate_scores
        paired = [isfinite(c) && isfinite(s) ? s - c : nothing for (s, c) in zip(scores, control)]
        deltas = filter(!isnothing, paired)
        merge(change, Dict("replicate_data_scores" => [isfinite(s) ? s : nothing for s in scores],
                           "paired_data_score_deltas" => paired, "successful_pairs" => length(deltas),
                           "median_paired_data_score_delta" =>
                               length(deltas) >= minimum_pairs ? median(deltas) : nothing))
    end
    MTA._write_json(joinpath(directory, "day_$day.json"), Dict(
        "profile" => abspath(ARGS[1]), "base_config" => config.base_config, "horizon" => day,
        "relative_step" => step, "replicate_seeds" => seeds, "minimum_pairs" => minimum_pairs,
        "candidates" => rows))
    any(row -> row["successful_pairs"] >= minimum_pairs, rows[2:end]) || push!(incomplete_horizons, day)
end
isempty(incomplete_horizons) ||
    error("No comparable trial at horizons $incomplete_horizons. Inspect the reports in $directory")
