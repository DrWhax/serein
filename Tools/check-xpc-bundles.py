"""Check each installed peer and its exact signed sandbox against the build inputs."""
from pathlib import Path
import plistlib
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
NAMES = dict(app="SignalSafe", decoder="SignalMediaDecoder", parser="SignalLinkPreviewParser",
             fetcher="SignalLinkPreviewFetcher", gifs="SignalGifSearch", voice="SignalVoiceNoteEncoder",
             calling="SignalCalling", messages="SignalMessageParser")
PEERS = {role: "org.signalsafe." + name for role, name in NAMES.items()}


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def details(bundle):
    subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)
    lines = subprocess.check_output(["codesign", "-dv", bundle], stderr=subprocess.STDOUT, text=True)
    return dict(line.split("=", 1) for line in lines.splitlines() if "=" in line)


def entitlements(bundle, profile, extra=""):
    signed = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", bundle],
                                     stderr=subprocess.DEVNULL)
    expected = subprocess.check_output([ROOT / "Tools/sbpl-entitlements.sh", profile, extra])
    # Normalize serialization while preserving boolean vs. numeric values.
    check(plistlib.dumps(plistlib.loads(signed)) == plistlib.dumps(plistlib.loads(expected)),
          f"{bundle}: signed entitlements differ from {profile}")


def main(app):
    services = app / "Contents/XPCServices"
    expected = {name + ".xpc" for role, name in NAMES.items() if role != "app"}
    check({p.name for p in services.glob("*.xpc")} == expected, "unexpected XPC bundle set")
    team = details(app)["TeamIdentifier"]
    adhoc = team == "not set"
    for role, name in NAMES.items():
        bundle = app if role == "app" else services / (name + ".xpc")
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        signature = details(bundle)
        check(signature["Identifier"] == info["CFBundleIdentifier"] == PEERS[role], f"{role}: wrong identifier")
        check(signature["TeamIdentifier"] == team, f"{role}: wrong signing team")
        check(info["SereinXPCPeers"] == PEERS, f"{role}: wrong peer mapping")
        check(("SereinXPCSameTeam" not in info) if adhoc else info.get("SereinXPCSameTeam") is True,
              f"{role}: incorrect team policy")
        extra = "<key>com.apple.security.cs.disable-library-validation</key><true/>" if adhoc and role == "app" else ""
        profile = "Serein" if role == "app" else name
        entitlements(bundle, ROOT / f"Packages/SignalMediaService/Sandbox/{profile}.sb", extra)
        if role == "messages":
            child = bundle / "Contents/MacOS/SignalMessageParserChild"
            check(details(child)["TeamIdentifier"] == team, "parser child team mismatch")
            entitlements(child, "--hardening-only")
    print(f"XPC signatures, peer maps and signed profiles match for app, seven helpers and parser child (team: {team})")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
