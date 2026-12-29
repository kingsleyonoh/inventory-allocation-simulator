using Test
using Dates
using UUIDs
using JSON3
using DuckDB
using InventoryAllocationSimulator

function _s5_minimal_config(; app_env = "test", public_base_url = "http://127.0.0.1:8000", extra...)
    env = Dict{String,String}(
        "APP_ENV" => app_env,
        "PUBLIC_BASE_URL" => public_base_url,
        "DATABASE_URL" => "postgres://placeholder",
        "REDIS_URL" => "redis://localhost:6379/0",
        "DUCKDB_PATH" => joinpath(mktempdir(), "s5.duckdb"),
        "SESSION_SECRET" => "s5-session-secret-placeholder",
        "METRICS_TOKEN" => "s5-metrics-token-placeholder",
    )
    for (k, v) in extra
        env[string(k)] = string(v)
    end
    return load_config(env)
end

@testset "10WH defaults and secret hygiene contracts" begin
    cfg = _s5_minimal_config()
    @test cfg.integrations.notification_hub_enabled == false
    @test cfg.integrations.workflow_engine_enabled == false
    @test cfg.integrations.delivery_gateway_enabled == false
    @test cfg.observability.posthog_enabled == false

    root = project_root()
    for fname in (".gitignore", ".dockerignore")
        content = read(joinpath(root, fname), String)
        @test occursin(".env", content)
        @test occursin(".env.*", content)
        @test occursin("**/credentials.json", content)
        @test occursin("**/*.key", content)
        @test occursin("**/*.pem", content)
    end
end

@testset "10WH HTTP client, integration, and outbox hardening" begin
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("file:///etc/passwd")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("ftp://example.test/api")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("https://user:pass@example.test/api")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("https://@example.test/api")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("https://example.test/\r\nX-Injected: 1")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("https://example.test/a\x01b")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("https://example.test/a\x7fb")
    @test_throws ApiError InventoryAllocationSimulator._validate_integration_url!("https://")
    @test InventoryAllocationSimulator._validate_integration_url!("https://notify.example.test/api") == "https://notify.example.test/api"
    @test InventoryAllocationSimulator._validate_integration_url!("https://example.test/@profile?email=a@b.test") == "https://example.test/@profile?email=a@b.test"

    @test_throws ApiError InventoryAllocationSimulator._bounded_response_body(zeros(UInt8, InventoryAllocationSimulator.DEFAULT_INTEGRATION_RESPONSE_MAX_BYTES + 1))

    sanitized = InventoryAllocationSimulator._sanitize_integration_error("failed\r\nAuthorization: Bearer supersecret123 api_key=abc999 " * repeat("x", 800))
    @test !occursin("\r", sanitized)
    @test !occursin("\n", sanitized)
    @test !occursin("supersecret123", sanitized)
    @test !occursin("abc999", sanitized)
    @test sizeof(sanitized) <= InventoryAllocationSimulator.MAX_INTEGRATION_ERROR_BYTES

    sanitized_json = InventoryAllocationSimulator._sanitize_integration_error("""{"api_key": "fake_alpha_123", "password": "pw value spaces", "token": "tok_beta_456", "authorization": "Bearer hdr_gamma_789", "ok": "keep"}""")
    @test !occursin("fake_alpha_123", sanitized_json)
    @test !occursin("pw value spaces", sanitized_json)
    @test !occursin("tok_beta_456", sanitized_json)
    @test !occursin("hdr_gamma_789", sanitized_json)
    @test occursin("keep", sanitized_json)

    sanitized_sq = InventoryAllocationSimulator._sanitize_integration_error("{'api_key': 'sq_alpha_11', 'token': 'sq_beta_22'} Authorization: Basic dXNlcjpwYXNz")
    @test !occursin("sq_alpha_11", sanitized_sq)
    @test !occursin("sq_beta_22", sanitized_sq)
    @test !occursin("dXNlcjpwYXNz", sanitized_sq)
    @test occursin("Basic [REDACTED]", sanitized_sq)

    sanitized_url = InventoryAllocationSimulator._sanitize_integration_error("connect https://user:p@ssword@host.example/path and https://:pwonly@db.example/app ok=https://host.example/api?email=alice@example.test")
    @test !occursin("p@ssword", sanitized_url)
    @test !occursin("ssword", sanitized_url)
    @test !occursin("pwonly", sanitized_url)
    @test occursin("https://[REDACTED]@host.example/path", sanitized_url)
    @test occursin("https://[REDACTED]@db.example/app", sanitized_url)
    @test occursin("email=alice@example.test", sanitized_url)

    # URL userinfo redaction must not cross JSON/delimiter boundaries
    json_with_email = """{"url":"https://h1","email":"alice@example.com"}"""
    @test InventoryAllocationSimulator._sanitize_integration_error(json_with_email) == json_with_email
    @test InventoryAllocationSimulator._sanitize_integration_error("""{"url":"https://user:p@ss@host","email":"alice@example.com"}""") == """{"url":"https://[REDACTED]@host","email":"alice@example.com"}"""
    @test InventoryAllocationSimulator._sanitize_integration_error("https://u:p@h1?email=a@b.com") == "https://[REDACTED]@h1?email=a@b.com"

    # Quoted-key fallback redacts unclosed string and numeric JSON values and preserves redacted markers
    @test InventoryAllocationSimulator._sanitize_integration_error("""{"api_key": "sk_live_unclosed""") == """{"api_key": "[REDACTED]"""
    @test InventoryAllocationSimulator._sanitize_integration_error("""{"password": 987654}""") == """{"password": [REDACTED]}"""
    @test InventoryAllocationSimulator._sanitize_integration_error("""{"api_key": "[REDACTED]"}""") == """{"api_key": "[REDACTED]"}"""
    @test InventoryAllocationSimulator._sanitize_integration_error("{'api_key': '[REDACTED]'}") == "{'api_key': '[REDACTED]'}"
    @test InventoryAllocationSimulator._sanitize_integration_error("""{"api_key": [REDACTED]}""") == """{"api_key": [REDACTED]}"""
    @test InventoryAllocationSimulator._sanitize_integration_error("Authorization: Bearer [REDACTED]") == "Authorization: Bearer [REDACTED]"
    @test InventoryAllocationSimulator._sanitize_integration_error("Authorization: Basic [REDACTED]") == "Authorization: Basic [REDACTED]"

    # ReDoS guard: backslash flood finishes quickly without catastrophic backtracking
    flood_input = "password=\"" * repeat("\\", 20_000)
    flood_elapsed = @elapsed flood_out = InventoryAllocationSimulator._sanitize_integration_error(flood_input)
    @test flood_elapsed < 0.5
    @test !occursin(repeat("\\", 500), flood_out)
    @test startswith(flood_out, "password=\"[REDACTED]")

    # Verify HTTP client uses redirect=false, connect_timeout, status_exception=false
    http_client_src = read(joinpath(project_root(), "src", "integrations", "http_client.jl"), String)
    @test occursin("redirect = false", http_client_src)
    @test occursin("connect_timeout = connect_timeout", http_client_src)
    @test occursin("status_exception = false", http_client_src)

    # Delivery gateway must not leak raw upstream body on 502 and must reject malformed JSON / negative max_age
    delivery_cfg = _s5_minimal_config(; DELIVERY_GATEWAY_ENABLED = "true", DELIVERY_GATEWAY_URL = "https://delivery.example.test", DELIVERY_GATEWAY_API_KEY = "placeholder-key")
    err_502 = try
        delivery_eta_freshness(delivery_cfg, "ref-1"; http_get = (url, headers; timeout_seconds = 10) -> (status = 502, body = "internal-stack-trace-secret"))
        nothing
    catch e
        e
    end
    @test err_502 isa ApiError
    @test err_502.status == 502
    @test isempty(err_502.details)
    @test !occursin("internal-stack-trace-secret", err_502.message)

    @test_throws ApiError delivery_eta_freshness(delivery_cfg, "ref-1"; http_get = (url, headers; timeout_seconds = 10) -> (status = 200, body = "{not-json"))
    @test_throws ApiError delivery_eta_freshness(delivery_cfg, "ref-1"; http_get = (url, headers; timeout_seconds = 10) -> (status = 200, body = "[]"))
    @test_throws ApiError delivery_eta_freshness_from_redis_fixture(Dict("eta_at" => "2026-05-07T13:30:00", "observed_at" => "2026-05-07T12:00:00"); now = DateTime(2026, 5, 7, 12), max_age_minutes = -1)

    # Workflow engine blocks path traversal, dot-segment IDs, and control chars/newlines in workflow_id
    for bad_wf_id in ("../../admin", ".", "..", "foo..bar", ".leading", "-leading", repeat("a", 129), "wf\t1")
        wf_bad_cfg = _s5_minimal_config(; WORKFLOW_ENGINE_ENABLED = "true", WORKFLOW_ENGINE_URL = "https://workflows.example.test", WORKFLOW_ENGINE_API_KEY = "placeholder-key", WORKFLOW_ALLOCATION_APPROVAL_WORKFLOW_ID = bad_wf_id)
        @test_throws ApiError dispatch_workflow_engine!(wf_bad_cfg, Dict(:payload => Dict("payload" => Dict{String,Any}())); http_post = (url, body, headers; timeout_seconds = 10) -> (status = 200, body = "ok"))
    end
    # Test raw unstripped trailing/leading newlines directly on AppConfig (since load_config's _env_get calls strip)
    base_wf_cfg = _s5_minimal_config(; WORKFLOW_ENGINE_ENABLED = "true", WORKFLOW_ENGINE_URL = "https://workflows.example.test", WORKFLOW_ENGINE_API_KEY = "placeholder-key", WORKFLOW_ALLOCATION_APPROVAL_WORKFLOW_ID = "wf-1")
    for raw_bad_wf_id in ("wf-1\n", "wf-1\r\n", "\nwf-1")
        bi = base_wf_cfg.integrations
        raw_int = InventoryAllocationSimulator.IntegrationConfig(
            bi.notification_hub_enabled, bi.notification_hub_url, bi.notification_hub_api_key,
            bi.workflow_engine_enabled, bi.workflow_engine_url, bi.workflow_engine_api_key, raw_bad_wf_id,
            bi.delivery_gateway_enabled, bi.delivery_gateway_url, bi.delivery_gateway_api_key, bi.delivery_redis_url,
        )
        raw_wf_cfg = InventoryAllocationSimulator.AppConfig(base_wf_cfg.app, base_wf_cfg.database, base_wf_cfg.tenant, base_wf_cfg.imports, base_wf_cfg.simulation, raw_int, base_wf_cfg.observability)
        @test_throws ApiError dispatch_workflow_engine!(raw_wf_cfg, Dict(:payload => Dict("payload" => Dict{String,Any}())); http_post = (url, body, headers; timeout_seconds = 10) -> (status = 200, body = "ok"))
    end
    wf_ok_cfg = _s5_minimal_config(; WORKFLOW_ENGINE_ENABLED = "true", WORKFLOW_ENGINE_URL = "https://workflows.example.test", WORKFLOW_ENGINE_API_KEY = "placeholder-key", WORKFLOW_ALLOCATION_APPROVAL_WORKFLOW_ID = "wf_approval-1.0")
    wf_ok = dispatch_workflow_engine!(wf_ok_cfg, Dict(:payload => Dict("payload" => Dict{String,Any}())); http_post = (url, body, headers; timeout_seconds = 10) -> (status = 200, body = "ok"))
    @test wf_ok.status == 200

    # Delivery gateway rejects dot-segment / traversal / control-char / >128-char transfer references
    for bad_ref in ("", ".", "..", "foo..bar", "../admin", ".hidden", "ref-1\n", "ref-1\r\n", "ref\t1", repeat("a", 129))
        @test_throws ApiError delivery_eta_freshness(delivery_cfg, bad_ref; http_get = (url, headers; timeout_seconds = 10) -> (status = 200, body = "{}"))
    end

    # Status probe avoids N+1 HTTP calls across multiple tenants and handles zero tenants
    probe_cfg = _s5_minimal_config(; WORKFLOW_ENGINE_ENABLED = "true", WORKFLOW_ENGINE_URL = "https://workflows.example.test", WORKFLOW_ENGINE_API_KEY = "placeholder-key", DELIVERY_GATEWAY_ENABLED = "true", DELIVERY_GATEWAY_URL = "https://delivery.example.test", DELIVERY_GATEWAY_API_KEY = "placeholder-key")
    t1 = uuid4()
    t2 = uuid4()
    t3 = uuid4()
    empty_store = MemoryTenantAdminStore(NamedTuple[], NamedTuple[])
    empty_probe = run_integration_status_probe!(empty_store, probe_cfg; http_get = (url, headers; timeout_seconds = 5) -> error("must not probe with zero tenants"))
    @test empty_probe.tenants_checked == 0
    @test empty_probe.failed_count == 0

    multi_store = MemoryTenantAdminStore(
        [(id = t1, name = "T1", display_name = "T1", active = true), (id = t2, name = "T2", display_name = "T2", active = true), (id = t3, name = "T3", display_name = "T3", active = true)],
        NamedTuple[],
    )
    http_calls = Ref(0)
    multi_probe = run_integration_status_probe!(multi_store, probe_cfg; now = DateTime(2026, 5, 7, 12), http_get = (url, headers; timeout_seconds = 5) -> begin
        http_calls[] += 1
        (status = 503, body = "down")
    end)
    @test multi_probe.tenants_checked == 3
    @test http_calls[] == 2 # once per enabled HTTP adapter, NOT 2 * 3 = 6

    # Integration test endpoint probes only the requested adapter
    single_calls = String[]
    single = InventoryAllocationSimulator._integration_test_payload(probe_cfg, "workflow_engine"; http_get = (url, headers; timeout_seconds = 5) -> begin
        push!(single_calls, url)
        (status = 200, body = "ok")
    end)
    @test single.status == "healthy"
    @test length(single_calls) == 1
    @test occursin("workflows.example.test", only(single_calls))

    # Outbox clamps huge limit and sanitizes failure error body
    @test InventoryAllocationSimulator._clamped_outbox_limit(1_000_000) == InventoryAllocationSimulator.OUTBOX_MAX_BATCH_LIMIT
    @test InventoryAllocationSimulator._clamped_outbox_limit(0) == 1
    outbox_row = Dict{Symbol,Any}(:attempts => 0, :last_error => nothing, :updated_at => DateTime(2026, 5, 7), :status => "sending", :next_attempt_at => DateTime(2026, 5, 7))
    InventoryAllocationSimulator._record_outbox_failure!(outbox_row, DateTime(2026, 5, 7), 503, "Bearer secret-tok " * repeat("z", 1000))
    @test startswith(outbox_row[:last_error], "HTTP 503:")
    @test !occursin("secret-tok", outbox_row[:last_error])
    @test sizeof(outbox_row[:last_error]) <= InventoryAllocationSimulator.MAX_INTEGRATION_ERROR_BYTES
end

@testset "10WH solver, snapshot, scenario, forecast, and backtest hardening" begin
    snap = (
        tenant_id = string(uuid4()),
        policy = (id = string(uuid4()), name = "P", objective = "balanced", planning_horizon_days = 1, service_level_target = 0.95, max_transfer_cost_cents = nothing, allow_cross_region = true),
        warehouses = NamedTuple[],
        skus = NamedTuple[],
        inventory_positions = NamedTuple[],
        transfer_lanes = NamedTuple[],
    )
    @test solve_allocation_model(snap, NamedTuple[]; config = AllocationSolverConfig(timeout_seconds = NaN)).status == "failed"
    @test solve_allocation_model(snap, NamedTuple[]; config = AllocationSolverConfig(max_gap = -0.1)).status == "failed"
    @test solve_allocation_model(snap, NamedTuple[]; config = AllocationSolverConfig(max_gap = NaN)).status == "failed"
    @test solve_allocation_model(snap, NamedTuple[]; config = AllocationSolverConfig(min_transfer_units = -1.0)).status == "failed"

    # Pre-indexed solver flows solve multi-warehouse, multi-SKU problem accurately
    w_ids = [string(uuid4()) for _ in 1:4]
    s_ids = [string(uuid4()) for _ in 1:5]
    tenant = string(uuid4())
    warehouses = [(id = w_ids[i], tenant_id = tenant, code = "W$i", name = "W$i", region = "North", capacity_units = 10_000.0, handling_cost_cents = 0, active = true) for i in 1:4]
    skus = [(id = s_ids[j], tenant_id = tenant, sku_code = "S$j", name = "S$j", category = "c", unit_volume = 1.0, unit_margin_cents = 500, stockout_cost_cents = 1000, holding_cost_cents = 10, active = true) for j in 1:5]
    inv = NamedTuple[]
    demands = Dict{String,Any}[]
    for j in 1:5
        push!(inv, (id = string(uuid4()), tenant_id = tenant, warehouse_id = w_ids[1], sku_id = s_ids[j], on_hand_units = 100.0, reserved_units = 0.0, inbound_units = 0.0, safety_stock_units = 10.0, available_units = 100.0))
        push!(inv, (id = string(uuid4()), tenant_id = tenant, warehouse_id = w_ids[2], sku_id = s_ids[j], on_hand_units = 0.0, reserved_units = 0.0, inbound_units = 0.0, safety_stock_units = 5.0, available_units = 0.0))
        push!(demands, Dict{String,Any}("warehouse_id" => w_ids[2], "sku_id" => s_ids[j], "demand_units" => 20.0))
    end
    lanes = [(id = string(uuid4()), tenant_id = tenant, from_warehouse_id = w_ids[i], to_warehouse_id = w_ids[i + 1], lead_time_days = 1, cost_per_unit_cents = 50, capacity_units_day = 500.0, active = true) for i in 1:3]
    big_snap = (tenant_id = tenant, policy = snap.policy, warehouses = warehouses, skus = skus, inventory_positions = inv, transfer_lanes = lanes)
    big_scenarios = [(id = string(uuid4()), probability_weight = 1.0, demand_payload = Dict{String,Any}("demands" => demands))]
    solved = solve_allocation_model(big_snap, big_scenarios)
    @test solved.status == "optimal"
    @test length(solved.recommendations) == 5
    @test all(r -> r.from_warehouse_id == w_ids[1] && r.to_warehouse_id == w_ids[2] && r.transfer_units >= 19.0, solved.recommendations)

    # Zero-alloc forecast smoothing & summary parity
    vals = [10.0, 20.0, 30.0, 40.0]
    @test isapprox(InventoryAllocationSimulator._mean(vals), 25.0)
    @test InventoryAllocationSimulator._mean(Float64[]) == 0.0
    @test isapprox(InventoryAllocationSimulator._exp_smoothing(vals; alpha = 0.5), 0.5 * 40 + 0.5 * (0.5 * 30 + 0.5 * (0.5 * 20 + 0.5 * 10)))

    # UTF-8 safe truncation (including max_bytes <= 3)
    emoji_msg = repeat("😀", 1200)
    truncated = InventoryAllocationSimulator._truncate_utf8_bytes(emoji_msg, 100)
    @test sizeof(truncated) <= 100
    @test endswith(truncated, "...")
    @test isvalid(truncated)
    @test InventoryAllocationSimulator._truncate_utf8_bytes("hello", 0) == ""
    @test InventoryAllocationSimulator._truncate_utf8_bytes("hello", -1) == ""
    @test InventoryAllocationSimulator._truncate_utf8_bytes("hello", 2) == "he"
    @test InventoryAllocationSimulator._truncate_utf8_bytes("😀", 2) == ""
    @test InventoryAllocationSimulator._truncate_utf8_bytes("hello", 3) == "hel"
    @test InventoryAllocationSimulator._truncate_utf8_bytes("hello", 4) == "h..."

    # Scenario generation batch idempotency
    store = batch012_store()
    policy_id = UUID("b0000000-0000-4000-8000-000000000001")
    run = create_simulation_run!(store, BATCH012_PLANNER_A, Dict("policy_id" => string(policy_id), "name" => "S5 Batch Scenarios", "scenario_count" => 10))
    first_batch = generate_demand_scenarios!(store, BATCH012_ADMIN_A, run.id; seed = 42)
    second_batch = generate_demand_scenarios!(store, BATCH012_ADMIN_A, run.id; seed = 99)
    @test length(first_batch) == 10
    @test length(second_batch) == 10
    @test [s.id for s in first_batch] == [s.id for s in second_batch]

    # Single-policy snapshot lookup rejects missing policy
    @test_throws ApiError capture_simulation_input_snapshot(store, BATCH012_PLANNER_A, uuid4())

    # Backtest DuckDB transaction atomicity & idempotency
    db_path = joinpath(mktempdir(), "bt.duckdb")
    t_id = uuid4()
    reports = [
        (id = string(uuid4()), tenant_id = string(t_id), policy_id = string(uuid4()), policy_name = "P1", as_of = DateTime(2026, 5, 7, 2), lookback_days = 180, periods = 10, adjusted_demand_units = 100.0, observed_demand_units = 95.0, service_score = 0.95, service_level_target = 0.95, quality_status = "passing"),
        (id = string(uuid4()), tenant_id = string(t_id), policy_id = string(uuid4()), policy_name = "P2", as_of = DateTime(2026, 5, 7, 2), lookback_days = 180, periods = 10, adjusted_demand_units = 100.0, observed_demand_units = 80.0, service_score = 0.80, service_level_target = 0.95, quality_status = "degraded"),
    ]
    @test persist_policy_backtest_results!(db_path, reports) == 2
    @test persist_policy_backtest_results!(db_path, reports) == 2
end

@testset "10WH CSV import validation, file-size guard, and lookup caching" begin
    errors = NamedTuple[]
    @test InventoryAllocationSimulator._parse_import_decimal("NaN", "on_hand_units", 2, errors) === nothing
    @test InventoryAllocationSimulator._parse_import_decimal("Inf", "on_hand_units", 3, errors) === nothing
    @test InventoryAllocationSimulator._parse_import_decimal("-Inf", "on_hand_units", 4, errors) === nothing
    @test length(errors) == 3

    @test InventoryAllocationSimulator._safe_filename("..") == "upload.csv"
    @test InventoryAllocationSimulator._safe_filename(".") == "upload.csv"
    @test InventoryAllocationSimulator._safe_filename(repeat(".", 200) * "a") == "upload.csv"
    @test length(InventoryAllocationSimulator._safe_filename(repeat("a", 200) * ".csv")) <= InventoryAllocationSimulator.MAX_IMPORT_FILENAME_LENGTH

    # SqlTenantAdminStore inventory upsert accepts `cache` keyword and ImportLookupCache guards tenant_id
    sql_upsert_methods = methods(
        InventoryAllocationSimulator._upsert_inventory_from_import!,
        (SqlTenantAdminStore, UUID, Any, Any, Any, Any, Any, Any, Any),
    )
    @test !isempty(sql_upsert_methods)
    @test any(m -> :cache in Base.kwarg_decl(m), sql_upsert_methods)
    cache_t1 = InventoryAllocationSimulator.ImportLookupCache(uuid4())
    other_tenant = uuid4()
    @test_throws ArgumentError InventoryAllocationSimulator._cached_warehouse_by_code(batch012_store(), other_tenant, "BRI", cache_t1)
    @test_throws ArgumentError InventoryAllocationSimulator._cached_sku_by_code(batch012_store(), other_tenant, "SKU-RED", cache_t1)
    @test_throws ArgumentError InventoryAllocationSimulator._inventory_index!(batch012_store(), other_tenant, cache_t1)

    tmp = mktempdir()
    big_file = joinpath(tmp, "huge.csv")
    write(big_file, repeat("x", 1024 * 1024 + 16))
    small_cfg = _s5_minimal_config(; MAX_IMPORT_MB = "1", UPLOAD_STORAGE_PATH = tmp)
    @test_throws ApiError InventoryAllocationSimulator._enforce_import_file_size!(small_cfg, big_file)

    # Cached import processes duplicate SKUs and repeated warehouse/SKU references accurately
    store = batch012_store()
    cfg = _s5_minimal_config(; IMPORT_PARTIAL_COMMIT = "false", UPLOAD_STORAGE_PATH = tmp)
    csv_lines = ["warehouse_code,sku_code,on_hand_units,reserved_units,inbound_units,safety_stock_units,source"]
    for i in 1:100
        push!(csv_lines, "BRI,SKU-RED,$(i),0,0,2,csv")
    end
    job = create_import_job!(store, cfg, BATCH012_PLANNER_A, "inventory", "cache-test.csv", join(csv_lines, "\n"))
    res = process_import_job!(store, cfg, BATCH012_PLANNER_A, job.id)
    @test res.status == "completed"
    @test res.committed_rows == 100
    bri_red = first(filter(row -> row.warehouse_id == "10000000-0000-4000-8000-000000000001" && row.sku_id == "30000000-0000-4000-8000-000000000001", list_inventory_positions(store, BATCH012_VIEWER_A).inventory))
    @test bri_red.on_hand_units == 100.0
end

@testset "10WH auth, metrics, logging, rate limiter, cookie, and CSV export hardening" begin
    @test_throws AuthError verify_session_cookie("abc.def", "")
    @test_throws AuthError verify_session_cookie(".def", "secret")
    @test_throws AuthError verify_session_cookie("abc.", "secret")
    @test InventoryAllocationSimulator._constant_time_equal("alpha", "alpha") == true
    @test InventoryAllocationSimulator._constant_time_equal("alpha", "beta") == false
    @test InventoryAllocationSimulator._constant_time_equal("short", "much-longer-value") == false

    services = build_services(_s5_minimal_config())
    @test metrics_authorized(services, Dict("X-Metrics-Token" => "s5-metrics-token-placeholder")) == true
    @test metrics_authorized(services, Dict("Authorization" => "Bearer s5-metrics-token-placeholder")) == true
    @test metrics_authorized(services, Dict("X-Metrics-Token" => "wrong-token")) == false

    hist = InventoryAllocationSimulator._histogram_lines("h", Float64[], [1.0, 5.0])
    @test any(line -> line == "h_sum 0.0", hist)
    @test InventoryAllocationSimulator._escape_prometheus_label("prod\"\\\n\r") == "prod\\\"\\\\\\n"

    log_json = structured_log_json("info", "test", fields = Dict(
        "ok" => "value",
        "authorization" => "Bearer secret",
        "cookie" => "ias_session=xyz",
        "database_dsn" => "postgres://placeholder",
        "nested" => Dict("safe" => 1, "api_token" => "hidden"),
    ))
    parsed = JSON3.read(log_json)
    @test parsed[:ok] == "value"
    @test !haskey(parsed, :authorization)
    @test !haskey(parsed, :cookie)
    @test !haskey(parsed, :database_dsn)
    @test parsed[:nested][:safe] == 1
    @test !haskey(parsed[:nested], :api_token)

    # Rate limiter fails closed on active flood with sweep cooldown and normalizes UUID path segments
    clock = Ref(DateTime(2026, 5, 7, 12, 0, 0))
    limiter = MemoryRateLimiter(() -> clock[]; max_entries = 5, max_window_seconds = 60, sweep_cooldown_seconds = 5.0)
    policy = RateLimitPolicy(5, 60, "test")
    for i in 1:5
        @test check_rate_limit!(limiter, "id-$i", policy).allowed == true
    end
    @test check_rate_limit!(limiter, "id-6", policy).allowed == false
    first_sweep_at = limiter.last_evicted_at
    @test isfinite(first_sweep_at)
    # Within cooldown window, unseen keys fail closed without re-sweeping or evicting active buckets
    clock[] += Dates.Second(1)
    for i in 7:10
        @test check_rate_limit!(limiter, "id-$i", policy).allowed == false
    end
    @test limiter.last_evicted_at == first_sweep_at
    @test length(limiter.hits) == 5
    @test all(i -> haskey(limiter.hits, ("id-$i", "test")), 1:5)
    # Non-finite sweep_cooldown_seconds falls back safely instead of throwing InexactError in ceil
    for bad_cd in (NaN, Inf, -Inf)
        nf_limiter = MemoryRateLimiter(() -> clock[]; max_entries = 1, max_window_seconds = 60, sweep_cooldown_seconds = bad_cd)
        @test nf_limiter.sweep_cooldown_seconds == InventoryAllocationSimulator.DEFAULT_RATE_LIMITER_SWEEP_COOLDOWN_SECONDS
        @test check_rate_limit!(nf_limiter, "a", policy).allowed == true
        @test check_rate_limit!(nf_limiter, "b", policy).allowed == false
    end

    # Active client still gets counted normally
    @test check_rate_limit!(limiter, "id-1", policy).remaining == 3
    # After window and cooldown expire, stale sweep reclaims capacity
    clock[] += Dates.Second(61)
    @test check_rate_limit!(limiter, "id-11", policy).allowed == true
    norm_pol = default_rate_limit_policy("POST", "/api/simulations/$(uuid4())/cancel")
    @test norm_pol.name == "POST /api/simulations/:id/cancel"
    @test norm_pol.limit == 20

    # Secure cookie flag in production and HTTPS
    @test InventoryAllocationSimulator._ui_cookie_secure_suffix(_s5_minimal_config(; app_env = "production")) == "; Secure"
    @test InventoryAllocationSimulator._ui_cookie_secure_suffix(_s5_minimal_config(; app_env = "development", public_base_url = "https://ias.example.test")) == "; Secure"
    @test InventoryAllocationSimulator._ui_cookie_secure_suffix(_s5_minimal_config(; app_env = "development", public_base_url = "http://localhost:8000")) == ""

    # CSV escape quotes \r, neutralizes formula injection on strings, and preserves Real numbers
    @test InventoryAllocationSimulator._csv_escape("a\rb") == "\"a\rb\""
    @test InventoryAllocationSimulator._csv_escape(-1500) == "-1500"
    @test InventoryAllocationSimulator._csv_escape(-12.5) == "-12.5"
    @test InventoryAllocationSimulator._csv_escape(0) == "0"
    @test InventoryAllocationSimulator._csv_escape("=1+1") == "'=1+1"
    @test InventoryAllocationSimulator._csv_escape(" =CMD|' /C calc'!A0") == "' =CMD|' /C calc'!A0"
    @test InventoryAllocationSimulator._csv_escape("\n=1+1") == "\"'\n=1+1\""
    @test InventoryAllocationSimulator._csv_escape("+1+1") == "'+1+1"
    @test InventoryAllocationSimulator._csv_escape("-1+1") == "'-1+1"
    @test InventoryAllocationSimulator._csv_escape("@SUM(A1)") == "'@SUM(A1)"
    @test InventoryAllocationSimulator._csv_escape("\t=1") == "'\t=1"
    @test InventoryAllocationSimulator._csv_escape("\r=1") == "\"'\r=1\""
end
