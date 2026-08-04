# QuicoptClient — Ruby / Rails client

Ruby client for the Quicopt optimization service. Submit an LP or a CP-SAT
`CpModelProto` textproto, poll for completion, fetch the solution. No runtime
dependencies outside the Ruby standard library — drops into both Rails and
plain `irb`.

Mirrors the language-agnostic contract at
[`../CONTRACT.md`](../CONTRACT.md). Method names, option keys,
return-hash keys, and error semantics match every other client in this
monorepo.

Requires Ruby **3.1+**.

> **For the walk-through — credentials, first call, Rails integration —
> see [`USAGE.md`](USAGE.md). For the full API surface, options, error
> classes, operational notes, troubleshooting, and FAQ, see
> [`REFERENCE.md`](REFERENCE.md).** This README is a quick reference
> for developers already familiar with the stack.

## Install

```ruby
# Gemfile
gem "quicopt_client",
    git:  "https://github.com/timbode/QuicoptClients",
    glob: "ruby/*.gemspec"
```

For local development against this monorepo:

```ruby
# Gemfile
gem "quicopt_client", path: "/path/to/QuicoptClients/ruby"
```

## Quick start

```ruby
require "quicopt_client"

client = QuicoptClient::Client.new(
  "https://quicoptapi.pgi.fz-juelich.de",
  username: "quicopt",
  password: ENV.fetch("QUICOPT_PASSWORD"),
)

# Production backend (gzip the body for large LPs).
out = client.solve(File.binread("model.lp"), solver: "quicopt", gzip: true)

# Same problem submitted as a CP-SAT textproto. `submit_file` infers
# `format: "textproto"` from the .textproto extension; with raw bytes you
# pass it explicitly:
out = client.solve(File.binread("model.textproto"),
                   format: "textproto", solver: "quicopt", gzip: true)

out["job_id"]                    # => "b2f7…"
out["status"]["status"]          # => "done"
out["result"]["status"]          # => "optimal"
out["result"]["objective"]       # => Float
out["result"]["solution"]["x1"]  # => variable value (Float)
```

For the generic LP testbed, pass `solver: "highs"` plus any of its
tunables:

```ruby
client.solve(File.binread("tiny.lp"),
             solver: "highs",
             time_limit_seconds: 60,
             mip_gap: 0.01)
```

## Authentication

Two mutually-exclusive modes, picked at `Client.new`:

```ruby
QuicoptClient::Client.new(url, username: "quicopt", password: "…")  # HTTP Basic Auth
QuicoptClient::Client.new(url, token: "…")                          # Bearer token
```

Supplying neither or both raises `QuicoptClient::ArgumentError`
synchronously. In production, use Basic Auth. Direct bearer mode is for
debugging / tests.

## API surface

| Method                                            | Returns                                       |
| ------------------------------------------------- | --------------------------------------------- |
| `submit_job(problem_bytes, **opts)`               | `String` (job_id)                             |
| `submit_file(path, **opts)`                       | `String` (infers `format:` from extension)    |
| `get_status(job_id)`                              | `Hash`                                        |
| `get_result(job_id)`                              | `Hash`                                        |
| `get_log(job_id)`                                 | `String`                                      |
| `delete_job(job_id)`                              | `nil`                                         |
| `wait_for_job(job_id, poll: 1.0, timeout: 600.0)` | `Hash` (final status)                         |
| `solve(problem, **opts)`                          | `Hash` (`"job_id"`, `"status"`, `"result"`)   |

All returned hashes have **string keys**, not symbols — the values
come straight from `JSON.parse`.

## Options (forwarded as query parameters)

| Option                                                     | Type    | Default   | Notes                                                                     |
| ---------------------------------------------------------- | ------- | --------- | ------------------------------------------------------------------------- |
| `format:`                                                  | String  | `"lp"`    | `"binpb"` (CP-SAT `CpModelProto`, binary — preferred), `"textproto"`, or `"lp"`. |
| `certify:`                                                 | Boolean | `false`   | `binpb` + `solver: "quicopt"` only. Also establish optimality; may return a better solution. |
| `solver:`                                                  | String  | `"highs"` | `"quicopt"` or `"highs"`.                                                 |
| `config_version:`                                          | Integer | `1`       | Config schema version.                                                    |
| `gzip:`                                                    | Boolean | `false`   | Client-side body compression. Recommended for large LPs.                  |
| `time_limit_seconds:`, `mip_gap:`, `threads:`, `presolve:` | various | —         | HiGHS-only. The server returns 400 if passed to `solver: "quicopt"`.      |

Unknown keyword arguments are stringified and forwarded verbatim — the
server is the source of truth for what's valid.

## Errors

| Class                           | Raised when                                                                                                                                                      |
| ------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `QuicoptClient::ArgumentError`  | Bad `Client.new` auth arguments; unresolvable `format` in `submit_file`.                                                                                         |
| `QuicoptClient::HTTPError`      | Any non-2xx response. `status` and `body` readable.                                                                                                              |
| `QuicoptClient::TimeoutError`   | `wait_for_job` / `solve` exceeds `timeout`; or the HTTP call itself times out.                                                                                   |
| `QuicoptClient::JobFailedError` | `solve` on a job that ended `"failed"`. `job_id` and `status_object` readable. An LP whose `result["status"]` is `"infeasible"` is **not** a failure — the solve completed. |

All inherit from `QuicoptClient::Error`.

## Rails integration (TL;DR)

```ruby
# config/initializers/quicopt.rb
require "quicopt_client"

QUICOPT = QuicoptClient::Client.new(
  ENV.fetch("QUICOPT_BASE_URL"),
  username: ENV.fetch("QUICOPT_USERNAME"),
  password: ENV.fetch("QUICOPT_PASSWORD"),
  read_timeout: 30,
)
```

`Client` is immutable after construction and opens a fresh connection
per call, so a single process-wide constant is thread-safe.

**Do not block a request on a solve.** Production runs can take seconds
to minutes. Submit from the controller, poll from a background job.
Full pattern (controller, migration, ActiveJob) is in
[`USAGE.md`](USAGE.md) §6.

## Development

```sh
cd ruby/
bundle install
bundle exec rake test           # offline unit tests only (<1s)
```

Integration tests hit a real server; they skip silently unless the
following are set:

```sh
QUICOPT_TEST_BASE_URL=https://quicoptapi.pgi.fz-juelich.de \
QUICOPT_TEST_USERNAME=quicopt \
QUICOPT_TEST_PASSWORD=… \
bundle exec rake test
```

(Use `QUICOPT_TEST_TOKEN` instead for direct bearer auth.)

## License

Not yet chosen. **All rights reserved** until the Quicopt team decides
on a license for the public release. Do not redistribute.
