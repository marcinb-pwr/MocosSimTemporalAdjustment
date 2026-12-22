using Test, TOML, JSON, MocosSimTemporalAdjustment
include(joinpath(@__DIR__, "..", "scripts", "stage1_240.jl"))

@testset "Fixed 240-day search" begin
    S = Stage1
    profile = TOML.parsefile(joinpath(S.ROOT, "experiments", "stage1_240.toml"))
    S.validate(profile)
    gt = S.truth(joinpath(S.ROOT, "gt"))
    target = S.counts(gt)
    @test target["240"]["detections"] == 260775
    @test target["240"]["deaths"] == 9687
    @test target["240"]["detections_05_14"] == 13430
    @test target["240"]["deaths_15_59"] == 280
    @test S.score(gt,gt)["loss"] == 0
    @test S.weekly(ones(240)) == vcat(fill(7,34), 2)
    moved = deepcopy(gt)
    moved["detections"][1] += 1
    moved["detections"][end] -= 1
    @test S.score(moved,gt)["weekly_wape"]["detections"] ≈ 2/260775
    @test S.score(moved,gt)["temporal"] > 0
    @test S.score(moved,gt)["cumulative"] > 0
    shifted = deepcopy(gt)
    shifted["detections_00_04"][1] += 1
    shifted["detections_80_plus"][end] -= 1
    @test S.score(shifted,gt)["age"] > 0

    function replicate(scale, seed; df=3.0)
        data = Dict(k => v .* scale for (k,v) in gt)
        data["infections"] = df .* data["detections"]
        row = S.score(data, gt)
        row["seed"] = seed
        row["har"] = Dict(g => Dict("contacts" => 10, "secondary_cases" => 2)
                          for g in ("households","care_units"))
        row
    end
    stats = S.assess([replicate(1,1),replicate(1,2)], target, profile["limits"])
    @test isempty(stats["excess"])
    @test stats["diagnostics"]["240"]["relative_errors"]["deaths_00_14"] === nothing
    @test stats["har_240"]["households"]["attack_rate"] == 0.2
    poor = S.assess([replicate(1,1; df=5.0)], target, profile["limits"])
    @test poor["objective"] > poor["loss"]
    @test haskey(poor["excess"], "120_dark_figure")
    @test haskey(S.assess([replicate(0.7,1)], target, profile["limits"])["excess"], "240_deaths")

    mktempdir() do dir
        # A tiny input schema exercises rendering without a launcher or WCSS data.
        write(joinpath(dir,"Project.toml"), "[mocossim]\ndaily_reporting = \"episodes-v1\"\n")
        write(joinpath(dir,"advanced_cli.jl"), "")
        write(joinpath(dir,"input.txt"), "test")
        base = Dict{String,Any}(
            "initial_conditions" => Dict{String,Any}("hospitalization_multiplier"=>1.7,"death_multiplier"=>1),
            "transmission_probabilities" => Dict("school"=>0.23636107340262907, "class"=>0.13643928571428574,
                "age_coupling_param"=>0.5244, "household"=>0.2, "omicron_strain_multiplier"=>3.06),
            "mild_detection_prob" => 0.13, "mild_detection_delay"=>3.1,
            "household_params"=>Dict("trace_prob"=>0.25,"holidays_start_stop"=>[61,90]),
            "contact_tracing"=>Dict("probability"=>0.4), "imported_cases"=>[1,2],
            "population_path"=>"old/input.txt", "stop_simulation_threshold"=>100)
        for k in S.MODULATIONS
            base[k] = Dict("params"=>Dict("interval_values"=>fill(0.5,10),
                                         "interval_times"=>collect(30:30:300)))
        end
        history = deepcopy(base)
        for k in S.MODULATIONS
            history[k]["params"]["interval_values"] .= 0.7
        end
        history["transmission_probabilities"]["omicron_strain_multiplier"] = 4.5
        cfg = S.prepare(base, history, dir)
        @test cfg["initial_conditions"]["hospitalization_multiplier"] == 1
        @test base["initial_conditions"]["hospitalization_multiplier"] == 1.7
        wrong = deepcopy(history)
        wrong["infection_modulation"]["params"]["interval_times"][1] = 15
        @test_throws ErrorException S.prepare(cfg, wrong, dir)
        d = S.design(cfg, history, profile)
        filename = joinpath(dir, "base.json")
        S.freeze(filename,cfg)
        S.freeze(filename,cfg)
        @test_throws ErrorException S.freeze(filename,base)
        launcher = LauncherConfig(project_dir=dir,base_config=filename,output_dir=dir)
        ev = LauncherEvaluator(launcher,Dict(k=>String(k) for k in keys(d.control)),
                               [MetricTarget("daily_detections", gt["detections"])])
        ctx = (; ev, d, gt, target, profile, output=dir)
        initial = S.proposals(d, 1, NamedTuple[])
        @test length(initial) == 50
        @test initial == S.proposals(d, 1, NamedTuple[])
        @test initial[1].params == d.control
        @test initial[2].params[Symbol(S.SCHOOL)] == 0.05
        @test initial[3].params[Symbol("infection_modulation.params.interval_values[8]")] == 0.7
        c = render_candidate(ev, initial[4].params, 240, 1)
        @test c["tracing_modulation"]["params"]["interval_values"][9] == 0.5
        @test c["household_params"]["holidays_start_stop"] == [61,90]
        @test c["transmission_probabilities"]["omicron_strain_multiplier"] == 3.06
        @test c["initial_conditions"]["hospitalization_multiplier_by_age"]["80_plus"] == 1
        @test c["initial_conditions"]["death_multiplier"] == 1
        @test c["imported_cases"] == base["imported_cases"]
        @test c["window_start"] == 0 && c["stop_simulation_time"] == 240
        @test S.in_directory(ev,dir).config.output_dir == dir

        seen = Set()
        calls = []
        function synthetic(ctx, name, params, seeds)
            push!(calls, (length(params),seeds))
            validation = name == "validation"
            if !validation
                @test all(p -> p == d.control || p[Symbol(S.CLASS)] > p[Symbol(S.SCHOOL)],params)
                @test all(p -> !(p in seen), params)
                union!(seen,params)
            else
                @test all(p -> p in seen, params)
                @test first(params) == d.control
            end
            effect = validation ? 0.01 : 0.1/length(calls)
            [[replicate(p == d.control ? 1.5 : 1+effect,seed) for seed in seeds] for p in params]
        end
        report = S.search(ctx; evaluate=synthetic)
        @test report.status == "validated"
        @test report.distinct_simulations == 410
        @test length(report.selected_weekly) == 35
        @test report.selected_weekly[end]["first_day"] == 239
        @test report.selected_weekly[end]["last_day"] == 240
        @test sum(w["channels"]["detections"].observed for w in report.selected_weekly) == 260775
        @test length(seen) == 200
        @test first.(calls) == [50,25,25,25,25,25,25,10]
        @test all(c[2] == d.options["seeds"][1:2] for c in calls[1:7])
        @test calls[end][2] == d.options["seeds"][3:3]
        @test !haskey(JSON.parsefile(joinpath(dir,"starting_config.json")), "params_seed")
        @test JSON.parsefile(joinpath(dir,"starting_point_result.json"))["status"] == "validated"
        plateau(ctx,name,params,seeds) = [[replicate(1.3,seed) for seed in seeds] for _ in params]
        review = S.search(merge(ctx,(output=mktempdir(dir),)); evaluate=plateau)
        @test review.rounds == 4 && review.distinct_simulations == 260
        @test review.status == "needs_review"
        @test review.file == "best_unvalidated.json"
        @test !isempty(review.blockers)
        candidates = [(; index=i, params=initial[i].params,
            replicates=[replicate(i == 1 ? 1.2 : 1.0, s) for s in 1:2]) for i in 1:2]
        fresh = [[replicate(1,3)],[replicate(1.05,3)]]
        blocked = S.compare(candidates, fresh, target, profile["limits"])
        @test_throws ErrorException S.compare(candidates, fresh[1:1], target, profile["limits"])
        @test "reference_control" in blocked.results[1].blocked
        @test blocked.status == "needs_review"
        @test blocked.results[2].blocked == ["held_out_seed"]
    end
end
