import { Agent } from '@cline/agents';
import { createGateway } from '@cline/llms';

const emit = (kind, fields = {}) =>
  process.stdout.write(JSON.stringify({ kind, ...fields }) + '\n');

function toAgentMessages(messages) {
  return messages.filter((message) => message.role !== 'system').map((message, index) => {
    const content = [];
    if (message.role === 'tool') {
      content.push({
        type: 'tool-result',
        toolCallId: message.tool_call_id,
        toolName: 'execute_terminal_command',
        output: message.content,
      });
    } else {
      if (typeof message.content === 'string' && message.content !== '') {
        content.push({ type: 'text', text: message.content });
      }
      for (const part of Array.isArray(message.content) ? message.content : []) {
        if (part.type === 'text') content.push({ type: 'text', text: part.text });
        if (part.type === 'image_url') {
          const image = part.image_url.url;
          const mediaType = image.match(/^data:([^;]+);base64,/)?.[1];
          content.push({ type: 'image', image, mediaType });
        }
      }
      for (const call of message.tool_calls ?? []) {
        content.push({
          type: 'tool-call',
          toolCallId: call.id,
          toolName: call.function.name,
          input: JSON.parse(call.function.arguments),
        });
      }
    }
    return { id: `message-${index}`, role: message.role, content, createdAt: index };
  });
}

async function errorDetails(response) {
  const reader = response.body?.getReader();
  if (!reader) return {};
  const chunks = [];
  let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 16 * 1024) return {};
      chunks.push(value);
    }
    return JSON.parse(Buffer.concat(chunks).toString('utf8'))?.error ?? {};
  } catch {
    return {};
  } finally {
    void reader.cancel().catch(() => {});
  }
}

function needsResponses(status, error) {
  return status === 400 &&
    error.param === 'reasoning_effort' &&
    typeof error.message === 'string' &&
    error.message.includes('Function tools with reasoning_effort') &&
    error.message.includes('use /v1/responses');
}

async function runTurn(baseUrl, apiKey, request, responses) {
  const providerId = responses ? 'openai-native' : 'openai-compatible';
  const initialMessages = toAgentMessages(request.messages);
  const hasImages = initialMessages.some((message) => message.content.some((part) => part.type === 'image'));
  const tools = (request.tools ?? []).map(({ function: tool }) => ({
    name: tool.name,
    description: tool.description,
    inputSchema: tool.parameters,
    // The host handles all execution. The SDK stops at the validated proposal.
    execute() { throw new Error('Terminal commands are executed by CTerminal.'); },
  }));
  let proposal;
  let invalidTool = false;
  let emittedText = false;
  let switchProtocol = false;
  const configuredOrigin = new URL(baseUrl).origin;
  const gateway = createGateway({
    providerConfigs: [{
      providerId,
      baseUrl,
      apiKey,
      models: hasImages ? [{
        id: request.model,
        name: request.model,
        capabilities: ['text', 'tools', 'images'],
        modalities: { input: ['text', 'image'], output: ['text'] },
      }] : undefined,
      fetch: async (input, options) => {
        const address = new URL(input instanceof Request ? input.url : input);
        if (address.origin !== configuredOrigin) throw new Error('Unexpected AI service address.');
        const response = await fetch(input, {
          ...options,
          redirect: 'error',
        });
        if (!response.ok) {
          const details = await errorDetails(response.clone());
          emit('http_error', {
            status: response.status,
            requestId: response.headers.get('x-request-id') ?? response.headers.get('request-id'),
            type: details.type,
            code: details.code,
            param: details.param,
          });
          switchProtocol ||= tools.length > 0 && needsResponses(response.status, details);
        }
        return response;
      },
    }],
  });
  const agent = new Agent({
    model: gateway.createAgentModel({ providerId, modelId: request.model }),
    systemPrompt: request.messages.find((message) => message.role === 'system')?.content,
    initialMessages,
    tools,
    maxIterations: 1,
    hooks: {
      afterModel({ assistantMessage, finishReason }) {
        const calls = assistantMessage.content.filter((part) => part.type === 'tool-call');
        if (calls.length === 0 && finishReason !== 'tool-calls') return;
        const [call] = calls;
        if (finishReason === 'tool-calls' && calls.length === 1 &&
            tools.some((tool) => tool.name === call.toolName) && !call.execution) {
          proposal = {
            id: call.toolCallId,
            name: call.toolName,
            arguments: JSON.stringify(call.input),
          };
        } else {
          invalidTool = true;
        }
        return { stop: true };
      },
    },
  });
  agent.subscribe((event) => {
    if (event.type === 'assistant-text-delta' && event.text) {
      emittedText = true;
      emit('delta', { text: event.text });
    }
  });

  const result = await agent.continue();
  if (proposal) {
    emit('tool', proposal);
    return true;
  }
  if (invalidTool) {
    emit('invalid_tool');
    return true;
  }
  if (result.status === 'completed') {
    emit('done');
    return true;
  }
  if (!responses && !emittedText && switchProtocol) return false;
  emit('error');
  return true;
}

try {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  const { url, apiKey, request } = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  const baseUrl = url.replace(/\/chat\/completions$/, '');
  if (!await runTurn(baseUrl, apiKey, request, false)) {
    emit('retry_responses');
    await runTurn(baseUrl, apiKey, request, true);
  }
} catch {
  emit('error');
}
