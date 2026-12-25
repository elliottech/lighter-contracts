// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.25;

import {READ_CORE} from "./Constants.sol";
import {ICoreReader} from "./interfaces/ICoreReader.sol";

/// @notice Encodes READ_CORE queries and decodes their results into Solidity types.
/// @dev Reads use the Core snapshot pinned by the current EVM block and do not reflect pending Core writes.
/// Entity reads return found = false with zero-valued fields when the entity is absent. Failed reads revert.
contract CoreReader is ICoreReader {
  error CoreReader_CoreReadFailed();

  function getTransactionStatus(uint64 reqId) external view returns (uint8 status, bytes memory data) {
    // READ_CORE 0x0000: transaction status.
    return abi.decode(_read(abi.encodePacked(bytes2(0x0000), reqId)), (uint8, bytes));
  }

  function getAccountInfo(address accountAddress, bool isL1Account) external view returns (bool found, AccountInfo memory info) {
    bytes memory data;
    // READ_CORE 0x0001: account info.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0001), accountAddress, isL1Account));

    if (found) info = abi.decode(data, (AccountInfo));
  }

  function getAssetDecimals(uint32 assetId) external view returns (bool found, uint8 decimals) {
    bytes memory data;
    // READ_CORE 0x0002: asset decimals.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0002), assetId));

    if (found) decimals = abi.decode(data, (uint8));
  }

  function getL1Token(uint32 assetId) external view returns (bool found, address token) {
    bytes memory data;
    // READ_CORE 0x0003: L1 token address.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0003), assetId));

    if (found) token = abi.decode(data, (address));
  }

  function getEvmToken(uint32 assetId) external view returns (bool found, address token) {
    bytes memory data;
    // READ_CORE 0x0004: EVM token address.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0004), assetId));

    if (found) token = abi.decode(data, (address));
  }

  function getMarketInfo(uint16 marketId) external view returns (bool found, MarketInfo memory info) {
    bytes memory data;
    // READ_CORE 0x0005: market info.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0005), marketId));

    if (found) info = abi.decode(data, (MarketInfo));
  }

  function getSpotBalance(address accountAddress, bool isL1Account, uint32 assetId) external view returns (bool found, SpotBalance memory balance) {
    bytes memory data;
    // READ_CORE 0x0006: spot balance.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0006), accountAddress, isL1Account, assetId));

    if (found) balance = abi.decode(data, (SpotBalance));
  }

  function getPosition(address accountAddress, bool isL1Account, uint16 marketId) external view returns (bool found, Position memory position) {
    bytes memory data;
    // READ_CORE 0x0007: position.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0007), accountAddress, isL1Account, marketId));

    if (found) position = abi.decode(data, (Position));
  }

  function getL1AccountIndex(address l1Address) external view returns (bool found, uint48 accountIndex) {
    bytes memory data;
    // READ_CORE 0x0008: L1 account index.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0008), l1Address));

    if (found) accountIndex = abi.decode(data, (uint48));
  }

  function getEvmAccountIndex(address evmAddress) external view returns (bool found, uint48 accountIndex) {
    bytes memory data;
    // READ_CORE 0x0009: EVM account index.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x0009), evmAddress));

    if (found) accountIndex = abi.decode(data, (uint48));
  }

  function getEvmOrderStatus(uint64 reqId) external view returns (bool found, EvmOrderStatus memory order) {
    bytes memory data;
    // READ_CORE 0x000a: EVM order status.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x000a), reqId));

    if (found) order = abi.decode(data, (EvmOrderStatus));
  }

  function getAssetPrice(uint32 assetId) external view returns (bool found, uint64 indexPrice) {
    bytes memory data;
    // READ_CORE 0x000b: asset index price.
    (found, data) = _readEntity(abi.encodePacked(bytes2(0x000b), assetId));

    if (found) indexPrice = abi.decode(data, (uint64));
  }

  function _readEntity(bytes memory query) private view returns (bool found, bytes memory data) {
    return abi.decode(_read(query), (bool, bytes));
  }

  function _read(bytes memory query) private view returns (bytes memory result) {
    bool success;
    (success, result) = READ_CORE.staticcall(query);

    if (!success) revert CoreReader_CoreReadFailed();
  }
}
