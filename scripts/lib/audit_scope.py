"""Derive the audit inventory of one deployment profile from its roots and Solidity imports."""
import json
import posixpath
import re

OPTIONAL_ROOTS = (
    "contracts/DegenerusGameLens.sol", "contracts/CrapsLens.sol",
    "contracts/DeityBoonViewer.sol", "contracts/DeityPassCustomizationRenderer.sol",
    "contracts/profiles/Selected.sol",
)
# The audit covers the launch build only. The EIP-170 build is an emergency fallback, out of scope.
PROFILE = "glamsterdam"
DISPLAY = {"contracts/Icons32Data.sol", "contracts/DeityPassCustomizationRenderer.sol"}


def inventory(root, profile=PROFILE):
    """Return (reached, unreached) production sources, whichever profile the tree is generated for."""
    sources = {p.relative_to(root).as_posix(): p.read_text()
               for p in (root / "contracts").rglob("*.sol")
               if p.relative_to(root).parts[1] not in {"mocks", "test"}}
    graph = {}
    contracts = {}
    for path, content in sources.items():
        content = re.sub(r"/\*.*?\*/|//[^\n]*", "", content, flags=re.S)
        graph[path] = [posixpath.normpath(posixpath.join(posixpath.dirname(path), imported))
                       for imported in re.findall(r'import\s+(?:[^;]*?from\s+)?["\']([^"\']+)["\']\s*;', content)
                       if imported.startswith(".")]
        for name in re.findall(r"\b(?:contract|library|interface)\s+(\w+)", content):
            contracts[name] = path
    manifest = root / f"deployments/{profile}.json"
    if not manifest.exists():
        return set(sources), set()
    shells = f"contracts/profiles/{profile}/"
    rows = json.loads(manifest.read_text())["deployments"]
    todo = list(OPTIONAL_ROOTS) + [contracts[row["contract"]] for row in rows]
    todo += [path for path in sources if path.startswith(shells)]
    reached = set()
    while todo:
        path = todo.pop()
        # The generated DegenerusGame, Coinflip, CrapsBattle and Selected import the selected
        # profile's shells: another profile's shells are not followed.
        other = re.match(r"contracts/profiles/[^/]+/", path) and not path.startswith(shells)
        if path in reached or other:
            continue
        if path not in sources:
            raise ValueError(f"Missing production import/root: {path}")
        reached.add(path)
        todo.extend(graph[path])
    return reached, set(sources) - reached
