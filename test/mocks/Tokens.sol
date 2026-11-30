// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockERC20 is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(uint256 amount) external virtual {
        _burn(msg.sender, amount);
    }
}

/// @notice WETH9-style wrapped HYPE for local tests.
contract MockWHYPE is ERC20 {
    constructor() ERC20("Wrapped HYPE", "WHYPE") {}

    receive() external payable {
        _mint(msg.sender, msg.value);
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        _burn(msg.sender, wad);
        (bool ok,) = msg.sender.call{value: wad}("");
        require(ok, "WHYPE: send");
    }
}

/// @notice Token with configurable traps, used as a honeypot in shield tests.
/// - sellTaxBps: tax taken on transfers INTO `pair` (sells), sent to the owner.
/// - buyTaxBps: tax on transfers OUT OF `pair` (buys).
/// - blockSells: transfers into `pair` revert unless the sender is whitelisted.
/// - fakeProbe: on a blocked sell, revert with data that imitates the router's ProbeResult(huge, true).
contract TrapToken is ERC20 {
    address public owner;
    mapping(address => bool) public isPair;
    mapping(address => bool) public whitelisted;
    uint256 public sellTaxBps;
    uint256 public buyTaxBps;
    bool public blockSells;
    bool public fakeProbe;

    constructor() ERC20("Trap", "TRAP") {
        owner = msg.sender;
        whitelisted[msg.sender] = true;
        _mint(msg.sender, 1e30);
    }

    function setPair(address p, bool v) external {
        isPair[p] = v;
    }

    function setWhitelisted(address a, bool v) external {
        whitelisted[a] = v;
    }

    function setTaxes(uint256 buyBps, uint256 sellBps) external {
        buyTaxBps = buyBps;
        sellTaxBps = sellBps;
    }

    function setBlockSells(bool b, bool fake) external {
        blockSells = b;
        fakeProbe = fake;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && !whitelisted[from] && !whitelisted[to]) {
            if (isPair[to]) {
                if (blockSells) {
                    if (fakeProbe) {
                        // ProbeResult(uint256,bool) selector + (1e30, true)
                        bytes memory data = abi.encodeWithSignature("ProbeResult(uint256,bool)", uint256(1e30), true);
                        assembly {
                            revert(add(data, 32), mload(data))
                        }
                    }
                    revert("TRAP: sells disabled");
                }
                uint256 tax = value * sellTaxBps / 10_000;
                if (tax != 0) {
                    super._update(from, owner, tax);
                    value -= tax;
                }
            } else if (isPair[from]) {
                uint256 tax = value * buyTaxBps / 10_000;
                if (tax != 0) {
                    super._update(from, owner, tax);
                    value -= tax;
                }
            }
        }
        super._update(from, to, value);
    }
}
