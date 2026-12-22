const MODULATIONS = ("infection_modulation", "mild_detection_modulation", "tracing_modulation")
const AGE_FACTOR = "initial_conditions.hospitalization_multiplier_by_age"
const SCHOOL = "transmission_probabilities.school"
const CLASS = "transmission_probabilities.class"
const AGE_COUPLING = "transmission_probabilities.age_coupling_param"
const HOUSEHOLD = "transmission_probabilities.household"
const CURVE = "interval_values"
const BANDS = ("00_14", "15_34", "35_59", "60_79", "80_plus")

function prepare(control, historical, inputs; refine=false)
    base = deepcopy(control)
    initial = base["initial_conditions"]
    initial["death_multiplier"] == 1 || error("Expected a control with death multiplier 1")
    if refine
        initial["hospitalization_multiplier"] == 1 &&
            all(initial["hospitalization_multiplier_by_age"][a] == 1 for a in BANDS[4:5]) ||
            error("Expected unit global and senior hospitalization factors")
    else
        initial["hospitalization_multiplier"] = 1.0
        initial["hospitalization_multiplier_by_age"] = Dict(k => 1.0 for k in BANDS)
        for (path, expected) in ((SCHOOL, 0.23636107340262907), (CLASS, 0.13643928571428574),
                                 (AGE_COUPLING, 0.5244))
            isapprox(MTA._get_path(base, path), expected; atol=1e-10) ||
                error("Wrong control at $path. Supply candidate 46.")
        end
    end
    # Rebase paths only. Neither old absolute paths nor Git LFS pointers
    # from the fresh worktree should be used for simulation.
    function relocate!(node)
        if node isa AbstractDict
            for (key, v) in node
                if v isa String && (endswith(key, "_path") || key in ("order_data", "order_file", "immunity_events"))
                    node[key] = joinpath(inputs, basename(v))
                else
                    relocate!(v)
                end
            end
        elseif node isa AbstractVector
            foreach(relocate!, node)
        end
    end
    relocate!(base)
    for cfg in (base, historical), k in MODULATIONS
        p = cfg[k]["params"]
        p["interval_times"][1:8] == collect(30:30:240) || error("Expected 30-day intervals for $k")
        all(x -> isfinite(x) && 0 <= x <= 1, p[CURVE][1:8]) || error("Invalid curve for $k")
    end
    base
end

function hart_reference(control, screen, options)
    row(id) = only(c["params"] for c in screen["candidates"] if c["index"] == id)
    for (path, value) in row(options["control_index"])
        MTA._get_path(control, path) == value || error("Hart control mismatch at $path")
    end
    timing = row(options["timing_index"])
    history = deepcopy(control)
    for k in options["curves"], i in 1:8
        history[k]["params"][CURVE][i] = timing["$k.params.interval_values[$i]"]
    end
    history
end

function design(base, historical, profile)
    bounds = profile["bounds"]
    paths = sort(collect(keys(bounds)))
    allowed = [SCHOOL, CLASS, "transmission_probabilities.age_coupling_param",
        "transmission_probabilities.household", "mild_detection_prob", "mild_detection_delay",
        "contact_tracing.probability", "household_params.trace_prob",
        ["$AGE_FACTOR.$b" for b in BANDS[1:3]]...]
    paths == sort(allowed) || error("Unexpected static parameter list")
    all(length(b) == 2 && 0 <= b[1] < b[2] for b in values(bounds)) || error("Invalid bounds")
    bounds[CLASS][2] > bounds[SCHOOL][2] || error("Insufficient class range")
    reference = Dict(k => Float64.(historical[k]["params"][CURVE][1:8]) for k in MODULATIONS)
    params = vcat(paths, ["$k.params.interval_values[$i]" for k in MODULATIONS for i in 1:8])
    control = Dict(Symbol(k) => Float64(MTA._get_path(base, k)) for k in params)
    hart = get(profile["search"], "hart", nothing)
    if !isnothing(hart)
        all(control[Symbol(k)] > 0 for k in (SCHOOL, CLASS, AGE_COUPLING)) ||
            error("Expected positive control values for school, class and age coupling")
        lo, hi = bounds[AGE_COUPLING]
        lo <= control[Symbol(AGE_COUPLING)] < hi || error("No room to increase age coupling")
    end
    curves = isnothing(hart) ? MODULATIONS : Tuple(hart["curves"])
    ends = isnothing(hart) ? [4,6,8] : hart["block_ends"]
    !isempty(curves) && allunique(curves) && all(k in MODULATIONS for k in curves) ||
        error("Invalid timing curves")
    !isempty(ends) && 0 < first(ends) && last(ends) == 8 && issorted(ends) &&
        allunique(ends) && all(x isa Integer for x in ends) || error("Invalid timing blocks")
    (; bounds, paths, reference, control, hart, curves, ends,
       dim=length(paths)+(1+length(ends))*length(curves),
       options=profile["search"])
end

# The indices refer to 30-day bins. Only configured curves change.
function decode(d, point)
    params = copy(d.control)
    for (i,k) in enumerate(d.paths)
        lo, hi = d.bounds[k]
        params[Symbol(k)] = lo + point[i]*(hi-lo)
    end
    for (j,k) in enumerate(d.curves)
        offset = length(d.paths) + (j-1)*(1+length(d.ends))
        alpha = point[offset+1]
        previous = 0.0
        for i in 1:8
            key = Symbol("$k.params.interval_values[$i]")
            block = 1 + searchsortedfirst(d.ends, i)
            delta = d.options["timing_offset"]*(2*point[offset+block] - 1)
            proposal = (1-alpha)*d.control[key] + alpha*d.reference[k][i] + delta
            value = clamp(proposal, k == "infection_modulation" ? 0.10 : 0.0, 1.0)
            i == 1 || (value = clamp(value, previous-0.25, previous+0.25))
            params[key] = previous = value
        end
    end
    params
end

function hart_anchors(d)
    o = d.hart
    result = [(point=Float64[], params=copy(d.control))]
    pilot = copy(d.control)
    function addpilot(offsets=nothing)
        point = map(d.paths) do key
            lo, hi = d.bounds[key]
            x = pilot[Symbol(key)]
            lo <= x <= hi || error("Hart pilot outside bounds at $key")
            (x-lo)/(hi-lo)
        end
        pilot[Symbol(CLASS)] > pilot[Symbol(SCHOOL)] || error("Expected class > school")
        params = copy(pilot)
        for curve in d.curves
            push!(point, 0.0)
            if curve == "infection_modulation" && !isnothing(offsets)
                append!(point, 0.5 .+ offsets ./ (2*d.options["timing_offset"]))
                for i in 1:8
                    params[Symbol("$curve.params.interval_values[$i]")] += offsets[searchsortedfirst(d.ends,i)]
                end
            else
                append!(point, fill(0.5, length(d.ends)))
            end
        end
        all(isapprox(params[k], v; atol=1e-12) for (k,v) in decode(d, point)) ||
            error("Pilot timing would be clipped by the search constraints")
        push!(result, (; point, params))
    end
    pilot[Symbol(HOUSEHOLD)] = o["household"]
    addpilot()
    pilot[:mild_detection_prob] *= o["detection_scale"]
    addpilot()
    pilot[Symbol(SCHOOL)] = o["school"]
    pilot[Symbol(CLASS)] = o["class"]
    for scale in o["age_scales"]
        pilot[Symbol(AGE_COUPLING)] = d.control[Symbol(AGE_COUPLING)] * scale
        addpilot()
    end
    if haskey(o, "temporal_pair")
        pair = o["temporal_pair"]
        pilot[Symbol(AGE_COUPLING)] = d.control[Symbol(AGE_COUPLING)] * pair["age_scale"]
        pilot[:mild_detection_prob] = d.control[:mild_detection_prob] * pair["detection_scale"]
        addpilot(pair["infection_offsets"])
        for key in (SCHOOL, CLASS)
            pilot[Symbol(key)] = first(d.bounds[key])
        end
        addpilot(pair["infection_offsets"])
    end
    length(result) <= d.options["initial"] || error("Too many Hart pilots")
    allunique([row.params for row in result]) || error("Duplicate Hart pilots")
    result
end

function anchors(d)
    isnothing(d.hart) || return hart_anchors(d)
    pilot = copy(d.control)
    pilot[Symbol(SCHOOL)] = 0.05
    pilot[Symbol(CLASS)] = 0.10
    pilot[Symbol("transmission_probabilities.age_coupling_param")] = 0.55062
    for b in BANDS[1:3]
        pilot[Symbol("$AGE_FACTOR.$b")] = 0.64
    end
    static = map(d.paths) do k
        lo, hi = d.bounds[k]
        (pilot[Symbol(k)] - lo)/(hi-lo)
    end
    all(x -> 0 <= x <= 1, static) || error("Pilot outside configured bounds")
    result = [(point=Float64[], params=copy(d.control))]
    for n in (0, 1, 3)
        point = copy(static)
        params = copy(pilot)
        for (j,k) in enumerate(MODULATIONS)
            append!(point, [Float64(j <= n), 0.5, 0.5, 0.5])
            j <= n || continue
            for i in 1:8
                params[Symbol("$k.params.interval_values[$i]")] = d.reference[k][i]
            end
        end
        push!(result, (; point, params))
    end
    allunique([row.params for row in result]) || error("Supply distinct historical timing curves")
    result
end

# Draw a small positive correction only when both kernels decrease. Preserve
# an in-band GP proposal. Write back the actual normalized coordinate so that
# training and subsequent perturbations see the configuration that was run.
function couple_age!(rng, d, point, params)
    drop = minimum(1 - params[Symbol(k)] / d.control[Symbol(k)] for k in (SCHOOL, CLASS))
    drop > 0 || return
    key = Symbol(AGE_COUPLING)
    base = d.control[key]
    lo, hi = d.bounds[AGE_COUPLING]
    upper = min(hi, max(nextfloat(base), base * (1 + drop*d.hart["coupled_age_max_increase"])))
    if !(base < params[key] <= upper)
        params[key] = max(nextfloat(base), base + rand(rng)*(upper-base))
        point[findfirst(==(AGE_COUPLING),d.paths)] = (params[key]-lo)/(hi-lo)
    end
end

function proposals(d, round, archive)
    rng = MersenneTwister(d.options["design_seed"] + round)
    seen = Set(row.params for row in archive)
    function sample(generator)
        for _ in 1:1000
            point = generator()
            params = decode(d, point)
            params[Symbol(CLASS)] > params[Symbol(SCHOOL)] || continue
            isnothing(d.hart) || couple_age!(rng, d, point, params)
            params in seen && continue
            push!(seen, params)
            return (; point, params)
        end
        error("Unable to propose a distinct configuration")
    end
    wide() = sample(() -> rand(rng, d.dim))
    if round == 1
        initial = anchors(d)
        union!(seen, [r.params for r in initial])
        return vcat(initial, [wide() for _ in 1:(d.options["initial"] - length(initial))])
    end

    # Control is outside the proposed box. It remains in the comparison,
    # never in the GP training set or in the perturbation pool.
    previous = sort(archive[2:end]; by=r -> r.stats["objective"])
    leaders = first(previous, 8)
    radius = max(0.055, 0.15 * 0.8^(round-2))
    nearby() = sample(() -> clamp.(rand(rng, leaders).point .+ radius .* randn(rng, d.dim), 0, 1))
    n = d.options["explore"]
    pool = [nearby() for _ in 1:256]
    features(rows) = [r.point ./ sqrt(d.dim) for r in rows]
    selected = MTA._bayesian_batch(features(previous), [r.stats["objective"] for r in previous],
                                   features(pool), d.options["batch"] - n)
    length(selected) == d.options["batch"] - n || error("Incomplete Bayesian batch")
    vcat(pool[selected], [wide() for _ in 1:n])
end
