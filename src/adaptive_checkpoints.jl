struct CountLimit
    relative::Float64
    floor::Float64
    function CountLimit(; relative::Real, floor::Real)
        isfinite(relative) && 0 < relative <= 1 ||
            throw(ArgumentError("count limit relative must be in (0, 1]"))
        isfinite(floor) && floor > 0 || throw(ArgumentError("count limit floor must be positive"))
        new(relative, floor)
    end
end

struct AdaptiveCheckpoints
    mode::Symbol
    anchors::Vector{Int}
    window_days::Int
    max_provisional_days::Int
    score_slack::Float64
    max_score_slack::Float64
    hard_multiplier::Float64
    minimum_coverage::Float64
    improvement_fraction::Float64
    relative_noise_cap::Float64
    limits::Dict{String,CountLimit}
    function AdaptiveCheckpoints(; mode::AbstractString, anchors::Vector{Int},
                                 limits::Dict{String,CountLimit}, window_days::Int=14,
                                 max_provisional_days::Int=30, score_slack::Real=0.03,
                                 max_score_slack::Real=0.08, hard_multiplier::Real=2,
                                 minimum_coverage::Real=0.90, improvement_fraction::Real=0.05,
                                 relative_noise_cap::Real=0.15)
        mode in ("shadow", "enforce", "autonomous") ||
            throw(ArgumentError("adaptive mode must be shadow, enforce or autonomous"))
        !isempty(anchors) && all(>(0), anchors) && issorted(anchors) && allunique(anchors) ||
            throw(ArgumentError("adaptive anchors must be positive and strictly increasing"))
        window_days > 0 && max_provisional_days > 0 ||
            throw(ArgumentError("adaptive window and provisional days must be positive"))
        isfinite(max_score_slack) && 0 <= score_slack <= max_score_slack ||
            throw(ArgumentError("expected 0 <= score_slack <= max_score_slack"))
        isfinite(hard_multiplier) && hard_multiplier > 1 ||
            throw(ArgumentError("hard_multiplier must exceed one"))
        0 < minimum_coverage <= 1 || throw(ArgumentError("minimum_coverage must be in (0, 1]"))
        0 < improvement_fraction < 1 || throw(ArgumentError("improvement_fraction must be in (0, 1)"))
        0 <= relative_noise_cap <= 1 || throw(ArgumentError("relative_noise_cap must be in [0, 1]"))
        !isempty(limits) || throw(ArgumentError("adaptive checkpoints need count limits"))
        new(Symbol(mode), copy(anchors), window_days, max_provisional_days, score_slack,
            max_score_slack, hard_multiplier, minimum_coverage, improvement_fraction, relative_noise_cap, copy(limits))
    end
end

function _checkpoint_policy_key(p::AdaptiveCheckpoints)
    settings = (; mode=p.mode, anchors=p.anchors, window_days=p.window_days,
        max_provisional_days=p.max_provisional_days, score_slack=p.score_slack,
        max_score_slack=p.max_score_slack, hard_multiplier=p.hard_multiplier,
        minimum_coverage=p.minimum_coverage,
        limits=Dict(name => (; relative=limit.relative, floor=limit.floor) for (name,limit) in p.limits))
    p.mode === :autonomous ? merge(settings, (; p.improvement_fraction, p.relative_noise_cap)) : settings
end
_checkpoint_policy_key(::Nothing) = nothing

const CountWindow = NamedTuple{(:kind, :first_day, :last_day),Tuple{Symbol,Int,Int}}
const WindowCounts = NamedTuple{(:observed, :simulated, :matched_days),Tuple{Float64,Float64,Int}}
const CheckpointCounts = Dict{String,Vector{WindowCounts}}

function _checkpoint_windows(policy::AdaptiveCheckpoints, horizon::Int)
    ends = [day for day in policy.anchors if day < horizon]
    push!(ends, horizon)
    windows = CountWindow[]
    first_day = 1
    for day in ends
        push!(windows, (; kind=:cumulative, first_day=1, last_day=day))
        first_day == 1 || push!(windows, (; kind=:phase, first_day, last_day=day))
        first_day = day + 1
    end
    # The shortest fit prefix is preflighted to have two complete review blocks.
    split = horizon - policy.window_days
    push!(windows, (; kind=:previous, first_day=split-policy.window_days+1, last_day=split))
    push!(windows, (; kind=:recent, first_day=split+1, last_day=horizon))
    windows
end

function _check_adaptive_observations(policy, horizons, targets)
    for target in targets, horizon in horizons, w in _checkpoint_windows(policy, horizon)
        haskey(policy.limits, target.name) || continue
        window_size = w.last_day - w.first_day + 1
        observed_end = min(length(target.observed), w.last_day)
        matched = observed_end < w.first_day ? 0 :
                  count(!ismissing, view(target.observed, w.first_day:observed_end))
        matched >= ceil(Int, policy.minimum_coverage * window_size) ||
            throw(ArgumentError("$(target.name) has $matched/$window_size observed days in " *
                                "the adaptive $(w.kind) window $(w.first_day):$(w.last_day)"))
    end
end

function _check_adaptive_options(policy, options)
    policy === nothing && return
    policy.mode !== :autonomous && options.score_tolerance === nothing &&
        throw(ArgumentError("shadow and enforce modes need search.score_tolerance"))
    all(in(options.horizons), policy.anchors) && last(policy.anchors) == last(options.horizons) ||
        throw(ArgumentError("adaptive anchors must be search horizons and include the final horizon"))
    first(options.horizons) >= 2 * policy.window_days ||
        throw(ArgumentError("the first horizon must cover both adaptive review windows"))
end

function _window_counts(observed, simulated, windows)
    [begin
        days = filter(d -> !ismissing(observed[d]), w.first_day:min(w.last_day, length(observed)))
        WindowCounts((sum(d -> Float64(observed[d]), days; init=0.0),
                      sum(d -> simulated[d], days; init=0.0), length(days)))
    end for w in windows]
end

function _count_assessment(w, counts, limit, policy)
    signed_errors = [c.simulated - c.observed for c in counts]
    observed = first(counts).observed
    matched_days = first(counts).matched_days
    allowance = max(limit.relative * observed, 2 * sqrt(observed),
                    limit.floor * sqrt(max(1, matched_days / policy.window_days)))
    (; w..., observed, matched_days, signed_errors, median_error=median(signed_errors),
       magnitude=median(abs.(signed_errors)), allowance, hard_limit=policy.hard_multiplier * allowance)
end

function _recent_bias(previous, recent)
    improving = 0
    worsening = 0
    for (before, now) in zip(previous.signed_errors, recent.signed_errors)
        prior = abs(before) / previous.allowance
        latest = abs(now) / recent.allowance
        if latest < prior && (sign(before) == sign(now) || latest <= 1)
            improving += 1
        elseif sign(before) == sign(now) && latest > 1 && latest >= prior
            worsening += 1
        end
    end
    majority = length(recent.signed_errors) ÷ 2 + 1
    (; improving=improving >= majority, worsening=worsening >= majority)
end

_robust_spread(scores) = 1.4826 * median(abs.(scores .- median(scores)))

"""Freeze a score limit from the incoming reference before comparing alternatives."""
function _reference_threshold(policy::AdaptiveCheckpoints, reference_score, replicate_scores, reference_assessment)
    scores = filter(isfinite, replicate_scores)
    noise = _robust_spread(scores) / sqrt(length(scores))
    allowance = min(policy.relative_noise_cap * reference_score, noise)
    require_improvement = reference_assessment.hard_breach || reference_assessment.worsening
    threshold = require_improvement ? reference_score * (1 - policy.improvement_fraction) :
                                      reference_score + allowance
    (; reference_score, threshold, noise, require_improvement, replicates=length(scores))
end

"""Assess one candidate using only matched windows from its successful seeds."""
function _assess_checkpoint(policy::AdaptiveCheckpoints, windows, evidence, scores,
                            score, nominal; allow_provisional::Bool=false)
    length(evidence) == length(scores) && !isempty(evidence) && all(isfinite, scores) ||
        throw(ArgumentError("checkpoint evidence must match the successful replicate scores"))
    dispersion = _robust_spread(scores)
    slack = policy.mode === :autonomous ? min(policy.relative_noise_cap * nominal, dispersion) :
                                         min(policy.max_score_slack, policy.score_slack + dispersion)
    provisional_limit = nominal + slack
    metrics = Dict{String,Any}()
    hard_breach = false
    cumulative_ok = true
    recent_ok = true
    recent_recovering = true
    worsening = false
    phase_errors = Float64[]
    for (name, limit) in policy.limits
        counts = [_count_assessment(w, [r[name][i] for r in evidence], limit, policy)
                  for (i,w) in enumerate(windows)]
        prefix_and_phases = view(counts, 1:length(counts)-2)
        previous, recent = counts[end-1:end]
        trend = _recent_bias(previous, recent)
        metrics[name] = (; windows=counts, recent_trend=trend)
        hard_breach |= recent.magnitude > recent.hard_limit ||
                       any(c -> c.magnitude > c.hard_limit, prefix_and_phases)
        cumulative_ok &= all(c -> c.magnitude <= c.allowance, prefix_and_phases)
        recent_ok &= recent.magnitude <= recent.allowance
        recent_recovering &= recent.magnitude <= recent.allowance || trend.improving
        worsening |= trend.worsening
        phases = [first(prefix_and_phases); filter(c -> c.kind === :phase, prefix_and_phases)]
        push!(phase_errors, mean(c -> c.magnitude / c.allowance, phases))
    end
    decision = if hard_breach || worsening
        :refit
    elseif cumulative_ok && recent_ok && score <= nominal
        :confirmed
    elseif allow_provisional && cumulative_ok && recent_recovering && score <= provisional_limit
        :provisional
    else
        :refit
    end
    (; decision, nominal, provisional_limit, allow_provisional, score, hard_breach,
       cumulative_ok, recent_ok, recent_recovering, worsening,
       phase_error=mean(phase_errors), metrics)
end

_checkpoint_policy(evaluator) = nothing
_reset_checkpoint_counts!(evaluator) = nothing

function _checkpoint_rank(assessment)
    priority = assessment.decision === :confirmed ? 0 : assessment.decision === :provisional ? 1 : 2
    # A bounded phase-error penalty breaks near ties without changing the score gate.
    (priority, assessment.score + 0.02 * min(assessment.phase_error, 5), assessment.score)
end
