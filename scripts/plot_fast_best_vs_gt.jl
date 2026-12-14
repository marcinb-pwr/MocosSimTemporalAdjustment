using JLD2
using JSON
import MocosSimTemporalAdjustment as MTA
using Dates
using Printf
using Statistics
using TOML

const REPO_ROOT = normpath(joinpath(@__DIR__, ".."))

function parse_arguments(args)
    options = Dict(
        "run-dir" => joinpath(REPO_ROOT, "runs", "saxony-temporal-fast"),
        "gt-dir" => joinpath(REPO_ROOT, "gt"),
        "profile" => joinpath(REPO_ROOT, "experiments", "saxony_temporal_fast.toml"),
        "horizons" => [30, 60, 90, 120, 150],
        "prefix" => "fast",
        "title" => "Saxony temporal-fast",
    )
    for arg in args
        startswith(arg, "--") || error("Unexpected argument: $arg")
        pair = split(arg[3:end], "="; limit=2)
        length(pair) == 2 || error("Expected --name=value, got: $arg")
        name, value = pair
        if name == "horizons"
            options[name] = parse.(Int, split(value, ','))
        elseif name in ("run-dir", "gt-dir", "profile")
            options[name] = abspath(value)
        elseif name == "prefix"
            occursin(r"^[A-Za-z0-9_-]+$", value) || error("Prefix may contain only letters, numbers, _ and -")
            options[name] = value
        elseif name == "title"
            options[name] = value
        else
            error("Unknown option: --$name")
        end
    end
    isempty(options["horizons"]) && error("At least one horizon is required")
    all(>(0), options["horizons"]) || error("Horizons must be positive")
    options["horizons"] = sort!(unique(options["horizons"]))
    options
end

function nested_value(object, path::AbstractString)
    value = object
    for key in split(path, '.')
        value isa AbstractDict && haskey(value, key) ||
            error("Cannot resolve path '$path' in candidate config")
        value = value[key]
    end
    value
end

function temporal_penalty(candidate, horizon, profile)
    temporal = get(profile, "temporal_parameters", Any[])
    isempty(temporal) && return 0.0
    jumps = Float64[]
    reversals = Float64[]
    for parameter in temporal
        modulation = nested_value(candidate, parameter["path"])
        params = modulation["params"]
        times = Float64.(params["interval_times"])
        values = Float64.(params["interval_values"])
        index = searchsortedfirst(times, horizon)
        differences = diff(values[1:index])
        jump = isempty(differences) ? 0.0 : mean(abs.(differences))
        if length(differences) >= 2
            jump += mean(abs.(diff(differences)))
        end
        push!(jumps, jump)

        signs = sign.(filter(x -> abs(x) > 1e-12, differences))
        reversal = length(signs) < 2 ? 0.0 :
            count(i -> signs[i] != signs[i-1], 2:length(signs)) / (length(signs)-1)
        push!(reversals, reversal)
    end
    controls = get(profile, "temporal_constraints", Dict{String,Any}())
    smoothness_weight = Float64(get(controls, "smoothness_weight", 0.0))
    reversal_weight = Float64(get(controls, "reversal_weight", 0.0))
    smoothness_weight * mean(jumps) + reversal_weight * mean(reversals)
end

function candidate_scores(run_dir, horizon, profile)
    directories = String[]
    for path in readdir(run_dir; join=true)
        name = basename(path)
        isdir(path) || continue
        if startswith(name, "day_$(horizon)_seed_")
            push!(directories, path)
        elseif startswith(name, "slurm_day_$(horizon)_round_")
            append!(directories, filter(isdir, readdir(path; join=true)))
        end
    end
    results = NamedTuple[]
    for directory in directories
        report_path = joinpath(directory, "evaluation.json")
        config_path = joinpath(directory, "config_candidate.json")
        output_path = joinpath(directory, "output_daily.jld2")
        isfile(report_path) && isfile(config_path) || continue
        report = JSON.parsefile(report_path)
        get(report, "status", "") == "completed" || continue
        data_score = Float64(report["score"])
        candidate = JSON.parsefile(config_path)
        penalty = temporal_penalty(candidate, horizon, profile)
        push!(results, (
            run=relpath(directory, run_dir),
            directory=directory,
            output=output_path,
            parameters=Dict(Symbol(key) => Float64(value) for (key, value) in report["fitted_parameters"]),
            seed=Int(report["seed"]),
            completed_at=stat(report_path).mtime,
            objective=data_score + penalty,
            data_score=data_score,
            penalty=penalty,
            school=Float64(candidate["transmission_probabilities"]["school"]),
            class=Float64(candidate["transmission_probabilities"]["class"]),
            age_coupling=Float64(candidate["transmission_probabilities"]["age_coupling_param"]),
        ))
    end
    results
end

function best_run(results, horizon, checkpoint)
    with_output = filter(result -> isfile(result.output), results)
    isempty(with_output) &&
        error("No completed day-$horizon run with output_daily.jld2")
    if checkpoint === nothing
        return first(sort!(with_output; by=result -> result.objective))
    end
    saved = MTA.load_checkpoint(checkpoint)
    isempty(saved.survivors) && error("Day $horizon checkpoint has no surviving candidates")
    candidate = first(saved.survivors)
    successful = findall(isfinite, candidate.replicate_scores)
    seeds = Dict(saved.replicate_seeds[i] => candidate.replicate_scores[i] for i in successful)
    data_score = median(collect(values(seeds)))
    matching = filter(with_output) do result
        result.parameters == candidate.values && haskey(seeds, result.seed) &&
            isapprox(seeds[result.seed], result.data_score; rtol=1e-10, atol=1e-12)
    end
    isempty(matching) && error("No daily output matches the leading checkpoint candidate at day $horizon")
    representative = first(sort!(matching; by=result -> (abs(result.data_score - data_score), result.seed)))
    merge(representative, (; objective=candidate.score, data_score, penalty=candidate.score - data_score))
end

function stage_checkpoint(run_dir, horizon)
    checkpoint_dir = joinpath(run_dir, "checkpoints")
    isdir(checkpoint_dir) || return nothing
    files = filter(path -> endswith(path, "_day_$(horizon).jls"), readdir(checkpoint_dir; join=true))
    isempty(files) ? nothing : only(files)
end

function stage_display(run_dir, horizon, default_tolerance)
    checkpoint = stage_checkpoint(run_dir, horizon)
    checkpoint === nothing && return (status="in progress", tolerance=default_tolerance)
    saved = MTA.load_checkpoint(checkpoint)
    reference = get(saved, :adaptive_reference, nothing)
    tolerance = reference === nothing ? default_tolerance : reference.threshold
    status = get(saved, :checkpoint_policy, nothing) === nothing ? "complete" :
             replace(string(get(saved, :status, :complete)), '_' => ' ')
    (; status, tolerance)
end

stage_label(display, horizon, count) = "Day $horizon (n=$count, $(display.status))"

function objective_bounds(results)
    scores = [result.objective for result in results]
    low = max(0.0, floor(minimum(scores)*10)/10 - 0.05)
    high = ceil(maximum(scores)*10)/10
    high <= low && (high = low + 0.1)
    low, high
end

function read_ground_truth(profile, profile_path, gt_dir, metric)
    targets = filter(item -> item["name"] in ("daily_$metric", "daily_age_total_$metric"), profile["metrics"])
    length(targets) == 1 || error("Expected one total $metric target in $profile_path")
    target = only(targets)
    file = replace(target["file"], raw"${MOCOSSIM_GT_DIR}" => gt_dir)
    path = MTA._config_path(dirname(profile_path), file)
    values = MTA.load_observations(path)
    Dict(day => value for (day, value) in enumerate(values) if !ismissing(value))
end

function read_simulation(output_path, horizon)
    daily = jldopen(output_path, "r") do file
        haskey(file, "1") || error("No trajectory 1 in $output_path")
        group = file["1"]
        Dict(
            "detections" => Float64.(group["daily_detections"]),
            "deaths" => Float64.(group["daily_deaths"]),
        )
    end
    for metric in ("detections", "deaths")
        length(daily[metric]) >= horizon ||
            error("Only $(length(daily[metric])) $metric values in $output_path, need $horizon")
    end
    daily
end

function csv_value(value)
    value === nothing ? "" : @sprintf("%.6f", value)
end

function write_comparison_csv(path, gt, selected, simulations, max_horizon)
    open(path, "w") do io
        horizons = sort!(collect(keys(selected)))
        println(io, "day,gt_detections," *
                join(("sim$(h)_detections" for h in horizons), ',') *
                ",gt_deaths," * join(("sim$(h)_deaths" for h in horizons), ','))
        for day in 1:max_horizon
            cells = String[string(day)]
            for metric in ("detections",)
                push!(cells, csv_value(get(gt[metric], day, nothing)))
                for horizon in sort!(collect(keys(selected)))
                    value = day <= horizon ? simulations[horizon][metric][day] : nothing
                    push!(cells, csv_value(value))
                end
            end
            for metric in ("deaths",)
                push!(cells, csv_value(get(gt[metric], day, nothing)))
                for horizon in sort!(collect(keys(selected)))
                    value = day <= horizon ? simulations[horizon][metric][day] : nothing
                    push!(cells, csv_value(value))
                end
            end
            println(io, join(cells, ','))
        end
    end
end

function svg_line(points, color, width)
    isempty(points) && return ""
    coords = join((@sprintf("%.1f,%.1f", x, y) for (x, y) in points), ' ')
    "<polyline points=\"$coords\" fill=\"none\" stroke=\"$color\" stroke-width=\"$width\" stroke-linejoin=\"round\" stroke-linecap=\"round\"/>"
end

function horizon_colors(horizons)
    palette = ["#15936f", "#3478b9", "#d77b28", "#8b5cf6", "#4a8da8", "#b94e73"]
    Dict(horizon => palette[mod1(index, length(palette))]
         for (index, horizon) in enumerate(sort!(collect(horizons))))
end

function draw_comparison(svg_path, gt, selected, simulations, max_horizon, title, smoothing_days)
    horizons = sort!(collect(keys(selected)))
    width, height = 1500, 1120
    left, right, top, bottom = 100.0, 80.0, 130.0, 150.0
    plot_width = width - left - right
    gap = 80.0
    panel_height = (height - top - bottom - gap) / 2
    colors = horizon_colors(horizons)
    io = IOBuffer()
    println(io, """<svg xmlns="http://www.w3.org/2000/svg" width="$width" height="$height" viewBox="0 0 $width $height">""")
    println(io, """<rect width="100%" height="100%" fill="white"/>""")
    println(io, """<style>text{font-family:-apple-system,BlinkMacSystemFont,Arial,sans-serif;fill:#172b4d}.title{font-size:29px;font-weight:700}.sub{font-size:16px;fill:#52627a}.axis{font-size:14px}.legend{font-size:15px}</style>""")
    println(io, """<text x="100" y="48" class="title">Best $(title) runs vs ground truth</text>""")
    println(io, """<text x="100" y="78" class="sub">$(smoothing_days)-day trailing averages using the fit profile's observations</text>""")

    for (panel, (label, metric, tick)) in enumerate((("Detections", "detections", 500.0), ("Deaths", "deaths", 10.0)))
        y_top = top + (panel-1) * (panel_height+gap)
        y_bottom = y_top + panel_height
        arrays = Dict{String,AbstractVector}("GT" => [get(gt[metric], day, missing) for day in 1:max_horizon])
        for horizon in horizons
            arrays["Day $horizon"] = simulations[horizon][metric][1:horizon]
        end
        smoothed = Dict(name => [MTA._smooth_at(values, day, smoothing_days) for day in eachindex(values)]
                        for (name, values) in arrays)
        max_value = maximum(v for series in values(smoothed) for v in skipmissing(series))
        y_max = max(tick, ceil(max_value/tick)*tick)
        x(day) = left + (day-1)/max(max_horizon-1, 1) * plot_width
        y(value) = y_top + (y_max-value)/y_max * panel_height

        println(io, """<text x="$left" y="$(y_top-18)" class="axis" font-size="19" font-weight="700">Daily $(lowercase(label))</text>""")
        for value in 0:tick:y_max
            yy = y(value)
            println(io, """<line x1="$left" y1="$yy" x2="$(width-right)" y2="$yy" stroke="#e7ebf0"/>""")
            println(io, """<text x="$(left-12)" y="$(yy+5)" text-anchor="end" class="axis">$(@sprintf("%.0f", value))</text>""")
        end
        for day in unique(sort!([1; collect(15:15:max_horizon); max_horizon]))
            xx = x(day)
            println(io, """<line x1="$xx" y1="$y_top" x2="$xx" y2="$y_bottom" stroke="#f0f2f5"/>""")
            println(io, """<text x="$xx" y="$(y_bottom+23)" text-anchor="middle" class="axis">$day</text>""")
        end
        println(io, """<line x1="$left" y1="$y_bottom" x2="$(width-right)" y2="$y_bottom" stroke="#26364a"/>""")
        println(io, """<text x="$(left+plot_width/2)" y="$(y_bottom+48)" text-anchor="middle" class="axis">Day</text>""")

        gt_points = Tuple{Float64,Float64}[]
        for (day, value) in enumerate(smoothed["GT"])
            if ismissing(value)
                println(io, svg_line(gt_points, "#182b49", 3.4))
                empty!(gt_points)
            else
                push!(gt_points, (x(day), y(value)))
            end
        end
        println(io, svg_line(gt_points, "#182b49", 3.4))
        for horizon in horizons
            key = "Day $horizon"
            sim_points = [(x(day), y(value)) for (day, value) in enumerate(smoothed[key])]
            println(io, svg_line(sim_points, colors[horizon], 2.8))
            last_day = length(smoothed[key])
            println(io, """<circle cx="$(x(last_day))" cy="$(y(smoothed[key][end]))" r="4.2" fill="$(colors[horizon])" stroke="white" stroke-width="1.2"/>""")
        end
    end

    legend_y = height - 70
    legend_items = [("#182b49", "Ground truth")]
    append!(legend_items, [(colors[h], "Day $h best (obj $(@sprintf("%.3f", selected[h].objective)))") for h in horizons])
    columns = min(4, length(legend_items))
    for (index, (color, label)) in enumerate(legend_items)
        column = mod(index-1, columns)
        row = div(index-1, columns)
        legend_x = 100.0 + column*350
        item_y = legend_y + row*32
        println(io, """<line x1="$legend_x" y1="$(item_y-5)" x2="$(legend_x+33)" y2="$(item_y-5)" stroke="$color" stroke-width="3"/>""")
        println(io, """<text x="$(legend_x+42)" y="$item_y" class="legend">$label</text>""")
    end
    println(io, "</svg>")
    write(svg_path, String(take!(io)))
end

function svg_document(io, width, height)
    println(io, """<svg xmlns="http://www.w3.org/2000/svg" width="$width" height="$height" viewBox="0 0 $width $height">""")
    println(io, """<rect width="100%" height="100%" fill="white"/>""")
    println(io, """<style>text{font-family:-apple-system,BlinkMacSystemFont,Arial,sans-serif;fill:#172b4d}.title{font-size:28px;font-weight:700}.sub{font-size:15px;fill:#52627a}.axis{font-size:14px}.small{font-size:13px}.legend{font-size:14px}</style>""")
end

function write_score_evolution_csv(path, candidates_by_horizon)
    open(path, "w") do io
        println(io, "horizon,candidate_order,completed_at,data_score,temporal_penalty,objective_score,best_objective_so_far,run")
        for horizon in sort!(collect(keys(candidates_by_horizon)))
            results = sort(candidates_by_horizon[horizon]; by=result -> result.completed_at)
            best = Inf
            for (index, result) in enumerate(results)
                best = min(best, result.objective)
                stamp = Dates.format(Dates.unix2datetime(result.completed_at),
                                     dateformat"yyyy-mm-dd HH:MM:SS")
                println(io, join((horizon, index, stamp, result.data_score, result.penalty,
                                 result.objective, best, result.run), ','))
            end
        end
    end
end

function draw_score_evolution(path, candidates_by_horizon, displays, title)
    horizons = sort!(collect(keys(candidates_by_horizon)))
    width, height = max(1500, 230 * length(horizons)), 800
    left, right, top, bottom = 88.0, 36.0, 125.0, 112.0
    gap = 34.0
    panel_width = (width-left-right-gap*(length(horizons)-1))/length(horizons)
    panel_height = height-top-bottom
    all_results = reduce(vcat, values(candidates_by_horizon))
    y_min, y_max = objective_bounds(all_results)
    y(value) = top + (y_max-value)/(y_max-y_min)*panel_height
    colors = horizon_colors(horizons)
    io = IOBuffer()
    svg_document(io, width, height)
    println(io, """<text x="88" y="44" class="title">$(title): score evolution</text>""")
    println(io, """<text x="88" y="72" class="sub">Individual simulation scores with temporal regularization</text>""")

    for (index, horizon) in enumerate(horizons)
        results = sort(candidates_by_horizon[horizon]; by=result -> result.completed_at)
        x0 = left + (index-1)*(panel_width+gap)
        x1 = x0 + panel_width
        count = length(results)
        display = displays[horizon]
        tolerance = display.tolerance
        println(io, """<text x="$(x0+panel_width/2)" y="$(top-24)" text-anchor="middle" class="axis" font-weight="700">$(stage_label(display, horizon, count))</text>""")
        first_tick = ceil(y_min*10)/10
        for value in first_tick:0.1:y_max
            yy = y(value)
            println(io, """<line x1="$x0" y1="$yy" x2="$x1" y2="$yy" stroke="#e7ebf0"/>""")
            if index == 1
                println(io, """<text x="$(x0-10)" y="$(yy+5)" text-anchor="end" class="axis">$(@sprintf("%.1f", value))</text>""")
            end
        end
        if tolerance !== nothing && y_min <= tolerance <= y_max
            yy = y(tolerance)
            println(io, """<line x1="$x0" y1="$yy" x2="$x1" y2="$yy" stroke="#d1495b" stroke-width="1.8" stroke-dasharray="8,5"/>""")
        end

        best = Inf
        best_points = Tuple{Float64,Float64}[]
        for (order, result) in enumerate(results)
            xx = x0 + (order-1)/max(count-1, 1)*panel_width
            color = tolerance !== nothing && result.objective <= tolerance ? "#238b6b" : colors[horizon]
            println(io, """<circle cx="$xx" cy="$(y(result.data_score))" r="3.2" fill="$color" fill-opacity="0.58"/>""")
            println(io, """<circle cx="$xx" cy="$(y(result.objective))" r="1.7" fill="#242f4b" fill-opacity="0.55"/>""")
            best = min(best, result.objective)
            push!(best_points, (xx, y(best)))
        end
        println(io, svg_line(best_points, "#142f67", 2.8))
        winner = argmin(getproperty.(results, :objective))
        best_result = results[winner]
        bx = x0 + (winner-1)/max(count-1, 1)*panel_width
        by = y(best_result.objective)
        println(io, """<circle cx="$bx" cy="$by" r="5" fill="#142f67" stroke="white" stroke-width="1.5"/>""")
        println(io, """<text x="$(clamp(bx+8,x0+5,x1-85))" y="$(max(top+12,by-10))" class="small" font-weight="700">best $(@sprintf("%.3f", best_result.objective))</text>""")
        println(io, """<line x1="$x0" y1="$(top+panel_height)" x2="$x1" y2="$(top+panel_height)" stroke="#26364a"/>""")
        println(io, """<text x="$(x0+panel_width/2)" y="$(height-75)" text-anchor="middle" class="small">Candidate completion order</text>""")
    end
    println(io, """<text x="24" y="$(top+panel_height/2)" text-anchor="middle" class="axis" transform="rotate(-90 24 $(top+panel_height/2))">Score (lower is better)</text>""")
    println(io, """<circle cx="112" cy="$(height-28)" r="4" fill="#397bb6" fill-opacity="0.6"/><text x="123" y="$(height-23)" class="legend">data score</text>""")
    println(io, """<circle cx="240" cy="$(height-28)" r="2.5" fill="#242f4b"/><text x="250" y="$(height-23)" class="legend">objective (includes penalty)</text>""")
    println(io, """<line x1="490" y1="$(height-28)" x2="528" y2="$(height-28)" stroke="#142f67" stroke-width="3"/><text x="538" y="$(height-23)" class="legend">best-so-far</text>""")
    if any(d -> d.tolerance !== nothing, values(displays))
        println(io, """<line x1="680" y1="$(height-28)" x2="718" y2="$(height-28)" stroke="#d1495b" stroke-width="2" stroke-dasharray="8,5"/><text x="728" y="$(height-23)" class="legend">score threshold</text>""")
    end
    println(io, "</svg>")
    write(path, String(take!(io)))
end

function linear_quantile(sorted_values, probability)
    position = 1 + (length(sorted_values)-1)*probability
    low = floor(Int, position)
    high = min(low+1, length(sorted_values))
    sorted_values[low] + (sorted_values[high]-sorted_values[low])*(position-low)
end

function draw_fitness(path, candidates_by_horizon, displays, title)
    horizons = sort!(collect(keys(candidates_by_horizon)))
    width, height = max(1120, 95 * length(horizons) + 155), 720
    left, right, top, bottom = 100.0, 55.0, 112.0, 110.0
    plot_width, plot_height = width-left-right, height-top-bottom
    all_results = reduce(vcat, values(candidates_by_horizon))
    y_min, y_max = objective_bounds(all_results)
    y(value) = top + (y_max-value)/(y_max-y_min)*plot_height
    io = IOBuffer()
    svg_document(io, width, height)
    println(io, """<text x="75" y="42" class="title">$(title): candidate fitness by horizon</text>""")
    println(io, """<text x="75" y="69" class="sub">Optimizer objective distribution; whiskers=min–max, box=25th–75th percentile, center=median</text>""")
    for value in (ceil(y_min*10)/10):0.1:y_max
        yy = y(value)
        println(io, """<line x1="$left" y1="$yy" x2="$(width-right)" y2="$yy" stroke="#e7ebf0"/>""")
        println(io, """<text x="$(left-13)" y="$(yy+5)" text-anchor="end" class="axis">$(@sprintf("%.1f", value))</text>""")
    end
    colors = horizon_colors(horizons)
    slot = plot_width/length(horizons)
    box_width = min(70.0, slot*0.35)
    for (index, horizon) in enumerate(horizons)
        results = candidates_by_horizon[horizon]
        scores = sort(getproperty.(results, :objective))
        minimum_score, maximum_score = first(scores), last(scores)
        q1 = linear_quantile(scores, .25)
        median_score = median(scores)
        q3 = linear_quantile(scores, .75)
        x = left + (index-.5)*slot
        color = colors[horizon]
        display = displays[horizon]
        tolerance = display.tolerance
        if tolerance !== nothing && y_min <= tolerance <= y_max
            yy = y(tolerance)
            println(io, """<line x1="$(x-slot/2)" y1="$yy" x2="$(x+slot/2)" y2="$yy" stroke="#d1495b" stroke-width="2" stroke-dasharray="8,5"/>""")
        end
        println(io, """<line x1="$x" y1="$(y(maximum_score))" x2="$x" y2="$(y(minimum_score))" stroke="$color" stroke-width="2.5"/>""")
        for endpoint in (maximum_score, minimum_score)
            println(io, """<line x1="$(x-box_width/3)" y1="$(y(endpoint))" x2="$(x+box_width/3)" y2="$(y(endpoint))" stroke="$color" stroke-width="2.5"/>""")
        end
        println(io, """<rect x="$(x-box_width/2)" y="$(y(q3))" width="$box_width" height="$(max(1.0,y(q1)-y(q3)))" fill="$color" fill-opacity="0.24" stroke="$color" stroke-width="2"/>""")
        println(io, """<line x1="$(x-box_width/2)" y1="$(y(median_score))" x2="$(x+box_width/2)" y2="$(y(median_score))" stroke="$color" stroke-width="3"/>""")
        println(io, """<path d="M$x $(y(minimum_score)-7) L$(x+7) $(y(minimum_score)) L$x $(y(minimum_score)+7) L$(x-7) $(y(minimum_score)) Z" fill="#142f67"/>""")
        println(io, """<text x="$x" y="$(top+plot_height+29)" text-anchor="middle" class="axis" font-weight="700">Day $horizon</text>""")
        println(io, """<text x="$x" y="$(top+plot_height+51)" text-anchor="middle" class="small">$(display.status)</text>""")
        println(io, """<text x="$x" y="$(y(minimum_score)-14)" text-anchor="middle" class="small" font-weight="700">$(@sprintf("%.3f", minimum_score))</text>""")
    end
    println(io, """<line x1="$left" y1="$(top+plot_height)" x2="$(width-right)" y2="$(top+plot_height)" stroke="#26364a"/>""")
    println(io, """<text x="24" y="$(top+plot_height/2)" text-anchor="middle" class="axis" transform="rotate(-90 24 $(top+plot_height/2))">Objective score (lower is better)</text>""")
    println(io, """<path d="M130 $(height-35) L137 $(height-28) L130 $(height-21) L123 $(height-28) Z" fill="#142f67"/><text x="147" y="$(height-23)" class="legend">best candidate</text>""")
    if any(d -> d.tolerance !== nothing, values(displays))
        println(io, """<line x1="330" y1="$(height-28)" x2="368" y2="$(height-28)" stroke="#d1495b" stroke-width="2" stroke-dasharray="8,5"/><text x="378" y="$(height-23)" class="legend">score threshold</text>""")
    end
    println(io, "</svg>")
    write(path, String(take!(io)))
end

function main(args)
    options = parse_arguments(args)
    run_dir = options["run-dir"]
    gt_dir = options["gt-dir"]
    profile_path = options["profile"]
    horizons = options["horizons"]
    prefix = options["prefix"]
    title = options["title"]
    isdir(run_dir) || error("Run directory not found: $run_dir")
    profile = TOML.parsefile(profile_path)

    candidates_by_horizon = Dict(horizon => candidate_scores(run_dir, horizon, profile)
                                 for horizon in horizons)
    selected = Dict(horizon => best_run(candidates_by_horizon[horizon], horizon, stage_checkpoint(run_dir, horizon))
                    for horizon in horizons)
    simulations = Dict(horizon => read_simulation(selected[horizon].output, horizon) for horizon in horizons)
    max_horizon = maximum(horizons)
    gt = Dict(metric => read_ground_truth(profile, profile_path, gt_dir, metric)
              for metric in ("detections", "deaths"))
    smoothing_days = get(get(profile, "scoring", Dict{String,Any}()), "smoothing_days", 7)

    suffix = join(horizons, "_")
    csv_path = joinpath(run_dir, "$(prefix)_best_$(suffix)_vs_gt_daily.csv")
    svg_path = joinpath(run_dir, "$(prefix)_best_$(suffix)_vs_gt.svg")
    png_path = joinpath(run_dir, "$(prefix)_best_$(suffix)_vs_gt.png")
    evolution_csv = joinpath(run_dir, "$(prefix)_score_evolution.csv")
    evolution_svg = joinpath(run_dir, "$(prefix)_score_evolution.svg")
    evolution_png = joinpath(run_dir, "$(prefix)_score_evolution.png")
    fitness_svg = joinpath(run_dir, "$(prefix)_fitness_by_horizon.svg")
    fitness_png = joinpath(run_dir, "$(prefix)_fitness_by_horizon.png")
    write_comparison_csv(csv_path, gt, selected, simulations, max_horizon)
    draw_comparison(svg_path, gt, selected, simulations, max_horizon, title, smoothing_days)
    write_score_evolution_csv(evolution_csv, candidates_by_horizon)
    tolerance = get(get(profile, "search", Dict{String,Any}()), "score_tolerance", nothing)
    displays = Dict(h => stage_display(run_dir, h, tolerance) for h in horizons)
    draw_score_evolution(evolution_svg, candidates_by_horizon, displays, title)
    draw_fitness(fitness_svg, candidates_by_horizon, displays, title)

    renderer = Sys.which("rsvg-convert")
    if renderer === nothing
        @warn "rsvg-convert not found; SVGs were written but PNGs were not generated"
    else
        for (png, svg) in ((png_path, svg_path), (evolution_png, evolution_svg),
                           (fitness_png, fitness_svg))
            run(`$renderer -o $png $svg`)
        end
    end
    for horizon in horizons
        result = selected[horizon]
        println("Day $horizon: objective=$(round(result.objective; digits=6)) " *
                "data_score=$(round(result.data_score; digits=6)) " *
                "penalty=$(round(result.penalty; digits=6)) run=$(result.run)")
    end
    println("CSV: ", csv_path)
    println("SVG: ", svg_path)
    isfile(png_path) && println("PNG: ", png_path)
    println("Score evolution: ", isfile(evolution_png) ? evolution_png : evolution_svg)
    println("Fitness summary: ", isfile(fitness_png) ? fitness_png : fitness_svg)
end

main(ARGS)
