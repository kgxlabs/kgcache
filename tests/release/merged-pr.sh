#!/usr/bin/env bash
# Sourced by publication.sh. All release refs and notes stay in local fixtures.
# The parent harness owns the shared fixture paths.
# shellcheck disable=SC2154

check_release_artifact_identity() {
    jq -en -L "$RELEASE_ROOT/tools/release" 'include "candidate";
        {kind:"release",source_sha:("a" * 40),head_sha:("b" * 40)} as $event |
        {source_sha:$event.source_sha,run:{id:"9001"}} as $candidate |
        {id:77,expired:false,workflow_run:{id:9001,head_sha:$event.head_sha}} as $artifact |
        ($artifact | candidate_artifact_matches($candidate; $event; "77")) and
        ($artifact | .workflow_run.head_sha = $event.source_sha |
          candidate_artifact_matches($candidate; $event; "77") | not) and
        ($artifact | candidate_artifact_matches($candidate | .source_sha = ("c" * 40); $event; "77") | not) and
        ($artifact | .workflow_run.id = 9002 | candidate_artifact_matches($candidate; $event; "77") | not) and
        ($artifact | .expired = true | candidate_artifact_matches($candidate; $event; "77") | not) and
        ($artifact | candidate_artifact_matches($candidate; $event; "78") | not) and
        ($artifact | candidate_artifact_matches($candidate; $event | .head_sha = "invalid"; "77") | not) and
        ($artifact | .workflow_run.head_sha = $candidate.source_sha |
          candidate_artifact_matches($candidate; {kind:"update"}; "77"))' > /dev/null
    printf 'Passed: merged PR artifact head, selected source, run identity, expiration, and artifact ID\n'
}

merged_pr_fixture() {
    local number=$1 branch=$2 version_message=$3 main_fix=${4:-} source parent
    local mainline=()

    if git -C "$fixture_repo" show-ref --verify --quiet "refs/heads/$branch"; then
        git -C "$fixture_repo" switch --quiet "$branch"
    else
        git -C "$fixture_repo" switch --quiet -c "$branch" main
    fi
    if [[ -n "$main_fix" ]]; then
        if git -C "$fixture_repo" rev-parse --verify --quiet "$main_fix^2" > /dev/null; then
            mainline=(-m 1)
        fi
        git -C "$fixture_repo" cherry-pick -x ${mainline[@]+"${mainline[@]}"} "$main_fix" > /dev/null || return $?
        source=$(git -C "$fixture_repo" rev-parse HEAD)
    else
        printf '%s\n' "$number" > "$fixture_repo/release-request.txt"
        source=$(fixture_commit "$version_message")
    fi
    parent=$(git -C "$fixture_repo" rev-parse "$source^")
    if ! jq -e --arg path "/repos/fixture/kgcache/commits/$parent/pulls?per_page=100" \
        'has($path)' "$fixture_api/routes.json" > /dev/null; then
        printf '[]\n' > "$fixture_api/associated-$parent.json"
        route "/repos/fixture/kgcache/commits/$parent/pulls?per_page=100" "associated-$parent.json"
    fi
    fixture_pr "$number" "$source" "$branch" 2026-10-20T00:00:10Z
    jq --arg main "$main_fix" '
        .title = (if $main == "" then "chore(release): publish candidate" else "fix: correct released behavior" end) |
        .body = ("Candidate notes from the PR." +
          if $main == "" then "" else "\n\n(cherry picked from commit " + $main + ")" end) |
        .head.repo = {full_name:"fixture/kgcache"}' "$fixture_api/pr-$number.json" \
        > "$fixture_api/release-pr.json"
    cp "$fixture_api/release-pr.json" "$fixture_api/pr-$number.json"
    jq '{action:"closed",repository:{full_name:"fixture/kgcache"},pull_request:.}' \
        "$fixture_api/pr-$number.json" > "$publication_workspace/release-event-$number.json"
    git -C "$fixture_repo" push --quiet "$publication_remote" "$branch"
    route "/repos/fixture/kgcache/rules/branches/${branch//\//%2F}?per_page=100" merge-rules.json
    printf '%s\n' "$source"
}

check_merged_release_prs() {
    local original_repo=$fixture_repo
    local fixture_repo="$publication_workspace/versioned-repo"
    local publication_remote="$publication_workspace/versioned-remote.git"
    local candidate_test_workspace="$publication_workspace/versioned-candidate"
    local source key other_source saved_head actual_head merge_source tree

    git clone --quiet "$original_repo" "$fixture_repo"
    git -C "$fixture_repo" config user.name 'Release fixture'
    git -C "$fixture_repo" config user.email fixture@example.invalid
    git -C "$fixture_repo" config commit.gpgsign false
    git -C "$fixture_repo" config core.hooksPath /dev/null
    git -C "$fixture_repo" switch --quiet main
    git -C "$fixture_repo" switch --quiet -c historical-docs
    printf 'historical documentation\n' > "$fixture_repo/historical-docs.txt"
    fixture_commit 'docs: add historical documentation' > /dev/null
    git -C "$fixture_repo" switch --quiet main
    printf 'historical main change\n' > "$fixture_repo/historical-main.txt"
    fixture_commit 'chore: update historical main' > /dev/null
    git -C "$fixture_repo" merge --quiet --no-ff -m 'Merge historical documentation' historical-docs
    git -C "$fixture_repo" rm --quiet .github/release-lines.json
    fixture_commit 'chore: remove the release registry' > /dev/null
    git clone --quiet --bare "$fixture_repo" "$publication_remote"
    source=$(merged_pr_fixture 21 release/0.3.0-rc.1 'chore(release): prepare candidate')
    tree=$(git -C "$fixture_repo" rev-parse "$source^{tree}")
    merge_source=$(git -C "$fixture_repo" commit-tree "$tree" -p "$source" -p "$fixture_fix" \
        -m 'chore: synthetic release merge')
    git -C "$fixture_repo" push --quiet "$publication_remote" "$merge_source:refs/heads/synthetic-merge"
    jq --arg source "$merge_source" '.pull_request.merge_commit_sha = $source' \
        "$publication_workspace/release-event-21.json" > "$publication_workspace/merge-source.json"
    expect_github_failure release-merge-source 'must have exactly one parent' coordinate_fixture enqueue \
        --event "$publication_workspace/merge-source.json" --event-name pull_request --source "$merge_source"
    jq '.action = "opened"' "$publication_workspace/release-event-21.json" > "$publication_workspace/opened.json"
    expect_github_failure opened-release 'requires a merged pull request' coordinate_fixture enqueue \
        --event "$publication_workspace/opened.json" --event-name pull_request --source "$source"
    jq '.pull_request.merged = false' "$publication_workspace/release-event-21.json" > "$publication_workspace/unmerged.json"
    expect_github_failure unmerged-release 'requires a merged pull request' coordinate_fixture enqueue \
        --event "$publication_workspace/unmerged.json" --event-name pull_request --source "$source"
    jq '.pull_request.base.ref = "main"' "$publication_workspace/release-event-21.json" > "$publication_workspace/wrong-target.json"
    expect_github_failure main-release-target 'expected release/VERSION' coordinate_fixture enqueue \
        --event "$publication_workspace/wrong-target.json" --event-name pull_request --source "$source"
    jq '.pull_request.base.ref = "release/0.3"' "$publication_workspace/release-event-21.json" > "$publication_workspace/incomplete-version.json"
    expect_github_failure incomplete-release-version 'complete SemVer' coordinate_fixture enqueue \
        --event "$publication_workspace/incomplete-version.json" --event-name pull_request --source "$source"
    jq '.pull_request.head.repo.full_name = "other/fork"' "$publication_workspace/release-event-21.json" > "$publication_workspace/fork-release.json"
    expect_github_failure fork-release 'identity differs' coordinate_fixture enqueue \
        --event "$publication_workspace/fork-release.json" --event-name pull_request --source "$source"
    jq '.pull_request.merge_commit_sha = ("f" * 40)' "$publication_workspace/release-event-21.json" > "$publication_workspace/wrong-merge.json"
    expect_github_failure wrong-release-merge 'identity differs' coordinate_fixture enqueue \
        --event "$publication_workspace/wrong-merge.json" --event-name pull_request --source "$source"
    [[ -z "$(git -C "$publication_remote" show-ref --verify refs/heads/release-state 2> /dev/null || true)" ]]
    coordinate_fixture enqueue --event "$publication_workspace/release-event-21.json" \
        --event-name pull_request --source "$source" > "$publication_workspace/versioned-request.json"
    key=$(jq -r .request_key "$publication_workspace/versioned-request.json")
    saved_head=$(git -C "$publication_remote" rev-parse refs/heads/release-state)
    jq '.pull_request.body = "Changed after the merge."' "$publication_workspace/release-event-21.json" \
        > "$publication_workspace/redelivery.json"
    coordinate_fixture enqueue --event "$publication_workspace/redelivery.json" \
        --event-name pull_request --source "$source" > "$publication_workspace/versioned-duplicate.json"
    cmp "$publication_workspace/versioned-request.json" "$publication_workspace/versioned-duplicate.json"
    actual_head=$(git -C "$publication_remote" rev-parse refs/heads/release-state)
    [[ "$saved_head" == "$actual_head" ]]
    coordinate_fixture allocate --request "$key" --output "$publication_workspace/versioned-selection" \
        > "$publication_workspace/versioned-allocated.json"
    jq -e --arg source "$source" '.version == "0.3.0-rc.1" and .source_sha == $source and
        .proposal.mode == "release" and .proposal.branch == "release/0.3.0-rc.1" and
        .proposal.release_notes.body == "Candidate notes from the PR."' \
        "$publication_workspace/versioned-allocated.json" > /dev/null
    candidate_validate_request "$publication_workspace/versioned-selection/proposal.json" \
        "$publication_workspace/versioned-selection/github-evidence.json"
    jq '.proposal' "$publication_workspace/versioned-allocated.json" > "$publication_workspace/versioned-proposal.json"
    mkdir -p "$candidate_test_workspace"
    create_fixture "$publication_workspace/versioned-proposal.json"
    coordinate_fixture qualify --request "$key" --candidate "$candidate_test_workspace/good" > /dev/null
    coordinate_fixture tag --request "$key" --candidate "$candidate_test_workspace/good" \
        > "$publication_workspace/versioned-tagged.json"
    coordinate_fixture tag --request "$key" --candidate "$candidate_test_workspace/good" \
        > "$publication_workspace/versioned-retry.json"
    cmp "$publication_workspace/versioned-tagged.json" "$publication_workspace/versioned-retry.json"
    actual_head=$(git -C "$publication_remote" rev-parse 'refs/tags/v0.3.0-rc.1^{commit}')
    [[ "$source" == "$actual_head" ]]
    other_source=$(merged_pr_fixture 22 release/0.3.0-rc.1 'chore: another candidate request')
    coordinate_fixture enqueue --event "$publication_workspace/release-event-22.json" \
        --event-name pull_request --source "$other_source" > "$publication_workspace/numbered-rc-request.json"
    key=$(jq -r .request_key "$publication_workspace/numbered-rc-request.json")
    coordinate_fixture allocate --request "$key" > "$publication_workspace/numbered-rc-allocated.json"
    jq -e '.version == "0.3.0-rc.2" and .branch == "release/0.3.0-rc.1" and .status == "admitted"' \
        "$publication_workspace/numbered-rc-allocated.json" > /dev/null
    source=$(merged_pr_fixture 23 release/0.3.0-rc.2 'chore(release): prepare next candidate')
    jq '.pull_request.body = ""' "$publication_workspace/release-event-23.json" \
        > "$publication_workspace/empty-notes.json"
    coordinate_fixture enqueue --event "$publication_workspace/empty-notes.json" \
        --event-name pull_request --source "$source" > "$publication_workspace/next-candidate.json"
    key=$(jq -r .request_key "$publication_workspace/next-candidate.json")
    coordinate_fixture allocate --request "$key" > "$publication_workspace/next-allocated.json"
    jq -e '.version == "0.3.0-rc.3" and
        (.proposal.release_notes.body | contains("/pull/23"))' \
        "$publication_workspace/next-allocated.json" > /dev/null
    jq -en -L "$RELEASE_ROOT/tools/release" --slurpfile request "$publication_workspace/next-allocated.json" \
        'include "publication"; {requests:{candidate:$request[0]}} | alias_plan("candidate") |
          .line == null and .latest == null' > /dev/null
    printf 'Passed: inherited merges, squash-only release PRs, numbered RC progression, frozen notes, and immutable retry\n'
}

check_merged_release_publication() {
    local fixture_name=${1:-versioned} tag=${2:-v0.3.0-rc.1} notes=${3:-Candidate notes from the PR.}
    local original_remote=$publication_remote
    local publication_remote="$publication_workspace/$fixture_name-remote.git"
    local candidate_test_workspace="$publication_workspace/$fixture_name-candidate"
    local result="$publication_workspace/$fixture_name"
    local publication_key image summary previous_latest actual_latest next_key next_version prerelease=true

    # The publication helpers consume this local through Bash's dynamic scope.
    # shellcheck disable=SC2034
    publication_key=$(jq -r .request_key "$result-tagged.json")
    previous_latest=$(jq -r .latest "$publication_workspace/http/state.json")
    if [[ "$fixture_name" == stable ]]; then
        prerelease=false
        publication_remote=$original_remote
    fi
    seed_registry_transport
    publish_fixture upload > "$result-uploaded.json"
    image=$(jq -r '.candidate.image_id' "$result-uploaded.json")
    mkdir "$result-verification"
    jq -n --arg image "$image" '{passed:true,image_id:$image,synthetic:true,qualified_amd64:false}' \
        > "$result-verification/service.json"
    summary=$(release_sha256 "$result-verification/service.json")
    jq -n --slurpfile request "$result-uploaded.json" --arg sha "$summary" \
        '{passed:true,synthetic:true,native_amd64:false,digest:$request[0].registry.uploaded.digest,
          request_key:$request[0].request_key,candidate_sha256:$request[0].candidate_sha256,
          image_id:$request[0].candidate.image_id,engine_id:"synthetic-separate-engine",service_sha256:$sha}' \
        > "$result-verification/verification.json"
    publish_fixture promote --verification "$result-verification" > /dev/null
    if [[ "$fixture_name" == versioned ]]; then
        printf '{"method":"POST","path":"/releases","after":true}\n' > "$publication_workspace/http/fault.json"
    fi
    publish_fixture release > "$result-published.json"
    [[ ! -e "$publication_workspace/http/fault.json" ]] || release_fail 'lost creation response was not exercised'
    publish_fixture release > "$result-publish-retry.json"
    cmp "$result-published.json" "$result-publish-retry.json"
    publish_fixture aliases > "$result-complete.json"
    jq -e '.status == "complete"' "$result-complete.json" > /dev/null
    jq -e --arg tag "$tag" --arg notes "$notes" --argjson prerelease "$prerelease" \
        'any(.releases[]; .tag_name == $tag and .prerelease == $prerelease and
        (.body | startswith($notes)) and (.assets | length == 4))' \
        "$publication_workspace/http/state.json" > /dev/null
    actual_latest=$(jq -r .latest "$publication_workspace/http/state.json")
    if [[ "$fixture_name" == stable ]]; then
        jq -e --argjson latest "$actual_latest" '.github.published.id == $latest and
            .alias.intent.line.target.version == .version and .alias.intent.latest.target.version == .version' \
            "$result-complete.json" > /dev/null
        printf 'Passed: stable patch image, frozen notes, release assets, and stable alias promotion\n'
    else
        jq -e '.alias.intent.line == null and .alias.intent.latest == null' "$result-complete.json" > /dev/null
        [[ "$actual_latest" == "$previous_latest" ]]
        printf 'Passed: versioned PR image, frozen GitHub notes, release assets, and unchanged stable latest\n'
    fi
    if [[ "$fixture_name" == manual || "$fixture_name" == automatic ]]; then
        next_version=${tag#v}
        next_version="${next_version%.*}.2"
        next_key=$(jq -r .request_key "$result-backport.json")
        coordinate_fixture allocate --request "$next_key" > "$result-after-publication.json"
        jq -e --arg version "$next_version" '.version == $version and .status == "admitted"' "$result-after-publication.json" > /dev/null
        printf 'Passed: the same RC branch continues after successful initial publication\n'
    fi
}

check_stable_release_prs() {
    local candidate_test_workspace="$publication_workspace/stable-first-candidate"
    local result="$publication_workspace/stable"
    local source first_source first_key first_tag actual_tag main_fix next_source next_key retry_key failed_key
    local old_proof new_proof

    git -C "$fixture_repo" switch --quiet main
    source=$(merged_pr_fixture 60 release/0.6.0 'chore(release): prepare stable release')
    first_source=$source
    git -C "$fixture_repo" switch --quiet main
    git -C "$fixture_repo" switch --quiet -c stable-main-fix
    printf 'stable correction\n' > "$fixture_repo/stable-fix.txt"
    fixture_commit 'fix: correct stable fixture' > /dev/null
    git -C "$fixture_repo" switch --quiet main
    git -C "$fixture_repo" merge --quiet --no-ff stable-main-fix -m 'fix: merge stable fixture correction'
    main_fix=$(git -C "$fixture_repo" rev-parse HEAD)
    fixture_pr 61 "$main_fix" main 2026-10-20T00:00:09Z
    git -C "$fixture_repo" push --quiet "$publication_remote" main
    next_source=$(merged_pr_fixture 62 release/0.6.0 'fix: backport stable correction' "$main_fix")
    expect_github_failure stable-request-order 'previous release merge has no stored request' coordinate_fixture enqueue \
        --event "$publication_workspace/release-event-62.json" --event-name pull_request --source "$next_source"
    coordinate_fixture enqueue --event "$publication_workspace/release-event-60.json" \
        --event-name pull_request --source "$source" --output "$result-first-admission" > "$result-first.json"
    first_key=$(jq -r .request_key "$result-first.json")
    coordinate_fixture allocate --request "$first_key" --output "$result-first-selection" > "$result-first-allocated.json"
    jq -e '.version == "0.6.0"' "$result-first-allocated.json" > /dev/null
    mutate_api pr-61.json '.title = "feat: expand the stable fixture"'
    expect_github_failure feature-main-backport 'maintenance changes must not declare features' coordinate_fixture enqueue \
        --event "$publication_workspace/release-event-62.json" --event-name pull_request --source "$next_source"
    restore_api pr-61.json
    coordinate_fixture enqueue --event "$publication_workspace/release-event-62.json" \
        --event-name pull_request --source "$next_source" > "$result-next.json"
    next_key=$(jq -r .request_key "$result-next.json")
    jq -e '.version == "0.6.1" and .branch == "release/0.6.0"' "$result-next.json" > /dev/null
    expect_github_failure stable-before-tag-order 'earlier source is unresolved' coordinate_fixture allocate --request "$next_key"

    mkdir -p "$candidate_test_workspace"
    create_fixture "$result-first-selection/proposal.json"
    coordinate_fixture qualify --request "$first_key" --candidate "$candidate_test_workspace/good" > /dev/null
    coordinate_fixture tag --request "$first_key" --candidate "$candidate_test_workspace/good" > "$result-first-tagged.json"
    first_tag=$(git -C "$publication_remote" rev-parse refs/tags/v0.6.0)
    rm -rf "$candidate_test_workspace/good"
    coordinate_fixture allocate --request "$next_key" --output "$result-selection" > "$result-allocated.json"
    jq -e '.version == "0.6.1" and .status == "admitted"' "$result-allocated.json" > /dev/null
    coordinate_fixture enqueue --event "$publication_workspace/release-event-62.json" \
        --event-name pull_request --source "$next_source" > "$result-duplicate.json"
    cmp "$result-allocated.json" "$result-duplicate.json"
    coordinate_fixture allocate --request "$first_key" > "$result-first-retry.json"
    cmp "$result-first-tagged.json" "$result-first-retry.json"
    actual_tag=$(git -C "$publication_remote" rev-parse refs/tags/v0.6.0)
    [[ "$first_tag" == "$actual_tag" ]]

    candidate_test_workspace="$publication_workspace/stable-candidate"
    mkdir -p "$candidate_test_workspace"
    create_fixture "$result-selection/proposal.json"
    coordinate_fixture qualify --request "$next_key" --candidate "$candidate_test_workspace/good" > /dev/null
    coordinate_fixture tag --request "$next_key" --candidate "$candidate_test_workspace/good" > "$result-tagged.json"
    source=$(merged_pr_fixture 63 release/0.6.0 'chore(release): request another patch')
    coordinate_fixture enqueue --event "$publication_workspace/release-event-63.json" \
        --event-name pull_request --source "$source" > "$result-third.json"
    failed_key=$(jq -r .request_key "$result-third.json")
    coordinate_fixture allocate --request "$failed_key" > "$result-third-allocated.json"
    jq -e '.version == "0.6.2"' "$result-third-allocated.json" > /dev/null
    printf 'synthetic stable qualification failure\n' > "$result-failure.txt"
    coordinate_fixture fail --request "$failed_key" --failure "$result-failure.txt" > /dev/null
    source=$(merged_pr_fixture 64 release/0.6.0 'chore(release): request corrected patch')
    coordinate_fixture enqueue --event "$publication_workspace/release-event-64.json" \
        --event-name pull_request --source "$source" > "$result-fourth.json"
    retry_key=$(jq -r .request_key "$result-fourth.json")
    coordinate_fixture allocate --request "$retry_key" > "$result-fourth-allocated.json"
    jq -e '.version == "0.6.3" and .status == "admitted"' "$result-fourth-allocated.json" > /dev/null
    coordinate_fixture allocate --request "$failed_key" > "$result-failed-retry.json"
    jq -e '.version == "0.6.2" and .status == "admitted"' "$result-failed-retry.json" > /dev/null

    route '/repos/fixture/kgcache/rules/branches/main?per_page=100' main-merge-rules.json
    expect_github_failure unreviewed-main-rules 'release protection rules changed' coordinate_fixture enqueue \
        --event "$publication_workspace/release-event-60.json" --event-name pull_request --source "$first_source"
    old_proof=$(cat "$result-first-admission/rules-sha256")
    jq -Sc '.main.effective |= map(if .type == "pull_request" then
        .parameters.allowed_merge_methods = ["merge", "squash", "rebase"] else . end)' \
        "$result-first-admission/rules-proof.json" > "$result-next-proof.json"
    new_proof=$(release_sha256 "$result-next-proof.json")
    git -C "$fixture_repo" switch --quiet main
    jq --arg from "$old_proof" --arg to "$new_proof" \
        '.enforcement_transitions = [{branch: "release/0.6.0", from: $from, to: $to}]' \
        "$fixture_repo/.github/release-automation.json" > "$result-policy.json"
    cp "$result-policy.json" "$fixture_repo/.github/release-automation.json"
    fixture_commit 'chore(release): approve main merge rules' > /dev/null
    git -C "$fixture_repo" push --quiet "$publication_remote" main
    coordinate_fixture enqueue --event "$publication_workspace/release-event-60.json" --event-name pull_request --source "$first_source" \
        > "$result-transition-retry.json"
    cmp "$result-first-tagged.json" "$result-transition-retry.json"
    route '/repos/fixture/kgcache/rules/branches/main?per_page=100' merge-rules.json
    printf 'Passed: stable patches, main-first backport, frozen retries, failed reservations, and reviewed rules transition\n'
}
