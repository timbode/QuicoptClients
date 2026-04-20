# QuicoptClients

Customer-facing client libraries for the Quicopt optimization service. One
sub-package per language, all implementing the same API surface defined in
[`CONTRACT.md`](CONTRACT.md).

## Clients

| Language     | Path      | Status  | Install                                                                                                         |
| ------------ | --------- | ------- | --------------------------------------------------------------------------------------------------------------- |
| Julia        | `julia/`  | Working | see [`julia/README.md`](julia/README.md)                                                                        |
| Ruby / Rails | `ruby/`   | Working | see [`ruby/README.md`](ruby/README.md); full usage guide at [`ruby/USAGE.md`](ruby/USAGE.md)                    |

## Why a single repo?

Cross-language consistency is the point. Every language-specific client
must match the contract defined in `CONTRACT.md` — method names, option
keys, return shapes, and error semantics. One repo, one PR evolves the
contract and every implementation together.

## Not in this repo

- **The server.** Lives in a separate, private repository operated by
  the Quicopt team.
- Deployment, auth credentials, solver backends, the problem/result file
  format — all server concerns.

## Contributing a new client

1. Read `CONTRACT.md` end to end.
2. Add `<language>/` with a native package manifest
   (`Project.toml` / `Gemfile` / `pyproject.toml` / …).
3. Implement the contract using idiomatic language style — don't force
   Julia-isms into Ruby, or vice versa.
4. Round-trip tests against a real Quicopt server (credentials provided
   by the team).
5. PR with a line added to the clients table above.

## License

Source-available under the terms in [`LICENSE`](LICENSE). Redistribution,
modification, and derivative works require prior written permission from
the copyright holder (Forschungszentrum Jülich GmbH).
