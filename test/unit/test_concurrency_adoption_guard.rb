# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1341: Guard against silent drop of Rubik::Concurrency.silently / .map
# production call sites to zero. Rubik::Concurrency.map is the active
# production I/O fan-out path (starting with MCP parallel boot fan-out in
# lib/rubik/mcp/boot_run.rb). Removing the last production call site requires
# an explicit decision and updating this guard.
class TestConcurrencyAdoptionGuard < Minitest::Test
  LIB_ROOT = File.expand_path("../../lib", __dir__)
  CALL_PATTERN = /\bConcurrency\.(?:silently|map)\b/

  def test_production_concurrency_call_sites_do_not_drop_to_zero
    call_sites = []

    Dir.glob(File.join(LIB_ROOT, "**", "*.rb")).each do |file|
      rel = file.sub("#{LIB_ROOT}#{File::SEPARATOR}", "")
      next if rel == "rubik/concurrency.rb" || rel.start_with?("rubik/concurrency/")

      File.readlines(file).each_with_index do |line, idx|
        stripped = line.lstrip
        next if stripped.start_with?("#")

        call_sites << "#{rel}:#{idx + 1}" if stripped.match?(CALL_PATTERN)
      end
    end

    assert_operator call_sites.size, :>=, 1,
                    "Expected at least 1 production Rubik::Concurrency.silently/.map call site under lib/ " \
                    "(excluding lib/rubik/concurrency*). If retiring silent concurrency, update this guard explicitly."
    assert(call_sites.any? { |site| site.start_with?("rubik/mcp/boot_run.rb:") },
           "Expected MCP parallel boot fan-out (lib/rubik/mcp/boot_run.rb) to remain an active production call site; found: #{call_sites.inspect}")
  end
end
