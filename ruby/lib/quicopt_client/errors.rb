# frozen_string_literal: true

module QuicoptClient
  class Error < StandardError; end

  class ArgumentError < Error; end

  class HTTPError < Error
    attr_reader :status, :body

    def initialize(status, body)
      @status = status
      @body   = body
      super("QuicoptClient: HTTP #{status} from server. Body: #{body}")
    end
  end

  class TimeoutError < Error; end

  class JobFailedError < Error
    attr_reader :job_id, :status_object

    def initialize(job_id, status_object)
      @job_id        = job_id
      @status_object = status_object
      err = status_object.is_a?(Hash) ? status_object["error"] : nil
      state = status_object.is_a?(Hash) ? status_object["status"] : "failed"
      super("job #{job_id} #{state}: #{err}")
    end
  end
end
