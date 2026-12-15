#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
architecture="${1:-universal}"
case "$architecture" in
  universal) architectures=(x86_64 arm64) ;;
  x86_64|arm64) architectures=("$architecture") ;;
  *) echo "Usage: $0 [universal|x86_64|arm64]" >&2; exit 2 ;;
esac
app="build/FreeAPI.app"
embedded="$app/Contents/embedded.provisionprofile"
installed=()
for previous in /Applications/FreeAPI.app "$HOME/Applications/FreeAPI.app"; do
  [[ -d "$previous" ]] || continue
  signature=$(/usr/bin/codesign -dv "$previous" 2>&1) || {
    echo "Cannot determine the installed FreeAPI signature." >&2
    exit 1
  }
  if ! grep -qx 'Signature=adhoc' <<< "$signature"; then
    installed+=("$previous")
  fi
done

if [[ -n "${FREEAPI_SIGN_IDENTITY+x}${FREEAPI_SIGN_PROFILE+x}" ]]; then
  if [[ ${FREEAPI_SIGN_IDENTITY:-} != "Developer ID Application: "* ||
        ! -f ${FREEAPI_SIGN_PROFILE:-} || ! -r ${FREEAPI_SIGN_PROFILE:-} ]]; then
    echo "Set both FREEAPI_SIGN_IDENTITY (full Developer ID Application name) and FREEAPI_SIGN_PROFILE (readable profile)." >&2
    exit 2
  fi
  signing="Developer ID"
elif [[ ${#installed[@]} -gt 0 || -e "$embedded" ]]; then
  echo "Refusing an ad-hoc build over a signed release. Set FREEAPI_SIGN_IDENTITY and FREEAPI_SIGN_PROFILE." >&2
  exit 1
else
  signing="ad-hoc"
fi

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/bin
for arch in "${architectures[@]}"; do
  xcrun swiftc -swift-version 5 -O -target "${arch}-apple-macos15.0" \
    Sources/*.swift -o "build/bin/FreeAPI-$arch" \
    -framework AppKit -framework SwiftUI -framework Network -framework Security
done
if [[ "$architecture" == universal ]]; then
  xcrun lipo -create build/bin/FreeAPI-x86_64 build/bin/FreeAPI-arm64 -output "$app/Contents/MacOS/FreeAPI"
else
  cp "build/bin/FreeAPI-$architecture" "$app/Contents/MacOS/FreeAPI"
fi
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/guardian.sh Resources/AppIcon.icns "$app/Contents/Resources/"
chmod +x "$app/Contents/MacOS/FreeAPI" "$app/Contents/Resources/guardian.sh"
if [[ "$signing" == "ad-hoc" ]]; then
  /usr/bin/codesign --force --sign - "$app"
  /usr/bin/codesign --verify --strict "$app"
else
  /usr/bin/python3 - "$app" ${installed[@]+"${installed[@]}"} <<'PY'
import datetime
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile


def require(condition, message):
    if not condition:
        sys.exit(message)


def run(*args, data=None, diagnostic=False):
    result = subprocess.run(args, input=data, capture_output=True)
    require(result.returncode == 0, f"Signing failed at {Path(args[0]).name} {args[1]}.")
    return result.stderr if diagnostic else result.stdout


def entitlements(path):
    return plistlib.loads(run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", path))


def verify_profile(work, profile):
    # A Developer ID profile can outlive Apple's CMS signer. Check its chain at issuance.
    decoded = run("/usr/bin/security", "cms", "-D", data=profile)
    info = plistlib.loads(decoded)
    require(info["CreationDate"] <= datetime.datetime.utcnow() < info["ExpirationDate"],
            "Provisioning profile is not currently valid.")
    issued = info["CreationDate"].replace(tzinfo=datetime.timezone.utc)
    roots = work / "roots.pem"
    roots.write_bytes(run("/usr/bin/security", "find-certificate", "-a", "-p", "-c", "Apple Root CA",
                          "/System/Library/Keychains/SystemRootCertificates.keychain"))
    signer = work / "signer.pem"
    for cms in (profile, info["DER-Encoded-Profile"]):
        payload = run("/usr/bin/openssl", "cms", "-verify", "-binary", "-inform", "DER", "-purpose", "any",
                      "-attime", str(int(issued.timestamp())), "-CAfile", roots, "-CApath", work,
                      "-signer", signer, data=cms)
        subject = run("/usr/bin/openssl", "x509", "-in", signer, "-noout", "-subject", "-nameopt", "RFC2253")
        require(re.search(rb",O=Apple Inc\.,CN=(Mac OS X|WWDR) Provisioning Profile Signing$", subject),
                "Unexpected provisioning profile signer.")
        if cms is profile:
            require(payload == decoded, "Inconsistent provisioning profile payload.")
    require(info.get("ProvisionsAllDevices") is True and set(info["Platform"]) & {"OSX", "macOS"},
            "Use a Developer ID distribution profile for macOS.")
    return info


def sign(work):
    app = Path(sys.argv[1])
    identity = os.environ["FREEAPI_SIGN_IDENTITY"]
    match = re.fullmatch(r"Developer ID Application: .+ \(([A-Z0-9]{10})\)", identity)
    require(match, "Use the complete Developer ID Application name, including the Team ID.")
    team = match.group(1)
    bundle = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
    require(bundle == "local.freeapi", "Unexpected FreeAPI bundle identifier.")
    profile = Path(os.environ["FREEAPI_SIGN_PROFILE"]).read_bytes()
    info = verify_profile(work, profile)
    app_key = "com.apple.application-identifier"
    team_key = "com.apple.developer.team-identifier"
    allowed = info["Entitlements"]
    app_id = allowed[app_key]
    prefix, _, suffix = app_id.partition(".")
    require(prefix in info["ApplicationIdentifierPrefix"] and suffix == bundle,
            "Use an explicit provisioning profile for local.freeapi.")
    require(team in info["TeamIdentifier"] and allowed[team_key] == team,
            "Provisioning profile and signing team differ.")

    # security and codesign use the certificate's SHA-1 fingerprint to select a local identity.
    identities = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning").decode()
    matches = set(re.findall(r'^\s*\d+\) ([\dA-Fa-f]{40}) "' + re.escape(identity) + r'"\s*$',
                             identities, re.MULTILINE))
    certificates = {hashlib.sha1(cert).hexdigest().upper() for cert in info["DeveloperCertificates"]}
    valid = certificates.intersection(value.upper() for value in matches)
    require(len(valid) == 1, "Expected one valid local Developer ID identity authorized by this profile.")
    fingerprint = valid.pop()

    requirement = (f'=anchor apple generic and identifier "{bundle}" and '
                   'certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                   'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                   f'certificate leaf[subject.OU] = "{team}"')
    verify = ("/usr/bin/codesign", "--verify", "--strict", "--all-architectures", "-R")
    previous_requirements = []
    for previous in sys.argv[2:]:
        run(*verify, requirement, previous)
        old = entitlements(previous)
        groups = old.get("keychain-access-groups") or [old.get(app_key)]
        require(old.get(app_key) == app_id and groups[0] == app_id,
                "Installed application identifier or default keychain group would change.")
        # -R expects the expression alone, not the "designated =>" label printed by -r.
        rules = run("/usr/bin/codesign", "-d", "-r-", previous).decode()
        dr = re.search(r"^(?:# )?designated => (.+)$", rules, re.MULTILINE)
        require(dr, "Cannot read the installed designated requirement.")
        previous_requirements.append("=" + dr.group(1))

    # With no shared groups, the application identifier is the default keychain access group.
    claims = {app_key: app_id, team_key: team}
    plist = work / "FreeAPI.entitlements"
    plist.write_bytes(plistlib.dumps(claims))
    (app / "Contents/embedded.provisionprofile").write_bytes(profile)
    run("/usr/bin/codesign", "--force", "--sign", fingerprint, "--timestamp", "--options", "runtime",
        "--entitlements", plist, app)
    run(*verify, requirement, app)
    for dr in previous_requirements:
        run(*verify, dr, app)
    require(entitlements(app) == claims, "Unexpected signed entitlements.")
    details = run("/usr/bin/codesign", "-dv", "--verbose=4", app, diagnostic=True)
    require(b"Timestamp=" in details and re.search(rb"flags=0x\w+\([^)]*\bruntime\b", details),
            "Missing secure timestamp or hardened runtime.")


try:
    with tempfile.TemporaryDirectory() as directory:
        sign(Path(directory))
except (OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException):
    sys.exit("Cannot read signing inputs or validate provisioning profile fields.")
PY
fi
echo "Built: $project_root/$app ($architecture; $signing signed)"
