using Test
using HTTP
using JSON3
using Sockets
using CodecZlib
using QuicoptClient

include("mock_server.jl")

# Pick an ephemeral port so parallel runs don't collide.
port = let s = listen(Sockets.localhost, 0)
    p = getsockname(s)[2]
    close(s)
    p
end
base = "http://127.0.0.1:$(port)"
server = HTTP.serve!(MockServer.handler, Sockets.localhost, port)

try
    @testset "QuicoptClient offline (mock server)" begin

        @testset "construction requires exactly one auth mode" begin
            @test_throws ArgumentError Client(base)
            @test_throws ArgumentError Client(base; username = "u")
            c = Client(base; token = "t")
            @test c isa Client
            c2 = Client(base; username = "u", password = "p")
            @test c2 isa Client
        end

        @testset "submit_job wire format" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            jid = submit_job(c, "minimize obj: x\nend\n")
            @test jid == "mock-job"
            req = MockServer.last_request()
            @test req.method == "POST"
            @test req.headers["Authorization"] == "Bearer t"
            @test req.headers["Content-Type"] == "application/octet-stream"
            @test occursin("format=lp", req.target)
            @test occursin("solver=highs", req.target)
        end

        @testset "basic auth header serializes correctly" begin
            MockServer.reset!()
            c = Client(base; username = "quicopt", password = "s3cret")
            submit_job(c, "x")
            req = MockServer.last_request()
            @test req.headers["Authorization"] == "Basic cXVpY29wdDpzM2NyZXQ="
        end

        @testset "unknown kwargs forward as query params" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            submit_job(c, "x"; config_version = 2, time_limit_seconds = 30)
            req = MockServer.last_request()
            @test occursin("config_version=2", req.target)
            @test occursin("time_limit_seconds=30", req.target)
        end

        @testset "gzip compresses body and sets Content-Encoding" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            submit_job(c, "hello world"; gzip = true)
            req = MockServer.last_request()
            @test req.headers["Content-Encoding"] == "gzip"
            @test String(transcode(GzipDecompressor, req.body)) == "hello world"
        end

        @testset "submit_file infers format from extension" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            path, io = mktemp(; cleanup = false)
            write(io, "minimize obj: x\nend\n")
            close(io)
            lp = path * ".lp"
            mv(path, lp; force = true)
            try
                submit_file(c, lp)
                req = MockServer.last_request()
                @test occursin("format=lp", req.target)
            finally
                rm(lp; force = true)
            end
        end

        @testset "non-2xx raises with status and body" begin
            MockServer.reset!()
            MockServer.STATE[:submit] = (400, "bad solver")
            c = Client(base; token = "t")
            err = try
                submit_job(c, "x")
                nothing
            catch e
                e
            end
            @test err isa ErrorException
            @test occursin("HTTP 400", err.msg)
            @test occursin("bad solver", err.msg)
        end

        @testset "wait_for_job loops until done" begin
            MockServer.reset!()
            push!(MockServer.STATE[:status_queue], "queued")
            push!(MockServer.STATE[:status_queue], "running")
            push!(MockServer.STATE[:status_queue], "done")
            c = Client(base; token = "t")
            s = wait_for_job(c, "jid"; poll = 0.01, timeout = 5.0)
            @test String(s[:status]) == "done"
        end

        @testset "wait_for_job times out" begin
            MockServer.reset!()
            # Empty queue -> handler returns "done" by default; we want it to
            # keep polling, so force a static "running" response.
            MockServer.STATE[:status_static] = (
                200,
                """{"job_id":"jid","status":"running","submitted_at":1,"started_at":2,"finished_at":null,"solver_log_tail":"","error":null}""",
            )
            c = Client(base; token = "t")
            @test_throws ErrorException wait_for_job(c, "jid"; poll = 0.01, timeout = 0.1)
        end

        @testset "solve happy path" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            r = solve(c, "x"; poll = 0.01, timeout = 5.0)
            @test r.job_id == "mock-job"
            @test String(r.status[:status]) == "done"
            @test String(r.result[:status]) == "optimal"
        end

        @testset "solve raises on failed job" begin
            MockServer.reset!()
            push!(MockServer.STATE[:status_queue], "failed")
            c = Client(base; token = "t")
            err = try
                solve(c, "x"; poll = 0.01, timeout = 5.0)
                nothing
            catch e
                e
            end
            @test err isa ErrorException
            @test occursin("failed", err.msg)
        end

        @testset "delete_job returns nothing on 204" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            @test delete_job(c, "jid") === nothing
        end

        @testset "delete_job raises on non-204" begin
            MockServer.reset!()
            MockServer.STATE[:delete_status] = 404
            c = Client(base; token = "t")
            @test_throws ErrorException delete_job(c, "jid")
        end
    end

finally
    close(server)
end

# Integration tests against a live Quicopt server. The file self-gates on
# QUICOPT_TEST_BASE_URL + credentials; when unset, it skips silently.
include("integration.jl")
