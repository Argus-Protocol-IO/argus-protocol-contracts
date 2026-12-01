// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Compiles the Uniswap v4 PoolManager (with its own optimizer profile) for local unit tests, which deploy it via
// `deployCode`. Keeping this import out of the test files means the Argus contracts under test are built with the
// exact same settings as the deployment artifacts.
import {PoolManager} from "v4-core/PoolManager.sol";
