import { defineConfig } from 'vitest/config';

// Devnet tests share accounts and chain state, so test files run one after another.
export default defineConfig({ test: { fileParallelism: false, testTimeout: 60_000 } });
