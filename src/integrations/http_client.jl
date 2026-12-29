using HTTP
using JSON3

const DEFAULT_INTEGRATION_CONNECT_TIMEOUT_SECONDS = 5
const DEFAULT_INTEGRATION_RESPONSE_MAX_BYTES = 1_048_576
const MAX_INTEGRATION_ERROR_BYTES = 512

function _validate_integration_url!(url::AbstractString)::String
    raw = strip(String(url))
    isempty(raw) && throw(ApiError("VALIDATION_ERROR", "Integration URL is required"; status = 400))
    occursin(r"[\x00-\x1f\x7f\s]", raw) && throw(ApiError("VALIDATION_ERROR", "Integration URL contains invalid characters"; status = 400))
    authority_match = match(r"^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]*)", raw)
    if authority_match !== nothing && occursin('@', authority_match.captures[1])
        throw(ApiError("VALIDATION_ERROR", "Integration URL must not include embedded credentials"; status = 400))
    end
    parsed = try
        HTTP.URIs.URI(raw)
    catch
        throw(ApiError("VALIDATION_ERROR", "Integration URL is malformed"; status = 400))
    end
    scheme = lowercase(parsed.scheme)
    (scheme == "http" || scheme == "https") || throw(ApiError("VALIDATION_ERROR", "Integration URL must use http or https"; status = 400))
    isempty(parsed.host) && throw(ApiError("VALIDATION_ERROR", "Integration URL must include a host"; status = 400))
    !isempty(parsed.userinfo) && throw(ApiError("VALIDATION_ERROR", "Integration URL must not include embedded credentials"; status = 400))
    return raw
end

function _bounded_response_body(body::Vector{UInt8}; max_bytes::Int = DEFAULT_INTEGRATION_RESPONSE_MAX_BYTES)::String
    if length(body) > max_bytes
        throw(ApiError("ADAPTER_FAILURE", "Integration response exceeded size limit"; status = 502))
    end
    return String(copy(body))
end

function _sanitize_integration_error(text::AbstractString; max_bytes::Int = MAX_INTEGRATION_ERROR_BYTES)::String
    cleaned = replace(String(text), r"[\r\n\t\x00-\x1f\x7f]+" => " ")
    cleaned = replace(cleaned, r"(?i)([a-z][a-z0-9+.-]*://)([^\s/?#\"',;}\])<>]+)@" => s"\1[REDACTED]@")
    cleaned = replace(cleaned, r"(?i)((?:bearer|basic)\s+)[A-Za-z0-9._~+/=-]+" => s"\1[REDACTED]")
    cleaned = replace(cleaned, r"(?i)((?:[\"']?(?:x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|client[_-]?secret|authorization|cookie|set-cookie|token|secret|password|passwd)[\"']?)\s*[:=]\s*)\"(?:[^\"\\]*+(?:\\.[^\"\\]*+)*+)\"" => s"\1\"[REDACTED]\"")
    cleaned = replace(cleaned, r"(?i)((?:[\"']?(?:x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|client[_-]?secret|authorization|cookie|set-cookie|token|secret|password|passwd)[\"']?)\s*[:=]\s*)'(?:[^'\\]*+(?:\\.[^'\\]*+)*+)'" => s"\1'[REDACTED]'")
    cleaned = replace(cleaned, r"(?i)((?:[\"']?(?:x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|client[_-]?secret|authorization|cookie|set-cookie|token|secret|password|passwd)[\"']?)\s*[:=]\s*[\"']?+)(?!\[REDACTED\]|(?:bearer|basic)\s+\[REDACTED\])([^\s,;}\]]+)" => s"\1[REDACTED]")
    cleaned = strip(cleaned)
    return _truncate_utf8_bytes(cleaned, max_bytes)
end

function _integration_headers(headers::AbstractDict)::Vector{Pair{String,String}}
    return Pair{String,String}[string(k) => string(v) for (k, v) in headers]
end

function integration_http_post(url::AbstractString, body::AbstractDict, headers::AbstractDict; timeout_seconds::Real = 10)
    safe_url = _validate_integration_url!(url)
    timeout = Float64(timeout_seconds)
    (!isfinite(timeout) || timeout <= 0) && throw(ApiError("VALIDATION_ERROR", "timeout_seconds must be positive"; status = 400))
    connect_timeout = min(Float64(DEFAULT_INTEGRATION_CONNECT_TIMEOUT_SECONDS), timeout)
    response = HTTP.post(
        safe_url,
        _integration_headers(headers);
        body = JSON3.write(body),
        readtimeout = timeout,
        connect_timeout = connect_timeout,
        redirect = false,
        status_exception = false,
    )
    return (status = Int(response.status), body = _bounded_response_body(response.body))
end

function integration_http_get(url::AbstractString, headers::AbstractDict; timeout_seconds::Real = 10)
    safe_url = _validate_integration_url!(url)
    timeout = Float64(timeout_seconds)
    (!isfinite(timeout) || timeout <= 0) && throw(ApiError("VALIDATION_ERROR", "timeout_seconds must be positive"; status = 400))
    connect_timeout = min(Float64(DEFAULT_INTEGRATION_CONNECT_TIMEOUT_SECONDS), timeout)
    response = HTTP.get(
        safe_url,
        _integration_headers(headers);
        readtimeout = timeout,
        connect_timeout = connect_timeout,
        redirect = false,
        status_exception = false,
    )
    return (status = Int(response.status), body = _bounded_response_body(response.body))
end

function _join_url(base::AbstractString, path::AbstractString)::String
    clean_base = rstrip(String(base), '/')
    clean_path = startswith(String(path), "/") ? String(path) : "/$(path)"
    return "$(clean_base)$(clean_path)"
end

function _enabled_url!(enabled::Bool, url::AbstractString, adapter::AbstractString)::String
    enabled || throw(ApiError("ADAPTER_DISABLED", "$(adapter) is disabled"; status = 409))
    isempty(strip(String(url))) && throw(ApiError("VALIDATION_ERROR", "$(adapter) URL is required when enabled"; status = 400))
    return _validate_integration_url!(url)
end

function _enabled_key!(enabled::Bool, key::AbstractString, adapter::AbstractString)::String
    enabled || throw(ApiError("ADAPTER_DISABLED", "$(adapter) is disabled"; status = 409))
    isempty(strip(String(key))) && throw(ApiError("VALIDATION_ERROR", "$(adapter) API key is required when enabled"; status = 400))
    return String(key)
end
