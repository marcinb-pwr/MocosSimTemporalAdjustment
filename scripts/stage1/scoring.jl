const DAYS = (120, 180, 240)
const END_DAY = last(DAYS)
const AGES = ("00_04", "05_14", "15_34", "35_59", "60_79", "80_plus")
const TOTALS = ("detections", "deaths")
const CHANNELS = (TOTALS..., "detections_05_14", "deaths_15_59")

function series(read, metrics)
    data = Dict{String,Vector{Float64}}()
    for metric in metrics
        for age in ("total", AGES...)
            values = read("daily_age_$(age)_$metric")
            length(values) >= END_DAY || error("Incomplete $metric for $age")
            data[age == "total" ? metric : "$(metric)_$age"] = values[1:END_DAY]
        end
        sum(data["$(metric)_$a"] for a in AGES) == data[metric] ||
            error("Daily age totals disagree for $metric")
    end
    data["deaths_15_59"] = data["deaths_15_34"] + data["deaths_35_59"]
    data["deaths_00_14"] = data["deaths_00_04"] + data["deaths_05_14"]
    data
end

function truth(directory)
    data = series(k -> load_observations(joinpath(directory, k * ".csv")), TOTALS)
    all(sum(data[k][1:first(DAYS)]) > 0 for k in CHANNELS) ||
        error("Targets need a positive denominator by day 120")
    data
end

function trajectory(directory, report=Dict())
    # The adapter verifies all episode identities before a run is admitted.
    daily = joinpath(directory, "output_daily.jld2")
    har = MTA._reported_household_attack_rate(report, daily, END_DAY, 1; reused=false)
    data = jldopen(daily, "r") do file
        group = file["1"]
        read = k -> k == "daily_age_total_infections" ? group["daily_infections"] : group[k]
        series(read, (TOTALS..., "infections"))
    end
    data, only(har["trajectories"])
end

prefix(data, h) = Dict(k => sum(view(v, 1:h)) for (k,v) in data)
counts(data) = Dict(string(h) => prefix(data, h) for h in DAYS)
weekly(v) = [sum(view(v, i:min(i+6, END_DAY))) for i in 1:7:END_DAY]

function variation(sim, gt, k)
    sim[k] == 0 && return 1.0
    sum(abs(sim["$(k)_$a"]/sim[k] - gt["$(k)_$a"]/gt[k]) for a in AGES)/2
end

# Score each trajectory before averaging. A late wave on one seed cannot
# cancel an early one on the other. The last two days form a short final bin.
function score(data, gt)
    sim, target = counts(data), counts(gt)
    cumulative = mean(abs(sim[h][k]/target[h][k] - 1) for k in CHANNELS for h in keys(target))
    wape = Dict(k => sum(abs.(weekly(data[k]) - weekly(gt[k])))/sum(gt[k]) for k in CHANNELS)
    temporal = mean(values(wape))
    age = mean(variation(sim[h], target[h], k) for k in TOTALS for h in keys(target))
    Dict("counts" => sim, "weekly_wape" => wape,
         "weekly" => Dict(k => weekly(data[k]) for k in CHANNELS),
         "cumulative" => cumulative, "temporal" => temporal, "age" => age,
         "loss" => 0.4*cumulative + 0.4*temporal + 0.2*age)
end

function weekly_report(replicates, gt)
    [Dict("first_day" => start, "last_day" => min(start+6, END_DAY),
          "channels" => Dict(k => begin
              observed = sum(view(gt[k], start:min(start+6, END_DAY)))
              simulated = mean(r["weekly"][k][bin] for r in replicates)
              (; observed, simulated, error=simulated-observed)
          end for k in CHANNELS)) for (bin,start) in enumerate(1:7:END_DAY)]
end

function pool_har(replicates, group)
    rows = [r["har"][group] for r in replicates]
    contacts = sum(r["contacts"] for r in rows)
    cases = sum(r["secondary_cases"] for r in rows)
    Dict("contacts" => contacts, "secondary_cases" => cases,
         "attack_rate" => contacts == 0 ? nothing : cases/contacts)
end

# Keep signed residuals. Use an absolute error, never a relative one, at zero GT.
function assess(replicates, target, limits)
    result = Dict{String,Any}(k => mean(r[k] for r in replicates)
                              for k in ("loss", "cumulative", "temporal", "age"))
    failures = Dict{String,Float64}()
    diagnostics = Dict{String,Any}()
    lo, hi = limits["dark_figure"]
    for day in DAYS
        h = string(day)
        g = target[h]
        rows = [r["counts"][h] for r in replicates]
        s = Dict(k => mean(r[k] for r in rows) for k in keys(first(rows)))
        relative = Dict(k => g[k] == 0 ? nothing : s[k]/g[k] - 1 for k in keys(g))
        tests = day == END_DAY ? (CHANNELS..., "deaths_80_plus") : TOTALS
        for k in tests
            limit = limits[day == END_DAY ? k : "early_totals"]
            excess = abs(relative[k]) - limit
            excess > 1e-12 && (failures["$(h)_$k"] = excess)
        end
        df = s["detections"] == 0 ? nothing : s["infections"]/s["detections"]
        excess = df === nothing ? 1.0 : max(lo-df, df-hi)/hi
        excess > 1e-12 && (failures["$(h)_dark_figure"] = excess)
        diagnostics[h] = Dict("sim" => s, "dark_figure" => df, "relative_errors" => relative,
                              "errors" => Dict(k => s[k]-g[k] for k in keys(g)))
    end
    result["diagnostics"] = diagnostics
    result["excess"] = failures
    result["objective"] = result["loss"] + maximum(values(failures); init=0.0)
    result["har_240"] = Dict(g => pool_har(replicates, g) for g in ("households", "care_units"))
    if haskey(limits, "household_har_band")
        # A soft preference only. Keep the GT loss and hard acceptance tests unchanged.
        a, b = limits["household_har_band"]
        rate = result["har_240"]["households"]["attack_rate"]
        rate === nothing && error("Cannot score household HAR without eligible contacts")
        result["har_penalty"] = max(0.0, a-rate, rate-b)
        result["objective"] += result["har_penalty"]
    end
    result
end
