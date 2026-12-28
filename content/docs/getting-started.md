---
title: "Getting Started"
description: "Install Rubik, connect an LLM provider, and run your first staged-buffer editing session."
category: "Start"
order: 1
lang: en
doc_id: getting-started
---

Rubik requires **Ruby 3.4 or later** (declared in `rubik.gemspec`). The CI test
matrix covers Ubuntu with Ruby 3.4 and 4.0, and macOS and Windows with Ruby 4.0.

## Install from RubyGems

The shortest path for regular use is installing the published gem:

```sh
gem install rubik
rubik --help
```

Start an interactive REPL session inside any project directory:

```sh
rubik
```

> **Windows note:** In the repository's CI environment, `tree_sitter_language_pack`
> has no prebuilt package and is compiled from source using the Rust GNU toolchain
> with `RUST_TARGET=x86_64-pc-windows-gnu` and `BINDGEN_EXTRA_CLANG_ARGS`. See the
> [Windows setup steps in CI](https://github.com/ozgurulukir/rubik/blob/main/.github/workflows/ci.yml)
> if gem compilation fails.

## Run from a source checkout

To hack on Rubik directly without replacing an installed gem:

```sh
git clone https://github.com/ozgurulukir/rubik.git
cd rubik
bundle install
```

Launch the checkout using your platform's entrypoint:

```sh
# Linux / macOS
./bin/rubik

# Any platform
ruby bin/rubik
```

```powershell
# Windows PowerShell
.\bin\rubik.ps1
```

## Connect an LLM provider

You can run the interactive setup wizard before launching a session or from inside the REPL:

```sh
rubik connect
```

The wizard (`!connect` inside the REPL) walks through provider selection,
endpoint configuration, a masked API-key prompt with **live validation**, model
selection, and role binding (`default`, `fast`, `advanced`). API keys are stored
in your OS secret store (macOS Keychain, Windows Credential Manager, or Linux
secret-service), while config files store only a `rubik-secret:` reference.

Alternatively, export a key in your shell and register the provider manually:

```sh
export OPENROUTER_API_KEY="your-key"
rubik
```

At the REPL prompt:

```text
rubik (my_project) [main] > !provider add openrouter openai_compatible https://openrouter.ai/api/v1/chat/completions --key-env=OPENROUTER_API_KEY --model=anthropic/claude-sonnet-5.5 --context=200000 -g
rubik (my_project) [main] > !model openrouter/anthropic/claude-sonnet-5.5
```

The `-g` flag persists the provider globally in `~/.rubik/config.yml`.

## Your first staged-buffer session

Submit a coding task directly at the prompt:

```text
Summarize the files in this project and suggest one small documentation improvement.
```

Buffered file-edit tools stage changes in the **in-memory virtual buffer** until applied;
shell commands can still modify files if permitted by the command safety gate.

| Command | Action |
| :--- | :--- |
| `!diff` | Inspect colorized unified diffs of staged changes in memory. |
| `!apply` | Write staged changes to your workspace (per-file atomic write; multi-file applies are not a single transaction). |
| `!undo` | Discard unapplied buffer edits and restore the baseline state. |

> **Safety note:** To require operator approval of **buffered file changes only**,
> set `buffer.auto_apply: manual` and `buffer.model_can_apply: false`. These settings
> do not add per-command approval prompts for shell commands. The OS sandbox is
> disabled by default.

## Next steps

- Learn CLI flags and bang commands in [Usage & Commands](/rubik/docs/usage/).
- Customize providers, LSP, and sandboxes in [Configuration](/rubik/docs/configuration/).
- Explore the virtual buffer and runtime kernel in [Architecture](/rubik/docs/architecture/).
