#!/usr/bin/env bats
# Release workflow policy and the shared required-workflow gate.

load 'helpers/setup'

setup() {
    setup_test_env
    unset GITHUB_WORKFLOW CHECK_TIMEOUT_SECONDS CHECK_POLL_INTERVAL_SECONDS MOCK_GH_API_FAIL
    unset CHECK_ALLOW_WORKFLOW_DISPATCH MOCK_REQUIRED_WORKFLOW_RUNS MOCK_REQUIRED_WORKFLOW_RUNS_JSON
    export AWAIT_REQUIRED_WORKFLOWS="$REPO_ROOT/scripts/await-required-workflows.sh"
    export REPO="Opus-Aether-AI/legion-core"
    export SHA="0123456789012345678901234567890123456789"
    unset MOCK_RELEASE_EXISTS MOCK_RELEASE_PR_NUMBER MOCK_RELEASE_PR_TITLE MOCK_RELEASE_PR_SHA
    unset MOCK_PR_REMOVE_LABEL_FAIL
}

make_workflow_runs_fixture() {
    export MOCK_REQUIRED_WORKFLOW_RUNS_JSON="$TEST_TMPDIR/workflow-runs.json"
    jq -n --arg sha "$SHA" --argjson runs "$1" \
        '{workflow_runs: ($runs | map({head_sha: $sha, status: "completed",
            conclusion: "success", created_at: "2026-10-01T00:00:00Z"} + .))}' \
        > "$MOCK_REQUIRED_WORKFLOW_RUNS_JSON"
    export CHECK_TIMEOUT_SECONDS=0
}

release_workflow_step() {
    awk -v name="$1" '
        capture && (/^      - / || /^  [[:alnum:]_-]+:/) {exit}
        $0 == "      - name: " name {capture=1}
        capture {print}' "$REPO_ROOT/.github/workflows/release-please.yml"
}

make_pending_release_fixture() {
    local repo="$1"
    mkdir -p "$repo"
    printf '%s\n' '{"name":"@opus-aether-ai/legion-core","version":"0.19.0"}' > "$repo/package.json"
    printf '%s\n' '{".":"0.19.0"}' > "$repo/.release-please-manifest.json"
    (
        cd "$repo"
        git init --quiet --initial-branch=main 2>/dev/null || git init --quiet
        git -c user.email=test@test -c user.name=test add -A
        git -c user.email=test@test -c user.name=test commit -q -m "chore(main): release 0.19.0"
        git tag v0.19.0
    )
    printf '%s\n' '{"name":"@opus-aether-ai/legion-core","version":"0.19.1"}' > "$repo/package.json"
    printf '%s\n' '{".":"0.19.1"}' > "$repo/.release-please-manifest.json"
    (
        cd "$repo"
        git -c user.email=test@test -c user.name=test add -A
        git -c user.email=test@test -c user.name=test commit -q -m "chore(main): release 0.19.1 (#110)"
    )
}

make_legacy_release_fixture() {
    local release_dir="$1"

    mkdir -p "$release_dir/.claude-plugin" "$release_dir/scripts"
    printf '%s\n' '{"name":"@opus-aether-ai/legion-core","version":"0.19.0"}' \
        > "$release_dir/package.json"
    printf '%s\n' '{"version":"0.19.0"}' \
        > "$release_dir/.claude-plugin/marketplace.json"
    cat > "$release_dir/scripts/install.sh" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *" --validate-release-tag="* ]]; then
    echo "legacy installer does not support release-tag validation" >&2
    exit 64
fi
EOF
    chmod +x "$release_dir/scripts/install.sh"

    (
        cd "$release_dir"
        git init --quiet --initial-branch=main 2>/dev/null || git init --quiet
        git -c user.email=test@test -c user.name=test add -A
        git -c user.email=test@test -c user.name=test commit -q -m "legacy release"
        git tag v0.19.0
    )
}

@test "required workflow gate requires at least one workflow" {
    run bash "$AWAIT_REQUIRED_WORKFLOWS"
    [ "$status" -eq 2 ]
    [[ "$output" == *"at least one required workflow"* ]]
}

@test "required workflow gate rejects invalid timeout controls" {
    export CHECK_TIMEOUT_SECONDS=soon

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"must be non-negative integers"* ]]
}

@test "required workflow gate fails closed when GitHub cannot be read" {
    export MOCK_GH_API_FAIL=1

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not read workflow runs"* ]]
}

@test "required workflow gate polls before its deadline" {
    export CHECK_TIMEOUT_SECONDS=1
    export CHECK_POLL_INTERVAL_SECONDS=0
    export MOCK_REQUIRED_WORKFLOW_RUNS=$'validate\tin_progress\t-'

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate
    [ "$status" -eq 1 ]
    [[ "$output" == *"waiting for: validate(in_progress)"* ]]
    [[ "$output" == *"timed out waiting"* ]]
}

@test "required workflow gate accepts green validate and legion-ci push runs" {
    export MOCK_REQUIRED_WORKFLOW_RUNS=$'validate\tcompleted\tsuccess\nlegion-ci\tcompleted\tsuccess'

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 0 ]
    [[ "$output" == *"all required checks green"* ]]
}

@test "required workflow event filter accepts exact-SHA dispatch-only success only under opt-in" {
    make_workflow_runs_fixture '[
        {"name":"validate","event":"workflow_dispatch"},
        {"name":"legion-ci","event":"workflow_dispatch"}
    ]'

    run env CHECK_ALLOW_WORKFLOW_DISPATCH=1 bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 0 ]
    [[ "$output" == *"all required checks green for ${SHA}"* ]]
    assert_mock_called gh "repos/${REPO}/actions/runs?head_sha=${SHA}&per_page=100"
}

@test "required workflow event filter rejects dispatch-only success by default and explicit zero" {
    make_workflow_runs_fixture '[
        {"name":"validate","event":"workflow_dispatch"},
        {"name":"legion-ci","event":"workflow_dispatch"}
    ]'

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 1 ]
    [[ "$output" == *"validate(not-started) legion-ci(not-started)"* ]]

    run env CHECK_ALLOW_WORKFLOW_DISPATCH=0 bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 1 ]
    [[ "$output" == *"validate(not-started) legion-ci(not-started)"* ]]
}

@test "required workflow event filter keeps exact-SHA push success eligible in both modes" {
    make_workflow_runs_fixture '[
        {"name":"validate","event":"push"},
        {"name":"legion-ci","event":"push"}
    ]'
    local opt_in
    for opt_in in 0 1; do
        run env CHECK_ALLOW_WORKFLOW_DISPATCH="$opt_in" bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
        [ "$status" -eq 0 ]
    done
}

@test "required workflow identity filter rejects wrong-SHA push and dispatch runs in both modes" {
    make_workflow_runs_fixture '[
        {"name":"validate","event":"push","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
        {"name":"validate","event":"workflow_dispatch","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
        {"name":"legion-ci","event":"push","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
        {"name":"legion-ci","event":"workflow_dispatch","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
    ]'
    local opt_in
    for opt_in in 0 1; do
        run env CHECK_ALLOW_WORKFLOW_DISPATCH="$opt_in" bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
        [ "$status" -eq 1 ]
        [[ "$output" == *"validate(not-started) legion-ci(not-started)"* ]]
    done
}

@test "required workflow event filter rejects pull-request success even under opt-in" {
    make_workflow_runs_fixture '[
        {"name":"validate","event":"pull_request"},
        {"name":"legion-ci","event":"pull_request"}
    ]'

    local opt_in
    for opt_in in 0 1; do
        run env CHECK_ALLOW_WORKFLOW_DISPATCH="$opt_in" bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
        [ "$status" -eq 1 ]
        [[ "$output" == *"validate(not-started) legion-ci(not-started)"* ]]
    done
}

@test "required workflow event filter validates strict opt-in before calling GitHub" {
    export CHECK_TIMEOUT_SECONDS=0
    local opt_in
    for opt_in in '' 2 01 true false -1 '1 or true'; do
        run env CHECK_ALLOW_WORKFLOW_DISPATCH="$opt_in" bash "$AWAIT_REQUIRED_WORKFLOWS" validate
        [ "$status" -eq 2 ]
        [[ "$output" == *"CHECK_ALLOW_WORKFLOW_DISPATCH must be 0 or 1"* ]]
    done
    assert_mock_not_called 'gh api'
}

@test "required workflow identity filter validates full lowercase SHA before calling GitHub" {
    export CHECK_TIMEOUT_SECONDS=0
    local sha
    for sha in 0123456 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA \
        gaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa '0123456789012345678901234567890123456789&event=push'; do
        run env SHA="$sha" bash "$AWAIT_REQUIRED_WORKFLOWS" validate
        [ "$status" -eq 2 ]
        [[ "$output" == *"SHA must be a full lowercase 40-hex commit SHA"* ]]
    done
    assert_mock_not_called 'gh api'
}

@test "required workflow event filter uses latest eligible dispatch over older success" {
    local latest latest_run expected
    for latest in in_progress queued failure skipped cancelled; do
        case "$latest" in
            in_progress|queued)
                latest_run="{\"status\":\"$latest\",\"conclusion\":null}"
                expected="timed out waiting for: legion-ci($latest)"
                ;;
            *)
                latest_run="{\"conclusion\":\"$latest\"}"
                expected="legion-ci concluded '$latest' for $SHA"
                ;;
        esac
        make_workflow_runs_fixture "$(jq -cn --argjson latest "$latest_run" '[
            {name:"validate",event:"push",created_at:"2026-10-02T00:00:00Z"},
            ({name:"legion-ci",event:"workflow_dispatch",created_at:"2026-10-03T00:00:00Z"} + $latest),
            {name:"legion-ci",event:"workflow_dispatch"},
            {name:"legion-ci",event:"push"}
        ]')"

        run env CHECK_ALLOW_WORKFLOW_DISPATCH=1 bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
        [ "$status" -eq 1 ]
        [[ "$output" == *"::error::$expected — refusing to release"* ]]
    done
}

@test "required workflow event filter ignores newer ineligible runs and keeps default push-only" {
    make_workflow_runs_fixture '[
        {"name":"validate","event":"workflow_dispatch","conclusion":"failure","created_at":"2026-10-02T00:00:00Z"},
        {"name":"validate","event":"push"},
        {"name":"legion-ci","event":"push"},
        {"name":"legion-ci","event":"pull_request","conclusion":"failure","created_at":"2026-10-04T00:00:00Z"},
        {"name":"legion-ci","event":"workflow_dispatch","conclusion":"failure","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-10-05T00:00:00Z"}
    ]'

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 0 ]

    run env CHECK_ALLOW_WORKFLOW_DISPATCH=1 bash "$AWAIT_REQUIRED_WORKFLOWS" legion-ci
    [ "$status" -eq 0 ]

    run env CHECK_ALLOW_WORKFLOW_DISPATCH=1 bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 1 ]
    [[ "$output" == *"validate concluded 'failure'"* ]]
}

@test "required workflow gate fails closed when a required workflow is missing" {
    export CHECK_TIMEOUT_SECONDS=0
    export MOCK_REQUIRED_WORKFLOW_RUNS=$'validate\tcompleted\tsuccess'

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 1 ]
    [[ "$output" == *"timed out waiting"* ]]
}

@test "required workflow gate fails closed when a required workflow is still pending at deadline" {
    export CHECK_TIMEOUT_SECONDS=0
    export MOCK_REQUIRED_WORKFLOW_RUNS=$'validate\tcompleted\tsuccess\nlegion-ci\tin_progress\t-'

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 1 ]
    [[ "$output" == *"legion-ci(in_progress)"* ]]
}

@test "required workflow gate rejects skipped cancelled and failed conclusions" {
    local conclusion
    for conclusion in skipped cancelled failure; do
        export MOCK_REQUIRED_WORKFLOW_RUNS="$(printf 'validate\tcompleted\tsuccess\nlegion-ci\tcompleted\t%s' "$conclusion")"

        run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
        [ "$status" -eq 1 ]
        [[ "$output" == *"concluded '${conclusion}'"* ]]
    done
}

@test "required workflow gate refuses to wait on itself" {
    export GITHUB_WORKFLOW=validate

    run bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 2 ]
    [[ "$output" == *"refusing to wait on the current workflow"* ]]
}

@test "release workflow gates automatic publishing and keeps recovery on the trusted OIDC identity" {
    local release="$REPO_ROOT/.github/workflows/release-please.yml"
    local retired="$REPO_ROOT/.github/workflows/publish-package.yml"

    [ ! -e "$retired" ]
    grep -q 'needs: await-checks' "$release"
    grep -q 'workflow_dispatch:' "$release"
    grep -q 'recovery-publish:' "$release"
    grep -q 'GH_REPO: ${{ github.repository }}' "$release"
    grep -q 'id-token: write' "$release"
    grep -q 'scripts/await-required-workflows.sh validate legion-ci' "$release"
    grep -q 'release_tag:' "$release"
    grep -q 'ref: ${{ github.workflow_sha }}' "$release"
    grep -q 'path: control' "$release"
    grep -q 'ref: refs/tags/${{ inputs.release_tag }}' "$release"
    grep -q 'path: release' "$release"
    grep -q 'control/scripts/verify-release-recovery.sh' "$release"
    grep -q 'control/scripts/await-required-workflows.sh validate legion-ci' "$release"
    grep -q 'SHA: ${{ steps.recovery_ref.outputs.sha }}' "$release"
    grep -q 'package.json' "$release"
    grep -q 'marketplace.json' "$release"
    grep -q 'npm@12.0.2' "$release"
    grep -q 'GATED_SHA: ${{ needs.release-please.outputs.release_sha }}' "$release"
    grep -qF 'head_sha="$(git rev-parse HEAD)"' "$release"
    grep -qF 'tag_sha="$(git rev-parse --verify "refs/tags/${RELEASE_TAG}^{commit}")"' "$release"
    grep -qF '[ "$head_sha" != "$GATED_SHA" ] || [ "$tag_sha" != "$GATED_SHA" ]' "$release"
    grep -q 'bash scripts/install.sh --validate-release-tag="$RELEASE_TAG"' "$release"
    grep -q 'bash control/scripts/install.sh --validate-release-tag="$RELEASE_TAG"' "$release"
    grep -q 'release/scripts/install.sh --clobber' "$release"
    [ "$(grep -c 'working-directory: release' "$release")" -eq 2 ]
    grep -q -- '--clobber' "$release"
    grep -qF 'npm view "${PACKAGE_NAME}@${PACKAGE_VERSION}" version --registry=https://registry.npmjs.org' "$release"
    grep -qF 'npm view "${PACKAGE_NAME}@${PACKAGE_VERSION}" version --registry=https://npm.pkg.github.com' "$release"
    grep -q 'already exists on npmjs; skipping' "$release"
    grep -q 'already exists on GitHub Packages; skipping' "$release"
    grep -q 'gh workflow run validate.yml' "$release"
    grep -q 'gh workflow run legion-ci.yml' "$release"
    grep -q 'actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1' "$release"
    grep -q 'app-id: ${{ secrets.RELEASE_BOT_APP_ID }}' "$release"
    grep -q 'private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}' "$release"
    grep -q 'permission-contents: write' "$release"
    grep -q 'scripts/prepare-pending-release.sh' "$release"
    grep -q 'SHA: ${{ steps.pending_release.outputs.release_sha }}' "$release"
    grep -q 'GH_TOKEN: ${{ steps.release_bot.outputs.token }}' "$release"
    grep -q 'skip-github-release: true' "$release"
    grep -q '^  fleet-update:' "$release"
    local consumer
    for consumer in legion-code nidavellir nemesis legion-landing storefronts webapp moneyball-product factory-ops; do
        [ "$(grep -c "^            ${consumer}$" "$release")" -eq 2 ]
    done
    # moneyball is archived; dispatching to a read-only repo would abort the
    # loop and leave every consumer after it un-notified.
    [ "$(grep -c '^            moneyball$' "$release")" -eq 0 ]
    grep -q 'event_type: $event_type, client_payload:' "$release"
    grep -q 'workflow_dispatch:' "$REPO_ROOT/.github/workflows/validate.yml"
    grep -q 'workflow_dispatch:' "$REPO_ROOT/.github/workflows/legion-ci.yml"

    local gate_line action_line automatic_asset_line automatic_publish_line
    local recovery_job_line recovery_repo_line control_checkout_line validation_line release_checkout_line recovery_verify_line
    local recovery_gate_line recovery_asset_line recovery_publish_line
    gate_line="$(grep -n 'needs: await-checks' "$release" | head -n1 | cut -d: -f1)"
    action_line="$(grep -n 'googleapis/release-please-action' "$release" | head -n1 | cut -d: -f1)"
    automatic_asset_line="$(grep -n 'gh release upload' "$release" | head -n1 | cut -d: -f1)"
    automatic_publish_line="$(grep -n 'npm publish --access public' "$release" | head -n1 | cut -d: -f1)"
    recovery_job_line="$(grep -n '^  recovery-publish:' "$release" | cut -d: -f1)"
    recovery_repo_line="$(grep -n 'GH_REPO: \${{ github.repository }}' "$release" | tail -n1 | cut -d: -f1)"
    control_checkout_line="$(grep -n 'ref: \${{ github.workflow_sha }}' "$release" | cut -d: -f1)"
    validation_line="$(grep -n 'bash control/scripts/install.sh --validate-release-tag' "$release" | cut -d: -f1)"
    release_checkout_line="$(grep -n 'ref: refs/tags/\${{ inputs.release_tag }}' "$release" | cut -d: -f1)"
    recovery_verify_line="$(grep -n 'control/scripts/verify-release-recovery.sh' "$release" | cut -d: -f1)"
    recovery_gate_line="$(grep -n 'control/scripts/await-required-workflows.sh' "$release" | cut -d: -f1)"
    recovery_asset_line="$(grep -n 'gh release upload' "$release" | tail -n1 | cut -d: -f1)"
    recovery_publish_line="$(grep -n 'npm publish --access public' "$release" | tail -n1 | cut -d: -f1)"
    ! grep -Fq "if: \${{ github.event.repository.visibility == 'public' }}" "$release"
    [ "$(grep -Fc "NPM_CONFIG_PROVENANCE: \${{ github.event.repository.visibility == 'public' }}" "$release")" -eq 2 ]
    ! grep -q 'npm publish --provenance' "$release"
    [ "$gate_line" -lt "$action_line" ]
    [ "$automatic_asset_line" -lt "$automatic_publish_line" ]
    [ "$recovery_job_line" -lt "$recovery_repo_line" ]
    [ "$recovery_repo_line" -lt "$recovery_asset_line" ]
    [ "$control_checkout_line" -lt "$validation_line" ]
    [ "$validation_line" -lt "$release_checkout_line" ]
    [ "$release_checkout_line" -lt "$recovery_verify_line" ]
    [ "$recovery_verify_line" -lt "$recovery_gate_line" ]
    [ "$recovery_gate_line" -lt "$recovery_asset_line" ]
    [ "$recovery_asset_line" -lt "$recovery_publish_line" ]
}

@test "release workflow opts into dispatch checks only on both verified historical gates" {
    local release="$REPO_ROOT/.github/workflows/release-please.yml"
    local pending_gate recovery_gate main_gate
    pending_gate="$(release_workflow_step 'Require checks on the pending release commit')"
    recovery_gate="$(release_workflow_step 'Require validate + legion-ci green for release tag')"
    main_gate="$(release_workflow_step 'Require validate + legion-ci green on this commit')"

    [ "$(grep -c 'CHECK_ALLOW_WORKFLOW_DISPATCH' "$release")" -eq 2 ]
    [[ "$pending_gate" == *'CHECK_ALLOW_WORKFLOW_DISPATCH: "1"'* ]]
    [[ "$pending_gate" == *'SHA: ${{ steps.pending_release.outputs.release_sha }}'* ]]
    [[ "$pending_gate" == *"if: \${{ steps.pending_release.outputs.pending == 'true' }}"* ]]
    [[ "$pending_gate" == *'run: scripts/await-required-workflows.sh validate legion-ci'* ]]
    [[ "$recovery_gate" == *'CHECK_ALLOW_WORKFLOW_DISPATCH: "1"'* ]]
    [[ "$recovery_gate" == *'SHA: ${{ steps.recovery_ref.outputs.sha }}'* ]]
    [[ "$recovery_gate" == *'run: control/scripts/await-required-workflows.sh validate legion-ci'* ]]
    [[ "$main_gate" == *'SHA: ${{ github.sha }}'* ]]
    [[ "$main_gate" == *'run: scripts/await-required-workflows.sh validate legion-ci'* ]]
    [[ "$main_gate" != *'CHECK_ALLOW_WORKFLOW_DISPATCH'* ]]
    [ "$(grep -Fc "if: \${{ github.event_name == 'push' }}" "$release")" -eq 2 ]
    grep -Fq "if: \${{ github.event_name == 'push' && needs.release-please.outputs.release_created == 'true' }}" "$release"

    local finder_line pending_gate_line create_line
    finder_line="$(grep -n 'run: scripts/prepare-pending-release.sh' "$release" | cut -d: -f1)"
    pending_gate_line="$(grep -n 'name: Require checks on the pending release commit' "$release" | cut -d: -f1)"
    create_line="$(grep -n 'name: Create the pending GitHub Release' "$release" | cut -d: -f1)"
    [ "$finder_line" -lt "$pending_gate_line" ]
    [ "$pending_gate_line" -lt "$create_line" ]
}

@test "pending release finder identifies the exact Release Please merge commit" {
    local repo="$TEST_TMPDIR/pending-release"
    local outputs="$TEST_TMPDIR/pending-release.outputs"
    make_pending_release_fixture "$repo"

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=0 \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 0 ]
    grep -q '^pending=true$' "$outputs"
    grep -q '^version=0.19.1$' "$outputs"
    grep -q '^tag_name=v0.19.1$' "$outputs"
    grep -q "^release_sha=$(git -C "$repo" rev-parse HEAD)$" "$outputs"
    grep -q '^tag_exists=false$' "$outputs"
}

@test "pending release finder is idempotent when the GitHub Release exists" {
    local repo="$TEST_TMPDIR/existing-release"
    local outputs="$TEST_TMPDIR/existing-release.outputs"
    make_pending_release_fixture "$repo"
    git -C "$repo" tag v0.19.1

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=1 \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 0 ]
    grep -q '^pending=false$' "$outputs"
    ! grep -q '^release_sha=' "$outputs"
}

@test "pending release finder reconciles the exact merged Release PR label" {
    local repo="$TEST_TMPDIR/existing-release-pending-label"
    local outputs="$TEST_TMPDIR/existing-release-pending-label.outputs"
    local release_sha
    make_pending_release_fixture "$repo"
    release_sha="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" tag v0.19.1

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=1 \
        MOCK_RELEASE_PR_NUMBER=110 MOCK_RELEASE_PR_SHA="$release_sha" \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 0 ]
    grep -q '^pending=false$' "$outputs"
    [[ "$output" == *"reconciled Release PR #110 to autorelease: tagged"* ]]
    assert_mock_called gh '--search "chore(main): release 0.19.1" in:title'
    assert_mock_called gh "pr edit 110 --repo $REPO --add-label autorelease: tagged"
    assert_mock_called gh "pr edit 110 --repo $REPO --remove-label autorelease: pending"

    local add_line remove_line
    add_line="$(grep -nF "gh pr edit 110 --repo $REPO --add-label autorelease: tagged" "$MOCK_CALL_LOG" | cut -d: -f1)"
    remove_line="$(grep -nF "gh pr edit 110 --repo $REPO --remove-label autorelease: pending" "$MOCK_CALL_LOG" | cut -d: -f1)"
    [ "$add_line" -lt "$remove_line" ]
}

@test "pending release label reconciliation remains retryable after removal fails" {
    local repo="$TEST_TMPDIR/existing-release-remove-fails"
    local outputs="$TEST_TMPDIR/existing-release-remove-fails.outputs"
    local release_sha
    make_pending_release_fixture "$repo"
    release_sha="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" tag v0.19.1

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=1 \
        MOCK_RELEASE_PR_NUMBER=110 MOCK_RELEASE_PR_SHA="$release_sha" \
        MOCK_PR_REMOVE_LABEL_FAIL=1 \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 1 ]
    assert_mock_called gh "pr edit 110 --repo $REPO --add-label autorelease: tagged"
    assert_mock_called gh "pr edit 110 --repo $REPO --remove-label autorelease: pending"
    ! grep -q '^pending=false$' "$outputs"
}

@test "pending release finder never reconciles a Release on the wrong tag commit" {
    local repo="$TEST_TMPDIR/existing-release-wrong-tag"
    local outputs="$TEST_TMPDIR/existing-release-wrong-tag.outputs"
    local release_sha
    make_pending_release_fixture "$repo"
    release_sha="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" tag v0.19.1 HEAD~1

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=1 \
        MOCK_RELEASE_PR_NUMBER=110 MOCK_RELEASE_PR_SHA="$release_sha" \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"expected release commit $release_sha"* ]]
    assert_mock_not_called "gh pr edit"
}

@test "pending release finder rejects package and manifest drift" {
    local repo="$TEST_TMPDIR/version-drift"
    local outputs="$TEST_TMPDIR/version-drift.outputs"
    make_pending_release_fixture "$repo"
    printf '%s\n' '{".":"0.19.0"}' > "$repo/.release-please-manifest.json"

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=0 \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"package.json (0.19.1) and release manifest (0.19.0) differ"* ]]
}

@test "pending release finder requires its GitHub output contract" {
    run env -u GITHUB_OUTPUT -u GH_REPO -u GITHUB_REPOSITORY \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$TEST_TMPDIR"
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage: GITHUB_OUTPUT=<path> GH_REPO=<owner/repo>"* ]]
}

@test "pending release finder rejects a non-Git directory" {
    local outputs="$TEST_TMPDIR/non-git.outputs"
    local repo="$TEST_TMPDIR/non-git"
    mkdir -p "$repo"

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 2 ]
    [[ "$output" == *"is not a Git checkout"* ]]
}

@test "pending release finder rejects a missing exact Release Please commit" {
    local repo="$TEST_TMPDIR/missing-release-commit"
    local outputs="$TEST_TMPDIR/missing-release-commit.outputs"
    mkdir -p "$repo"
    printf '%s\n' '{"name":"@opus-aether-ai/legion-core","version":"0.19.1"}' > "$repo/package.json"
    printf '%s\n' '{".":"0.19.1"}' > "$repo/.release-please-manifest.json"
    (
        cd "$repo"
        git init --quiet --initial-branch=main 2>/dev/null || git init --quiet
        git -c user.email=test@test -c user.name=test add -A
        git -c user.email=test@test -c user.name=test commit -q -m "fix: unrelated change"
    )

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=0 \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no first-parent commit has exact title: chore(main): release 0.19.1"* ]]
}

@test "pending release finder rejects a tag on the wrong commit" {
    local repo="$TEST_TMPDIR/tag-collision"
    local outputs="$TEST_TMPDIR/tag-collision.outputs"
    make_pending_release_fixture "$repo"
    git -C "$repo" tag v0.19.1 HEAD~1

    run env GITHUB_OUTPUT="$outputs" GH_REPO="$REPO" MOCK_RELEASE_EXISTS=0 \
        bash "$REPO_ROOT/scripts/prepare-pending-release.sh" "$repo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"expected release commit"* ]]
}

@test "consumer update workflow pins immutable core identity and opens a validated PR" {
    local consumer="$REPO_ROOT/.github/workflows/legion-core-consumer-update.yml"

    grep -q 'workflow_call:' "$consumer"
    grep -q 'permission-contents' "$REPO_ROOT/.github/workflows/release-please.yml"
    grep -qF '"@opus-aether-ai/legion-core@$LEGION_CORE_VERSION"' "$consumer"

    # Every npx call must pin the scope to public npm. A consumer's .npmrc may
    # redirect @opus-aether-ai to GitHub Packages for its own private packages
    # (config, logger); legion-core is published publicly, and a plain --registry
    # flag does NOT override a scope-specific redirect -- only the scoped form
    # does. Without this, resolution goes to GitHub Packages and dies 401 (no
    # token) or 403 (token cannot read another repo's org package).
    npx_calls="$(grep -c 'npx --yes' "$consumer")"
    scoped="$(grep -c -- '--@opus-aether-ai:registry=https://registry.npmjs.org' "$consumer")"
    [ "$npx_calls" -eq "$scoped" ] || {
        echo "npx calls: $npx_calls, scope-pinned: $scoped" >&2
        return 1
    }
    grep -q 'legion-init --repo . --check' "$consumer"
    grep -q 'schema: "legion.core-pin.v1"' "$consumer"
    grep -q 'source_sha: $source_sha' "$consumer"
    grep -q 'bun_version:' "$consumer"
    grep -q 'python_version:' "$consumer"
    grep -q 'use_uv:' "$consumer"
    grep -q 'oven-sh/setup-bun@' "$consumer"
    grep -q 'astral-sh/setup-uv@' "$consumer"
    grep -q 'git push --force-with-lease=' "$consumer"
    grep -q 'gh pr create' "$consumer"

    # Every action must be pinned to a full-length commit, not a mutable tag.
    # This is a supply-chain property in its own right, and consumer repos can
    # enforce it: nidavellir refused the whole run with "all actions must be
    # pinned to a full-length commit" while these were tag references, so it
    # silently stopped receiving engine updates.
    local unpinned
    unpinned="$(grep -E '^\s*-?\s*uses:' "$consumer" \
        | grep -vE 'uses:\s*\S+@[0-9a-f]{40}(\s|$)' || true)"
    [ -z "$unpinned" ] || {
        echo "unpinned actions in consumer workflow:" >&2
        echo "$unpinned" >&2
        return 1
    }

    # The npx validation step resolves the package before any PR is opened, so
    # a consumer whose .npmrc scopes @opus-aether-ai to GitHub Packages needs a
    # token in the environment or it 401s and no PR is ever created.
    # Job-level, not step-level: npx --package runs in two separate steps and a
    # step-scoped token left the first one 401ing. Assert the token sits in the
    # job env so both inherit it.
    grep -qE '^    env:' "$consumer"
    awk '/^    env:/,/^    steps:/' "$consumer" | grep -q 'NODE_AUTH_TOKEN:'
    awk '/^    env:/,/^    steps:/' "$consumer" | grep -q 'GITHUB_TOKEN:'

    # ...but this workflow must NOT request packages: read itself. A called
    # workflow cannot exceed its caller's permissions, and every caller grants
    # only contents+pull-requests, so requesting it made all consumers fail at
    # startup with no job at all. The grant belongs in the caller.
    ! grep -qE '^\s*packages:' "$consumer"
}

@test "recovery verifies a v0.19.0-style legacy tag with current controls" {
    local release_dir="$TEST_TMPDIR/legacy-v0.19.0"
    local outputs="$TEST_TMPDIR/recovery-outputs"

    make_legacy_release_fixture "$release_dir"

    run env GITHUB_OUTPUT="$outputs" \
        bash "$REPO_ROOT/scripts/verify-release-recovery.sh" v0.19.0 "$release_dir"
    [ "$status" -eq 0 ]
    grep -q '^package=@opus-aether-ai/legion-core$' "$outputs"
    grep -q '^version=0.19.0$' "$outputs"
    grep -Fxq "sha=$(git -C "$release_dir" rev-parse 'refs/tags/v0.19.0^{commit}')" "$outputs"

    [ ! -e "$release_dir/scripts/await-required-workflows.sh" ]
    run bash "$release_dir/scripts/install.sh" --validate-release-tag=v0.19.0
    [ "$status" -eq 64 ]
}

@test "publication retry policy accepts dispatch checks for the verified historical tag SHA" {
    local release_dir="$TEST_TMPDIR/retry-release"
    local outputs="$TEST_TMPDIR/recovery-outputs"
    local recovery_gate opt_in
    make_legacy_release_fixture "$release_dir"

    run env GITHUB_OUTPUT="$outputs" \
        bash "$REPO_ROOT/scripts/verify-release-recovery.sh" v0.19.0 "$release_dir"
    [ "$status" -eq 0 ]
    export SHA="$(sed -n 's/^sha=//p' "$outputs")"
    [ "$SHA" = "$(git -C "$release_dir" rev-parse 'refs/tags/v0.19.0^{commit}')" ]
    recovery_gate="$(release_workflow_step 'Require validate + legion-ci green for release tag')"
    opt_in="$(printf '%s\n' "$recovery_gate" | awk '
        $1 == "CHECK_ALLOW_WORKFLOW_DISPATCH:" {gsub(/"/, "", $2); print $2}')"
    [ "$opt_in" = 1 ]
    make_workflow_runs_fixture '[
        {"name":"validate","event":"workflow_dispatch"},
        {"name":"legion-ci","event":"workflow_dispatch"}
    ]'

    run env CHECK_ALLOW_WORKFLOW_DISPATCH="$opt_in" bash "$AWAIT_REQUIRED_WORKFLOWS" validate legion-ci
    [ "$status" -eq 0 ]
    [[ "$output" == *"all required checks green for ${SHA}"* ]]
    assert_mock_called gh "repos/${REPO}/actions/runs?head_sha=${SHA}&per_page=100"
}

@test "recovery verifier fails closed on untrusted or inconsistent release contents" {
    local release_dir="$TEST_TMPDIR/legacy-v0.19.0"
    local outputs="$TEST_TMPDIR/recovery-outputs"
    local verifier="$REPO_ROOT/scripts/verify-release-recovery.sh"

    make_legacy_release_fixture "$release_dir"

    run env GITHUB_OUTPUT="$outputs" bash "$verifier"
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage:"* ]]

    run env GITHUB_OUTPUT="$outputs" bash "$verifier" v0.19.0 "$TEST_TMPDIR/not-a-checkout"
    [ "$status" -eq 2 ]
    [[ "$output" == *"is not a Git checkout"* ]]

    run env GITHUB_OUTPUT="$outputs" bash "$verifier" v0.19.1 "$release_dir"
    [ "$status" -eq 2 ]
    [[ "$output" == *"exact tag v0.19.1 is not present"* ]]

    printf 'newer commit\n' > "$release_dir/post-release.txt"
    git -C "$release_dir" -c user.email=test@test -c user.name=test add post-release.txt
    git -C "$release_dir" -c user.email=test@test -c user.name=test commit -q -m "post release"

    run env GITHUB_OUTPUT="$outputs" bash "$verifier" v0.19.0 "$release_dir"
    [ "$status" -eq 2 ]
    [[ "$output" == *"not checked-out"* ]]

    git -C "$release_dir" tag v0.19.1
    run env GITHUB_OUTPUT="$outputs" bash "$verifier" v0.19.1 "$release_dir"
    [ "$status" -eq 2 ]
    [[ "$output" == *"must match package.json (0.19.0) and marketplace.json (0.19.0)"* ]]
}
