@testset "household attack rate for complete chains from one introduction" begin
    households = [1:4, 5:6, 7:9, 10:11, 12:21, 22:24, 25:25]
    household_of = person -> only(filter(h -> person in h, households))
    age_of = person -> 12 <= person <= 21 ? 85 : 35
    infection(time, subject, source=0) = (; time, subject, source)
    events = sort!([
        # Follow the chain after day 14 and through an index case reinfection.
        infection(10, 1), infection(18, 2, 1), infection(25, 3, 2),
        infection(26, 1, 3), infection(30, 4, 1),
        # An introduction from another household, with zero onward cases.
        infection(166, 5, 1), infection(180, 5),
        infection(1, 7), infection(3, 8, 7), infection(15, 9),
        infection(28, 10), infection(34, 11, 10), infection(166.25, 10, 11),
        infection(35, 12), infection(36, 13, 12),
        infection(20, 22), infection(22, 23, 22), infection(165, 22),
        infection(15, 25),
    ]; by=event -> event.time)
    result = MTA._household_attack_rates(events, 25, household_of, age_of, 180)
    @test result.last_infection_cutoff == 166
    @test result.households == (households=2, contacts=4, secondary_cases=3, direct_cases=1,
        later_generation_cases=2, households_without_spread=1, excluded_recent_households=1,
        excluded_non_single_introductions=2, attack_rate=0.75)
    @test result.care_units == (households=1, contacts=9, secondary_cases=1,
        direct_cases=1, later_generation_cases=0, households_without_spread=0,
        excluded_recent_households=0, excluded_non_single_introductions=0, attack_rate=1/9)
    @test MTA._household_attack_rates([infection(167, 1)], 25, household_of, age_of, 180).households.attack_rate === nothing
end

@testset "warmup objective and complete observation coverage" begin
    function metrics(detections, deaths, secondary; contacts=100, method="single_introduction")
        raw = Dict("horizon" => 180, "infections" => 210, "death_times_source" => "infection_progression",
                   "detections" => vcat(detections, zeros(Int, 179)), "deaths" => vcat(deaths, zeros(Int, 179)),
                   "household" => Dict("method" => method, "followup_days" => 14, "last_infection_cutoff" => 166,
                       "households" => Dict("contacts" => contacts, "secondary_cases" => secondary)))
        MTA._grid_score(raw, 180, (detections=100.0, deaths=100.0))
    end
    @test all(metrics(75, 70, secondary).preferred for secondary in 23:27)
    @test metrics(60, 50, 25).acceptable
    @test !metrics(60, 50, 25).preferred
    @test !metrics(59, 50, 25).acceptable
    @test metrics(100, 100, 22).attack_penalty ≈ 0.25
    @test metrics(100, 100, 28).attack_penalty ≈ 0.25
    @test metrics(100, 100, 30).score > metrics(100, 100, 29).score
    @test metrics(100, 100, 0; contacts=0).score === nothing
    @test metrics(0, 100, 25).dark_figure === nothing
    @test metrics(100, 100, 25).dark_figure_in_band
    @test_throws ErrorException metrics(100, 100, 25; method="legacy")
    @test_throws ArgumentError MTA._grid_observed([
        MetricTarget("daily_detections", [missing, 1]), MetricTarget("daily_deaths", [1, 1])], 2)
end

@testset "warmup shifts, refines, reuses and preserves competing starts" begin
    origin = MTA.GRID_ORIGIN
    recorded = MTA.GridPoint[]
    function evaluate(points, round)
        append!(recorded, points)
        map(points) do point
            (; score=1.0 + (point[1] - 8)^2 / 4 + sum(abs2, point[2:4]), acceptable=true)
        end
    end
    grid = MTA._grid_rounds(evaluate, _ -> true, 6, 4)
    @test first(grid.rounds).new_evaluations == 81
    @test all(a -> Set(point[a] for point in keys(grid.archive) if grid.archive[point].round == 1) == Set([-4, 0, 4]), 1:4)
    @test MTA._grid_value.(0.25, [-4, 0, 4]) == [0.2375, 0.25, 0.2625]
    @test grid.rounds[2].relative_step == 0.05
    @test grid.rounds[2].centers == [(4, 0, 0, 0)]
    @test grid.rounds[2].cached_evaluations > 0
    @test last(grid.rounds).relative_step == 0.0125
    @test length(grid.archive) == length(recorded) && allunique(recorded)
    @test grid.stop_reason == "converged"
    @test only(grid.selected).point == (8, 0, 0, 0)

    twin_basins(points, round) = [(; score=1.0 + (abs(p[1])-4)^2 + sum(abs2, p[2:4]), acceptable=true) for p in points]
    competing = MTA._grid_rounds(twin_basins, _ -> true, 6, 4)
    @test Set(getfield.(competing.selected, :point)) == Set([(-4, 0, 0, 0), (4, 0, 0, 0)])
    @test length(competing.rounds[2].centers) == 2
    @test competing.stop_reason == "converged"

    outside(points, round) = [(; score=1.0 + sum(abs2, p), acceptable=false) for p in points]
    @test MTA._grid_rounds(outside, _ -> true, 6, 4).stop_reason == "plateau_outside_targets"
    @test MTA._grid_rounds(outside, _ -> true, 1, 4).stop_reason == "round_limit"
    @test first(grid.rounds).centers == [origin]
end

@testset "initial-grid sensitivity compares matched parameter changes" begin
    metrics(point) = (; cumulative=(detections=100 + point[1], deaths=80 + 2point[2]),
                       attack_rate=0.25 + 0.005point[3], dark_figure=2.5 + 0.1point[4])
    archive = Dict(p => (; score=1.0, metrics=metrics(p)) for p in MTA._grid_points([MTA.GRID_ORIGIN], 4))
    parameters = [Parameter(Symbol("p$i"), 0, 1) for i in 1:4]
    summary = MTA._grid_sensitivity(archive, parameters)
    @test summary[1].changes.detections == (matched_triples=27, minus_step=-4.0, plus_step=4.0,
                                          minus_5_percent=-4.0, plus_5_percent=4.0)
    @test summary[1].changes.deaths.plus_5_percent == 0.0
    @test summary[2].changes.deaths.plus_5_percent == 8.0
    @test summary[3].changes.attack_rate.plus_5_percent ≈ 0.02
    @test summary[4].changes.dark_figure.minus_5_percent ≈ -0.4

    initial_step = MTA._grid_step_units(0.10)
    @test initial_step == 8
    @test_throws ArgumentError MTA._grid_step_units(0.09)
    @test_throws ArgumentError MTA._grid_step_units(1.0)
    evaluate(points, round) = [(; score=1.0, metrics=metrics(p), acceptable=true) for p in points]
    wider = MTA._grid_rounds(evaluate, _ -> true, 1, 4; initial_step)
    @test length(wider.rounds) == 1
    @test only(wider.rounds).relative_step == 0.10
    @test length(wider.archive) == 81
    @test all(Set(p[i] for p in keys(wider.archive)) == Set([-8, 0, 8]) for i in 1:4)
    wider_summary = MTA._grid_sensitivity(wider.archive, parameters; initial_step)
    @test wider_summary[1].changes.detections == (matched_triples=27, minus_step=-8.0, plus_step=8.0)
end
