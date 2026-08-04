module QuicoptClient

using Base64
using CodecZlib
using HTTP
using JSON3

export Client, submit_job, submit_file, get_status, get_result, get_log,
       delete_job, wait_for_job, solve

"""
    Client(url; username, password)          # HTTP Basic Auth (production)
    Client(url; token)                       # Bearer (direct, for tests / debugging)

Holds the base URL and a pre-built `Authorization` header. Pass to any of the
submit/get/wait helpers.
"""
struct Client
    base_url::String
    auth_header::String
end

function Client(url::AbstractString;
                username::Union{Nothing, AbstractString} = nothing,
                password::Union{Nothing, AbstractString} = nothing,
                token::Union{Nothing, AbstractString}    = nothing)
    base = String(rstrip(url, '/'))
    if token !== nothing
        return Client(base, "Bearer $(token)")
    elseif username !== nothing && password !== nothing
        return Client(base, "Basic " * base64encode("$(username):$(password)"))
    else
        throw(ArgumentError("Client: supply either token=… or (username=…, password=…)"))
    end
end

_headers(c::Client) = ["Authorization" => c.auth_header]

function _check_status(r::HTTP.Response, expected::Integer)
    r.status == expected && return r
    body = try
        String(r.body)
    catch
        ""
    end
    throw(ErrorException("QuicoptClient: HTTP $(r.status) from server. Body: $(body)"))
end

_to_bytes(x::AbstractVector{UInt8}) = Vector{UInt8}(x)
_to_bytes(x::AbstractString)        = Vector{UInt8}(codeunits(String(x)))

"""
    submit_job(client, problem; format="lp", solver="highs", gzip=false, config...)

Submit a problem and return the assigned `job_id::String`. `problem` may be a
`String` (the literal problem text, not a path) or a `Vector{UInt8}`. Pass bytes
for binary formats such as `format="binpb"`.

`solver` selects the backend; current values are `"quicopt"` (the production
backend) and `"highs"` (generic LP testbed). The default is `"highs"` for
backward compatibility — pass `solver="quicopt"` explicitly for production LPs.

`format` is `"lp"`, `"textproto"`, or `"binpb"`. Prefer `"binpb"` where it is
available: it is roughly 2.4× smaller on the wire than `"textproto"` and much
cheaper for the server to read.

`certify=true` (production backend only) selects the certified solve mode —
see [`solve`](@ref) for what it costs and what it changes.

Additional config fields (`time_limit_seconds`, `threads`, `mip_gap`, `presolve`,
`config_version`) are forwarded as query parameters. Tunables other than
`config_version` are **solver-specific**; the server rejects with 400 when you
pass a tunable to a solver that does not accept it (e.g. `time_limit_seconds`
with `solver="quicopt"`). Set `gzip=true` for large bodies.

Use `submit_file` for a path on disk.
"""
function submit_job(c::Client, problem;
                    format::AbstractString = "lp",
                    solver::AbstractString = "highs",
                    gzip::Bool = false,
                    kwargs...)
    body = _to_bytes(problem)
    qp   = Dict{String, String}("format" => format, "solver" => solver)
    for (k, v) in kwargs
        qp[String(k)] = string(v)
    end
    url     = "$(c.base_url)/v1/jobs?$(HTTP.escapeuri(qp))"
    headers = _headers(c)
    push!(headers, "Content-Type" => "application/octet-stream")
    if gzip
        body = transcode(GzipCompressor, body)
        push!(headers, "Content-Encoding" => "gzip")
    end
    r = HTTP.post(url; headers = headers, body = body, status_exception = false)
    _check_status(r, 202)
    return String(JSON3.read(r.body)[:job_id])
end

"""
    submit_file(client, path; format=..., solver=..., kwargs...)

Convenience: read the file at `path` and call `submit_job`. If `format` is
omitted it is inferred from the extension (`.lp` → `"lp"`).
"""
function submit_file(c::Client, path::AbstractString;
                     format::Union{Nothing, AbstractString} = nothing,
                     kwargs...)
    fmt = format === nothing ?
        lstrip(lowercase(last(splitext(path))), '.') :
        format
    isempty(fmt) && throw(ArgumentError("cannot infer format; pass format=…"))
    return submit_job(c, read(path); format = fmt, kwargs...)
end

function get_status(c::Client, job_id::AbstractString)
    r = HTTP.get("$(c.base_url)/v1/jobs/$(job_id)";
                 headers = _headers(c), status_exception = false)
    _check_status(r, 200)
    return JSON3.read(r.body)
end

function get_result(c::Client, job_id::AbstractString)
    r = HTTP.get("$(c.base_url)/v1/jobs/$(job_id)/result";
                 headers = _headers(c), status_exception = false)
    _check_status(r, 200)
    return JSON3.read(r.body)
end

function get_log(c::Client, job_id::AbstractString)
    r = HTTP.get("$(c.base_url)/v1/jobs/$(job_id)/log";
                 headers = _headers(c), status_exception = false)
    _check_status(r, 200)
    return String(r.body)
end

function delete_job(c::Client, job_id::AbstractString)
    r = HTTP.request("DELETE", "$(c.base_url)/v1/jobs/$(job_id)";
                     headers = _headers(c), status_exception = false)
    _check_status(r, 204)
    return nothing
end

"""
    wait_for_job(client, job_id; poll=1.0, timeout=600.0)

Block until status is `done` or `failed`. Throws on timeout. Returns the final
status object.
"""
function wait_for_job(c::Client, job_id::AbstractString;
                      poll::Real = 1.0, timeout::Real = 600.0)
    deadline = time() + timeout
    while true
        s = get_status(c, job_id)
        String(s[:status]) in ("done", "failed") && return s
        time() > deadline &&
            throw(ErrorException("wait_for_job($(job_id)) timed out after $(timeout)s"))
        sleep(poll)
    end
end

"""
    solve(client, problem; format="lp", solver="highs", poll=1.0, timeout=600.0, kwargs...)

One-shot: submit → wait → fetch result. Throws if the job status is `failed`.
Returns `(job_id = …, status = …, result = …)`.

See `submit_job` for the solver list and the per-solver option rule.

# Certified solves

`certify=true` asks the production backend to establish whether the solution it
returns is *optimal*, and to return a better one instead if it finds it.
`result.solver_data.certificate` then carries `certified`, `improved`, and
`seconds`.

```julia
r = solve(client, bytes; format = "binpb", solver = "quicopt",
          certify = true, timeout = 1800.0)
cert = r.result.solver_data.certificate
cert.certified   # solution is proven optimal for the submitted problem
cert.improved    # a better solution than the fast mode's was returned
```

Two things to design around. Certified solves are **slower**, with a wide
spread — the default `timeout=600.0` can expire while the server is still
working, so raise it explicitly. And `certify=true` **may change the answer**:
when a better solution is found, `objective` and `solution` are that one. Branch
on `certified` rather than on the certificate being present, since it is also
returned with `certified=false` when no proof could be obtained.
"""
function solve(c::Client, problem;
               format::AbstractString = "lp",
               solver::AbstractString = "highs",
               poll::Real             = 1.0,
               timeout::Real          = 600.0,
               kwargs...)
    job_id = submit_job(c, problem;
                        format = format, solver = solver, kwargs...)
    status = wait_for_job(c, job_id; poll = poll, timeout = timeout)
    if String(status[:status]) != "done"
        err = get(status, :error, "")
        throw(ErrorException("job $(job_id) $(status[:status]): $(err)"))
    end
    return (job_id = job_id, status = status, result = get_result(c, job_id))
end

end # module
