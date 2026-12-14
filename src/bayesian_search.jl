function _validate_search_optimizer(optimizer, bayesian_batch_size)
    optimizer === nothing || optimizer in (:heuristic, :bayesian) ||
        throw(ArgumentError("optimizer must be :heuristic or :bayesian"))
    bayesian_batch_size === nothing || (bayesian_batch_size isa Int && bayesian_batch_size > 0) ||
        throw(ArgumentError("bayesian_batch_size must be a positive integer"))
end

function _bayesian_kernel(a, b)
    distance = sqrt(5) * norm(a - b) / 0.35
    (1 + distance + distance^2 / 3) * exp(-distance)
end

# After each selection, condition the remaining uncertainty on a fantasy
# observation equal to the selected point's predicted mean.
function _bayesian_batch(points, losses, pool, count)
    count = min(count, length(pool))
    count == 0 && return Int[]
    valid = findall(isfinite, losses)
    length(valid) >= 2 || return collect(1:count)
    x = points[valid]
    y = losses[valid]
    nugget = 0.01
    train_cov = Symmetric([_bayesian_kernel(a, b) for a in x, b in x] + nugget * I)
    factor = cholesky(train_cov)
    projected = factor.L \ [_bayesian_kernel(a, b) for a in x, b in pool]
    standardized = (y .- mean(y)) / max(std(y), eps(Float64))
    prediction = projected' * (factor.L \ standardized)
    uncertainty = [_bayesian_kernel(a, b) for a in pool, b in pool] - projected' * projected

    selected = Int[]
    while length(selected) < count
        acquisition = prediction - 2 * sqrt.(max.(diag(uncertainty), 0))
        index = argmin(acquisition)
        isfinite(acquisition[index]) || break
        push!(selected, index)
        cross = uncertainty[:, index]
        uncertainty -= (cross * cross') / (max(uncertainty[index, index], 0) + nugget)
        prediction[findall(==(pool[index]), pool)] .= Inf
    end
    selected
end

function _bayesian_encoder(parameters, active, temporal, horizon)
    past_names = Set(_temporal_name(t, i) for t in temporal for i in 1:(_temporal_index(t, horizon) - 1))
    setdiff!(past_names, (p.name for p in active))
    past = [p for p in parameters if p.name in past_names]
    # Keep a long frozen history from dominating distances between active coordinates.
    history_weight = sqrt(length(active) / max(length(active), length(past)))
    values -> vcat([_unit(p, values[p.name]) for p in active],
                   [history_weight * _unit(p, values[p.name]) for p in past])
end

function _bayesian_proposal_batch(archive, encode, propose_random, propose_local, rng, count, survivor_count)
    features = [encode(candidate.values) for candidate in archive]
    losses = getfield.(archive, :score)
    pool_size = max(192, 2 * count)
    proposals = [propose_random() for _ in 1:pool_size]
    eligible = sort(filter(c -> isfinite(c.score), archive); by=c -> c.score)
    anchors = first(eligible, min(survivor_count, length(eligible)))
    if !isempty(anchors)
        append!(proposals, (propose_local(rand(rng, anchors).values) for _ in 1:pool_size))
    end

    seen = Set(features)
    unevaluated = Dict{Symbol,Float64}[]
    pool = Vector{Float64}[]
    for proposal in proposals
        encoded = encode(proposal)
        encoded in seen && continue
        push!(seen, encoded)
        push!(unevaluated, proposal)
        push!(pool, encoded)
    end
    unevaluated[_bayesian_batch(features, losses, pool, count)]
end

function _run_bayesian_round!(archive, evaluate, encode, propose_random, propose_local, rng, parents;
                              budget, random_count, batch_size, survivor_count, tolerance,
                              stop_when=c -> tolerance !== nothing && c.score <= tolerance)
    candidates = Candidate[]
    if isempty(archive)
        warmup = min(random_count, max(2, min(batch_size, random_count ÷ 2)))
        initial = unique(encode, vcat(parents, [propose_random() for _ in 1:warmup]))
        append!(candidates, evaluate(initial))
        append!(archive, candidates)
    end
    while length(candidates) < budget
        any(stop_when, archive) && break
        count = min(batch_size, budget - length(candidates))
        proposals = _bayesian_proposal_batch(archive, encode, propose_random, propose_local,
                                              rng, count, survivor_count)
        isempty(proposals) && break
        batch = evaluate(proposals)
        append!(candidates, batch)
        append!(archive, batch)
    end
    candidates
end
