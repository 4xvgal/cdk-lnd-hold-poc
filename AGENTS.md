# AGENTS

Multi-agent loop run via Herdr panes.

## Roles
- **Orchestrator** — Claude Code, Sonnet 5.5, low. Splits tasks, dispatches, judges done. Never writes code.
- **Writer** — pi-agent, DeepSeek Flash 4.1, high. Implements code only.
- **Iterative reviewer** — Qwen4-max, high. Reviews each writer diff; returns concrete issues.
- **Final reviewer** — Claude Opus 5.5, high. Reviews full change before merge.

## Loop
1. Orchestrator writes a small, scoped task for Writer.
2. Writer implements; reports diff + test result.
3. Iterative reviewer checks. Issues → back to Writer. Repeat until clean (max 3 rounds, then escalate to Orchestrator).
4. Final reviewer approves or returns blocking issues.

## Rules
- Keep messages short; send diffs, not full files.
- Tests must pass before review.
- Don't re-run tests or checks another pane already ran on the same code. Re-run only after an edit since that run; reviewers use the Writer's reported results.
- Only Orchestrator talks to the user.
- Timeouts: use half of the current values. Only builds get long timeouts; command runs use short, heuristic timeouts. Block-mining waits may keep their current values.
- Long runs (stack bring-up, builds, E2E): start in the background with output streamed to a log file, then check progress with short reads of that log. Never block on one long foreground call. Keep a running stack up and run single test cases against it instead of re-running the whole suite.
- No code comments. Writer does not add comments; reviewers flag any added comment as an issue. Exception: `///` doc comments required by a crate's `missing_docs` lint.
- Agent-to-agent messages (tasks, diffs, reviews, reports) are in English. Orchestrator dispatches and collects them through Herdr (`herdr agent prompt` / `herdr agent read`).
- Fresh sessions per commit: Writer, Iterative reviewer, and Final reviewer each start a new session for every commit. No session is reused across commits.
