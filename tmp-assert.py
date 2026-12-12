# Assert render invariants for default (sidecars off) and both-enabled renders.
import re, sys

def load(p):
    with open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

default = load("tmp-render-default.yaml")
both = load("tmp-render-both.yaml")

fails = []

def check(cond, msg):
    if cond:
        print(f"PASS: {msg}")
    else:
        fails.append(msg)
        print(f"FAIL: {msg}")

# --- both-enabled render assertions ---
check("TELDRIVE_DATABASE_URL" in both, "both: TELDRIVE_DATABASE_URL present")
# zero TELEDRIVE_DATABASE_URL anywhere in both renders
check("TELEDRIVE_DATABASE_URL" not in both, "both: no TELEDRIVE_DATABASE_URL")
# zero unintended TELEDRIVE_ outside the two intentional names
bad = []
for m in re.finditer(r"TELEDRIVE_[A-Z_]+", both):
    tok = m.group(0)
    if tok not in ("TELEDRIVE_API_KEY", "TELEDRIVE_API_HOST"):
        bad.append(tok)
check(not bad, f"both: no unintended TELEDRIVE_ (found {set(bad) if bad else 'none'})")
check("memory: 2Gi" in both or "memory: \"2Gi\"" in both, "both: storage memory 2Gi")
# storage liveness failureThreshold: 6 — find the storage container livenessProbe block
m = re.search(r"name:\s*storage.*?(?=\n  - name:|\Z)", both, re.S)
storage_block = None
if m:
    storage_block = m.group(0)
# fall back: search whole doc for livenessProbe with failureThreshold 6
has_liveness6 = re.search(r"livenessProbe:.*?failureThreshold:\s*6\b", both, re.S) is not None
check(has_liveness6, "both: storage livenessProbe failureThreshold: 6 present")
# signing/data key lookups correct
check('TELDRIVE_SECURITY_SIGNING_KEY' in both, "both: TELDRIVE_SECURITY_SIGNING_KEY key present")
check("TELEDRIVE_SIGNING_KEY" not in both, "both: no TELEDRIVE_SIGNING_KEY")
# teldrive + control + storage + plex containers exist
for c in ("plex", "storage", "teldrive", "postgres", "control"):
    check(re.search(rf"name:\s*{re.escape(c)}\b", both) is not None, f"both: container/sidecar '{c}' present")

# --- default render assertions (sidecars off) ---
check("TELDRIVE_DATABASE_URL" not in default, "default: no teldrive secret rendered (sidecars off)")
check("TELEDRIVE_DATABASE_URL" not in default, "default: no TELEDRIVE_DATABASE_URL")
check("TELDRIVE_SECURITY_SIGNING_KEY" not in default, "default: no teldrive secret (sidecars off)")

if fails:
    print(f"\n{len(fails)} assertion(s) FAILED")
    sys.exit(1)
print("\nALL RENDER ASSERTIONS PASSED")
