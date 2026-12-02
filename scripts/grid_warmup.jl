using MocosSimTemporalAdjustment

length(ARGS) in (1, 2) && (length(ARGS) == 1 || ARGS[2] == "--check") ||
    error("Usage: julia --project=. scripts/grid_warmup.jl GRID.toml [--check]")
check = length(ARGS) == 2
result = grid_warmup(ARGS[1]; check)
if check
    println("Grid warmup ready. Day ", result.horizon, ", seed ", result.seed,
            ", ", result.initial_grid_size, " initial points, up to ", result.max_rounds, " rounds.")
    println("At most ", result.max_launcher_calls, " launcher calls with up to ", result.max_workers,
            " running in parallel. Last household infection cutoff day ", result.last_infection_cutoff, ".")
    println("Observed detections ", result.observed.detections, " and deaths ", result.observed.deaths)
    for parameter in result.parameters
        println(parameter.path, " = ", parameter.levels)
    end
else
    println("Grid report: ", result.report)
    println(result.stop_reason, " after ", result.rounds, " rounds and ", result.launcher_calls, " launcher calls")
    println("Starting configs meeting the warmup tolerances: ", result.acceptable_starts)
    foreach(println, result.starts)
    isempty(result.starts) && error("No grid evaluation succeeded." * result.failure_hint)
end
