import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'WorkspaceFolder';
const PREFS_NAME = 'agy_workspace_folders';
const KEY_DOWNLOAD_URI = 'download_folder_uri';
const KEY_PUBLIC_URIS = 'public_folder_uris';

export interface WorkspaceFolderEntry {
  kind: 'app' | 'download' | 'public';
  label: string;
  path: string;
  uri: string;
  active: boolean;
}

export class WorkspaceFolderService {
  static ensureAppWorkspace(filesDir: string): string {
    const dir = `${filesDir}/workspace`;
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'mkdir workspace warn: %{public}s', JSON.stringify(e));
    }
    return dir;
  }

  static async restoreAndActivateAll(
    context: common.UIAbilityContext
  ): Promise<Array<WorkspaceFolderEntry>> {
    const entries: Array<WorkspaceFolderEntry> = [];
    const appDir = WorkspaceFolderService.ensureAppWorkspace(context.filesDir);
    entries.push({
      kind: 'app',
      label: '应用工作区 (App Sandbox)',
      path: appDir,
      uri: '',
      active: true
    });

    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      const dlUri = (await store.get(KEY_DOWNLOAD_URI, '')) as string;
      const pubJson = (await store.get(KEY_PUBLIC_URIS, '[]')) as string;
      let pubUris: Array<string> = [];
      try {
        pubUris = JSON.parse(pubJson) as Array<string>;
      } catch (_e) {
        pubUris = [];
      }

      const canAuth = canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization');

      if (dlUri.length > 0) {
        const p = WorkspaceFolderService.uriToPathSafe(dlUri);
        if (p.length > 0) {
          let dlActive = false;
          if (canAuth) {
            try {
              await fileShare.activatePermission([{
                uri: dlUri,
                operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
              }]);
              dlActive = true;
            } catch (_err) {
              // DocumentPickerMode.DOWNLOAD folder is natively accessible without activatePermission
            }
          }
          if (!dlActive) {
            try {
              dlActive = fileIo.accessSync(p);
            } catch (_e) {
              dlActive = false;
            }
          }
          entries.push({
            kind: 'download',
            label: '公共下载目录 (文件管理/下载)',
            path: p,
            uri: dlUri,
            active: dlActive
          });
        }
      }

      for (let i = 0; i < pubUris.length; i++) {
        const uri = pubUris[i];
        const p = WorkspaceFolderService.uriToPathSafe(uri);
        if (p.length > 0) {
          let pubActive = false;
          if (canAuth) {
            try {
              await fileShare.activatePermission([{
                uri: uri,
                operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
              }]);
              pubActive = true;
            } catch (err) {
              hilog.warn(DOMAIN, TAG, 'activatePermission failed for %{public}s: %{public}s', p, JSON.stringify(err));
            }
          }
          if (!pubActive) {
            try {
              pubActive = fileIo.accessSync(p);
            } catch (_e) {
              pubActive = false;
            }
          }
          const segs = p.split('/').filter((s: string) => s.length > 0);
          const name = segs.length > 0 ? segs[segs.length - 1] : `公共目录 ${i + 1}`;
          entries.push({
            kind: 'public',
            label: `公共目录 · ${name}`,
            path: p,
            uri: uri,
            active: pubActive
          });
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'restoreAndActivateAll error: %{public}s', JSON.stringify(e));
    }

    return entries;
  }

  static async authorizeDownloadFolder(context: common.UIAbilityContext): Promise<string> {
    const saveOpts = new picker.DocumentSaveOptions();
    saveOpts.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
    const docPicker = new picker.DocumentViewPicker(context);
    const uris: Array<string> = await docPicker.save(saveOpts);
    if (!uris || uris.length === 0) {
      return '';
    }
    const uri = uris[0];
    await WorkspaceFolderService.persistAndActivateSingle(uri);

    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      await store.put(KEY_DOWNLOAD_URI, uri);
      await store.flush();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'save download uri prefs warn: %{public}s', JSON.stringify(e));
    }

    const posixPath = WorkspaceFolderService.uriToPathSafe(uri);
    hilog.info(DOMAIN, TAG, 'Download folder authorized: uri=%{public}s path=%{public}s', uri, posixPath);
    return posixPath;
  }

  static async pickAndPersistPublicFolder(context: common.UIAbilityContext): Promise<string> {
    const selectOpts = new picker.DocumentSelectOptions();
    selectOpts.selectMode = picker.DocumentSelectMode.FOLDER;
    const docPicker = new picker.DocumentViewPicker(context);
    const uris: Array<string> = await docPicker.select(selectOpts);
    if (!uris || uris.length === 0) {
      return '';
    }
    const uri = uris[0];
    await WorkspaceFolderService.persistAndActivateSingle(uri);

    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      const raw = (await store.get(KEY_PUBLIC_URIS, '[]')) as string;
      let list: Array<string> = [];
      try {
        list = JSON.parse(raw) as Array<string>;
      } catch (_e) {
        list = [];
      }
      if (!list.includes(uri)) {
        list.push(uri);
        await store.put(KEY_PUBLIC_URIS, JSON.stringify(list));
        await store.flush();
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'save public uri prefs warn: %{public}s', JSON.stringify(e));
    }

    const posixPath = WorkspaceFolderService.uriToPathSafe(uri);
    hilog.info(DOMAIN, TAG, 'Public folder authorized: uri=%{public}s path=%{public}s', uri, posixPath);
    return posixPath;
  }

  static async removeFolder(
    context: common.UIAbilityContext,
    entry: WorkspaceFolderEntry
  ): Promise<boolean> {
    if (entry.kind === 'app') {
      return false;
    }
    try {
      if (entry.uri.length > 0 &&
        canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
        try {
          await fileShare.revokePermission([{
            uri: entry.uri,
            operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
          }]);
        } catch (_err) {
          // ignore if already revoked
        }
      }
      const store = await preferences.getPreferences(context, PREFS_NAME);
      if (entry.kind === 'download') {
        await store.put(KEY_DOWNLOAD_URI, '');
      } else {
        const raw = (await store.get(KEY_PUBLIC_URIS, '[]')) as string;
        let list: Array<string> = [];
        try {
          list = JSON.parse(raw) as Array<string>;
        } catch (_e) {
          list = [];
        }
        const filtered = list.filter((u: string) => u !== entry.uri);
        await store.put(KEY_PUBLIC_URIS, JSON.stringify(filtered));
      }
      await store.flush();
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'removeFolder warn: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  static async reauthorizeFolder(
    context: common.UIAbilityContext,
    entry: WorkspaceFolderEntry
  ): Promise<string> {
    if (entry.kind === 'download') {
      return await WorkspaceFolderService.authorizeDownloadFolder(context);
    }
    if (entry.kind === 'public') {
      // Try activating first; if still inactive, let user re-select
      if (entry.uri.length > 0) {
        await WorkspaceFolderService.persistAndActivateSingle(entry.uri);
        try {
          if (fileIo.accessSync(entry.path)) {
            return entry.path;
          }
        } catch (_e) {
          // fall through to picker
        }
      }
      return await WorkspaceFolderService.pickAndPersistPublicFolder(context);
    }
    return entry.path;
  }

  private static async persistAndActivateSingle(uri: string): Promise<void> {
    if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
      return;
    }
    const policies: Array<fileShare.PolicyInfo> = [
      {
        uri: uri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
      }
    ];
    try {
      await fileShare.persistPermission(policies);
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'persistPermission warn code=%{public}d msg=%{public}s', err.code, err.message);
    }
    try {
      await fileShare.activatePermission(policies);
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'activatePermission warn code=%{public}d msg=%{public}s', err.code, err.message);
    }
  }

  private static uriToPathSafe(uri: string): string {
    try {
      return new fileUri.FileUri(uri).path;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'uriToPath failed for %{public}s: %{public}s', uri, JSON.stringify(e));
      return '';
    }
  }
}
