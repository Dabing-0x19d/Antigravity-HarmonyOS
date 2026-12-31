export const runProbe: (filesDir: string) => Promise<string>;
export const runAgyOnce: (filesDir: string, args: string[]) => Promise<string>;
export const startAgyHub: (filesDir: string, port: number, extraDirs?: string[]) => string;
export const startAgyHubAsync: (filesDir: string, port: number, extraDirs?: string[]) => Promise<string>;
export const stopAgyHub: () => string;
export const stopAgyHubAsync: () => Promise<string>;
export const getAgyHubStatus: (includeLog?: boolean) => string;
export const startNodeRuntime: (filesDir: string, port: number, scriptPath: string) => string;
export const startNodeRuntimeAsync: (filesDir: string, port: number, scriptPath: string) => Promise<string>;
export const stopNodeRuntime: () => string;
export const stopNodeRuntimeAsync: () => Promise<string>;
export const getNodeRuntimeStatus: (includeLog?: boolean) => string;
export const startNodeProxy: (
  filesDir: string,
  publicPort: number,
  scriptPath: string,
  keepAlive?: boolean
) => string;
export const setNodeKeepAlive: (keepAlive: boolean) => string;
export const startShellBroker: (filesDir: string, port: number) => string;
export const getLocalAuthToken: () => string;
export const stopAllRuntimes: () => string;
