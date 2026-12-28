---
title: "Usage & Commands"
description: "CLI flags, persistence scoping, and essential bang (!) commands inside the Rubik REPL."
category: "Guide"
order: 2
lang: en
doc_id: usage
---

Rubik ships both a command-line interface (`bin/rubik`) and an interactive REPL
powered by bang (`!`) commands.

## CLI subcommands and flags

| Invocation | Behavior |
| :--- | :--- |
| `rubik connect [options]` | Runs the interactive provider setup wizard and exits (`--global` default, `--project` supported). |
| `rubik -v`, `--version` | Prints `rubik version <VERSION>` and exits `0`. |
| `rubik -h`, `--help` | Prints CLI usage summary and exits `0`. |
| `rubik -c`, `--continue [SESSION_ID]` | Resumes the latest recorded session (or the given `SESSION_ID`). |
| `rubik --list-sessions` | Lists past sessions for the current workspace and exits `0`. |
| `rubik -s`, `--script FILE` | Executes commands/prompts from `FILE` non-interactively; exits `1` if missing. |
| `rubik --trust` | Explicitly trusts the current workspace without prompting. |
| `rubik --no-color` | Sets `NO_COLOR=1` to disable ANSI colors, banner, and spinner. |
| `rubik --color` | Sets `CLICOLOR_FORCE=1` to force ANSI colors even when piped. |

If the interactive workspace trust prompt is declined on startup, `rubik` exits
with status `1`.

## Persistence scoping

Configuration and provider commands inside the REPL support three scopes:

| Scope | Flag | Storage location | Notice |
| :--- | :--- | :--- | :--- |
| **Session Only** | *(none)* or `-s` / `--session` | In-memory only for the current session | `[Session only]` |
| **Project Level** | `-p` or `--project` | `.rubik/config.yml` in the repo root | `[Project level (.rubik/config.yml)]` |
| **System Level** | `-g` or `--global` | `~/.rubik/config.yml` in your home directory | `[System level (~/.rubik/config.yml)]` |

Plaintext API keys are refused in project scope by default to reduce the risk of
committing secrets to Git; project-scoped keys route to the OS secret store unless
explicitly overridden by `security.allow_project_secrets`.

## Model, provider & secrets commands

```text
!providers                                  # List registered providers and models
!connect                                    # Launch interactive setup wizard (global)
!connect --project                          # Save connection to project config
!model                                      # Show active roles and routing status
!model openrouter/anthropic/claude-sonnet-5.5
!provider set deepseek endpoint https://api.deepseek.com/chat/completions -g
!secrets                                    # Show active secret-store backend
!secrets list                               # Check credential status per provider
!secrets migrate                            # Move plaintext keys into secret store
```

## Buffer, diff & snapshot workflow

```text
!diff                                       # Inspect staged virtual-buffer edits
!apply                                      # Flush staged buffer edits to disk (per-file)
!undo                                       # Discard unapplied edits in LIFO order
!rollback                                   # Restore from buffer snapshot history
!autoapply                                  # Inspect or change buffer auto-apply mode
```

Individual file writes use atomic replacement, though a multi-file `!apply` is not a single OS
transaction: if one file fails, remaining dirty files stay staged and Rubik
reports applied, failed, and pending paths.

## Code intelligence, LSP & MCP

- **AST & workspace search:** `!symbols`, `!outline`, `!refs`, `!ast`, `!context`
- **Multiple roots:** `!workspace` adds external directories (read-only by default, `--rw` to allow writes) so search and AST indexing span sibling repos.
- **Language servers:** `!lsp` and `!diagnostics` inspect running stdio servers and live compiler errors.
- **MCP servers:** `!mcp` connects external stdio Model Context Protocol servers and registers discovered tools as lifecycle-managed proxies.

## Long sessions, runtime & tasks

- **Goal ledger:** `!goal` maintains a revision-guarded ledger of objectives, tasks, findings, and decisions that survives context compaction.
- **Context pruning:** `!prune` trims or summarizes older turns at turn boundaries.
- **Live runtime inspection:** `!runtime`, `!fibers`, `!agents`, `!services`, `!dmesg`, `!storage`.
- **Execution & sandboxing:** `!test`, `!lint`, `!format`, `!sh`, `!tasks`, `!sandbox`, `!subagents`.
- **Extensions:** `!plugin` / `!plugins`, `!skill`.

Continue to [Configuration](/rubik/docs/configuration/) to tune providers, UI,
buffer policies, LSP servers, and sandboxes.
