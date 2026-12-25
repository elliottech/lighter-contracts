// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.4;

/// @notice Typed reads of the Core snapshot pinned by the current EVM block.
interface ICoreReader {
  struct AccountInfo {
    uint8 accountType;
    uint48 accountIndex;
    uint48 masterAccountIndex;
    address l1Address;
    address evmAddress;
    int128 collateralBaseAmount;
  }

  struct MarketInfo {
    uint8 marketType;
    uint32 baseAssetId;
    uint32 quoteAssetId;
    uint32 takerFee;
    uint32 makerFee;
    uint64 minBaseAmount;
    uint64 minQuoteAmount;
    uint32 liquidationFee;
    uint64 indexPrice;
    uint64 markPrice;
    uint32 quoteMultiplier;
    int64 fundingRatePrefixSum;
    uint64 lastFundingRoundTimestamp;
  }

  struct SpotBalance {
    int128 availableBalance;
    int128 lockedBalance;
  }

  struct Position {
    int64 position;
    uint56 entryQuote;
    uint16 initialMarginFraction;
    uint64 totalOrderCount;
    uint64 totalPositionTiedOrderCount;
    uint8 marginMode;
    int128 allocatedMargin;
    int64 lastFundingRatePrefixSum;
  }

  struct EvmOrderStatus {
    uint8 status;
    uint48 filledBaseAmount;
    uint48 amount;
    uint32 price;
    uint32 triggerPrice;
  }

  /// @notice Returns status 0 for unprocessed requests, 1 for success, or 2 for failure, with the write-specific response.
  function getTransactionStatus(uint64 reqId) external view returns (uint8 status, bytes memory data);

  /// @notice Address-based account reads resolve the controlling address's master account.
  function getAccountInfo(address accountAddress, bool isL1Account) external view returns (bool found, AccountInfo memory info);
  function getAssetDecimals(uint32 assetId) external view returns (bool found, uint8 decimals);
  function getL1Token(uint32 assetId) external view returns (bool found, address token);
  function getEvmToken(uint32 assetId) external view returns (bool found, address token);
  function getMarketInfo(uint16 marketId) external view returns (bool found, MarketInfo memory info);
  function getSpotBalance(address accountAddress, bool isL1Account, uint32 assetId) external view returns (bool found, SpotBalance memory balance);
  function getPosition(address accountAddress, bool isL1Account, uint16 marketId) external view returns (bool found, Position memory position);
  function getL1AccountIndex(address l1Address) external view returns (bool found, uint48 accountIndex);
  function getEvmAccountIndex(address evmAddress) external view returns (bool found, uint48 accountIndex);

  /// @notice Only orders created from the EVM have a status.
  /// @param reqId Request ID returned by createOrder.
  /// @return found False if the request is unknown, not yet processed, rejected, or was not a Create Order.
  function getEvmOrderStatus(uint64 reqId) external view returns (bool found, EvmOrderStatus memory order);
  function getAssetPrice(uint32 assetId) external view returns (bool found, uint64 indexPrice);
}
