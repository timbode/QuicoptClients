# frozen_string_literal: true

require_relative "lib/quicopt_client/version"

Gem::Specification.new do |spec|
  spec.name        = "quicopt_client"
  spec.version     = QuicoptClient::VERSION
  spec.authors     = ["Tim Benedikt Bode"]

  spec.summary     = "Ruby client for the Quicopt optimization API."
  spec.description = "Submit LP problems to a Quicopt server, poll for " \
                     "completion, and fetch the solution. Mirrors the " \
                     "language-agnostic client contract shared with the Julia " \
                     "client in the same monorepo."
  spec.homepage    = "https://github.com/timbode/QuicoptClients"

  spec.required_ruby_version = ">= 3.1"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["documentation_uri"] = "#{spec.homepage}/blob/main/ruby/README.md"

  spec.files = Dir[
    "lib/**/*.rb",
    "README.md",
    "USAGE.md",
    "REFERENCE.md",
  ]
  spec.require_paths = ["lib"]

  # base64 was removed from Ruby's default gems in 3.4; declare it explicitly
  # so the gem loads on Ruby >= 3.4 (it's still bundled, just not auto-required).
  spec.add_dependency "base64", "~> 0.2"

  spec.add_development_dependency "minitest", "~> 5.20"
  spec.add_development_dependency "rake",     "~> 13.0"
  spec.add_development_dependency "webmock",  "~> 3.19"
end
