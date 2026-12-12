# Sweep repo for TELEDRIVE_ prefixes (excluding tmp-*, .git, HANDOFF.md).
# Intentional survivors: TELEDRIVE_API_KEY, TELEDRIVE_API_HOST
import os, re, sys

root = "."
skip_dirs = {".git", "node_modules", ".venv", "__pycache__"}
skip_names_exact = {"HANDOFF.md", "PROGRESS.md", "tmp-e2e.log", "tmp-e2e-deploy.log"}
pattern = re.compile(r"TELEDRIVE_[A-Z_]+")

intentional = {"TELEDRIVE_API_KEY", "TELEDRIVE_API_HOST"}
unexpected = []

for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = [d for d in dirnames if d not in skip_dirs]
    for fn in filenames:
        if fn.startswith("tmp-") or fn in skip_names_exact:
            continue
        p = os.path.join(dirpath, fn)
        try:
            with open(p, "r", encoding="utf-8", errors="replace", newline="") as f:
                for i, line in enumerate(f, 1):
                    for m in re.finditer(r"TELEDRIVE_[A-Z_]+", line):
                        unexpected.append((p, i, m.group(0)))
        except Exception as e:
            print(f"SKIP {p}: {e}", file=sys.stderr)

if not unexpected:
    print("CLEAN: no TELEDRIVE_ occurrences outside tmp-*/docs")
else:
    print(f"{len(unexpected)} occurrence(s):")
    for p, ln, tok in unexpected:
        flag = "  [intentional]" if tok in ("TELEDRIVE_API_KEY", "TELEDRIVE_API_HOST") else "  [UNEXPECTED]"
        print(f"{p}: {tok}{flag}")
