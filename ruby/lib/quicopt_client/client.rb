# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "uri"
require "zlib"

module QuicoptClient
  # HTTP client for a Quicopt server. Immutable after construction: holds the
  # base URL, a pre-built Authorization header, and per-call timeouts. See
  # CONTRACT.md for the full surface.
  class Client
    def initialize(base_url, username: nil, password: nil, token: nil,
                   open_timeout: 10, read_timeout: 600)
      basic_auth = username || password
      if token && basic_auth
        raise ArgumentError, "supply either token: or (username:, password:), not both"
      elsif token
        @auth_header = "Bearer #{token}"
      elsif username && password
        @auth_header = "Basic #{Base64.strict_encode64("#{username}:#{password}")}"
      else
        raise ArgumentError, "supply either token: or (username:, password:)"
      end

      @base_url     = base_url.to_s.sub(%r{/+\z}, "")
      @uri          = URI(@base_url)
      @open_timeout = open_timeout
      @read_timeout = read_timeout
    end

    # Submit a problem and return its job id.
    #
    # +format+ is "lp", "textproto", or "binpb". Prefer "binpb" where available:
    # it is roughly 2.4x smaller on the wire than "textproto" and much cheaper
    # for the server to read. Binary bodies are safe — the problem is written
    # through as bytes and never re-encoded.
    #
    # +certify: true+ (production backend only) selects the certified solve
    # mode; see #solve.
    def submit_job(problem, format: "lp", solver: "highs", gzip: false, **opts)
      body = String(problem).b
      headers = { "Content-Type" => "application/octet-stream" }
      if gzip
        body = Zlib.gzip(body)
        headers["Content-Encoding"] = "gzip"
      end
      query = { "format" => format.to_s, "solver" => solver.to_s }
      opts.each { |k, v| query[k.to_s] = v.to_s }

      response = request(:post, "/v1/jobs", query: query, body: body,
                         headers: headers, expect: 202)
      JSON.parse(response.body).fetch("job_id")
    end

    def submit_file(path, format: nil, **opts)
      fmt = format || File.extname(path).delete(".").downcase
      raise ArgumentError, "cannot infer format; pass format:" if fmt.nil? || fmt.empty?

      submit_job(File.binread(path), format: fmt, **opts)
    end

    def get_status(job_id)
      response = request(:get, "/v1/jobs/#{job_id}", expect: 200)
      JSON.parse(response.body)
    end

    def get_result(job_id)
      response = request(:get, "/v1/jobs/#{job_id}/result", expect: 200)
      JSON.parse(response.body)
    end

    def get_log(job_id)
      response = request(:get, "/v1/jobs/#{job_id}/log", expect: 200)
      response.body.to_s
    end

    def delete_job(job_id)
      request(:delete, "/v1/jobs/#{job_id}", expect: 204)
      nil
    end

    def wait_for_job(job_id, poll: 1.0, timeout: 600.0)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        status = get_status(job_id)
        state = status["status"]
        return status if state == "done" || state == "failed"

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          raise TimeoutError, "wait_for_job(#{job_id}) timed out after #{timeout}s"
        end
        sleep(poll)
      end
    end

    # Submit, wait, and fetch the result in one call.
    #
    # Passing <tt>certify: true</tt> asks the production backend to establish
    # whether the solution it returns is optimal, and to return a better one
    # instead if it finds one. The result then carries a "certificate" with
    # "certified", "improved", and "seconds".
    #
    #   r = client.solve(bytes, format: "binpb", solver: "quicopt",
    #                    certify: true, timeout: 1800.0)
    #   r["result"]["solver_data"]["certificate"]["certified"]
    #
    # Two things to design around. Certified solves are slower, with a wide
    # spread, so the default 600 s +timeout+ can expire while the server is
    # still working — raise it explicitly. And <tt>certify: true</tt> may change
    # the answer: when a better solution is found, "objective" and "solution"
    # are that one. Branch on "certified" rather than on the certificate being
    # present, since it is also returned with <tt>certified => false</tt> when
    # no proof could be obtained.
    def solve(problem, poll: 1.0, timeout: 600.0, **opts)
      job_id = submit_job(problem, **opts)
      status = wait_for_job(job_id, poll: poll, timeout: timeout)
      raise JobFailedError.new(job_id, status) if status["status"] != "done"

      {
        "job_id" => job_id,
        "status" => status,
        "result" => get_result(job_id),
      }
    end

    private

    def request(method, path, query: nil, body: nil, headers: {}, expect:)
      uri = URI.join("#{@base_url}/", path.sub(%r{\A/+}, ""))
      uri.query = URI.encode_www_form(query) if query && !query.empty?

      req = build_request(method, uri, body, headers)
      response = run(uri, req)

      unless response.code.to_i == expect
        raise HTTPError.new(response.code.to_i, response.body.to_s)
      end

      response
    rescue Net::OpenTimeout, Net::ReadTimeout => e
      raise TimeoutError, "QuicoptClient: #{method.upcase} #{path} timed out: #{e.message}"
    end

    def build_request(method, uri, body, headers)
      req_class = case method
                  when :get    then Net::HTTP::Get
                  when :post   then Net::HTTP::Post
                  when :delete then Net::HTTP::Delete
                  else raise ArgumentError, "unsupported HTTP method: #{method}"
                  end
      req = req_class.new(uri)
      req["Authorization"] = @auth_header
      headers.each { |k, v| req[k] = v }
      req.body = body if body
      req
    end

    def run(uri, req)
      Net::HTTP.start(uri.hostname, uri.port,
                      use_ssl: uri.scheme == "https",
                      open_timeout: @open_timeout,
                      read_timeout: @read_timeout) do |http|
        http.request(req)
      end
    end
  end
end
