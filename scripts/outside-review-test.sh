#!/bin/sh
# Both directions of scripts/outside-review.sh, against a stand-in `gh` that
# serves files and records what is posted. The failure that matters is a false
# pass, so most cases assert that a pull request is held.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

mkdir "$work/bin"
cat > "$work/bin/gh" <<'GH'
#!/bin/sh
# Finds the endpoint among the arguments and serves the matching fixture.
for arg in "$@"; do
    case $arg in
        repos/*/pulls\?*) cat "$FIXTURES/pulls"; exit ;;
        repos/*/pulls/*/reviews\?*)
            n=${arg#*/pulls/}; cat "$FIXTURES/reviews-${n%%/*}"; exit ;;
        repos/*/commits/*) [ ! -e "$FIXTURES/current" ] || cat "$FIXTURES/current"; exit ;;
        repos/*/statuses/*) sha=${arg##*/} ;;
        state=*) state=${arg#state=} ;;
    esac
done
[ ! -e "$FIXTURES/post-fails" ] || exit 1
echo "$sha $state" >> "$FIXTURES/posted"
GH
chmod +x "$work/bin/gh"

pr() { # number, sha, author, head repository
    printf '{"number":%s,"user":{"login":"%s"},"head":{"sha":"%s","repo":%s}}' \
        "$1" "$3" "$2" "$4"
}
review() { # login, state, commit
    printf '{"user":{"login":"%s"},"state":"%s","commit_id":"%s"}' "$1" "$2" "$3"
}
ours='{"full_name":"me/repo"}'
fork='{"full_name":"stranger/repo"}'

fresh() { rm -rf "$work/f"; mkdir "$work/f"; : > "$work/f/posted"; }
check() { # name, expected exit, expected posts
    status=0
    FIXTURES="$work/f" PATH="$work/bin:$PATH" REPO=me/repo TRUSTED="me me-update[bot]" \
        REVIEWER=me sh "$here/outside-review.sh" > "$work/out" 2>&1 || status=$?
    posted=$(cat "$work/f/posted")
    if [ "$status" = "$2" ] && [ "$posted" = "$3" ]; then
        echo "ok: $1"
    else
        echo "FAIL: $1: exit $status, posted '$posted'" >&2
        cat "$work/out" >&2
        failures=$((failures + 1))
    fi
}
outside() { # reviews on a stranger's pull request at commit aaa
    fresh
    echo "[$(pr 1 aaa stranger "$fork")]" > "$work/f/pulls"
    echo "[$1]" > "$work/f/reviews-1"
}

fresh; echo '[]' > "$work/f/pulls"
check "no open pull requests" 0 ""

fresh; echo "[$(pr 1 aaa me "$ours")][$(pr 2 bbb "me-update[bot]" "$ours")]" > "$work/f/pulls"
check "trusted authors pass, across pages" 0 "aaa success
bbb success"

outside ""
check "an outside pull request waits" 0 "aaa pending"
outside "$(review me APPROVED aaa)"
check "approving the latest commit passes" 0 "aaa success"
outside "$(review me APPROVED old)"
check "approving an earlier commit does not" 0 "aaa pending"
outside "$(review stranger APPROVED aaa),$(review other APPROVED aaa)"
check "nobody else's approval counts" 0 "aaa pending"
outside "$(review me APPROVED aaa),$(review me CHANGES_REQUESTED aaa)"
check "a later request for changes withdraws it" 0 "aaa pending"
outside "$(review me DISMISSED aaa)"
check "a dismissed approval does not count" 0 "aaa pending"
outside "$(review me APPROVED aaa),$(review me COMMENTED aaa)"
check "a later comment leaves it approved" 0 "aaa success"

fresh; echo "[$(pr 1 aaa me "$fork")]" > "$work/f/pulls"; echo '[]' > "$work/f/reviews-1"
check "a trusted author's pull request from a fork waits" 0 "aaa pending"
fresh; echo "[$(pr 1 aaa stranger null)]" > "$work/f/pulls"; echo '[]' > "$work/f/reviews-1"
check "a deleted fork waits" 0 "aaa pending"
fresh; echo "[$(pr 1 aaa update "$ours")]" > "$work/f/pulls"; echo '[]' > "$work/f/reviews-1"
check "part of a trusted name is not trusted" 0 "aaa pending"
fresh; echo "[$(pr 1 aaa stranger "$fork"),$(pr 2 aaa me "$ours")]" > "$work/f/pulls"
echo '[]' > "$work/f/reviews-1"
check "a shared commit needs every pull request to pass" 0 "aaa pending"

fresh; echo "[$(pr 1 aaa stranger "$fork"),$(pr 2 bbb me "$ours")]" > "$work/f/pulls"
check "unreadable reviews hold that one and fail the run" 1 "aaa pending
bbb success"

fresh; echo "[$(pr 1 aaa me "$ours")]" > "$work/f/pulls"
echo "success Opened by a trusted author" > "$work/f/current"
check "an unchanged status is not posted again" 0 ""
fresh; echo "[$(pr 1 aaa me "$ours")]" > "$work/f/pulls"; : > "$work/f/post-fails"
check "a failed post fails the run" 1 ""
fresh
check "an unreadable list fails the run" 1 ""

[ "$failures" -eq 0 ] || { echo "$failures case(s) failed" >&2; exit 1; }
echo "all cases passed"
