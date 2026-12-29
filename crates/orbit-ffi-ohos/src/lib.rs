//! HarmonyOS 7+ (`API 26` / `aarch64-unknown-linux-ohos`) Native N-API Bridge (`liborbit_ohos.so`).
//!
//! Uses `ohos-rs` (`napi-ohos` + `ThreadsafeFunction`) on HarmonyOS targets to drive ArkTS `@ObservedV2`
//! state models, while remaining 100% buildable and testable on macOS/Linux host toolchains.

pub mod capi_stage;
pub mod dto;
mod events;
mod facade;
#[cfg(target_env = "ohos")]
mod napi;
#[cfg(feature = "perf-hooks")]
mod replay;
#[cfg(test)]
mod tests_pr5;
#[cfg(test)]
mod tests_pr6;
#[cfg(test)]
mod tests_routing_accounts;

pub use facade::OhosCoreFacade;

#[cfg(test)]
mod tests;
