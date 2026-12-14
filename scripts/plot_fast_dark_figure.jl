using JLD2
using Printf
using Statistics

function parse_arguments(args)
    run_dir = joinpath(@__DIR__, "..", "runs", "saxony-temporal-fast")
    i = 1
    while i <= length(args)
        if args[i] == "--run-dir" && i < length(args)
            run_dir = args[i+1]
            i += 2
        else
            error("Usage: julia --project=. scripts/plot_fast_dark_figure.jl [--run-dir PATH]")
        end
    end
    abspath(run_dir)
end

function scenario_dark_figures(run_dir)
    results = NamedTuple[]
    skipped = String[]
    for name in sort!(readdir(run_dir))
        match_result = match(r"^day_(\d+)_seed_", name)
        match_result === nothing && continue
        isdir(joinpath(run_dir, name)) || continue
        output_path = joinpath(run_dir, name, "output_daily.jld2")
        if !isfile(output_path)
            push!(skipped, name)
            continue
        end
        try
            infections, detections = jldopen(output_path, "r") do file
                group = file["1"]
                sum(group["daily_infections"]), sum(group["daily_detections"])
            end
            if detections == 0
                push!(skipped, name)
                continue
            end
            push!(results, (
                run = name,
                horizon = parse(Int, match_result.captures[1]),
                infections = infections,
                detected_cases = detections,
                dark_figure = infections / detections,
            ))
        catch
            push!(skipped, name)
        end
    end
    sort!(results; by = x -> (x.horizon, x.run))
    results, skipped
end

function write_csv(path, results)
    open(path, "w") do io
        println(io, "run,horizon,total_infections,total_detected_cases,dark_figure_infections_per_detected_case")
        for row in results
            println(io, join((
                row.run,
                row.horizon,
                row.infections,
                row.detected_cases,
                @sprintf("%.8f", row.dark_figure),
            ), ','))
        end
    end
end

function draw_plot(path, results)
    width, height = 1120, 700
    left, right, top, bottom = 95, 35, 75, 85
    plot_width = width - left - right
    plot_height = height - top - bottom
    horizons = sort!(unique(row.horizon for row in results))
    min_value = minimum(row.dark_figure for row in results)
    max_value = maximum(row.dark_figure for row in results)
    y_min = floor(min_value * 2) / 2
    y_max = ceil(max_value * 2) / 2
    y_max == y_min && (y_max += 0.5)
    x_min = minimum(horizons) - 15
    x_max = maximum(horizons) + 15
    x(value) = left + (value - x_min) / (x_max - x_min) * plot_width
    y(value) = top + (y_max - value) / (y_max - y_min) * plot_height
    colors = ["#167d9a", "#5a8f29", "#e19a28", "#c45b4c", "#7357a6"]

    open(path, "w") do io
        println(io, """<svg xmlns="http://www.w3.org/2000/svg" width="$width" height="$height" viewBox="0 0 $width $height">""")
        println(io, """<rect width="100%" height="100%" fill="#ffffff"/>""")
        println(io, """<style>text{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;fill:#263238}.title{font-size:25px;font-weight:700}.subtitle{font-size:14px;fill:#5d6970}.axis{font-size:13px}.grid{stroke:#e5e9ec;stroke-width:1}.point{stroke:#fff;stroke-width:.35}</style>""")
        println(io, """<text x="$left" y="34" class="title">Overall dark figure by scenario run</text>""")
        println(io, """<text x="$left" y="57" class="subtitle">Total infections ÷ total detected cases (each dot is one completed scenario)</text>""")

        for tick in y_min:0.5:y_max
            py = y(tick)
            println(io, """<line x1="$left" y1="$py" x2="$(width-right)" y2="$py" class="grid"/>""")
            println(io, """<text x="$(left-12)" y="$(py+4)" class="axis" text-anchor="end">$(@sprintf("%.1f", tick))</text>""")
        end
        println(io, """<line x1="$left" y1="$top" x2="$left" y2="$(height-bottom)" stroke="#50616b"/>""")
        println(io, """<line x1="$left" y1="$(height-bottom)" x2="$(width-right)" y2="$(height-bottom)" stroke="#50616b"/>""")
        for horizon in horizons
            px = x(horizon)
            println(io, """<line x1="$px" y1="$top" x2="$px" y2="$(height-bottom)" stroke="#f0f2f3"/>""")
            println(io, """<text x="$px" y="$(height-bottom+25)" class="axis" text-anchor="middle">Day $horizon</text>""")
            n = count(row -> row.horizon == horizon, results)
            println(io, """<text x="$px" y="$(height-bottom+45)" class="subtitle" text-anchor="middle">n=$n</text>""")
        end
        println(io, """<text x="24" y="$(top+plot_height/2)" class="axis" text-anchor="middle" transform="rotate(-90 24 $(top+plot_height/2))">Infections per detected case</text>""")
        println(io, """<text x="$(left+plot_width/2)" y="$(height-15)" class="axis" text-anchor="middle">Scenario horizon</text>""")

        for (horizon_index, horizon) in enumerate(horizons)
            group = filter(row -> row.horizon == horizon, results)
            n = length(group)
            group_center = x(horizon)
            jitter_width = min(18.0, plot_width / (length(horizons) * 8))
            for (index, row) in enumerate(group)
                # Distribute points evenly within each horizon to keep dense runs visible.
                jitter = n == 1 ? 0.0 : ((index - 1) / (n - 1) - 0.5) * jitter_width
                px = group_center + jitter
                py = y(row.dark_figure)
                color = colors[mod1(horizon_index, length(colors))]
                println(io, """<circle cx="$(round(px; digits=2))" cy="$(round(py; digits=2))" r="3.1" fill="$color" fill-opacity=".62" class="point"><title>$(row.run): $(row.infections) infections / $(row.detected_cases) detected = $(@sprintf("%.4f", row.dark_figure))</title></circle>""")
            end
            median_value = median(getproperty.(group, :dark_figure))
            py = y(median_value)
            println(io, """<line x1="$(group_center-11)" y1="$py" x2="$(group_center+11)" y2="$py" stroke="#17252d" stroke-width="2.4"/>""")
        end
        println(io, """</svg>""")
    end
end

function main(args)
    run_dir = parse_arguments(args)
    isdir(run_dir) || error("Run directory not found: $run_dir")
    results, skipped = scenario_dark_figures(run_dir)
    isempty(results) && error("No readable scenario outputs found in $run_dir")

    csv_path = joinpath(run_dir, "fast_overall_dark_figure.csv")
    svg_path = joinpath(run_dir, "fast_overall_dark_figure.svg")
    png_path = joinpath(run_dir, "fast_overall_dark_figure.png")
    write_csv(csv_path, results)
    draw_plot(svg_path, results)

    renderer = Sys.which("rsvg-convert")
    if renderer === nothing
        @warn "rsvg-convert not found; SVG was written but PNG was not generated"
    else
        run(`$renderer -o $png_path $svg_path`)
    end

    println("Included scenario runs: ", length(results))
    println("Skipped incomplete or unreadable runs: ", length(skipped))
    println("CSV: ", csv_path)
    println("SVG: ", svg_path)
    isfile(png_path) && println("PNG: ", png_path)
    for horizon in sort!(unique(row.horizon for row in results))
        ratios = [row.dark_figure for row in results if row.horizon == horizon]
        println("Day $horizon: n=$(length(ratios)), median=$(round(median(ratios); digits=4))")
    end
end

main(ARGS)
