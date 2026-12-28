# frozen_string_literal: true

require_relative "../test_helper"

class TestCLI < Minitest::Test
  def test_version_output
    cmd = Rubik::Platform.windows? ? "ruby bin/rubik --version" : "bin/rubik --version"
    output = `#{cmd}`
    assert_includes output, "rubik version #{Rubik::VERSION}"
  end

  def test_color_flag_clears_inherited_no_color
    require "open3"
    probe = <<~RUBY
      ARGV.replace(["--color", "--version"])
      at_exit { puts "NO_COLOR=\#{ENV.key?('NO_COLOR') ? ENV['NO_COLOR'] : 'UNSET'} CLICOLOR_FORCE=\#{ENV['CLICOLOR_FORCE']}" }
      load File.expand_path("bin/rubik")
    RUBY
    stdout, stderr, status = Open3.capture3({ "NO_COLOR" => "1" }, RbConfig.ruby, "-e", probe)
    assert status.success?, "bin/rubik --color --version failed: #{stderr}"
    assert_includes stdout, "NO_COLOR=UNSET CLICOLOR_FORCE=1"
  end

  def test_no_color_after_color_sets_no_color
    require "open3"
    probe = <<~RUBY
      ARGV.replace(["--color", "--no-color", "--version"])
      at_exit { puts "NO_COLOR=\#{ENV.key?('NO_COLOR') ? ENV['NO_COLOR'] : 'UNSET'}" }
      load File.expand_path("bin/rubik")
    RUBY
    stdout, stderr, status = Open3.capture3({ "NO_COLOR" => "1" }, RbConfig.ruby, "-e", probe)
    assert status.success?, "bin/rubik --color --no-color --version failed: #{stderr}"
    assert_includes stdout, "NO_COLOR=1"
  end

  def test_version_flag_does_not_eagerly_load_full_rubik
    require "open3"
    probe = <<~RUBY
      ARGV.replace(["--version"])
      at_exit { puts "SHELL_LOADED=\#{defined?(Rubik::REPL::Shell) ? 'YES' : 'NO'}" }
      load File.expand_path("bin/rubik")
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", probe)
    assert status.success?, "bin/rubik --version failed: #{stderr}"
    assert_includes stdout, "rubik version #{Rubik::VERSION}"
    assert_includes stdout, "SHELL_LOADED=NO"
  end
end
