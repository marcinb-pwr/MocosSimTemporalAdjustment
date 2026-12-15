using MocosSimTemporalAdjustment
using TOML

length(ARGS) == 2 ||
    error("Usage: julia --project=. scripts/prepare_dec14_fast_fit.jl FIT.toml CHECKPOINT.jls")

source_profile, checkpoint_path = abspath.(ARGS)
fit = load_fit_config(source_profile)
isempty(fit.temporal) && error("The profile must fit temporal parameters")
checkpoint = load_checkpoint(checkpoint_path)
1 <= checkpoint.stage <= length(fit.options.horizons) &&
    fit.options.horizons[1:checkpoint.stage] == checkpoint.options.horizons[1:checkpoint.stage] ||
    error("The checkpoint and profile must have the same completed horizons")

raw = TOML.parsefile(source_profile)
search = get!(raw, "search", Dict{String,Any}())
horizons = copy(fit.options.horizons)
anchors = fit.checkpoint_policy === nothing ? Int[] : fit.checkpoint_policy.anchors
if checkpoint.horizon < 300 && 298 in horizons && 300 ∉ anchors &&
   all(t -> MocosSimTemporalAdjustment._temporal_index(t, 298) ==
            MocosSimTemporalAdjustment._temporal_index(t, 300), fit.temporal)
    filter!(!=(300), horizons)
end
for key in ("start_day", "step_days", "end_day")
    delete!(search, key)
end
search["horizons"] = horizons
search["random_starts"] = min(fit.options.random_starts, 8)
search["trials_per_survivor"] = min(fit.options.trials_per_survivor, 1)
if something(fit.optimizer, get(checkpoint, :optimizer, :heuristic)) === :bayesian
    batch_size = something(fit.bayesian_batch_size, get(checkpoint, :bayesian_batch_size, 8))
    search["bayesian_batch_size"] = min(batch_size, 8)
end

directory = mktempdir(dirname(source_profile); prefix="fit_fast_", cleanup=false)
path = joinpath(directory, "fit.toml")
MocosSimTemporalAdjustment._relocate_fit_paths!(raw, source_profile, fit.evaluator.config, directory)
MocosSimTemporalAdjustment._load_fit_config(path, raw)
open(io -> TOML.print(io, raw), path, "w")
println(path)
