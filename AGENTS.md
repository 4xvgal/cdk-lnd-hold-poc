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
- Only Orchestrator talks to the user.
