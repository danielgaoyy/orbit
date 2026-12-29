use super::core::OrbitHarmonyCore;
use super::run_mobile_deferred;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn binary_abi_version(&self) -> u32 {
        self.facade.binary_abi_version()
    }

    #[napi]
    pub fn drain_stage_batch_page(&self) -> Option<Uint8Array> {
        self.facade
            .drain_stage_batch_page_owned()
            .map(Uint8Array::from)
    }

    #[napi]
    pub fn compile_diagram_ovdl_binary(
        &self,
        env: Env,
        kind: String,
        source: String,
        is_dark: bool,
    ) -> Result<PromiseRaw<'_, Uint8Array>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade
                .compile_diagram_ovdl_binary(&kind, &source, is_dark)
                .map(Uint8Array::from)
        })
    }

    #[napi]
    pub fn compile_math_ovdl_binary(
        &self,
        latex: String,
        display_block: bool,
        base_font_milli_pt: u32,
        rgba: u32,
    ) -> Result<Uint8Array> {
        self.facade
            .compile_math_ovdl_binary(&latex, display_block, base_font_milli_pt, rgba)
            .map(Uint8Array::from)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn highlight_utf8_binary(
        &self,
        language: String,
        initial_state: u32,
        code: String,
    ) -> Uint8Array {
        Uint8Array::from(
            self.facade
                .highlight_utf8_binary(&language, initial_state, &code),
        )
    }

    #[napi]
    pub fn scan_markdown_binary(&self, markdown: String, is_streaming_tail: bool) -> Uint8Array {
        Uint8Array::from(
            self.facade
                .scan_markdown_binary(&markdown, is_streaming_tail),
        )
    }
}
