using MocosSimTemporalAdjustment

usage = "Usage: julia --project=. scripts/search_starting_point.jl START.toml [--wide] [--check]"
isempty(ARGS) && error(usage)
flags = ARGS[2:end]
allunique(flags) && all(in(("--wide", "--check")), flags) || error(usage)
check = "--check" in flags
result = search_starting_point(ARGS[1]; wide="--wide" in flags, check)
if !check
    println("Result: ", result.status)
    if result.seed_path !== nothing
        println("Starting configuration: ", result.seed_path)
        result.fit_profile === nothing || println("Fit profile: ", result.fit_profile)
    end
    result.status == "insufficient_pairs" && exit(1)
end
