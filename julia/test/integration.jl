using Test
using HTTP
using JSON3
using QuicoptClient

# Integration tests against a live Quicopt server.
#
# Gated on environment. Set:
#   QUICOPT_TEST_BASE_URL   e.g. https://quicoptapi.pgi.fz-juelich.de
# and one of:
#   QUICOPT_TEST_USERNAME + QUICOPT_TEST_PASSWORD
#   QUICOPT_TEST_TOKEN
#
# If none of the required variables are set, the suite skips silently.

base_url = get(ENV, "QUICOPT_TEST_BASE_URL", "")
username = get(ENV, "QUICOPT_TEST_USERNAME", "")
password = get(ENV, "QUICOPT_TEST_PASSWORD", "")
token    = get(ENV, "QUICOPT_TEST_TOKEN", "")

have_basic  = !isempty(username) && !isempty(password)
have_bearer = !isempty(token)

if isempty(base_url) || !(have_basic || have_bearer)
    @info "QUICOPT_TEST_BASE_URL + credentials not set; skipping integration tests"
else
    @testset "QuicoptClient integration (remote server)" begin
        client = have_bearer ?
            Client(base_url; token = token) :
            Client(base_url; username = username, password = password)

        # Bad credentials path: direct bearer with a wrong token should 401.
        bad = Client(base_url; token = "definitely-not-valid")
        @test_throws ErrorException QuicoptClient.get_status(bad, "nonexistent")

        fixtures = joinpath(@__DIR__, "fixtures")
        tiny_lp  = read(joinpath(fixtures, "tiny.lp"))
        inf_lp   = read(joinpath(fixtures, "infeasible.lp"))

        # Raw-bytes submit.
        job_id = submit_job(client, tiny_lp; solver = "highs",
                            time_limit_seconds = 30)
        @test job_id isa String

        st = wait_for_job(client, job_id; poll = 0.5, timeout = 60.0)
        @test String(st[:status]) == "done"

        res = get_result(client, job_id)
        @test String(res[:status]) == "optimal"
        @test res[:objective] ≈ 7.0 atol = 1e-6
        @test res[:solution][:x1] ≈ 1.0 atol = 1e-6
        @test res[:solution][:x2] ≈ 3.0 atol = 1e-6

        log = get_log(client, job_id)
        @test !isempty(log)

        # One-shot convenience path.
        r = solve(client, tiny_lp; solver = "highs",
                  poll = 0.5, timeout = 60.0, time_limit_seconds = 30)
        @test String(r.result[:status]) == "optimal"
        @test r.result[:objective] ≈ 7.0 atol = 1e-6

        # File convenience; format inferred from ".lp".
        jid_file = submit_file(client, joinpath(fixtures, "tiny.lp");
                               solver = "highs")
        wait_for_job(client, jid_file; poll = 0.5, timeout = 60.0)
        @test String(get_result(client, jid_file)[:status]) == "optimal"

        # Infeasible LP: job "done", result "infeasible".
        inf = solve(client, inf_lp; solver = "highs",
                    poll = 0.5, timeout = 60.0)
        @test String(inf.result[:status]) == "infeasible"

        # Bad solver → 400.
        @test_throws ErrorException submit_job(client, tiny_lp;
                                               solver = "does_not_exist")

        # Per-solver option rule: HiGHS tunables rejected by "quicopt".
        @test_throws ErrorException submit_job(client, tiny_lp;
                                               solver = "quicopt",
                                               time_limit_seconds = 60)

        # Housekeeping.
        delete_job(client, job_id)
        @test_throws ErrorException get_status(client, job_id)

        # --- Production backend round-trip ---
        # Gated on QUICOPT_PROD_LP_PATH pointing at a local LP file.
        prod_lp_path = expanduser(get(ENV, "QUICOPT_PROD_LP_PATH", ""))
        if !isempty(prod_lp_path) && isfile(prod_lp_path)
            expected = get(ENV, "QUICOPT_PROD_EXPECTED_OBJ", "")
            r = solve(client, read(prod_lp_path);
                      solver = "quicopt", gzip = true,
                      poll = 0.5, timeout = 600.0)
            @test String(r.result[:status]) == "optimal"
            if !isempty(expected)
                gt = parse(Float64, expected)
                @test r.result[:objective] ≈ gt atol = 1e-4 * abs(gt)
            end
        else
            @info "QUICOPT_PROD_LP_PATH not set; skipping production round-trip"
        end
    end
end
