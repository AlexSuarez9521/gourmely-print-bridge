// Assemble the installer folder. Copies, checksums, nothing else: no signing,
// no network. Usage: node ops/setup/pack.mjs <service.msi> <new folder>
import { createHash } from 'node:crypto';
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));
const root = join(here, '..', '..');
// The order is part of the contract with Assert-Kit in machine.ps1.
export const files = ['aviso.ps1', 'flow.ps1', 'history.ps1', 'machine.ps1', 'service.msi', 'setup.ps1', 'version.txt'];

export function pack(msi, out) {
  mkdirSync(out);
  for (const name of ['aviso.ps1', 'flow.ps1', 'machine.ps1', 'setup.ps1', 'Instalar GourmelyPrint.cmd']) {
    copyFileSync(join(here, name), join(out, name));
  }
  copyFileSync(join(root, 'ops/trial/history.ps1'), join(out, 'history.ps1'));
  copyFileSync(msi, join(out, 'service.msi'));
  writeFileSync(join(out, 'version.txt'), JSON.parse(readFileSync(join(root, 'src-tauri/tauri.conf.json'), 'utf8')).version);
  const sums = files.map(name => createHash('sha256').update(readFileSync(join(out, name))).digest('hex') + '  ' + name);
  writeFileSync(join(out, 'SHA256SUMS'), sums.join('\n') + '\n');
  return sums;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [msi, out] = process.argv.slice(2);
  if (!msi || !out) throw new Error('Usage: node ops/setup/pack.mjs <service.msi> <new folder>');
  console.log(pack(msi, out).join('\n'));
}
