//! Backend Tauri do ClearClass AI.
//!
//! Fase 1: a cadeia de audio corre no webview (Web Audio) para o MVP ser
//! testavel de imediato. Os comandos aqui expostos sao os unicos pontos que a
//! UI usa para falar com o sistema; os motores Rust (cpal, VAD, ASR) entram na
//! Fase 2 e substituem a geracao de ruido sem mudar a politica de volume.

use serde::Serialize;

#[derive(Serialize)]
pub struct PlatformInfo {
    pub os: &'static str,
    pub arch: &'static str,
    pub app_version: &'static str,
    /// Teto de volume aplicado pela app (percentagem), espelho de shared/policy.json.
    pub volume_ceiling_percent: u8,
}

#[tauri::command]
fn platform_info() -> PlatformInfo {
    PlatformInfo {
        os: std::env::consts::OS,
        arch: std::env::consts::ARCH,
        app_version: env!("CARGO_PKG_VERSION"),
        volume_ceiling_percent: 40,
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![platform_info])
        .run(tauri::generate_context!())
        .expect("erro ao arrancar o ClearClass");
}
