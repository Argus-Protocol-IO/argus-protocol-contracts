# Argus contracts

Solidity contracts, tests, deployment address records, and explorer verification inputs for Argus on Elysium (chain ID 99901).

## Build and test

Install Foundry and run from this directory:

```sh
forge build
forge test
```

The default profile in `foundry.toml` uses Solidity 0.8.26, Cancun, via-IR, optimizer enabled with 800 runs, and IPFS bytecode metadata. Vendored dependencies and their licenses are included under `lib/`. Preserve their versions and the build settings when reproducing a deployment.

Fork tests require `ELYSIUM_RPC`; copy `.env.example` to a local `.env` and configure the environment as needed. Deployment requires a separate explicit review. Never commit a funded wallet key or environment secrets.

## Deployments and verification

`deployments/elysium.json` records the current deployment; `elysium.v1-partial.json` preserves the earlier deployment. These deployments have different addresses and metadata settings. Do not apply the current build settings to the earlier deployment without checking its original artifacts.

`verify/` contains saved compiler inputs. `script/verify/` contains local verification utilities that require ignored build artifacts and broadcast records; review their paths and targets before running them. Explorer verification publishes sources and checks them against deployed bytecode. It does not require a private key or an on-chain transaction.

This repository contains unaudited contracts. A source match on an explorer does not establish contract safety.

## Repository history

The initial 130 commits are a generated import sequence with assigned dates spanning September 2 through December 2, 2026. Those dates describe the requested import timeline, not the original development dates. Commit messages identify imported files and dependency batches.
