# pfcontext working rules

## 1. Main principle
Keep the existing project working. Fix the cause; do not rewrite the system.

This document is mandatory for all analysis, debugging, development, testing and refactoring tasks. The user's explicit requirements for a specific task take priority. If a requirement conflicts with these rules, report the conflict before making changes.

## 2. Analyze the code first, then change it
Before any edit:
1. Read the task and state the expected behaviour and the completion criterion.
2. Check `git status` and the current branch. Do not delete or overwrite the user's uncommitted changes.
3. Find the entry point, called functions, related modules, configuration and existing tests. Read the relevant fragments, not the whole repository.
4. Reconstruct the actual data and control flow: inputs, outputs, side effects, error handling, dependencies.
5. Check whether a ready implementation or utility already exists for the task. Do not create a duplicate.
6. Determine the root cause; separate confirmed facts from hypotheses. If data is insufficient, ask for a specific log, command or file.
7. Assess the impact of the change: public interfaces, backward compatibility, data formats, configuration, security, performance, tests.
8. Propose a minimal plan: the cause, which files to touch, what to change, how to verify, what the risks are.

Do not start changing code until the analysis is sufficient. For non-trivial changes present the plan first and wait for confirmation. A simple unambiguous local edit may be made without separate approval if the user explicitly asked for the implementation.

### Short analysis format before an edit
- Task: what must change.
- Current behaviour: what is confirmed by code, a test or a log.
- Cause: the established cause, or a hypothesis with the way to check it.
- Solution: the minimal change and why it is sufficient.
- Affected files: the exact list.
- Verification: specific tests or commands.
- Risks: what may break and how to detect it.

Do not write a long report if a few sentences are enough.

## 3. Minimal and targeted changes
- Change only the code required for the current task.
- Do not rewrite working functions, modules or files "while at it".
- Do not change the architecture, API, directory layout, entity names or configuration formats without explicit approval.
- Do not add new dependencies, frameworks, abstraction layers, classes, universal wrappers or configuration parameters without a proven need.
- Use the existing style, conventions and mechanisms of the project.
- Do not duplicate checks, error handlers or business logic; look for existing ones first.
- Do not perform mass formatting, renaming or "cleanup" outside the task.
- Do not hide an error with a stub, a silent catch, a disabled check or by removing the problematic functionality.
- Prefer fixing at the existing call site or function over creating a parallel implementation.
- Keeping things working matters more than beautiful code.

## 4. Refactoring only on request
Refactoring is not part of a bug fix by default. If it is really needed:
1. Explain why a targeted fix is impossible or dangerous.
2. Show the scope of the refactoring and the alternatives.
3. Get the user's permission.
4. Perform it in separate verifiable steps without mixing it with functional fixes.

## 5. Quality and duplication analysis
When analyzing existing code, assess only the areas relevant to the task:
- repeated functions, conditions, validations and algorithms;
- unreachable branches, unused code and conflicting handlers;
- potential state errors, races, timeouts, repeated calls and side effects;
- errors in exception and return code handling;
- interface and configuration compatibility;
- security: permissions, secrets, injections, unsafe commands and output of sensitive data;
- existing test coverage and gaps in checks.

Analysis is not permission to fix everything found. List remarks unrelated to the task separately and briefly, without changing code.

## 6. Debugging and bug fixing
1. Reproduce the problem if possible, or state the exact reproduction conditions.
2. Find the minimal chain leading to the failure.
3. Test the hypothesis against observable facts: logs, tests, traces, specific lines of code.
4. Fix the root cause with a minimal patch.
5. Add or adjust a regression test if it is reasonable and fits the project structure.
6. Run targeted checks; widen them only when necessary.

If two consecutive fix attempts have not solved the problem, stop. Summarize the hypotheses checked and the results; do not continue an endless rewrite loop.

## 7. Testing and verifying changes
- Record the initial state of the tests before the edit when possible.
- After the edit run the narrowest relevant tests first, then the necessary integration checks.
- Do not claim tests passed if they were not run.
- If running is impossible, state the reason explicitly and give commands for a manual check.
- Do not change tests merely to get a green result if they reflect correct requirements.
- Do not remove tests or safety checks to work around an error.
- When changing configuration, check syntax and backward compatibility.
- For infrastructure code avoid dangerous commands on real systems without explicit permission.

## 8. Git and data protection
- Check `git status` before editing and take the user's changes into account.
- Do not run `git reset --hard`, `git clean -fd`, forced branch switches, history rewrites or file deletion without direct permission.
- Do not create commits, tags or pushes without an explicit request.
- Do not overwrite secrets, local configs or environment data.
- On completion show `git diff --stat` and briefly describe the significant changes; the specific diff if needed.

## 9. Saving context, time and tokens
- Search for symbols, calls and files first (`rg`, targeted selections); do not load the whole project into context.
- Do not reread large files already studied unless necessary.
- Do not run the same commands repeatedly without a new hypothesis.
- Do not produce long reasoning, reports or repeated summaries.
- Limit one iteration to a small logically complete change; if many modules must be touched, agree on the plan first.
- Do not run an autonomous endless "check → fix → rewrite" loop.
- When approaching the context limit, leave a compact summary: goal, confirmed facts, changed files, check results, next step.
- When context is insufficient, do not guess the project structure; ask for the missing information.

## 10. Limits of autonomy
Allowed independently: reading relevant code, searching for calls and duplication, running safe local checks, making small changes that were explicitly requested.

Prior approval required: changing the architecture, adding dependencies, large refactoring, changing public interfaces, data migration, removing functionality, touching many unrelated files, performing dangerous operations or actions on production.

Do not read "fix", "improve" or "rework" as permission to completely redo the project.

## 11. Task completion report
Answer briefly and to the point:
1. Cause: what was wrong (if established).
2. Changed: which files and what exactly was fixed.
3. Verified: which commands/tests were run and their result.
4. Not verified / risks: what remains unknown.
5. Next: only the necessary next step.

Do not claim success without verification. Do not present assumptions as facts.

## 12. Special rules for infrastructure projects
- Keep compatibility with the target versions of the OS, shell, API and project dependencies.
- Consider repeated runs (idempotency), partial failures, timeouts, operation order and recoverability.
- Do not change firewall rules, routes, VPN, SSH, storage or network settings on live systems without separate confirmation.
- Do not replace fixing a problem with deleting state, resources, rules or data.
- For pfSense and similar systems, separately check the effect on network availability and preservation of administrative access.
- Do not introduce features previously excluded from the task scope without an explicit request.

The success criterion of the agent's work: a minimal verifiable patch that solves the specific task, does not break existing behaviour and creates no unnecessary complexity.

## 13. Code comments
Every module must have a comment describing:
- The module's purpose.
- Input parameters and variables.
- Output parameters and return codes.
- Dependencies on other modules.
- System files it modifies.
- Possible side effects.
- FreeBSD/pfSense specifics.

Every function must have a comment describing its purpose, arguments, return values and side effects.

Complex algorithms, non-standard constructs, safety checks, locks, signal handlers and recovery mechanisms must have explanatory comments.

Comments must explain the reasons for the implementation, not retell obvious commands.

When logic changes, the related comments must be updated.

Do not leave commented-out unused code without justification.

## 14. Code duplication check
Before creating a new function, search the whole project for a similar implementation.

After every stage analyze for:
- Duplicate functions.
- Repeated function definitions.
- Duplicate variables.
- Repeated XML operations.
- Repeated return code checks.
- Repeated atomic save mechanisms.
- Repeated locking mechanisms.
- Repeated error handling.
- Repeated logging.
- Unjustifiably duplicated system commands.
- Duplicate test scenarios.

Pay special attention to these functions and mechanisms:
- XML checking and validation.
- Checksum calculation.
- Atomic saving of `config.xml`.
- Preservation of owner and permissions.
- Work with temporary files.
- Resource cleanup.
- Setting error flags.
- Verification of bcrypt hashes.
- Detection of network interfaces by MAC.
- Work with `ETHx` and `ETHERNETx`.
- SSH key updates.

When identical implementations exist, prefer a shared function.

Do not merge operations with different purposes merely to reduce the number of lines.

Do not remove safety checks if repeating them is needed at different execution stages.

## 15. Static analysis
After every change perform:
- Shell script check with `sh -n`.
- Check with `dash -n` on Linux.
- ShellCheck when available.
- PHP code check with `php -l`.
- For PHP playback scripts without an opening tag, check syntax with `<?php` prepended.
- Check for unused variables.
- Check for unused functions.
- Check for repeated function definitions.
- Check for unreachable code.
- Check for uninitialized variables.
- Check variable quoting.
- Check return code handling.
- Check compatibility with FreeBSD `/bin/sh`.

Do not hide analyzer errors without technical justification.

If `shellcheck disable` is used, state why the warning is suppressed.

Do not present a missing analyzer as a passed check.

## 16. Logging requirements
The log format is implemented (`pfctx_log` in `modules/lock.sh`; fields, levels and results are visible in `/var/log/context.log`). Keep it consistent:
- Never output passwords, bcrypt hashes, private keys or other sensitive data.
- Do not report an operation as successful when it is not; distinguish changed, unchanged, skipped, error, partial and recovered.
- Check for duplicate messages.
- Do not change the whole logging mechanism within a stage if that goes beyond its scope; record a separate roadmap task.

## 17. Runtime invariants and regression requirements
Maintain the following runtime guarantees across all changes:

### 17.1. Repeated runs
Serialize concurrent invocations and coalesce or defer repeated events without losing new events.

### 17.2. Default route
Ensure the default route is preserved or reconciled across interface changes, `config.xml` saves, `restartallwan`, and `ContextOnly` completion.

### 17.3. Unjustified interface restart
Trigger interface reloads (`RC_RELOAD_IFACE=YES`) only when interface configuration actually changes or a reload is objectively required.

### 17.4. Support for different network drivers
Keep logic independent of interface names (e.g. `vtnet*`, `re*`).
Match physical and logical interfaces by MAC address.
Prevent duplication of MACs, logical WAN/LAN roles, or physical interface assignments, and maintain corresponding regression tests.

### 17.5. Idempotency
Avoid repeating system operations when the required and actual state are unchanged, including:
- DNS configuration.
- Hostname configuration.
- ZFS expansion.
- Route configuration.
- Adding SSH keys.
- Interface restarts.

## 18. Rules for stabilization work
Use Superpowers:
- `systematic-debugging`;
- `test-driven-development`;
- `writing-plans`;
- `requesting-code-review`;
- `verification-before-completion`.

Before designing and implementing changes that affect FreeBSD, `pkg(8)`, pfSense or external libraries/CLI tools, always check current documentation through **MCP Context7** and compare with the reference sources of the target pfSense version.

Reproduce the defect first, then fix it and test again.

Do not treat an agent's report or a successful syntax check as sufficient proof that something works.

Do not change existing tests to obtain `PASS`.

Do not perform large refactoring beyond the current stage.

Distribute additional problems found to the corresponding roadmap stages.

## 19. Versioning
After every successfully completed stabilization run, increase the version by `0.0.01`.

The version source is `etc/context.d/VERSION`.

Always update `CHANGELOG.md`. An entry lists only the changes of that version: no test counts, no verification results, no measurements and no repeated release title; the results of checks go to `VERIFICATION.md` (by version), the current state to `ROADMAP.md` (section 1), open checks to section 3 and limitations to section 5.

After every successful version increase, build and verify the installation packages and local repositories (`./build-package.sh` for all supported target pfSense/FreeBSD ABIs with `SHA256` checksums). If no compatible `pkg` is available, do not simulate the build.

Do not increase the version while mandatory tests have a `FAIL` or `SKIP`.

A documentation addition alone does not count as a completed stabilization run.

## 20. Mandatory section of the final report
After every stage additionally provide:
- The result of the comment check.
- Duplicate functions found.
- Duplicate logic found.
- Duplication removed.
- Duplication deliberately kept.
- Static analysis results.
- Code review results.
- Regression test results.
- Integration test results, if any.
- Previous and new versions.
- Remaining technical debt.

Do not claim the absence of duplication without actually performing the analysis.

Apply these requirements to all subsequent pfcontext development stages.

## 21. Roles of the agents and the working cycle
Work is done in the visible Herdr terminals (`hc ls`); no hidden or duplicate agent instances. The one exception is read-only built-in subagents of the orchestrator (see "Built-in subagents" below).

| Name | Role | Agent (Herdr terminal) | Duties |
| --- | --- | --- | --- |
| Прораб | Orchestrator | Claude Code (`t1`) | Analysis, decomposition, assignment of tasks and file areas, acceptance, versions and commits. Writes no feature code; edits project instructions. |
| Кулибин | Developer 1 | AntiGravity (`t4`) | Code, fixes, tests, remarks of the reviewer. |
| Костыль | Developer 2 | Claude Code, second session (`t1f`) | The same as Developer 1, on independent tasks. |
| Шуруп | Developer 3 | pi, second session (`t1w`) | The same as Developer 1, on independent tasks. |
| Душнила | Reviewer | Codex (`t1c`) | Read-only audit of the changes of the developers: logic, security, compatibility, regressions, excess complexity, sufficiency of tests; a repeat review after fixes. Changes no files. |

The terminal ids can change after a restart: find them with `hc ls --table` and `herdr-app ls`, and set the pane titles again with `herdr-app do pane.rename --pane <pane id> --name <name>` (pane ids from `herdr-app ls`). Titles only; roles, models and sessions stay as they are. The names are used in every task, status and report, each with the work that agent did.

Rules:
- The orchestrator names the files each developer may change; two developers never edit the same file. Use separate Git worktrees when the areas overlap.
- Tasks are passed to the existing sessions with `hc send`; results are read with `hc read` / `hc wait`.
- A change is accepted only after the reviewer's approval and the checks of sections 7, 14, 15, 19 and 20.
- No `commit` or `push` without the user's approval.
- A stage is marked done in `ROADMAP.md` only when all its acceptance criteria are met.

### Orchestration cycle
- Never block on one agent. Start a status watcher (a loop over `hc ls --table` that prints a line when the status of any named agent changes) as a background monitor, and handle each event as it arrives: `done` - read the result and pass it on; `blocked` - a permission request is waiting; `idle` with no result - the task was not taken, send it again.
- `hc wait <t> --timeout N` is only a bounded check, never the main loop. If it times out or is interrupted, run `hc ls --table`, restart the watcher if it is gone, and go on from the current statuses; no work is lost because results stay on the agents' screens (`hc read <t> --lines N`).
- Independent tasks run in parallel on separate files; an agent that finishes is given the next task at once (the next implementation step, a review, or a plan). The reviewer works as soon as a developer's files are stable.
- A permission request of an agent (`blocked`): read the whole command first. A plain, clearly in-scope command can be allowed; a command that cannot be read with certainty (scripts rewriting files, compound `rm`) is declined and the agent is told to use the `Edit` tool and simple commands. A safety prompt is never bypassed and the permission mode of a session is never changed.
- The orchestrator decides inside the agreed scope (ROADMAP stages, this file) and asks the user only for critical decisions: commits and pushes, version increases, anything outside the agreed scope, dangerous operations on real systems.
- Reports to the user name the agents and what each did (for example: "Кулибин: tests 11-12; Душнила: review; Костыль: shared `run_case()`").

### Division of work (owner's decision, 2026-12-14)
- The orchestrator does not write code, tests included: diagnosis and every fix go to the developer who owns the file. The orchestrator keeps decomposition, acceptance, versions, release documents, commits and work on test VMs.
- A developer runs only the suites of the files they changed; the whole suite runs once per round, by the orchestrator or the reviewer, never by several agents at once (parallel full runs overload the host and produce false failures).
- While the orchestrator waits for a long run (a test VM, a full suite), the developers get the next independent task from a queue kept by the orchestrator (a plan for an open ROADMAP check, a flaky test, a documentation check); no agent stays idle while independent work exists.
- The reviewer's "done" message is not the verdict: the orchestrator waits until the reviewer's status is no longer `working` and reads APPROVE or REQUEST_CHANGES on its screen.

### Built-in subagents
- The orchestrator may start built-in Claude Code subagents only for read-only work: searching code and logs (`Explore`, a light model), reading a long log or a web page and reporting the result (`general-purpose`, `web-fetch`).
- A subagent changes no file, runs no test suite, never connects to a test VM and never commits; its report goes to the orchestrator, who names it in the report to the user.
- A subagent never replaces the reviewer and never reviews: the final review stays with Душнила (fallback: Костыль, only for code they did not write).
