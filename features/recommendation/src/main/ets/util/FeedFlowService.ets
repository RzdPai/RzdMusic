/*
 * Copyright (c) 2026 RzdPai
 *
 * 「刷歌」数据流服务（原 `NowPlayingFeedPage` 的数据侧，整块搬出来）。
 *
 * ★★★ 2026-12-12（用户："现在就听整个已经是一坨屎山…无界做的非常好"）：
 *   字节码实证：**无界没有独立 feed 页**，第 2 个页签（「刷歌」）承载的就是 `PlayerPage`。
 *   ⇒ 本仓也把"刷歌"从独立页面改成**播放页的一种形态**，队列/续拉这些数据职责搬到这里：
 *     · `ensureSeeded()`：队列不是"刷歌自己的"就按榜单铺一批（不打开播放器）；
 *     · `ensureMore()`：快到底时追加下一批（`OnlinePlayUtil.appendQueue`）；
 *     · `playAt(index)`：切到第 N 首（队列就是这份时走 `PlaybackIntentState`）。
 *   推荐算法/榜单来源**一字未改**（`pickFeatureBoardId('newSongs', …)` + `lxLeaderboard`）。
 */

import { AppStorageV2 } from '@kit.ArkUI';
import { AppStorageKeys, Logger, MusicAppState, MusicStoreService, PlaybackIntentState } from 'musicbasic';
import { lxLeaderboard, OnlinePlayUtil } from 'player';
import type { LXSearchResult, LXSearchSong } from 'player';
import { pickFeatureBoardId } from './RecommendDataUtil';

const TAG: string = 'RzdFeedFlow';
/** 一批取多少（与旧 feed 页第一页同量级）。 */
const BATCH_LIMIT: number = 30;
/** 剩余不足这个数就续拉。 */
const PREFETCH_REMAIN: number = 6;

/** 「刷歌」数据流（全静态，无 UI）。 */
export class FeedFlowService {
  /** 是否正在取数（防重入）。 */
  private static fetching: boolean = false;
  /** 已取到第几页（榜单页码，1 起）。 */
  private static page: number = 1;
  /** 到底了（不再续拉）。 */
  private static exhausted: boolean = false;

  /** 当前刷歌队列（顺序 = 播放队列顺序）；用于"点哪首"的下标判据。 */
  private static songs: LXSearchSong[] = [];

  /**
   * 保证队列可用：队列为空 / 不是刷歌的 ⇒ 铺第一批（`openPlayer=false`，不弹播放页）。
   * @param appState 全局状态
   * @param uiContext UI 上下文
   */
  public static async ensureSeeded(appState: MusicAppState, uiContext: UIContext): Promise<void> {
    if (FeedFlowService.songs.length > 0 && appState.playQueue.length > 0) {
      return;
    }
    await FeedFlowService.fetchBatch(appState, uiContext, true);
  }

  /**
   * 续拉：队列剩余不足 {@link PREFETCH_REMAIN} 时追加下一批。
   * @param appState 全局状态
   * @param uiContext UI 上下文
   * @param index 当前播到第几首
   */
  public static async ensureMore(appState: MusicAppState, uiContext: UIContext,
    index: number): Promise<void> {
    if (FeedFlowService.exhausted || FeedFlowService.fetching) {
      return;
    }
    const remain: number = FeedFlowService.songs.length - index;
    if (remain > PREFETCH_REMAIN) {
      return;
    }
    await FeedFlowService.fetchBatch(appState, uiContext, false);
  }

  /**
   * 切到第 `index` 首。
   * @param appState 全局状态
   * @param index 队列下标
   * @param uiContext UI 上下文
   */
  public static playAt(appState: MusicAppState, index: number, uiContext: UIContext): void {
    if (FeedFlowService.songs.length === 0) {
      return;
    }
    const target: number = index < 0 || index >= FeedFlowService.songs.length ? 0 : index;
    if (appState.playQueue.length === FeedFlowService.songs.length &&
      FeedFlowService.queueMatches(appState)) {
      // 队列就是刷歌这一份 ⇒ 只切当前曲（不重建队列、不打开播放器）
      const intent: PlaybackIntentState = AppStorageV2.connect(PlaybackIntentState, AppStorageKeys.PLAYBACK_INTENT_STATE, () => new PlaybackIntentState())!;
      intent.pendingPlaySongId = -1;
      intent.pendingQueueIndex = target;
      intent.openPlayerUi = false;
      intent.requestVersion++;
      appState.markFeedQueue();
      Logger.info(TAG, `switch idx=${target} v=${intent.requestVersion}`);
      return;
    }
    void OnlinePlayUtil.playList(appState, FeedFlowService.songs, target, uiContext, false);
    appState.markFeedQueue();
    Logger.info(TAG, `playList idx=${target} n=${FeedFlowService.songs.length}`);
  }

  /** 队列是否与刷歌这份完全一致（长度 + 逐项身份）。 */
  private static queueMatches(appState: MusicAppState): boolean {
    if (appState.playQueue.length !== FeedFlowService.songs.length) {
      return false;
    }
    for (let i: number = 0; i < FeedFlowService.songs.length; i++) {
      const s = FeedFlowService.songs[i];
      const q = appState.playQueue[i];
      if (q.source !== s.source || q.songId !== s.songId) {
        return false;
      }
    }
    return true;
  }

  /** 取一批并（首次替换 / 之后追加）写进队列。 */
  private static async fetchBatch(appState: MusicAppState, uiContext: UIContext,
    replace: boolean): Promise<void> {
    if (FeedFlowService.fetching) {
      return;
    }
    FeedFlowService.fetching = true;
    try {
      const src: string = FeedFlowService.serviceSource();
      const boardId: string = pickFeatureBoardId('newSongs', src);
      if (boardId.length === 0) {
        FeedFlowService.exhausted = true;
        Logger.warn(TAG, `no board for src=${src}`);
        return;
      }
      const page: number = replace ? 1 : FeedFlowService.page + 1;
      const res: LXSearchResult = await lxLeaderboard(boardId, page, BATCH_LIMIT);
      const rows: LXSearchSong[] = res.list;
      if (rows.length === 0) {
        FeedFlowService.exhausted = true;
        Logger.info(TAG, `page ${page} empty -> exhausted`);
        return;
      }
      FeedFlowService.page = page;
      if (replace) {
        FeedFlowService.songs = rows.slice(0);
        await OnlinePlayUtil.playList(appState, FeedFlowService.songs, 0, uiContext, false);
        appState.markFeedQueue();
        Logger.info(TAG, `seeded n=${FeedFlowService.songs.length} board=${boardId} page=${page}`);
      } else {
        const added: number = OnlinePlayUtil.appendQueue(appState, rows);
        FeedFlowService.songs = FeedFlowService.songs.concat(rows);
        appState.markFeedQueue();
        Logger.info(TAG, `append add=${added} total=${FeedFlowService.songs.length} page=${page}`);
      }
    } catch (e) {
      FeedFlowService.exhausted = true;
      Logger.error(TAG, `fetch fail: ${(e as Error).message}`);
    } finally {
      FeedFlowService.fetching = false;
    }
  }

  /** 当前平台（沿用"我的"里的当前音源）。 */
  private static serviceSource(): string {
    try {
      const s: string = MusicStoreService.getInstance().getActiveSource();
      return s.length > 0 ? s : 'tx';
    } catch (e) {
      return 'tx';
    }
  }
}
