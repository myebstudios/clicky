/**
 * Gerer Buddy Proxy Worker
 *
 * Proxies requests to xAI, AssemblyAI, and ElevenLabs APIs so the app never
 * ships with raw API keys. Keys are stored as Cloudflare secrets.
 *
 * Routes:
 *   POST /chat  → xAI chat completions API (streaming)
 *   POST /tts   → ElevenLabs TTS API
 *   POST /transcribe-token → AssemblyAI temporary streaming token
 */

interface Env {
  XAI_API_KEY: string;
  ASSEMBLYAI_API_KEY: string;
  ELEVENLABS_API_KEY: string;
  ELEVENLABS_VOICE_ID: string;
  GERER_BUDDY_PROXY_TOKEN: string;
}

const MAX_CHAT_REQUEST_BYTES = 8 * 1024 * 1024;
const MAX_TTS_REQUEST_BYTES = 32 * 1024;
const RATE_LIMIT_WINDOW_MILLISECONDS = 60_000;
const RATE_LIMIT_MAX_REQUESTS_PER_WINDOW = 60;
const MAX_RATE_LIMIT_BUCKETS = 10_000;
const RATE_LIMIT_BUCKET_PRUNE_INTERVAL_MILLISECONDS = 5 * 60_000;
const JSON_RESPONSE_HEADERS = {
  "content-type": "application/json",
  "x-content-type-options": "nosniff",
};
const rateLimitBuckets = new Map<string, { windowStartedAt: number; requestCount: number }>();
let lastRateLimitPruneAt = 0;

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    if (request.method !== "POST") {
      return jsonError("Method not allowed", 405);
    }

    const authenticationResult = authenticateRequest(request, env);
    if (authenticationResult) {
      return authenticationResult;
    }

    const rateLimitResult = enforceBestEffortRateLimit(request);
    if (rateLimitResult) {
      return rateLimitResult;
    }

    try {
      if (url.pathname === "/chat") {
        return await handleChat(request, env);
      }

      if (url.pathname === "/tts") {
        return await handleTTS(request, env);
      }

      if (url.pathname === "/transcribe-token") {
        return await handleTranscribeToken(env);
      }
    } catch (error) {
      console.error(`[${url.pathname}] Unhandled error:`, error);
      return jsonError("Internal worker error.", 500);
    }

    return jsonError("Not found", 404);
  },
};

function authenticateRequest(request: Request, env: Env): Response | null {
  const expectedProxyToken = env.GERER_BUDDY_PROXY_TOKEN;

  if (!expectedProxyToken) {
    return jsonError("Worker proxy token is not configured.", 500);
  }

  const authorizationHeader = request.headers.get("authorization") || "";
  const expectedAuthorizationHeader = `Bearer ${expectedProxyToken}`;
  if (authorizationHeader !== expectedAuthorizationHeader) {
    return jsonError("Unauthorized", 401);
  }

  return null;
}

function enforceBestEffortRateLimit(request: Request): Response | null {
  pruneExpiredRateLimitBucketsIfNeeded();

  const clientIdentifier = request.headers.get("cf-connecting-ip")
    || firstForwardedForAddress(request.headers.get("x-forwarded-for"))
    || "unknown";
  const now = Date.now();
  const existingBucket = rateLimitBuckets.get(clientIdentifier);

  if (!existingBucket || now - existingBucket.windowStartedAt >= RATE_LIMIT_WINDOW_MILLISECONDS) {
    rateLimitBuckets.set(clientIdentifier, { windowStartedAt: now, requestCount: 1 });
    return null;
  }

  existingBucket.requestCount += 1;
  if (existingBucket.requestCount > RATE_LIMIT_MAX_REQUESTS_PER_WINDOW) {
    return jsonError("Too many requests", 429, {
      "retry-after": String(Math.ceil(RATE_LIMIT_WINDOW_MILLISECONDS / 1000)),
    });
  }

  return null;
}

async function handleChat(request: Request, env: Env): Promise<Response> {
  if (!env.XAI_API_KEY) {
    return jsonError("xAI API key is not configured.", 500);
  }

  const contentTypeResult = requireJSONContentType(request);
  if (contentTypeResult) {
    return contentTypeResult;
  }

  const contentLengthResult = rejectOversizedContentLength(request, MAX_CHAT_REQUEST_BYTES, "Chat request is too large.");
  if (contentLengthResult) {
    return contentLengthResult;
  }

  const body = await request.text();
  if (new TextEncoder().encode(body).byteLength > MAX_CHAT_REQUEST_BYTES) {
    return jsonError("Chat request is too large.", 413);
  }

  const response = await fetch("https://api.x.ai/v1/chat/completions", {
    method: "POST",
    headers: {
      "Authorization": `Bearer ${env.XAI_API_KEY}`,
      "Content-Type": "application/json",
    },
    body,
  });

  if (!response.ok) {
    const errorBody = await response.text();
    logUpstreamError("/chat", "xAI", response.status, errorBody);
    return jsonError("xAI upstream request failed.", response.status);
  }

  return new Response(response.body, {
    status: response.status,
    headers: {
      "content-type": response.headers.get("content-type") || "text/event-stream",
      "cache-control": "no-cache",
    },
  });
}

async function handleTranscribeToken(env: Env): Promise<Response> {
  if (!env.ASSEMBLYAI_API_KEY) {
    return jsonError("AssemblyAI API key is not configured.", 500);
  }

  const response = await fetch("https://streaming.assemblyai.com/v3/token?expires_in_seconds=480", {
    method: "GET",
    headers: {
      "Authorization": env.ASSEMBLYAI_API_KEY,
    },
  });

  const responseBody = await response.text();

  if (!response.ok) {
    logUpstreamError("/transcribe-token", "AssemblyAI", response.status, responseBody);
    return jsonError("AssemblyAI upstream request failed.", response.status);
  }

  return new Response(responseBody, {
    status: response.status,
    headers: {
      "content-type": response.headers.get("content-type") || "application/json",
      "cache-control": "no-store",
    },
  });
}

async function handleTTS(request: Request, env: Env): Promise<Response> {
  if (!env.ELEVENLABS_API_KEY) {
    return jsonError("ElevenLabs API key is not configured.", 500);
  }

  const contentTypeResult = requireJSONContentType(request);
  if (contentTypeResult) {
    return contentTypeResult;
  }

  const contentLengthResult = rejectOversizedContentLength(request, MAX_TTS_REQUEST_BYTES, "TTS request is too large.");
  if (contentLengthResult) {
    return contentLengthResult;
  }

  const body = await request.text();
  if (new TextEncoder().encode(body).byteLength > MAX_TTS_REQUEST_BYTES) {
    return jsonError("TTS request is too large.", 413);
  }

  const voiceId = env.ELEVENLABS_VOICE_ID;
  if (!voiceId) {
    return jsonError("ElevenLabs voice ID is not configured.", 500);
  }

  const response = await fetch(
    `https://api.elevenlabs.io/v1/text-to-speech/${encodeURIComponent(voiceId)}`,
    {
      method: "POST",
      headers: {
        "xi-api-key": env.ELEVENLABS_API_KEY,
        "content-type": "application/json",
        accept: "audio/mpeg",
      },
      body,
    }
  );

  if (!response.ok) {
    const errorBody = await response.text();
    logUpstreamError("/tts", "ElevenLabs", response.status, errorBody);
    return jsonError("ElevenLabs upstream request failed.", response.status);
  }

  return new Response(response.body, {
    status: response.status,
    headers: {
      "content-type": response.headers.get("content-type") || "audio/mpeg",
    },
  });
}

function requireJSONContentType(request: Request): Response | null {
  const contentType = request.headers.get("content-type") || "";
  if (!contentType.toLowerCase().includes("application/json")) {
    return jsonError("Content-Type must be application/json.", 415);
  }
  return null;
}

function rejectOversizedContentLength(
  request: Request,
  maximumRequestBytes: number,
  message: string
): Response | null {
  const contentLengthHeader = request.headers.get("content-length");
  if (!contentLengthHeader) {
    return null;
  }

  const contentLength = Number(contentLengthHeader);
  if (Number.isFinite(contentLength) && contentLength > maximumRequestBytes) {
    return jsonError(message, 413);
  }

  return null;
}

function firstForwardedForAddress(headerValue: string | null): string | null {
  if (!headerValue) {
    return null;
  }
  const firstAddress = headerValue.split(",")[0]?.trim();
  return firstAddress || null;
}

function pruneExpiredRateLimitBucketsIfNeeded(): void {
  const now = Date.now();
  if (
    rateLimitBuckets.size < MAX_RATE_LIMIT_BUCKETS
    && now - lastRateLimitPruneAt < RATE_LIMIT_BUCKET_PRUNE_INTERVAL_MILLISECONDS
  ) {
    return;
  }

  lastRateLimitPruneAt = now;
  for (const [clientIdentifier, bucket] of rateLimitBuckets) {
    if (now - bucket.windowStartedAt >= RATE_LIMIT_WINDOW_MILLISECONDS) {
      rateLimitBuckets.delete(clientIdentifier);
    }
  }
}

function logUpstreamError(route: string, provider: string, status: number, body: string): void {
  const safeBody = body.replace(/[\r\n]+/g, " ").slice(0, 1000);
  console.error(`[${route}] ${provider} API error ${status}: ${safeBody}`);
}

function jsonError(message: string, status: number, extraHeaders: Record<string, string> = {}): Response {
  return new Response(
    JSON.stringify({ error: message }),
    {
      status,
      headers: {
        ...JSON_RESPONSE_HEADERS,
        ...extraHeaders,
      },
    }
  );
}
