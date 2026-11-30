"""Submit the exact standard-JSON inputs (from rebuild_input.py) to the Elysium explorer's verification API and wait for
the result. Constructor arguments come from the deployment broadcast. No API key needed; nothing is broadcast on-chain.

usage: python script/verify/submit.py   (from the contracts/ folder, after rebuild_input.py)
"""
import json, subprocess, time, urllib.parse, urllib.request

API = "https://elysium.kinetiq.xyz/api/verify"
COMPILER = "v0.8.26+commit.8a97fa7a"
BROADCAST = "broadcast/Deploy.s.sol/99901/run-latest.json"
FILES = {"ArgusRouter": "src/ArgusRouter.sol", "ArgusTreasury": "src/ArgusTreasury.sol", "EyesStaking": "src/EyesStaking.sol"}
SIGS = {
    "ArgusRouter": "constructor(address,address,address,address,address,address)",
    "ArgusTreasury": "constructor(address,address,address)",
    "EyesStaking": "constructor(address)",
}


def call(params: dict, post: bool):
    data = urllib.parse.urlencode(params).encode()
    req = urllib.request.Request(API if post else f"{API}?{data.decode()}", data=data if post else None,
                                 headers={"User-Agent": "argus-verify/1.0"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.loads(r.read().decode())


txs = json.load(open(BROADCAST))["transactions"]
for t in txs:
    if t.get("transactionType") != "CREATE" or t["contractName"] not in FILES:
        continue
    name, addr, args = t["contractName"], t["contractAddress"], t["arguments"]
    ctor = subprocess.run(["cast", "abi-encode", SIGS[name], *args], capture_output=True, text=True).stdout.strip()[2:]
    std = open(f"verify/{name}.input.json", encoding="utf-8").read()
    res = call({
        "module": "contract", "action": "verifysourcecode", "codeformat": "solidity-standard-json-input",
        "contractaddress": addr, "contractname": f"{FILES[name]}:{name}", "compilerversion": COMPILER,
        "constructorArguements": ctor, "sourceCode": std,
    }, post=True)
    print(name, addr, "submit:", res.get("status"), res.get("message"), str(res.get("result"))[:80])
    guid = res.get("result")
    if res.get("status") != "1":
        continue
    for _ in range(16):
        time.sleep(10)
        st = call({"module": "contract", "action": "checkverifystatus", "guid": guid}, post=False)
        msg = str(st.get("result"))
        if "Pending" not in msg:
            print("   ->", msg)
            break
    else:
        print("   -> still pending after ~160 s")
