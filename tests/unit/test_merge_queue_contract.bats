#!/usr/bin/env bats

setup() {
    ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    POLICY="${ROOT}/configs/github/merge-queue-policy.json"
    FIXTURE="${ROOT}/tests/fixtures/github/myrmidons-ruleset-before.json"
    WORKFLOW="${ROOT}/.github/workflows/_required.yml"
    SMOKE="${ROOT}/.github/workflows/merge-queue-smoke.yml"
    MUTATOR="${ROOT}/tools/github/configure-merge-queue.sh"
    FAKE_GH="${ROOT}/tests/fixtures/github/fake-gh.sh"
}

assert_main_only_scope() {
    jq --exit-status '
        .conditions.ref_name == {
            exclude: [],
            include: ["refs/heads/main"]
        }
    ' "$1" >/dev/null
}

assert_required_contexts_unconditional() {
    workflow="$1"

    while IFS= read -r context; do
        count="$(yq eval "[.jobs[] | select(.name == \"${context}\")] | length" "$workflow")"
        [ "$count" -eq 1 ] || return 1

        yq eval --exit-status ".jobs[] | select(.name == \"${context}\") | has(\"if\") | not" \
            "$workflow" >/dev/null || return 1
        yq eval --exit-status ".jobs[] | select(.name == \"${context}\") | has(\"needs\") | not" \
            "$workflow" >/dev/null || return 1
    done < <(jq --raw-output '.required_contexts[]' "$POLICY")
}

assert_required_checks_gate_contract() {
    workflow="$1"

    yq eval --exit-status '
        (.jobs | has("required-checks-gate")) and
        .jobs["required-checks-gate"].name == "required-checks-gate" and
        ([.jobs[] | select(.name == "required-checks-gate")] | length) == 1
    ' "$workflow" >/dev/null || return 1

    yq eval --exit-status '
        .jobs["required-checks-gate"].if == "${{ always() }}" and
        .jobs["required-checks-gate"].permissions.contents == "read" and
        (.jobs["required-checks-gate"].permissions | length) == 1 and
        (.jobs["required-checks-gate"]["timeout-minutes"] | tag) == "!!int" and
        .jobs["required-checks-gate"]["timeout-minutes"] >= 1 and
        .jobs["required-checks-gate"]["timeout-minutes"] <= 30 and
        .jobs["required-checks-gate"]["runs-on"] != null and
        (.jobs["required-checks-gate"] | has("uses") | not) and
        (.jobs["required-checks-gate"] | has("with") | not) and
        (.jobs["required-checks-gate"] | has("secrets") | not)
    ' "$workflow" >/dev/null || return 1

    expected_needs="$(yq eval '.jobs | keys | . - ["required-checks-gate"] | sort | join(" ")' "$workflow")"
    actual_needs="$(yq eval '.jobs["required-checks-gate"].needs | sort | join(" ")' "$workflow")"
    [ -n "$expected_needs" ] || return 1
    [ "$actual_needs" = "$expected_needs" ] || return 1

    needs_count="$(yq eval '.jobs["required-checks-gate"].needs | length' "$workflow")"
    needs_unique="$(yq eval '.jobs["required-checks-gate"].needs | unique | length' "$workflow")"
    [ "$needs_count" -eq "$needs_unique" ] || return 1

    env EXPECTED_NEEDS="$expected_needs" yq eval --exit-status '
        (.jobs["required-checks-gate"].steps[0].env.EXPECTED_NEEDS
            | split(" ") | map(select(length > 0)) | sort | join(" ")) == strenv(EXPECTED_NEEDS)
    ' "$workflow" >/dev/null || return 1

    yq eval --exit-status '
        (.jobs["required-checks-gate"].steps | length) == 1 and
        (.jobs["required-checks-gate"].steps[0] | has("uses") | not) and
        (.jobs["required-checks-gate"].steps[0] | has("with") | not) and
        (.jobs["required-checks-gate"].steps[0].env.NEEDS_JSON | contains("toJson(needs)"))
    ' "$workflow" >/dev/null || return 1

    gate_yaml="$(yq eval '.jobs["required-checks-gate"]' "$workflow")"
    case "$gate_yaml" in
        *'secrets.'*|*'secrets['*) return 1 ;;
    esac

    script="$(yq eval '.jobs["required-checks-gate"].steps[0].run // ""' "$workflow")"
    [ -n "$script" ] || return 1
    for forbidden in \
        'actions/checkout' 'actions/cache' 'actions/upload-artifact' 'actions/download-artifact' \
        'pip install' 'pip3 install' 'pip ' 'apt-get' 'apt ' 'apk ' 'brew ' 'npm ' 'npx ' 'uv ' \
        'docker ' 'podman ' 'curl ' 'wget ' 'http://' 'https://' 'git clone' 'git checkout' \
        'git fetch' 'git submodule' 'ssh ' 'scp ' 'secrets.' './scripts/' 'scripts/' \
        '.github/' 'source '; do
        case "$script" in
            *"$forbidden"*) return 1 ;;
        esac
    done
}

render_required_concurrency_group() {
    workflow_name="$1"
    event_name="$2"
    pull_request_number="$3"
    sha="$4"
    head_ref="$5"
    template="$(yq eval '.concurrency.group' "$WORKFLOW")"

    case "$template" in
        '${{ github.workflow }}-${{ github.event_name }}-${{ github.event.pull_request.number || github.sha }}')
            identity="${pull_request_number:-$sha}"
            printf '%s-%s-%s\n' "$workflow_name" "$event_name" "$identity"
            ;;
        'required-${{ github.event_name }}-${{ github.head_ref || github.sha }}')
            identity="${head_ref:-$sha}"
            printf 'required-%s-%s\n' "$event_name" "$identity"
            ;;
        *)
            return 1
            ;;
    esac
}

@test "policy pins Myrmidons exact seven contexts and approved queue settings" {
    run jq --exit-status '
        .repository == "HomericIntelligence/Myrmidons" and
        .ruleset_name == "homeric-main-baseline" and
        .target_branch == "main" and
        .required_contexts == [
            "lint",
            "unit-tests",
            "security/dependency-scan",
            "security/secrets-scan",
            "build",
            "schema-validation",
            "deps/version-sync"
        ] and
        .merge_queue_rule == {
            type: "merge_queue",
            parameters: {
                merge_method: "SQUASH",
                grouping_strategy: "ALLGREEN",
                max_entries_to_build: 10,
                max_entries_to_merge: 5,
                min_entries_to_merge: 1,
                min_entries_to_merge_wait_minutes: 5,
                check_response_timeout_minutes: 60
            }
        }
    ' "$POLICY"

    [ "$status" -eq 0 ]
}

@test "required checks workflow has exact pull-request push and merge-group triggers" {
    run yq eval --exit-status '
        (.on | keys | length) == 3 and
        (.on | has("pull_request")) and
        (.on.pull_request.branches | length) == 1 and
        .on.pull_request.branches[0] == "main" and
        (.on | has("push")) and
        (.on.push.branches | length) == 1 and
        .on.push.branches[0] == "main" and
        (.on | has("merge_group")) and
        (.on.merge_group | keys | length) == 1 and
        (.on.merge_group.types | length) == 1 and
        .on.merge_group.types[0] == "checks_requested"
    ' "$WORKFLOW"

    [ "$status" -eq 0 ]
}

@test "required checks concurrency uses workflow event and pull-request-or-sha identity" {
    expected_group="\${{ github.workflow }}-\${{ github.event_name }}-\${{ github.event.pull_request.number || github.sha }}"
    run env EXPECTED_GROUP="$expected_group" yq eval --exit-status '
        .concurrency.group == strenv(EXPECTED_GROUP) and
        .concurrency.cancel-in-progress == true
    ' "$WORKFLOW"

    [ "$status" -eq 0 ]
}

@test "concurrency distinguishes fork pull requests with identical source branches" {
    first="$(render_required_concurrency_group 'Required Checks' pull_request 101 first-sha renovate/deps)"
    second="$(render_required_concurrency_group 'Required Checks' pull_request 202 second-sha renovate/deps)"

    [ "$first" != "$second" ]
}

@test "concurrency cancels a stale run for the same pull request" {
    first="$(render_required_concurrency_group 'Required Checks' pull_request 101 first-sha feature/example)"
    second="$(render_required_concurrency_group 'Required Checks' pull_request 101 second-sha feature/example)"

    [ "$first" = "$second" ]
}

@test "concurrency separates pull-request and merge-group runs" {
    pull_request="$(render_required_concurrency_group 'Required Checks' pull_request 101 shared-sha feature/example)"
    merge_group="$(render_required_concurrency_group 'Required Checks' merge_group '' shared-sha '')"

    [ "$pull_request" != "$merge_group" ]
}

@test "smoke-only merge-group carrier is absent" {
    [ ! -e "$SMOKE" ]

    run grep --fixed-strings --recursive --line-number --include='*.yml' --include='*.yaml' \
        'merge-queue-smoke' "${ROOT}/.github/workflows"

    [ "$status" -eq 1 ]
}

@test "required checks workflow preserves pull-request and push main triggers" {
    run yq eval --exit-status '
        (.on.pull_request.branches | length) == 1 and
        .on.pull_request.branches[0] == "main" and
        (.on.push.branches | length) == 1 and
        .on.push.branches[0] == "main"
    ' "$WORKFLOW"

    [ "$status" -eq 0 ]
}

@test "required checks workflow supplies every context in repository policy" {
    run assert_required_contexts_unconditional "$WORKFLOW"

    [ "$status" -eq 0 ]
}

@test "required context contract rejects an event-suppressed job" {
    drifted="${BATS_TEST_TMPDIR}/event-suppressed.yml"
    yq eval '.jobs.lint.if = "github.event_name != '\''merge_group'\''"' \
        "$WORKFLOW" > "$drifted"

    run assert_required_contexts_unconditional "$drifted"

    [ "$status" -ne 0 ]
}

@test "required context contract rejects a dependent producer" {
    drifted="${BATS_TEST_TMPDIR}/dependent-producer.yml"
    yq eval '.jobs.lint.needs = "typecheck"' "$WORKFLOW" > "$drifted"

    run assert_required_contexts_unconditional "$drifted"

    [ "$status" -ne 0 ]
}

@test "ruleset fixture targets exactly refs/heads/main with no exclusions" {
    run assert_main_only_scope "$FIXTURE"

    [ "$status" -eq 0 ]
}

@test "ruleset contract rejects an additional included ref" {
    drifted="${BATS_TEST_TMPDIR}/extra-include.json"
    jq '.conditions.ref_name.include += ["refs/heads/release"]' \
        "$FIXTURE" > "$drifted"

    run assert_main_only_scope "$drifted"

    [ "$status" -ne 0 ]
}

@test "ruleset contract rejects any excluded ref" {
    drifted="${BATS_TEST_TMPDIR}/excluded-ref.json"
    jq '.conditions.ref_name.exclude += ["refs/heads/emergency"]' \
        "$FIXTURE" > "$drifted"

    run assert_main_only_scope "$drifted"

    [ "$status" -ne 0 ]
}

@test "ruleset fixture preserves the exact live repository-role bypass actor" {
    run jq --exit-status '
        .bypass_actors == [{
            actor_id: 5,
            actor_type: "RepositoryRole",
            bypass_mode: "pull_request"
        }]
    ' "$FIXTURE"

    [ "$status" -eq 0 ]
}

@test "ruleset fixture pins the exact seven required contexts" {
    run jq --exit-status --slurpfile policy "$POLICY" '
        [.rules[] | select(.type == "required_status_checks")
            | .parameters.required_status_checks[].context]
        == $policy[0].required_contexts
    ' "$FIXTURE"

    [ "$status" -eq 0 ]
}

@test "offline Odysseus activation candidate preserves bypass actor and unrelated rules" {
    candidate="${BATS_TEST_TMPDIR}/candidate.json"
    jq --slurpfile policy "$POLICY" \
        '.rules += [$policy[0].merge_queue_rule]' \
        "$FIXTURE" > "$candidate"

    run jq --exit-status --slurpfile before "$FIXTURE" \
        --slurpfile policy "$POLICY" '
        .name == $before[0].name and
        .target == $before[0].target and
        .enforcement == $before[0].enforcement and
        .conditions == $before[0].conditions and
        .bypass_actors == $before[0].bypass_actors and
        ([.rules[] | select(.type != "merge_queue")] == $before[0].rules) and
        ([.rules[] | select(.type == "merge_queue")] == [$policy[0].merge_queue_rule])
    ' "$candidate"

    [ "$status" -eq 0 ]
}

@test "dataset repository contains no merge-queue API mutator or fake API harness" {
    [ ! -e "$MUTATOR" ]
    [ ! -e "$FAKE_GH" ]
}

@test "required checks gate aggregates every gating job without direct work" {
    run assert_required_checks_gate_contract "$WORKFLOW"

    [ "$status" -eq 0 ]
}

@test "required checks gate contract rejects an omitted gating job" {
    drifted="${BATS_TEST_TMPDIR}/gate-omits-job.yml"
    yq eval '.jobs["required-checks-gate"].needs -= ["package"]' "$WORKFLOW" > "$drifted"

    run assert_required_checks_gate_contract "$drifted"

    [ "$status" -ne 0 ]
}

@test "required checks gate contract rejects an informational job in needs" {
    drifted="${BATS_TEST_TMPDIR}/gate-extra-job.yml"
    yq eval '.jobs["required-checks-gate"].needs += ["release"]' "$WORKFLOW" > "$drifted"

    run assert_required_checks_gate_contract "$drifted"

    [ "$status" -ne 0 ]
}

@test "required checks gate contract rejects a suppressed aggregate" {
    drifted="${BATS_TEST_TMPDIR}/gate-suppressed.yml"
    yq eval '.jobs["required-checks-gate"].if = "success()"' "$WORKFLOW" > "$drifted"

    run assert_required_checks_gate_contract "$drifted"

    [ "$status" -ne 0 ]
}

@test "required checks gate contract rejects a checkout action in the aggregate" {
    drifted="${BATS_TEST_TMPDIR}/gate-checkout.yml"
    yq eval '.jobs["required-checks-gate"].steps = [{"uses": "actions/checkout@v4"}]' \
        "$WORKFLOW" > "$drifted"

    run assert_required_checks_gate_contract "$drifted"

    [ "$status" -ne 0 ]
}

@test "required checks gate result table fails closed except all success" {
    gate_script="${BATS_TEST_TMPDIR}/required-checks-gate.sh"
    yq eval '.jobs["required-checks-gate"].steps[0].run' "$WORKFLOW" > "$gate_script"
    expected_needs="$(yq eval '.jobs["required-checks-gate"].needs | sort | join(" ")' "$WORKFLOW")"

    fixtures="${BATS_TEST_TMPDIR}/gate-results"
    mkdir -p "$fixtures"
    all_success="${fixtures}/all-success.json"
    yq eval -o=json '
        .jobs["required-checks-gate"].needs
        | map({"key": ., "value": {"result": "success"}})
        | from_entries
    ' "$WORKFLOW" > "$all_success"

    run env NEEDS_JSON="$(jq -c . "$all_success")" EXPECTED_NEEDS="$expected_needs" bash "$gate_script"
    [ "$status" -eq 0 ]

    jq '(.build.result) = "failure"' "$all_success" > "${fixtures}/failed.json"
    jq '(.build.result) = "cancelled"' "$all_success" > "${fixtures}/cancelled.json"
    jq '(.build.result) = "skipped"' "$all_success" > "${fixtures}/skipped.json"
    jq '(.build.result) = "unknown"' "$all_success" > "${fixtures}/unknown.json"
    jq '(.build |= del(.result))' "$all_success" > "${fixtures}/missing-result.json"
    jq 'del(.build)' "$all_success" > "${fixtures}/missing-job.json"
    printf '{}\n' > "${fixtures}/empty.json"

    for fixture in failed cancelled skipped unknown missing-result missing-job empty; do
        run env NEEDS_JSON="$(jq -c . "${fixtures}/${fixture}.json")" \
            EXPECTED_NEEDS="$expected_needs" bash "$gate_script"
        [ "$status" -ne 0 ]
    done
}
