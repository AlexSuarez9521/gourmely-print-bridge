// Lab only: a stand-in for GourmelyHub on the loopback address of a disposable
// machine. It accepts one invented code and never opens a print connection.
import { createServer } from 'node:http';
const [port] = process.argv.slice(2).map(Number);
let used = false;
createServer((request, response) => {
  let body = '';
  request.on('data', part => { body += part; });
  request.on('end', () => {
    const send = value => { response.setHeader('content-type', 'application/json'); response.end(JSON.stringify(value)); };
    if (request.method === 'POST' && request.url === '/v1/print-relay/pair') {
      const good = !used && JSON.parse(body).code === 'FJTX-35AH';
      used ||= good;
      return send(good
        ? { success: true, data: { stationToken: 'lab-token-' + 'x'.repeat(24), stationId: '2af76e37-6db6-44ac-9f1e-08a098ac9cf5', tenantId: '2af76e37-6db6-44ac-9f1e-08a098ac9cf6', branchId: '2af76e37-6db6-44ac-9f1e-08a098ac9cf7', label: 'Caja de prueba', roles: [] } }
        : { success: false, error: { code: 'NOT_FOUND', message: 'Este código ya se usó o no existe.' } });
    }
    response.statusCode = 404;
    send({ success: false });
  });
}).listen(port, '127.0.0.1');
