using MocosSimTemporalAdjustment

1 <= length(ARGS) <= 2 && (length(ARGS) == 1 || ARGS[2] == "--check") || error(
    "Usage: julia --project=. scripts/search_starting_point.jl START.toml [--check]")
result = search_starting_point(ARGS[1]; check=length(ARGS) == 2)
if length(ARGS) == 1
    println("Result: ", result.status)
    if result.seed_path !== nothing
        println("Starting configuration: ", result.seed_path)
        result.fit_profile === nothing || println("Fit profile: ", result.fit_profile)
    end
    result.status == "insufficient_pairs" && exit(1)
end
