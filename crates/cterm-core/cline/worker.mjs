import { once } from 'node:events';
import { Agent } from '@cline/agents';
import { createGateway } from '@cline/llms';
import { Agent as HttpAgent } from 'undici';

const emit = (kind, fields = {}) =>
  process.stdout.write(JSON.stringify({ kind, ...fields }) + '\n');

// The host applies the configured idle timeout to headers and body activity.
const dispatcher = new HttpAgent({ headersTimeout: 0, bodyTimeout: 0 });

async function reportActivity() {
  if (!emit('activity')) await once(process.stdout, 'drain');
}

function toAgentMessages(messages) {
  const toolNames = new Map();
  return messages.filter((message) => message.role !== 'system').map((message, index) => {
    const content = [];
    if (message.role === 'tool') {
      content.push({
        type: 'tool-result',
        toolCallId: message.tool_call_id,
        toolName: toolNames.get(message.tool_call_id),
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
        toolNames.set(call.id, call.function.name);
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

function needsResponses(status, error, reasoningEffort) {
  if (status !== 400 || error.param !== 'reasoning_effort') return false;
  // Chat Completions can reject the model's default even when no effort was sent.
  if (reasoningEffort === undefined) return true;
  return typeof error.message === 'string' &&
    error.message.includes('Function tools with reasoning_effort') &&
    error.message.includes('use /v1/responses');
}

// Use the SDK's context reserve and image estimate; measure text in UTF-8 for terminal output.
const OUTPUT_RESERVE_TOKENS = 1024;
const ESTIMATED_IMAGE_TOKENS = 1600;

function estimateTokens(value) {
  let images = 0;
  const text = JSON.stringify(value, (_, item) => {
    if (item?.type !== 'image') return item;
    images++;
    return { ...item, image: '' };
  });
  return Math.ceil(Buffer.byteLength(text) / 3) + images * ESTIMATED_IMAGE_TOKENS;
}

function projectHistory(history, tokenEstimates, budget) {
  let keepFrom = history.length;
  let tokens = 0;
  for (let index = history.length - 1; index >= 0; index--) {
    tokens += tokenEstimates[index];
    if (tokens > budget) break;
    if (index === 0 || history[index].role === 'user') keepFrom = index;
  }
  if (keepFrom < history.length) return history.slice(keepFrom);

  // When the active turn fills the window, keep its question and recent complete tool pairs.
  const latestUser = history.findLastIndex(({ role }) => role === 'user');
  tokens = latestUser >= 0 ? tokenEstimates[latestUser] : 0;
  for (let index = history.length - 1; index > latestUser; index--) {
    tokens += tokenEstimates[index];
    if (history[index].role === 'tool') continue;
    if (keepFrom < history.length && tokens > budget) break;
    keepFrom = index;
  }
  const tail = history.slice(keepFrom);
  return latestUser >= 0 ? [history[latestUser], ...tail] : tail;
}

async function runTurn(baseUrl, apiKey, request, responses) {
  const providerId = responses ? 'openai-native' : 'openai-compatible';
  const initialMessages = toAgentMessages(request.messages);
  const hasImages = initialMessages.some((message) => message.content.some((part) => part.type === 'image'));
  const requestedTools = request.tools ?? [];
  const strictByTool = new Map(requestedTools.map(({ function: tool }) => [tool.name, tool.strict]));
  const tools = requestedTools.map(({ function: tool }) => ({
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
  const gateway = createGateway();
  const catalogModel = gateway.listModels(providerId).find(({ id }) => id === request.model);
  const inputBudget = Math.min(
    catalogModel?.maxInputTokens ?? Infinity,
    catalogModel?.contextWindow ? catalogModel.contextWindow - OUTPUT_RESERVE_TOKENS : Infinity,
  );
  gateway.configureProvider({
    providerId,
    baseUrl,
    apiKey,
    models: hasImages ? [{
      ...catalogModel,
      id: request.model,
      name: catalogModel?.name ?? request.model,
      capabilities: [...new Set([...(catalogModel?.capabilities ?? []), 'text', 'tools', 'images'])],
      modalities: { input: ['text', 'image'], output: ['text'] },
    }] : undefined,
    fetch: async (input, options) => {
      const address = new URL(input instanceof Request ? input.url : input);
      if (address.origin !== configuredOrigin) throw new Error('Unexpected AI service address.');
      const fetchOptions = { ...options, redirect: 'error', dispatcher };
      // Preserve the host's tool settings after either SDK provider serializes its request.
      if (tools.length > 0 && fetchOptions.method === 'POST' && typeof fetchOptions.body === 'string') {
        const body = JSON.parse(fetchOptions.body);
        if (typeof request.parallel_tool_calls === 'boolean') {
          body.parallel_tool_calls = request.parallel_tool_calls;
        }
        for (const tool of body.tools ?? []) {
          // Chat Completions nests the definition. Responses puts it on the tool itself.
          const definition = tool.function ?? tool;
          const strict = strictByTool.get(definition.name);
          if (typeof strict === 'boolean') definition.strict = strict;
        }
        fetchOptions.body = JSON.stringify(body);
      }
      const response = await fetch(input, fetchOptions);
      await reportActivity();
      if (!response.ok) {
        const details = await errorDetails(response.clone());
        emit('http_error', {
          status: response.status,
          requestId: response.headers.get('x-request-id') ?? response.headers.get('request-id'),
          type: details.type,
          code: details.code,
          param: details.param,
        });
        switchProtocol ||= !responses && needsResponses(response.status, details, request.reasoningEffort);
        return response;
      }
      if (!response.body) return response;
      const trackedBody = response.body.pipeThrough(new TransformStream({
        async transform(chunk, controller) {
          await reportActivity();
          controller.enqueue(chunk);
        },
      }));
      return new Response(trackedBody, response);
    },
  });
  const prefixCount = request.contextPrefixMessages ?? 0;
  let preparedMessages;
  const reasoning = request.reasoningEffort === 'none'
    ? { enabled: false }
    : request.reasoningEffort ? { effort: request.reasoningEffort } : undefined;
  const agent = new Agent({
    model: gateway.createAgentModel({ providerId, modelId: request.model }, { reasoning }),
    systemPrompt: request.messages.find((message) => message.role === 'system')?.content,
    initialMessages,
    tools,
    maxIterations: 1,
    prepareTurn({ messages, systemPrompt, tools: turnTools, overflowRecovery }) {
      // The SDK may also call this hook after truncating a response. Avoid replaying text already streamed.
      if (overflowRecovery && emittedText) return;
      if (!overflowRecovery && !Number.isFinite(inputBudget)) return;

      const prefix = messages.slice(0, prefixCount);
      const budget = inputBudget - estimateTokens({ systemPrompt, tools: turnTools, messages: prefix });
      const history = (overflowRecovery ? preparedMessages ?? messages : messages).slice(prefixCount);
      const tokenEstimates = history.map((message) => estimateTokens(message));
      const turnBudget = overflowRecovery
        ? Math.min(budget, Math.floor(tokenEstimates.reduce((total, tokens) => total + tokens, 0) / 2))
        : budget;
      const projected = projectHistory(history, tokenEstimates, turnBudget);
      if (projected.length === history.length) return;
      preparedMessages = [...prefix, ...projected];
      return { messages: preparedMessages };
    },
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
  emit(agent.snapshot().lastErrorClass === 'context_window_exceeded' ? 'context_overflow' : 'error');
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
} finally {
  await dispatcher.destroy();
}
