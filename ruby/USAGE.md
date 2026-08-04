# QuicoptClient — Usage guide

This guide walks a Ruby/Rails developer from zero to a working
optimization round-trip against a Quicopt server. It assumes basic
Bundler and Rails familiarity but no prior knowledge of the Quicopt
stack.

For the one-pager API summary see [`README.md`](README.md). For the
full API surface, options, errors, operational notes, troubleshooting,
and FAQ, see [`REFERENCE.md`](REFERENCE.md).

---

## 1. What you're installing

`quicopt_client` is a Ruby gem that talks to a Quicopt HTTP server.
You hand it an optimization problem — a CP-SAT `CpModelProto`
textproto for the production backend, or an LP for the HiGHS testbed —
it submits the job, polls until the solver is done, and returns the
solution.

The gem is a thin HTTP wrapper. It does **not**:

- build optimization models for you — you bring the problem,
- run a local solver — the server does the work,
- cache results or manage state — each call is a fresh HTTP request.

Runtime dependencies: Ruby standard library only (`net/http`, `json`,
`zlib`, `uri`, `base64`). No ActiveSupport, no Faraday, no Nokogiri.
Drops into both Rails and plain Ruby.

---

## 2. Prerequisites

1. **Ruby 3.1 or newer.** Check with `ruby -v`.
2. **Server URL and credentials**, provided to you out of band:
   - a base URL (for example `https://quicoptapi.pgi.fz-juelich.de`),
   - a username (typically `quicopt`),
   - a password.
3. **A problem your application can produce.** Three formats are
   accepted:
   - **`binpb`** (preferred) — a CP-SAT `CpModelProto` in protobuf
     **binary** form. In `or-tools-ruby`,
     `model.export_to_file("model.binpb")` writes it; any filename not
     ending in `.txt` or `.textproto` selects binary. About 2.4×
     smaller on the wire than textproto and much cheaper for the
     server to read, so prefer it wherever you can emit it.
   - **`textproto`** — the same message in protobuf textual form, e.g.
     from `model.to_s` (`or-tools-ruby`) or
     `text_format.MessageToString(model.Proto())` (Python OR-Tools).
   - **`lp`** (legacy) — standard LP format. Use this for one-shot
     LPs, hand-written test cases, or piping output from an MP solver
     (GLOP/CBC/SCIP, Pulp, JuMP, …).

   The HiGHS testbed (`solver: "highs"`) accepts LP only.

---

## 3. Installation

Add the gem to your Gemfile:

```ruby
# Gemfile
gem "quicopt_client",
    git:  "https://github.com/timbode/QuicoptClients",
    glob: "ruby/*.gemspec"
```

The `glob:` option points Bundler at the gemspec inside the
monorepo's `ruby/` subdirectory. Then:

```sh
bundle install
```

To pin a specific commit for reproducibility, add `ref: "abcdef1"`.

---

## 4. Configuring credentials

Never hardcode the password. Pick whichever mechanism your app
already uses; the gem only cares that strings reach `Client.new`.

### 4a. Environment variables

```sh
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

In the initializer (§6a) swap `ENV.fetch(...)` for
`Rails.application.credentials.quicopt.fetch(...)`.

For ops-managed secrets (Vault, AWS Secrets Manager, …), pull values
the same way you would for any other service.

---

## 5. First round-trip

### 5a. Submitting a model (production path)

The canonical production call: hand a CP-SAT `CpModelProto` to the
`quicopt` backend. Binary (`binpb`) is preferred; `textproto` works
identically, just larger.

```ruby
require "quicopt_client"

client = QuicoptClient::Client.new(
  ENV.fetch("QUICOPT_BASE_URL"),
  username: ENV.fetch("QUICOPT_USERNAME"),
  password: ENV.fetch("QUICOPT_PASSWORD"),
)

# Blocking one-shot: submit, wait for the solver, fetch the result.
out = client.solve(File.binread("model.binpb"),
                   format:  "binpb",
                   solver:  "quicopt",
                   gzip:    true,
                   timeout: 600)

out["result"]["status"]          # => "optimal" | "infeasible" | ...
out["result"]["objective"]       # => Float
out["result"]["solution"]["x1"]  # => variable value, keyed by name
```

Read the file with `File.binread`, not `File.read` — `binpb` is
binary, and reading it as text will corrupt it.

If you'd rather have the gem read the file and infer `format:` from
the extension, use `submit_file`:

```ruby
job_id = client.submit_file("model.binpb", solver: "quicopt", gzip: true)
status = client.wait_for_job(job_id, timeout: 600)
result = client.get_result(job_id)
```

`gzip: true` is recommended for anything above ~1 MB; production
problems typically compress ~7×.

**Don't call `solve` or `wait_for_job` from inside a Rails request.**
Production solves take seconds to minutes — you'll tie up a Puma
worker and hit proxy timeouts. The Rails pattern is in §6.

### 5b. Asking for a proof (`certify: true`)

By default `solve` returns as soon as there's an answer. Pass
`certify: true` and the server additionally establishes whether that
answer is **optimal**, and returns a better one instead if it finds
one.

```ruby
out = client.solve(File.binread("model.binpb"),
                   format:  "binpb",
                   solver:  "quicopt",
                   certify: true,
                   gzip:    true,
                   timeout: 1800)

cert = out["result"]["solver_data"]["certificate"]
cert["certified"]   # => true — proven optimal
cert["improved"]    # => true if this beat the default mode's answer
cert["seconds"]     # => wall time spent on the proof
```

Certification usually finishes in seconds. The longer `timeout:` is
headroom for the occasional hard instance, not an expectation.

`certify:` requires `format: "binpb"` — the server returns 400 if you
pass it with `textproto` or `lp`.

### 5c. Quick connectivity check (LP via HiGHS)

Before integrating, confirm credentials and network with a tiny LP
against the HiGHS backend. It avoids needing a real CP-SAT model and
solves in milliseconds.

```ruby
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

out = client.solve(TINY_LP, solver: "highs", poll: 0.5, timeout: 30)
out["status"]["status"]       # => "done"
out["result"]["status"]       # => "optimal"
out["result"]["objective"]    # => 7.0
out["result"]["solution"]     # => {"x1" => 1.0, "x2" => 3.0}
```

If that round-trips, your credentials are correct, the network path
works, and the gem is loaded.

LP problems also work against `solver: "quicopt"` if you have
existing LP-shaped models — just swap the solver tag.

---

## 6. Production integration in a Rails app

The recommended pattern is **non-blocking**: the controller submits
the job and returns immediately; an ActiveJob (Sidekiq, GoodJob,
Resque, whatever you use) polls for completion and persists the
result.

### 6a. Initializer

```ruby
# config/initializers/quicopt.rb
require "quicopt_client"

QUICOPT = QuicoptClient::Client.new(
  ENV.fetch("QUICOPT_BASE_URL"),
  username:     ENV.fetch("QUICOPT_USERNAME"),
  password:     ENV.fetch("QUICOPT_PASSWORD"),
  open_timeout: 10,    # seconds to establish TCP + TLS
  read_timeout: 600,   # seconds for a single HTTP call (covers a multi-MB upload)
)
```

`Client` is immutable after construction. Each method call opens a
fresh HTTP connection, so a single process-wide constant is
thread-safe — no pooling needed.

### 6b. Migration, model, controller, job

```ruby
# db/migrate/2026xxxxxxxxxx_create_solves.rb
class CreateSolves < ActiveRecord::Migration[7.1]
  def change
    create_table :solves do |t|
      t.string  :job_id,        null: false, index: { unique: true }
      t.string  :state,         null: false, default: "submitted"
      t.float   :objective
      t.jsonb   :solution
      t.string  :error_message
      t.timestamps
    end
  end
end
```

```ruby
# app/models/solve.rb
class Solve < ApplicationRecord
  STATES = %w[submitted done failed].freeze
  validates :state, inclusion: { in: STATES }
end
```

```ruby
# app/controllers/solves_controller.rb
class SolvesController < ApplicationController
  # POST /solves — client uploads a .textproto file.
  def create
    bytes  = params.require(:problem).read
    job_id = QUICOPT.submit_job(bytes,
                                format: "textproto",
                                solver: "quicopt",
                                gzip:   true)
    solve  = Solve.create!(job_id: job_id, state: "submitted")
    PollSolveJob.set(wait: 2.seconds).perform_later(solve.id)
    render json: { solve_id: solve.id, job_id: job_id }, status: :accepted
  end

  # GET /solves/:id — client polls for completion.
  def show
    render json: Solve.find(params[:id]).as_json
  end
end
```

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
      self.class.set(wait: 5.seconds).perform_later(solve_id)
    when "done"
      result = QUICOPT.get_result(solve.job_id)
      solve.update!(state:     "done",
                    objective: result["objective"],
                    solution:  result["solution"])
    when "failed"
      solve.update!(state: "failed", error_message: status["error"])
    end
  end
end
```

### 6c. Cleanup

Results accumulate on the server side. Delete each job after you've
persisted what you need:

```ruby
QUICOPT.delete_job(solve.job_id)   # 404 raises HTTPError
```

A nightly job that deletes `Solve` records older than N days is a
reasonable pattern.

---

For the full API surface, options table, error classes, ops notes,
troubleshooting, and FAQ, see [`REFERENCE.md`](REFERENCE.md).
