---
title: "Configuration"
description: "Layered YAML configuration precedence, annotated recipes, LSP setup, and environment variables."
category: "Guide"
order: 3
lang: en
doc_id: configuration
---

Rubik merges configuration using a layered deep-merge model backed by `YAML::Store`:

1. **Default Core Settings** (`Rubik::Config::Defaults`)
2. **Global User Settings** (`~/.rubik/config.yml` or `%USERPROFILE%\.rubik\config.yml`)
3. **Project-Level Settings** (`.rubik/config.yml` or `rubik.yml` in repo root)
4. **REPL Runtime Parameters** & `RUBIK_<SECTION>_<KEY>` environment variables

## Common recipes

| Goal | Key(s) | Effect |
| :--- | :--- | :--- |
| Stream tokens live | `llm.stream: true` | Output streams token by token; interrupt with Ctrl+C. |
| Require manual file approval | `buffer.auto_apply: manual`<br>`buffer.model_can_apply: false` | Prevents the model from applying staged edits directly; requires `!apply`. |
| Exclude paths from indexing | `context.exclude: ["dist", "tmp"]` | Skips directories during workspace scanning and search. |
| Connect language servers | `lsp.enabled: true`<br>`lsp.servers.<lang>: ...` | Enables live compiler diagnostics after edits. |
| Enable sandbox isolation | `sandbox.driver: docker`<br>`sandbox.image: "alpine:latest"` | Runs commands inside Bubblewrap, Docker, or Podman. |
| Assign model roles | `models.fast`, `models.advanced` | Routes routine vs. complex tasks to specialized models. |

## Annotated configuration template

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

## Language server defaults (`lsp.servers`)

LSP is enabled by default. When a configured server binary is missing on `PATH`,
Rubik falls back to built-in AST and syntax analysis rather than blocking your session.

| Language | Default command |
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

For paths containing spaces or literal metacharacters, use the structured form:

```yaml
lsp:
  servers:
    ruby:
      executable: /opt/Ruby SDK/bin/ruby
      args:
        - /opt/LSP servers/ruby server.rb
```

## Key environment variables

| Variable | Purpose | Unset default |
| :--- | :--- | :--- |
| `NO_COLOR` | Disables ANSI color (wins over `CLICOLOR_FORCE`). | Auto-detected by TTY |
| `CLICOLOR_FORCE` | Forces ANSI color when set to `"1"`. | Auto-detected by TTY |
| `RUBIK_FIBER_SCHEDULER` | Set to `"off"` to disable the cooperative Fiber Scheduler. | Enabled |
| `RUBIK_NATIVE` | Override ripgrep/Git fast paths (`auto` / `on` / `off`). | Falls back to `tools.native` |
| `RUBIK_RG_PATH` | Explicit path to the `ripgrep` binary. | Lookup on `PATH` |
| `RUBIK_LOG_LEVEL` | `Rubik::Log` gate (`debug`/`info`/`warn`/`error`). | `"warn"` |
| `RUBIK_DEBUG` | Enables `[WARN]` diagnostics and full LLM error bodies. | Masked / quiet |
| `RUBIK_TOOLS_CALL_TIMEOUT` | Dispatcher-level tool call budget in seconds (`0`/`off` disables). | Falls back to `tools.call_timeout` |
| `RUBIK_TRUST_OVERLAYS` | Set to `"1"` to skip SHA-256 plugin/overlay verification. | SHA-256 manifest check |
| `RUBIK_SECURITY_ALLOW_PROJECT_SECRETS` | Permits plaintext secrets in project config when `"true"`. | `false` |

Next, read [Architecture](/rubik/docs/architecture/) to understand how Rubik's
runtime, AST engine, and plugin model fit together.
