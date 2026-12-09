import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

const sharedDir = new URL("../../shared", import.meta.url).pathname;

export default defineConfig({
  plugins: [react()],
  base: "./",
  resolve: { alias: { "@shared": sharedDir } },
  server: { host: "127.0.0.1", port: 5273, strictPort: true },
  build: { outDir: "dist", sourcemap: false },
});
