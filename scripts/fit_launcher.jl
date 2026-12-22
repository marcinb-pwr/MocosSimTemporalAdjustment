using MocosSimTemporalAdjustment

if isempty(ARGS) || length(ARGS) > 3 || (length(ARGS) == 2 && ARGS[2] != "--check") ||
   (length(ARGS) == 3 && !(ARGS[2] in ("--resume", "--warm-start")))
    error("Usage: julia --project=. scripts/fit_launcher.jl FIT.toml [--check | --resume CHECKPOINT.jls | --warm-start CHECKPOINT.jls]")
end

if length(ARGS) == 2
    fit = load_fit_config(ARGS[1])
    println("Daily reporting ", something(MocosSimTemporalAdjustment._daily_reporting(fit.evaluator), "unspecified"))
    println("Configuration valid; no simulation started.")
    println("Horizons: ", fit.options.horizons)
    println("Optimizer: ", something(fit.optimizer, :heuristic))
    fit.optimizer === :bayesian &&
        println("Bayesian adaptive batch size: ", something(fit.bayesian_batch_size, 8))
    println("Parameters: ", join(string.(getfield.(fit.parameters, :name)), ", "))
    tolerance = fit.checkpoint_policy !== nothing && fit.checkpoint_policy.mode === :autonomous ?
                "learned at each horizon" : fit.options.score_tolerance
    println("Score tolerance: ", tolerance)
    println("Simulation seeds per candidate: ", fit.options.repetitions)
    println("Candidate workers: ", fit.execution.max_workers)
    println("Evaluate base candidate: ", !isempty(fit.initial))
    println("Threads per launcher: ", fit.evaluator.config.threads)
    fit.evaluator.config.write_household_attack_rate && println("Household attack rate summaries enabled")
    println("Recent scoring: ", fit.evaluator.scoring)
    if fit.checkpoint_policy !== nothing
        println("Adaptive checkpoints: ", fit.checkpoint_policy.mode)
        println("Cumulative anchors: ", fit.checkpoint_policy.anchors)
        println("Bias review window: ", fit.checkpoint_policy.window_days, " days")
    end
    println("Temporal fitting: ", isempty(fit.temporal) ? "disabled" : "enabled")
    isempty(fit.temporal) || println("Temporal constraints: ",fit.temporal_controls)
    isempty(fit.temporal) || println("Temporal interval policy: ",MocosSimTemporalAdjustment.TEMPORAL_INTERVAL_POLICY)
    for t in fit.temporal, day in fit.options.horizons
        indices = MocosSimTemporalAdjustment._active_temporal_indices(t, day, fit.refit_previous_intervals)
        println("Day $day: $(t.name) interval_values[$indices]")
    end
else
    finalists = fit_launcher(ARGS[1];
        resume_from=length(ARGS) == 3 && ARGS[2] == "--resume" ? ARGS[3] : nothing,
        warm_start_from=length(ARGS) == 3 && ARGS[2] == "--warm-start" ? ARGS[3] : nothing)
    println("Best score: ", first(finalists).score, " at day ", first(finalists).horizon)
end
