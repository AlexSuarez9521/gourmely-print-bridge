// node ops/feed/verify.mjs <file>   checks <file>.sig with the program's own key
import { readFileSync } from 'node:fs';
import { verify } from './minisign.mjs';
const [file] = process.argv.slice(2);
const { pubkey } = JSON.parse(readFileSync(new URL('../../src-tauri/tauri.conf.json', import.meta.url), 'utf8')).plugins.updater;
verify(readFileSync(file), readFileSync(`${file}.sig`, 'utf8'), pubkey);
console.log(`verified: ${file}`);
