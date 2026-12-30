# frozen_string_literal: true

require_relative "../../config"

module Rubik
  module REPL
    module Pruner
      # Kompozisyon kökü kancası (repl/lifecycle.rb Phase 4, Vakanüvis
      # bind'inden hemen sonra — SHELL/SUPERVISOR/DMESG coeffect'leri Faz
      # 2'den çözülebilir olmalı): budayıcı açıksa Harness kurulur, kendi
      # child ctx'inde yaşar (abonelik geri alımları orada), PRUNER
      # coeffect'i köke sağlanır (prune_context aracı buradan çözer;
      # apply_staged_prune_plan! da). Kapalıysa (mode="off" veya
      # legacy subagents.pruner.enabled=false) nil döner: budayıcı
      # yok, araç REQUIRES karşılanmaz ve model yüzünde görünmez, REPL
      # komutu dürüstçe kapalı der. mode="manual" iken Harness bağlanır
      # (prune_context ve !prune görünür/çalışır), otomatik turn
      # tetikleyicisi devre dışıdır.
      module Service
        MODES = ["auto", "manual", "off"].freeze

        module_function

        # Test zırhı (vakanüvis emsali): RUBIK_TEST=1 ortamında budayıcı
        # varsayılan KAPALI bağlanır — scripted shell testleri arka plan
        # doğumlarıyla yarışmasın. RUBIK_PRUNER_FORCE=1 zırhı kaldırır
        # (budayıcının kendi testleri). Knob varsayılanı ON'dur (2026-10-10);
        # zırh yalnızca süit içi davranışı sabitler.
        def test_armored?
          ENV["RUBIK_TEST"] == "1" && ENV["RUBIK_PRUNER_FORCE"] != "1"
        end

        # Etkin mod çözümlemesi ("auto" | "manual" | "off"):
        # - mode: "off"    -> "off" (aracı ve !prune'u gizler, auto kapalı)
        # - mode: "manual" -> "manual" (aracı ve !prune'u tutar, auto kapalı;
        #                     enabled: false ile birlikte bile açıkça manual)
        # - mode: "auto"   -> enabled == false ise "off" (geriye dönük
        #                     uyumluluk), değilse "auto"
        def effective_mode(config = nil)
          raw_mode = Rubik::Config.get(config, "subagents.pruner.mode", "auto")
          mode = raw_mode.nil? ? "auto" : raw_mode.to_s.strip.downcase
          return "off" if mode == "off"
          return "manual" if mode == "manual"

          enabled = Rubik::Config.get(config, "subagents.pruner.enabled", true)
          enabled ? "auto" : "off"
        end

        def enabled?(config = nil)
          return false if test_armored?

          effective_mode(config) != "off"
        end

        def auto_enabled?(config = nil)
          return false if test_armored?

          effective_mode(config) == "auto"
        end

        def bind(context_or_manager, config: nil, event_bus: nil)
          return nil unless enabled?(config)

          ctx = context_or_manager.respond_to?(:context) ? context_or_manager.context : context_or_manager
          return nil unless ctx.respond_to?(:provide)

          shell = Rubik::Coeffects.get(ctx, Rubik::Coeffects::SHELL)
          unless shell
            Rubik::Log.warn(:repl, "pruner not bound: SHELL coeffect unsatisfied (boot-order gap)")
            return nil
          end
          supervisor = Rubik::Coeffects.get(ctx, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
          unless supervisor
            Rubik::Log.warn(:repl, "pruner not bound: SUBAGENT_SUPERVISOR coeffect unsatisfied — no spawn path")
            return nil
          end
          Rubik::Log.warn(:repl, "pruner bound without an event bus — the LLM half stays dormant (no harvest path)") unless event_bus.respond_to?(:subscribe)

          key = Rubik::Coeffects::PRUNER
          previous = ctx.services[key] if ctx.respond_to?(:services)
          child = ctx.respond_to?(:extend) ? ctx.extend : nil
          begin
            Rubik::Log.warn(:repl, "pruner bound without a disposable child ctx — worker and subscriptions live for the process lifetime") unless child
            harness = Harness.new(
              shell: shell, config: config, event_bus: event_bus,
              supervisor: supervisor, dmesg: Rubik::Coeffects.get(ctx, Rubik::Coeffects::DMESG),
              context: child
            )
            child&.on_dispose { harness.shutdown }
            harness.start!
            ctx.provide(key, harness)
            context_or_manager.reconcile_all if context_or_manager.respond_to?(:reconcile_all)
          rescue StandardError
            rollback_bind(ctx, child, harness, previous)
            raise
          end
          harness
        end

        private_class_method def self.rollback_bind(ctx, child, harness, previous)
          key = Rubik::Coeffects::PRUNER
          return unless harness && ctx.get(key).equal?(harness)

          if previous.nil?
            ctx.unprovide(key) if ctx.respond_to?(:unprovide)
          else
            ctx.provide(key, previous)
          end
        ensure
          # Dispose even a partially subscribed harness if start! failed.
          child ? child.dispose : harness&.shutdown
        end
      end
    end
  end
end
