using Dates

struct RateLimitPolicy
    limit::Int
    window_seconds::Int
    name::String
end

struct RateLimitDecision
    allowed::Bool
    remaining::Int
    retry_after_seconds::Int
end

const DEFAULT_RATE_LIMITER_MAX_ENTRIES = 10_000
const DEFAULT_RATE_LIMITER_SWEEP_COOLDOWN_SECONDS = 5.0
const _UUID_PATH_SEGMENT_RE = r"/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?=/|$)"

mutable struct MemoryRateLimiter
    hits::Dict{Tuple{String,String},Vector{DateTime}}
    now::Function
    lock::ReentrantLock
    max_entries::Int
    max_window_seconds::Int
    last_evicted_at::Float64
    sweep_cooldown_seconds::Float64
end

const FIVE_PER_HOUR_ROUTES = Set{Tuple{String,String}}([
    ("POST", "/api/tenants/register"),
    ("POST", "/api/settings/api-key/rotate"),
])

const TWENTY_PER_MINUTE_ROUTES = Set{Tuple{String,String}}([
    ("POST", "/api/simulations"),
    ("POST", "/api/simulations/:id/cancel"),
    ("GET", "/api/recommendations/export.csv"),
    ("PATCH", "/api/settings/tenant"),
    ("POST", "/api/users"),
    ("PATCH", "/api/users/:id"),
    ("POST", "/api/integrations/test"),
])

const THIRTY_PER_MINUTE_ROUTES = Set{Tuple{String,String}}([
    ("POST", "/api/imports"),
    ("POST", "/api/policies"),
])

const SIXTY_PER_MINUTE_ROUTES = Set{Tuple{String,String}}([
    ("GET", "/api/users"),
    ("POST", "/api/recommendations/:id/approve"),
    ("POST", "/api/recommendations/:id/reject"),
    ("POST", "/api/notifications/:id/read"),
    ("GET", "/api/integrations/status"),
])

MemoryRateLimiter(
    now::Function = () -> Dates.now(UTC);
    max_entries::Int = DEFAULT_RATE_LIMITER_MAX_ENTRIES,
    max_window_seconds::Int = 3600,
    sweep_cooldown_seconds::Real = DEFAULT_RATE_LIMITER_SWEEP_COOLDOWN_SECONDS,
) = MemoryRateLimiter(
    Dict{Tuple{String,String},Vector{DateTime}}(),
    now,
    ReentrantLock(),
    max(1, max_entries),
    max(1, max_window_seconds),
    -Inf,
    let cooldown = Float64(sweep_cooldown_seconds)
        isfinite(cooldown) ? max(0.0, cooldown) : DEFAULT_RATE_LIMITER_SWEEP_COOLDOWN_SECONDS
    end,
)

function _window_start(current::DateTime, policy::RateLimitPolicy)::DateTime
    return current - Dates.Second(policy.window_seconds)
end

function _evict_stale_rate_limit_entries!(limiter::MemoryRateLimiter, current::DateTime)::Nothing
    stale_cutoff = current - Dates.Second(limiter.max_window_seconds)
    for (k, timestamps) in limiter.hits
        filter!(timestamp -> timestamp > stale_cutoff, timestamps)
        isempty(timestamps) && delete!(limiter.hits, k)
    end
    limiter.last_evicted_at = Dates.datetime2unix(current)
    return nothing
end

function check_rate_limit!(limiter::MemoryRateLimiter, identity::AbstractString, policy::RateLimitPolicy)::RateLimitDecision
    return lock(limiter.lock) do
        current = limiter.now()
        key = (String(identity), policy.name)
        if !haskey(limiter.hits, key) && length(limiter.hits) >= limiter.max_entries
            now_unix = Dates.datetime2unix(current)
            if now_unix - limiter.last_evicted_at >= limiter.sweep_cooldown_seconds
                _evict_stale_rate_limit_entries!(limiter, current)
            end
            if length(limiter.hits) >= limiter.max_entries
                retry_after = max(1, Int(ceil(limiter.sweep_cooldown_seconds)))
                return RateLimitDecision(false, 0, retry_after)
            end
        end
        hits = get!(limiter.hits, key, DateTime[])
        cutoff = _window_start(current, policy)
        filter!(timestamp -> timestamp > cutoff, hits)
        if length(hits) >= policy.limit
            retry_after = max(1, Int(ceil((hits[1] + Dates.Second(policy.window_seconds) - current).value / 1000)))
            return RateLimitDecision(false, 0, retry_after)
        end
        push!(hits, current)
        return RateLimitDecision(true, policy.limit - length(hits), 0)
    end
end

function default_rate_limit_policy(method::AbstractString, path::AbstractString)::RateLimitPolicy
    method_name = uppercase(String(method))
    path_name = replace(String(path), _UUID_PATH_SEGMENT_RE => "/:id")
    route = method_name * " " * path_name
    key = (method_name, path_name)

    if key in FIVE_PER_HOUR_ROUTES
        return RateLimitPolicy(5, 3600, route)
    elseif key in TWENTY_PER_MINUTE_ROUTES
        return RateLimitPolicy(20, 60, route)
    elseif key in THIRTY_PER_MINUTE_ROUTES
        return RateLimitPolicy(30, 60, route)
    elseif key in SIXTY_PER_MINUTE_ROUTES
        return RateLimitPolicy(60, 60, route)
    elseif method_name == "GET"
        return RateLimitPolicy(120, 60, route)
    elseif method_name in ("POST", "PUT", "PATCH")
        return RateLimitPolicy(60, 60, route)
    end
    return RateLimitPolicy(120, 60, route)
end
