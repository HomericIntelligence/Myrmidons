# Main Protection and Merge Queue

## Required checks on `main`

The active repository ruleset is `homeric-main-baseline` (ID `15556489`). Its
Myrmidons contract requires exactly seven GitHub Actions contexts:

| Job name (exact GitHub context) | Job key in YAML |
| --- | --- |
| `lint` | `lint` |
| `unit-tests` | `unit-tests` |
| `security/dependency-scan` | `security-dependency-scan` |
| `security/secrets-scan` | `security-secrets-scan` |
| `build` | `build` |
| `schema-validation` | `schema-validation` |
| `deps/version-sync` | `deps-version-sync` |

The machine-readable required-context contract is
[`configs/github/merge-queue-policy.json`](../configs/github/merge-queue-policy.json).
The workflow also emits `forbid-suppressions`, `package`, `typecheck`,
`install`, and the `required-checks-gate` aggregate. These contexts are not part
of the live seven-context contract. The aggregate needs every other job in
`_required.yml`. It fails if any needed result is not `success`. The later
ruleset cutover makes `required-checks-gate` the sole required context. This
workflow change does not change the live ruleset. The separate `release`
workflow is also not required.

The required workflow runs for all relevant event paths:

- `pull_request` targeting `main`;
- `push` to `main`;
- `merge_group` with action `checks_requested`.

The merge-group trigger makes the same required contexts available on the
synthetic commit GitHub builds for the queue. It does not alter pull-request or
push behavior.

The separate `merge-queue-smoke` job supplements these checks. It does not emit
the seven required contexts, so its success alone cannot satisfy the queue.

## Observed active queue and historical staged policy

Read-back on 2026-09-12 confirmed that ruleset `15556489` already has an active
merge queue using `HEADGREEN` and at most `2` concurrent queue builds. The seven
required contexts remain unchanged. This workflow-trigger repair does not
modify the live ruleset.

The policy JSON and offline fixtures retain the historical staged proposal
below, including `ALLGREEN` and `10` builds. Those values describe the proposal,
not the observed active queue, and do not authorize replacing its settings.

| Setting | Historical staged value |
| --- | --- |
| Target branch | `main` |
| Merge method | `SQUASH` |
| Grouping strategy | `ALLGREEN` |
| Maximum queue builds | `10` |
| Maximum entries merged per group | `5` |
| Minimum entries per group | `1` |
| Minimum wait | `5` minutes |
| Required-check timeout | `60` minutes |

Issue #765 tracks activation and representative queue-smoke evidence. A
workflow subscription or an active ruleset alone does not prove that all seven
required checks completed on a queued commit.

## Central Odysseus activation contract

[Odysseus issue #386](https://github.com/HomericIntelligence/Odysseus/issues/386)
is the umbrella tracker for the merge queue rollout. The current implementation
and activation authority is
[Odysseus PR #417](https://github.com/HomericIntelligence/Odysseus/pull/417).
The queue is already active as observed above. Any future policy change needs
separate central approval and live read-back; this Myrmidons change has not
mutated GitHub ruleset state. Odysseus is the sole activation authority; this
dataset repository intentionally contains no administrator-level mutator and must not
duplicate one. The central authority must consume Myrmidons's repository-owned
policy while preserving the full fail-safe preservation, read-back, and
rollback contract below.

The prospective first-activation contract below applies when no queue rule is
present. It is not an instruction to append a second rule or replace the
observed active settings. The Odysseus activation implementation must:

1. Consume
   [`configs/github/merge-queue-policy.json`](../configs/github/merge-queue-policy.json)
   as the repository-owned source for the Myrmidons queue settings and seven
   required contexts. It must not copy those values into an Odysseus-specific
   fixed Myrmidons payload.
2. Require the target include list to equal only `refs/heads/main` and require
   the exclusion list to be empty before mutation.
3. Patch the current live `homeric-main-baseline` GET response by appending only
   the approved `merge_queue` rule. It must preserve the exact seven contexts,
   the repository-role bypass actor, conditions, enforcement, pull-request
   policy, and every other unrelated rule without reconstruction.
4. Save a durable pre-change snapshot, read the ruleset back after mutation,
   and verify the complete intended state. An ambiguous write, failed read-back,
   or preservation mismatch must fail closed and restore the snapshot.
5. Retain the snapshot whenever restoration or its verification is incomplete,
   and require operator inspection before any retry.

The offline fixtures and tests in this repository validate the input and
preservation contract without performing GitHub API writes. The mutation,
read-back, rollback, and live smoke evidence belong only to Odysseus.

## Verification after activation

After the central Odysseus activation reports verified success:

```bash
gh api repos/HomericIntelligence/Myrmidons/rulesets/15556489 \
  --jq '.rules[]
        | select(.type == "merge_queue"
          or .type == "required_status_checks")'
```

Then queue one representative pull request. Record the
`merge_group/checks_requested` run, all seven successful check contexts, and
the queued squash merge on issue #765. Do not treat this repository-only PR as
live activation evidence.

## Design notes

- The live ruleset keeps `strict_required_status_checks_policy: false`; the
  queue tests the synthetic commit that will actually merge.
- Path-filtered workflows must not become required checks because they can
  skip unrelated changes and leave a required context pending forever.
- `release` (`.github/workflows/release.yml`) remains intentionally optional.
  It emits the ecosystem CI-board signal and publishes only on tags.

## CI security scans — blocking rationale

The two security required-checks behave very differently on purpose. The
asymmetry is deliberate, not an oversight.

### `security/secrets-scan` (gitleaks) — **hard block**

- **What it does:** runs `gitleaks detect --source . --config .gitleaks.toml --no-git -v` over the full tree on every PR.
- **Why it blocks:** a leaked secret in source is an immediate, irrecoverable
  security incident — once a credential is pushed to a public-history branch it
  must be treated as compromised even if the commit is later removed. There is
  no acceptable "merge now, rotate later" workflow for this class of finding.
- **No `continue-on-error` allowed.** The gitleaks step intentionally has no
  `continue-on-error: true` and no `|| true`. Two regression guards enforce
  this repo-wide:
  - `forbid-continue-on-error` (pre-commit + CI) — a pygrep hook in
    `.pre-commit-config.yaml` that blocks `continue-on-error: true` anywhere
    under `.github/workflows/`.
  - `forbid-advisory-warnings` (pre-commit + CI) — blocks `|| true` patterns in
    workflow `run:` blocks so an author cannot silently downgrade gitleaks to
    advisory mode.
- **False positives** are handled exclusively via `.gitleaks.toml` allowlist
  entries with `# gitleaks-allowlist: <justification>` comments. See the
  Gitleaks allowlist section of [AGENTS.md](../AGENTS.md).

### `security/dependency-scan` (pip-audit + Trivy) — **mixed policy**

The required job runs the canonical CI wrapper. Its two scanners have different
finding policies; tool execution failures are blocking in both cases:

- **`pip-audit`** audits the Python developer environment installed from
  `pyproject.toml` and `uv.lock`. Unignored advisories fail the job. The existing
  explicit, dated `--ignore-vuln <ID>` list excludes only those advisories.
  Myrmidons has no runtime PyPI dependencies, but its validator and audit tools
  have dependencies maintained in this repository. Upgrade a vulnerable locked
  tool when a supported fix exists; do not add an ignore to avoid that repair.
- **`Trivy filesystem scan`** runs with `--exit-code 0` (vulnerability findings
  non-fatal). Install/extraction failures still fail the step — we want to
  know when the scanner stops working, just not when it reports a HIGH against
  an upstream package.
- **How exceptions are tracked:** the inherited dated audit exclusions are in
  `scripts/run_ci_local.sh`. They do not convert all dependency findings into
  informational output. The Trivy finding policy remains informational; this
  documentation correction does not change either scanner's exit handling.

### Quick reference

| Job | Behaviour | Reason |
| --- | --- | --- |
| `security/secrets-scan` | Hard block. Any gitleaks hit fails the PR. | Leaked secrets are irrecoverable; rotation is not a substitute for prevention. |
| `security/dependency-scan` | Unignored pip-audit findings block; Trivy findings are informational. Scanner errors block. | Locked developer tools are maintained here; existing dated exclusions and Trivy policy remain explicit. |
