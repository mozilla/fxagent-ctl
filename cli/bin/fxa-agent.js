#!/usr/bin/env node
import { main } from '../src/main.js';

process.stdout.on('error', (e) => process.exit(e.code === 'EPIPE' ? 0 : 1));
process.exitCode = await main(process.argv.slice(2));
