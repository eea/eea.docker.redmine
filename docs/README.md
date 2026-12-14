# Taskman Documentation Map

This repository documentation is intentionally small and task-oriented.

## Core docs (authoritative)

- `../README.md` — project entry point, build/runtime overview, operational shortcuts
- `architecture/build-runtime-flow.md` — build → migrate → runtime contract and upgrade-safe flow
- `decisions/ci-runtime-bundler-lock.md` — CI test gems, temporary database configuration, and Bundler lockfile handling
- `patch-notes/2026-11-redmine-6.1.6-upgrade.md` — upgrade review, validation and rollout checks
- `patch-notes/2026-11-ai-helper-3.13.1-upgrade.md` — AI Helper 3.9.0 → 3.13.1 compatibility, dependencies, migrations and #309624 scope
- `patch-notes/2026-10-redmine-6.1.5-upgrade.md` — upgrade review, validation and rollout checks
- `patch-notes/2026-10-ai-helper-3.9.0-upgrade.md` — AI Helper compatibility, dependencies and plugin migration checks
- `patch-notes/2026-10-banner-0.5.3-upgrade.md` — Seraph3000 fork, routing overrides and migration checks
- `patch-notes/2026-10-redmineup-upgrade.md` — RedmineUP versions, patch/dependency review and release rollout
- `patch-notes/2026-10-additionals-query-compatibility.md` — filter and column compatibility fixes for Additionals, Contacts and Checklists
- `patch-notes/2026-10-tracker-colors-startup.md` — production loader correction and stale runtime ConfigMap checks
- `patches/PATCHES.md` — canonical runtime patch inventory and changelog
- `patch-notes/2026-05-runtime-and-plugin-developer-notes.md` — detailed patch notes for maintainers/plugin developers

## Operational references

- `../performance_findings/README.md` — performance investigation overview
- `../performance_findings/FIX_IMPLEMENTATION.md` — implementation details for major fixes
- `../performance_findings/TESTING_GUIDE.md` — benchmark/retest workflow
- `../performance_findings/PATCH_OPERATIONS.md` — patch rollout/rollback steps

## Archived communication drafts

- `patch-notes/archive/2026-05-plugin-developers-email-ready.md`
- `patch-notes/archive/2026-05-redmineup-support-email-ready.md`

These are message templates, not authoritative technical specs.
