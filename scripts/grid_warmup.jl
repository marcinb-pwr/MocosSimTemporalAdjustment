using MocosSimTemporalAdjustment

function parse_options(args)
    usage = "Usage: julia --project=. scripts/grid_warmup.jl GRID.toml [--check] [--step FRACTION] [--rounds N]"
    isempty(args) && error(usage)
    check = false
    initial_relative_step = nothing
    round_limit = nothing
    i = 2
    while i <= length(args)
        flag = args[i]
        if flag == "--check"
            check = true
        elseif flag in ("--step", "--rounds") && i < length(args)
            i += 1
            if flag == "--step"
                initial_relative_step = parse(Float64, args[i])
            else
                round_limit = parse(Int, args[i])
            end
        else
            error(usage)
        end
        i += 1
    end
    (; check, initial_relative_step, round_limit)
end

options = parse_options(ARGS)
result = grid_warmup(ARGS[1]; options...)
if options.check
    println("Grid warmup ready. Day ", result.horizon, ", seed ", result.seed,
            ", ", result.initial_grid_size, " initial points, round limit ", result.max_rounds, ".")
    println("Initial step ±", round(100 * result.initial_relative_step; digits=8), "% of each baseline value.")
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
