// Evita abrir consola no Windows em release.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    clearclass_lib::run()
}
