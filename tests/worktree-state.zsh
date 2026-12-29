#!/bin/zsh -f
# Render only. No provider launch or modification of a checkout's state.
emulate -L zsh
set -euo pipefail
source "${0:A:h:h}/zsh/safehouse.zsh"
export SAFEHOUSE_PASS_AWS=0
function safehouse() {
  command safehouse --stdout "$@" | python3 -c '
import re, sys
profile = sys.stdin.read()
patterns = re.findall(r"\(allow file-read\* file-write\*\s+\(regex #\"([^\"]+)\"\)\)", profile)
rules = [re.compile(p) for p in patterns if "/[.]t3/worktrees/" in p and "/[.]local-state" in p]
assert len(rules) == 1, rules
match = rules[0].fullmatch
root = "/Users/mattdean/.t3/worktrees/"
for repo in ["evans-sternau-mesh-apps/feat-mesh-4569-es-dev-a-6f7a316df995e002", "future.project/a_b-123"]:
    for parent in ["", "apps/desk/runtime/", "build/desk-skills-live/"]:
        for leaf in [".local-state", ".local-state/vcs-dev-data/jmd"]:
            assert match(root + repo + "/" + parent + leaf)
    for bad in [".git/config", ".local-state2", "src/.local-state", "build/desk-test/.env", "build/api/.local-state", "apps/desk/.local-state"]:
        assert not match(root + repo + "/" + bad)
for bad in ["repo/.local-state", "../x/.local-state", "repo/../.local-state", "repo/w/build/desk-x/extra/.local-state"]:
    assert not match(root + bad)
'
}
for agent in codex claude opencode pi omp antigravity; do
  "safe-$agent" --version
  print "PASS $agent"
done
