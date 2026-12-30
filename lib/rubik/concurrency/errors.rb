# frozen_string_literal: true

require_relative "../errors"

module Rubik
  module Concurrency
    class Error < Rubik::Error; end

    # Raised when EventLoop#run_until_drained / Boundary.open exceeds an
    # explicit drain timeout/deadline while fibers remain pending.
    class DrainTimeoutError < Error; end

    # Raised when @io_waiters would exceed the platform IO.select FD_SETSIZE
    # ceiling (e.g. Windows FD_SETSIZE=64 minus 1 slot for the wake pipe).
    class IoWaiterLimitError < Error; end

    # Raised into a fiber interrupted through the Ruby 4.0 fiber_interrupt
    # hook (a safety net — a healthy boundary drains every fiber before
    # close, so this only surfaces when teardown must cut work short).
    class Interrupted < Interrupt; end

    # Truthy stand-in for Process::Status when a watched pid was already
    # reaped elsewhere (Open3's wait_thr beat us to it): process_wait must
    # return something non-nil or the VM would spin on the dead pid forever.
    StatusLike = Struct.new(:pid, :exitstatus, keyword_init: true)
  end
end
