# QuicoptClient.jl

Julia client for the Quicopt optimization service. Submit an LP, poll for
completion, fetch the solution. Meant for interactive use from Pluto,
Jupyter, or a plain REPL.

The API surface is specified in the monorepo's
[`CONTRACT.md`](../CONTRACT.md); this README documents the Julia-specific
syntax only.

## Install

### Development (local checkout)

```julia
using Pkg
Pkg.develop(path = "/path/to/QuicoptClients/julia")   # note the /julia subdir
```

### From Git

```julia
using Pkg
Pkg.add(url = "https://github.com/timbode/QuicoptClients", subdir = "julia")
```

## Quick start

```julia
using QuicoptClient

client = Client("https://quicoptapi.pgi.fz-juelich.de";
                username = "quicopt",
                password = ENV["QUICOPT_PASSWORD"])

# Production backend.
r = solve(client, read("model.lp"); solver = "quicopt", gzip = true)
r.result.status       # "optimal", "infeasible", ...
r.result.objective

# Generic LP testbed: accepts tunables the "quicopt" backend rejects.
r = solve(client, read("tiny.lp"); solver = "highs", time_limit_seconds = 60)
r.result.objective
r.result.solution     # Dict of variable name -> value

# Step-by-step (non-blocking submit, manual polling).
job_id = submit_file(client, "tiny.lp")   # format inferred from extension
status = wait_for_job(client, job_id; poll = 1.0, timeout = 300.0)
result = get_result(client, job_id)
log    = get_log(client, job_id)

# Housekeeping.
delete_job(client, job_id)
```

## Auth modes

- `Client(url; username = "...", password = "...")` — production. HTTP
  Basic Auth.
- `Client(url; token = "...")` — direct bearer, for tests and debugging.

Supplying neither, or both, raises `ArgumentError` synchronously.

## Config fields

Anything you pass as a keyword to `submit_job` / `submit_file` / `solve`
beyond the recognized set is forwarded verbatim as a URL query parameter.
Current recognized options:

| Key                  | Type    | Default   | Notes                                                                                |
| -------------------- | ------- | --------- | ------------------------------------------------------------------------------------ |
| `format`             | String  | `"lp"`    | `"binpb"` (CP-SAT `CpModelProto`, binary — preferred), `"textproto"`, or `"lp"`.     |
| `certify`            | Bool    | `false`   | `binpb` + `solver="quicopt"` only. Also establish optimality; may return a better solution. |
| `solver`             | String  | `"highs"` | `"quicopt"` (production) or `"highs"` (generic LP testbed).                          |
| `config_version`     | Int     | `1`       | Config schema version.                                                               |
| `gzip`               | Bool    | `false`   | Client-side body compression. Recommended for LPs larger than ~1 MB.                 |
| `time_limit_seconds` | Float64 | —         | HiGHS-only. The server returns 400 if sent with `solver = "quicopt"`.                |
| `threads`            | Int     | —         | HiGHS-only.                                                                          |
| `mip_gap`            | Float64 | —         | HiGHS-only.                                                                          |
| `presolve`           | String  | —         | HiGHS-only.                                                                          |

See [`CONTRACT.md`](../CONTRACT.md) §4 for the authoritative list.

## Error handling

All helpers raise on non-2xx responses with a message that includes the
HTTP status and the response body. `solve` additionally raises if the
job terminates with status `"failed"`. `wait_for_job` raises on timeout.

## Development

```julia-repl
julia> using Pkg
julia> Pkg.test("QuicoptClient")
```

The default test suite runs entirely offline against an in-process mock
server (no external dependencies). Integration tests that round-trip
through a live Quicopt server live in `test/integration.jl` and are
gated on the following environment variables (skipped silently
otherwise):

- `QUICOPT_TEST_BASE_URL`
- `QUICOPT_TEST_USERNAME` and `QUICOPT_TEST_PASSWORD` (Basic Auth), or
- `QUICOPT_TEST_TOKEN` (bearer)

Set `QUICOPT_PROD_LP_PATH` (and optionally `QUICOPT_PROD_EXPECTED_OBJ`)
to also exercise the production backend with a realistic LP.

## License

Not yet chosen. **All rights reserved** until the Quicopt team decides
on a license for the public release. Do not redistribute.
