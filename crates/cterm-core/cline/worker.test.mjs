import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

test('the desktop SDK sends an attached image through the configured gateway', async () => {
  const requests = [];
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    requests.push({ path: request.url, body: JSON.parse(Buffer.concat(chunks)) });
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    response.end(
      'data: {"id":"chatcmpl-example","object":"chat.completion.chunk","created":1,"model":"demo-model","choices":[{"index":0,"delta":{"role":"assistant","content":"Red"},"finish_reason":null}]}\n\n' +
      'data: {"id":"chatcmpl-example","object":"chat.completion.chunk","created":1,"model":"demo-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
      'data: [DONE]\n\n',
    );
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const child = spawn(process.execPath, [fileURLToPath(new URL('worker.mjs', import.meta.url))], {
      stdio: ['pipe', 'pipe', 'ignore'],
    });
    const { port } = server.address();
    const picture = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aF1sAAAAASUVORK5CYII=';
    child.stdin.end(JSON.stringify({
      url: `http://127.0.0.1:${port}/v1/chat/completions`,
      apiKey: 'unit-test-key',
      request: {
        model: 'demo-model',
        messages: [
          { role: 'system', content: 'Describe the image.' },
          { role: 'user', content: [{ type: 'image_url', image_url: { url: picture } }] },
        ],
      },
    }));
    let output = '';
    for await (const chunk of child.stdout) output += chunk;
    const events = output.trim().split('\n').map(JSON.parse);
    assert.deepEqual(events, [{ kind: 'delta', text: 'Red' }, { kind: 'done' }]);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].path, '/v1/chat/completions');
    const user = requests[0].body.messages.find((message) => message.role === 'user');
    assert.equal(user.content.find((part) => part.type === 'image_url').image_url.url, picture);
    assert.equal(requests[0].body.tools, undefined);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});
