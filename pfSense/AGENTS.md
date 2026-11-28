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
- `_ctx_file_hash`.
- `_sync_file_hash`.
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

The stage 5.0 report contains a repeated definition of `_ctx_file_hash` in `ContextOnly`. Check the actual source code and whether this duplication is justified.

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
During further stabilization, bring logging to a single format.

Proposed format:

```text
2026-11-25 15:51:53 [INFO] [pfcontext:0.4.08] [PID:89162] [ContextOnly] Context processing started
```

Include:
- Date and time.
- Message level.
- pfcontext version.
- Process PID.
- Run identifier.
- Module name.
- Trigger source, if it can be determined reliably.
- Operation result.
- Return code on error.

Support the levels `INFO`, `WARN`, `ERROR` and `DEBUG`.

Distinguish the states:
- Changed.
- Unchanged.
- Skipped.
- Error.
- Partially completed.
- Recovered.

Eliminate false messages about successful operations.

Do not output passwords, bcrypt hashes, private keys or other sensitive data.

Check for duplicate messages.

Do not change the whole logging mechanism within the current stage if that goes beyond its scope. Record a separate roadmap task.

## 17. Analysis of a real pfSense log
Study the provided `context.tar` (`etc/context.tar`), containing the stage 5.0 `context.log`.

Recorded observations:
- 15 runs of `ContextOnly`.
- 15 completions with `FINISH`.
- 6 atomic saves of `config.xml`.
- 9 runs without changes during the main XML synchronization.
- 6 restarts of interfaces and services.
- 3 runs of `ResizeFs`.
- 6 warnings about a missing WAN.
- No `ERROR` entries recorded.

Investigate the following scenarios:

### 17.1. Repeated runs
Series of runs at `14:47:40–14:47:43` and `15:00:53–15:00:56`.
Establish the sources of the repeated events and determine whether serialization, coalescing or deferred processing of events is needed.
Do not lose new events when coalescing repeated runs.

### 17.2. Default route
Investigate the disappearance of the route after the WAN restart at `15:00:54–15:00:56`.
Check the routing state:
- Before changing interfaces.
- After running `ifconfig`.
- After setting the gateway.
- After saving `config.xml`.
- After `restartallwan`.
- After `ContextOnly` finishes.

### 17.3. Unjustified interface restart
Investigate the scenario at `15:00:54`, where after rebuilding interfaces the XML checksum did not change but `RC_RELOAD_IFACE` remained `YES`.
Check the processing of `ETHx_TYPE`, `ETHERNETx_TYPE` and `net.pid`.
Determine whether there was an objective need for the restart.

### 17.4. Support for different network drivers
Confirm that the logic does not depend on interface names.
The real log shows successful processing of:
- `vtnet0`;
- `vtnet1`;
- `re0`;
- `re1`.

Matching of physical and logical interfaces must be done by MAC address.
Check that there is no duplication of MACs, logical WAN/LAN roles or physical interface assignments.
Add corresponding regression tests.

### 17.5. Idempotency
Check whether the following really need to be repeated:
- DNS configuration.
- Hostname configuration.
- ZFS expansion.
- Route configuration.
- Adding SSH keys.
- Interface restarts.

When the required and actual state are unchanged, repeated system operations must not be performed without justification.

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

Always update `CHANGELOG.md`.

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
