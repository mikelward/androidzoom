#!/bin/sh
# Posts the `outside-review` status on every open pull request's head commit:
# success when a trusted author opened it from a branch of this repository, or
# when the reviewer's latest verdict approves that exact commit; pending
# otherwise. .github/workflows/outside-review.yml says why and when it runs.
#
# Reads pull requests through the API only; never checks out or runs their code.
#
# Env: GH_TOKEN, REPO (owner/name), TRUSTED (logins, space-separated),
# REVIEWER (the one login whose approval counts).
set -eu
: "${REPO:?}" "${TRUSTED:?}" "${REVIEWER:?}"

context=outside-review
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
echo "outside-review: started"

# A trusted author is not enough on its own: they can open a pull request from
# somebody else's fork, whose owner can then push to it. A deleted fork's
# repository is null, which is not this repository either.
gh api --paginate "repos/$REPO/pulls?state=open&per_page=100" > "$work/pages"
jq -rs --arg repo "$REPO" --arg trusted "$TRUSTED" '
    ($trusted | split(" ")) as $t
    | add // [] | sort_by(.head.sha, .number)[]
    | [.head.sha, .number,
       ((.user.login as $u | $t | index($u) != null) and .head.repo.full_name == $repo)]
    | @tsv' "$work/pages" > "$work/prs"

# Two pull requests can share a head commit, and so its status: every one of
# them has to pass.
cut -f1 "$work/prs" | uniq > "$work/shas"
while read -r sha; do
    state=success
    description="Opened by a trusted author"
    awk -F '\t' -v sha="$sha" '$1 == sha' "$work/prs" > "$work/same"
    while IFS="$(printf '\t')" read -r _ number trusted; do
        [ "$trusted" = true ] && continue
        verdict=unread
        if gh api --paginate "repos/$REPO/pulls/$number/reviews?per_page=100" > "$work/reviews"; then
            # A comment is not a verdict, so it neither approves nor withdraws.
            verdict=$(jq -rs --arg reviewer "$REVIEWER" --arg sha "$sha" '
                add // []
                | map(select(.user.login == $reviewer
                    and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))))
                | last
                | if .state == "APPROVED" and .commit_id == $sha then "approved" else "waiting" end
                ' "$work/reviews") || verdict=unread
        fi
        case $verdict in
            approved)
                [ "$state" = success ] && description="Approved by $REVIEWER"
                ;;
            waiting)
                state=pending
                description="#$number needs $REVIEWER to approve its latest commit"
                ;;
            *)
                echo "::error::could not read the reviews of #$number; holding it" >&2
                failures=$((failures + 1))
                state=pending
                description="Could not read the reviews of #$number"
                ;;
        esac
    done < "$work/same"

    # GitHub caps the statuses a commit can carry, so post only a change. If
    # the current one can't be read, posting again is the safe answer.
    current=$(gh api "repos/$REPO/commits/$sha/status?per_page=100" \
        --jq ".statuses[] | select(.context == \"$context\") | .state + \" \" + .description") || {
        echo "::warning::could not read the status of $sha; posting it again" >&2
        current=""
    }
    if [ "$current" = "$state $description" ]; then
        echo "$sha: $state (unchanged)"
    elif gh api -X POST "repos/$REPO/statuses/$sha" -f state="$state" \
        -f context="$context" -f description="$description" > /dev/null; then
        echo "$sha: $state ($description)"
    else
        echo "::error::could not post the status of $sha" >&2
        failures=$((failures + 1))
    fi
done < "$work/shas"

echo "outside-review: finished with $failures failure(s)"
[ "$failures" -eq 0 ]
