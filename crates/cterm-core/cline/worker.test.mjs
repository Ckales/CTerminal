import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

async function runWorker(port, request, onEvent = () => {}) {
  const child = spawn(process.execPath, [fileURLToPath(new URL('worker.mjs', import.meta.url))], {
    stdio: ['pipe', 'pipe', 'ignore'],
  });
  child.stdin.end(JSON.stringify({
    url: `http://127.0.0.1:${port}/v1/chat/completions`,
    apiKey: 'unit-test-key',
    request,
  }));
  const events = [];
  for await (const line of createInterface({ input: child.stdout })) {
    const event = JSON.parse(line);
    onEvent(event);
    if (event.kind !== 'activity') events.push(event);
  }
  return events;
}

test('upstream SSE comments report activity before the first visible text', { timeout: 5000 }, async (t) => {
  let stream;
  const server = createServer((request, response) => {
    request.resume();
    stream = response;
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    response.write(': upstream heartbeat\n\n');
  });
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  let activity = 0;
  const events = await runWorker(server.address().port, {
    model: 'gpt-4o',
    messages: [{ role: 'user', content: 'Reply with a color.' }],
  }, (event) => {
    if (event.kind !== 'activity' || ++activity !== 2) return;
    stream.end(
      'data: {"id":"chatcmpl-example","created":1,"model":"gpt-4o","choices":[{"index":0,"delta":{"content":"Red"},"finish_reason":null}]}\n\n' +
      'data: {"id":"chatcmpl-example","created":1,"model":"gpt-4o","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
      'data: [DONE]\n\n',
    );
  });
  assert.deepEqual(events, [{ kind: 'delta', text: 'Red' }, { kind: 'done' }]);
});

test('the catalog budget drops old turns and keeps the latest attached image', async () => {
  const requests = [];
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    requests.push({ path: request.url, body: JSON.parse(Buffer.concat(chunks)) });
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    response.end(
      'data: {"id":"chatcmpl-example","object":"chat.completion.chunk","created":1,"model":"gpt-4o","choices":[{"index":0,"delta":{"role":"assistant","content":"Red"},"finish_reason":null}]}\n\n' +
      'data: {"id":"chatcmpl-example","object":"chat.completion.chunk","created":1,"model":"gpt-4o","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
      'data: [DONE]\n\n',
    );
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const picture = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aF1sAAAAASUVORK5CYII=';
    const events = await runWorker(server.address().port, {
      model: 'gpt-4o',
      messages: [
        { role: 'system', content: 'Describe the image.' },
        { role: 'user', content: '日志'.repeat(70000) },
        { role: 'assistant', content: 'Old log analysis' },
        { role: 'user', content: [{ type: 'image_url', image_url: { url: picture } }] },
      ],
    });
    assert.deepEqual(events, [{ kind: 'delta', text: 'Red' }, { kind: 'done' }]);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].path, '/v1/chat/completions');
    assert.deepEqual(requests[0].body.messages.map(({ role }) => role), ['system', 'user']);
    const user = requests[0].body.messages[1];
    assert.equal(user.content.find((part) => part.type === 'image_url').image_url.url, picture);
    assert.equal(requests[0].body.tools, undefined);
    assert.equal(requests[0].body.reasoning_effort, undefined);
    assert.equal(requests[0].body.parallel_tool_calls, undefined);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});

test('terminal reads stay serial through the Responses retry and continuation', async () => {
  const requests = [];
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    requests.push({ path: request.url, body });
    if (request.url.endsWith('/chat/completions')) {
      response.writeHead(400, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ error: {
        type: 'invalid_request_error',
        param: 'reasoning_effort',
        message: body.reasoning_effort === undefined
          ? 'Unsupported request configuration.'
          : 'Function tools with reasoning_effort require you to use /v1/responses',
      } }));
      return;
    }
    const previousRead = body.input.find((item) => item.type === 'function_call_output');
    const terminalId = previousRead ? 2 : 1;
    // A non-strict model may emit a numeric argument as text.
    const scrollbackOffset = body.tools[0].strict === true ? 0 : '0';
    const item = {
      type: 'function_call', id: `fc_${terminalId}`, call_id: `read_${terminalId}`,
      name: 'read_terminal_screen',
      arguments: JSON.stringify({ terminal_id: terminalId, scrollback_offset: scrollbackOffset }),
      status: 'completed',
    };
    const initialResponse = {
      id: 'resp_test', object: 'response', created_at: 1, model: 'gpt-5.4',
      status: 'in_progress', output: [], error: null, incomplete_details: null, usage: null,
    };
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    for (const event of [
      { type: 'response.created', response: initialResponse },
      { type: 'response.output_item.added', output_index: 0, item: { ...item, arguments: '', status: 'in_progress' } },
      { type: 'response.function_call_arguments.delta', output_index: 0, item_id: item.id, delta: item.arguments },
      { type: 'response.output_item.done', output_index: 0, item },
      { type: 'response.completed', response: { ...initialResponse, status: 'completed', output: [item] } },
    ]) {
      response.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    }
    response.end();
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const messages = [{ role: 'user', content: 'Read both terminals.' }];
    const request = {
      model: 'gpt-5.4',
      parallel_tool_calls: false,
      messages,
      tools: [{ type: 'function', function: {
        name: 'read_terminal_screen',
        description: 'Read the requested terminal',
        parameters: {
          type: 'object',
          properties: { terminal_id: { type: 'integer' }, scrollback_offset: { type: 'integer' } },
          required: ['terminal_id', 'scrollback_offset'],
          additionalProperties: false,
        },
        strict: true,
      } }],
    };
    for (const terminalId of [1, 2]) {
      const turnRequest = terminalId === 1 ? { ...request, reasoningEffort: 'high' } : request;
      const events = await runWorker(server.address().port, turnRequest);
      const proposal = events.at(-1);
      assert.equal(proposal.kind, 'tool');
      assert.equal(proposal.name, 'read_terminal_screen');
      assert.deepEqual(JSON.parse(proposal.arguments), { terminal_id: terminalId, scrollback_offset: 0 });
      messages.push(
        { role: 'assistant', tool_calls: [{ id: proposal.id, type: 'function', function: {
          name: proposal.name, arguments: proposal.arguments,
        } }] },
        { role: 'tool', tool_call_id: proposal.id, content: `Screen from terminal ${terminalId}` },
      );
    }
    assert.deepEqual(requests.map(({ path, body }) => [path, body.parallel_tool_calls]), [
      ['/v1/chat/completions', false],
      ['/v1/responses', false],
      ['/v1/chat/completions', false],
      ['/v1/responses', false],
    ]);
    assert.deepEqual(requests.map(({ body }) => body.tools[0].function?.strict ?? body.tools[0].strict),
      [true, true, true, true]);
    assert.equal(requests[0].body.reasoning_effort, 'high');
    assert.equal(requests[1].body.reasoning.effort, 'high');
    assert.equal(requests[2].body.reasoning_effort, undefined);
    assert.equal(requests[3].body.reasoning, undefined);
    assert.equal(requests.at(-1).body.input.find((item) => item.type === 'function_call_output').call_id, 'read_1');
  } finally {
    server.closeAllConnections();
    server.close();
  }
});

test('a rejection of service-default reasoning retries chat once through Responses', async () => {
  const requests = [];
  let rejectedParam = 'reasoning_effort';
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    requests.push({ path: request.url, body: JSON.parse(Buffer.concat(chunks)) });
    response.writeHead(400, { 'content-type': 'application/json' });
    response.end(JSON.stringify({ error: {
      type: 'invalid_request_error',
      param: request.url.endsWith('/responses') ? 'input' : rejectedParam,
      message: 'Unsupported request configuration.',
    } }));
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const request = {
      model: 'demo-model',
      messages: [{ role: 'user', content: 'Explain an HTTP error.' }],
    };
    const events = await runWorker(server.address().port, request);
    assert.deepEqual(requests.map(({ path }) => path), ['/v1/chat/completions', '/v1/responses']);
    assert.equal(requests[0].body.reasoning_effort, undefined);
    assert.equal(requests[1].body.reasoning, undefined);
    assert.equal(requests[1].body.model, request.model);
    assert.equal(requests[1].body.input[0].content[0].text, request.messages[0].content);
    assert.deepEqual(events.map(({ kind, param }) => [kind, param]), [
      ['http_error', 'reasoning_effort'], ['retry_responses', undefined], ['http_error', 'input'], ['error', undefined],
    ]);

    requests.length = 0;
    await runWorker(server.address().port, { ...request, reasoningEffort: 'high' });
    assert.deepEqual(requests.map(({ path }) => path), ['/v1/chat/completions']);
    assert.equal(requests[0].body.reasoning_effort, 'high');

    requests.length = 0;
    rejectedParam = 'messages';
    await runWorker(server.address().port, request);
    assert.deepEqual(requests.map(({ path }) => path), ['/v1/chat/completions']);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});


test('overflow on a custom model retries with the latest complete tool turn and fixed context', async () => {
  const requests = [];
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    requests.push(JSON.parse(Buffer.concat(chunks)));
    if (requests.length === 1) {
      response.writeHead(400, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ error: {
        code: 'context_length_exceeded',
        message: 'Maximum context length exceeded.',
        type: 'invalid_request_error',
      } }));
      return;
    }
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    response.end(
      'data: {"id":"chatcmpl-example","object":"chat.completion.chunk","created":1,"model":"demo-model","choices":[{"index":0,"delta":{"role":"assistant","content":"Latest result received"},"finish_reason":null}]}\n\n' +
      'data: {"id":"chatcmpl-example","object":"chat.completion.chunk","created":1,"model":"demo-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
      'data: [DONE]\n\n',
    );
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const events = await runWorker(server.address().port, {
      model: 'demo-model',
      contextPrefixMessages: 1,
      messages: [
        { role: 'system', content: 'Use the supplied context.' },
        { role: 'user', content: 'Fixed terminal selection' },
        { role: 'user', content: 'Old question' },
        { role: 'assistant', content: 'Old answer' },
        { role: 'user', content: 'Latest question' },
        { role: 'assistant', tool_calls: [{
          id: 'read_1', type: 'function',
          function: { name: 'read_terminal_screen', arguments: '{"scrollback_offset":0}' },
        }] },
        { role: 'tool', tool_call_id: 'read_1', content: 'Latest terminal result' },
      ],
    });
    assert.deepEqual(events.slice(-2), [
      { kind: 'delta', text: 'Latest result received' }, { kind: 'done' },
    ]);
    assert.equal(requests.length, 2);
    assert.ok(requests[0].messages.some(({ content }) => content === 'Old question'));
    assert.deepEqual(requests[1].messages.map(({ role }) => role), [
      'system', 'user', 'user', 'assistant', 'tool',
    ]);
    assert.equal(requests[1].messages[1].content, 'Fixed terminal selection');
    assert.equal(requests[1].messages[2].content, 'Latest question');
    assert.equal(requests[1].messages[3].tool_calls[0].id, 'read_1');
    assert.equal(requests[1].messages[4].tool_call_id, 'read_1');
    requests.length = 0;
    const oversized = await runWorker(server.address().port, {
      model: 'demo-model',
      messages: [{ role: 'user', content: 'Latest question only' }],
    });
    assert.equal(requests.length, 1);
    assert.deepEqual(oversized.at(-1), { kind: 'context_overflow' });

    requests.length = 0;
    const longTurn = [{ role: 'user', content: 'Original question' }];
    for (const id of ['read_a', 'read_b', 'read_c']) {
      longTurn.push(
        { role: 'assistant', tool_calls: [{ id, type: 'function', function: {
          name: 'read_terminal_screen', arguments: '{"scrollback_offset":0}',
        } }] },
        { role: 'tool', tool_call_id: id, content: 'Terminal output'.repeat(200) },
      );
    }
    const continued = await runWorker(server.address().port, {
      model: 'demo-model', messages: longTurn,
    });
    assert.equal(continued.at(-1).kind, 'done');
    assert.equal(requests.length, 2);
    const compacted = requests[1].messages;
    assert.equal(compacted[0].content, 'Original question');
    assert.equal(compacted[1].tool_calls[0].id, 'read_c');
    assert.equal(compacted[2].tool_call_id, 'read_c');
    assert.equal(compacted.length, 3);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});
