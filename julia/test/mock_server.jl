module MockServer

using HTTP
using JSON3

const STATE = Dict{Symbol, Any}()

function reset!()
    STATE[:requests]      = Vector{NamedTuple}()
    STATE[:submit]        = (202, """{"job_id":"mock-job","status":"queued"}""")
    STATE[:status_queue]  = String[]
    STATE[:status_error]  = nothing
    STATE[:status_static] = nothing
    STATE[:result]        = """{"status":"optimal","objective":1.0,"solution":{}}"""
    STATE[:result_status] = 200
    STATE[:log_text]      = "mock log"
    STATE[:log_status]    = 200
    STATE[:delete_status] = 204
    return nothing
end

function _capture(req::HTTP.Request)
    push!(STATE[:requests], (
        method  = req.method,
        target  = String(req.target),
        headers = Dict(String(k) => String(v) for (k, v) in req.headers),
        body    = copy(req.body),
    ))
end

function handler(req::HTTP.Request)
    _capture(req)

    method = req.method
    path = HTTP.URI(req.target).path

    if method == "POST" && path == "/v1/jobs"
        status, body = STATE[:submit]
        return HTTP.Response(status, body)

    elseif method == "GET" && occursin(r"^/v1/jobs/[^/]+$", path)
        if STATE[:status_static] !== nothing
            status, body = STATE[:status_static]
            return HTTP.Response(status, body)
        end
        job_id = split(path, "/")[end]
        next_state = isempty(STATE[:status_queue]) ? "done" : popfirst!(STATE[:status_queue])
        err = next_state == "failed" ? "mock failure" : nothing
        body = JSON3.write(Dict(
            "job_id"          => job_id,
            "status"          => next_state,
            "submitted_at"    => 1,
            "started_at"      => next_state == "queued" ? nothing : 2,
            "finished_at"     => next_state in ("done", "failed") ? 3 : nothing,
            "solver_log_tail" => "",
            "error"           => err,
        ))
        return HTTP.Response(200, body)

    elseif method == "GET" && occursin(r"^/v1/jobs/[^/]+/result$", path)
        return HTTP.Response(STATE[:result_status], STATE[:result])

    elseif method == "GET" && occursin(r"^/v1/jobs/[^/]+/log$", path)
        return HTTP.Response(STATE[:log_status], STATE[:log_text])

    elseif method == "DELETE" && occursin(r"^/v1/jobs/[^/]+$", path)
        return HTTP.Response(STATE[:delete_status])
    end

    return HTTP.Response(404, "not found")
end

last_request() = STATE[:requests][end]

end # module
