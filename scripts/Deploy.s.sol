// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Script, console2 as console} from 'forge-std/Script.sol';
import {TransparentUpgradeableProxy} from 'src/dependencies/openzeppelin/TransparentUpgradeableProxy.sol';
import {IAccessManager} from 'src/dependencies/openzeppelin/IAccessManager.sol';

import {AccessManagerEnumerable} from 'src/access/AccessManagerEnumerable.sol';

// Hub.sol is NOT imported directly — it has a compilation_restriction (via_ir=true,
// runs=22_300) that conflicts with SpokeInstance.sol's restriction (runs=750).
// We deploy it at runtime via vm.getCode to avoid the incompatible-settings error.
import {IHub} from 'src/hub/interfaces/IHub.sol';
import {HubConfigurator} from 'src/hub/HubConfigurator.sol';
import {AssetInterestRateStrategy} from 'src/hub/AssetInterestRateStrategy.sol';
import {IAssetInterestRateStrategy} from 'src/hub/interfaces/IAssetInterestRateStrategy.sol';

import {AaveOracle} from 'src/spoke/AaveOracle.sol';
// SpokeInstance.sol is NOT imported directly for the same reason — see Hub.sol note above.
import {TreasurySpokeInstance} from 'src/spoke/instances/TreasurySpokeInstance.sol';
import {ISpoke} from 'src/spoke/interfaces/ISpoke.sol';
import {SpokeConfigurator} from 'src/spoke/SpokeConfigurator.sol';

import {GiverPositionManager} from 'src/position-manager/GiverPositionManager.sol';
import {TakerPositionManager} from 'src/position-manager/TakerPositionManager.sol';
import {ConfigPositionManager} from 'src/position-manager/ConfigPositionManager.sol';
import {SignatureGateway} from 'src/position-manager/SignatureGateway.sol';
import {NativeTokenGateway} from 'src/position-manager/NativeTokenGateway.sol';

import {Roles} from 'src/libraries/types/Roles.sol';
import {WadRayMath} from 'src/libraries/math/WadRayMath.sol';
import {PercentageMath} from 'src/libraries/math/PercentageMath.sol';

/// @notice Full testnet deployment script for Aave v4.
///
/// Required environment variables (see .env.example):
///   DEPLOYER_PRIVATE_KEY   - private key of the deploying account
///   TREASURY_OWNER         - address that will own the TreasurySpoke
///   UNDERLYING_ADDRESS     - ERC-20 token to list as the first asset (e.g. WETH / testnet USDC)
///   PRICE_FEED_ADDRESS     - Chainlink-compatible price feed for the underlying
///                            (deploy scripts/MockPriceFeed.s.sol first if none is available)
///   WRAPPED_NATIVE_ADDRESS - WETH9 / wrapped native token (needed for NativeTokenGateway)
///
/// Optional – defaults used when not set:
///   MAX_USER_RESERVES_LIMIT  (default: 128)
///   ORACLE_DECIMALS          (default: 8)
///
/// Run with:
///   forge script scripts/Deploy.s.sol \
///     --rpc-url $RPC_URL \
///     --broadcast \
///     --verify \
///     -vvvv
contract Deploy is Script {
  // ── tuneable defaults ────────────────────────────────────────────────────
  uint16 private constant DEFAULT_MAX_USER_RESERVES = 128;
  uint8  private constant DEFAULT_ORACLE_DECIMALS   = 8;

  // Interest-rate defaults (all in BPS):
  //   optimalUsageRatio      80 %
  //   baseDrawnRate           0 % (no floor rate)
  //   rateGrowthBeforeOptimal 4 %  (slope before optimal)
  //   rateGrowthAfterOptimal 75 %  (steep slope after optimal)
  uint16 private constant IR_OPTIMAL_USAGE_RATIO       = 80_00;
  uint32 private constant IR_BASE_DRAWN_RATE           =  0;
  uint32 private constant IR_RATE_GROWTH_BEFORE_OPT    =  4_00;
  uint32 private constant IR_RATE_GROWTH_AFTER_OPT     = 75_00;

  // Reserve risk / liquidation defaults
  uint24  private constant COLLATERAL_RISK_BPS          = 100_00; // 100 % — no extra hub-level risk haircut
  uint16  private constant COLLATERAL_FACTOR_BPS        = 80_00;  // 80 % LTV
  uint32  private constant MAX_LIQUIDATION_BONUS_BPS    = 105_00; // 5 % bonus
  uint16  private constant LIQUIDATION_FEE_BPS          =  0;
  uint128 private constant TARGET_HEALTH_FACTOR         = 1.05e18;
  // uint64  private constant HEALTH_FACTOR_FOR_MAX_BONUS  = 1.00e18;
  uint64  private constant HEALTH_FACTOR_FOR_MAX_BONUS  = 0.95e18;
  uint16  private constant LIQUIDATION_BONUS_FACTOR_BPS = 100_00; // 100 % of maxBonus

  // Hub spoke caps: uint40 max == "no cap"
  uint40  private constant SPOKE_ADD_CAP               = type(uint40).max;
  uint40  private constant SPOKE_DRAW_CAP              = type(uint40).max;
  uint24  private constant SPOKE_RISK_PREMIUM_THRESHOLD = type(uint24).max;

  // ── deployment result ────────────────────────────────────────────────────
  struct Deployment {
    // Access
    AccessManagerEnumerable accessManager;
    // Hub layer
    IHub                    hub;
    AssetInterestRateStrategy irStrategy;
    HubConfigurator         hubConfigurator;
    // Spoke layer
    AaveOracle              oracle;
    address                 spokeImpl;
    ISpoke                  spoke;
    SpokeConfigurator       spokeConfigurator;
    address                 treasurySpokeImpl;
    address                 treasurySpoke;
    // Position managers
    GiverPositionManager    giverPM;
    TakerPositionManager    takerPM;
    ConfigPositionManager   configPM;
    SignatureGateway        signatureGateway;
    NativeTokenGateway      nativeGateway;
    // Listed asset info
    uint256                 assetId;
    uint256                 reserveId;
  }

  function run() external {
    // ── load env ─────────────────────────────────────────────────────────
    uint256 deployerKey     = vm.envUint('DEPLOYER_PRIVATE_KEY');
    address deployer        = vm.addr(deployerKey);
    // Falls back to the deployer address — fine for testnet, use a multisig/timelock on mainnet.
    address treasuryOwner   = vm.envOr('TREASURY_OWNER', deployer);
    address underlying      = vm.envAddress('UNDERLYING_ADDRESS');
    address priceFeed       = vm.envAddress('PRICE_FEED_ADDRESS');
    address wrappedNative   = vm.envAddress('WRAPPED_NATIVE_ADDRESS');

    uint16 maxUserReserves  = uint16(vm.envOr('MAX_USER_RESERVES_LIMIT', uint256(DEFAULT_MAX_USER_RESERVES)));
    uint8  oracleDecimals   = uint8(vm.envOr('ORACLE_DECIMALS', uint256(DEFAULT_ORACLE_DECIMALS)));

    console.log('Deployer          :', deployer);
    console.log('Treasury owner    :', treasuryOwner);
    console.log('Underlying token  :', underlying);
    console.log('Price feed        :', priceFeed);
    console.log('Wrapped native    :', wrappedNative);

    vm.startBroadcast(deployerKey);

    Deployment memory deployment;

    // // ─────────────────────────────────────────────────────────────────────
    // // 1.  ACCESS CONTROL
    // // ─────────────────────────────────────────────────────────────────────
    deployment.accessManager = new AccessManagerEnumerable(deployer);
    console.log('AccessManager     :', address(deployment.accessManager));

    // // ─────────────────────────────────────────────────────────────────────
    // // 2.  HUB
    // // ─────────────────────────────────────────────────────────────────────
    deployment.hub = IHub(_deployCode('Hub.sol:Hub', abi.encode(address(deployment.accessManager))));
    console.log('Hub               :', address(deployment.hub));

    deployment.irStrategy = new AssetInterestRateStrategy(address(deployment.hub));
    console.log('IRStrategy        :', address(deployment.irStrategy));

    deployment.hubConfigurator = new HubConfigurator(address(deployment.accessManager));
    console.log('HubConfigurator   :', address(deployment.hubConfigurator));

    // // ─────────────────────────────────────────────────────────────────────
    // // 3.  ORACLE  (spoke-specific; spoke address set after proxy deploy)
    // // ─────────────────────────────────────────────────────────────────────
    deployment.oracle = new AaveOracle(oracleDecimals);
    console.log('AaveOracle        :', address(deployment.oracle));

    // // ─────────────────────────────────────────────────────────────────────
    // // 4.  SPOKE  (upgradeable proxy pattern)
    // // ─────────────────────────────────────────────────────────────────────
    // // 4a+4b. Deploy LiquidationLogic then link it into SpokeInstance at runtime.
    // //   - LiquidationLogic has `external` functions so it needs to be deployed
    // //     separately and linked (vm.getCode fails for unlinked artifacts).
    // //   - Scoped block keeps `liquidationLogicAddr` off the outer stack frame
    // //     to avoid "Stack too deep" in the large run() function.
    // //   - Placeholder = keccak256("src/spoke/libraries/LiquidationLogic.sol:LiquidationLogic")[0:17]
    {
      address liquidationLogicAddr = _deployCode('LiquidationLogic.sol:LiquidationLogic', '');
      console.log('LiquidationLogic  :', liquidationLogicAddr);
      deployment.spokeImpl = _deployLinked(
        'SpokeInstance.sol/SpokeInstance',
        abi.encode(address(deployment.oracle), maxUserReserves),
        '__$a48140799943db40fec4e369e92a011fa5$__',
        liquidationLogicAddr
      );
    }
    console.log('SpokeImpl         :', deployment.spokeImpl);

    // // 4c. Deploy proxy — deployer is proxy-admin owner, initialize with AccessManager
    bytes memory spokeInitData = abi.encodeWithSignature('initialize(address)', address(deployment.accessManager));
    address spokeProxy = address(
      new TransparentUpgradeableProxy(deployment.spokeImpl, deployer, spokeInitData)
    );
    deployment.spoke = ISpoke(spokeProxy);
    console.log('Spoke (proxy)     :', address(deployment.spoke));

    // 4d. Bind oracle to its spoke (one-time, immutable after this call)
    deployment.oracle.setSpoke(spokeProxy);

    deployment.spokeConfigurator = new SpokeConfigurator(address(deployment.accessManager));
    console.log('SpokeConfigurator :', address(deployment.spokeConfigurator));

    // // ─────────────────────────────────────────────────────────────────────
    // // 5.  TREASURY SPOKE  (upgradeable proxy pattern)
    // // ─────────────────────────────────────────────────────────────────────
    deployment.treasurySpokeImpl = address(new TreasurySpokeInstance());
    console.log('TreasurySpokeImpl :', deployment.treasurySpokeImpl);

    bytes memory tsInitData = abi.encodeCall(
      TreasurySpokeInstance.initialize,
      (treasuryOwner)
    );
    deployment.treasurySpoke = address(
      new TransparentUpgradeableProxy(deployment.treasurySpokeImpl, deployer, tsInitData)
    );
    console.log('TreasurySpoke     :', deployment.treasurySpoke);

    // // ─────────────────────────────────────────────────────────────────────
    // // 6.  POSITION MANAGERS
    // // ─────────────────────────────────────────────────────────────────────
    deployment.giverPM        = new GiverPositionManager(deployer);
    deployment.takerPM        = new TakerPositionManager(deployer);
    deployment.configPM       = new ConfigPositionManager(deployer);
    deployment.signatureGateway = new SignatureGateway(deployer);
    deployment.nativeGateway  = new NativeTokenGateway(wrappedNative, deployer);

    console.log('GiverPM           :', address(deployment.giverPM));
    console.log('TakerPM           :', address(deployment.takerPM));
    console.log('ConfigPM          :', address(deployment.configPM));
    console.log('SignatureGateway  :', address(deployment.signatureGateway));
    console.log('NativeGateway     :', address(deployment.nativeGateway));

    // // ─────────────────────────────────────────────────────────────────────
    // // 7.  ACCESS-CONTROL WIRING
    // // ─────────────────────────────────────────────────────────────────────
    _wireRoles(deployment, deployer); // TODO: TEST FORGE SCRIPT WITH THIS

    // // ─────────────────────────────────────────────────────────────────────
    // // 8.  LIST FIRST ASSET ON HUB
    // // ─────────────────────────────────────────────────────────────────────
    deployment.assetId = _addAsset(deployment, underlying);
    console.log('Asset ID          :', deployment.assetId);

    // // ─────────────────────────────────────────────────────────────────────
    // // 9.  ADD SPOKE TO HUB (for the listed asset)
    // // ─────────────────────────────────────────────────────────────────────
    _addSpokeToHub(deployment);

    // // ─────────────────────────────────────────────────────────────────────
    // // 10. ADD RESERVE TO SPOKE
    // // ─────────────────────────────────────────────────────────────────────
    deployment.reserveId = _addReserve(deployment, underlying, priceFeed);
    console.log('Reserve ID        :', deployment.reserveId);

    // // ─────────────────────────────────────────────────────────────────────
    // // 11. REGISTER POSITION MANAGERS ON THE SPOKE
    // // ─────────────────────────────────────────────────────────────────────
    _registerPositionManagers(deployment);

    vm.stopBroadcast();

    _printSummary(deployment);
  }

  // ── internal helpers ─────────────────────────────────────────────────────

  /// @dev Grants roles and maps them to contract function selectors.
  function _wireRoles(Deployment memory d, address deployer) internal {
    IAccessManager manager = IAccessManager(address(d.accessManager));

    // Grant roles to deployer (zero execution delay)
    manager.grantRole(Roles.HUB_ADMIN_ROLE,              deployer, 0);
    manager.grantRole(Roles.SPOKE_ADMIN_ROLE,            deployer, 0);
    manager.grantRole(Roles.USER_POSITION_UPDATER_ROLE,  deployer, 0);
    manager.grantRole(Roles.HUB_CONFIGURATOR_ROLE,       deployer, 0);
    manager.grantRole(Roles.SPOKE_CONFIGURATOR_ROLE,     deployer, 0);
    manager.grantRole(Roles.DEFICIT_ELIMINATOR_ROLE,     deployer, 0);

    // Also grant HUB_ADMIN_ROLE to the HubConfigurator so it can call Hub functions
    manager.grantRole(Roles.HUB_ADMIN_ROLE,   address(d.hubConfigurator),   0);
    // Also grant SPOKE_ADMIN_ROLE to the SpokeConfigurator so it can call Spoke functions
    manager.grantRole(Roles.SPOKE_ADMIN_ROLE, address(d.spokeConfigurator), 0);

    // ── Hub function → role mappings ──────────────────────────────────────
    {
      bytes4[] memory sel = new bytes4[](6);
      sel[0] = IHub.addAsset.selector;
      sel[1] = IHub.updateAssetConfig.selector;
      sel[2] = IHub.addSpoke.selector;
      sel[3] = IHub.updateSpokeConfig.selector;
      sel[4] = IHub.setInterestRateData.selector;
      sel[5] = IHub.mintFeeShares.selector;
      manager.setTargetFunctionRole(address(d.hub), sel, Roles.HUB_ADMIN_ROLE);
    }
    {
      bytes4[] memory sel = new bytes4[](1);
      sel[0] = IHub.eliminateDeficit.selector;
      manager.setTargetFunctionRole(address(d.hub), sel, Roles.DEFICIT_ELIMINATOR_ROLE);
    }

    // ── Spoke function → role mappings ────────────────────────────────────
    {
      bytes4[] memory sel = new bytes4[](7);
      sel[0] = ISpoke.updateLiquidationConfig.selector;
      sel[1] = ISpoke.addReserve.selector;
      sel[2] = ISpoke.updateReserveConfig.selector;
      sel[3] = ISpoke.updateDynamicReserveConfig.selector;
      sel[4] = ISpoke.addDynamicReserveConfig.selector;
      sel[5] = ISpoke.updatePositionManager.selector;
      sel[6] = ISpoke.updateReservePriceSource.selector;
      manager.setTargetFunctionRole(address(d.spoke), sel, Roles.SPOKE_ADMIN_ROLE);
    }
    {
      bytes4[] memory sel = new bytes4[](2);
      sel[0] = ISpoke.updateUserDynamicConfig.selector;
      sel[1] = ISpoke.updateUserRiskPremium.selector;
      manager.setTargetFunctionRole(address(d.spoke), sel, Roles.USER_POSITION_UPDATER_ROLE);
    }

    // ── HubConfigurator function → role mappings ──────────────────────────
    {
      bytes4[] memory sel = new bytes4[](2);
      sel[0] = HubConfigurator.addAsset.selector;
      sel[1] = HubConfigurator.addAssetWithDecimals.selector;
      manager.setTargetFunctionRole(address(d.hubConfigurator), sel, Roles.HUB_CONFIGURATOR_ROLE);
    }

    // ── SpokeConfigurator function → role mappings ────────────────────────
    {
      bytes4[] memory sel = new bytes4[](2);
      sel[0] = SpokeConfigurator.addReserve.selector;
      sel[1] = SpokeConfigurator.updateReservePriceSource.selector;
      manager.setTargetFunctionRole(address(d.spokeConfigurator), sel, Roles.SPOKE_CONFIGURATOR_ROLE);
    }
  }

  /// @dev Encodes IR data and adds the underlying as an asset on the Hub.
  function _addAsset(Deployment memory deployment, address underlying) internal returns (uint256 assetId) {
    IAssetInterestRateStrategy.InterestRateData memory irData = IAssetInterestRateStrategy
      .InterestRateData({
        optimalUsageRatio:       IR_OPTIMAL_USAGE_RATIO,
        baseDrawnRate:           IR_BASE_DRAWN_RATE,
        rateGrowthBeforeOptimal: IR_RATE_GROWTH_BEFORE_OPT,
        rateGrowthAfterOptimal:  IR_RATE_GROWTH_AFTER_OPT
      });

    assetId = deployment.hub.addAsset(
      underlying,
      _decimalsOf(underlying),
      deployment.treasurySpoke,          // fee receiver
      address(deployment.irStrategy),
      abi.encode(irData)
    );

  }

  /// @dev Adds the Spoke to the Hub for the listed asset with no caps.
  function _addSpokeToHub(Deployment memory d) internal {
    IHub.SpokeConfig memory cfg = IHub.SpokeConfig({
      addCap:               SPOKE_ADD_CAP,
      drawCap:              SPOKE_DRAW_CAP,
      riskPremiumThreshold: SPOKE_RISK_PREMIUM_THRESHOLD,
      active:               true,
      halted:               false
    });
    d.hub.addSpoke(d.assetId, address(d.spoke), cfg);

    // Also register TreasurySpoke so it can receive fee shares
    IHub.SpokeConfig memory tsCfg = IHub.SpokeConfig({
      addCap:               SPOKE_ADD_CAP,
      drawCap:              0,                // treasury only receives, never draws
      riskPremiumThreshold: SPOKE_RISK_PREMIUM_THRESHOLD,
      active:               true,
      halted:               false
    });
    d.hub.updateSpokeConfig(d.assetId, d.treasurySpoke, tsCfg);
  }

  /// @dev Adds the reserve to the Spoke and sets its price feed.
  function _addReserve(
    Deployment memory d,
    address underlying,
    address priceFeed
  ) internal returns (uint256 reserveId) {
    ISpoke.ReserveConfig memory rCfg = ISpoke.ReserveConfig({
      collateralRisk:        COLLATERAL_RISK_BPS,
      paused:                false,
      frozen:                false,
      borrowable:            true,
      receiveSharesEnabled:  true
    });

    ISpoke.DynamicReserveConfig memory dynCfg = ISpoke.DynamicReserveConfig({
      collateralFactor:      COLLATERAL_FACTOR_BPS,
      maxLiquidationBonus:   MAX_LIQUIDATION_BONUS_BPS,
      liquidationFee:        LIQUIDATION_FEE_BPS
    });

    // addReserve internally calls oracle.setReserveSource(reserveId, priceFeed)
    reserveId = d.spoke.addReserve(
      address(d.hub),
      d.assetId,
      priceFeed,
      rCfg,
      dynCfg
    );

    // Set liquidation config
    d.spoke.updateLiquidationConfig(
      ISpoke.LiquidationConfig({
        targetHealthFactor:       TARGET_HEALTH_FACTOR,
        healthFactorForMaxBonus:  HEALTH_FACTOR_FOR_MAX_BONUS,
        liquidationBonusFactor:   LIQUIDATION_BONUS_FACTOR_BPS
      })
    );
  }

  /// @dev Registers the Spoke on each position manager and activates them on the Spoke.
  function _registerPositionManagers(Deployment memory d) internal {
    address[4] memory managers = [
      address(d.giverPM),
      address(d.takerPM),
      address(d.configPM),
      address(d.signatureGateway)
    ];

    for (uint256 i = 0; i < managers.length; i++) {
      // Register the Spoke so the manager accepts calls for it
      // (registerSpoke is owner-gated; deployer is owner)
      // We call each PM's registerSpoke directly since deployer is the owner
      _registerSpokeOnPM(managers[i], address(d.spoke));

      // Activate the position manager on the Spoke (SPOKE_ADMIN_ROLE)
      d.spoke.updatePositionManager(managers[i], true);
    }

    // NativeTokenGateway needs special treatment since it can only
    // handle the wrapped-native reserve; register spoke if gateway was deployed
    _registerSpokeOnPM(address(d.nativeGateway), address(d.spoke));
    d.spoke.updatePositionManager(address(d.nativeGateway), true);
  }

  /// @dev Deploys a contract whose source is subject to a `compilation_restriction` by loading
  ///      its artifact at runtime instead of importing it directly.
  function _deployCode(string memory artifact, bytes memory constructorArgs)
    internal
    returns (address deployed)
  {
    bytes memory bytecode = abi.encodePacked(vm.getCode(artifact), constructorArgs);
    assembly {
      deployed := create(0, add(bytecode, 0x20), mload(bytecode))
    }
    require(deployed != address(0), string.concat(artifact, ': deploy failed'));
  }

  /// @dev Deploys an artifact that has unresolved external-library placeholders.
  ///      Reads the raw (unlinked) bytecode from the artifact file, substitutes every
  ///      occurrence of `libPlaceholder` with the deployed library address, then deploys.
  ///
  /// @param artifactRelPath  Path under `out/` without the `.json` suffix,
  ///                         e.g. `"SpokeInstance.sol/SpokeInstance"`.
  /// @param constructorArgs  ABI-encoded constructor arguments.
  /// @param libPlaceholder   The 40-character placeholder embedded in the bytecode hex,
  ///                         e.g. `"__$a48140799943db40fec4e369e92a011fa5$__"`.
  /// @param libAddr          Address of the already-deployed library.
  function _deployLinked(
    string memory artifactRelPath,
    bytes memory constructorArgs,
    string memory libPlaceholder,
    address libAddr
  ) internal returns (address deployed) {
    string memory json     = vm.readFile(string.concat('out/', artifactRelPath, '.json'));
    string memory hexCode  = vm.parseJsonString(json, '.bytecode.object');
    hexCode = vm.replace(hexCode, libPlaceholder, _addrToHex(libAddr));
    bytes memory bytecode  = abi.encodePacked(vm.parseBytes(hexCode), constructorArgs);
    assembly {
      deployed := create(0, add(bytecode, 0x20), mload(bytecode))
    }
    require(deployed != address(0), string.concat(artifactRelPath, ': deploy failed'));
  }

  /// @dev Formats an address as a lowercase 40-character hex string (no "0x" prefix),
  ///      suitable for substituting a solc library placeholder in bytecode hex.
  function _addrToHex(address addr) internal pure returns (string memory) {
    bytes memory chars  = '0123456789abcdef';
    bytes memory result = new bytes(40);
    for (uint256 i = 0; i < 20; i++) {
      uint8 b = uint8(uint160(addr) >> (152 - i * 8));
      result[i * 2]     = chars[b >> 4];
      result[i * 2 + 1] = chars[b & 0x0f];
    }
    return string(result);
  }

  /// @dev Calls `registerSpoke(spoke, true)` via low-level call (avoids importing each PM interface).
  function _registerSpokeOnPM(address pm, address spoke) internal {
    (bool ok, ) = pm.call(
      abi.encodeWithSignature('registerSpoke(address,bool)', spoke, true)
    );
    require(ok, 'registerSpoke failed');
  }

  /// @dev Reads decimals() off an ERC-20 token at runtime.
  function _decimalsOf(address token) internal view returns (uint8) {
    (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature('decimals()'));
    require(ok && data.length >= 32, 'decimals() call failed');
    return abi.decode(data, (uint8));
  }

  function _printSummary(Deployment memory d) internal pure {
    console.log('\n========= DEPLOYMENT SUMMARY =========');
    console.log('AccessManager    :', address(d.accessManager));
    console.log('Hub              :', address(d.hub));
    console.log('IRStrategy       :', address(d.irStrategy));
    console.log('HubConfigurator  :', address(d.hubConfigurator));
    console.log('AaveOracle       :', address(d.oracle));
    console.log('SpokeImpl        :', d.spokeImpl);
    console.log('Spoke (proxy)    :', address(d.spoke));
    console.log('SpokeConfigurator:', address(d.spokeConfigurator));
    console.log('TreasurySpokeImpl:', d.treasurySpokeImpl);
    console.log('TreasurySpoke    :', d.treasurySpoke);
    console.log('GiverPM          :', address(d.giverPM));
    console.log('TakerPM          :', address(d.takerPM));
    console.log('ConfigPM         :', address(d.configPM));
    console.log('SignatureGateway :', address(d.signatureGateway));
    console.log('NativeGateway    :', address(d.nativeGateway));
    console.log('------');
    console.log('Asset ID         :', d.assetId);
    console.log('Reserve ID       :', d.reserveId);
    console.log('======================================\n');
  }
}
