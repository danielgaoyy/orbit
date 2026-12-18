// Re-export shared `OrbitAppleKit` modules inside the `OrbitMobile` app target during
// Strangler Fig extraction so existing iOS views and stores resolve shared types seamlessly.
@_exported import OrbitAppleCore
@_exported import OrbitAppleDesign
@_exported import OrbitAppleLogic
@_exported import OrbitCoreFFI
