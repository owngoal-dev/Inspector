# Inspector

iOS process inspector (UIKit app `Inspector/`, daemon `Inspectord/`, CLI `InspectorCLI/`).

Run `make check`, `make harness`, and `make deb-all` to verify changes.

## PR Review & Hygiene

- Every pull request must include `## AI assistance` and `## Self Agent Review Report` covering Stage 1 (Requirement), Stage 2 (Implementation approach), and Stage 3 (Code & Verification) per `.github/pull_request_template.md`; `.github/workflows/pr-hygiene.yml` enforces this check.
- `.github/workflows/pr-review.yml` runs an automated staged Claude Code review (`.github/prompts/auto-code-review.md`) after `CI` and on a 4-hourly fallback sweep, publishing one advisory review signed by `Inspector Bot` (description-only updates auto-re-review only after `needs_evidence`/`needs_clarification`; other description-only re-reviews can be triggered manually with `pr_number`).
