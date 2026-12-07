import { defineConfig } from "vite";
import solid from "vite-plugin-solid";

const adminUrl = process.env.SOKO_ADMIN_URL || "http://127.0.0.1:9001";

export default defineConfig({
  plugins: [solid()],
  server: {
    host: "127.0.0.1",
    port: 5173,
    proxy: {
      "/api": {
        target: adminUrl,
        changeOrigin: false,
      },
    },
  },
  build: {
    outDir: "dist",
    emptyOutDir: true,
    target: "esnext",
  },
});
