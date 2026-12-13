pub mod composer;
pub mod core;
pub mod fleet_stage;
pub mod git_files_terminal;
pub mod pr5_tools;
pub mod pr6_settings;
pub mod routing_accounts;
pub mod settings_sync;
pub mod state;
pub mod workspace_auto;

use crate::OhosCoreFacade;
use napi_ohos::bindgen_prelude::*;

type RpcJob<T> = Box<dyn FnOnce() -> std::result::Result<T, String> + Send>;
pub struct MobileRpcTask<T>(Option<RpcJob<T>>);
fn run_mobile_job<T: Send + TypeName + ToNapiValue + 'static>(
    facade: &OhosCoreFacade,
    job: impl FnOnce(OhosCoreFacade) -> std::result::Result<T, String> + Send + 'static,
) -> AsyncTask<MobileRpcTask<T>> {
    let facade = facade.clone();
    AsyncTask::new(MobileRpcTask(Some(Box::new(move || job(facade)))))
}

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

impl<T: Send + TypeName + ToNapiValue + 'static> Task for MobileRpcTask<T> {
    type Output = T;
    type JsValue = T;
    fn compute(&mut self) -> Result<T> {
        let job = self
            .0
            .take()
            .ok_or_else(|| Error::from_reason("mobile RPC already completed"))?;
        job().map_err(Error::from_reason)
    }
    fn resolve(&mut self, _env: Env, output: T) -> Result<T> {
        Ok(output)
    }
}
