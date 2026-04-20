# QuicoptClient — Usage guide

This guide walks a Ruby/Rails developer from zero to a working optimization
round-trip against a Quicopt server. It assumes basic familiarity with
Bundler and Rails but no prior knowledge of the Quicopt stack.

If you want the one-pager API reference, see [`README.md`](README.md). This
document is the long form — install, credentials, first call, typical Rails
integration, options, error handling, operational notes, troubleshooting.

---

## 1. What you're installing

`quicopt_client` is a Ruby gem that talks to a Quicopt HTTP server. You
send it an optimization problem in LP format, it submits the job, polls
until the solver is done, and returns the solution.

The gem is a thin HTTP wrapper. It does **not**:

- build optimization models for you — you bring the LP,
- run a local solver — the server does the work,
- cache results or manage state — each call is a fresh HTTP request.

Runtime dependencies: Ruby standard library only (`net/http`, `json`,
`zlib`, `uri`, `base64`). No ActiveSupport, no Faraday, no Nokogiri. The
gem drops into both Rails and plain Ruby.

---

## 2. Prerequisites

1. **Ruby 3.1 or newer.** Check with `ruby -v`.
2. **Server URL and credentials**, provided to you out of band by the
   Quicopt operator. In production you get:
   - a base URL (for example `https://quicoptapi.pgi.fz-juelich.de`),
   - a username (typically `quicopt`),
   - a password.
3. **An LP file your application can produce.** The server currently
   accepts standard LP format only. If your modelling library writes LP
   directly, you're set. If not, see §8 (Producing an LP).

---

## 3. Installation

Add the gem to your Gemfile:

```ruby
# Gemfile
gem "quicopt_client",
    git:  "https://github.com/timbode/QuicoptClients",
    glob: "ruby/*.gemspec"
```

The `glob:` option points Bundler at the gemspec inside the monorepo's
`ruby/` subdirectory (this repo hosts multiple language clients under a
common top-level).

Then:

```sh
bundle install
```

To pin a specific commit for reproducibility:

```ruby
gem "quicopt_client",
    git:  "https://github.com/timbode/QuicoptClients",
    glob: "ruby/*.gemspec",
    ref:  "abcdef1"
```

---

## 4. Configuring credentials

Never hardcode the password. The gem reads from wherever you prefer;
typical options:

### 4a. Environment variables (simplest)

```sh
# .env or your process manager
export QUICOPT_BASE_URL="https://quicoptapi.pgi.fz-juelich.de"
export QUICOPT_USERNAME="quicopt"
export QUICOPT_PASSWORD="…the password we gave you…"
```

### 4b. Rails encrypted credentials

```sh
bin/rails credentials:edit
```

```yaml
quicopt:
  base_url: https://quicoptapi.pgi.fz-juelich.de
  username: quicopt
  password: …the password we gave you…
```

Then in the initializer (below), swap `ENV.fetch(...)` for
`Rails.application.credentials.quicopt.fetch(...)`.

### 4c. Ops-managed secrets (Vault, AWS Secrets Manager, …)

Whatever your org uses. The gem only cares that strings reach `Client.new`.

---

## 5. First round-trip: "does it work at all?"

Before wiring Quicopt into your real flow, confirm end-to-end connectivity
with a tiny LP. Save this as `scripts/quicopt_smoke.rb` and run from the
Rails root:

```ruby
#!/usr/bin/env ruby
require "quicopt_client"

TINY_LP = <<~LP
  maximize
    obj: x1 + 2 x2

  subject to
    c1: x1 + x2 <= 4

  bounds
    0 <= x1 <= 3
    0 <= x2 <= 3

  end
LP

client = QuicoptClient::Client.new(
  ENV.fetch("QUICOPT_BASE_URL"),
  username: ENV.fetch("QUICOPT_USERNAME"),
  password: ENV.fetch("QUICOPT_PASSWORD"),
)

out = client.solve(TINY_LP, solver: "highs", poll: 0.5, timeout: 30)

puts "job_id:    #{out['job_id']}"
puts "status:    #{out['status']['status']}"        # => "done"
puts "result:    #{out['result']['status']}"        # => "optimal"
puts "objective: #{out['result']['objective']}"     # => 7.0
puts "solution:  #{out['result']['solution']}"      # => {"x1" => 1.0, "x2" => 3.0}
```

```sh
bundle exec ruby scripts/quicopt_smoke.rb
```

Expected: `status=done, result=optimal, objective=7.0`. If you see that,
the credentials are correct, the network path works, and the gem is
loaded. You're ready to integrate.

---

## 6. Production integration in a Rails app

The recommended pattern is **non-blocking**: the web request submits the
job and returns immediately; an ActiveJob (Sidekiq, GoodJob, Resque,
whatever you use) polls for completion and persists the result.

Don't call `solve` or `wait_for_job` from within a request — realistic
Quicopt runs take seconds to minutes, which will tie up Puma/Unicorn
workers and hit proxy timeouts.

### 6a. Initializer

```ruby
# config/initializers/quicopt.rb
require "quicopt_client"

QUICOPT = QuicoptClient::Client.new(
  ENV.fetch("QUICOPT_BASE_URL"),
  username:     ENV.fetch("QUICOPT_USERNAME"),
  password:     ENV.fetch("QUICOPT_PASSWORD"),
  open_timeout: 10,   # seconds to establish TCP + TLS
  read_timeout: 60,   # seconds to wait for a single response
)
```

The `Client` object is immutable and opens a fresh HTTP connection per
call, so a single process-wide constant is safe across threads. No
connection pooling is needed; `Net::HTTP` handles keep-alive correctly
within a single `Client#start` block, and the gem opens exactly one per
method call.

### 6b. A minimal controller + job + model

Schema (run `bin/rails g migration` accordingly):

```ruby
# db/migrate/2026xxxxxxxxxx_create_solves.rb
class CreateSolves < ActiveRecord::Migration[7.1]
  def change
    create_table :solves do |t|
      t.string  :job_id,     null: false, index: { unique: true }
      t.string  :state,      null: false, default: "submitted"
      t.float   :objective
      t.jsonb   :solution
      t.string  :error_message
      t.timestamps
    end
  end
end
```

Model:

```ruby
# app/models/solve.rb
class Solve < ApplicationRecord
  STATES = %w[submitted done failed].freeze
  validates :state, inclusion: { in: STATES }
end
```

Controller:

```ruby
# app/controllers/solves_controller.rb
class SolvesController < ApplicationController
  # POST /solves — client uploads an .lp file, we hand it to Quicopt.
  def create
    lp_bytes = params.require(:lp).read
    job_id   = QUICOPT.submit_job(lp_bytes, solver: "quicopt", gzip: true)
    solve    = Solve.create!(job_id: job_id, state: "submitted")
    PollSolveJob.set(wait: 2.seconds).perform_later(solve.id)
    render json: { solve_id: solve.id, job_id: job_id }, status: :accepted
  end

  # GET /solves/:id — client polls for completion.
  def show
    solve = Solve.find(params[:id])
    render json: solve.as_json
  end
end
```

ActiveJob:

```ruby
# app/jobs/poll_solve_job.rb
class PollSolveJob < ApplicationJob
  queue_as :default
  retry_on QuicoptClient::TimeoutError, wait: 5.seconds, attempts: 10

  def perform(solve_id)
    solve  = Solve.find(solve_id)
    status = QUICOPT.get_status(solve.job_id)

    case status["status"]
    when "queued", "running"
      # Re-enqueue: the server doesn't push; we pull.
      self.class.set(wait: 5.seconds).perform_later(solve_id)
    when "done"
      result = QUICOPT.get_result(solve.job_id)
      solve.update!(
        state:     "done",
        objective: result["objective"],
        solution:  result["solution"],
      )
    when "failed"
      solve.update!(state: "failed", error_message: status["error"])
    end
  end
end
```

Smoke test the whole pipeline:

```sh
bin/rails runner 'SolvesController.new.tap { _1.params = ActionController::Parameters.new(lp: StringIO.new(File.read("tiny.lp"))); _1.create }'
```

### 6c. Job cleanup

Optimization results accumulate on the server side. If you're submitting
many jobs, delete them when you're done with the result:

```ruby
QUICOPT.delete_job(solve.job_id)   # returns nil; 404 becomes HTTPError
```

A nightly cleanup job against `Solve` records older than N days is a
reasonable pattern.

---

## 7. API reference

| Method                                                  | HTTP                         | Returns                                     |
| ------------------------------------------------------- | ---------------------------- | ------------------------------------------- |
| `Client.new(url, username:, password:)`                 | —                            | `Client`                                    |
| `Client.new(url, token:)`                               | —                            | `Client` (bearer mode)                      |
| `submit_job(bytes, **opts)`                             | `POST /v1/jobs`              | `String` (job_id)                           |
| `submit_file(path, format: nil, **opts)`                | `POST /v1/jobs`              | `String` (job_id; format inferred from ext) |
| `get_status(job_id)`                                    | `GET  /v1/jobs/:id`          | `Hash` (see §7b)                            |
| `get_result(job_id)`                                    | `GET  /v1/jobs/:id/result`   | `Hash` (see §7b)                            |
| `get_log(job_id)`                                       | `GET  /v1/jobs/:id/log`      | `String`                                    |
| `delete_job(job_id)`                                    | `DELETE /v1/jobs/:id`        | `nil`                                       |
| `wait_for_job(job_id, poll: 1.0, timeout: 600.0)`       | polls `get_status`           | `Hash` (final status)                       |
| `solve(bytes, poll: 1.0, timeout: 600.0, **opts)`       | `submit_job` → wait → result | `Hash` (see §7b)                            |

All returned hashes have **string keys** (values come straight from
`JSON.parse`). Rails developers reflexively reach for symbol keys —
don't. Write `out["job_id"]`, not `out[:job_id]`.

### 7a. Options forwarded to the server

Any keyword argument you pass to `submit_job` / `submit_file` / `solve`
beyond the ones named below is forwarded verbatim to the server as a URL
query parameter.

| Option               | Type    | Default   | Notes                                                              |
| -------------------- | ------- | --------- | ------------------------------------------------------------------ |
| `format:`            | String  | `"lp"`    | Problem format tag. Only `"lp"` is accepted today.                 |
| `solver:`            | String  | `"highs"` | `"quicopt"` (production) or `"highs"` (generic LP testbed).         |
| `config_version:`    | Integer | `1`       | Config schema version.                                             |
| `gzip:`              | Boolean | `false`   | Client-side gzip of the body. Recommended for LPs larger than ~1 MB. |
| `time_limit_seconds:`| Float   | —         | **HiGHS only.** The server returns 400 if sent with `solver: "quicopt"`. |
| `mip_gap:`           | Float   | —         | HiGHS only.                                                        |
| `threads:`           | Integer | —         | HiGHS only.                                                        |
| `presolve:`          | String  | —         | HiGHS only.                                                        |

`gzip:` and `poll:`/`timeout:` (on `solve` / `wait_for_job`) are handled
client-side and never make it onto the wire.

### 7b. Return shapes

**`get_status` / `wait_for_job`** returns:

```ruby
{
  "job_id"          => "b2f7c3e0-…",
  "status"          => "queued" | "running" | "done" | "failed",
  "submitted_at"    => 1734567890,            # unix seconds
  "started_at"      => 1734567895 | nil,
  "finished_at"     => 1734567932 | nil,
  "solver_log_tail" => "…",                   # last few KB of solver output
  "error"           => "…" | nil,             # only on status "failed"
}
```

**`get_result`** returns:

```ruby
{
  "status"             => "optimal" | "feasible" | "infeasible" | "unbounded" | …,
  "objective"          => Float | nil,
  "solve_time_seconds" => Float,
  "solution"           => { "x1" => 1.0, "x2" => 0.0, … },
}
```

Important distinction: **`status["status"]` is the job lifecycle** (did
the server run the solver?); **`result["status"]` is the solver
outcome** (what did the solver find?). A job can be `"done"` with a
result of `"infeasible"` — the solve completed successfully, the answer
is just "no feasible point exists".

**`solve`** returns the bundle:

```ruby
{
  "job_id" => "b2f7c3e0-…",
  "status" => { …status_object… },
  "result" => { …result_object… },
}
```

---

## 8. Producing an LP from your app

The gem does not build LP files for you. Common sources:

- **OR-Tools MP solver** (Ruby bindings for GLOP/CBC/SCIP):
  `solver.export_model_as_lp_format` returns a string.
- **Pulp / HiGHS / JuMP in a sibling service**: write to file, read the
  bytes.
- **Hand-written LP strings**: fine for small test cases.

If your existing Ruby code builds a MILP with the OR-Tools `cp-sat`
backend, note that CP-SAT does **not** natively emit standard LP. You'll
need a parallel build path against an MP solver (GLOP/CBC/SCIP) to
export. The Quicopt team can advise on this during integration kickoff.

---

## 9. Authentication modes

### 9a. HTTP Basic Auth (production)

```ruby
QuicoptClient::Client.new(url, username: "quicopt", password: "…")
```

The gem precomputes the Base64-encoded `Authorization: Basic …` header
once at construction and reuses it for every request. The header is
never logged.

### 9b. Bearer token (debugging / direct access)

```ruby
QuicoptClient::Client.new(url, token: "…")
```

Use this only in tests or when explicitly instructed by the operator.

Supplying **both** modes or **neither** raises
`QuicoptClient::ArgumentError` synchronously at `Client.new`.

---

## 10. Error handling

Every client-raised exception inherits from `QuicoptClient::Error`, so
you can catch broadly if you want:

```ruby
begin
  QUICOPT.solve(lp_bytes, solver: "quicopt", gzip: true)
rescue QuicoptClient::Error => e
  # all gem-raised errors land here
end
```

Or catch specific classes:

| Class                           | Raised when                                                                                     | `rescue` strategy                                                                  |
| ------------------------------- | ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `QuicoptClient::ArgumentError`  | `Client.new` with bad auth args; `submit_file` with unresolvable format.                        | Programmer error. Fix and re-deploy — don't rescue in production.                  |
| `QuicoptClient::HTTPError`      | Any non-2xx response. `status` and `body` readable.                                             | Inspect `status`: 401 → credentials; 400 → bad options; 413 → body too large.      |
| `QuicoptClient::TimeoutError`   | Connect or read exceeds `open_timeout` / `read_timeout`; `wait_for_job` / `solve` hits `timeout:`. | Typically retry with backoff, or re-enqueue the polling job.                     |
| `QuicoptClient::JobFailedError` | `solve` on a job that finished `"failed"`. `job_id` and `status_object` readable.               | Record `.status_object["error"]` and surface to the user; the LP or solver faulted. |

Example: explicit handling of the common cases:

```ruby
begin
  out = QUICOPT.solve(lp_bytes, solver: "quicopt", gzip: true, timeout: 300)
rescue QuicoptClient::HTTPError => e
  case e.status
  when 400 then raise "invalid request: #{e.body}"
  when 401 then raise "auth failed — check QUICOPT_PASSWORD"
  when 413 then raise "LP too large; try gzip: true"
  else          raise "server error #{e.status}: #{e.body}"
  end
rescue QuicoptClient::JobFailedError => e
  Rails.logger.error("Quicopt job #{e.job_id} failed: #{e.status_object['error']}")
  raise
rescue QuicoptClient::TimeoutError
  # re-enqueue or alert
  raise
end
```

---

## 11. Operational notes

### 11a. Timeouts

Two layers:

- **`open_timeout:` and `read_timeout:`** on `Client.new` cover a single
  HTTP call. Default 10 / 600 seconds. Raise `TimeoutError`.
- **`poll:` / `timeout:`** on `wait_for_job` and `solve` govern the poll
  loop itself. Default 1s poll, 600s overall. Raise `TimeoutError` if
  the job hasn't finished by then.

For production LPs: expect wall times in the tens-of-seconds to
single-minutes range. Set `timeout:` generously (300–600) and poll at
2–5s.

### 11b. Thread safety

`Client` is immutable. The gem opens a fresh TCP+TLS connection per
call and doesn't touch shared state, so one process-wide `QUICOPT`
constant is safe across Puma/Unicorn threads and Sidekiq workers.

### 11c. Retries

The gem does not retry automatically. If you want retry-on-5xx or
retry-on-timeout, layer it above. For background jobs, ActiveJob's
`retry_on` handles this well (see §6b).

### 11d. Payload size & gzip

The server accepts bodies up to 100 MB by default. Anything above ~1 MB
is worth gzipping (`gzip: true`) — realistic production LPs of ~20 MB
compress to ~3 MB.

### 11e. Logging

The gem itself writes nothing to stdout/logger. The request URL + status
are not logged anywhere inside the gem — if you want audit logging,
wrap the `QUICOPT.*` calls in your app.

**A note on what to log.** `HTTPError#body` and `status_object["error"]`
are verbatim strings from the server; the gem does not redact them.
Prefer structured logging of the HTTP status plus a generic message
over dumping the full body, especially if your logs flow to third-party
systems. Similarly, `result["solution"]` and
`status_object["solver_log_tail"]` can be large and carry your
application's internal variable names — treat them as application data,
not as something to emit into arbitrary log drains.

### 11f. Connection pooling

Not used. `Net::HTTP.start` → one request → close. This keeps the code
simple and avoids stale-connection failure modes; performance is
immaterial since solve times dwarf connection overhead.

---

## 12. Troubleshooting

| Symptom                                                           | Likely cause                                           | Fix                                                                         |
| ----------------------------------------------------------------- | ------------------------------------------------------ | --------------------------------------------------------------------------- |
| `HTTPError` with `status: 401`                                    | Bad or missing credentials.                            | Check `QUICOPT_USERNAME` / `QUICOPT_PASSWORD`.                              |
| `HTTPError` with `status: 400, body: "…unknown solver…"`          | Typo in `solver:` or `format:`.                        | Use `"quicopt"` / `"highs"` and `"lp"`.                                      |
| `HTTPError` with `status: 400, body: "…solver 'quicopt' does not accept time_limit_seconds…"` | Passed a HiGHS-only tunable to the production backend.     | Drop the tunable; the production backend ignores those knobs.         |
| `HTTPError` with `status: 413`                                    | LP body exceeds the 100 MB limit.                      | Set `gzip: true`; if still too large, talk to the Quicopt operator.         |
| `HTTPError` with `status: 409` from `get_result`                  | Job hasn't finished; you called `/result` too early.   | Call `wait_for_job` first, or use `solve` for the one-shot pattern.         |
| `TimeoutError` on `solve`                                         | Solve took longer than your `timeout:`.                | Raise `timeout:`. Production solves can legitimately take several minutes on big LPs. |
| `TimeoutError` on a single HTTP call (no job_id yet)              | Network issue between you and the server.              | Check connectivity; raise `read_timeout:` if the body upload is slow.       |
| `JobFailedError` with a `status_object["error"]` message              | The server rejected the job mid-solve. | Report to the Quicopt team with the `job_id`.                               |
| Hash lookup returns `nil` unexpectedly                            | You used a symbol key — keys are **strings**.         | `out["job_id"]`, not `out[:job_id]`.                                        |

If you need to inspect the server-side state for a specific job,
forward the `job_id` to the Quicopt team — they can look it up on their
side.

---

## 13. Versioning

The client contract is versioned independently of the gem. Breaking
changes to the API surface bump the contract major version (currently
**1**) in lockstep with a major version of the gem. Additive changes
(new options, new status codes) happen within minor releases and don't
require your code to change.

Pin to a commit or tag (`ref:` in your Gemfile) if you need strict
reproducibility.

---

## 14. FAQ

**Q. Can I submit multiple jobs concurrently?**
Yes. Each `submit_job` returns immediately with a `job_id`; the server
runs them on its own schedule. The client is thread-safe, so fan-out
from multiple workers works without coordination.

**Q. Is there a free-tier / test endpoint?**
Use `solver: "highs"` against the production URL with small LPs. It
runs the generic HiGHS backend and rejects production-only tunables
cleanly (400), making it ideal for smoke tests.

**Q. Can I cancel a running job?**
Not currently. `delete_job` removes the record after completion but
doesn't interrupt an in-flight solve.

**Q. Does the server retain my LP files?**
Yes, until you call `delete_job` on them. Talk to the operator about
retention policy and ToS if you have compliance constraints.

**Q. Is there a webhook / push model?**
No; the current design is poll-based. See §6b for the standard
polling-from-a-background-job pattern.

---

## 15. Getting help

- Integration questions → the Quicopt team directly.
- Bug reports → `https://github.com/timbode/QuicoptClients/issues`.
- Contract clarifications → [`../CONTRACT.md`](../CONTRACT.md).

When reporting an issue, include:

1. The `job_id` (from `submit_job` or `out["job_id"]`).
2. The full exception class, message, and — for `HTTPError` — the
   `.status` and `.body`.
3. The options you passed to `submit_job` / `solve` (format, solver,
   tunables, gzip).
4. Ruby version and gem version (`QuicoptClient::VERSION`).
