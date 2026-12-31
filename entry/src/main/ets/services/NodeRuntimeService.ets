import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'NodeRuntime';

export const NODE_MCP_PORT = 4401;
export const SHELL_BROKER_PORT = 4402;

interface McpServerSpec {
  url: string;
}

const NODE_MCP_SERVER_MJS: string = `
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';

const PORT = Number(process.env.NODE_MCP_PORT || 4411);
const WORKSPACE = process.env.NODE_WORKSPACE || process.cwd();
const MCP_TOKEN = process.env.NODE_MCP_TOKEN || '';
const BROKER_TOKEN = process.env.SHELL_BROKER_TOKEN || MCP_TOKEN;
const require = createRequire(import.meta.url);

// Serialize JS executions that touch process.cwd() so concurrent calls never clobber each other
let execQueue = Promise.resolve();
function runSerialized(fn) {
  const next = execQueue.then(fn, fn);
  execQueue = next.catch(() => {});
  return next;
}

function checkAuth(req) {
  if (!MCP_TOKEN) return true;
  const auth = req.headers['authorization'] || '';
  if (typeof auth === 'string' && auth.startsWith('Bearer ') && auth.slice(7).trim() === MCP_TOKEN) {
    return true;
  }
  try {
    const u = new URL(req.url || '/', 'http://127.0.0.1');
    if (u.searchParams.get('token') === MCP_TOKEN) {
      return true;
    }
  } catch (_e) {}
  return false;
}

const TOOLS = [
  {
    name: 'run_shell',
    description: 'Run a POSIX shell command locally on the HarmonyOS phone via embedded BusyBox ash (standalone+nofork, 100+ applets: ls, cat, head, tail, grep, sed, awk, find, xargs, cut, sort, uniq, tr, wc, diff, patch, tar, gzip, unzip, sha256sum, base64, xxd, strings, bc, du, df, stat, cp, mv, rm, mkdir, etc.).',
    inputSchema: {
      type: 'object',
      properties: {
        command: {
          type: 'string',
          description: 'Shell command string passed to BusyBox sh -c.'
        },
        cwd: {
          type: 'string',
          description: 'Optional working directory (defaults to workspace).'
        },
        timeoutMs: {
          type: 'number',
          description: 'Optional timeout in milliseconds (1000-120000, default 30000).'
        }
      },
      required: ['command'],
      additionalProperties: false
    }
  },
  {
    name: 'node_runtime_info',
    description: 'Inspect the local HarmonyOS embedded Node.js v24 runtime (version, arch, workspace, memory, built-in modules like node:sqlite).',
    inputSchema: {
      type: 'object',
      properties: {},
      additionalProperties: false
    }
  },
  {
    name: 'run_node_js',
    description: 'Execute JavaScript (async/await supported) locally inside the on-device HarmonyOS Node.js v24 runtime. Has full access to Node built-ins (fs, path, crypto, zlib, fetch, node:sqlite, etc.) and workspace/authorized public folders.',
    inputSchema: {
      type: 'object',
      properties: {
        code: {
          type: 'string',
          description: 'JavaScript body to execute inside an async function. Return a value or use console.log().'
        },
        cwd: {
          type: 'string',
          description: 'Optional working directory (defaults to workspace).'
        },
        timeoutMs: {
          type: 'number',
          description: 'Optional execution timeout in ms (1000-120000, default 30000).'
        }
      },
      required: ['code'],
      additionalProperties: false
    }
  },
  {
    name: 'run_node_file',
    description: 'Execute an existing .js / .mjs / .cjs / .ts file locally on the HarmonyOS phone using Node.js v24 (supports native TypeScript type-stripping via ESM import).',
    inputSchema: {
      type: 'object',
      properties: {
        filePath: {
          type: 'string',
          description: 'Absolute path or path relative to workspace.'
        },
        timeoutMs: {
          type: 'number',
          description: 'Optional execution timeout in ms (1000-120000, default 30000).'
        }
      },
      required: ['filePath'],
      additionalProperties: false
    }
  }
];

function formatVal(v) {
  if (typeof v === 'string') return v;
  try { return JSON.stringify(v, null, 2); } catch (_e) { return String(v); }
}

function withTimeout(promise, timeoutMs) {
  const ms = Math.max(1000, Math.min(120000, Number(timeoutMs) || 30000));
  let timer = null;
  const timeoutPromise = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('Execution timed out after ' + ms + 'ms')), ms);
  });
  return Promise.race([promise, timeoutPromise]).finally(() => {
    if (timer !== null) clearTimeout(timer);
  });
}

async function execUserJs(code, cwd, timeoutMs) {
  return runSerialized(async () => {
    const logs = [];
    const customConsole = {
      log: (...args) => logs.push(args.map(formatVal).join(' ')),
      info: (...args) => logs.push(args.map(formatVal).join(' ')),
      warn: (...args) => logs.push('[WARN] ' + args.map(formatVal).join(' ')),
      error: (...args) => logs.push('[ERR] ' + args.map(formatVal).join(' '))
    };
    const prevCwd = process.cwd();
    const targetDir = cwd && fs.existsSync(cwd) ? cwd : WORKSPACE;
    try {
      process.chdir(targetDir);
      const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
      const fn = new AsyncFunction('require', 'console', 'process', 'Buffer', '__dirname', code);
      const result = await withTimeout(fn(require, customConsole, process, Buffer, targetDir), timeoutMs);
      const parts = [];
      if (logs.length > 0) parts.push(logs.join('\\n'));
      if (result !== undefined) parts.push('=> ' + formatVal(result));
      return { ok: true, text: parts.join('\\n') || '(completed with no output)' };
    } catch (err) {
      const msg = err && err.stack ? err.stack : String(err);
      const out = logs.length > 0 ? logs.join('\\n') + '\\n[ERROR] ' + msg : '[ERROR] ' + msg;
      return { ok: false, text: out };
    } finally {
      try { process.chdir(prevCwd); } catch (_e) {}
    }
  });
}

async function execNodeFile(fullPath, timeoutMs) {
  return runSerialized(async () => {
    const logs = [];
    const origLog = console.log;
    const origInfo = console.info;
    const origWarn = console.warn;
    const origErr = console.error;
    console.log = (...args) => logs.push(args.map(formatVal).join(' '));
    console.info = (...args) => logs.push(args.map(formatVal).join(' '));
    console.warn = (...args) => logs.push('[WARN] ' + args.map(formatVal).join(' '));
    console.error = (...args) => logs.push('[ERR] ' + args.map(formatVal).join(' '));
    const prevCwd = process.cwd();
    try {
      process.chdir(path.dirname(fullPath));
      const url = pathToFileURL(fullPath).href + '?t=' + Date.now();
      const mod = await withTimeout(import(url), timeoutMs);
      let ret;
      if (mod && typeof mod.default === 'function') {
        ret = await withTimeout(Promise.resolve(mod.default()), timeoutMs);
      }
      const parts = [];
      if (logs.length > 0) parts.push(logs.join('\\n'));
      if (ret !== undefined) parts.push('=> ' + formatVal(ret));
      return { ok: true, text: parts.join('\\n') || '(completed with no output)' };
    } catch (err) {
      const msg = err && err.stack ? err.stack : String(err);
      const out = logs.length > 0 ? logs.join('\\n') + '\\n[ERROR] ' + msg : '[ERROR] ' + msg;
      return { ok: false, text: out };
    } finally {
      console.log = origLog;
      console.info = origInfo;
      console.warn = origWarn;
      console.error = origErr;
      try { process.chdir(prevCwd); } catch (_e) {}
    }
  });
}

async function handleToolCall(name, args) {
  if (name === 'run_shell') {
    const cmd = String(args?.command || '');
    const cwd = String(args?.cwd || WORKSPACE);
    const timeoutMs = Math.max(1000, Math.min(120000, Number(args?.timeoutMs) || 30000));
    try {
      const headers = { 'Content-Type': 'application/json' };
      if (BROKER_TOKEN) {
        headers['Authorization'] = 'Bearer ' + BROKER_TOKEN;
      }
      const resp = await fetch('http://127.0.0.1:4402/exec', {
        method: 'POST',
        headers,
        body: JSON.stringify({ cmd, cwd, timeoutMs })
      });
      const data = await resp.json();
      const text = (data.output || '') + (data.exitCode !== 0 ? '\\n[exitCode=' + data.exitCode + ']' : '');
      return { isError: data.exitCode !== 0, content: [{ type: 'text', text: text || '(no output)' }] };
    } catch (err) {
      return { isError: true, content: [{ type: 'text', text: '[ShellBroker Error] ' + String(err) }] };
    }
  }
  if (name === 'node_runtime_info') {
    const info = {
      nodeVersion: process.version,
      versions: process.versions,
      platform: process.platform,
      arch: process.arch,
      pid: process.pid,
      workspace: WORKSPACE,
      memoryMB: Math.round(process.memoryUsage().rss / 1048576)
    };
    return { content: [{ type: 'text', text: JSON.stringify(info, null, 2) }] };
  }
  if (name === 'run_node_js') {
    const r = await execUserJs(String(args?.code || ''), args?.cwd, args?.timeoutMs);
    return { isError: !r.ok, content: [{ type: 'text', text: r.text }] };
  }
  if (name === 'run_node_file') {
    const rawPath = String(args?.filePath || '');
    const full = path.isAbsolute(rawPath) ? rawPath : path.resolve(WORKSPACE, rawPath);
    if (!fs.existsSync(full)) {
      return { isError: true, content: [{ type: 'text', text: 'File not found: ' + full }] };
    }
    const ext = path.extname(full).toLowerCase();
    if (ext === '.ts' || ext === '.mts' || ext === '.mjs' || ext === '.cjs') {
      const r = await execNodeFile(full, args?.timeoutMs);
      return { isError: !r.ok, content: [{ type: 'text', text: r.text }] };
    }
    const src = fs.readFileSync(full, 'utf8');
    // Use native module loader if file uses ESM syntax (import/export)
    if (/^\\s*(import|export)\\s/m.test(src)) {
      const r = await execNodeFile(full, args?.timeoutMs);
      return { isError: !r.ok, content: [{ type: 'text', text: r.text }] };
    }
    const r = await execUserJs(src, path.dirname(full), args?.timeoutMs);
    return { isError: !r.ok, content: [{ type: 'text', text: r.text }] };
  }
  return { isError: true, content: [{ type: 'text', text: 'Unknown tool: ' + name }] };
}

async function handleJsonRpc(msg) {
  const id = msg.id ?? null;
  const method = msg.method || '';
  if (method === 'initialize') {
    return {
      jsonrpc: '2.0',
      id,
      result: {
        protocolVersion: msg.params?.protocolVersion || '2025-03-26',
        capabilities: { tools: {} },
        serverInfo: { name: 'ohos-local-node', version: process.version }
      }
    };
  }
  if (method === 'notifications/initialized' || method.startsWith('notifications/')) {
    return null;
  }
  if (method === 'ping') {
    return { jsonrpc: '2.0', id, result: {} };
  }
  if (method === 'tools/list') {
    return { jsonrpc: '2.0', id, result: { tools: TOOLS } };
  }
  if (method === 'tools/call') {
    const res = await handleToolCall(msg.params?.name, msg.params?.arguments || {});
    return { jsonrpc: '2.0', id, result: res };
  }
  return {
    jsonrpc: '2.0',
    id,
    error: { code: -32601, message: 'Method not found: ' + method }
  };
}

const server = http.createServer(async (req, res) => {
  const url = (req.url || '/').split('?')[0];
  if (req.method === 'GET' && url === '/health') {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ ok: true, node: process.version, pid: process.pid, port: PORT }));
    return;
  }
  if (!checkAuth(req)) {
    res.writeHead(401, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'unauthorized' }));
    return;
  }
  if (req.method === 'POST' && (url === '/mcp' || url === '/')) {
    const chunks = [];
    for await (const ch of req) chunks.push(ch);
    const bodyText = Buffer.concat(chunks).toString('utf8');
    try {
      const parsed = JSON.parse(bodyText);
      if (Array.isArray(parsed)) {
        const out = [];
        for (const item of parsed) {
          const r = await handleJsonRpc(item);
          if (r !== null) out.push(r);
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(out));
      } else {
        const r = await handleJsonRpc(parsed);
        if (r === null) {
          res.writeHead(202);
          res.end();
        } else {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify(r));
        }
      }
    } catch (err) {
      res.writeHead(400, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        jsonrpc: '2.0',
        id: null,
        error: { code: -32700, message: String(err) }
      }));
    }
    return;
  }
  if (req.method === 'GET' && url === '/mcp') {
    res.writeHead(405, { 'Content-Type': 'text/plain' });
    res.end('Use POST /mcp for Streamable HTTP MCP');
    return;
  }
  res.writeHead(404);
  res.end('Not Found');
});

server.listen(PORT, '127.0.0.1', () => {
  console.log('[NodeMCP] Listening on http://127.0.0.1:' + PORT + '/mcp (Node ' + process.version + ', pid=' + process.pid + ')');
});
`;

export class NodeRuntimeService {
  static ensureScriptAndMcpConfig(context: common.UIAbilityContext, authToken: string): string {
    const filesDir = context.filesDir;
    const nodeDir = `${filesDir}/node_rt`;
    const scriptPath = `${nodeDir}/node_mcp_server.mjs`;

    try {
      if (!fileIo.accessSync(nodeDir)) {
        fileIo.mkdirSync(nodeDir, true);
      }
      const fd = fileIo.openSync(
        scriptPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      fileIo.writeSync(fd.fd, NODE_MCP_SERVER_MJS);
      fileIo.closeSync(fd);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'write node_mcp_server.mjs failed: %{public}s', JSON.stringify(e));
    }

    // Register ohos-local-node into agy's mcp_config.json with per-launch auth token
    try {
      const cfgDir = `${filesDir}/home/.gemini/config`;
      if (!fileIo.accessSync(cfgDir)) {
        fileIo.mkdirSync(cfgDir, true);
      }
      const mcpCfgPath = `${cfgDir}/mcp_config.json`;
      let root: Record<string, Object> = {};
      if (fileIo.accessSync(mcpCfgPath)) {
        try {
          const raw = fileIo.readTextSync(mcpCfgPath).trim();
          if (raw.length > 0) {
            root = JSON.parse(raw) as Record<string, Object>;
          }
        } catch (_e) {
          root = {};
        }
      }
      const existingServers = (root['mcpServers'] as Record<string, Object> | undefined) ?? {};
      const tokenQuery = authToken.length > 0 ? `?token=${authToken}` : '';
      const nodeSpec: McpServerSpec = {
        url: `http://127.0.0.1:${NODE_MCP_PORT}/mcp${tokenQuery}`
      };
      existingServers['ohos-local-node'] = nodeSpec;
      root['mcpServers'] = existingServers;
      const outJson = JSON.stringify(root, null, 2);
      const fd2 = fileIo.openSync(
        mcpCfgPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      fileIo.writeSync(fd2.fd, outJson);
      fileIo.closeSync(fd2);
      hilog.info(DOMAIN, TAG, 'Registered authenticated ohos-local-node MCP at %{public}s', mcpCfgPath);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'update mcp_config.json warn: %{public}s', JSON.stringify(e));
    }

    return scriptPath;
  }
}
