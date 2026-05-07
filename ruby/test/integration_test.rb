# frozen_string_literal: true

# Integration tests against a live QuicoptAPI server.
#
# Gated on environment. Set:
#   QUICOPT_TEST_BASE_URL=https://quicoptapi.pgi.fz-juelich.de
#   QUICOPT_TEST_USERNAME=quicopt
#   QUICOPT_TEST_PASSWORD=...
# (Or QUICOPT_TEST_TOKEN=... for direct bearer auth.)
#
# If any required env var is missing the whole file is silently skipped.

base_url = ENV["QUICOPT_TEST_BASE_URL"]
username = ENV["QUICOPT_TEST_USERNAME"]
password = ENV["QUICOPT_TEST_PASSWORD"]
token    = ENV["QUICOPT_TEST_TOKEN"]

if base_url.nil? || base_url.empty? || (token.nil? && (username.nil? || password.nil?))
  warn "[integration] QUICOPT_TEST_BASE_URL + auth not set; skipping integration tests"
  return
end

require "minitest/autorun"
require "webmock/minitest"
require "quicopt_client"

class IntegrationTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def setup
    # Integration tests need real network access; disable WebMock.
    WebMock.allow_net_connect!
  end

  def teardown
    WebMock.disable_net_connect!
  end

  def test_round_trip_tiny_lp_with_highs
    out = client.solve(File.binread(File.join(FIXTURES, "tiny.lp")),
                       solver: "highs", time_limit_seconds: 30,
                       poll: 0.5, timeout: 60)
    assert_equal "done",    out["status"]["status"]
    assert_equal "optimal", out["result"]["status"]
    assert_in_delta 7.0, out["result"]["objective"], 1e-6
    client.delete_job(out["job_id"])
  end

  def test_round_trip_infeasible_lp
    out = client.solve(File.binread(File.join(FIXTURES, "infeasible.lp")),
                       solver: "highs", time_limit_seconds: 30,
                       poll: 0.5, timeout: 60)
    assert_equal "done", out["status"]["status"]
    # Server status for infeasible LPs is "infeasible"; the solve completed
    # successfully, just with a negative feasibility answer.
    assert_equal "infeasible", out["result"]["status"]
    client.delete_job(out["job_id"])
  end

  def test_bad_solver_returns_http_error
    err = assert_raises(QuicoptClient::HTTPError) do
      client.submit_job("minimize obj: x\nend\n", solver: "does_not_exist")
    end
    assert_equal 400, err.status
  end

  def test_submit_file_infers_lp_format
    out = client.solve(File.binread(File.join(FIXTURES, "tiny.lp")),
                       solver: "highs", poll: 0.5, timeout: 60)
    assert_equal "done", out["status"]["status"]
    client.delete_job(out["job_id"])
  end

  def test_round_trip_tiny_textproto_with_highs
    out = client.solve(File.binread(File.join(FIXTURES, "tiny.textproto")),
                       format: "textproto", solver: "highs",
                       poll: 0.5, timeout: 60)
    assert_equal "done",    out["status"]["status"]
    assert_equal "optimal", out["result"]["status"]
    assert_in_delta 3.0, out["result"]["objective"], 1e-6
    assert_in_delta 3.0, out["result"]["solution"]["x"], 1e-6
    assert_in_delta 0.0, out["result"]["solution"]["y"], 1e-6
    client.delete_job(out["job_id"])
  end

  private

  def client
    @client ||= if ENV["QUICOPT_TEST_TOKEN"]
                  QuicoptClient::Client.new(
                    ENV.fetch("QUICOPT_TEST_BASE_URL"),
                    token: ENV.fetch("QUICOPT_TEST_TOKEN"),
                  )
                else
                  QuicoptClient::Client.new(
                    ENV.fetch("QUICOPT_TEST_BASE_URL"),
                    username: ENV.fetch("QUICOPT_TEST_USERNAME"),
                    password: ENV.fetch("QUICOPT_TEST_PASSWORD"),
                  )
                end
  end
end
