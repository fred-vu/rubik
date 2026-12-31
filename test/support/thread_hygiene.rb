# frozen_string_literal: true

# Issue #1369: dispose every Rubik::Kernel::Dispatcher created during a test.
#
# Dispatcher#initialize spawns a dedicated "rubik-kworker" Thread whose
# lifecycle is owned by Dispatcher#stop (aliased as #dispose). Production REPL
# composition registers that inverse via ctx.on_dispose; tests that construct
# Rubik::EventBus.new / Rubik::Kernel::Dispatcher.new / Rubik::REPL::Shell.new
# directly never called #stop, so each test left one immortal Queue#pop thread
# behind (measured 199 live threads in a single 2-worker fast-suite worker,
# feeding the Windows/Ruby 4.0 segfault in #1368).
#
# Tracking Dispatcher.new is the single choke point for all three call paths
# (EventBus creates a Dispatcher when none is injected; ServiceCatalog builds
# one for Shell). Disposing at the end of each test — not just at worker exit —
# keeps thread count flat throughout the suite, which is what #1368 needs.
# Stop uses the production API (idempotent; flushes queued events) rather than
# Thread.kill.

require_relative "../../lib/rubik/kernel/dispatcher"

module RubikTestThreadHygiene
  LOCK = Mutex.new

  class << self
    def dispatchers
      @dispatchers ||= []
    end

    def track(dispatcher)
      LOCK.synchronize { dispatchers << dispatcher }
    end

    def dispose_dispatchers
      pending = LOCK.synchronize do
        current = dispatchers
        @dispatchers = []
        current
      end
      pending.each do |dispatcher|
        dispatcher.stop
      rescue StandardError => e
        warn "[thread-hygiene] dispatcher stop failed: #{e.class}: #{e.message}"
      end
    end
  end

  module TrackedNew
    def new(...)
      instance = super
      RubikTestThreadHygiene.track(instance)
      instance
    end
  end

  module TestRunHook
    def run
      super
    ensure
      RubikTestThreadHygiene.dispose_dispatchers
    end
  end
end

Rubik::Kernel::Dispatcher.singleton_class.prepend(RubikTestThreadHygiene::TrackedNew)
Minitest::Test.prepend(RubikTestThreadHygiene::TestRunHook)
