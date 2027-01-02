# frozen_string_literal: true

module Rubik
  module LLM
    # Class-name fragments that mark an exception as a transport-level
    # hiccup worth retrying. Matching is by NAME, not class identity:
    # name matching survives Ruby version moves (the Timeout::Error
    # family) and anonymous/subclassed wrappers without loading concrete
    # classes (#681), and one fragment ("Socket") covers SocketError
    # together with the raw socket Errno shapes. "SSLError" covers only
    # OpenSSL::SSL::SSLError and its subclasses (TLS handshake failures wrapped in a
    # non-transient ClientError by streaming.rb, #1388), leaving cert,
    # key and cipher OpenSSL errors permanent.
    TRANSIENT_ERROR_NAMES = [
      "Timeout", "Socket", "ECONNRESET", "ECONNREFUSED", "ECONNABORTED",
      "ENETUNREACH", "EHOSTUNREACH", "ETIMEDOUT", "EPIPE", "EOFError", "SSLError"
    ].freeze

    # Single source for "is this exception a transport-level hiccup worth
    # retrying?" on the subagent retry plane. This is a deliberate SUPERSET
    # of the LLM client's RETRYABLE_ERRORS rescue list: the client keeps
    # its own splats (it refuses to retry Net::ReadTimeout mid-body, where
    # a subagent step treats the same class as transient), so the two
    # layers share one taxonomy and differ only in retry POLICY.
    module_function

    def transient_error?(exception)
      name = exception.class.name.to_s
      TRANSIENT_ERROR_NAMES.any? { |fragment| name.include?(fragment) }
    end

    # Streaming can wrap transport failures in a non-transient ClientError
    # to prevent a client retry. Callers still need the original cause (#1391).
    def transient_failure?(error)
      seen = {}.compare_by_identity
      until error.nil? || seen.key?(error)
        seen[error] = true
        return true if (defined?(ClientError) && error.is_a?(ClientError) && error.transient?) || transient_error?(error)

        error = error.respond_to?(:cause) ? error.cause : nil
      end
      false
    end
  end
end
