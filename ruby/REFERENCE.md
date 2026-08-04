# QuicoptClient — Reference

API surface, options, errors, operational notes, troubleshooting, FAQ.

The walk-through (install, credentials, first call, Rails integration) is in
[`USAGE.md`](USAGE.md). The language-agnostic contract every client in this
repo follows is in [`../CONTRACT.md`](../CONTRACT.md).

---

## 1. API surface

| Method                                                  | HTTP                         | Returns                                     |
| ------------------------------------------------------- | ---------------------------- | ------------------------------------------- |
| `Client.new(url, username:, password:)`                 | —                            | `Client`                                    |
| `Client.new(url, token:)`                               | —                            | `Client` (bearer mode)                      |
| `submit_job(bytes, **opts)`                             | `POST /v1/jobs`              | `String` (job_id)                           |
| `submit_file(path, format: nil, **opts)`                | `POST /v1/jobs`              | `String` (job_id; format inferred from ext) |
| `get_status(job_id)`                                    | `GET  /v1/jobs/:id`          | `Hash` (see §1b)                            |
| `get_result(job_id)`                                    | `GET  /v1/jobs/:id/result`   | `Hash` (see §1b)                            |
| `get_log(job_id)`                                       | `GET  /v1/jobs/:id/log`      | `String`                                    |
| `delete_job(job_id)`                                    | `DELETE /v1/jobs/:id`        | `nil`                                       |
| `wait_for_job(job_id, poll: 1.0, timeout: 600.0)`       | polls `get_status`           | `Hash` (final status)                       |
| `solve(bytes, poll: 1.0, timeout: 600.0, **opts)`       | `submit_job` → wait → result | `Hash` (see §1b)                            |

All returned hashes have **string keys** (values come straight from
`JSON.parse`). Rails developers reflexively reach for symbol keys —
don't. Write `out["job_id"]`, not `out[:job_id]`.

### 1a. Options forwarded to the server

Any keyword argument you pass to `submit_job` / `submit_file` / `solve`
beyond the ones named below is forwarded verbatim to the server as a URL
query parameter.

| Option               | Type    | Default   | Notes                                                                                  |
| -------------------- | ------- | --------- | -------------------------------------------------------------------------------------- |
| `format:`            | String  | `"lp"`    | `"binpb"` (CP-SAT `CpModelProto`, binary — preferred), `"textproto"` (the same message as text), or `"lp"` (legacy). |
| `solver:`            | String  | `"highs"` | `"quicopt"` (production; accepts all three formats) or `"highs"` (LP testbed; LP only). |
| `certify:`           | Boolean | `false`   | **`binpb` + `solver: "quicopt"` only.** Also establish optimality; may return a better solution. See §1c. |
| `config_version:`    | Integer | `1`       | Config schema version.                                                                 |
| `gzip:`              | Boolean | `false`   | Client-side gzip of the body. Recommended for problems above ~1 MB.                    |
| `time_limit_seconds:`| Float   | —         | **HiGHS only.** The server returns 400 if sent with `solver: "quicopt"`.               |
| `mip_gap:`           | Float   | —         | HiGHS only.                                                                            |
| `threads:`           | Integer | —         | HiGHS only.                                                                            |
| `presolve:`          | String  | —         | HiGHS only.                                                                            |

`gzip:`, `poll:`, `timeout:` are handled client-side and never make it
onto the wire.

### 1b. Return shapes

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

`status["status"]` is the **job lifecycle** (did the server run the
solver?); `result["status"]` is the **solver outcome** (what did the
solver find?). A job can be `"done"` with a result of `"infeasible"` —
the solve completed successfully, the answer is just "no feasible
point exists".

**`solve`** returns the bundle:

```ruby
{
  "job_id" => "b2f7c3e0-…",
  "status" => { …status_object… },
  "result" => { …result_object… },
}
```

### 1c. The certificate (`certify: true` only)

Jobs submitted with `certify: true` carry an extra key on the result.
It is absent for default-mode jobs, so read it defensively:

```ruby
result["solver_data"]["certificate"]
# => {
#      "certified" => true,   # the returned solution is proven optimal
#      "improved"  => false,  # a better solution was found and returned
#      "seconds"   => 1.25,   # wall time spent on the proof
#    }
```

Two consequences for callers:

- **`improved => true` means the answer changed.** `objective` and
  `solution` are then the better solution, not what the default mode
  would have returned. Code that compares runs across modes should
  read the certificate rather than assume the two agree.
- **Branch on `certified`, never on the key being present.** The
  certificate also comes back with `certified => false` — solution
  intact — when no proof could be obtained. `false` does not mean the
  solution is suboptimal; it means nothing here asserts that it isn't.

The server may add further diagnostic keys. Ignore ones you don't
recognize rather than failing on them.

---

## 2. Producing a problem file

The gem doesn't build problem files for you. Two formats are accepted:

- **`textproto` (the new standard).** A serialized CP-SAT `CpModelProto`
  in protobuf textual form. If you build CP-SAT models with OR-Tools'
  `cp_model`, this is the natural output: in Python,
  `text_format.MessageToString(model.Proto())`. The production
  `quicopt` backend consumes textproto directly — no LP detour
  required.
- **`lp` (legacy).** Standard LP format. Common sources: OR-Tools' MP
  solver (`solver.export_model_as_lp_format`), Pulp / HiGHS / JuMP in
  a sibling service, or hand-written LP for small test cases.

Both formats round-trip through `solver: "quicopt"`. The HiGHS
testbed (`solver: "highs"`) only accepts LP.

---

## 3. Authentication modes

### 3a. HTTP Basic Auth (production)

```ruby
QuicoptClient::Client.new(url, username: "quicopt", password: "…")
```

The gem precomputes the Base64-encoded `Authorization: Basic …` header
once at construction and reuses it for every request. The header is
never logged.

### 3b. Bearer token (debugging / direct access)

```ruby
QuicoptClient::Client.new(url, token: "…")
```

Use this only in tests or when explicitly instructed by the operator.

Supplying **both** modes or **neither** raises
`QuicoptClient::ArgumentError` synchronously at `Client.new`.

---

## 4. Error handling

Every client-raised exception inherits from `QuicoptClient::Error`, so
you can catch broadly:

```ruby
begin
  QUICOPT.solve(bytes, format: "textproto", solver: "quicopt", gzip: true)
rescue QuicoptClient::Error => e
  # all gem-raised errors land here
end
```

Or catch specific classes:

| Class                           | Raised when                                                                                       | `rescue` strategy                                                                  |
| ------------------------------- | ------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `QuicoptClient::ArgumentError`  | `Client.new` with bad auth args; `submit_file` with unresolvable format.                          | Programmer error. Fix and re-deploy — don't rescue in production.                  |
| `QuicoptClient::HTTPError`      | Any non-2xx response. `status` and `body` readable.                                               | Inspect `status`: 401 → credentials; 400 → bad options; 413 → body too large.      |
| `QuicoptClient::TimeoutError`   | Connect or read exceeds `open_timeout` / `read_timeout`; `wait_for_job` / `solve` hits `timeout:`. | Typically retry with backoff, or re-enqueue the polling job.                       |
| `QuicoptClient::JobFailedError` | `solve` on a job that finished `"failed"`. `job_id` and `status_object` readable.                 | Record `.status_object["error"]` and surface to the user; the problem or solver faulted. |

Explicit handling of common cases:

```ruby
begin
  out = QUICOPT.solve(bytes, format: "textproto", solver: "quicopt",
                             gzip: true, timeout: 300)
rescue QuicoptClient::HTTPError => e
  case e.status
  when 400 then raise "invalid request: #{e.body}"
  when 401 then raise "auth failed — check QUICOPT_PASSWORD"
  when 413 then raise "body too large; try gzip: true"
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

## 5. Operational notes

**Timeouts.** Two independent layers. `open_timeout:` / `read_timeout:`
on `Client.new` (defaults 10s / 600s) cover a single HTTP call;
`poll:` / `timeout:` on `wait_for_job` / `solve` (defaults 1s / 600s)
govern the poll loop. Both raise `TimeoutError`. For production
problems set `timeout:` to 300–600 and poll every 2–5s.

**Retries.** The gem doesn't retry. For background jobs, ActiveJob's
`retry_on` handles this well (see [`USAGE.md`](USAGE.md) §6).

**Payload size.** The server accepts bodies up to 100 MB. Gzip
anything above ~1 MB (`gzip: true`); production problems of ~20 MB
typically compress to ~3 MB.

**Logging.** The gem writes nothing to stdout/logger. If you pipe
exceptions into third-party log drains, note that `HTTPError#body`,
`status_object["error"]`, `status_object["solver_log_tail"]`, and
`result["solution"]` are verbatim server/solver output carrying your
application's variable names — treat them as application data, not
generic log payload.

---

## 6. Troubleshooting

| Symptom                                                                                                  | Likely cause                                                  | Fix                                                                                   |
| -------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------- |
| `HTTPError` with `status: 401`                                                                           | Bad or missing credentials.                                   | Check `QUICOPT_USERNAME` / `QUICOPT_PASSWORD`.                                        |
| `HTTPError` with `status: 400, body: "…unknown solver…"`                                                 | Typo in `solver:` or `format:`.                               | Use `"quicopt"` / `"highs"` and `"textproto"` / `"lp"`.                               |
| `HTTPError` with `status: 400` from `solver: "highs"` with a textproto body                              | HiGHS backend received a non-LP problem.                      | HiGHS only accepts LP. Use `solver: "quicopt"` for textproto.                         |
| `HTTPError` with `status: 400, body: "…solver 'quicopt' does not accept time_limit_seconds…"`            | Passed a HiGHS-only tunable to the production backend.        | Drop the tunable; the production backend ignores those knobs.                         |
| `HTTPError` with `status: 413`                                                                           | Body exceeds the 100 MB limit.                                | Set `gzip: true`; if still too large, talk to the Quicopt operator.                   |
| `HTTPError` with `status: 409` from `get_result`                                                         | Job hasn't finished; you called `/result` too early.          | Call `wait_for_job` first, or use `solve` for the one-shot pattern.                   |
| `TimeoutError` on `solve`                                                                                | Solve took longer than your `timeout:`.                       | Raise `timeout:`. Production solves can legitimately take several minutes on big problems. |
| `TimeoutError` on a single HTTP call (no job_id yet)                                                     | Network issue between you and the server.                     | Check connectivity; raise `read_timeout:` if the body upload is slow.                 |
| `JobFailedError` with a `status_object["error"]` message                                                 | The server rejected the job mid-solve.                        | Report to the Quicopt team with the `job_id`.                                         |
| Hash lookup returns `nil` unexpectedly                                                                   | You used a symbol key — keys are **strings**.                 | `out["job_id"]`, not `out[:job_id]`.                                                  |

If you need to inspect the server-side state for a specific job,
forward the `job_id` to the Quicopt team — they can look it up on
their side.

---

## 7. Versioning

The client contract is versioned independently of the gem. Breaking
changes bump the contract major (currently **1**) in lockstep with a
gem major; additive changes (new options, new status codes) happen
within minors. Pin a specific `ref:` in your Gemfile if you need
strict reproducibility.

---

## 8. FAQ

**Is there a test endpoint?** Use `solver: "highs"` against the
production URL with small LPs. It runs a generic HiGHS backend and
rejects production-only tunables cleanly (400).

**Can I cancel a running job?** Not currently. `delete_job` removes
the record after completion but doesn't interrupt an in-flight solve.

**Is there a webhook / push model?** No; the design is poll-based.
See [`USAGE.md`](USAGE.md) §6 for the standard
polling-from-a-background-job pattern.

---

## 9. Getting help

- Integration questions → the Quicopt team directly.
- Bug reports → `https://github.com/timbode/QuicoptClients/issues`
  (once the public repo is live).
- Contract clarifications → [`../CONTRACT.md`](../CONTRACT.md).

When reporting a bug, include the `job_id`, the exception class and
message (for `HTTPError` add `.status` and `.body`), the options you
passed to `submit_job` / `solve`, and `ruby -v` plus
`QuicoptClient::VERSION`.
