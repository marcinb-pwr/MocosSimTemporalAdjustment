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

    hart = TOML.parsefile(joinpath(S.ROOT, "experiments", "stage1_240_hart.toml"))
    S.validate(hart)
    @testset "Hart preferences keep GT and care units separate" begin
        limits = hart["limits"]
        row = replicate(1,1; df=4.8)
        scored = S.assess([row], target, limits)
        @test isempty(scored["excess"])
        @test scored["har_penalty"] ≈ 0.04
        @test scored["objective"] ≈ scored["loss"] + 0.04
        row["har"]["households"] = Dict("contacts"=>12, "secondary_cases"=>3)
        row["har"]["care_units"] = Dict("contacts"=>50, "secondary_cases"=>49)
        @test S.assess([row], target, limits)["har_penalty"] == 0
        over = S.assess([replicate(1,1; df=4.9)], target, limits)
        @test Set(keys(over["excess"])) == Set(["120_dark_figure","180_dark_figure","240_dark_figure"])
        @test !haskey(stats, "har_penalty")
        bad = deepcopy(hart)
        bad["limits"]["household_har_band"] = [0.26,0.24]
        @test_throws ErrorException S.validate(bad)
    end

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

        @testset "Hart follow-up with paired age coupling" begin
            ref = deepcopy(cfg)
            for (key,value) in [(S.SCHOOL,0.025),(S.CLASS,0.05),(S.AGE_COUPLING,0.567),
                                (S.HOUSEHOLD,0.182),("mild_detection_prob",0.137),
                                ("$(S.AGE_FACTOR).00_14",0.4),("$(S.AGE_FACTOR).15_34",0.45),
                                ("$(S.AGE_FACTOR).35_59",0.52)]
                S.MTA._set_path!(ref,key,value)
            end
            options = hart["search"]["hart"]
            values_for(x) = Dict(string(k)=>S.MTA._get_path(x,string(k)) for k in keys(d.control))
            second = deepcopy(ref)
            for k in S.MODULATIONS
                second[k]["params"]["interval_values"][1:8] .= 0.6
            end
            screen = Dict("candidates"=>[Dict("index"=>126, "params"=>values_for(second)),
                                         Dict("index"=>176, "params"=>values_for(ref))])
            timing = S.hart_reference(ref,screen,options)
            @test_throws ErrorException S.hart_reference(second,screen,options)
            @test timing["tracing_modulation"] == ref["tracing_modulation"]
            @test timing["infection_modulation"] == second["infection_modulation"]
            ctl = S.prepare(ref,timing,dir; refine=true)
            @test ctl == ref
            h = S.design(ctl,timing,hart)
            first_round = S.proposals(h,1,NamedTuple[])
            @test first_round[1].params == h.control
            @test first_round[2].params[Symbol(S.HOUSEHOLD)] == 0.23
            @test first_round[3].params[:mild_detection_prob] ≈ 0.137*0.95
            for (i,scale) in enumerate(options["age_scales"])
                x = first_round[3+i]
                @test x.params[Symbol(S.AGE_COUPLING)] ≈ 0.567*scale
                @test x.params[Symbol(S.SCHOOL)] == 0.005
                @test x.params[Symbol(S.CLASS)] == 0.015
                @test all(isapprox(x.params[k],u) for (k,u) in S.decode(h,x.point))
            end
            ix = 4 + length(options["age_scales"])
            a, b = first_round[ix].params, first_round[ix+1].params
            @test Set(k for k in keys(a) if a[k] != b[k]) == Set(Symbol.((S.SCHOOL, S.CLASS)))
            @test b[Symbol(S.SCHOOL)] == 0.0 && b[Symbol(S.CLASS)] == 0.005
            @test a[:mild_detection_prob] ≈ 0.137*0.90
            @test a[Symbol(S.AGE_COUPLING)] ≈ 0.567*1.005
            @test [a[Symbol("infection_modulation.params.interval_values[$i]")] for i in 1:8] ≈
                [0.5,0.465,0.465,0.52,0.52,0.52,0.51,0.5]
            bad = deepcopy(hart)
            bad["search"]["hart"]["temporal_pair"]["infection_offsets"][1] = 0.5
            @test_throws ErrorException S.validate(bad)
            archive = [(;x...,index=i,stats=Dict("objective"=>1/i)) for (i,x) in enumerate(first_round)]
            more = S.proposals(h,2,archive)
            @test length(more) == 25
            rows = vcat(first_round,more)
            @test allunique([x.params for x in rows])
            for (i,x) in enumerate(rows)
                i == 1 && continue
                @test length(x.point) == h.dim
                @test all(h.bounds[k][1] <= x.params[Symbol(k)] <= h.bounds[k][2] for k in h.paths)
                @test x.params[Symbol(S.CLASS)] > x.params[Symbol(S.SCHOOL)]
                @test all(isapprox(x.params[k],u) for (k,u) in S.decode(h,x.point))
                if i > 3 + length(options["age_scales"])
                    drop = min(1 - x.params[Symbol(S.CLASS)]/0.05, 1 - x.params[Symbol(S.SCHOOL)]/0.025)
                    if drop > 0
                        @test 0.567 < x.params[Symbol(S.AGE_COUPLING)] <= 0.567*(1+drop*options["coupled_age_max_increase"])
                    end
                end
                @test all(x.params[Symbol("tracing_modulation.params.interval_values[$j]")] == 0.5 for j in 1:8)
            end
        end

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
