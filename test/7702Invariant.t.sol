// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {SevenSevenZeroTwoCaller} from "src/7702Caller.sol";
import {CallBuilder} from "./CallBuilder.sol";

contract AccountingTarget {
    uint256 public value;
    uint256 public calls;

    function set(uint256 n, bool fail) external payable returns (uint256) {
        require(!fail);
        value = n;
        ++calls;
        unchecked {
            return n + 1;
        }
    }
}

contract NonPayableRelayer {
    function forward(address payable target, uint256 value, bytes calldata data) external returns (bool ok) {
        (ok,) = target.call{value: value}(data);
    }
}

contract AccountHandler is Test, CallBuilder {
    uint256 constant KEY = 0xA11CE;
    uint256 constant OTHER_KEY = 0xB0B;
    uint256 constant SECP256K1_N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141;

    uint256 public constant INITIAL = 100_000 ether;
    address public constant RELAYER = address(0xBEEF);

    SevenSevenZeroTwoCaller public account;
    AccountingTarget public sink;
    MockERC20 public token;
    NonPayableRelayer public badRelayer;

    uint256 public expectedNonce;
    uint256 public successfulCalls;
    uint256 public accountSpent;
    uint256 public relayerSpent;
    uint256 public sent;
    uint256 public tokensSent;
    uint256 public lastValue;
    bytes private previousBatch;

    constructor() {
        address eoa = vm.addr(KEY);
        SevenSevenZeroTwoCaller implementation = new SevenSevenZeroTwoCaller();
        vm.etch(eoa, address(implementation).code);
        account = SevenSevenZeroTwoCaller(payable(eoa));
        sink = new AccountingTarget();
        token = new MockERC20();
        badRelayer = new NonPayableRelayer();
        vm.deal(eoa, INITIAL);
        vm.deal(RELAYER, INITIAL);
        vm.deal(address(badRelayer), INITIAL);
        deal(address(token), eoa, INITIAL);
    }

    function _sign(uint256 key, bytes memory script, uint256 nonce_, uint256 deadline, bool compact)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = account.hashExecute(script, nonce_, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        if (compact) {
            bytes32 vs = bytes32(uint256(s) | (uint256(v - 27) << 255));
            return abi.encodePacked(r, vs);
        }
        return abi.encodePacked(r, s, v);
    }

    function signedBatch(
        uint96 amountSeed,
        uint96 contributionSeed,
        uint96 tokenSeed,
        uint256 value,
        bool fail,
        bool compact
    ) external {
        uint256 amount = bound(amountSeed, 0, 1 ether);
        uint256 contribution = bound(contributionSeed, 0, 2 ether);
        uint256 tokAmt = bound(tokenSeed, 0, 10 ether);

        bytes memory script = bytes.concat(
            encodeCall(address(sink), abi.encodeCall(sink.set, (value, false)), amount),
            encodeCall(address(token), abi.encodeCall(token.transfer, (address(sink), tokAmt)))
        );
        if (fail) {
            script = bytes.concat(script, encodeCall(address(sink), abi.encodeCall(sink.set, (0, true))));
        }

        uint256 deadline = block.timestamp + 1;
        bytes memory sig = _sign(KEY, script, account.nonce(), deadline, compact);
        bytes memory batch = abi.encodeCall(account.executeWithSignature, (script, deadline, sig));
        vm.prank(RELAYER);
        (bool ok,) = address(account).call{value: contribution}(batch);
        assertEq(ok, !fail);
        if (ok) {
            previousBatch = batch;
            ++expectedNonce;
            ++successfulCalls;
            sent += amount;
            tokensSent += tokAmt;
            relayerSpent += contribution < amount ? contribution : amount;
            accountSpent += amount > contribution ? amount - contribution : 0;
            lastValue = value;
        }
    }

    function dynamicValueSignedBatch(uint64 baseSeed, uint96 contributionSeed) external {
        uint256 base = bound(baseSeed, 0, 0.5 ether);
        uint256 dynamicVal = base + 1;
        uint256 contribution = bound(contributionSeed, 0, 1 ether);

        bytes memory script = bytes.concat(
            encodeCall(address(sink), abi.encodeCall(sink.set, (base, false)), 0, uint24(HEADER_BYTES), 0, 32),
            encodeDynamicValueCall(address(sink), abi.encodeCall(sink.set, (base + 10, false)))
        );

        uint256 deadline = block.timestamp + 1;
        bytes memory sig = _sign(KEY, script, account.nonce(), deadline, false);
        bytes memory batch = abi.encodeCall(account.executeWithSignature, (script, deadline, sig));
        vm.prank(RELAYER);
        (bool ok,) = address(account).call{value: contribution}(batch);
        assertTrue(ok);
        previousBatch = batch;
        ++expectedNonce;
        successfulCalls += 2;
        sent += dynamicVal;
        relayerSpent += contribution < dynamicVal ? contribution : dynamicVal;
        accountSpent += dynamicVal > contribution ? dynamicVal - contribution : 0;
        lastValue = base + 10;
    }

    function selfBatch(uint96 amountSeed, uint96 tokenSeed, uint256 value) external {
        uint256 amount = bound(amountSeed, 0, 1 ether);
        uint256 tokAmt = bound(tokenSeed, 0, 10 ether);
        bytes memory script = bytes.concat(
            encodeCall(address(sink), abi.encodeCall(sink.set, (value, false)), amount),
            encodeCall(address(token), abi.encodeCall(token.transfer, (address(sink), tokAmt)))
        );
        vm.prank(address(account));
        account.execute(script);
        ++successfulCalls;
        sent += amount;
        tokensSent += tokAmt;
        accountSpent += amount;
        lastValue = value;
    }

    function invalidateNoncesAndRejectStale(uint8 jumpSeed) external {
        uint256 jump = bound(jumpSeed, 1, 10);
        uint256 cur = account.nonce();
        uint256 deadline = block.timestamp + 100;

        // Pre-sign a future-nonce signature below cur + jump.
        bytes memory script = encodeCall(address(sink), abi.encodeCall(sink.set, (777, false)));
        bytes memory futureSig = _sign(KEY, script, cur + jump - 1, deadline, false);

        // Non-increasing invalidation must revert.
        vm.prank(address(account));
        (bool badOk,) = address(account).call(abi.encodeCall(account.invalidateNonces, (cur)));
        assertFalse(badOk);

        // Forward invalidation succeeds and permanently kills futureSig.
        vm.prank(address(account));
        account.invalidateNonces(cur + jump);
        expectedNonce = cur + jump;

        vm.prank(RELAYER);
        (bool staleOk,) =
            address(account).call(abi.encodeCall(account.executeWithSignature, (script, deadline, futureSig)));
        assertFalse(staleOk);
    }

    function cancelPendingNonce() external {
        uint256 deadline = block.timestamp + 1;
        bytes memory sig = _sign(KEY, hex"", account.nonce(), deadline, false);
        vm.prank(RELAYER);
        account.executeWithSignature(hex"", deadline, sig);
        ++expectedNonce;
    }

    function badSignatureAttack(uint8 mode, uint256 value) external {
        mode = uint8(bound(mode, 0, 3));
        bytes memory script = encodeCall(address(sink), abi.encodeCall(sink.set, (value, false)), 1 ether);
        uint256 deadline = mode == 2 ? block.timestamp - 1 : block.timestamp + 100;
        bytes memory sig;
        if (mode == 0) {
            // EIP-2 high-s malleable twin
            bytes32 digest = account.hashExecute(script, account.nonce(), deadline);
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, digest);
            bytes32 highS = bytes32(SECP256K1_N - uint256(s));
            sig = abi.encodePacked(r, highS, uint8(v == 27 ? 28 : 27));
        } else if (mode == 1) {
            // Wrong signer key
            sig = _sign(OTHER_KEY, script, account.nonce(), deadline, false);
        } else if (mode == 2) {
            // Expired deadline
            sig = _sign(KEY, script, account.nonce(), deadline, false);
        } else {
            // Tampered script byte
            sig = _sign(KEY, script, account.nonce(), deadline, false);
            script[script.length - 1] ^= 0x01;
        }
        vm.prank(RELAYER);
        (bool ok,) = address(account).call(abi.encodeCall(account.executeWithSignature, (script, deadline, sig)));
        assertFalse(ok);
    }

    function rejectedRelayerRefund(uint256 value) external {
        bytes memory script = encodeCall(address(sink), abi.encodeCall(sink.set, (value, false)));
        uint256 deadline = block.timestamp + 100;
        bytes memory sig = _sign(KEY, script, account.nonce(), deadline, false);
        bytes memory data = abi.encodeCall(account.executeWithSignature, (script, deadline, sig));
        bool ok = badRelayer.forward(payable(address(account)), 0.5 ether, data);
        assertFalse(ok);
    }

    function otherDelegateStorage(uint256 value) external {
        vm.store(address(account), bytes32(0), bytes32(value));
    }

    function replay() external {
        if (previousBatch.length == 0) return;
        vm.prank(RELAYER);
        (bool ok,) = address(account).call(previousBatch);
        assertFalse(ok);
    }

    function unauthorized(uint256 value) external {
        bytes memory script = bytes.concat(
            encodeCall(address(sink), abi.encodeCall(sink.set, (value, false)), 1 ether),
            encodeCall(address(token), abi.encodeCall(token.transfer, (RELAYER, 1 ether)))
        );
        vm.prank(RELAYER);
        (bool ok1,) = address(account).call(abi.encodeCall(account.execute, (script)));
        assertFalse(ok1);
        vm.prank(RELAYER);
        (bool ok2,) = address(account).call(abi.encodeCall(account.invalidateNonces, (account.nonce() + 1)));
        assertFalse(ok2);
    }
}

contract SevenSevenZeroTwoInvariantTest is Test {
    AccountHandler handler;

    function setUp() public {
        handler = new AccountHandler();
        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = handler.signedBatch.selector;
        selectors[1] = handler.dynamicValueSignedBatch.selector;
        selectors[2] = handler.selfBatch.selector;
        selectors[3] = handler.invalidateNoncesAndRejectStale.selector;
        selectors[4] = handler.cancelPendingNonce.selector;
        selectors[5] = handler.badSignatureAttack.selector;
        selectors[6] = handler.rejectedRelayerRefund.selector;
        selectors[7] = handler.otherDelegateStorage.selector;
        selectors[8] = handler.replay.selector;
        selectors[9] = handler.unauthorized.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    function invariant_nonce_state_eth_and_erc20_match_authorized_batches() public view {
        assertEq(handler.account().nonce(), handler.expectedNonce());
        assertEq(handler.sink().calls(), handler.successfulCalls());
        assertEq(handler.sink().value(), handler.lastValue());
        assertEq(address(handler.account()).balance, handler.INITIAL() - handler.accountSpent());
        assertEq(handler.RELAYER().balance, handler.INITIAL() - handler.relayerSpent());
        assertEq(address(handler.badRelayer()).balance, handler.INITIAL());
        assertEq(address(handler.sink()).balance, handler.sent());
        assertEq(handler.accountSpent() + handler.relayerSpent(), handler.sent());
        assertEq(handler.token().balanceOf(address(handler.account())), handler.INITIAL() - handler.tokensSent());
        assertEq(handler.token().balanceOf(address(handler.sink())), handler.tokensSent());
    }
}
