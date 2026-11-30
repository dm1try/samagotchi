#!/bin/sh
# The e2e suite's gh (env.js puts it on chi web's PATH as `gh`): the
# github-pr bundle's PR data for https://github.com/acme/app/pull/42, no
# network, and PRs 7 and 8 for `gh pr view URL`. `gh pr view` (the branch's PR) finds none. Once the PR's files
# are served it leaves gh_files_served beside itself: a script's
# "hold_until" (fake_openai.py) waits for it, so an answer comes after the
# fetch however loaded the machine is.
case "$*" in
  *"repos/acme/app/pulls/42/files"*)
    printf '%s\n' '{"filename":"lib/foo.rb","status":"modified","previous_filename":null,"patch":"@@ -20,6 +20,12 @@ class Foo\n   a\n+  b"}'
    : > "$(dirname "$0")/gh_files_served"
    ;;
  "api repos/acme/app/pulls/42 "*) echo "e2ehead e2ebase" ;;
  # PRs 7 and 8 read (the chip group scenario); 42's view still fails.
  "pr view https://github.com/acme/app/pull/7 "*|"pr view https://github.com/acme/app/pull/8 "*)
    n="${3##*/}"
    printf '{"number":%s,"url":"https://github.com/acme/app/pull/%s","title":"Change %s","state":"OPEN","isDraft":false,"body":"Body of %s","author":{"login":"dev"},"headRefName":"feat-%s","baseRefName":"main","reviews":[],"comments":[],"statusCheckRollup":[]}\n' "$n" "$n" "$n" "$n" "$n"
    ;;
  *) exit 1 ;;
esac
