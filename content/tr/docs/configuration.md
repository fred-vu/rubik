---
title: "Yapılandırma"
description: "Katmanlı YAML yapılandırma öncelik sırası, hazır tarifler, LSP kurulumu ve ortam değişkenleri."
category: "Rehber"
order: 3
lang: tr
doc_id: configuration
---

Rubik yapılandırmayı `YAML::Store` tabanlı katmanlı bir birleştirme (deep merge)
modeliyle uygular:

1. **Varsayılan Çekirdek Ayarlar** (`Rubik::Config::Defaults`)
2. **Global Kullanıcı Ayarları** (`~/.rubik/config.yml` veya `%USERPROFILE%\.rubik\config.yml`)
3. **Proje Düzeyi Ayarlar** (proje kökündeki `.rubik/config.yml` veya `rubik.yml`)
4. **REPL Çalışma Zamanı Parametreleri** ve `RUBIK_<SECTION>_<KEY>` ortam değişkenleri

## Sık kullanılan ayarlar

| Amaç | Anahtar(lar) | Etki |
| :--- | :--- | :--- |
| Yanıtı canlı akıt | `llm.stream: true` | Tokenlar üretildikçe ekrana akar; Ctrl+C ile kesilebilir. |
| Elle dosya onayı zorunlu kıl | `buffer.auto_apply: manual`<br>`buffer.model_can_apply: false` | Modelin değişiklikleri doğrudan uygulamasını engeller; `!apply` gerekir. |
| Dizinleri indeks dışı bırak | `context.exclude: ["dist", "tmp"]` | Belirtilen yolları tarama ve arama dışında bırakır. |
| Dil sunucularını (LSP) bağla | `lsp.enabled: true`<br>`lsp.servers.<lang>: ...` | Düzenleme sonrası canlı derleyici teşhislerini etkinleştirir. |
| Sandbox yalıtımını aç | `sandbox.driver: docker`<br>`sandbox.image: "alpine:latest"` | Komutları Bubblewrap, Docker veya Podman içinde çalıştırır. |
| Model rolleri ata | `models.fast`, `models.advanced` | Rutin ve karmaşık görevleri farklı modellere yönlendirir. |

## Örnek yapılandırma şablonu

```yaml
llm:
  stream: true
  auto_continue_on_length: true
  max_auto_continues: 3
  max_transient_auto_continues: 0
  prompt_caching: auto
  fallback: []
  breaker:
    threshold: 3
    cooldown_seconds: 300
  open_timeout: 15
  stream_timeout: 120
  capture_reasoning: true
  default_max_output_tokens: 4096
  max_retries: 2
  max_429_retries: 5
  backoff_base: 0.2
  max_wall_clock: 120
  rate_limit_max_delay: 60

ui:
  color: auto                    # auto | always | never
  glyphs: unicode                # unicode | ascii
  banner: true
  spinner: true
  markdown: live                 # live | off
  statusline: true
  statusline_template: "{model} · ctx {ctx} · {dirty} · sandbox {sandbox}"
  input_box: false
  prompt_grace_window_ms: 1000
  quiet_notices: false

buffer:
  auto_apply: manual
  model_can_apply: false

lsp:
  enabled: true
  auto_start: true
  auto_diagnostics: true
  feedback_timeout: 0.5
  servers:
    ruby: "ruby-lsp"
    python: "ruff server"
    go: "gopls"
```

## Varsayılan dil sunucuları (`lsp.servers`)

LSP varsayılan olarak açıktır. Yapılandırılmış sunucu ikilisi `PATH` üzerinde
bulunamazsa Rubik oturumu bloklamak yerine yerleşik AST ve sözdizimi analizine döner.

| Dil | Varsayılan komut |
| :--- | :--- |
| `go` | `gopls` |
| `rust` | `rust-analyzer` |
| `zig` | `zls` |
| `c`, `cpp` | `clangd` |
| `python` | `ruff server` |
| `ruby` | `ruby-lsp` |
| `typescript`, `javascript` | `typescript-language-server --stdio` |
| `bash` | `bash-language-server start` |
| `crystal` | `crystalline` |
| `gleam` | `gleam lsp` |
| `vue` | `vue-language-server --stdio` |

Boşluk veya özel kabuk karakterleri içeren yollar için yapılandırılmış biçimi kullanın:

```yaml
lsp:
  servers:
    ruby:
      executable: /opt/Ruby SDK/bin/ruby
      args:
        - /opt/LSP servers/ruby server.rb
```

## Temel ortam değişkenleri

| Değişken | Amaç | Varsayılan |
| :--- | :--- | :--- |
| `NO_COLOR` | ANSI renklerini kapatır (`CLICOLOR_FORCE` değerinden önceliklidir). | TTY'ye göre otomatik |
| `CLICOLOR_FORCE` | `"1"` olduğunda ANSI renklerini zorlar. | TTY'ye göre otomatik |
| `RUBIK_FIBER_SCHEDULER` | `"off"` verilirse eşzamanlı Fiber Scheduler kapatılır. | Açık |
| `RUBIK_NATIVE` | ripgrep/Git hızlı yollarını geçersiz kılar (`auto` / `on` / `off`). | `tools.native` ayarı |
| `RUBIK_RG_PATH` | `ripgrep` ikilisinin tam yolunu belirtir. | `PATH` araması |
| `RUBIK_LOG_LEVEL` | `Rubik::Log` seviyesi (`debug`/`info`/`warn`/`error`). | `"warn"` |
| `RUBIK_DEBUG` | `[WARN]` teşhislerini ve tam LLM hata gövdelerini açar. | Sessiz / maskeli |
| `RUBIK_TOOLS_CALL_TIMEOUT` | Araç çağrısı zaman aşımı bütçesi (saniye; `0`/`off` kapatır). | `tools.call_timeout` |
| `RUBIK_TRUST_OVERLAYS` | `"1"` ise eklenti/overlay SHA-256 doğrulamasını atlar. | SHA-256 manifest kontrolü |
| `RUBIK_SECURITY_ALLOW_PROJECT_SECRETS` | `"true"` ise proje config'inde düz metin sırra izin verir. | `false` |

Çalışma zamanı çekirdeği, AST motoru ve eklenti modeli için [Mimari ve Eklentiler](/rubik/tr/docs/architecture/)
sayfasına geçin.
