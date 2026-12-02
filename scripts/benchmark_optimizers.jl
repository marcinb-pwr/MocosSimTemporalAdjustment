using MocosSimTemporalAdjustment

1 <= length(ARGS) <= 5 || error(
    "Usage: julia --project=. scripts/benchmark_optimizers.jl FIT.toml [HORIZON] [CANDIDATES=32] [BATCH_SIZE=8] [FRESH_SEEDS=3]")
result = benchmark_launcher(ARGS[1];
    horizon=length(ARGS) >= 2 ? parse(Int, ARGS[2]) : nothing,
    candidates=length(ARGS) >= 3 ? parse(Int, ARGS[3]) : 32,
    batch_size=length(ARGS) >= 4 ? parse(Int, ARGS[4]) : 8,
    validation_repetitions=length(ARGS) >= 5 ? parse(Int, ARGS[5]) : 3)

println("Benchmark report: ", result.report)
for row in result.methods
    println(row.method, "  training calls=", row.training_launcher_calls,
            "  validation calls=", row.validation_launcher_calls,
            "  fresh-seed score=", something(row.validation_score, "unavailable"))
end
