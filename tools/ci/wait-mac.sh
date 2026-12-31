#!/bin/bash
# The private Mac discovers this running step via the jobs API. Only accept
# its status for this exact commit, run and attempt.
set -euo pipefail
context="ish/mac/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT"
started=false
while true; do
    if result=$(gh api "repos/$GITHUB_REPOSITORY/commits/$GITHUB_SHA/statuses?per_page=100" |
        jq -r --arg context "$context" '
          first(.[] | select(.context == $context and .creator.login == "zhkl0228")) |
          [.state, .description] | @tsv'); then
        case "${result%%$'\t'*}" in
            success) echo "$result"; exit 0 ;;
            failure|error) echo "::error::$result"; exit 1 ;;
            pending) if [ "$started" = false ]; then echo "$result"; started=true; fi ;;
        esac
    fi
    if [ "$started" = false ] && (( SECONDS >= 600 )); then
        echo "::error::No acknowledgement from the backup Mac in 10 minutes"
        exit 1
    fi
    sleep 20
done
