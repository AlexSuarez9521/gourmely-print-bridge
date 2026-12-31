// Lab only: a stand-in for GourmelyHub on the loopback address of a disposable
// machine. The station connects to it as to the real one (Engine.IO 4, Socket.IO
// 5, namespace /print), and it can send one paper to the station.
// GET /lab/estado answers what the visit asks the platform; POST /lab/papel
// sends the body (base64) to CAJA and answers what the station said. POST
// /lab/abierto with 1 or 0 opens or closes the pretend shop.
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';

let station = null;
let hello = 0;
let version = '';
let open = false;
const waiting = new Map();
const log = text => console.log(`${new Date().toISOString().slice(11, 19)} ${text}`);

function frame(text) {
  const body = Buffer.from(text);
  const head = body.length < 126 ? Buffer.from([0x81, body.length])
    : Buffer.from([0x81, 126, body.length >> 8, body.length & 255]);
  return Buffer.concat([head, body]);
}

function received(socket, text) {
  if (text.startsWith('40/print')) {
    station = socket;
    log('station joined');
    return socket.write(frame('40/print,{"sid":"lab"}'));
  }
  if (!text.startsWith('42/print,')) return;
  const [name, value] = JSON.parse(text.slice('42/print,'.length));
  if (name === 'station-hello') { hello = Date.now(); version = value.bridgeVersion; log(`hello ${version} printers=${value.printers?.length}`); }
  if (name === 'print-result') { log(`result ${value.jobId} ok=${value.ok}`); waiting.get(value.jobId)?.(value); }
}

const server = createServer((request, response) => {
  let body = '';
  request.on('data', part => { body += part; });
  request.on('end', async () => {
    const send = (code, text) => { response.statusCode = code; response.end(text); };
    if (request.url === '/lab/estado') {
      const ago = hello ? Math.round((Date.now() - hello) / 1000) : 'nunca';
      return send(200, `ABIERTOS=${open ? '2 12:open,13:open' : '0 '}\nCAJA=${open ? 'open' : 'closed'} 30 17:20\nPENDIENTES=0\nESTACION_HACE=${station ? ago : 9999}\nHOY_receipt=1 impresos, 0 fallidos, 0 esperando\nMALOS=0\nATASCADOS=0\n${open ? 'ESPERA=20:01:02 kitchen pedido 13, sale antes de las 20:06:02\nCADUCO=19:40:00 kitchen pedido 12 expired\n' : ''}VERSION_ESTACION=${version}\n`);
    }
    if (request.url === '/lab/abierto' && request.method === 'POST') {
      open = body === '1';
      return send(200, String(open));
    }
    if (request.url === '/lab/papel' && request.method === 'POST') {
      if (!station) return send(503, 'no station');
      const jobId = `2af76e37-6db6-44ac-9f1e-${String(Date.now()).slice(-12)}`;
      const answer = new Promise(done => { waiting.set(jobId, done); setTimeout(() => done({ ok: false, error: 'no answer in 60 s' }), 60000); });
      station.write(frame(`42/print,${JSON.stringify(['print-job', { jobId, role: 'receipt', kind: 'test', osPrinterName: 'CAJA', escposBase64: body, copies: 1 }])}`));
      return send(200, JSON.stringify(await answer));
    }
    return send(404, '{"success":false}');
  });
});

server.on('upgrade', (request, socket) => {
  const accept = createHash('sha1').update(`${request.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  socket.write(frame('0{"sid":"lab","upgrades":[],"pingInterval":25000,"pingTimeout":20000,"maxPayload":1000000}'));
  const beat = setInterval(() => socket.write(frame('2')), 25000);
  let rest = Buffer.alloc(0);
  socket.on('data', part => {
    rest = Buffer.concat([rest, part]);
    while (rest.length >= 2) {
      let size = rest[1] & 127;
      let at = 2;
      if (size === 126) { if (rest.length < 4) return; size = rest.readUInt16BE(2); at = 4; }
      if (rest.length < at + 4 + size) return;
      const mask = rest.subarray(at, at + 4);
      const body = Buffer.from(rest.subarray(at + 4, at + 4 + size).map((byte, i) => byte ^ mask[i % 4]));
      const kind = rest[0] & 15;
      rest = rest.subarray(at + 4 + size);
      if (kind === 8) return socket.end();
      if (kind === 1) received(socket, body.toString());
    }
  });
  const gone = () => { clearInterval(beat); if (station === socket) { station = null; log('station left'); } };
  socket.on('close', gone);
  socket.on('error', gone);
});
server.listen(Number(process.argv[2]), '127.0.0.1', () => log('listening'));
