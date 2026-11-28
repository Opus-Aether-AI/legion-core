#!/usr/bin/env bats
# The fleet notification waits until both registries serve the release.

load 'helpers/setup'

setup() {
    setup_test_env
    export AWAIT="$REPO_ROOT/scripts/await-registry-version.sh"
    export AWAIT_INTERVAL_SECONDS=0
    export GH_PACKAGES_TOKEN="test-token"
    export FAKE_CURL_LOG="$TEST_TMPDIR/fake-curl.log"
    export FAKE_REGISTRY_DIR="$TEST_TMPDIR/registry"
    mkdir -p "$TEST_TMPDIR/fake-bin" "$FAKE_REGISTRY_DIR"
    : > "$FAKE_CURL_LOG"
    # The fake registry answers from $FAKE_REGISTRY_DIR/<host>.json, after the
    # host has been asked $FAKE_REGISTRY_DIR/<host>.delay times.
    cat > "$TEST_TMPDIR/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
url="${!#}"
host="${url#https://}"
host="${host%%/*}"
count_file="$FAKE_REGISTRY_DIR/$host.count"
count=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$count" > "$count_file"
delay=$(cat "$FAKE_REGISTRY_DIR/$host.delay" 2>/dev/null || echo 0)
if [ "$count" -le "$delay" ] || [ ! -f "$FAKE_REGISTRY_DIR/$host.json" ]; then
    printf '{"versions":{"0.31.0":{}}}\n'
    exit 0
fi
cat "$FAKE_REGISTRY_DIR/$host.json"
EOF
    chmod +x "$TEST_TMPDIR/fake-bin/curl"
    export PATH="$TEST_TMPDIR/fake-bin:$PATH"
}

publish_to() {
    printf '{"versions":{"0.31.0":{},"0.31.1":{}}}\n' > "$FAKE_REGISTRY_DIR/$1.json"
}

@test "returns once both registries serve the version" {
    publish_to registry.npmjs.org
    publish_to npm.pkg.github.com
    run "$AWAIT" @opus-aether-ai/legion-core 0.31.1
    [ "$status" -eq 0 ]
    [[ "$output" == *"Every registry serves @opus-aether-ai/legion-core@0.31.1."* ]]
}

@test "keeps waiting while npm has not listed the version yet" {
    publish_to registry.npmjs.org
    publish_to npm.pkg.github.com
    echo 3 > "$FAKE_REGISTRY_DIR/registry.npmjs.org.delay"
    run "$AWAIT" @opus-aether-ai/legion-core 0.31.1
    [ "$status" -eq 0 ]
    [ "$(cat "$FAKE_REGISTRY_DIR/registry.npmjs.org.count")" -eq 4 ]
    # A registry that already serves the version is not asked again.
    [ "$(cat "$FAKE_REGISTRY_DIR/npm.pkg.github.com.count")" -eq 1 ]
}

@test "fails and names the registry still missing the version at the deadline" {
    publish_to npm.pkg.github.com
    export AWAIT_TIMEOUT_SECONDS=0
    run "$AWAIT" @opus-aether-ai/legion-core 0.31.1
    [ "$status" -eq 1 ]
    [[ "$output" == *"missing from https://registry.npmjs.org after 0s; consumers were not notified."* ]]
}

@test "asks with the install Accept header and the scoped package path" {
    publish_to registry.npmjs.org
    publish_to npm.pkg.github.com
    run "$AWAIT" @opus-aether-ai/legion-core 0.31.1
    [ "$status" -eq 0 ]
    grep -q 'Accept: application/vnd.npm.install-v1+json https://registry.npmjs.org/@opus-aether-ai%2flegion-core$' "$FAKE_CURL_LOG"
}

@test "sends the token to GitHub Packages only" {
    publish_to registry.npmjs.org
    publish_to npm.pkg.github.com
    run "$AWAIT" @opus-aether-ai/legion-core 0.31.1
    [ "$status" -eq 0 ]
    grep 'npm.pkg.github.com' "$FAKE_CURL_LOG" | grep -q 'Authorization: Bearer test-token'
    ! grep 'registry.npmjs.org' "$FAKE_CURL_LOG" | grep -q 'Authorization'
}

@test "refuses to start without a GitHub Packages token" {
    unset GH_PACKAGES_TOKEN
    run "$AWAIT" @opus-aether-ai/legion-core 0.31.1
    [ "$status" -eq 2 ]
    [[ "$output" == *"GH_PACKAGES_TOKEN is required"* ]]
    [ ! -s "$FAKE_CURL_LOG" ]
}

@test "release workflow waits for the registries before notifying consumers" {
    local release="$REPO_ROOT/.github/workflows/release-please.yml"
    local wait_line dispatch_line
    wait_line="$(grep -n 'scripts/await-registry-version.sh @opus-aether-ai/legion-core' "$release" | cut -d: -f1)"
    dispatch_line="$(grep -n 'name: Dispatch the immutable release to every consumer' "$release" | cut -d: -f1)"
    [ -n "$wait_line" ] && [ -n "$dispatch_line" ]
    [ "$wait_line" -lt "$dispatch_line" ]
}
