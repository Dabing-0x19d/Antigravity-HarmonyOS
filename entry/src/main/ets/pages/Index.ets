import { common, ConfigurationConstant, OpenLinkOptions } from '@kit.AbilityKit';
import { AppStorageV2, LengthMetrics, SymbolGlyphModifier } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { inputMethod } from '@kit.IMEKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  HdsNavigation,
  HdsNavigationTitleMode,
  HdsSideBar,
  HdsTabs,
  HdsTabsController
} from '@kit.UIDesignKit';
import agyNative from 'libentry.so';
import {
  AGY_PREINIT_POWER_SAVER_JS,
  AGY_TAKEOVER_BOOTSTRAP_JS,
  WebUiStateSnapshot
} from '../bridge/AgyWebBridge';
import { MaterialManager, MaterialPresetMode } from '../common/MaterialManager';
import { WINDOW_ENV_KEY, WindowEnvState } from '../common/WindowEnvState';
import { AppSettingsData, AppSettingsService } from '../services/AppSettingsService';
import {
  ConversationStoreService,
  LocalConversationEntry
} from '../services/ConversationStoreService';
import {
  NODE_MCP_PORT,
  NodeRuntimeService,
  SHELL_BROKER_PORT
} from '../services/NodeRuntimeService';
import {
  WorkspaceFolderEntry,
  WorkspaceFolderService
} from '../services/WorkspaceFolderService';

const DOMAIN = 0x0000;
const TAG = 'AgyHdsTabsUI';
const HUB_PORT = 4400;

interface HubStatus {
  running: boolean;
  pid: number;
  port: number;
  ready: boolean;
  hubUrl: string;
  exitCode: number;
  exitSig: number;
  logVersion: number;
  log: string;
}

interface NodeStatus {
  running: boolean;
  pid: number;
  port: number;
  ready: boolean;
  proxyRunning: boolean;
  keepAlive: boolean;
  exitCode: number;
  exitSig: number;
  logVersion: number;
  log: string;
}

class AgyJsProxy {
  private readonly onState: (json: string) => void;
  private readonly onEditableTap: (allowed: boolean) => void;

  constructor(onState: (json: string) => void, onEditableTap: (allowed: boolean) => void) {
    this.onState = onState;
    this.onEditableTap = onEditableTap;
  }

  onStateUpdate(json: string): void {
    this.onState(json);
  }

  setEditableTap(allowed: boolean): void {
    this.onEditableTap(!!allowed);
  }
}

@Entry
@ComponentV2
struct Index {
  @Local env: WindowEnvState = AppStorageV2.connect(
    WindowEnvState,
    WINDOW_ENV_KEY,
    () => new WindowEnvState()
  ) as WindowEnvState;

  private readonly webController: webview.WebviewController = new webview.WebviewController();
  private readonly downloadDelegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  private readonly rootNavStack: NavPathStack = new NavPathStack();
  private readonly chatNavStack: NavPathStack = new NavPathStack();
  private readonly filesNavStack: NavPathStack = new NavPathStack();
  private readonly settingsNavStack: NavPathStack = new NavPathStack();
  private readonly tabsController: HdsTabsController = new HdsTabsController();
  private readonly sidebarScroller: Scroller = new Scroller();
  private readonly filesScroller: Scroller = new Scroller();
  private readonly settingsScroller: Scroller = new Scroller();

  private pollTimer: number = -1;
  private netConn: connection.NetConnection | undefined = undefined;
  private webLoaded: boolean = false;
  private webNeedsReloadOnResume: boolean = false;
  private webErrorRetryCount: number = 0;
  private controllerAttached: boolean = false;
  private userAllowsWebKeyboard: boolean = false;
  private userStoppedHub: boolean = false;
  private hubBusy: boolean = false;
  private webHasOverlay: boolean = false;
  private lastHubLogVersion: number = -1;
  private lastNodeLogVersion: number = -1;
  private jsProxy: AgyJsProxy | undefined = undefined;

  @Local currentTabIndex: number = 0; // 0: 对话, 1: 目录, 2: 设置
  @Local isShowSideBar: boolean = false;

  @Local hubReady: boolean = false;
  @Local hubRunning: boolean = false;
  @Local hubPid: number = -1;
  @Local hubUrl: string = '';
  @Local statusSubTitle: string = '正在拉起本地引擎...';
  @Local logText: string = '';

  @Local nodeReady: boolean = false;
  @Local nodeRunning: boolean = false;
  @Local nodeProxyRunning: boolean = false;
  @Local nodeKeepAlive: boolean = false;
  @Local nodePid: number = -1;
  @Local nodeLogText: string = '';

  @Local pageTitle: string = 'Antigravity';
  @Local activeConversationId: string = '';
  @Local webLoggedIn: boolean = false;
  @Local conversations: Array<LocalConversationEntry> = [];
  @Local searchKeyword: string = '';

  @Local folders: Array<WorkspaceFolderEntry> = [];
  @Local folderTip: string = '';

  @Local takeoverEnabled: boolean = true;
  @Local fontScale: number = 100;
  @Local materialPreset: MaterialPresetMode = MaterialPresetMode.ADAPTIVE;
  @Local colorModeChoice: number = 0; // 0: 跟随系统, 1: 深色, 2: 浅色
  @Local webDebugEnabled: boolean = false;
  @Local capabilityText: string = '';

  @Monitor('env.isDarkMode')
  onDarkModeChanged(): void {
    this.syncWebTheme();
  }

  @Monitor('env.widthBreakpoint')
  onLayoutBreakpointChanged(): void {
    this.isShowSideBar = this.env.useDesktopSideBar;
  }

  @Monitor('isShowSideBar')
  onSideBarVisibilityChanged(): void {
    if (this.isShowSideBar) {
      void this.refreshConversationsFromDb(false);
    }
  }

  @Monitor('env.isForeground')
  onForegroundChanged(): void {
    if (this.env.isForeground) {
      this.runBridgeCommand('window.__ohosAgy && window.__ohosAgy.setActive(true)');
      this.startPolling();
      this.syncLiveNetworkState();
      if (this.webNeedsReloadOnResume && this.controllerAttached && this.hubReady && this.hubUrl.length > 0) {
        this.webNeedsReloadOnResume = false;
        this.reloadHubUrl();
      }
      // Auto-recover hub if system killed it while backgrounded
      if (!this.userStoppedHub && !this.hubBusy) {
        try {
          const st = JSON.parse(agyNative.getAgyHubStatus(false)) as HubStatus;
          if (!st.running) {
            void this.launchHubAsync();
          }
        } catch (_e) {
          // ignore
        }
      }
      if (this.isShowSideBar) {
        void this.refreshConversationsFromDb(false);
      }
    } else {
      this.stopPolling();
      this.runBridgeCommand('window.__ohosAgy && window.__ohosAgy.setActive(false)');
    }
  }

  @Monitor('currentTabIndex')
  onTabIndexChanged(): void {
    if (this.currentTabIndex === 2) {
      // Immediately fetch latest logs when entering Settings tab
      this.pollOnce(true);
    }
  }

  private get accentHex(): string {
    return this.env.isDarkMode ? '#4C8DF6' : '#0A59F7';
  }

  onBackPress(): boolean {
    if (this.isShowSideBar && !this.env.useDesktopSideBar) {
      this.isShowSideBar = false;
      return true;
    }
    if (this.currentTabIndex !== 0) {
      this.switchTab(0);
      return true;
    }
    if (this.webHasOverlay) {
      this.webHasOverlay = false;
      this.runBridgeCommand('window.__ohosAgy && window.__ohosAgy.handleBackPress()');
      return true;
    }
    if (this.controllerAttached) {
      try {
        if (this.webController.accessBackward()) {
          this.webController.backward();
          return true;
        }
      } catch (_e) {
        // ignore
      }
    }
    return false;
  }

  aboutToAppear(): void {
    try {
      this.env.isDarkMode =
        this.getAbilityContext().config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (_e) {
      // ignore
    }
    this.isShowSideBar = this.env.useDesktopSideBar;
    MaterialManager.initialize();
    this.capabilityText = MaterialManager.getDeviceMaterialCapabilityText();
    this.jsProxy = new AgyJsProxy(
      (json: string) => {
        this.handleWebStateSnapshot(json);
      },
      (allowed: boolean) => {
        this.userAllowsWebKeyboard = allowed;
      }
    );
    this.setupDownloadDelegate();
    this.setupNetworkObserver();
    void this.initAllAndLaunch();
    this.startPolling();
  }

  aboutToDisappear(): void {
    this.stopPolling();
    this.teardownNetworkObserver();
  }

  private getAbilityContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().openToast({ message: msg }).catch(() => {});
    } catch (_e) {
      // ignore
    }
  }

  private persistSettings(): void {
    const data: AppSettingsData = {
      takeoverEnabled: this.takeoverEnabled,
      fontScale: this.fontScale,
      materialPreset: this.materialPreset,
      colorModeChoice: this.colorModeChoice,
      nodeKeepAlive: this.nodeKeepAlive
    };
    void AppSettingsService.save(this.getAbilityContext(), data);
  }

  private setupNetworkObserver(): void {
    try {
      const nc = connection.createNetConnection();
      this.netConn = nc;
      nc.register((err) => {
        if (err) {
          hilog.warn(DOMAIN, TAG, 'netConn register warn: %{public}s', JSON.stringify(err));
        }
      });
      nc.on('netAvailable', () => {
        this.pushNetworkOnlineToWeb(true);
      });
      nc.on('netLost', () => {
        this.syncLiveNetworkState();
      });
      nc.on('netUnavailable', () => {
        this.pushNetworkOnlineToWeb(false);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setupNetworkObserver warn: %{public}s', JSON.stringify(e));
    }
  }

  private teardownNetworkObserver(): void {
    if (this.netConn) {
      try {
        this.netConn.unregister(() => {});
      } catch (_e) {
        // ignore
      }
      this.netConn = undefined;
    }
  }

  private syncLiveNetworkState(): void {
    let hasNet = true;
    try {
      hasNet = connection.hasDefaultNetSync();
    } catch (_e) {
      hasNet = true;
    }
    this.pushNetworkOnlineToWeb(hasNet);
  }

  private pushNetworkOnlineToWeb(online: boolean): void {
    const lit = online ? 'true' : 'false';
    this.runBridgeCommand(
      `window.__ohosNetOnline = ${lit}; if (window.__ohosAgy && window.__ohosAgy.setNetworkOnline) { window.__ohosAgy.setNetworkOnline(${lit}); }`
    );
  }

  private setupDownloadDelegate(): void {
    this.downloadDelegate.onBeforeDownload((item: webview.WebDownloadItem) => {
      try {
        const ctx = this.getAbilityContext();
        const rawName = (item.getSuggestedFileName() || `download_${Date.now()}`).replace(/[\/\\:*?"<>|]/g, '_');
        let targetDir = `${ctx.filesDir}/workspace/downloads`;
        // Prefer user-authorized public Download folder if active so files appear in HarmonyOS Files app
        const dlFolder = this.folders.find((f: WorkspaceFolderEntry) => f.kind === 'download' && f.active);
        if (dlFolder && dlFolder.path.length > 0) {
          targetDir = dlFolder.path;
        } else {
          try {
            if (!fileIo.accessSync(targetDir)) {
              fileIo.mkdirSync(targetDir, true);
            }
          } catch (_e) {
            // ignore
          }
        }
        const fullPath = `${targetDir}/${rawName}`;
        item.start(fullPath);
        this.showToast(`开始下载: ${rawName}`);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'onBeforeDownload error: %{public}s', JSON.stringify(e));
      }
    });
    this.downloadDelegate.onDownloadFinish((item: webview.WebDownloadItem) => {
      const name = item.getSuggestedFileName() || item.getFullPath();
      this.showToast(`下载完成: ${name}`);
    });
    this.downloadDelegate.onDownloadFailed((item: webview.WebDownloadItem) => {
      this.showToast(`下载失败 (code=${item.getLastErrorCode()})`);
    });
  }

  private handleWebFileSelector(event: OnShowFileSelectorEvent): void {
    const result = event.result;
    const selector = event.fileSelector;
    const acceptTypes: Array<string> = selector.getAcceptType() || [];
    const mode = selector.getMode();
    const allowMultiple = mode === FileSelectorMode.FileOpenMultipleMode;

    const wantsMediaOnly = acceptTypes.length > 0 &&
      acceptTypes.every((t: string) => {
        const low = t.toLowerCase();
        return low.startsWith('image/') || low.startsWith('video/') ||
          low === '.png' || low === '.jpg' || low === '.jpeg' || low === '.webp' || low === '.gif';
      });

    if (wantsMediaOnly) {
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
      opts.maxSelectNumber = allowMultiple ? 9 : 1;
      photoPicker.select(opts).then((res: photoAccessHelper.PhotoSelectResult) => {
        result.handleFileList(res.photoUris || []);
      }).catch((e: Object) => {
        hilog.warn(DOMAIN, TAG, 'PhotoViewPicker error: %{public}s', JSON.stringify(e));
        result.handleFileList([]);
      });
      return;
    }

    try {
      const docPicker = new picker.DocumentViewPicker(this.getAbilityContext());
      const docOpts = new picker.DocumentSelectOptions();
      docOpts.maxSelectNumber = allowMultiple ? 9 : 1;
      docPicker.select(docOpts).then((uris: Array<string>) => {
        result.handleFileList(uris || []);
      }).catch((e: Object) => {
        hilog.warn(DOMAIN, TAG, 'DocumentViewPicker error: %{public}s', JSON.stringify(e));
        result.handleFileList([]);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'handleWebFileSelector error: %{public}s', JSON.stringify(e));
      result.handleFileList([]);
    }
  }

  private handleWebRenderExited(): void {
    hilog.warn(DOMAIN, TAG, 'ArkWeb render process exited; scheduling recovery');
    this.webLoaded = false;
    this.webHasOverlay = false;
    if (this.env.isForeground && this.controllerAttached && this.hubReady && this.hubUrl.length > 0) {
      this.showToast('页面渲染进程已自动恢复');
      setTimeout(() => {
        this.reloadHubUrl();
      }, 300);
    } else {
      this.webNeedsReloadOnResume = true;
    }
  }

  private async initAllAndLaunch(): Promise<void> {
    const ctx = this.getAbilityContext();
    try {
      const saved = await AppSettingsService.load(ctx);
      this.takeoverEnabled = saved.takeoverEnabled;
      this.fontScale = saved.fontScale;
      this.materialPreset = saved.materialPreset;
      this.nodeKeepAlive = saved.nodeKeepAlive;
      this.applyColorModeChoice(saved.colorModeChoice, false);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'load settings warn: %{public}s', JSON.stringify(e));
    }

    try {
      this.folders = await WorkspaceFolderService.restoreAndActivateAll(ctx);
      this.conversations = await ConversationStoreService.loadConversations(ctx, false);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'initFolders warn: %{public}s', JSON.stringify(e));
    }

    this.launchNodeProxy();
    await this.launchHubAsync();
  }

  private launchNodeProxy(): void {
    try {
      const ctx = this.getAbilityContext();
      const brokerRes = agyNative.startShellBroker(ctx.filesDir, SHELL_BROKER_PORT);
      hilog.info(DOMAIN, TAG, 'startShellBroker: %{public}s', brokerRes);
      const authToken = agyNative.getLocalAuthToken();
      const scriptPath = NodeRuntimeService.ensureScriptAndMcpConfig(ctx, authToken);
      const res = agyNative.startNodeProxy(ctx.filesDir, NODE_MCP_PORT, scriptPath, this.nodeKeepAlive);
      hilog.info(DOMAIN, TAG, 'startNodeProxy: %{public}s', res);
      if (res.startsWith('ERR')) {
        this.nodeLogText = res;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'launchNodeProxy warn: %{public}s', JSON.stringify(e));
    }
  }

  private async restartNodeRuntimeAsync(): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      const authToken = agyNative.getLocalAuthToken();
      const scriptPath = NodeRuntimeService.ensureScriptAndMcpConfig(ctx, authToken);
      const res = await agyNative.startNodeRuntimeAsync(ctx.filesDir, NODE_MCP_PORT, scriptPath);
      hilog.info(DOMAIN, TAG, 'startNodeRuntimeAsync: %{public}s', res);
      if (res.startsWith('ERR')) {
        this.nodeLogText = res;
      } else {
        this.showToast('Node 24 运行时已启动');
      }
      this.pollOnce(true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'restartNodeRuntimeAsync warn: %{public}s', JSON.stringify(e));
    }
  }

  private async stopNodeRuntimeAsync(): Promise<void> {
    try {
      await agyNative.stopNodeRuntimeAsync();
      this.showToast('Node 24 已停止，已释放内存');
      this.pollOnce(true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stopNodeRuntimeAsync warn: %{public}s', JSON.stringify(e));
    }
  }

  private async refreshConversationsFromDb(force: boolean = false): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      const rows = await ConversationStoreService.loadConversations(ctx, force);
      this.conversations = rows;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'refreshConversationsFromDb warn: %{public}s', JSON.stringify(e));
    }
  }

  private toggleConversationSideBar(): void {
    this.dismissSoftKeyboard();
    const next = !this.isShowSideBar;
    this.isShowSideBar = next;
    if (next) {
      void this.refreshConversationsFromDb(false);
    }
  }

  private openConversation(item: LocalConversationEntry): void {
    this.dismissSoftKeyboard();
    this.activeConversationId = item.id;
    this.pageTitle = item.title;
    const safeId = JSON.stringify(item.id);
    this.runBridgeCommand(`window.__ohosAgy && window.__ohosAgy.openConversationById(${safeId})`);
    this.switchTab(0);
    if (!this.env.useDesktopSideBar) {
      this.isShowSideBar = false;
    }
  }

  private startNewConversation(): void {
    this.dismissSoftKeyboard();
    this.activeConversationId = '';
    this.pageTitle = 'Antigravity';
    this.runBridgeCommand('window.__ohosAgy && window.__ohosAgy.newChat()');
    this.switchTab(0);
    if (!this.env.useDesktopSideBar) {
      this.isShowSideBar = false;
    }
  }

  private getExtraPublicDirs(): Array<string> {
    const dirs: Array<string> = [];
    for (let i = 0; i < this.folders.length; i++) {
      const f = this.folders[i];
      if (f.kind !== 'app' && f.active && f.path.length > 0) {
        dirs.push(f.path);
      }
    }
    return dirs;
  }

  private async launchHubAsync(): Promise<void> {
    if (this.hubBusy) {
      return;
    }
    this.hubBusy = true;
    this.userStoppedHub = false;
    this.webLoaded = false;
    this.webErrorRetryCount = 0;
    this.hubReady = false;
    this.hubUrl = '';
    this.lastHubLogVersion = -1;
    this.statusSubTitle = '正在启动本地 AGY 引擎...';
    this.startPolling();
    try {
      const ctx = this.getAbilityContext();
      const extraDirs = this.getExtraPublicDirs();
      const res = await agyNative.startAgyHubAsync(ctx.filesDir, HUB_PORT, extraDirs);
      hilog.info(DOMAIN, TAG, 'startAgyHubAsync (extraDirs=%{public}d): %{public}s', extraDirs.length, res);
      if (res.startsWith('ERR')) {
        this.statusSubTitle = res;
        this.logText = res;
      }
    } catch (e) {
      this.statusSubTitle = `启动失败: ${JSON.stringify(e)}`;
    } finally {
      this.hubBusy = false;
    }
  }

  private async stopHubAsync(): Promise<void> {
    if (this.hubBusy) {
      return;
    }
    this.hubBusy = true;
    this.userStoppedHub = true;
    this.statusSubTitle = '正在停止本地引擎...';
    try {
      await agyNative.stopAgyHubAsync();
      this.hubReady = false;
      this.hubRunning = false;
      this.statusSubTitle = '引擎已手动停止';
      this.showToast('本地 AGY 引擎已停止');
    } finally {
      this.hubBusy = false;
    }
  }

  private dismissSoftKeyboard(): void {
    this.userAllowsWebKeyboard = false;
    this.runBridgeCommand('window.__ohosAgy && window.__ohosAgy.blurActive()');
    try {
      inputMethod.getController().stopInputSession().catch(() => {});
    } catch (_e) {
      // ignore
    }
  }

  private switchTab(index: number): void {
    const clamped = Math.max(0, Math.min(2, index));
    if (clamped !== this.currentTabIndex) {
      this.dismissSoftKeyboard();
    }
    this.currentTabIndex = clamped;
    if (!this.env.useDesktopSideBar) {
      this.tabsController.changeIndex(clamped);
    }
  }

  private async handleAuthorizeDownloadFolder(): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      const path = await WorkspaceFolderService.authorizeDownloadFolder(ctx);
      if (path.length > 0) {
        this.folders = await WorkspaceFolderService.restoreAndActivateAll(ctx);
        this.folderTip = `已授权并挂载公共下载目录: ${path}`;
        void this.launchHubAsync();
      }
    } catch (e) {
      this.folderTip = `授权公共下载目录失败: ${JSON.stringify(e)}`;
    }
  }

  private async handlePickPublicFolder(): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      const path = await WorkspaceFolderService.pickAndPersistPublicFolder(ctx);
      if (path.length > 0) {
        this.folders = await WorkspaceFolderService.restoreAndActivateAll(ctx);
        this.folderTip = `已持久化挂载公共目录: ${path}`;
        void this.launchHubAsync();
      }
    } catch (e) {
      this.folderTip = `选择公共目录失败: ${JSON.stringify(e)}`;
    }
  }

  private async handleReauthorizeFolder(entry: WorkspaceFolderEntry): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      const path = await WorkspaceFolderService.reauthorizeFolder(ctx, entry);
      this.folders = await WorkspaceFolderService.restoreAndActivateAll(ctx);
      if (path.length > 0) {
        this.folderTip = `已重新激活目录权限: ${path}`;
        void this.launchHubAsync();
      }
    } catch (e) {
      this.folderTip = `重新授权失败: ${JSON.stringify(e)}`;
    }
  }

  private async handleRemoveFolder(entry: WorkspaceFolderEntry): Promise<void> {
    try {
      const ctx = this.getAbilityContext();
      const ok = await WorkspaceFolderService.removeFolder(ctx, entry);
      if (ok) {
        this.folders = await WorkspaceFolderService.restoreAndActivateAll(ctx);
        this.folderTip = `已移除挂载目录: ${entry.label}`;
        void this.launchHubAsync();
      }
    } catch (e) {
      this.folderTip = `移除目录失败: ${JSON.stringify(e)}`;
    }
  }

  private applyColorModeChoice(choice: number, shouldPersist: boolean = true): void {
    this.colorModeChoice = choice;
    try {
      const appCtx = this.getAbilityContext().getApplicationContext();
      if (choice === 0) {
        appCtx.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
      } else if (choice === 1) {
        appCtx.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
        this.env.isDarkMode = true;
      } else {
        appCtx.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
        this.env.isDarkMode = false;
      }
      this.syncWebTheme();
      if (shouldPersist) {
        this.persistSettings();
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setColorMode failed: %{public}s', JSON.stringify(e));
    }
  }

  private buildHubUrlWithTheme(rawUrl: string): string {
    const themeParam = this.env.isDarkMode ? 'dark' : 'light';
    const hashIdx = rawUrl.indexOf('#');
    const base = hashIdx >= 0 ? rawUrl.substring(0, hashIdx) : rawUrl;
    const hash = hashIdx >= 0 ? rawUrl.substring(hashIdx) : '';
    const sep = base.includes('?') ? '&' : '?';
    return `${base}${sep}defaultThemeMode=system&hostTheme=${themeParam}${hash}`;
  }

  private syncWebTheme(): void {
    if (!this.controllerAttached) {
      return;
    }
    const darkLiteral = this.env.isDarkMode ? 'true' : 'false';
    this.runBridgeCommand(
      `window.__ohosAgyDark = ${darkLiteral}; if (window.__ohosAgy && window.__ohosAgy.setTheme) { window.__ohosAgy.setTheme(${darkLiteral}); }`
    );
  }

  private reloadHubUrl(): void {
    if (!this.controllerAttached || this.hubUrl.length === 0) {
      return;
    }
    this.webLoaded = true;
    try {
      this.webController.loadUrl(this.buildHubUrlWithTheme(this.hubUrl));
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadUrl failed: %{public}s', JSON.stringify(e));
    }
  }

  private tryLoadHubUrl(): void {
    if (!this.hubReady || this.hubUrl.length === 0 || !this.controllerAttached) {
      return;
    }
    if (!this.webLoaded) {
      this.reloadHubUrl();
    }
  }

  private injectTakeoverScript(): void {
    if (!this.controllerAttached) {
      return;
    }
    const darkLiteral = this.env.isDarkMode ? 'true' : 'false';
    let hasNet = true;
    try {
      hasNet = connection.hasDefaultNetSync();
    } catch (_e) {
      hasNet = true;
    }
    const netLiteral = hasNet ? 'true' : 'false';
    try {
      this.webController.runJavaScript(`window.__ohosAgyDark = ${darkLiteral}; window.__ohosNetOnline = ${netLiteral};`);
      this.webController.runJavaScript(AGY_TAKEOVER_BOOTSTRAP_JS);
      this.webController.runJavaScript(
        `if (window.__ohosAgy) { window.__ohosAgy.setTheme(${darkLiteral}); window.__ohosAgy.setNetworkOnline(${netLiteral}); window.__ohosAgy.setTakeoverMode(${this.takeoverEnabled ? 'true' : 'false'}); window.__ohosAgy.setFontScale(${this.fontScale}); window.__ohosAgy.setActive(${this.env.isForeground ? 'true' : 'false'}); }`
      );
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'injectTakeoverScript failed: %{public}s', JSON.stringify(e));
    }
  }

  private handleToggleAuxPanel(): void {
    if (!this.controllerAttached) {
      return;
    }
    try {
      this.webController.runJavaScript('window.__ohosAgy ? window.__ohosAgy.toggleRightPanel() : false')
        .then((res: string) => {
          if (res !== 'true') {
            this.showToast('当前为新对话，进入具体会话后可打开辅助面板');
          }
        })
        .catch(() => {});
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'handleToggleAuxPanel failed: %{public}s', JSON.stringify(e));
    }
  }

  private runBridgeCommand(jsExpr: string): void {
    if (!this.controllerAttached) {
      return;
    }
    try {
      this.webController.runJavaScript(jsExpr);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'runBridgeCommand failed: %{public}s', JSON.stringify(e));
    }
  }

  private handleWebStateSnapshot(rawJson: string): void {
    try {
      const snap = JSON.parse(rawJson) as WebUiStateSnapshot;
      this.webHasOverlay = !!snap.hasOverlay || !!snap.inSettings;
      if (snap.activeId && snap.activeId.length > 0) {
        const changed = this.activeConversationId !== snap.activeId;
        this.activeConversationId = snap.activeId;
        const matched = this.conversations.find((c: LocalConversationEntry) => c.id === snap.activeId);
        if (matched && matched.title.length > 0) {
          this.pageTitle = matched.title;
        } else if (changed) {
          void this.refreshConversationsFromDb(false);
        }
      } else if (snap.title && snap.title.length > 0 && snap.title !== 'Antigravity') {
        this.pageTitle = snap.title;
      }
      this.webLoggedIn = !!snap.loggedIn;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'parse web snapshot failed: %{public}s', JSON.stringify(e));
    }
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private pollOnce(forceLogs: boolean = false): void {
    try {
      const st = JSON.parse(agyNative.getAgyHubStatus(false)) as HubStatus;
      if (this.hubRunning !== st.running) {
        this.hubRunning = st.running;
      }
      if (this.hubPid !== st.pid) {
        this.hubPid = st.pid;
      }
      // Only fetch heavy 64KB log string when Settings tab is visible and logVersion changed
      if ((this.currentTabIndex === 2 || forceLogs) && st.logVersion !== this.lastHubLogVersion) {
        const fullSt = JSON.parse(agyNative.getAgyHubStatus(true)) as HubStatus;
        this.lastHubLogVersion = fullSt.logVersion;
        if (fullSt.log !== this.logText) {
          this.logText = fullSt.log;
        }
      }
      if (st.ready && st.hubUrl.length > 0) {
        const wasReady = this.hubReady;
        if (!this.hubReady) {
          this.hubReady = true;
        }
        if (this.hubUrl !== st.hubUrl) {
          this.hubUrl = st.hubUrl;
        }
        const sub = `本地原生 · PID ${st.pid}`;
        if (this.statusSubTitle !== sub) {
          this.statusSubTitle = sub;
        }
        this.tryLoadHubUrl();
        if (!wasReady && this.pollTimer >= 0) {
          clearInterval(this.pollTimer);
          this.pollTimer = setInterval(() => this.pollOnce(false), 5000);
        }
      } else if (st.running) {
        this.hubReady = false;
        this.statusSubTitle = `正在装载引擎 · PID ${st.pid}`;
      } else {
        this.hubReady = false;
        this.statusSubTitle = this.userStoppedHub
          ? '引擎已手动停止'
          : `引擎已退出 (code=${st.exitCode} sig=${st.exitSig})`;
      }

      const nst = JSON.parse(agyNative.getNodeRuntimeStatus(false)) as NodeStatus;
      if (this.nodeRunning !== nst.running) {
        this.nodeRunning = nst.running;
      }
      if (this.nodeReady !== nst.ready) {
        this.nodeReady = nst.ready;
      }
      if (this.nodeProxyRunning !== nst.proxyRunning) {
        this.nodeProxyRunning = nst.proxyRunning;
      }
      if (this.nodePid !== nst.pid) {
        this.nodePid = nst.pid;
      }
      if ((this.currentTabIndex === 2 || forceLogs) && nst.logVersion !== this.lastNodeLogVersion) {
        const fullNode = JSON.parse(agyNative.getNodeRuntimeStatus(true)) as NodeStatus;
        this.lastNodeLogVersion = fullNode.logVersion;
        if (fullNode.log !== this.nodeLogText) {
          this.nodeLogText = fullNode.log;
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'poll error: %{public}s', JSON.stringify(e));
    }
  }

  private startPolling(): void {
    if (!this.env.isForeground) {
      return;
    }
    this.stopPolling();
    this.pollOnce(false);
    const intervalMs = this.hubReady ? 5000 : 500;
    this.pollTimer = setInterval(() => this.pollOnce(false), intervalMs);
  }

  private isExternalOAuthUrl(url: string): boolean {
    return url.startsWith('https://accounts.google.com/') ||
      url.startsWith('https://accounts.youtube.com/') ||
      url.startsWith('https://oauth2.googleapis.com/');
  }

  private openExternalUrl(url: string): void {
    try {
      const ctx = this.getAbilityContext();
      const opts: OpenLinkOptions = { appLinkingOnly: false };
      ctx.openLink(url, opts).catch((err: Object) => {
        hilog.error(DOMAIN, TAG, 'openLink failed: %{public}s', JSON.stringify(err));
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'openExternalUrl exception: %{public}s', JSON.stringify(e));
    }
  }

  private copyText(text: string, tip?: string): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setDataSync(data);
      if (tip) {
        this.folderTip = tip;
      }
      this.showToast('已复制到剪贴板');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'copyText failed: %{public}s', JSON.stringify(e));
    }
  }

  private filteredConversations(): Array<LocalConversationEntry> {
    const q = this.searchKeyword.trim().toLowerCase();
    if (q.length === 0) {
      return this.conversations;
    }
    return this.conversations.filter((c: LocalConversationEntry) =>
      c.title.toLowerCase().includes(q) || c.preview.toLowerCase().includes(q)
    );
  }

  private tabStyle(normalSym: Resource, selectedSym: Resource, title: string): BottomTabBarStyle {
    return BottomTabBarStyle.of(
      {
        normal: new SymbolGlyphModifier(normalSym).fontColor([$r('app.color.icon_secondary')]),
        selected: new SymbolGlyphModifier(selectedSym).fontColor([this.accentHex])
      },
      title
    ).labelStyle({
      selectedColor: this.accentHex
    });
  }

  private getNodeStatusBadgeText(): string {
    if (this.nodeReady) {
      return `PID ${this.nodePid}`;
    }
    if (this.nodeRunning) {
      return '启动中';
    }
    if (this.nodeProxyRunning && !this.nodeKeepAlive) {
      return '按需待命';
    }
    return '已停止';
  }

  private getNodeStatusBadgeColor(): string {
    if (this.nodeReady) {
      return '#4CAF50';
    }
    if (this.nodeProxyRunning && !this.nodeKeepAlive) {
      return '#4C8DF6';
    }
    return this.nodeRunning ? '#FFC107' : '#F44336';
  }

  // ==================== TAB 0: CENTER CHAT (ArkWeb ONLY) ====================
  @Builder
  private chatTabPageBuilder() {
    HdsNavigation(this.chatNavStack) {
      Stack() {
        Web({ src: 'about:blank', controller: this.webController })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .fileAccess(true)
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          .mixedMode(MixedMode.All)
          .javaScriptOnDocumentStart([
            { script: AGY_PREINIT_POWER_SAVER_JS, scriptRules: ['*'] }
          ])
          .defaultFocus(false)
          .keyboardAvoidMode(WebKeyboardAvoidMode.OVERLAYS_CONTENT)
          .darkMode(this.env.isDarkMode ? WebDarkMode.On : WebDarkMode.Off)
          .forceDarkAccess(false)
          .backgroundColor($r('app.color.page_bg'))
          .javaScriptProxy({
            object: this.jsProxy as Object,
            name: '__ohosAgyBridge',
            methodList: ['onStateUpdate', 'setEditableTap'],
            controller: this.webController
          })
          .width('100%')
          .height('100%')
          .onInterceptKeyboardAttach((keyboardCallbackInfo) => {
            const option: WebKeyboardOptions = {
              useSystemKeyboard: true
            };
            if (this.currentTabIndex !== 0 || !this.userAllowsWebKeyboard) {
              option.useSystemKeyboard = false;
              try {
                keyboardCallbackInfo?.controller?.close();
              } catch (_e) {
                // ignore
              }
              return option;
            }
            return option;
          })
          .onControllerAttached(() => {
            this.controllerAttached = true;
            try {
              this.webController.setDownloadDelegate(this.downloadDelegate);
            } catch (e) {
              hilog.warn(DOMAIN, TAG, 'setDownloadDelegate warn: %{public}s', JSON.stringify(e));
            }
            this.tryLoadHubUrl();
          })
          .onPageBegin(() => {
            this.userAllowsWebKeyboard = false;
            this.injectTakeoverScript();
          })
          .onPageEnd(() => {
            this.webErrorRetryCount = 0;
            this.injectTakeoverScript();
          })
          .onShowFileSelector((event: OnShowFileSelectorEvent): boolean => {
            this.handleWebFileSelector(event);
            return true;
          })
          .onPermissionRequest((event: OnPermissionRequestEvent) => {
            try {
              const req = event.request;
              const origin = req.getOrigin();
              if (origin.startsWith('http://localhost:') || origin.startsWith('http://127.0.0.1:')) {
                req.grant(req.getAccessibleResource());
              } else {
                req.deny();
              }
            } catch (_e) {
              // ignore
            }
          })
          .onRenderExited((_event: OnRenderExitedEvent) => {
            this.handleWebRenderExited();
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            try {
              if (event.request.isMainFrame()) {
                const url = event.request.getRequestUrl();
                const code = event.error.getErrorCode();
                hilog.warn(DOMAIN, TAG, 'Web mainFrame error code=%{public}d url=%{public}s', code, url);
                if (this.hubReady && this.hubUrl.length > 0 && this.webErrorRetryCount < 2 &&
                  (url.startsWith('http://localhost:') || url.startsWith('http://127.0.0.1:'))) {
                  this.webErrorRetryCount++;
                  setTimeout(() => {
                    if (this.controllerAttached && this.hubReady && this.hubUrl.length > 0) {
                      this.reloadHubUrl();
                    }
                  }, 800);
                }
              }
            } catch (_e) {
              // ignore
            }
          })
          .onWindowNew((event) => {
            if (event) {
              const targetUrl = event.targetUrl;
              if (targetUrl && targetUrl.startsWith('http')) {
                this.openExternalUrl(targetUrl);
              }
              event.handler.setWebController(null);
            }
          })
          .onLoadIntercept((event) => {
            if (!event) {
              return false;
            }
            const url = event.data.getRequestUrl();
            if (this.isExternalOAuthUrl(url)) {
              this.openExternalUrl(url);
              return true;
            }
            return false;
          })

        if (!this.hubReady) {
          Column({ space: 14 }) {
            LoadingProgress()
              .width(44)
              .height(44)
              .color($r('app.color.accent_blue'))
            Text(this.statusSubTitle)
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Row({ space: 10 }) {
              if (!this.hubRunning) {
                Button('重新启动')
                  .fontSize(13)
                  .height(34)
                  .backgroundColor($r('app.color.accent_blue'))
                  .fontColor('#FFFFFF')
                  .onClick(() => {
                    void this.launchHubAsync();
                  })
              }
              Button('查看启动日志')
                .fontSize(13)
                .height(34)
                .backgroundColor($r('app.color.card_bg'))
                .fontColor($r('app.color.text_primary'))
                .onClick(() => this.switchTab(2))
            }
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.page_bg'))
        }
      }
      .width('100%')
      .height('100%')
      .padding({
        top: this.env.topAvoidPadding,
        bottom: this.env.keyboardHeightVp > 0 ? this.env.keyboardHeightVp : this.env.scrollBottomReserve
      })
      .backgroundColor($r('app.color.page_bg'))
    }
    .mode(NavigationMode.Stack)
    .titleMode(HdsNavigationTitleMode.MINI)
    .hideBackButton(this.env.useDesktopSideBar)
    .backgroundColor($r('app.color.page_bg'))
    .titleBar({
      avoidLayoutSafeArea: true,
      padding: {
        start: LengthMetrics.vp(this.env.horizontalPadding),
        end: LengthMetrics.vp(this.env.effectiveTitleEndPadding)
      },
      style: MaterialManager.hdsTitleBarStyle(this.materialPreset),
      content: {
        backIcon: {
          icon: $r('sys.symbol.open_sidebar'),
          label: '会话侧栏',
          action: () => {
            this.toggleConversationSideBar();
          }
        },
        title: {
          mainTitle: this.pageTitle,
          subTitle: this.hubReady ? '本地原生运行' : this.statusSubTitle
        },
        menu: {
          value: [
            {
              content: {
                icon: $r('sys.symbol.plus'),
                label: '新建对话',
                action: () => {
                  this.startNewConversation();
                }
              }
            },
            {
              content: {
                icon: $r('sys.symbol.rectangle_split_2x1'),
                label: '辅助面板',
                action: () => {
                  this.handleToggleAuxPanel();
                }
              }
            }
          ]
        }
      }
    })
    .width('100%')
    .height(LayoutPolicy.matchParent)
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }

  // ==================== TAB 1: NATIVE HDS WORKSPACE & PUBLIC FOLDERS ====================
  @Builder
  private filesTabPageBuilder() {
    HdsNavigation(this.filesNavStack) {
      Scroll(this.filesScroller) {
        Column({ space: 14 }) {
          Column({ space: 12 }) {
            Text('挂载给本地 AGY 的文件夹')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .width('100%')

            Text('应用沙箱工作区默认可用；开启公共下载目录或选择任意公共文件夹后，用户可直接在鸿蒙「文件管理」读写，AGY 通过 --add-dir 同步访问且重启自动激活权限。')
              .fontSize(12)
              .lineHeight(18)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')

            Row({ space: 10 }) {
              Button('开启公共下载目录')
                .fontSize(13)
                .height(40)
                .layoutWeight(1)
                .backgroundColor('#2E6F40')
                .fontColor('#FFFFFF')
                .onClick(() => {
                  void this.handleAuthorizeDownloadFolder();
                })
              Button('挂载任意公共目录')
                .fontSize(13)
                .height(40)
                .layoutWeight(1)
                .backgroundColor($r('app.color.accent_blue'))
                .fontColor('#FFFFFF')
                .onClick(() => {
                  void this.handlePickPublicFolder();
                })
            }
            .width('100%')

            if (this.folderTip.length > 0) {
              Text(this.folderTip)
                .fontSize(12)
                .fontColor('#4CAF50')
                .width('100%')
            }
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.card_bg'))

          Column({ space: 10 }) {
            Text(`已挂载目录 (${this.folders.length})`)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .padding({ left: 4 })

            ForEach(this.folders, (f: WorkspaceFolderEntry) => {
              Column({ space: 10 }) {
                Row({ space: 12 }) {
                  SymbolGlyph(f.kind === 'app' ? $r('sys.symbol.folder_fill') : $r('sys.symbol.folder'))
                    .fontSize(22)
                    .fontColor([f.kind === 'app' ? this.accentHex : (f.active ? '#4CAF50' : '#FFC107')])
                  Column({ space: 4 }) {
                    Row({ space: 6 }) {
                      Text(f.label)
                        .fontSize(15)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.text_primary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(f.active ? '已激活' : '待重新授权')
                        .fontSize(10)
                        .fontColor(f.active ? '#4CAF50' : '#FFC107')
                    }
                    Text(f.path)
                      .fontSize(11)
                      .fontFamily('monospace')
                      .fontColor($r('app.color.text_secondary'))
                      .maxLines(3)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                }
                .width('100%')

                Row({ space: 8 }) {
                  Button('复制路径')
                    .fontSize(12)
                    .height(30)
                    .padding({ left: 12, right: 12 })
                    .backgroundColor($r('app.color.card_elevated_bg'))
                    .fontColor($r('app.color.text_primary'))
                    .onClick(() => {
                      this.copyText(f.path, `已复制路径: ${f.path}`);
                    })

                  if (f.kind !== 'app' && !f.active) {
                    Button('重新授权')
                      .fontSize(12)
                      .height(30)
                      .padding({ left: 12, right: 12 })
                      .backgroundColor($r('app.color.accent_blue'))
                      .fontColor('#FFFFFF')
                      .onClick(() => {
                        void this.handleReauthorizeFolder(f);
                      })
                  }

                  if (f.kind !== 'app') {
                    Button('移除')
                      .fontSize(12)
                      .height(30)
                      .padding({ left: 12, right: 12 })
                      .backgroundColor('#6E2323')
                      .fontColor('#FFFFFF')
                      .onClick(() => {
                        void this.handleRemoveFolder(f);
                      })
                  }
                }
                .width('100%')
                .justifyContent(FlexAlign.End)
              }
              .width('100%')
              .padding(14)
              .borderRadius(18)
              .backgroundColor($r('app.color.card_bg'))
            }, (f: WorkspaceFolderEntry) => `${f.kind}_${f.path}_${f.active}`)
          }
          .width('100%')
        }
        .width('100%')
        .padding({
          top: this.env.topAvoidPadding + 14,
          bottom: Math.max(this.env.scrollBottomReserve + 16, this.env.keyboardHeightVp + 16),
          left: this.env.horizontalPadding,
          right: this.env.horizontalPadding
        })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .backgroundColor($r('app.color.page_bg'))
    }
    .mode(NavigationMode.Stack)
    .titleMode(HdsNavigationTitleMode.MINI)
    .hideBackButton(true)
    .backgroundColor($r('app.color.page_bg'))
    .titleBar({
      avoidLayoutSafeArea: true,
      padding: {
        start: LengthMetrics.vp(this.env.horizontalPadding),
        end: LengthMetrics.vp(this.env.effectiveTitleEndPadding)
      },
      style: MaterialManager.hdsTitleBarStyle(this.materialPreset),
      content: {
        title: {
          mainTitle: '工作区目录',
          subTitle: '应用沙箱 + 公共文件夹'
        }
      }
    })
    .bindToScrollable([this.filesScroller])
    .width('100%')
    .height(LayoutPolicy.matchParent)
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }

  // ==================== TAB 2: NATIVE HDS SETTINGS & ENGINE ====================
  @Builder
  private settingsTabPageBuilder() {
    HdsNavigation(this.settingsNavStack) {
      Scroll(this.settingsScroller) {
        Column({ space: 14 }) {
          // Local Engine Card
          Column({ space: 12 }) {
            Row() {
              Column({ space: 3 }) {
                Text('本地 AGY 原生引擎')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
                Text('ARM64 原生直跑 · 进程组与父亡回收已启用')
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Row({ space: 6 }) {
                Row()
                  .width(8)
                  .height(8)
                  .borderRadius(4)
                  .backgroundColor(this.hubReady ? '#4CAF50' : (this.hubRunning ? '#FFC107' : '#F44336'))
                Text(this.hubReady ? `PID ${this.hubPid}` : '未就绪')
                  .fontSize(12)
                  .fontColor(this.hubReady ? '#4CAF50' : '#FFC107')
              }
            }
            .width('100%')

            Row({ space: 10 }) {
              Button('刷新对话页')
                .fontSize(13)
                .height(38)
                .layoutWeight(1)
                .backgroundColor($r('app.color.card_elevated_bg'))
                .fontColor($r('app.color.text_primary'))
                .onClick(() => {
                  if (this.hubReady && this.hubUrl.length > 0) {
                    this.reloadHubUrl();
                  }
                  this.switchTab(0);
                })
              Button('重启引擎')
                .fontSize(13)
                .height(38)
                .layoutWeight(1)
                .backgroundColor($r('app.color.accent_blue'))
                .fontColor('#FFFFFF')
                .onClick(() => {
                  void this.launchHubAsync();
                })
              Button('停止')
                .fontSize(13)
                .height(38)
                .backgroundColor('#6E2323')
                .fontColor('#FFFFFF')
                .onClick(() => {
                  void this.stopHubAsync();
                })
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.card_bg'))

          // Local Node.js v24 Full Runtime (MCP) Card
          Column({ space: 12 }) {
            Row() {
              Column({ space: 3 }) {
                Text('本地 Node.js v24 MCP 运行时')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
                Text(`Token 鉴权已开启 · ${this.nodeKeepAlive ? '常驻内存' : '按需懒启动（空闲5分钟自动释放）'}`)
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Row({ space: 6 }) {
                Row()
                  .width(8)
                  .height(8)
                  .borderRadius(4)
                  .backgroundColor(this.getNodeStatusBadgeColor())
                Text(this.getNodeStatusBadgeText())
                  .fontSize(12)
                  .fontColor(this.getNodeStatusBadgeColor())
              }
            }
            .width('100%')

            Row() {
              Column({ space: 2 }) {
                Text('Node 24 常驻内存')
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                Text('关闭时仅在调用 MCP 工具时拉起，闲置自动释放 ~120MB 内存')
                  .fontSize(11)
                  .fontColor($r('app.color.text_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.nodeKeepAlive })
                .selectedColor($r('app.color.accent_blue'))
                .onChange((isOn: boolean) => {
                  this.nodeKeepAlive = isOn;
                  agyNative.setNodeKeepAlive(isOn);
                  this.persistSettings();
                  this.pollOnce(true);
                })
            }
            .width('100%')

            Row({ space: 10 }) {
              Button(this.nodeRunning ? '重启 Node MCP' : '立即拉起 Node')
                .fontSize(13)
                .height(36)
                .layoutWeight(1)
                .backgroundColor($r('app.color.accent_blue'))
                .fontColor('#FFFFFF')
                .onClick(() => {
                  void this.restartNodeRuntimeAsync();
                })
              Button('释放内存')
                .fontSize(13)
                .height(36)
                .backgroundColor('#6E2323')
                .fontColor('#FFFFFF')
                .onClick(() => {
                  void this.stopNodeRuntimeAsync();
                })
            }
            .width('100%')

            if (this.nodeLogText.length > 0) {
              Text(this.nodeLogText)
                .fontSize(11)
                .fontFamily('monospace')
                .fontColor('#80DEEA')
                .width('100%')
                .padding(10)
                .borderRadius(12)
                .backgroundColor('#090A0D')
                .copyOption(CopyOptions.LocalDevice)
            }
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.card_bg'))

          // HarmonyOS API 26 HDS Material & Theme Card
          Column({ space: 12 }) {
            Row() {
              Text('鸿蒙 HDS 材质与外观')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
              Text(this.capabilityText)
                .fontSize(11)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')

            Row({ space: 8 }) {
              ForEach([
                [MaterialPresetMode.ADAPTIVE, '自适应'],
                [MaterialPresetMode.EXQUISITE, '精致光感'],
                [MaterialPresetMode.GENTLE, '柔和'],
                [MaterialPresetMode.OFF, '关闭']
              ], (item: [MaterialPresetMode, string]) => {
                Button(item[1])
                  .fontSize(12)
                  .height(32)
                  .padding({ left: 4, right: 4 })
                  .layoutWeight(1)
                  .backgroundColor(this.materialPreset === item[0]
                    ? $r('app.color.accent_blue')
                    : $r('app.color.card_elevated_bg'))
                  .fontColor(this.materialPreset === item[0] ? '#FFFFFF' : $r('app.color.text_primary'))
                  .onClick(() => {
                    this.materialPreset = item[0];
                    this.persistSettings();
                  })
              }, (item: [MaterialPresetMode, string]) => item[0])
            }
            .width('100%')

            Divider().color($r('app.color.divider_color'))

            Row({ space: 8 }) {
              Text('外观主题')
                .fontSize(14)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
              ForEach([[0, '跟随系统'], [1, '深色'], [2, '浅色']], (opt: [number, string]) => {
                Button(opt[1])
                  .fontSize(12)
                  .height(30)
                  .padding({ left: 10, right: 10 })
                  .backgroundColor(this.colorModeChoice === opt[0]
                    ? $r('app.color.accent_blue')
                    : $r('app.color.card_elevated_bg'))
                  .fontColor(this.colorModeChoice === opt[0] ? '#FFFFFF' : $r('app.color.text_primary'))
                  .onClick(() => this.applyColorModeChoice(opt[0], true))
              }, (opt: [number, string]) => opt[0].toString())
            }
            .width('100%')

            Divider().color($r('app.color.divider_color'))

            Row() {
              Column({ space: 2 }) {
                Text('仅对话区 ArkWeb 接管')
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                Text('隐藏 WebUI 桌面顶栏与左侧挤扁侧栏')
                  .fontSize(11)
                  .fontColor($r('app.color.text_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.takeoverEnabled })
                .selectedColor($r('app.color.accent_blue'))
                .onChange((isOn: boolean) => {
                  this.takeoverEnabled = isOn;
                  this.persistSettings();
                  this.runBridgeCommand(
                    `window.__ohosAgy && window.__ohosAgy.setTakeoverMode(${isOn ? 'true' : 'false'})`
                  );
                })
            }
            .width('100%')

            Row({ space: 8 }) {
              Text('对话字号')
                .fontSize(14)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
              ForEach([90, 100, 110, 120], (pct: number) => {
                Button(`${pct}%`)
                  .fontSize(12)
                  .height(30)
                  .padding({ left: 10, right: 10 })
                  .backgroundColor(this.fontScale === pct
                    ? $r('app.color.accent_blue')
                    : $r('app.color.card_elevated_bg'))
                  .fontColor(this.fontScale === pct ? '#FFFFFF' : $r('app.color.text_primary'))
                  .onClick(() => {
                    this.fontScale = pct;
                    this.persistSettings();
                    this.runBridgeCommand(`window.__ohosAgy && window.__ohosAgy.setFontScale(${pct})`);
                  })
              }, (pct: number) => pct.toString())
            }
            .width('100%')

            Row() {
              Column({ space: 2 }) {
                Text('WebView DevTools 调试')
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                Text('默认关闭以减少内存与监听开销，排错时可临时开启')
                  .fontSize(11)
                  .fontColor($r('app.color.text_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.webDebugEnabled })
                .selectedColor($r('app.color.accent_blue'))
                .onChange((isOn: boolean) => {
                  this.webDebugEnabled = isOn;
                  try {
                    webview.WebviewController.setWebDebuggingAccess(isOn);
                  } catch (e) {
                    hilog.warn(DOMAIN, TAG, 'setWebDebuggingAccess warn: %{public}s', JSON.stringify(e));
                  }
                })
            }
            .width('100%')

            Button('打开 Antigravity 账号 / MCP / 模型设置')
              .fontSize(13)
              .height(38)
              .width('100%')
              .backgroundColor($r('app.color.card_elevated_bg'))
              .fontColor($r('app.color.text_primary'))
              .onClick(() => {
                this.runBridgeCommand('window.__ohosAgy && window.__ohosAgy.openSettings()');
                this.switchTab(0);
              })
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.card_bg'))

          // Live Engine Log Card
          Column({ space: 10 }) {
            Row() {
              Text('实时引擎日志')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
              Button('复制')
                .fontSize(12)
                .height(28)
                .padding({ left: 10, right: 10 })
                .backgroundColor($r('app.color.card_elevated_bg'))
                .fontColor($r('app.color.text_primary'))
                .onClick(() => this.copyText(this.logText))
            }
            .width('100%')

            Text(this.logText.length > 0 ? this.logText : '暂无输出日志')
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor('#B2FF59')
              .width('100%')
              .padding(10)
              .borderRadius(12)
              .backgroundColor('#090A0D')
              .copyOption(CopyOptions.LocalDevice)
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.card_bg'))
        }
        .width('100%')
        .padding({
          top: this.env.topAvoidPadding + 14,
          bottom: Math.max(this.env.scrollBottomReserve + 16, this.env.keyboardHeightVp + 16),
          left: this.env.horizontalPadding,
          right: this.env.horizontalPadding
        })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .backgroundColor($r('app.color.page_bg'))
    }
    .mode(NavigationMode.Stack)
    .titleMode(HdsNavigationTitleMode.MINI)
    .hideBackButton(true)
    .backgroundColor($r('app.color.page_bg'))
    .titleBar({
      avoidLayoutSafeArea: true,
      padding: {
        start: LengthMetrics.vp(this.env.horizontalPadding),
        end: LengthMetrics.vp(this.env.effectiveTitleEndPadding)
      },
      style: MaterialManager.hdsTitleBarStyle(this.materialPreset),
      content: {
        title: {
          mainTitle: '设置与引擎',
          subTitle: 'API 26 HDS 原生体验'
        }
      }
    })
    .bindToScrollable([this.settingsScroller])
    .width('100%')
    .height(LayoutPolicy.matchParent)
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }

  @Builder
  private activePageBuilder(tabIndex: number) {
    if (tabIndex === 0) {
      this.chatTabPageBuilder();
    } else if (tabIndex === 1) {
      this.filesTabPageBuilder();
    } else {
      this.settingsTabPageBuilder();
    }
  }

  // ==================== NATIVE HDS SIDEBAR (TAKES OVER AGY LEFT SIDEBAR) ====================
  @Builder
  private conversationSidePanelBuilder() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('Antigravity')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text(`本地会话 · ${this.conversations.length} 条`)
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(16)
            .fontColor([$r('app.color.text_primary')])
        }
        .width(34)
        .height(34)
        .backgroundColor($r('app.color.card_bg'))
        .onClick(() => {
          void this.refreshConversationsFromDb(true);
        })

        if (!this.env.useDesktopSideBar) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.close_sidebar'))
              .fontSize(16)
              .fontColor([$r('app.color.text_primary')])
          }
          .width(34)
          .height(34)
          .backgroundColor($r('app.color.card_bg'))
          .onClick(() => {
            this.isShowSideBar = false;
          })
        }
      }
      .width('100%')
      .padding({
        left: 16,
        right: 16,
        top: (this.env.topInsetVp > 0 ? this.env.topInsetVp : 38) + 12
      })

      Column() {
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.plus'))
              .fontSize(16)
              .fontColor(['#FFFFFF'])
            Text('新建对话')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
          }
        }
        .width('100%')
        .height(40)
        .backgroundColor($r('app.color.accent_blue'))
        .visualEffect(MaterialManager.pointLightSourceEffect(
          this.materialPreset !== MaterialPresetMode.OFF,
          false,
          this.accentHex
        ))
        .onClick(() => {
          this.startNewConversation();
        })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })

      // Search box: defaultFocus(false) prevents auto-pop on drawer open, tapping opens IME immediately
      Column() {
        Search({ value: this.searchKeyword, placeholder: '搜索历史会话' })
          .width('100%')
          .height(38)
          .defaultFocus(false)
          .backgroundColor($r('app.color.card_bg'))
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_secondary'))
          .onChange((v: string) => {
            this.searchKeyword = v;
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })

      Scroll(this.sidebarScroller) {
        Column({ space: 6 }) {
          if (this.filteredConversations().length === 0) {
            Column({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.message'))
                .fontSize(28)
                .fontColor([$r('app.color.icon_secondary')])
              Text(this.conversations.length === 0 ? '暂无历史会话，发起一次对话即可记录' : '无匹配会话')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .padding({ top: 36, bottom: 36, left: 12, right: 12 })
          } else {
            ForEach(this.filteredConversations(), (item: LocalConversationEntry) => {
              Row({ space: 10 }) {
                SymbolGlyph(item.id === this.activeConversationId
                  ? $r('sys.symbol.message_fill')
                  : $r('sys.symbol.message'))
                  .fontSize(18)
                  .fontColor([item.id === this.activeConversationId
                    ? this.accentHex
                    : $r('app.color.icon_secondary')])
                Column({ space: 2 }) {
                  Text(item.title)
                    .fontSize(14)
                    .fontWeight(item.id === this.activeConversationId ? FontWeight.Medium : FontWeight.Regular)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (item.timeLabel.length > 0) {
                    Text(item.timeLabel)
                      .fontSize(11)
                      .fontColor($r('app.color.text_secondary'))
                      .maxLines(1)
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .borderRadius(14)
              .backgroundColor(item.id === this.activeConversationId
                ? $r('app.color.card_bg')
                : Color.Transparent)
              .onClick(() => {
                this.openConversation(item);
              })
            }, (item: LocalConversationEntry) => `${item.id}_${item.title}_${item.stepCount}`)
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, bottom: 12 })
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)

      Divider()
        .color($r('app.color.divider_color'))
        .margin({ left: 16, right: 16 })

      Row({ space: 8 }) {
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(14)
              .fontColor([$r('app.color.text_primary')])
            Text('工作区')
              .fontSize(12)
              .fontColor($r('app.color.text_primary'))
          }
        }
        .height(34)
        .layoutWeight(1)
        .backgroundColor($r('app.color.card_bg'))
        .onClick(() => {
          this.switchTab(1);
          if (!this.env.useDesktopSideBar) {
            this.isShowSideBar = false;
          }
        })

        Button({ type: ButtonType.Capsule }) {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(14)
              .fontColor([$r('app.color.text_primary')])
            Text('设置')
              .fontSize(12)
              .fontColor($r('app.color.text_primary'))
          }
        }
        .height(34)
        .layoutWeight(1)
        .backgroundColor($r('app.color.card_bg'))
        .onClick(() => {
          this.switchTab(2);
          if (!this.env.useDesktopSideBar) {
            this.isShowSideBar = false;
          }
        })
      }
      .width('100%')
      .padding({
        left: 16,
        right: 16,
        bottom: (this.env.bottomInsetVp > 0 ? this.env.bottomInsetVp : 20) + 12
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.sidebar_bg'))
  }

  @Builder
  private hdsTabsShellBuilder() {
    HdsTabs({
      controller: this.tabsController,
      index: this.currentTabIndex
    }) {
      TabContent() {
        this.chatTabPageBuilder();
      }
      .tabBar(this.tabStyle($r('sys.symbol.message'), $r('sys.symbol.message_fill'), '对话'))

      TabContent() {
        this.filesTabPageBuilder();
      }
      .tabBar(this.tabStyle($r('sys.symbol.folder'), $r('sys.symbol.folder_fill'), '目录'))

      TabContent() {
        this.settingsTabPageBuilder();
      }
      .tabBar(this.tabStyle($r('sys.symbol.gearshape'), $r('sys.symbol.gearshape_fill'), '设置'))
    }
    .scrollable(false)
    .animationDuration(this.env.isAnimationReduced ? 0 : 240)
    .barOverlap(true)
    .vertical(false)
    .barPosition(BarPosition.End)
    .barFloatingStyle({
      barBottomMargin: this.env.floatingTabBottomMargin,
      lightColor: this.accentHex,
      gradientMask: { maskColor: Color.Transparent, maskHeight: 0 },
      adaptToHandedness: true,
      systemMaterialEffect: MaterialManager.hdsEffectParams(this.materialPreset)
    })
    .clip(false)
    .onChange((idx: number) => {
      if (idx !== this.currentTabIndex) {
        this.dismissSoftKeyboard();
      }
      this.currentTabIndex = idx;
    })
    .width('100%')
    .height(LayoutPolicy.matchParent)
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }

  @Builder
  private mainContentAreaBuilder() {
    if (this.env.useDesktopSideBar) {
      this.activePageBuilder(this.currentTabIndex);
    } else {
      HdsNavigation(this.rootNavStack) {
        this.hdsTabsShellBuilder();
      }
      .mode(NavigationMode.Stack)
      .hideTitleBar(true)
      .hideToolBar(true)
      .width('100%')
      .height(LayoutPolicy.matchParent)
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
    }
  }

  build() {
    Stack() {
      HdsSideBar({
        isShowSideBar: this.isShowSideBar!!,
        sideBarWidth: this.env.useDesktopSideBar ? 280 : 300,
        minSideBarWidth: 260,
        maxSideBarWidth: 340,
        minContentWidth: 320,
        autoHide: false,
        contentAreaMask: !this.env.useDesktopSideBar,
        sideBarColor: $r('app.color.sidebar_bg'),
        contentColor: $r('app.color.page_bg'),
        isSideBarBlur: true,
        sideBarContainerType: this.env.useDesktopSideBar
          ? SideBarContainerType.Embed
          : SideBarContainerType.Overlay,
        sideBarPanelBuilder: () => {
          this.conversationSidePanelBuilder();
        },
        contentPanelBuilder: () => {
          this.mainContentAreaBuilder();
        }
      })
    }
    .width('100%')
    .height(LayoutPolicy.matchParent)
    .backgroundColor($r('app.color.page_bg'))
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }
}
