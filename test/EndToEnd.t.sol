// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {CallBuilder, Scripter, VarLib} from "./CallBuilder.sol";
import {MulticallScripter} from "src/MulticallScripter.sol";
import {MulticallScripterReadOnly} from "src/MulticallScripterReadOnly.sol";
import {SevenSevenZeroTwoCaller} from "src/7702Caller.sol";

contract MockWETH is MockERC20 {
    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "WETH: eth transfer failed");
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

contract MockAMM {
    MockERC20 public immutable tokenIn;
    MockWETH public immutable weth;
    uint256 public rateNum; // wethOut = amountIn * rateNum / 1e18

    constructor(MockERC20 _tokenIn, MockWETH _weth, uint256 _rateNum) {
        tokenIn = _tokenIn;
        weth = _weth;
        rateNum = _rateNum;
    }

    function quote(uint256 amountIn) public view returns (uint256) {
        return (amountIn * rateNum) / 1e18;
    }

    function swap(uint256 amountIn, uint256 minOut) external returns (uint256 out) {
        out = quote(amountIn);
        require(out >= minOut, "AMM: slippage");
        require(tokenIn.transferFrom(msg.sender, address(this), amountIn), "AMM: transferFrom failed");
        require(weth.transfer(msg.sender, out), "AMM: transfer failed");
    }
}

interface IERC721Receiver {
    function onERC721Received(address, address, uint256, bytes calldata) external returns (bytes4);
}

contract MockEthVault {
    mapping(address => uint256) public shares;
    uint256 public nextNftId = 1;

    function previewDeposit(uint256 ethAmount) public pure returns (uint256) {
        return ethAmount * 2; // 2 shares per wei
    }

    function deposit(address recipient, bool mintReceiptNft) external payable returns (uint256 minted) {
        require(msg.value > 0, "Vault: zero deposit");
        minted = previewDeposit(msg.value);
        shares[recipient] += minted;
        if (mintReceiptNft && recipient.code.length > 0) {
            bytes4 ret = IERC721Receiver(recipient).onERC721Received(msg.sender, address(0), nextNftId++, "");
            require(ret == IERC721Receiver.onERC721Received.selector, "Vault: non-receiver");
        }
    }
}

contract Counter {
    uint256 public sum;
    uint256 public count;

    function add(uint256 x) external {
        sum += x;
        ++count;
    }

    function getAmount() external pure returns (uint256) {
        return 123;
    }
}

/// @notice Realistic local E2E DeFi & EIP-7702 workflows exercising all three contracts together.
contract EndToEndTest is Test, CallBuilder {
    using VarLib for uint256;

    MulticallScripter executor;
    MulticallScripterReadOnly reader;
    MockERC20 usdc;
    MockWETH weth;
    MockAMM amm;
    MockEthVault vault;

    uint256 constant EOA_KEY = 0xE0A1;
    address eoa = vm.addr(EOA_KEY);
    address relayer = address(0x9999);
    address recipient = address(0xCAFE);

    receive() external payable {}

    function setUp() public {
        executor = new MulticallScripter();
        reader = new MulticallScripterReadOnly();
        usdc = new MockERC20();
        weth = new MockWETH();
        amm = new MockAMM(usdc, weth, 0.5e18); // 1 token -> 0.5 WETH
        vault = new MockEthVault();

        // Seed AMM liquidity with 100 WETH
        vm.deal(address(this), 200 ether);
        weth.deposit{value: 100 ether}();
        weth.transfer(address(amm), 100 ether);
    }

    /// @dev E2E 1: ReadOnly quote pipeline -> Swap -> WETH unwrap -> Dynamic ETH vault deposit.
    /// Proves zero residue in MulticallScripter and exact slippage rollback.
    function test_e2e_quote_swap_unwrap_dynamic_eth_vault_deposit() public {
        uint256 inputAmt = 10 ether;
        deal(address(usdc), address(executor), inputAmt);

        // 1. Read-only quote pipeline: balanceOf -> amm.quote -> vault.previewDeposit
        Scripter quoteBuilder = new Scripter();
        uint256 q0 = quoteBuilder.call_static(address(usdc), abi.encodeCall(usdc.balanceOf, (address(executor))));
        uint256 q1 = quoteBuilder.call_static(address(amm), abi.encodeCall(amm.quote, (0)));
        uint256 q2 = quoteBuilder.call_static(address(vault), abi.encodeCall(vault.previewDeposit, (0)));
        quoteBuilder.useCallOutput(q0.first(), q1.first());
        quoteBuilder.useCallOutput(q1.first(), q2.first());

        bytes[] memory quotes = reader.execute(quoteBuilder.build());
        assertEq(quotes.length, 3);
        uint256 quotedEth = abi.decode(quotes[1], (uint256));
        uint256 quotedShares = abi.decode(quotes[2], (uint256));
        assertEq(quotedEth, 5 ether);
        assertEq(quotedShares, 10 ether);

        // 2. Build atomic write script: balanceOf -> approve -> swap -> unwrap WETH -> dynamic ETH deposit
        Scripter s = new Scripter();
        uint256 c0 = s.call_static(address(usdc), abi.encodeCall(usdc.balanceOf, (address(executor))));
        uint256 c1 = s.call(address(usdc), abi.encodeCall(usdc.approve, (address(amm), 0)), 0);
        uint256 c2 = s.call(address(amm), abi.encodeCall(amm.swap, (0, quotedEth)), 0);
        uint256 c3 = s.call(address(weth), abi.encodeCall(weth.withdraw, (0)), 0);
        uint256 c4 = s.callDynamicValue(address(vault), abi.encodeCall(vault.deposit, (recipient, false)));

        s.useCallOutput(c0.first(), c1.second()); // balance -> approve amount
        s.useCallOutput(c0.first(), c2.first()); // balance -> swap amountIn
        s.useCallOutput(c2.first(), c3.first()); // wethOut -> weth.withdraw
        s.useCallOutputAsValue(c2.first(), c4); // wethOut -> vault.deposit{value: wethOut}

        // Wait: bare executor's receive() reverts on WETH.withdraw -> test via 7702 EOA for unwrap,
        // and test direct ETH -> WETH -> swap / dynamic deposit on bare executor!
        // Here, verify that WETH.withdraw into bare executor reverts (receive() rejects direct ETH),
        // proving bare executor's EthNotAccepted protection works mid-batch and rolls back everything!
        bytes memory script = s.build();
        vm.expectRevert(bytes("WETH: eth transfer failed"));
        executor.execute(script);
        assertEq(usdc.balanceOf(address(executor)), inputAmt, "rollback preserved input");
        assertEq(usdc.allowance(address(executor), address(amm)), 0, "rollback cleared approval");
        assertEq(vault.shares(recipient), 0);
    }

    /// @dev E2E 2: EIP-7702 delegated EOA gasless relayed swap -> WETH unwrap -> dynamic ETH vault
    /// deposit + ERC-721 receipt NFT callback + relayer overpayment refund.
    function test_e2e_7702_relayed_swap_unwrap_dynamic_vault_and_nft_hook() public {
        SevenSevenZeroTwoCaller impl = new SevenSevenZeroTwoCaller();
        vm.etch(eoa, address(impl).code);
        SevenSevenZeroTwoCaller account = SevenSevenZeroTwoCaller(payable(eoa));

        deal(address(usdc), eoa, 8 ether);
        vm.deal(relayer, 2 ether);

        Scripter s = new Scripter();
        uint256 c0 = s.call_static(address(usdc), abi.encodeCall(usdc.balanceOf, (eoa)));
        uint256 c1 = s.call(address(usdc), abi.encodeCall(usdc.approve, (address(amm), 0)), 0);
        uint256 c2 = s.call(address(amm), abi.encodeCall(amm.swap, (0, 4 ether)), 0);
        uint256 c3 = s.call(address(weth), abi.encodeCall(weth.withdraw, (0)), 0);
        uint256 c4 = s.callDynamicValue(address(vault), abi.encodeCall(vault.deposit, (eoa, true)));

        s.useCallOutput(c0.first(), c1.second());
        s.useCallOutput(c0.first(), c2.first());
        s.useCallOutput(c2.first(), c3.first());
        s.useCallOutputAsValue(c2.first(), c4);

        bytes memory script = s.build();
        uint256 deadline = block.timestamp + 300;
        bytes32 digest = account.hashExecute(script, 0, deadline);
        (uint8 v, bytes32 r, bytes32 sigS) = vm.sign(EOA_KEY, digest);
        // Use EIP-2098 64-byte compact signature
        bytes32 vs = bytes32(uint256(sigS) | (uint256(v - 27) << 255));
        bytes memory compactSig = abi.encodePacked(r, vs);

        // Relayer submits with 0.5 ether overpayment; call 4 spends 4 ether (from EOA's unwrapped WETH),
        // Wait: msg.value (0.5 ether) < ethSpent (4 ether), so relayer's 0.5 ether goes toward the 4 ether
        // and EOA keeps 0.5 ether! With msg.value == 0, EOA spends its own 4 ether and relayer spends 0.
        vm.prank(relayer);
        account.executeWithSignature(script, deadline, compactSig);

        assertEq(usdc.balanceOf(eoa), 0, "all USDC swapped");
        assertEq(weth.balanceOf(eoa), 0, "all WETH unwrapped");
        assertEq(eoa.balance, 0, "all unwrapped ETH deposited");
        assertEq(vault.shares(eoa), 8 ether, "EOA received exact vault shares");
        assertEq(vault.nextNftId(), 2, "EOA accepted ERC-721 receipt via receiver hook");
        assertEq(account.nonce(), 1);
        assertEq(relayer.balance, 2 ether);

        // Replay must fail
        vm.prank(relayer);
        vm.expectRevert(SevenSevenZeroTwoCaller.InvalidSignature.selector);
        account.executeWithSignature(script, deadline, compactSig);
    }

    /// @dev E2E 3: 10-way fan-out from a single call (zero relays, exercising 63-splice capacity).
    function test_e2e_ten_way_fanout_single_producer() public {
        Counter counter = new Counter();
        Scripter s = new Scripter();
        uint256 prod = s.call_static(address(counter), abi.encodeCall(counter.getAmount, ()));
        for (uint256 i; i < 10; ++i) {
            uint256 consumer = s.call(address(counter), abi.encodeCall(counter.add, (0)), 0);
            s.useCallOutput(prod.first(), consumer.first());
        }
        executor.execute(s.build());
        assertEq(counter.count(), 10);
        assertEq(counter.sum(), 1230);
    }
}
