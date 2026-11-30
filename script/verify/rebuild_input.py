"""Rebuild the exact solc standard-JSON input a deployed contract was compiled from, using the artifact's metadata.

For each contract: read out/<File>.sol/<Name>.json metadata (compiler, settings, source list + keccak256), load the
source files from disk, check every keccak256 matches, write verify/<Name>.input.json, compile it with the same solc,
and compare the runtime bytecode (immutables masked) and the CBOR metadata against the chain.

usage: python script/verify/rebuild_input.py   (from the contracts/ folder)
"""
import json, os, subprocess, sys, pathlib
from Crypto.Hash import keccak as _k

SOLC = os.path.expandvars(r"%APPDATA%\svm\0.8.26\solc-0.8.26")
RPC = "https://rpc.elysium.kinetiq.xyz"
TARGETS = [
    ("src/ArgusRouter.sol", "ArgusRouter", "0xbd46AFF221B430B0C72A8fbD0f1b918A54007A13"),
    ("src/ArgusTreasury.sol", "ArgusTreasury", "0xB6b10012E02E2054D54F545957AE1EF95218f0CF"),
    ("src/EyesStaking.sol", "EyesStaking", "0x1d1f08E5e3CE926FFf655e4Da45D9aFf258f495e"),
]
OUT = pathlib.Path("verify")
OUT.mkdir(exist_ok=True)


def masked(code: bytes, refs: dict) -> bytearray:
    b = bytearray(code)
    for rs in refs.values():
        for r in rs:
            b[r["start"]:r["start"] + r["length"]] = b"\0" * r["length"]
    return b


ok_all = True
for src, name, addr in TARGETS:
    art = json.load(open(f"out/{os.path.basename(src)}/{name}.json", encoding="utf-8"))
    md = json.loads(art["rawMetadata"])
    st = dict(md["settings"])
    st.pop("compilationTarget", None)
    st["outputSelection"] = {"*": {"*": ["evm.deployedBytecode.object", "evm.deployedBytecode.immutableReferences", "metadata"]}}
    sources, bad = {}, []
    for path, meta in md["sources"].items():
        raw = open(path, "rb").read()
        text = raw.decode("utf-8")
        h = "0x" + _k.new(digest_bits=256, data=raw).hexdigest()
        if h.lower() != meta["keccak256"].lower():
            bad.append(path)
        sources[path] = {"content": text}
    std = {"language": "Solidity", "sources": sources, "settings": st}
    (OUT / f"{name}.input.json").write_text(json.dumps(std), encoding="utf-8")
    res = subprocess.run([SOLC, "--standard-json"], input=json.dumps(std), capture_output=True, text=True)
    o = json.loads(res.stdout)
    errs = [e for e in o.get("errors", []) if e.get("severity") == "error"]
    c = o["contracts"][src][name]
    built = bytes.fromhex(c["evm"]["deployedBytecode"]["object"])
    refs = c["evm"]["deployedBytecode"].get("immutableReferences", {})
    chain = bytes.fromhex(subprocess.run(["cast", "code", addr, "--rpc-url", RPC], capture_output=True, text=True).stdout.strip()[2:])
    a, b = masked(built, refs), masked(chain, refs)
    n = int.from_bytes(built[-2:], "big") + 2
    full = a == b
    print(f"{name}: sources {len(sources)} (hash mismatches: {bad or 'none'}), compile errors {len(errs)}, "
          f"code match {a[:-n] == b[:-n]}, metadata match {a[-n:] == b[-n:]} -> {'FULL MATCH' if full else 'MISMATCH'}")
    ok_all &= full and not bad and not errs
sys.exit(0 if ok_all else 1)
