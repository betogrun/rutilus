# frozen_string_literal: true

module Rutilus
  class Error < StandardError; end

  # Raised when build-time prerendering cannot safely produce a static file.
  # `path` is the route (or file) involved, `op` the rejected effect, if any.
  class PrerenderError < Error
    attr_reader :path, :op, :status

    def initialize(message = nil, path: nil, op: nil, status: nil)
      super(message)
      @path = path
      @op = op
      @status = status
    end
  end
end
