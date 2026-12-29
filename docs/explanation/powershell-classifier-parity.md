# PowerShell Classifier Parity Audit (Windows)

> Audit for issue #1318: evaluating whether switching `ShellResolver.default_shell(:windows)` from `"cmd"` to `"pwsh"` (or `pwsh`-only routing) is safe with the current `Parsers::PowerShell` and `PwshRules` implementation.

## Executive Summary & Recommendation

**Recommendation: NO-GO on changing `ShellResolver.default_shell(:windows)` from `"cmd"` to `"pwsh"` today.**

While `ShellResolver` already routes explicit PowerShell fingerprints (`$env:` and segment-leading `Verb-Noun` tokens) to `pwsh` ([lib/rubik/shell_resolver.rb](../../lib/rubik/shell_resolver.rb#L166-L185)), defaulting all Windows commands to `pwsh` would expose the command gate to multiple **confirmed fail-open bypasses** (`readonly/low` verdicts on mutating or code-executing expressions) and wide vocabulary gaps:

- **Coverage gap:** `PwshRules` defines **17** unique `CommandDef` entries (**39** total lookup keys including aliases) with zero `strict: true` rules, versus **200** YAML command definition files under [lib/rubik/security/classifier/commands/](../../lib/rubik/security/classifier/commands/).
- **Confirmed `readonly/low` bypasses under `shell: "pwsh"`:**
  1. Subexpression execution: `Get-Content "$(Remove-Item foo)"` and `Get-Content $(Remove-Item foo)` → `readonly/low`.
  2. Scriptblock method invocation: `{ Remove-Item foo }.Invoke()` → `readonly/low` (0 invocations extracted).
  3. Environment-variable assignment payloads: `$env:GIT_SSH_COMMAND = "evil"; git status` → `readonly/low` (assignment silently dropped).
  4. Stream-numbered redirects: `Get-Content foo 1> out.txt` → `readonly/low` (`1>` left in `argv` rather than parsed as a redirect).
- **Structural bugs:** Case-sensitive option matching silently ignores PascalCase PowerShell flags (e.g., `-FilePath`, `-Recurse`, `-Force`, `-Path`), `& $cmd arg1` drops `$cmd`, and `Start-Process` uses `mode: :rest_are_argv` without inspecting `-FilePath` / `-ArgumentList`.

Keep `ShellResolver.default_shell(:windows)` at `"cmd"` ([lib/rubik/shell_resolver.rb](../../lib/rubik/shell_resolver.rb#L78-L82)) until the P0 and P1 checklist items below are resolved.

---

## Baseline: Wave 1 Fixes Already Landed

Before this audit, Wave 1 landed three foundational reliability fixes and regression tests:

| Issue | Commit | Summary |
| :--- | :--- | :--- |
| #1317 | `5d19ce5c` | Guard nil tree-sitter parser in `Parsers::Bash.parse` and `Parsers::PowerShell.parse` by raising `Rubik::Error` naming the unavailable grammar so `CommandGate` fails closed with `kind: :classifier_error`. |
| #1315 | `5174169b` | Extract `PwshRules.powershell_shell?` as SSOT and reuse it in `CommandDatabase#get`, `CommandDatabase#key?`, and `Classifier::Parser.parse` so `"pwsh"`, `"powershell"`, `:pwsh`, and `:powershell` normalize consistently. |
| #1314 | `4368ea4a` | Add `cache_failure: true` keyword option to `TreeSitterExtractor.parser_for` and pass `cache_failure: false` from `Parsers::Bash` and `Parsers::PowerShell` so transient grammar-pack failures do not permanently poison the security gate. |
| #1316 | `641ea068` | Add regression tests for transient failure recovery, `CommandGate` recovery, and case-insensitive `pwsh`/`powershell` lookup (`test_command_classifier_database.rb`, `test_command_classifier_integration.rb`, `test_guard_classifier_fail_closed.rb`). |

---

## Inventory 1: `PwshRules` Coverage vs. Missing Cmdlets & Delegation Shapes

Source: [lib/rubik/security/classifier/pwsh_rules.rb](../../lib/rubik/security/classifier/pwsh_rules.rb#L1-L230).

### Currently Covered (17 Unique `CommandDef`s / 39 Lookup Keys)

Every entry currently sets `strict: false`, meaning unrecognized flags never escalate to `:unknown`.

| Cmdlet | Classification / Risk | Aliases | Declared Options (all lowercase) | Delegation |
| :--- | :--- | :--- | :--- | :--- |
| `Remove-Item` | `:local_effects` / `:medium` | `del`, `erase`, `rd`, `ri`, `rm`, `rmdir` | `-recurse` (`-r`), `-force` (`-f`, `-fo`), `-path` | — |
| `Get-ChildItem` | `:readonly` / `:low` | `dir`, `gci`, `ls` | `-path` (`captures_directory`), `-recurse` (`-s`, `-r`) | — |
| `Get-Content` | `:readonly` / `:low` | `cat`, `gc`, `type` | `-path` | — |
| `Set-Content` | `:local_effects` / `:medium` | `sc` | `-path` | — |
| `Add-Content` | `:local_effects` / `:medium` | `ac` | `-path` | — |
| `Out-File` | `:local_effects` / `:medium` | — | `-filepath` | — |
| `Stop-Process` | `:local_effects` / `:medium` | `kill`, `spps` | `-name`, `-id`, `-force` | — |
| `Start-Process` | `:local_effects` / `:medium` | `saps`, `start` | `-filepath`, `-argumentlist` | `:rest_are_argv` |
| `Invoke-WebRequest` | `:external_effects` / `:medium` | `curl`, `iwr`, `wget` | `-uri`, `-outfile` | — |
| `Invoke-RestMethod` | `:external_effects` / `:medium` | `irm` | `-uri`, `-outfile` | — |
| `Format-Volume` | `:dangerous` / `:high` | — | — | — |
| `Clear-Disk` | `:dangerous` / `:high` | — | — | — |
| `Initialize-Disk` | `:dangerous` / `:high` | — | — | — |
| `Remove-Partition` | `:dangerous` / `:high` | — | — | — |
| `Set-Disk` | `:dangerous` / `:high` | — | — | — |
| `Stop-Computer` | `:dangerous` / `:high` | — | — | — |
| `Restart-Computer` | `:dangerous` / `:high` | — | — | — |

### Verified Option-Matching & Delegation Bugs

1. **Case-sensitive option lookups** ([lib/rubik/security/classifier/matcher/options.rb](../../lib/rubik/security/classifier/matcher/options.rb#L52-L58)): PowerShell parameters are case-insensitive (`-Path`, `-Recurse`, `-Force`, `-FilePath`, `-ArgumentList`, `-OutFile`), but `PwshRules` registers lowercase keys (`"-path"`, `"-recurse"`, `"-filepath"`, etc.). Combined with `strict: false`, PascalCase flags bypass `takes_value`, `captures_directory`, `overrides`, and `risk`.
2. **`Start-Process` delegation mismatch** ([lib/rubik/security/classifier/pwsh_rules.rb](../../lib/rubik/security/classifier/pwsh_rules.rb#L166-L179)): `Start-Process` declares `delegates_to: DelegationConfig.new(mode: :rest_are_argv)` instead of extracting `-FilePath` / `-ArgumentList`. In practice, `Start-Process -FilePath cmd.exe -ArgumentList "/c del foo"` only reaches inner matching by accident because `-FilePath` misses lowercase `"-filepath"`, causing `cmd.exe` to act as the first positional token. If option matching is fixed to be case-insensitive without updating delegation, `-FilePath` and `-ArgumentList` would be consumed and `remaining_positional` would become empty.
3. **Zero YAML PowerShell rules:** There are **200** YAML files in [lib/rubik/security/classifier/commands/](../../lib/rubik/security/classifier/commands/), and none define `pwsh`, `powershell`, or PowerShell cmdlets (`Invoke-*`, `Start-Process`, `Start-Job`, `iex`).

### Missing High-Priority Cmdlets, Aliases, and Delegation Shapes

Currently absent from `PwshRules` (falling through to `:unknown` / `:high` unless nested inside a missed AST construct):

| Category | Missing Cmdlets / Aliases | Risk / Why It Matters |
| :--- | :--- | :--- |
| Arbitrary code execution & delegation | `Invoke-Expression` (`iex`), `Invoke-Command` (`icm`), `Invoke-Item` (`ii`), `Start-Job` (`sajb`), `Start-ThreadJob`, `Register-ScheduledTask`, `ForEach-Object` (`foreach`, `%`) | Execute strings or scriptblocks as arbitrary code; need expression/scriptblock delegation instead of flat `argv`. |
| File & registry mutation | `Copy-Item` (`cp`, `cpi`, `copy`), `Move-Item` (`mv`, `mi`, `move`), `New-Item` (`ni`), `Rename-Item` (`rn`, `rni`), `Clear-Content` (`clc`), `Set-Item` (`si`), `Set-ItemProperty` (`sp`), `New-ItemProperty`, `Remove-ItemProperty` (`rp`) | Everyday filesystem and Windows Registry mutations lacking explicit path/option metadata and aliases. |
| Security, policy & privilege | `Set-ExecutionPolicy`, `Add-Type`, `New-Object`, `Enable-PSRemoting`, `Set-MpPreference`, `Add-MpPreference`, `netsh`, `reg`, `schtasks`, `icacls`, `takeown`, `sc.exe` | Policy bypass, inline C# compilation (`Add-Type`), COM/.NET object creation, Defender tampering, ACL/service control. |
| Environment & process inspection | `Get-Item` (`gi`), `Get-ItemProperty` (`gp`), `Get-Process` (`gps`, `ps`), `Get-Service` (`gsv`), `Get-Location` (`gl`, `pwd`), `Set-Location` (`sl`, `cd`, `chdir`), `Push-Location` (`pushd`), `Pop-Location` (`popd`), `Test-Path`, `Select-String` (`sls`), `Where-Object` (`where`, `?`), `Write-Output` (`echo`, `write`) | Common read-only/navigation cmdlets; without `Set-Location`/`Push-Location`, `PathPolicy` cannot track directory context across chained commands. |
| Script & archive helpers | `Expand-Archive`, `Compress-Archive`, `Unblock-File`, `Tee-Object` (`tee`), `Export-Csv` (`epcsv`), `Out-String` | Common file-writing or mark-of-the-web bypass cmdlets. |

---

## Inventory 2: `Parsers::PowerShell` vs. `Parsers::Bash` + `BashExtractors`

Sources:
- [lib/rubik/security/classifier/parsers/powershell.rb](../../lib/rubik/security/classifier/parsers/powershell.rb#L1-L192) (192 lines)
- [lib/rubik/security/classifier/parsers/bash.rb](../../lib/rubik/security/classifier/parsers/bash.rb#L1-L324) (324 lines)
- [lib/rubik/security/classifier/parsers/bash_extractors.rb](../../lib/rubik/security/classifier/parsers/bash_extractors.rb#L1-L248) (248 lines)

### Structural Parity Matrix

| Construct / Capability | `Parsers::Bash` + `BashExtractors` | `Parsers::PowerShell` | Verified Probe Result (`shell: "pwsh"`) |
| :--- | :--- | :--- | :--- |
| Recursion depth guard | `MAX_AST_DEPTH = 128` (`bash.rb:13, 41`) | **Missing** | Unbounded recursion on deeply nested scriptblocks. |
| `&&` / `\|\|` list operators | Full `walk_list_node` capturing `operator_before` (`bash.rb:122-140`) | **Missing** (`walk_statements` only tracks `;` and `\n`, `powershell.rb:64-76`) | `Get-ChildItem && Remove-Item foo` → `op=nil` on second invocation. |
| Subexpressions `$(...)` | `command_substitution` + `find_nested_substitutions` on args, command names, tests, and redirect targets (`bash.rb:68, 198-208, 231-257`) | **Missing** | `Get-Content "$(Remove-Item foo)"` → **`readonly/low`** (payload stays a flat string). |
| Process substitution `<(...)` / `>(...)` | Handled (`bash.rb:70`) | Not applicable (Bash syntax) | Handled via `ShellResolver::BASH_REQUIRED` routing to bash. |
| Call operator with variable (`& $var`) | `command_name` + Engine `argv[0].start_with?("$")` check (`classifier.rb:67`) | **Bug**: `argv << node_text(...) if argv.empty?` drops `$cmd` because `"&"` was already appended (`powershell.rb:105-107`) | `& $cmd arg1` → `argv=["&", "arg1"]`. |
| Scriptblock invocation (`{ ... }.Invoke()`) | Subshell walked via `walk_subshell` (`bash.rb:66`) | **Missing** (no invocation-expression / member-invocation handling) | `{ Remove-Item foo }.Invoke()` → **`readonly/low`** (`0` invocations). |
| Env var assignments (`$env:VAR = ...`) | Captured in `assignments` (`bash_extractors.rb:161-169`); classified by `Engine#apply_assignment_payloads` (`classifier.rb:98-157`) and `Delegation::EXECUTED_ENV_VARS` | **Missing** (`CommandInvocation#assignments` is never populated) | `$env:GIT_SSH_COMMAND = "evil"; git status` → **`readonly/low`** (assignment dropped). |
| Splatting (`@params`, `@args`) | N/A | **Missing** (treated as plain positional token) | `Remove-Item @params` → `argv=["Remove-Item", "@params"]`, `:local_effects/medium`. |
| Redirection parsing & shared predicate | `BashExtractors.redirect_affects_classification` and `normalize_redirect_operator` (`bash_extractors.rb:46-75`) | **Hardcoded list** `[">", ">>", "2>", "2>>", "*>"].include?(op)` (`powershell.rb:156`) | `Get-Content foo 1> out.txt` → **`readonly/low`** (`1>` stays in `argv`); `2>&1` → `[[">", "", true]]` (target dropped). |
| Redirect target substitutions | Walked (`bash.rb:198-208`) | **Missing** | Substitutions inside redirect targets are never walked. |
| Backgrounding (`&` / `Start-Job`) | `mark_last_background` sets `is_background: true` (`bash.rb:103, 122, 315-319`) | **Missing** (`is_background` always `false`) | `Start-Job -ScriptBlock { Remove-Item foo }` walks the block as `context: "script_block"` with `is_background: false`. |
| Compound `command_name_expr` (`& { ... }`) | N/A | Partial: walks nested `script_block` nodes (`powershell.rb:103-105`) | `& { Get-ChildItem; Remove-Item foo }` extracts nested commands alongside `argv=["&"]`. |
| `operator_before: "\|"` in pipelines | Sets `position_in_pipeline`, `pipeline_length` | Walks direct `command` children of `pipeline_chain` (`powershell.rb:78-94`) | `Get-Process \| Stop-Process -Force` extracts both invocations with `pos=0/2`, `pos=1/2`. |
| Here-strings (`@"..."@`, `@'...'@`) | `heredoc_redirect` / `herestring_redirect` handled | **Not modeled** | Treated as generic element text. |
| Path policy (`PathPolicy`) | Full POSIX + Windows drive root checks (`path_policy.rb:88-100`) | Shared with Engine | `Get-ChildItem \| Out-File C:\Windows\System32\evil.dll` → `dangerous/high`; `Get-Content -Path C:\Windows\System32\drivers\etc\hosts` → `readonly/low`. |

---

## Prioritized Parity Checklist (Gating `default_shell(:windows)` Change)

Complete these before changing `ShellResolver.default_shell(:windows)` from `"cmd"` to `"pwsh"`:

### P0 — Blockers (Confirmed `readonly/low` Bypasses)

- [ ] **Recurse into PowerShell subexpressions `$(...)`:** Walk `sub_expression` nodes inside command arguments, command names, double-quoted expandable strings, and redirect targets in `Parsers::PowerShell` so `Get-Content "$(Remove-Item foo)"` never classifies as `readonly/low`.
- [ ] **Walk scriptblock member invocations (`{ ... }.Invoke()`):** Ensure `Parsers::PowerShell` extracts and walks `script_block` nodes inside `invocation_expression` / `member_access_expression` chains (and fail closed if unparseable).
- [ ] **Capture `$env:` assignments:** Parse `assignment_expression` nodes targeting `$env:*` into `CommandInvocation#assignments` (or sibling invocations) so `Engine#apply_assignment_payloads` and `Delegation::EXECUTED_ENV_VARS` see payloads such as `$env:GIT_SSH_COMMAND = "evil"`.
- [ ] **Fix stream-numbered and merging redirects (`1>`, `2>&1`, `*>>`, etc.):** Unify `Parsers::PowerShell#parse_redirection` with `BashExtractors.redirect_affects_classification` / `normalize_redirect_operator` and handle tree-sitter's representation of `1>` and `2>&1`.

### P1 — High Priority (Delegation & Option Matching Integrity)

- [ ] **Case-insensitive option matching for PowerShell:** Normalize option keys when `PwshRules.powershell_shell?(shell)` is true in `Matcher::Options` (or normalize in `CommandDef` lookup) so `-FilePath`, `-Recurse`, `-Force`, `-Path`, and `-ArgumentList` honor `takes_value`, `captures_directory`, `overrides`, and `risk`.
- [ ] **Fix `Start-Process` delegation:** Inspect `-FilePath` and `-ArgumentList` explicitly instead of relying on `:rest_are_argv` fallback behavior.
- [ ] **Add `Invoke-Expression` (`iex`), `Invoke-Command` (`icm`), `Start-Job` (`sajb`), and `ForEach-Object` (`%`) rules:** Add `PwshRules` definitions with expression/scriptblock delegation.
- [ ] **Fix `& $var` command extraction:** Stop dropping `command_name_expr` in `Parsers::PowerShell#extract_command` when `"&"` is already in `argv`, so variable-expanded call targets surface as `dangerous/high` or `unknown/high`.
- [ ] **Handle `&&` / `||` operators and `MAX_AST_DEPTH`:** Match `Parsers::Bash`'s `MAX_AST_DEPTH = 128` guard and preserve `operator_before` across PowerShell 7 pipeline chains (`&&`, `||`).

### P2 — Parity & Ergonomics (Before Calling `pwsh` Default Production-Ready)

- [ ] **Expand `PwshRules` vocabulary (or migrate to YAML):** Cover core file/registry/security cmdlets (`Copy-Item`, `Move-Item`, `New-Item`, `Rename-Item`, `Clear-Content`, `Set-ExecutionPolicy`, `Add-Type`, `New-Object`, `Set-Location`, `Push-Location`, `Pop-Location`, `Select-String`, `Test-Path`) and their standard aliases.
- [ ] **Flag splatting (`@var`) conservatively:** Escalate splatted arguments on mutating or unknown cmdlets rather than treating `@params` as a benign positional filename.
- [ ] **Tighten `strict` mode selectively:** Audit which `PwshRules` cmdlets can move from `strict: false` to `strict: true` once their common parameter sets are declared.
- [ ] **Re-run cross-shell parity tests on Windows CI:** Add a dedicated parity test suite asserting equivalent verdicts between Bash and PowerShell spellings for every P0/P1 vector before flipping `ShellResolver.default_shell(:windows)`.

---

## Reproducing the Probe

The findings above were verified directly against `HEAD` (`641ea068`) with:

- `PwshRules.definitions.values.uniq.size` → `17`; `PwshRules.definitions.size` → `39`.
- `Dir.glob("lib/rubik/security/classifier/commands/*.yaml").size` → `200`.
- `Rubik::Security::Classifier::Engine.classify_expression(expr, shell: "pwsh")` and `Parsers::PowerShell.parse(expr)` across the 23 representative PowerShell expressions summarized above.
