pub mod binary_stage;
pub mod command_kernel;
pub mod composer;
pub mod core;
pub mod fleet_stage;
pub mod git_files_terminal;
pub mod links_composer;
pub mod pr5_tools;
pub mod pr6_settings;
pub mod routing_accounts;
pub mod safety;
pub mod settings_sync;
pub mod stage_helpers;
pub mod state;
pub mod workbench_math;
pub mod workspace_auto;

use crate::OhosCoreFacade;
use napi_ohos::bindgen_prelude::*;

/// Runs a blocking or async mobile RPC on `OrbitAppCore`'s pooled 2 MiB-stack Tokio blocking
/// executor and resolves a native JS `Promise` via `JsDeferred`, consuming **zero** libuv
/// worker threads (avoiding 4-thread pool starvation under slow network RPCs) and spawning
/// **zero** per-RPC OS threads.
fn run_mobile_deferred<'a, T: Send + ToNapiValue + 'static>(
    env: Env,
    facade: &OhosCoreFacade,
    job: impl FnOnce(OhosCoreFacade) -> std::result::Result<T, String> + Send + 'static,
) -> Result<PromiseRaw<'a, T>> {
    let (deferred, promise) = env.create_deferred::<T, _>()?;
    let raw_promise = promise.raw();
    facade.spawn_mobile_job(move |facade| match job(facade) {
        Ok(value) => deferred.resolve(move |_env| Ok(value)),
        Err(err) => deferred.reject(Error::from_reason(err)),
    });
    Ok(PromiseRaw::new(env.raw(), raw_promise))
}
