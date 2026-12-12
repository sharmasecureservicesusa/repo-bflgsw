# One-string fix: secret.yaml L41 signing-key lookup key.
# CRLF-safe: normalize newlines, assert exactly one match, write back CRLF.
import sys

path = r"charts/plexkubedev/templates/secret.yaml"

def crlf(s: str) -> str:
    return s.replace("\r\n", "\n").replace("\n", "\r\n")

with open(path, "r", newline="") as f:
    raw = f.read()

old = "{{- $signingKey = index $existing.data \"TELEDRIVE_SIGNING_KEY\" | b64dec -}}"
new = "{{- $signingKey = index $existing.data \"TELDRIVE_SECURITY_SIGNING_KEY\" | b64dec -}}"

count = raw.count(old)
assert count == 1, f"expected exactly 1 match, found {count}"

updated = raw.replace(crlf(old), crlf(new))
assert raw != updated, "replacement produced no change (CRLF normalization mismatch?)"

with open(path, "w", newline="") as f:
    f.write(updated)

print("OK: L41 lookup key fixed -> TELDRIVE_SECURITY_SIGNING_KEY")
