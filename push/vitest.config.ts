import { defineConfig } from "vitest/config";
import { fileURLToPath } from "node:url";

export default defineConfig({
  resolve: {
    // Workers-only module; tests swap in an in-memory IMAP server (test/fake-sockets.ts).
    alias: { "cloudflare:sockets": fileURLToPath(new URL("./test/fake-sockets.ts", import.meta.url)) },
  },
  test: {
    environment: "node",
    include: ["test/**/*.test.ts"],
  },
});
