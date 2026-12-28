---
title: "Architecture & Extensions"
description: "Spatiotemporal composability, virtual buffer invariants, hybrid AST intelligence, concurrency, and custom plugins."
category: "Internals"
order: 4
lang: en
doc_id: architecture
---

Rubik is a modular coding harness written in Ruby 3.4+ built around
**Spatiotemporal Composability** and an **in-memory virtual buffer**.

## Core design invariants

1. **Buffer Design:** File-edit tools stage changes in `Rubik::Buffer::Manager`
   and flush on `!apply` (`apply_buffer`) rather than writing directly to disk.
   When a `SnapshotStore` is attached, Rubik writes a pre-apply snapshot and an
   `ApplyIntentLog` to support recovery of interrupted applies on the next boot;
   headless managers without a store degrade to plain per-file writes without recovery logs.
2. **LIFO Cleanup Convention (Ω):** Managed runtime effects—tools, adapters, language
   servers, or services—register a cleanup inverse via `ctx.on_dispose` at the point
   of application. Disposing a context drains registered inverses in reverse chronological
   order, including after mid-activation failures; if a previous service cannot be
   restored, the result reports an incomplete rollback.
3. **Falsy-Safe Coeffects:** Components declare dependencies explicitly using
   canonical keys in `Rubik::Coeffects` and read them via `ctx.require`. Because
   `false` is a valid coeffect value (e.g., `sandbox: false`), existence checks use
   `nil?`.
4. **Acyclic Component Graph (DAG):** Cross-component `require` edges under
   `lib/rubik/` are checked as a DAG in the test suite, with lightweight standalone entrypoints such as
   `require "rubik/runtime/kernel"`, `require "rubik/ast"`, `require "rubik/buffer"`,
   and `require "rubik/security"`.

## Component architecture

| Layer | Modules | Responsibility |
| :--- | :--- | :--- |
| **Composition & UI** | `repl`, `ui`, `cli`, `connect` | Interactive shell, 15 command modules, `ServiceCatalog`, live TUI, workspace trust. |
| **Orchestration** | `orchestrator`, `subagent_contract`, `transcript`, `prompt` | Agent loop, `TurnExecutor`, subagent supervisor, `GoalLedger`, context compaction. |
| **Models & Tools** | `llm`, `tools`, `mcp`, `lsp`, `adapter` | Provider registry & failover, 37 built-in tools + skill proxy, MCP stdio client, LSP manager. |
| **Code Intelligence** | `ast`, `context`, `text` | Prism (Ruby) + Tree-Sitter (9 grammars), symbol/call graph, native ripgrep/Git fast paths. |
| **Safety & Isolation** | `security`, `sandbox`, `buffer` | Tree-Sitter command classifier (200 CLI YAML rules), Bubblewrap/Docker/Podman drivers, virtual buffer. |
| **Kernel & Runtime** | `runtime`, `kernel`, `concurrency`, `config`, `storage` | `Context`, `ComponentFiber`, `Dmesg`, `Init`, Fiber Scheduler event loop, `rubik://storage` & Vakanüvis. |

## Hybrid AST & concurrency

- **Hybrid AST:** Ruby is parsed with the built-in **Prism** parser (no external
  native build step). Python, Go, Rust, TypeScript, TSX, JavaScript/JSX, C, C++,
  and Zig are parsed via `tree_sitter_language_pack` with structured statuses
  (`:ok`, `:partial`, `:failed`, `:unavailable`). If Tree-Sitter is unavailable,
  Rubik falls back gracefully to regex extractors while keeping previously indexed
  symbols intact on failed re-indexes.
- **Cooperative I/O Concurrency:** `Rubik::Concurrency` provides a pure-stdlib
  Ruby Fiber Scheduler event loop that overlaps supported blocking I/O (`Net::HTTP`,
  pipes, `sleep`) on a single thread without changing call-site syntax. It does not
  parallelize CPU work under the GVL and can be disabled with `RUBIK_FIBER_SCHEDULER=off`.
- **Safe Command AST:** Bash and PowerShell commands pass through a Tree-Sitter
  classifier with 200 structured CLI rules to catch pipeline poisoning, dangerous
  flags, and root-directory writes before execution.

## Extending Rubik with tools and commands

Extensions can live globally (`~/.rubik/`) or inside a project (`.rubik/`).
Manifests use SHA-256 hashes to detect modified files.

> **Trust note:** Loaded Ruby plugins execute arbitrary Ruby in the host process
> and are **not** sandboxed.

### Custom agent tool (`BaseTool`)

```ruby
# frozen_string_literal: true
# .rubik/tools/database_query.rb

require "rubik/tools/base"

module Rubik
  module Tools
    class DatabaseQueryTool < BaseTool
      def initialize(db_client = nil)
        super(
          name: "database_query",
          aliases: %w[db_query sql_exec],
          description: "Execute a read-only SQL query against the development database",
          risk: :read,
          params_schema: {
            type: "object",
            properties: {
              query: { type: "string", description: "SQL query to execute" },
              limit: { type: "integer", description: "Max rows (default: 50)" }
            },
            required: ["query"]
          }
        )
        @db_client = db_client
      end

      def execute(args = {})
        sql = (args["query"] || args[:query]).to_s.strip
        return "Error: query parameter is required." if sql.empty?

        @db_client ? @db_client.query(sql) : "Mock: Executed #{sql}"
      end
    end
  end
end
```

### Custom REPL bang command

Place a Ruby proc under `.rubik/commands/`:

```ruby
# .rubik/commands/db_seed.rb
# Description: Seed the development database with mock records [project]

->(args, output, shell) {
  output.puts "Seeding development database..."
  output.puts "Done."
}
```

An explicit 3-arity proc (`->(args, output, shell)`) runs with operator-trusted
raw shell access; bare-body command files run in a sealed context exposing only
`output` and safe coeffects.
