# QuicoptClient — shared API contract

Every client library in this repo (Julia today, Rails next, others later) MUST
expose the surface below. The goal is that a developer who knows one client
can pick up another by swapping syntax, not by re-learning concepts.

This document is the single source of truth for the client-side ergonomics.
The wire protocol itself lives with the server (`QuicoptAPI`) — this spec
describes the library that wraps it, not the HTTP surface.

## 1. Construction

```
Client(base_url, auth)
```

- `base_url` — e.g. `"https://quicoptapi.pgi.fz-juelich.de"`. Trailing slashes
  are tolerated.
- `auth` — either:
  - `{username, password}` (HTTP Basic Auth — production mode), or
  - `{token}` (Bearer — direct-to-API, for tests and debugging).
- Supplying neither or both must raise a language-idiomatic argument error at
  construction time.

## 2. Non-blocking operations

Each returns as soon as the corresponding HTTP call completes. Raise a
language-idiomatic error on any non-2xx response; the error message must
include the HTTP status and response body.

| Method                                | Expected HTTP status | Returns                         |
|---------------------------------------|----------------------|---------------------------------|
| `submit_job(problem, options)`        | 202                  | `job_id` (string)               |
| `submit_file(path, options)`          | 202                  | `job_id` (string)               |
| `get_status(job_id)`                  | 200                  | `status_object` (see §5)        |
| `get_result(job_id)`                  | 200                  | `result_object` (see §5)        |
| `get_log(job_id)`                     | 200                  | log text (string)               |
| `delete_job(job_id)`                  | 204                  | nothing / `nil` / `None`        |

- `submit_job` accepts raw bytes or an in-memory string (problem contents).
- `submit_file` reads a path and infers `format` from the file extension when
  not explicitly supplied (`.lp` → `"lp"`, `.textproto` → `"textproto"`,
  `.binpb` → `"binpb"`).
- Bodies may be binary. Clients must not assume the problem is text — `"binpb"`
  is a binary format, and a client that decodes bodies as UTF-8 will corrupt it.

## 3. Blocking / convenience

```
wait_for_job(job_id, poll = 1.0, timeout = 600.0) -> status_object
```
Polls `get_status` every `poll` seconds until `status` is `"done"` or
`"failed"`. Raises on timeout.

```
solve(problem, options) -> { job_id, status, result }
```
Convenience wrapper: `submit_job` → `wait_for_job` → `get_result`. Raises if
the job ends `"failed"`; raises on `wait_for_job` timeout.

## 4. Options

Any option passed to `submit_job` / `submit_file` / `solve` beyond the
recognized set is forwarded to the server as a query parameter. Recognized
keys (all optional unless noted):

| Option               | Type    | Default  | Notes                                    |
|----------------------|---------|----------|------------------------------------------|
| `format`             | string  | `"lp"`   | Problem format tag — `"lp"`, `"textproto"` (`CpModelProto` in protobuf textual form), or `"binpb"` (the same message in protobuf binary form). `"binpb"` is preferred where available: it is ~2.4× smaller on the wire and much cheaper for the server to read. |
| `solver`             | string  | `"highs"`| Backend tag; currently `"quicopt"` (the production backend) or `"highs"` (generic LP testbed). Default is language-idiomatic and exists for backward compatibility — customers solving production LPs pass `"quicopt"` explicitly. Note that the tag `"quicopt"` shares its spelling with the brand name of the service; if additional first-party production-class backends are added later, the tag may need to be disambiguated. |
| `config_version`     | int     | `1`      | Config schema version                    |
| `certify`            | bool    | `false`  | Requires `solver = "quicopt"` **and** `format = "binpb"`; the server rejects other combinations with 400. Selects the solve **mode** rather than tuning a solver — see §4.1. |
| `time_limit_seconds` | float   | —        | HiGHS-only tunable; server rejects when `solver != "highs"`. |
| `threads`            | int     | —        | HiGHS-only tunable; server rejects when `solver != "highs"`. |
| `mip_gap`            | float   | —        | HiGHS-only tunable; server rejects when `solver != "highs"`. |
| `presolve`           | string  | —        | HiGHS-only tunable; server rejects when `solver != "highs"`. |
| `gzip`               | bool    | `false`  | Client-side body compression (sets `Content-Encoding: gzip`). Strongly recommended for large LPs; production LPs of ~20 MB compress to ~3 MB. |

Tunables beyond `config_version` are **solver-specific**. Clients forward
unrecognized keys unchanged; validation is the server's responsibility. A bad
combination surfaces as a non-2xx response and must propagate (see §6).

### 4.1 Solve modes — `certify`

`certify` chooses between two modes. Clients pass it through; they do not
interpret it. It requires `format = "binpb"` — the server returns 400 for any
other format rather than accepting the request and quietly skipping the proof.

- **`certify = false` (default)** — the fast mode. Returns a solution and its
  objective as soon as they are available. This is the mode to use when an
  answer is wanted promptly and per-call latency matters.
- **`certify = true`** — additionally establishes whether the returned solution
  is **optimal**, and returns a better solution instead if one exists. The
  result carries a `certificate` (see §5).

Two consequences worth designing around:

1. **It is slower**, and the spread is wide — from well under a second to
   minutes on hard instances. `solve` and `wait_for_job` default to a 600 s
   timeout, which a certified solve can exceed; pass a longer `timeout`
   explicitly when using this mode. The server applies its own cap
   independently of the client's.
2. **`certify = true` may change the answer.** When a better solution is found,
   `objective` and `solution` are that better solution, not the one the fast
   mode would have returned. Callers that compare runs across modes should read
   `certificate` rather than assume the two agree.

A certificate is not a guarantee that one was produced: certification can be
unavailable or hit its limit, in which case the fast solution is still returned
with `certified = false`. Treat `certified` as the thing to branch on, never
the presence of the `certificate` key.

## 5. Return shapes

Keys are strings in all languages. Field values are passed through from the
server unchanged.

`status_object` (from `get_status`, `wait_for_job`):
```
{
  job_id:          string,
  status:          "queued" | "running" | "done" | "failed",
  submitted_at:    int (unix seconds),
  started_at:      int | null,
  finished_at:     int | null,
  solver_log_tail: string,
  error:           string | null,
}
```

`result_object` (from `get_result`):
```
{
  status:    "optimal" | "infeasible" | "unbounded" | ...,
  objective: float,
  solution:  { <variable_name>: float, ... },
}
```

When the job was submitted with `certify = true`, the result additionally
carries a certificate. It is absent for fast-mode jobs, so read it defensively:

```
certificate: {
  certified: bool,     # the returned solution is proven optimal
  improved:  bool,     # a better solution than the fast mode's was found and returned
  seconds:   float,    # wall time spent on certification alone
}
```

`certified = false` means no proof was obtained — the solution may still be
optimal, but nothing here asserts it. The server may include further
diagnostic fields; clients must ignore keys they do not recognize rather than
fail on them.

Each language can lean on native types (NamedTuple/Hash/Dict) as long as these
keys and semantics are preserved.

## 6. Error semantics

- Non-2xx HTTP response → raise with HTTP status + response body.
- `wait_for_job` timeout → raise.
- `solve` on a job that ends `"failed"` → raise, including the server-reported
  error string when available.
- `Client` construction with bad auth inputs → raise immediately, before any
  network call.

## 7. Versioning

This contract version is **1**. Breaking changes bump the major version and
are coordinated across all clients in the same commit.
