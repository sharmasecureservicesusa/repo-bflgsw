# Fix ci-publish.yml: single publish trigger (stage 2 only) + lag-tolerant gate.
# CRLF-safe exact-match edits with count assertions.
import sys

path = r".github/workflows/ci-publish.yml"

def crlf(s: str) -> str:
    return s.replace("\r\n", "\n").replace("\n", "\r\n")

with open(path, "r", newline="") as f:
    raw = f.read()

edits = [
    # Edit A: trigger on Stage 2 completion only; gate waits for Stage 1.
    (
        """on:
  workflow_run:
    workflows:
      - CI Stage 1 - Lint and Unit Test
      - CI Stage 2 - Build and Structure Test
    types: [completed]
""",
        """on:
  workflow_run:
    workflows:
      # Trigger on Stage 2 completion only; the gate step below waits until
      # Stage 1 is also visible and successful for the same commit. A second
      # trigger on Stage 1 would start a racing publish that double-pushes.
      - CI Stage 2 - Build and Structure Test
    types: [completed]
""",
    ),
    # Edit B: gate polls for both stages instead of failing on API lag.
    (
        """      - name: Verify both CI stages succeeded on this commit
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          set -euo pipefail
          ok=1
          for wf in "CI Stage 1 - Lint and Unit Test" "CI Stage 2 - Build and Structure Test"; do
            concl="$(gh run list --repo "$GITHUB_REPOSITORY" --commit "$HEAD_SHA" \\
              --workflow "$wf" --status completed --json conclusion \\
              --jq '.[0].conclusion // "missing"')"
            echo "Stage '${wf}' on ${HEAD_SHA}: ${concl}"
            if [ "$concl" != "success" ]; then
              echo "::error::Gate failed - '${wf}' conclusion is '${concl}' for ${HEAD_SHA}"
              ok=0
            fi
          done
          [ "$ok" -eq 1 ]
""",
        """      - name: Verify both CI stages succeeded on this commit
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          set -euo pipefail
          # The workflow-runs endpoint can lag minutes behind actual completion
          # for head_sha-filtered queries, so poll until both stages are visible
          # instead of failing fast on a transient "missing" result.
          deadline=$(( $(date +%s) + 900 ))
          while :; do
            ok=1
            for wf in "CI Stage 1 - Lint and Unit Test" "CI Stage 2 - Build and Structure Test"; do
              concl="$(gh run list --repo "$GITHUB_REPOSITORY" --commit "$HEAD_SHA" \\
                --workflow "$wf" --json conclusion \\
                --jq '.[0].conclusion // "missing"' 2>/dev/null || echo missing)"
              echo "Stage '${wf}' on ${HEAD_SHA}: ${concl}"
              if [ "$concl" = missing ]; then
                ok=0
              elif [ "$concl" != success ]; then
                echo "::error::Gate failed - '${wf}' conclusion is '${concl}' for ${HEAD_SHA}"
                exit 1
              fi
            done
            [ "$ok" -eq 1 ] && break
            if [ "$(date +%s)" -ge "$deadline" ]; then
              echo "::error::Gate timeout - stages not both 'success' for ${HEAD_SHA} within 15m"
              exit 1
            fi
            sleep 30
          done
""",
    ),
]

lf = raw.replace("\r\n", "\n")

for i, (old, new) in enumerate(edits):
    count = lf.count(old)
    assert count == 1, f"edit {i}: expected exactly 1 match, found {count}"
    lf = lf.replace(old, new)

with open(path, "w", newline="") as f:
    f.write(crlf(lf))

# Validate YAML still parses
import yaml
with open(path, "r", encoding="utf-8", newline="") as f:
    doc = yaml.safe_load(f)
wf_trigger = doc[True]["workflow_run"]["workflows"]
assert "CI Stage 2 - Build and Structure Test" in wf_trigger, "trigger edit missing"
assert "CI Stage 1 - Lint and Unit Test" not in wf_trigger, "stage 1 trigger still present"
print("OK: ci-publish.yml fixed (trigger + gate), YAML parses")
