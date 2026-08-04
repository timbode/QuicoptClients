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

        @testset "certify forwards as a query parameter" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            submit_job(c, "x"; solver = "quicopt", certify = true)
            req = MockServer.last_request()
            @test occursin("certify=true", req.target)
            @test occursin("solver=quicopt", req.target)

            MockServer.reset!()
            submit_job(c, "x"; solver = "quicopt", certify = false)
            @test occursin("certify=false", MockServer.last_request().target)
        end

        @testset "submit_file infers binpb from the extension" begin
            MockServer.reset!()
            c = Client(base; token = "t")
            path = tempname() * ".binpb"
            write(path, UInt8[0x12, 0x1d, 0x0a, 0x17])
            try
                submit_file(c, path; solver = "quicopt")
                @test occursin("format=binpb", MockServer.last_request().target)
            finally
                rm(path; force = true)
            end
        end

        @testset "binary bodies survive the round trip byte for byte" begin
            # A binpb body is not text. Any UTF-8 round trip inside the client
            # would corrupt it, and 0x00/0xff/0x80 are exactly the bytes that
            # would show it.
            MockServer.reset!()
            c = Client(base; token = "t")
            payload = UInt8[0x12, 0x00, 0xff, 0x80, 0x7f, 0x0a, 0xc3, 0x28]
            submit_job(c, payload; format = "binpb", solver = "quicopt")
            @test MockServer.last_request().body == payload
        end

        @testset "certificate passes through on the result" begin
            MockServer.reset!()
            MockServer.STATE[:result] = """
                {"status":"optimal","objective":42.0,"solution":{"x":1.0},
                 "solver_data":{"certificate":{"certified":true,"improved":false,
                                               "seconds":1.25}}}"""
            c = Client(base; token = "t")
            r = solve(c, "x"; solver = "quicopt", certify = true)
            cert = r.result.solver_data.certificate
            @test cert.certified === true
            @test cert.improved === false
            @test cert.seconds == 1.25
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
