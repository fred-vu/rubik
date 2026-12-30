# frozen_string_literal: true

require_relative "base"
require_relative "../../coeffects"
require_relative "../../config_reader"
require_relative "../pruner/service"

module Rubik
  module REPL
    module Commands
      # !prune — KÖK pencere budayıcısının kullanıcı tarafı (context-pruner
      # planı 2026-10-09). !storage emsali: coeffect üzerinden çözer, kapalıyken
      # dürüstçe kapalı der (knob operator-only: subagents.pruner.*).
      # "now" zorunlu budama kuyruklar (deterministik makbuz; LLM asla
      # bekletilmez — plan turn sınırında uygulanır), "status" durum raporu.
      module Pruner
        extend Base

        USAGE_PRUNE = "Usage: !prune [now|status|undo]"

        def self.register(shell)
          handler = lambda do |args, ctx|
            harness = resolve_pruner(ctx)
            unless harness
              ctx.out.puts unbound_message(ctx)
              next
            end

            # Issue #985: sub through ProviderKey.normalize — absent
            # stays nil (status), padded status matches, blank -> usage.
            sub = args.first.nil? ? nil : Rubik::LLM::ProviderKey.normalize(args.first)
            if sub.nil? || sub == "status"
              ctx.out.puts harness.status_text
            elsif ["now", "run", "force"].include?(sub)
              ctx.out.puts harness.prune(reason: "user")
            elsif sub == "undo"
              ctx.out.puts harness.undo![:message]
            else
              ctx.out.puts USAGE_PRUNE
            end
          end

          shell.register_command(
            "prune",
            description: "Clean the ROOT conversation window via the context pruner (!prune status|now|undo)",
            usage: USAGE_PRUNE,
            audience: :both,
            &handler
          )
        end

        def self.resolve_pruner(ctx)
          rt = ctx.respond_to?(:runtime_manager) ? ctx.runtime_manager : nil
          rt&.context ? Rubik::Coeffects.get(rt.context, Rubik::Coeffects::PRUNER) : nil
        end

        # Knob kapalı ile AÇIK-AMA-BAĞLANAMAMIŞ ayrımı (review 2026-10-09):
        # ikincisi ayarı zaten açık olan operatörü sonsuz "enable et" döngüsüne
        # sokardı — teşhis (boot warn + dmesg) adı adına söylenir.
        def self.unbound_message(ctx)
          mode, raw_mode, enabled = begin
            cfg = ctx.config
            raw = Rubik::Config.get(cfg, "subagents.pruner.mode", "auto")
            norm_raw = raw.nil? ? "auto" : raw.to_s.strip.downcase
            en = Rubik::Config.get(cfg, "subagents.pruner.enabled", true)
            [Rubik::REPL::Pruner::Service.effective_mode(cfg), norm_raw, en]
          rescue StandardError
            ["auto", "auto", true]
          end
          if mode == "off"
            if raw_mode == "off" && !enabled
              "Context pruner is off (mode: off, enabled: false). An operator can re-enable it with: " \
                "!config set subagents.pruner.mode auto and !config set subagents.pruner.enabled true " \
                "(or !config set subagents.pruner.mode manual for manual-only) [--project|--global], then restart the session."
            elsif raw_mode == "off"
              "Context pruner is off (explicit opt-out). An operator can re-enable it with: " \
                "!config set subagents.pruner.mode auto (or manual) [--project|--global], then restart the session."
            else
              "Context pruner is off (subagents.pruner.enabled is false). An operator can re-enable it with: " \
                "!config set subagents.pruner.enabled true (for auto) or !config set subagents.pruner.mode manual " \
                "(for manual-only) [--project|--global], then restart the session."
            end
          else
            "Context pruner is ENABLED but did not bind (mode: #{mode}; boot-order gap or missing supervisor — see the " \
              "startup warning / dmesg). Fix the reported cause and restart the session."
          end
        end
      end
    end
  end
end
