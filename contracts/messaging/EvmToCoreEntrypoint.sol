// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.25;

import {Config} from "../Config.sol";
import {
  EVM_INTEROP_MANAGER_ADDR,
  READ_CORE,
  STOP_LOSS_ORDER,
  TAKE_PROFIT_LIMIT_ORDER,
  MAX_TIME_IN_FORCE,
  MAX_ORDER_EXPIRY
} from "../Constants.sol";
import {IEvmToCoreEntrypoint} from "../interfaces/IEvmToCoreEntrypoint.sol";
import {IEvmToCoreMessenger} from "../interfaces/IEvmToCoreMessenger.sol";
import {TxTypes} from "../lib/TxTypes.sol";

/// @notice User-facing entrypoint for EVM-to-Core writes.
/// Also provides EvmInteropManager-callable functions for deposit registration
/// and EVM token link finalization. Only caller of EvmToCoreMessenger.
contract EvmToCoreEntrypoint is Config {
  error EvmToCoreEntrypoint_CallerNotAuthorized();
  error EvmToCoreEntrypoint_CoreReadFailed();
  error EvmToCoreEntrypoint_InvalidAccountIndex();
  error EvmToCoreEntrypoint_InvalidApiKeyIndex();
  error EvmToCoreEntrypoint_InvalidPubKey();
  error EvmToCoreEntrypoint_InvalidRecipient();
  error EvmToCoreEntrypoint_InvalidAmount();
  error EvmToCoreEntrypoint_InvalidAssetIndex();
  error EvmToCoreEntrypoint_InvalidEvmToken();
  error EvmToCoreEntrypoint_InvalidCreateOrderParameters();
  error EvmToCoreEntrypoint_InvalidMarketIndex();
  error EvmToCoreEntrypoint_InvalidShareAmount();
  error EvmToCoreEntrypoint_L1AccountDoesNotExist();
  error EvmToCoreEntrypoint_ReentrantCall();
  error EvmToCoreEntrypoint_UnknownOrder();
  error EvmToCoreEntrypoint_InvalidL1CoreMessaging();

  IEvmToCoreMessenger public immutable EVM_TO_CORE_MESSENGER;
  address public immutable L1_CORE_MESSAGING;

  constructor(IEvmToCoreMessenger _evmToCoreMessenger, address _l1CoreMessaging) {
    if (_l1CoreMessaging == address(0)) revert EvmToCoreEntrypoint_InvalidL1CoreMessaging();
    EVM_TO_CORE_MESSENGER = _evmToCoreMessenger;
    L1_CORE_MESSAGING = _l1CoreMessaging;
  }

  /// @notice Extra gas burned on the first EVM-account send-to-Core deposit
  /// to each recipient address.
  uint256 internal constant FIRST_CORE_WRITE_GAS = 146_000;
  uint160 private constant L1_TO_L2_ALIAS_OFFSET = uint160(0x1111000000000000000000000000000000001111);

  /// @custom:storage-location erc7201:lighter.storage.EvmToCoreEntrypoint
  struct EvmToCoreEntrypointStorage {
    mapping(address => bool) registered;
    mapping(uint64 reqId => IEvmToCoreEntrypoint.Order) orders;
  }

  // keccak256(abi.encode(uint256(keccak256("lighter.storage.EvmToCoreEntrypoint")) - 1)) & ~bytes32(uint256(0xff))
  bytes32 private constant EvmToCoreEntrypointStorageLocation = 0xb49f6e252d4f900888218502e6f8e421a90840a3d2dbd2a35980f44147651200;

  function _getEvmToCoreEntrypointStorage() private pure returns (EvmToCoreEntrypointStorage storage $) {
    assembly {
      $.slot := EvmToCoreEntrypointStorageLocation
    }
  }

  uint256 private constant _REENTRANCY_TSLOT = 0x00;

  modifier nonReentrant() {
    bool locked;
    assembly {
      locked := tload(_REENTRANCY_TSLOT)
    }
    if (locked) revert EvmToCoreEntrypoint_ReentrantCall();
    assembly {
      tstore(_REENTRANCY_TSLOT, 1)
    }
    _;
    assembly {
      tstore(_REENTRANCY_TSLOT, 0)
    }
  }

  modifier onlyEvmInteropManager() {
    if (msg.sender != EVM_INTEROP_MANAGER_ADDR) revert EvmToCoreEntrypoint_CallerNotAuthorized();
    _;
  }

  /// @notice Whether `account` has already paid the first send-to-Core
  /// surcharge for the EVM-account path.
  /// Frontends can read this to predict first-call gas for that path.
  function isRegistered(address account) external view returns (bool) {
    return _getEvmToCoreEntrypointStorage().registered[account];
  }

  /// @dev Burn the state-allocation surcharge the first time we see `account`
  /// on the EVM-account send-to-Core path.
  function _ensureRegistered(address account) private {
    EvmToCoreEntrypointStorage storage $ = _getEvmToCoreEntrypointStorage();
    if ($.registered[account]) return;
    $.registered[account] = true;
    _consumeGas(FIRST_CORE_WRITE_GAS);
  }

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                EVM-TO-CORE WRITE FUNCTIONS                 */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  function changePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes calldata pubKey) external nonReentrant returns (uint64 reqId) {
    if (accountIndex <= MAX_L1_ACCOUNT_INDEX || accountIndex > MAX_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (apiKeyIndex > MAX_API_KEY_INDEX) revert EvmToCoreEntrypoint_InvalidApiKeyIndex();
    if (pubKey.length != PUB_KEY_BYTES_SIZE) revert EvmToCoreEntrypoint_InvalidPubKey();

    for (uint256 i; i != PUB_KEY_BYTES_SIZE; i += 8) {
      if (_readU64LEAt(pubKey, i) >= GOLDILOCKS_MODULUS) revert EvmToCoreEntrypoint_InvalidPubKey();
    }

    bytes memory request = TxTypes.writeEvmChangePubKey(accountIndex, apiKeyIndex, pubKey);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
  }

  /// @notice The immutable inputs to the `createOrder` write.
  /// @dev Reverts if `reqId` is not a Create Order write.
  function getOrderMetadata(uint64 reqId) external view returns (IEvmToCoreEntrypoint.Order memory order) {
    return _getOrderMetadata(reqId);
  }

  function _getOrderMetadata(uint64 reqId) private view returns (IEvmToCoreEntrypoint.Order storage order) {
    order = _getEvmToCoreEntrypointStorage().orders[reqId];
    if (order.sender == address(0)) revert EvmToCoreEntrypoint_UnknownOrder();
  }

  function _readU64LEAt(bytes calldata data, uint256 offset) private pure returns (uint64 value) {
    uint256 word;
    assembly {
      word := shr(192, calldataload(add(data.offset, offset)))
    }

    word = ((word & 0xFF00FF00FF00FF00) >> 8) | ((word & 0x00FF00FF00FF00FF) << 8);
    word = ((word & 0xFFFF0000FFFF0000) >> 16) | ((word & 0x0000FFFF0000FFFF) << 16);
    word = (word >> 32) | (word << 32);
    value = uint64(word);
  }

  function createOrder(
    uint48 accountIndex,
    uint16 marketIndex,
    uint8 orderType,
    uint8 timeInForce,
    uint64 orderExpiry,
    uint48 amount,
    uint32 price,
    bool isAsk,
    bool reduceOnly,
    uint32 triggerPrice
  ) external nonReentrant returns (uint64 reqId) {
    if (accountIndex <= MAX_L1_ACCOUNT_INDEX || accountIndex > MAX_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (marketIndex > MAX_PERPS_MARKET_INDEX && (marketIndex < MIN_SPOT_MARKET_INDEX || marketIndex > MAX_SPOT_MARKET_INDEX)) {
      revert EvmToCoreEntrypoint_InvalidMarketIndex();
    }
    if (orderType > TAKE_PROFIT_LIMIT_ORDER || timeInForce > MAX_TIME_IN_FORCE || orderExpiry > MAX_ORDER_EXPIRY || price < MIN_ORDER_PRICE) {
      revert EvmToCoreEntrypoint_InvalidCreateOrderParameters();
    }
    bool isSpotMarket = marketIndex >= MIN_SPOT_MARKET_INDEX;
    if ((amount == 0 && !reduceOnly) || (isSpotMarket && (reduceOnly || orderType >= STOP_LOSS_ORDER))) {
      revert EvmToCoreEntrypoint_InvalidCreateOrderParameters();
    }

    {
      bytes memory request = TxTypes.writeEvmCreateOrder(
        accountIndex,
        marketIndex,
        orderType,
        timeInForce,
        orderExpiry,
        amount,
        price,
        isAsk,
        reduceOnly,
        triggerPrice
      );
      reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
    }

    IEvmToCoreEntrypoint.Order storage order = _getEvmToCoreEntrypointStorage().orders[reqId];
    order.sender = msg.sender;
    order.accountIndex = accountIndex;
    order.marketIndex = marketIndex;
    order.orderType = orderType;
    order.timeInForce = timeInForce;
    order.isAsk = isAsk;
    order.reduceOnly = reduceOnly;
    order.orderExpiry = orderExpiry;
  }

  /// @notice Request cancellation by the Create Order request ID. Core resolves the order and authorizes the caller.
  function cancelOrder(uint64 createReqId) external nonReentrant returns (uint64 reqId) {
    uint48 accountIndex = _getOrderMetadata(createReqId).accountIndex;
    bytes memory request = TxTypes.writeEvmCancelOrder(accountIndex, createReqId);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
  }

  function cancelAllOrders(uint48 accountIndex) external nonReentrant returns (uint64 reqId) {
    if (accountIndex <= MAX_L1_ACCOUNT_INDEX || accountIndex > MAX_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();

    bytes memory request = TxTypes.writeEvmCancelAllOrders(accountIndex);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
  }

  function burnShares(uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount) external nonReentrant returns (uint64 reqId) {
    if (accountIndex <= MAX_L1_ACCOUNT_INDEX || accountIndex > MAX_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (accountIndex == publicPoolIndex) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (publicPoolIndex > MAX_ACCOUNT_INDEX || publicPoolIndex <= MAX_MASTER_ACCOUNT_INDEX) {
      revert EvmToCoreEntrypoint_InvalidAccountIndex();
    }
    if (shareAmount < MIN_POOL_SHARES_TO_MINT_OR_BURN || shareAmount > MAX_POOL_SHARES_TO_MINT_OR_BURN) {
      revert EvmToCoreEntrypoint_InvalidShareAmount();
    }

    bytes memory request = TxTypes.writeEvmBurnShares(accountIndex, publicPoolIndex, shareAmount);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
  }

  function withdrawToL1Address(
    uint48 accountIndex,
    uint32 assetIndex,
    address l1Recipient,
    TxTypes.RouteType routeType,
    uint64 baseAmount
  ) external nonReentrant returns (uint64 reqId) {
    if (accountIndex <= MAX_L1_ACCOUNT_INDEX || accountIndex > MAX_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (assetIndex < MIN_ASSET_INDEX || assetIndex > MAX_ASSET_INDEX) revert EvmToCoreEntrypoint_InvalidAssetIndex();
    if (l1Recipient == address(0)) revert EvmToCoreEntrypoint_InvalidRecipient();
    if (baseAmount == 0 || baseAmount > MAX_WITHDRAWAL_BASE_AMOUNT) revert EvmToCoreEntrypoint_InvalidAmount();

    bytes memory request = TxTypes.writeEvmWithdrawToL1Address(accountIndex, assetIndex, l1Recipient, routeType, baseAmount);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
  }

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*              EVM INTEROP MANAGER-ONLY FUNCTIONS            */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Registers a send-to-Core deposit. Called by EvmInteropManager
  /// after it handles the token transfer.
  function registerSendToCore(
    address sender,
    uint32 assetIndex,
    address to,
    bool isL1Account,
    TxTypes.RouteType routeType,
    uint64 baseAmount
  ) external onlyEvmInteropManager returns (uint64 reqId) {
    if (assetIndex < MIN_ASSET_INDEX || assetIndex > MAX_ASSET_INDEX) revert EvmToCoreEntrypoint_InvalidAssetIndex();
    if (baseAmount == 0 || baseAmount > MAX_DEPOSIT_CAP_TICKS) revert EvmToCoreEntrypoint_InvalidAmount();
    if (isL1Account) _requireExistingL1AccountOnCore(to);
    else _ensureRegistered(to);

    bytes memory request = TxTypes.writeEvmSendToCore(assetIndex, to, isL1Account, routeType, baseAmount);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(sender, request);
  }

  /// @notice Registers a sendToEvm write after EvmInteropManager validates
  /// the asset and recipient.
  function registerSendToEvm(
    address sender,
    uint48 accountIndex,
    uint32 assetIndex,
    address evmRecipient,
    TxTypes.RouteType routeType,
    uint64 baseAmount
  ) external onlyEvmInteropManager returns (uint64 reqId) {
    if (accountIndex <= MAX_L1_ACCOUNT_INDEX || accountIndex > MAX_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (assetIndex < MIN_ASSET_INDEX || assetIndex > MAX_ASSET_INDEX) revert EvmToCoreEntrypoint_InvalidAssetIndex();

    bytes memory request = TxTypes.writeEvmSendToEvm(accountIndex, assetIndex, evmRecipient, routeType, baseAmount);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(sender, request);
  }

  function _undoL1ToL2Alias(address sender) private pure returns (address l1Address) {
    unchecked {
      l1Address = address(uint160(sender) - L1_TO_L2_ALIAS_OFFSET);
    }
  }

  /// @notice Register an L1-authorized send-to-EVM delivered by the EVM priority queue.
  /// @dev The desert STF must verify account ownership, settle the frozen Core
  /// balance, and debit desert spend accounting before deriving delivery. This
  /// call only records the request; it cannot release tokens by itself.
  function sendToEvmFromL1(
    uint48 accountIndex,
    uint48 masterAccountIndex,
    uint32 assetIndex,
    address evmRecipient,
    TxTypes.RouteType routeType,
    uint64 baseAmount
  ) external nonReentrant returns (uint64 reqId) {
    if (_undoL1ToL2Alias(msg.sender) != L1_CORE_MESSAGING) revert EvmToCoreEntrypoint_CallerNotAuthorized();
    if (accountIndex > MAX_ACCOUNT_INDEX || masterAccountIndex > MAX_L1_ACCOUNT_INDEX) revert EvmToCoreEntrypoint_InvalidAccountIndex();
    if (assetIndex < MIN_ASSET_INDEX || assetIndex > MAX_ASSET_INDEX) revert EvmToCoreEntrypoint_InvalidAssetIndex();
    if (evmRecipient == address(0)) revert EvmToCoreEntrypoint_InvalidRecipient();
    if (baseAmount == 0) revert EvmToCoreEntrypoint_InvalidAmount();

    bytes memory request = TxTypes.writeEvmL1SendToEvm({
      accountIndex: accountIndex,
      masterAccountIndex: masterAccountIndex,
      assetIndex: assetIndex,
      evmRecipient: evmRecipient,
      routeType: routeType,
      baseAmount: baseAmount
    });
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(msg.sender, request);
  }

  /// @notice Finalizes an EVM-native token link on Core. Called by
  /// EvmInteropManager during onLinkEvmNativeToken.
  /// @dev No state-growth surcharge is charged here: this path is initiated on
  /// L1, so spam is already bounded by L1 gas costs.
  function finalizeEvmLink(uint32 assetIndex, address evmToken) external onlyEvmInteropManager returns (uint64 reqId) {
    if (assetIndex < MIN_ASSET_INDEX || assetIndex > MAX_ASSET_INDEX) revert EvmToCoreEntrypoint_InvalidAssetIndex();
    if (evmToken == address(0)) revert EvmToCoreEntrypoint_InvalidEvmToken();

    bytes memory request = TxTypes.writeEvmFinalizeEvmLink(assetIndex, evmToken);
    reqId = EVM_TO_CORE_MESSENGER.writeToCore(EVM_INTEROP_MANAGER_ADDR, request);
  }

  /// @dev Spin until at least `amount` gas has been consumed. Used to charge
  /// for state transition work outside the EVM that the EVM gas meter does not see.
  function _consumeGas(uint256 amount) private view {
    uint256 target = gasleft() - amount;
    while (gasleft() > target) {}
  }

  function _requireExistingL1AccountOnCore(address l1Address) private view {
    (bool success, bytes memory data) = address(READ_CORE).staticcall(abi.encodePacked(bytes2(0x0008), l1Address));
    // A missing account is a successful reply with `found == false`; a failed read is an error.
    if (!success) revert EvmToCoreEntrypoint_CoreReadFailed();

    (bool found, ) = abi.decode(data, (bool, bytes));
    if (!found) revert EvmToCoreEntrypoint_L1AccountDoesNotExist();
  }
}
