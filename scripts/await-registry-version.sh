#!/usr/bin/env bash
# Wait until every registry serves an exact package version to installers.
#
# npm lists a new version minutes after `npm publish` returns: for 0.31.1 the
# publish step finished at 09:09:17Z and npmjs recorded the version at
# 09:12:19Z. Consumers install the version the moment they are notified, so
# notifying them first made every fleet update from 0.29.2 to 0.31.1 fail with
# ETARGET ("No matching version found").
#
# Usage: await-registry-version.sh <package> <version>
#
# Environment:
#   GH_PACKAGES_TOKEN       token able to read GitHub Packages (required when
#                           npm.pkg.github.com is one of the registries)
#   AWAIT_REGISTRIES        space-separated registry URLs
#                           (default: npmjs and GitHub Packages)
#   AWAIT_TIMEOUT_SECONDS   give up after this long (default 1200)
#   AWAIT_INTERVAL_SECONDS  pause between checks (default 20)
set -euo pipefail

package="${1:?usage: await-registry-version.sh <package> <version>}"
version="${2:?usage: await-registry-version.sh <package> <version>}"
timeout="${AWAIT_TIMEOUT_SECONDS:-1200}"
interval="${AWAIT_INTERVAL_SECONDS:-20}"
read -r -a registries <<<"${AWAIT_REGISTRIES:-https://registry.npmjs.org https://npm.pkg.github.com}"
encoded="${package/\//%2f}"

for registry in "${registries[@]}"; do
    if [[ "$registry" == https://npm.pkg.github.com* && -z "${GH_PACKAGES_TOKEN:-}" ]]; then
        echo "::error::GH_PACKAGES_TOKEN is required to read $registry" >&2
        exit 2
    fi
done

# Ask with the install Accept header: npm install reads the abbreviated
# document, which the registry can serve separately from the full one.
serves() {
    local registry="${1%/}"
    local -a auth=()
    if [[ "$registry" == https://npm.pkg.github.com* ]]; then
        auth=(-H "Authorization: Bearer $GH_PACKAGES_TOKEN")
    fi
    curl -fsS --max-time 30 ${auth[@]+"${auth[@]}"} \
        -H 'Accept: application/vnd.npm.install-v1+json' \
        "$registry/$encoded" 2>/dev/null |
        jq -e --arg v "$version" '.versions[$v] != null' >/dev/null
}

deadline=$((SECONDS + timeout))
pending=("${registries[@]}")
while :; do
    missing=()
    for registry in "${pending[@]}"; do
        if serves "$registry"; then
            echo "$registry serves $package@$version"
        else
            missing+=("$registry")
        fi
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        echo "Every registry serves $package@$version."
        exit 0
    fi
    pending=("${missing[@]}")
    if [ "$SECONDS" -ge "$deadline" ]; then
        echo "::error::$package@$version is still missing from ${pending[*]} after ${timeout}s; consumers were not notified." >&2
        exit 1
    fi
    echo "Waiting ${interval}s for $package@$version on ${pending[*]}"
    sleep "$interval"
done
