# frozen_string_literal: true

require "minitest/autorun"
require "webmock/minitest"
require "base64"
require "json"
require "tempfile"
require "zlib"

require "quicopt_client"

class TestQuicoptClient < Minitest::Test
  BASE_URL = "http://quicopt.test"

  def setup
    WebMock.disable_net_connect!
  end

  def teardown
    WebMock.reset!
  end

  # --- Construction / auth --------------------------------------------------

  def test_requires_some_auth
    assert_raises(QuicoptClient::ArgumentError) do
      QuicoptClient::Client.new(BASE_URL)
    end
  end

  def test_rejects_both_auth_modes
    assert_raises(QuicoptClient::ArgumentError) do
      QuicoptClient::Client.new(BASE_URL, token: "t", username: "u", password: "p")
    end
  end

  def test_accepts_bearer_token
    c = QuicoptClient::Client.new(BASE_URL, token: "abc")
    stub = stub_request(:get, "#{BASE_URL}/v1/jobs/JID")
           .with(headers: { "Authorization" => "Bearer abc" })
           .to_return(status: 200, body: '{"job_id":"JID","status":"done"}')
    c.get_status("JID")
    assert_requested(stub)
  end

  def test_accepts_basic_auth
    c = QuicoptClient::Client.new(BASE_URL, username: "quicopt", password: "s3cret")
    expected = "Basic #{Base64.strict_encode64('quicopt:s3cret')}"
    stub = stub_request(:get, "#{BASE_URL}/v1/jobs/JID")
           .with(headers: { "Authorization" => expected })
           .to_return(status: 200, body: '{"job_id":"JID","status":"done"}')
    c.get_status("JID")
    assert_requested(stub)
  end

  def test_tolerates_trailing_slashes_in_base_url
    c = QuicoptClient::Client.new("#{BASE_URL}///", token: "t")
    stub = stub_request(:get, "#{BASE_URL}/v1/jobs/JID").to_return(
      status: 200, body: '{"job_id":"JID","status":"done"}',
    )
    c.get_status("JID")
    assert_requested(stub)
  end

  # --- submit_job -----------------------------------------------------------

  def test_submit_job_passes_format_and_solver_as_query
    c = client
    stub = stub_request(:post, "#{BASE_URL}/v1/jobs")
           .with(query: { "format" => "lp", "solver" => "highs" },
                 body: "minimize obj: x\nsubject to\n c1: x >= 0\nend\n")
           .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    job_id = c.submit_job("minimize obj: x\nsubject to\n c1: x >= 0\nend\n")
    assert_equal "JID", job_id
    assert_requested(stub)
  end

  def test_submit_job_forwards_unknown_kwargs_as_query_params
    c = client
    stub = stub_request(:post, "#{BASE_URL}/v1/jobs")
           .with(query: hash_including("config_version" => "2",
                                       "time_limit_seconds" => "30"))
           .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    c.submit_job("x", config_version: 2, time_limit_seconds: 30)
    assert_requested(stub)
  end

  def test_submit_job_gzip_compresses_and_sets_header
    c = client
    captured = nil
    stub = stub_request(:post, %r{/v1/jobs\?})
           .with(headers: { "Content-Encoding" => "gzip" }) { |req|
             captured = req.body
             true
           }
           .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    c.submit_job("hello world", gzip: true)
    assert_requested(stub)
    refute_nil captured
    assert_equal "hello world", Zlib.gunzip(captured)
  end

  def test_submit_job_raises_on_non_202
    c = client
    stub_request(:post, %r{/v1/jobs\?})
      .to_return(status: 400, body: '{"error":"bad solver"}')
    err = assert_raises(QuicoptClient::HTTPError) { c.submit_job("x") }
    assert_equal 400, err.status
    assert_match(/bad solver/, err.body)
    assert_match(/HTTP 400/, err.message)
  end

  # --- submit_file ----------------------------------------------------------

  def test_submit_file_infers_format_from_extension
    c = client
    Tempfile.create(["problem", ".lp"]) do |f|
      f.binmode
      f.write("minimize obj: x\nend\n")
      f.close
      stub_request(:post, "#{BASE_URL}/v1/jobs")
        .with(query: { "format" => "lp", "solver" => "highs" })
        .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
      c.submit_file(f.path)
    end
  end

  def test_submit_file_infers_textproto_format
    c = client
    Tempfile.create(["problem", ".textproto"]) do |f|
      f.binmode
      f.write("variables { name: \"x\" domain: 0 domain: 1 }\n")
      f.close
      stub_request(:post, "#{BASE_URL}/v1/jobs")
        .with(query: { "format" => "textproto", "solver" => "highs" })
        .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
      c.submit_file(f.path)
    end
  end

  def test_submit_file_infers_binpb_format
    c = client
    Tempfile.create(["problem", ".binpb"]) do |f|
      f.binmode
      f.write("\x12\x1d\x0a\x17".b)
      f.close
      stub_request(:post, "#{BASE_URL}/v1/jobs")
        .with(query: { "format" => "binpb", "solver" => "quicopt" })
        .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
      c.submit_file(f.path, solver: "quicopt")
    end
  end

  def test_submit_job_forwards_certify
    c = client
    stub = stub_request(:post, "#{BASE_URL}/v1/jobs")
           .with(query: { "format" => "binpb", "solver" => "quicopt",
                          "certify" => "true" })
           .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    c.submit_job("x", format: "binpb", solver: "quicopt", certify: true)
    assert_requested(stub)
  end

  def test_binary_body_survives_round_trip
    # A binpb body is not text. Any UTF-8 round trip inside the client would
    # corrupt it, and these are exactly the bytes that would show it.
    c = client
    payload = "\x12\x00\xff\x80\x7f\x0a\xc3\x28".b
    stub = stub_request(:post, "#{BASE_URL}/v1/jobs")
           .with(query: { "format" => "binpb", "solver" => "quicopt" },
                 body: payload)
           .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    c.submit_job(payload, format: "binpb", solver: "quicopt")
    assert_requested(stub)
  end

  def test_certificate_passes_through_on_result
    c = client
    body = {
      "status" => "optimal", "objective" => 42.0, "solution" => { "x" => 1.0 },
      "solver_data" => {
        "certificate" => { "certified" => true, "improved" => false,
                           "seconds" => 1.25 },
      },
    }.to_json
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID/result")
      .to_return(status: 200, body: body)
    cert = c.get_result("JID")["solver_data"]["certificate"]
    assert_equal true, cert["certified"]
    assert_equal false, cert["improved"]
    assert_in_delta 1.25, cert["seconds"]
  end

  def test_submit_file_raises_when_format_cannot_be_inferred
    c = client
    Tempfile.create(["problem", ""]) do |f|
      f.close
      assert_raises(QuicoptClient::ArgumentError) { c.submit_file(f.path) }
    end
  end

  # --- get_status / get_result / get_log / delete_job -----------------------

  def test_get_status_parses_json_with_string_keys
    c = client
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID").to_return(
      status: 200, body: '{"job_id":"JID","status":"running","submitted_at":1}',
    )
    status = c.get_status("JID")
    assert_equal "running", status["status"]
    assert_kind_of String, status.keys.first
    refute status.key?(:status)
  end

  def test_get_result_on_200
    c = client
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID/result").to_return(
      status: 200,
      body: '{"status":"optimal","objective":1.5,"solution":{"x":1.0}}',
    )
    r = c.get_result("JID")
    assert_equal "optimal", r["status"]
    assert_equal 1.5,       r["objective"]
    assert_equal 1.0,       r["solution"]["x"]
  end

  def test_get_log_returns_string
    c = client
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID/log").to_return(
      status: 200, body: "solve time: 0.1s\nobj: 1.5",
    )
    assert_equal "solve time: 0.1s\nobj: 1.5", c.get_log("JID")
  end

  def test_delete_job_returns_nil_on_204
    c = client
    stub_request(:delete, "#{BASE_URL}/v1/jobs/JID").to_return(status: 204)
    assert_nil c.delete_job("JID")
  end

  def test_delete_job_raises_on_non_204
    c = client
    stub_request(:delete, "#{BASE_URL}/v1/jobs/JID").to_return(status: 404, body: "not found")
    err = assert_raises(QuicoptClient::HTTPError) { c.delete_job("JID") }
    assert_equal 404, err.status
  end

  # --- wait_for_job ---------------------------------------------------------

  def test_wait_for_job_returns_on_done
    c = client
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID")
      .to_return({ status: 200, body: '{"job_id":"JID","status":"running"}' },
                 { status: 200, body: '{"job_id":"JID","status":"done"}' })
    status = c.wait_for_job("JID", poll: 0, timeout: 5)
    assert_equal "done", status["status"]
  end

  def test_wait_for_job_returns_on_failed_without_raising
    c = client
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID").to_return(
      status: 200,
      body: '{"job_id":"JID","status":"failed","error":"boom"}',
    )
    status = c.wait_for_job("JID", poll: 0, timeout: 5)
    assert_equal "failed", status["status"]
    assert_equal "boom",   status["error"]
  end

  def test_wait_for_job_times_out
    c = client
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID").to_return(
      status: 200, body: '{"job_id":"JID","status":"running"}',
    )
    assert_raises(QuicoptClient::TimeoutError) do
      c.wait_for_job("JID", poll: 0.01, timeout: 0.05)
    end
  end

  # --- solve ----------------------------------------------------------------

  def test_solve_happy_path
    c = client
    stub_request(:post, %r{/v1/jobs\?})
      .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID")
      .to_return(status: 200, body: '{"job_id":"JID","status":"done"}')
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID/result")
      .to_return(status: 200,
                 body: '{"status":"optimal","objective":2.0,"solution":{"x":1.0}}')

    out = c.solve("x", poll: 0, timeout: 5)
    assert_equal "JID",     out["job_id"]
    assert_equal "done",    out["status"]["status"]
    assert_equal "optimal", out["result"]["status"]
  end

  def test_solve_raises_job_failed_error_on_failed_job
    c = client
    stub_request(:post, %r{/v1/jobs\?})
      .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID")
      .to_return(status: 200,
                 body: '{"job_id":"JID","status":"failed","error":"oom"}')

    err = assert_raises(QuicoptClient::JobFailedError) do
      c.solve("x", poll: 0, timeout: 5)
    end
    assert_equal "JID", err.job_id
    assert_equal "failed", err.status_object["status"]
    assert_match(/oom/, err.message)
  end

  def test_solve_does_not_raise_on_infeasible_result
    # A feasibility-infeasible LP is still a successfully-solved job: the
    # server reports status="done" and result.status="infeasible". We must
    # return it, not raise.
    c = client
    stub_request(:post, %r{/v1/jobs\?})
      .to_return(status: 202, body: '{"job_id":"JID","status":"queued"}')
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID")
      .to_return(status: 200, body: '{"job_id":"JID","status":"done"}')
    stub_request(:get, "#{BASE_URL}/v1/jobs/JID/result")
      .to_return(status: 200, body: '{"status":"infeasible","objective":null,"solution":{}}')

    out = c.solve("x", poll: 0, timeout: 5)
    assert_equal "infeasible", out["result"]["status"]
  end

  private

  def client
    QuicoptClient::Client.new(BASE_URL, token: "t")
  end
end
