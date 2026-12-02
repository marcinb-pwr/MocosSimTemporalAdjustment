@testset "optimizer benchmark shares budgets, starting points, and seeds" begin
    parameters = [Parameter(:x, 0, 1), Parameter(:y, 0, 1)]
    calls = Dict()
    function evaluator_for(method, phase)
        history = get!(calls, (method, phase), Tuple{Float64,Float64,Int,Int}[])
        function evaluate(values, day, seed)
            x, y = values[:x], values[:y]
            push!(history, (x, y, day, seed))
            u, v = x - 0.3, y - 0.7
            (u + v)^2 + 0.1 * (u - v)^2
        end
    end
    decode = point -> Dict(:x => point[1], :y => point[2])
    results = MTA._compare_optimizers(evaluator_for, parameters, decode, 14, 11, 4,
        [2, 3], [4, 5], ExecutionOptions();
        seed=6, radius=0.2, separation=0.05, minimum_successes=2, regularizer=(v,h)->0.0)
    for (method, best, validated, _, archive) in results
        @test length(archive) == 11
        @test length(calls[method, "training"]) == 22
        @test all(call -> call[3] == 14 && call[4] in (2, 3), calls[method, "training"])
        @test calls[method, "validation"] == [(best.values[:x], best.values[:y], 14, s) for s in (4, 5)]
        @test validated.score == best.score == minimum(getfield.(archive, :score))
    end
    @test calls["heuristic", "training"][1:8] == calls["cma_es", "training"][1:8] ==
          calls["bayesian", "training"][1:8]
    @test length(unique([calls[m, "training"][9:end] for m in MTA.BENCHMARK_METHODS])) == 3
end

@testset "optimizer benchmark fixes Saxony severity multipliers" begin
    baseline = JSON.parsefile(joinpath(@__DIR__, "..", "experiments", "config_baseline.json"))
    conditions = baseline["initial_conditions"]
    @test MTA._benchmark_multipliers(baseline, Dict()) ==
          Dict(key => conditions[key] for key in ("death_multiplier", "hospitalization_multiplier"))
    for key in ("death_multiplier", "hospitalization_multiplier")
        @test_throws ArgumentError MTA._benchmark_multipliers(baseline,
            Dict(:tuned => "initial_conditions.$key"))
        changed = deepcopy(baseline)
        changed["initial_conditions"][key] = 3.0
        @test_throws ArgumentError MTA._benchmark_multipliers(changed, Dict())
    end
end

@testset "exported dark figure diagnostics" begin
    mktempdir() do directory
        path = joinpath(directory, "daily.jld2")
        for (infections, report_status, ratio) in (
            ([6, 6, 999], "within_target", 3.0),
            ([2, 2, 999], "outside_target", 1.0),
            (nothing, "missing_series", nothing),
        )
            jldopen(path, "w") do file
                file["1/daily_detections"] = [2, 2, 999]
                isnothing(infections) || (file["1/daily_infections"] = infections)
            end
            output = score_daily(path, [MetricTarget("daily_detections", [2, 2])], 2;
                                 report_dark_figure=true)
            @test output.score == 0
            @test output.dark_figure.ratio === ratio
            @test output.dark_figure.status == report_status
        end
        jldopen(path, "w") do file
            file["1/daily_infections"] = [1]
            file["1/daily_detections"] = [0]
        end
        output = score_daily(path, [MetricTarget("daily_detections", [0])], 1; report_dark_figure=true)
        @test output.dark_figure.status == "zero_detections"
        @test isnothing(output.dark_figure.ratio)
    end
end
