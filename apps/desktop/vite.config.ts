import path from "node:path";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

const host = process.env.TAURI_DEV_HOST;

export default defineConfig({
  base: process.env.ORBIT_DESKTOP_BASE || "/",
  plugins: [react(), tailwindcss()],
  resolve: {
    alias: {
      "@": path.resolve(__dirname, "./src"),
    },
  },
  clearScreen: false,
  build: {
    rollupOptions: {
      output: {
        manualChunks(id) {
          if (id.includes("@xterm/")) return "xterm";
          if (id.includes("@codemirror/") || id.includes("@lezer/")) return "codemirror";
          if (
            id.includes("@base-ui/") ||
            id.includes("lucide-react") ||
            id.includes("tailwind-merge") ||
            id.includes("class-variance-authority") ||
            id.includes("node_modules/clsx") ||
            id.includes("@tanstack/")
          ) {
            return "ui-vendor";
          }
          if (id.includes("node_modules/react")) return "react-vendor";
        },
      },
    },
  },
  server: {
    port: 5173,
    strictPort: true,
    host: host || false,
    hmr: host
      ? {
          protocol: "ws",
          host,
          port: 5174,
        }
      : undefined,
    watch: {
      ignored: ["**/src-tauri/**"],
    },
  },
});
