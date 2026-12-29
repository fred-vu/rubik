# frozen_string_literal: true

require_relative "parsers/bash"
require_relative "parsers/powershell"
require_relative "pwsh_rules"
require_relative "../../platform"

module Rubik
  module Security
    module Classifier
      module Parser
        def self.parse(expression, shell: nil)
          # ShellResolver resolves to the string "pwsh"; older callers pass
          # :pwsh / :powershell or "powershell". All select the PowerShell
          # grammar so the shell hint from the sandbox driver is honoured
          # (issue #742).
          if PwshRules.powershell_shell?(shell)
            Parsers::PowerShell.parse(expression)
          else
            Parsers::Bash.parse(expression)
          end
        end
      end
    end
  end
end
