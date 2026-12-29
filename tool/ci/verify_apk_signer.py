#!/usr/bin/env python3
"""TD-027: fail CI unless an APK has exactly one signer and it matches.

Reads `apksigner verify --verbose --print-certs` output from a file and
compares every reported certificate SHA-256 digest against the expected
fingerprint (derived in CI from the decoded release keystore). When a
pinned approved fingerprint is supplied it must match too, which is how
signing-identity continuity with a previously approved release is
enforced once the owner records that fingerprint in repository
configuration (variable TURBODROP_EXPECTED_SIGNER_SHA256).

Exit codes: 0 = exactly one unique signer and it matches;
1 = missing/multiple/mismatched signer or invalid fingerprint;
2 = usage / unreadable input. No secret material is handled here:
certificate fingerprints are public.
"""

import argparse
import re
import sys

DIGEST_RE = re.compile(
    r"certificate SHA-256 digest:\s*([0-9a-fA-F]{64})", re.IGNORECASE
)
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def normalize(fingerprint: str) -> str:
    return re.sub(r"[:\s]", "", fingerprint).lower()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expected", required=True,
                        help="expected signer SHA-256 fingerprint")
    parser.add_argument("--apksigner-output", required=True,
                        help="file containing apksigner --print-certs output")
    parser.add_argument("--pinned", default="",
                        help="optional pinned approved fingerprint")
    args = parser.parse_args()

    expected = normalize(args.expected)
    if not HEX64_RE.match(expected):
        print("FAIL: expected signer fingerprint is not 64 hex chars",
              file=sys.stderr)
        return 1
    pinned = normalize(args.pinned) if args.pinned.strip() else ""
    if pinned and not HEX64_RE.match(pinned):
        print("FAIL: pinned signer fingerprint is not 64 hex chars",
              file=sys.stderr)
        return 1
    if pinned and pinned != expected:
        print("FAIL: CI keystore signer does not match the pinned "
              "approved signer fingerprint", file=sys.stderr)
        return 1

    try:
        with open(args.apksigner_output, "r", encoding="utf-8",
                  errors="replace") as handle:
            output = handle.read()
    except OSError as error:
        print(f"FAIL: cannot read apksigner output: {error}", file=sys.stderr)
        return 2

    signers = sorted({normalize(m) for m in DIGEST_RE.findall(output)})
    if not signers:
        print("FAIL: no signer certificate SHA-256 digest found",
              file=sys.stderr)
        return 1
    if len(signers) != 1:
        print(f"FAIL: expected exactly one unique signer, found "
              f"{len(signers)}", file=sys.stderr)
        return 1
    if signers[0] != expected:
        print("FAIL: APK signer does not match the expected release signer",
              file=sys.stderr)
        return 1
    print(f"OK: single signer matches expected fingerprint {expected}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
