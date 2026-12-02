/// <reference types="vitest/config" />
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { VitePWA } from 'vite-plugin-pwa';
import { pwaOptions } from './src/pwaOptions';

export default defineConfig({
  plugins: [react(), VitePWA(pwaOptions)],
  server: {
    proxy: {
      // changeOrigin is false on purpose: the API compares the browser's Origin with the
      // request's Host for cookie sessions (docs/browser-sessions.md), and Vite's
      // string shorthand would rewrite Host to the API's address, so every unsafe
      // request would be refused as cross-site. The deployed Caddy keeps the Host header.
      '/api': { target: 'http://localhost:8080', changeOrigin: false },
    },
  },
  test: {
    environment: 'jsdom',
    setupFiles: './src/test/setup.ts',
    // Unit tests import the matchers/vitest primitives explicitly, so no
    // global injection — keeps the production `tsc` build honest without
    // needing vitest globals in tsconfig.
    globals: false,
    css: false,
  },
});
