"""Reject new direct Keychain paths in Mac app and companion sources."""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
roots = ["Ambulando", "AmbulandoMac", "AmbulandoCore/Sources", "AmbulandoLocalAgent/Sources"]
calls = re.compile(r"\b(?:SecItem(?:CopyMatching|Add|Update|Delete)|SecKeychain\w+|SecKeyCreateRandomKey)\b")
helper = {
    "AmbulandoAgentHost/main.swift": 1,
    "AmbulandoRoutineService/main.swift": 1,
    "AmbulandoLocalAgent/EncryptedAgentVault.swift": 3,
    "AmbulandoLocalAgent/IdentityAndSecrets.swift": 4,
    "AmbulandoLocalAgent/RoutineInstallation.swift": 2,
}
vault = "AmbulandoCore/Sources/AmbulandoCore/Crypto/EncryptedLocalVault.swift"
workspace = "AmbulandoCore/Sources/AmbulandoCore/Encryption/WorkspaceKeyring.swift"
interactive = []
for folder in roots:
    for path in (root / folder).rglob("*"):
        if path.suffix not in {".swift", ".m", ".mm", ".h", ".c", ".cpp"}:
            continue
        name = path.relative_to(root).as_posix()
        source = path.read_text()
        if name == workspace:
            start = source.index("#if !os(macOS)\n/// Device-only Keychain")
            source = source[:start] + source[source.index("#endif", start):]
        if folder == "AmbulandoLocalAgent/Sources":
            expected = helper.pop(path.relative_to(root / folder).as_posix(), 0)
            if len(calls.findall(source)) != expected or re.search(
                r"SecKeychainSetUserInteractionAllowed\s*\(\s*(?!false\))", source
            ):
                raise SystemExit(f"Review helper Keychain access in {name}")
            continue
        if name == vault:
            if source.count("SecKeychainSetUserInteractionAllowed(") != 2 or (
                "let interactive = personalUnlock && PersonalPromptBudget.shared.claim()" not in source
            ):
                raise SystemExit("Review wrapping-key interaction budget")
        for number, line in enumerate(source.splitlines(), 1):
            if "AppKeychain.perform(personalUnlock:" in line:
                interactive.append((name, line.strip()))
            if not calls.search(line):
                continue
            if "AppKeychain.perform" in line and "SecKeychain" not in line:
                continue
            if name == vault and "SecKeychainSetUserInteractionAllowed(" in line:
                continue
            raise SystemExit(f"Unmediated Keychain call at {name}:{number}")
if helper or interactive != [(vault, "let status = AppKeychain.perform(personalUnlock: backend == .loginKeychain) { SecItemCopyMatching(query as CFDictionary, &result) }")]:
    raise SystemExit("Review Mac Keychain prompt ownership")
print("PASS single Mac wrapping-key interaction path and silent helpers")
