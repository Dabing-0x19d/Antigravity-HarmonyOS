import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'ConvStore';

export interface LocalConversationEntry {
  id: string;
  title: string;
  preview: string;
  stepCount: number;
  timeLabel: string;
  pinned: boolean;
}

/**
 * Reads Antigravity CLI's real local SQLite conversation index
 * (`<filesDir>/home/.gemini/antigravity-cli/conversation_summaries.db`)
 * directly via HarmonyOS API 18+ relationalStore `rootDir` read-only mode.
 *
 * Uses file + WAL mtime/size fingerprinting so unchanged polls cost ~0ms
 * without opening/closing RdbStore repeatedly.
 */
export class ConversationStoreService {
  private static cachedStamp: string = '';
  private static cachedList: Array<LocalConversationEntry> = [];

  private static computeDbStamp(dbFile: string): string {
    try {
      const st = fileIo.statSync(dbFile);
      let walPart = '0_0';
      const walFile = `${dbFile}-wal`;
      try {
        if (fileIo.accessSync(walFile)) {
          const wst = fileIo.statSync(walFile);
          walPart = `${wst.mtime}_${wst.size}`;
        }
      } catch (_e) {
        // ignore missing wal
      }
      return `${st.mtime}_${st.size}_${walPart}`;
    } catch (_e) {
      return '';
    }
  }

  static invalidateCache(): void {
    ConversationStoreService.cachedStamp = '';
  }

  static async loadConversations(
    context: common.UIAbilityContext,
    forceRefresh: boolean = false
  ): Promise<Array<LocalConversationEntry>> {
    const dbDir = `${context.filesDir}/home/.gemini/antigravity-cli`;
    const dbFile = `${dbDir}/conversation_summaries.db`;
    try {
      if (!fileIo.accessSync(dbFile)) {
        ConversationStoreService.cachedStamp = '';
        ConversationStoreService.cachedList = [];
        return [];
      }
    } catch (_e) {
      return [];
    }

    const stamp = ConversationStoreService.computeDbStamp(dbFile);
    if (!forceRefresh && stamp.length > 0 && stamp === ConversationStoreService.cachedStamp) {
      return ConversationStoreService.cachedList;
    }

    let store: relationalStore.RdbStore | undefined = undefined;
    try {
      const cfg: relationalStore.StoreConfig = {
        name: 'conversation_summaries.db',
        securityLevel: relationalStore.SecurityLevel.S1,
        rootDir: dbDir,
        customDir: '',
        isReadOnly: true
      };
      store = await relationalStore.getRdbStore(context, cfg);
      const sql =
        'SELECT conversation_id, title, preview, step_count, last_modified_time, pinned ' +
        'FROM conversation_summaries ' +
        'WHERE non_top_level = 0 AND killed = 0 ' +
        'ORDER BY pinned DESC, last_modified_time DESC ' +
        'LIMIT 80';
      const rs: relationalStore.ResultSet = await store.querySql(sql);
      const list: Array<LocalConversationEntry> = [];
      try {
        while (rs.goToNextRow()) {
          const id = rs.getString(0) || '';
          const rawTitle = (rs.getString(1) || '').trim();
          const rawPreview = (rs.getString(2) || '').trim();
          const stepCount = rs.getLong(3);
          const rawTime = rs.getString(4) || '';
          const pinned = rs.getLong(5) === 1;
          if (id.length === 0) {
            continue;
          }
          const displayTitle = rawTitle.length > 0
            ? rawTitle
            : (rawPreview.length > 0 ? rawPreview : '未命名对话');
          list.push({
            id: id,
            title: displayTitle.slice(0, 64),
            preview: rawPreview.slice(0, 80),
            stepCount: stepCount,
            timeLabel: ConversationStoreService.formatTimeLabel(rawTime, stepCount),
            pinned: pinned
          });
        }
      } finally {
        rs.close();
      }
      ConversationStoreService.cachedStamp = stamp;
      ConversationStoreService.cachedList = list;
      return list;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'loadConversations failed: %{public}s', JSON.stringify(e));
      return ConversationStoreService.cachedList;
    } finally {
      if (store !== undefined) {
        try {
          await store.close();
        } catch (_e) {
          // ignore
        }
      }
    }
  }

  private static formatTimeLabel(isoStr: string, stepCount: number): string {
    let datePart = '';
    try {
      const normalized = isoStr.replace(' ', 'T').replace(/\.\d+/, '');
      const d = new Date(normalized);
      if (!isNaN(d.getTime())) {
        const m = String(d.getMonth() + 1).padStart(2, '0');
        const day = String(d.getDate()).padStart(2, '0');
        const hh = String(d.getHours()).padStart(2, '0');
        const mm = String(d.getMinutes()).padStart(2, '0');
        datePart = `${m}-${day} ${hh}:${mm}`;
      }
    } catch (_e) {
      datePart = '';
    }
    if (datePart.length > 0 && stepCount > 0) {
      return `${datePart} · ${stepCount} 步`;
    }
    if (datePart.length > 0) {
      return datePart;
    }
    return stepCount > 0 ? `${stepCount} 步` : '';
  }
}
