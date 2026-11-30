/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */


import { AppStorageV2, UIContext } from '@kit.ArkUI';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { image } from '@kit.ImageKit';
import { effectKit } from '@kit.ArkGraphics2D';
import { AppStorageKeys, HomeSourceState, Logger, MusicAppState, MusicStoreService, PlaybackIntentState, getAppRuntime } from 'musicbasic';
import { AccountService, ColorConversion, LXSearchSong, MediaService, OnlinePlayUtil } from 'player';
import type { LoginSession, PlatformAccount } from 'player';
import { RecommendSongUiDataSource } from '../model/RecommendSongUiDataSource';import {
  RecommendBoardUi,
  RecommendCardUi,
  RecommendCategoryTabUi,
  RecommendChartUi,
  RecommendHeroCardUi,
  RecommendPlazaPlaylistUi,
  RecommendPrivateSongUi,
  RecommendSingerUi
} from '../model/RecommendUiModels';
import { RecommendDataUtil } from '../util/RecommendDataUtil';
import { BoardData, CategoryGroup, MusicDataService, pickDedicatedBoardName, PlaylistData, PlaylistPage } from '../util/MusicDataService';

/** 歌单广场排障统一 TAG：`hdc shell hilog | findstr RzdPlazaNet` 一把抓完。 */
const PLAZA_DOMAIN: number = 0x0000;
const PLAZA_TAG: string = 'RzdPlazaNet';

/**
 * View model for the recommendation home: hero banners, playlists, private songs, and category chips.
 * State is observable via ArkUI {@code @ObservedV2} for UI binding.
 */
@ObservedV2
export class RecommendViewModel {
  private playbackIntent: PlaybackIntentState =
    AppStorageV2.connect(PlaybackIntentState, AppStorageKeys.PLAYBACK_INTENT_STATE, () => new PlaybackIntentState())!;
  private appState: MusicAppState =
    AppStorageV2.connect(MusicAppState, AppStorageKeys.MUSIC_APP_STATE, () => new MusicAppState())!;
  /**
   * 最近一次创建实例的静态交点。
   *
   * 首页（RecommendPage）持有自己的实例，而「每日30首」列表页是另一个页面 ——
   * 它要显示的就是首页这份推荐列表，所以通过这个交点复用同一个实例，
   * 避免为了传一个 VM 去改路由参数类型。
   */
  private static latest: RecommendViewModel | undefined = undefined;

  /** @returns 当前是否有在播曲目（首页「现在就听」卡用）。 */
  public hasCurrentSong(): boolean {
    return this.appState.getCurrentSongItem() !== undefined;
  }

  /** 打开全屏播放页（首页「现在就听」卡用）。 */
  public openPlayer(): void {
    this.appState.isShowPlay = true;
  }

  /** @returns 首页正在使用的那份实例（尚未创建时返回 undefined）。 */
  public static current(): RecommendViewModel | undefined {
    return RecommendViewModel.latest;
  }

  /**
   * 「每日30首」的四宫格是否可以显示真实封面。
   *
   * 首页列表封面是异步补进来的，**补完之前不渲染四宫格** —— 否则会先闪四张纯色块。
   * 补完（或确认拿不到）后置 true。
   */
  @Trace public dailySongsReady: boolean = false;
  /**
   * 首页数据是否已经**真正装完**（网络结果都回来、封面也补过）。
   *
   * ★ 2026-11-28（用户："首页还是有个大加载"）：`homeLoaded` 已经改成"一进函数就放行"，
   *   所以它不能再用来判断"是不是还在等数据"。这个标记专门给"空态 vs 占位"用：
   *   为 false 且列表为空 ⇒ 显示**占位**；为 true 且仍为空 ⇒ 才是真的没数据。
   */
  @Trace public homeDataSettled: boolean = false;

  /**
   * 「新歌推荐 / 精选推荐」两张榜单卡的四宫格封面（键 = 卡片标识 `newSongs` / `picked`）。
   *
   * 这两张卡现在各自指向**所属平台的新歌榜 / 热歌榜**（见
   * {@link RecommendDataUtil.loadFeatureBoardSongsAsync}），所以卡面拼图必须来自
   * **各自的榜单**，不能再用首页推荐列表前 4 首。
   *
   * ⚠️ **不是 `@Trace`**：它只被 {@link refreshFeatureHeroCards} 组装卡片时读一次，
   *    读完就烘进 `heroCards`（那个才是 `@Trace`）。给它加 `@Trace` 反而会在写入时
   *    触发一次多余的整块重绘，而那时卡片还没重算 ⇒ 白闪一帧。
   */
  private featureBoardCovers: Record<string, string[]> = {};

  constructor() {
    RecommendViewModel.latest = this;
  }
  /** Home recommendation source selected in settings ('qq'|'kg'|'wy'). */
  private homeSourceState: HomeSourceState =
    AppStorageV2.connect(HomeSourceState, AppStorageKeys.HOME_SOURCE_STATE, () => new HomeSourceState())!;

  /** Hero banner cards shown in the horizontal carousel. */
  @Trace public heroCards: RecommendHeroCardUi[] = [];
  /** “For you�?recommendation playlist cards. */
  @Trace public recommendItems: RecommendCardUi[] = [];
  /** Private-songs section list items (display model). */
  @Trace public privateSongDisplayList: RecommendPrivateSongUi[] = [];
  /** Lazy list data source backed by the private song display list. */
  @Trace public privateSongDataSource: RecommendSongUiDataSource = new RecommendSongUiDataSource([]);
  /** Category chip tabs (title and selected/unselected icons). */
  @Trace public categoryTabItems: RecommendCategoryTabUi[] = [];
  /** Index of the selected category chip in the category tab items array. */
  @Trace public selectedCategoryIndex: number = 0;
  /** Search query string reserved for future search integration. */
  @Trace public searchQuery: string = '';
  /**
   * 「现在就听」卡的背景色（由当前封面异步取色，空串表示用兜底色）。
   *
   * **只在首页装配时算一次**，之后不随换歌自动变（用户要求「不要每次自动刷新」）。
   */
  @Trace public nowPlayingTint: string = '';
  /**
   * 「现在就听」卡是否已定稿。
   *
   * 定稿后封面与背景色**不再随换歌变化**（用户要求「不要每次自动刷新」）。
   */
  private nowPlayingTrap: boolean = false;

  /** 把「现在就听」卡定稿（之后不再自动刷新）。 */
  public lockNowPlayingCard(): void {
    this.nowPlayingTrap = true;
  }

  /**
   * 「现在就听」卡显示的封面。
   *
   * 与 `nowPlayingTint` 同一次装配定下来，**不再跟着在播歌曲实时变**。
   * 之前封面用 `currentSongCover()` 实时读，而取色是装配时算的 ——
   * 于是换歌后卡片会变成"上一次的封面配旧的背景色"，看着就是"显示的还不是当前这首"。
   */
  @Trace public nowPlayingCoverUrl: string = '';
  /** 已经取过色的封面地址（避免同一张封面反复下载解码）。 */
  private tintedCoverUrl: string = '';
  /** Singer chart rows for the singer category content (empty until loaded). */
  @Trace public singerList: RecommendSingerUi[] = [];
  /** Full toplist rows for the chart category content (empty until loaded). */
  @Trace public chartList: RecommendChartUi[] = [];
  /** True while the category content list is being fetched. */
  @Trace public categoryLoading: boolean = false;
  /** True once the initial home data (banners, cards, private songs) has finished loading. */
  @Trace public homeLoaded: boolean = false;
  /**
   * 「首页来源平台」的可读名字（`酷狗音乐` / `QQ音乐` …）。
   *
   * 首页要把它显示在「精选推荐」下面 —— 用户切了平台要能**一眼看出首页换没换**。
   */
  @Trace public homeSourceLabel: string = '';
  /** 首页歌曲实际用的榜单名（`飙升榜` 等）；空串表示没有指定榜单。 */
  @Trace public homeBoardLabel: string = '';
  /** 首页数据来源的一句话说明（降级 / 空态原因）；空串 = 一切正常，不显示。 */
  @Trace public homeHint: string = '';
  /** 首页加载中的文案（切换平台时立刻显示，让用户看到"确实在换"）。 */
  @Trace public homeLoadingLabel: string = '';
  /** True when no music-platform account is signed in; guest sections (plaza, rankings) show. */
  @Trace public isGuestMode: boolean = false;
  /** Index of the selected playlist-plaza source in {@link MusicDataService.sourceList}. */
  @Trace public plazaSourceIndex: number = 0;
  /** Index of the selected playlist-plaza sort option for the current source. */
  @Trace public plazaSortIndex: number = 0;
  /** Playlist-plaza category groups for the current source. */
  @Trace public plazaCategoryGroups: CategoryGroup[] = [];
  /** Display name of the selected playlist-plaza category; empty = default. */
  @Trace public plazaCategoryName: string = '';
  /** Source-specific category id of the selected playlist-plaza category; empty = default. */
  @Trace public plazaCategoryId: string = '';
  /** Playlist-plaza card list (accumulates pages). */
  @Trace public plazaPlaylists: RecommendPlazaPlaylistUi[] = [];
  /** True while the first plaza page is loading. */
  @Trace public plazaLoading: boolean = false;
  /** True while a subsequent plaza page is loading. */
  @Trace public plazaLoadingMore: boolean = false;
  /** Non-empty plaza error message from the last first-page load. */
  @Trace public plazaErrorText: string = '';
  /**
   * 歌单广场没跟着「首页来源平台」走（该平台的广场接口取不到数据，见
   * {@link MusicDataService.plazaSupported}）。UI 用当下的平台名拼说明文案。
   */
  @Trace public plazaNotFollowing: boolean = false;
  /** True when the plaza source reports more pages. */
  @Trace public plazaHasNext: boolean = false;
  /** Index of the selected ranking source in {@link MusicDataService.sourceList}. */
  @Trace public rankingSourceIndex: number = 0;
  /** Ranking board entries for the selected ranking source. */
  @Trace public rankingBoards: RecommendBoardUi[] = [];
  private plazaPage: number = 1;
  private guestSectionsRequested: boolean = false;
  private accountServiceReady: boolean = false;
  /**
   * 首页加载世代号。
   *
   * 切平台是**连点**操作（QQ → 酷狗 → 网易），每次都会起一条异步链。
   * 没有世代号时，先发的那条（比如 QQ）后回来就会把网易的结果覆盖掉 ——
   * 表现成"切到网易了，首页却是 QQ 的歌"。每条链只在自己仍是最新世代时才写状态。
   */
  private loadGen: number = 0;
  /** 上一次已经对齐过「首页来源平台」的平台值（避免每次 load 都重置用户的平台选择）。 */
  private alignedHomeSource: string = '';

  /**
   * Loads all recommendation UI data: QQ music toplists for banners, cards and
   * private songs; falls back to demo data when the network fails.
   */

  /** 精选/歌手/分类与设置「首页来源平台」对齐 */
  private syncHomeSourceIndices(): void {
    const home: string = this.homeSourceState.source;
    const mapped: string = RecommendDataUtil.mapHomeSource(home);
    const list: string[] = MusicDataService.sourceList();
    let idx: number = 0;
    for (let i: number = 0; i < list.length; i++) {
      if (list[i] === mapped || list[i] === home) {
        idx = i;
        break;
      }
    }
    this.plazaSourceIndex = idx;
    this.rankingSourceIndex = idx;
    // 首页平台变更后清空歌手缓存，下次进入歌手 tab 按新平台重拉
    this.singerList = [];
    this.chartList = [];
  }

  public load(): void {
    this.loadGen = this.loadGen + 1;
    const gen: number = this.loadGen;
    const homeSource: string = this.homeSourceState.source;
    // ⚠️ 顺序：先刷新游客标志，再同步文案 —— `syncHomeSourceLabels()` 里"未登录+QQ 用内地榜"
    //    那条判断依赖 `isGuestMode`，反过来的话首帧会先写"新歌榜"再跳成"内地榜"。
    this.refreshGuestMode();
    this.syncHomeSourceLabels(homeSource);
    // 首页里**自带平台选择器**的两块（歌单广场 / 排行榜）也跟「首页来源平台」走。
    // 它们原来固定停在 MusicDataService.sourceList[0]（酷我），切平台时整块内容
    // 一动不动 —— 这就是"首页似乎都没变"里最大的一块（歌单广场默认就是显示的）。
    if (this.alignHomePlatformSections(homeSource)) {
      this.guestSectionsRequested = false;
    }
    this.homeLoaded = false;
    this.homeDataSettled = false;
    this.categoryTabItems = RecommendDataUtil.getCategoryTabs();
    this.chartList = [];
    this.syncHomeSourceIndices();
    // 能力屏蔽：选中的平台如果根本出不了内容（插件没实现推荐 / 榜单），
    // 对齐到第一个可用平台，别让首屏停在一张空卡片上。
    this.normalizeSectionSources();
    this.refreshGuestMode();
    void this.loadHomeData(this.loadGen);
  }

  /**
   * 把广场 / 排行榜的选中项对齐到「真的有内容」的平台。
   *
   * ★ 2026-11-09（用户：「原版是有屏蔽的，榜单和推荐都只有部分平台」）：
   *   内置平台照旧；MusicFree 平台按插件是否实现对应接口筛选
   *   （推荐：`getRecommendSheetTags`；榜单：`getTopLists`）。
   */
  private normalizeSectionSources(): void {
    const all: string[] = MusicDataService.sourceList();
    const plaza: string[] = MusicDataService.plazaSourceList();
    if (plaza.length > 0 && plaza.indexOf(this.plazaSourceCode()) < 0) {
      this.plazaSourceIndex = Math.max(0, all.indexOf(plaza[0]));
      this.plazaPage = 1;
      this.plazaCategoryId = '';
      this.plazaCategoryName = '';
      this.plazaSortIndex = 0;
    }
    const ranking: string[] = MusicDataService.rankingSourceList();
    if (ranking.length > 0 && ranking.indexOf(this.rankingSourceCode()) < 0) {
      this.rankingSourceIndex = Math.max(0, all.indexOf(ranking[0]));
    }
  }

  /** 歌单广场可选的平台（已按「有没有推荐接口」过滤）。 */
  public plazaSources(): string[] {
    return MusicDataService.plazaSourceList();
  }

  /** 排行榜可选的平台（已按「有没有榜单接口」过滤）。 */
  public rankingSources(): string[] {
    return MusicDataService.rankingSourceList();
  }

  /** 平台 id → `sourceList()` 里的下标（胶囊点击要传原始下标）。 */
  public sourceIndexOf(code: string): number {
    return MusicDataService.sourceList().indexOf(code);
  }

  /**
   * 把首页数据来源的**内部标签**同步好（平台名 / 榜单名）。
   *
   * ⚠️ 2026-10 用户要求「简洁」后，这些标签**只用于内部日志与降级判断**，
   *    界面上一律不显示（原来的"正在加载 …"、"QQ音乐 · 新歌榜"来源行都已删除）。
   *
   * @param homeSource 设置里选中的首页平台值（'qq'|'kg'|'wy'）。
   */
  private syncHomeSourceLabels(homeSource: string): void {
    const svcSource: string = RecommendDataUtil.mapHomeSource(homeSource);
    this.homeSourceLabel = `${MusicDataService.sourceName(svcSource)}音乐`;
    this.homeBoardLabel = pickDedicatedBoardName(svcSource);
    // 未登录（游客模式）+ QQ：首页歌曲走**内地榜**（用户指定），首屏文案就得是内地榜 ——
    // 不能先写"新歌榜"、加载完再跳成"内地榜"。
    if (this.isGuestMode && svcSource === 'tx') {
      this.homeBoardLabel = '内地榜';
    }
    this.homeHint = '';
    // ⚠️ 加载态文案也一并停用（用户要求简洁）：只留转圈，不写"正在加载 XX音乐·某榜…"。
    this.homeLoadingLabel = '';
  }

  /**
   * 让首页里带自己平台选择器的区块（歌单广场 / 排行榜）跟随「首页来源平台」。
   *
   * 只在**平台值真的变了**时动手（`alignedHomeSource` 去重），否则用户手点的
   * 广场/榜单平台选择会被其它原因触发的 load() 反复重置。
   *
   * @param homeSource 设置里选中的首页平台值。
   * @returns true = 本次确实换了平台（调用方需要连带重载广场/榜单数据）。
   */
  private alignHomePlatformSections(homeSource: string): boolean {
    if (homeSource === this.alignedHomeSource) {
      return false;
    }
    this.alignedHomeSource = homeSource;
    const svcSource: string = RecommendDataUtil.mapHomeSource(homeSource);
    const index: number = MusicDataService.sourceList().indexOf(svcSource);
    if (index < 0) {
      return false;
    }
    this.rankingSourceIndex = index;
    // 排行榜：kw/kg/tx/wy 的榜单接口都能用（酷我走实时接口），跟着首页平台切没有风险。
    if (MusicDataService.plazaSupported(svcSource)) {
      if (this.plazaSourceIndex !== index) {
        // 分类 / 排序 / 分页都是**属于某个平台**的，换平台必须一起清掉
        this.plazaSourceIndex = index;
        this.plazaSortIndex = 0;
        this.plazaCategoryName = '';
        this.plazaCategoryId = '';
        this.plazaPage = 1;
      }
      this.plazaNotFollowing = false;
    } else {
      // 该平台的广场接口本身就取不到数据（见 MusicDataService.plazaSupported 的实测记录）：
      // **不切**（切过去只会得到一块空白），但也不装没这回事 —— 在广场标题下写清楚。
      // 这里只置一个标志位，文案由 UI 用**当下**的平台名拼（用户可能又手点了广场的平台胶囊）。
      this.plazaNotFollowing = true;
    }
    Logger.info('RzdHomeSource',
      `align plaza/rank -> ${MusicDataService.sourceName(svcSource)}(${svcSource}) idx=${index}`);
    return true;
  }

  /** 歌单广场当前所在平台的可读名（`酷我音乐`），给"没跟着切"的说明文案用。 */
  public plazaSourceLabel(): string {
    return `${MusicDataService.sourceName(this.plazaSourceCode())}音乐`;
  }

  // ⚠️ 原 `plazaFollowNote()`（"XX音乐的歌单广场接口暂时不可用，这里仍显示…歌单"）
  //    已按用户「简洁」要求删除：行为不变（不支持的平台仍不切广场），界面不再解释。

  /** Refreshes the guest flag from the account store; kicks off guest sections when guest. */
  public refreshGuestMode(): void {
    let guest: boolean = this.isGuestMode;
    try {
      const runtime = getAppRuntime();
      if (!this.accountServiceReady) {
        AccountService.init(runtime.context);
        this.accountServiceReady = true;
      }
      guest = AccountService.listAccounts().length === 0;
    } catch (_err) {
      guest = this.isGuestMode;
    }
    this.isGuestMode = guest;
    this.ensureGuestSections();
  }

  /** Loads plaza/ranking sections once per session regardless of account state. */
  private ensureGuestSections(): void {
    if (this.guestSectionsRequested) {
      return;
    }
    this.retryGuestSections();
  }

  /** Forces a guest sections reload (used for retry after a network failure). */
  public retryGuestSections(): void {
    this.guestSectionsRequested = true;
    // 首页排行榜关闭时不再请求榜单数据，省掉无用网络开销
    if (MusicStoreService.getInstance().getShowHomeRanking()) {
      this.loadRankingBoards();
    }
    // 歌单广场关闭时不再请求其数据，省掉无用网络开销
    if (MusicStoreService.getInstance().getShowHomePlaza()) {
      void this.loadPlazaCategories();
      void this.loadPlazaPlaylists(1);
    }
  }

  /** Source id of the currently selected playlist-plaza source. */
  public plazaSourceCode(): string {
    const list: string[] = MusicDataService.sourceList();
    if (list.length === 0) {
      return 'kw';
    }
    return list[Math.min(Math.max(this.plazaSourceIndex, 0), list.length - 1)];
  }

  /**
   * 「首页来源平台」对应的服务层平台代号（`qq` → `tx`）。
   *
   * 首页里有两套平台概念，别混：
   *   - **首页来源平台**（设置里选的，`homeSourceState.source`）= 整个首页的数据来源；
   *   - 歌单广场 / 排行榜**各自**的平台选择器（`plazaSourceIndex` / `rankingSourceIndex`）。
   * 「新歌推荐 / 精选推荐」两张榜单卡跟的是**前者**（用户原话：
   *   「比如当前设置首页推荐为 QQ，就用 QQ 的新歌榜和热歌榜」）⇒ 用本方法取平台代号。
   * @returns 平台代号（tx / kg / wy / …）。
   */
  public homeSourceCode(): string {
    return RecommendDataUtil.mapHomeSource(this.homeSourceState.source);
  }

  /** Source id of the currently selected ranking source. */
  public rankingSourceCode(): string {
    const list: string[] = MusicDataService.sourceList();
    if (list.length === 0) {
      return 'kw';
    }
    return list[Math.min(Math.max(this.rankingSourceIndex, 0), list.length - 1)];
  }

  /** Switches the plaza source and reloads sort/category/playlists. */
  public async selectPlazaSource(index: number): Promise<void> {
    if (index === this.plazaSourceIndex && this.plazaPlaylists.length > 0) {
      return;
    }
    this.plazaSourceIndex = index;
    this.plazaSortIndex = 0;
    this.plazaCategoryName = '';
    this.plazaCategoryId = '';
    void this.loadPlazaCategories();
    await this.loadPlazaPlaylists(1);
  }

  /** Switches the plaza sort option and reloads the first page. */
  public async selectPlazaSort(index: number): Promise<void> {
    if (index === this.plazaSortIndex) {
      return;
    }
    this.plazaSortIndex = index;
    await this.loadPlazaPlaylists(1);
  }

  /** Switches the plaza category and reloads the first page. */
  public async selectPlazaCategory(id: string, name: string): Promise<void> {
    if (id === this.plazaCategoryId) {
      return;
    }
    this.plazaCategoryName = name;
    this.plazaCategoryId = id;
    await this.loadPlazaPlaylists(1);
  }

  /** Loads playlist-plaza category groups for the current source. */
  public async loadPlazaCategories(): Promise<void> {
    const groups = await MusicDataService.categories(this.plazaSourceCode());
    this.plazaCategoryGroups = groups;
  }

  /**
   * Loads one plaza page; page 1 resets the list, later pages append.
   * @param page 1-based page number.
   */
  public async loadPlazaPlaylists(page: number): Promise<void> {
    if (page > 1 && (this.plazaLoadingMore || !this.plazaHasNext)) {
      return;
    }
    if (page === 1) {
      this.plazaLoading = true;
    } else {
      this.plazaLoadingMore = true;
    }
    this.plazaErrorText = '';
    try {
      const sorts = MusicDataService.sortOptions(this.plazaSourceCode());
      const sortId: string = sorts.length > 0
        ? (this.plazaSortIndex < sorts.length ? sorts[this.plazaSortIndex].id : sorts[0].id)
        : '';
      const result: PlaylistPage = await MusicDataService.playlists(this.plazaSourceCode(), sortId,
        this.plazaCategoryId.length > 0 ? this.plazaCategoryId : undefined, page);
      const mapped: RecommendPlazaPlaylistUi[] = result.list.map((item: PlaylistData): RecommendPlazaPlaylistUi => {
        const ui = new RecommendPlazaPlaylistUi();
        ui.id = item.id;
        ui.name = item.name;
        ui.author = item.author;
        ui.image = item.image;
        ui.count = item.count;
        ui.listenCount = item.listenCount;
        ui.source = item.source;
        return ui;
      });
      if (page === 1) {
        this.plazaPlaylists = mapped;
      } else {
        this.plazaPlaylists = this.plazaPlaylists.concat(mapped);
      }
      this.plazaPage = result.page;
      this.plazaHasNext = result.hasNext;
      if (page === 1) {
        hilog.info(PLAZA_DOMAIN, PLAZA_TAG,
          'plaza ok src=%{public}s items=%{public}d total=%{public}d hasNext=%{public}s',
          this.plazaSourceCode(), mapped.length, result.total, String(result.hasNext));
        if (mapped.length === 0) {
          // ⚠️ HTTP 200 但一条都没有（QQ 的广场就是这个形态，见 MusicDataService.plazaSupported）：
          //    以前这里既不报错也没内容，广场就是**一块空白**，用户只能看到"没反应"。
          //    现在给一句诚实的说明 + 复用重试入口。
          this.plazaErrorText = MusicDataService.plazaEmptyHint(this.plazaSourceCode());
          hilog.warn(PLAZA_DOMAIN, PLAZA_TAG, 'plaza empty src=%{public}s page=1',
            this.plazaSourceCode());
        }
      }
    } catch (err) {
      const e: Error = err as Error;
      if (page === 1) {
        this.plazaPlaylists = [];
        this.plazaHasNext = false;
        this.plazaErrorText = `加载${MusicDataService.sourceName(this.plazaSourceCode())}歌单失败，请检查网络`;
        hilog.error(PLAZA_DOMAIN, PLAZA_TAG, 'plaza fail src=%{public}s msg=%{public}s',
          this.plazaSourceCode(), e.message ?? '');
      }
    }    this.plazaLoading = false;
    this.plazaLoadingMore = false;
  }

  /** Loads the next plaza page when available. */
  public loadMorePlazaPlaylists(): void {
    if (this.plazaLoading || this.plazaLoadingMore || !this.plazaHasNext) {
      return;
    }
    void this.loadPlazaPlaylists(this.plazaPage + 1);
  }

  /** Switches the ranking source and reloads the board entries. */
  public selectRankingSource(index: number): void {
    if (index === this.rankingSourceIndex) {
      return;
    }
    this.rankingSourceIndex = index;
    // 首页排行榜关闭时不再请求榜单数据，省掉无用网络开销
    if (MusicStoreService.getInstance().getShowHomeRanking()) {
      this.loadRankingBoards();
    }
  }

  /**
   * 重建当前平台的榜单列表。
   *
   * **只用 `boardsWithCovers` 这一个真源**：以前先按写死的 id/名字表铺一版、拿到封面后再
   * 按 id 合并回去，酷我改成实时列表后两边对不上（实时列表里有写死表里没有的 id），
   * 合并结果就会缺项 / 错位。现在直接把接口结果当列表。
   */
  private loadRankingBoards(): void {
    const source: string = this.rankingSourceCode();
    void MusicDataService.boardsWithCovers(source).then((boardData: BoardData[]) => {
      const filled: RecommendBoardUi[] = [];
      for (let i: number = 0; i < boardData.length; i++) {
        const ui = new RecommendBoardUi();
        ui.id = boardData[i].id;
        ui.name = boardData[i].name;
        ui.source = boardData[i].source;
        ui.cover = boardData[i].cover;
        filled.push(ui);
      }
      this.rankingBoards = filled;
    }, (err: Object): void => {
      Logger.warn('RzdRecommend', 'boards fail ' + JSON.stringify(err).substring(0, 120));
    });
  }

  /**
   * Loads the home sections for the selected platform; falls back to the platform's
   * other boards on failure, and reports honestly when nothing could be fetched.
   *
   * @param gen 本次加载的世代号（{@link load} 递增）。中途用户又换了平台时，
   *   旧世代的结果**一律丢弃**，避免把上一次平台的响应写进当前平台。
   */
  /**
   * 当前首页平台是否有**可用的登录态**（决定能不能走"平台自己的推荐"）。
   * @returns 设置里"用登录状态获取推荐"的开关之外，还要真的有 session
   */
  private async hasPlatformSession(): Promise<boolean> {
    const src: string = this.homeSourceState.source;
    if (src !== 'qq' && src !== 'kg' && src !== 'wy') {
      return false;
    }
    try {
      const accounts: PlatformAccount[] = AccountService.listAccounts();
      for (let i: number = 0; i < accounts.length; i++) {
        const account: PlatformAccount = accounts[i];
        if (account.source !== src) {
          continue;
        }
        const session: LoginSession | undefined = await AccountService.getSession(account.id);
        if (session !== undefined && session.source === src) {
          return true;
        }
      }
    } catch (_err) {
      return false;
    }
    return false;
  }

  private async loadHomeData(gen: number): Promise<void> {
    // ★★★ 2026-11-28 第二轮（用户："首页还是有个大加载"）：
    //   上一轮只是把"封面补全"从闸门里摘了出来，但闸门前面还压着两条网络链
    //   （`hasPlatformSession()` + `loadHomeSongsAsync()` 的"广场分类→抽歌单→抽歌"），
    //   首屏依旧要看转圈。⇒ **一进函数就放行**：先用内置兜底卡片/列表把页面画出来
    //   （缺封面走占位图），网络回来的结果再原地覆盖。
    this.recommendItems = RecommendDataUtil.getRecommendPlaylists();
    // ★★★ 2026-11-28 第三轮（用户截图：首页顶部一大片空白，只有下面一排"精选推荐"空态）：
    //   光把 `homeLoaded` 提前还不够 —— 顶部那 5 张大卡的数据（`heroCards`）是网络回来才装配的，
    //   放行时它还是空数组 ⇒ 那一块高度在、但一张卡都不画。
    //   ⇒ 这里先塞一套**占位卡**（badge/标题/路由都在数据层，封面用占位图 `ic_avatar1`），
    //     真实数据回来后 `refreshFeatureHeroCards()` 原地替换。
    if (this.heroCards.length === 0) {
      this.heroCards = RecommendDataUtil.getFeatureHeroCards([], [], [], [], '', '', {});
    }
    if (this.privateSongDisplayList.length === 0) {
      this.privateSongDisplayList = RecommendDataUtil.getPrivateSongDisplayList();
      this.privateSongDataSource = new RecommendSongUiDataSource(this.privateSongDisplayList);
    }
    this.homeLoaded = true;
    // ★★★ 2026-11-18（用户口径）：
    //   「**用户登录了这个平台并且设置了通过平台获取推荐** 才走平台，其余的都走我们自己的算法。」
    //   以前只看了设置开关 —— 未登录也"以为能用账号推荐"，于是空了之后就落到固定榜单，
    //   屏上永远是那几首。现在两条都要满足：设置开 **且** 该平台真有可用登录态。
    let useAccountRec: boolean = false;
    try {
      const wantAccountRec: boolean = MusicStoreService.getInstance().getUseAccountRec();
      useAccountRec = wantAccountRec && await this.hasPlatformSession();
    } catch (_err) {
      useAccountRec = false;
    }
    let banners: RecommendHeroCardUi[] = [];
    let cards: RecommendCardUi[] = [];
    let songs: RecommendPrivateSongUi[] = [];
    const homeSource: string = this.homeSourceState.source;
    /** 设置里这个平台**应该**用的榜单（`酷狗 → 飙升榜`）；只用于降级文案。 */
    const preferredBoard: string = this.homeBoardLabel;
    let degraded: boolean = false;
    let usedBoardName: string = '';
    if (useAccountRec) {
      songs = await RecommendDataUtil.loadTxAccountDailyTracksAsync();
    }
    // ★★★ 2026-11-18（用户：「首页推荐怎么都是那几首歌」）：**删掉这段"未登录 + QQ 直接用内地榜"**。
    //   它把「我们自己那套算法」整条跳过了，内地榜 12 首固定 ⇒ 每次进来都是同样几首。
    //   现在未登录/未开账号推荐一律交给 `loadHomeSongsAsync()`：
    //   它**先跑自建推荐**（歌单广场分类 → 加权抽分类 → 抽歌单 → 抽歌），不足才用榜单补齐。
    //   排查关键字：`RzdHomeRec self rec songs=…`。
    if (songs.length === 0) {
      // 未登录 / 账号推荐拿不到内容：走平台榜单歌曲，卡片样式与登录态**完全一致**。
      // ⚠️ 用 try/catch 包住：这条链里任何异常都不许把下面的兜底跳过去（兜底必须可达）。
      try {
        const result = await RecommendDataUtil.loadHomeSongsAsync(homeSource, 12);
        songs = result.songs;
        degraded = result.degraded;
        usedBoardName = result.boardName;
      } catch (_err) {
        Logger.warn('RzdHomeSource', `home songs throw src=${homeSource} gen=${gen}`);
        songs = [];
      }
    }
    if (homeSource === 'qq' && songs.length === 0) {
      // QQ 专用最后兜底：经典榜单接口里的**内地榜**（topid 6）。
      // 与上面"游客态首选内地榜"同源（`lxTxToplist('6')`），这里是双重保险：
      // 前面两条链都失败时首页仍要有内容，而不是一片空白。
      try {
        songs = await RecommendDataUtil.loadPrivateSongListAsync(12, 'qq');
      } catch (_err) {
        songs = [];
      }
      if (songs.length > 0) {
        degraded = true;
        usedBoardName = '内地榜';
      }
    }
    if (gen !== this.loadGen) {
      // 用户在这条链跑的过程中又换了平台：这次结果作废（见 loadGen 注释）
      Logger.info('RzdHomeSource', `drop stale src=${homeSource} gen=${gen} cur=${this.loadGen}`);
      return;
    }
    Logger.info('RzdHomeSource',
      `loaded src=${homeSource} songs=${songs.length} board=${usedBoardName} degraded=${degraded} gen=${gen}`);
    if (usedBoardName.length > 0) {
      this.homeBoardLabel = usedBoardName;
    }
    // ⚠️ 2026-10 用户要求「简洁」：**不再产出任何解释性文案**（"正在加载 …榜单…"、
    //    "…取不到，已改用该平台其它榜单…"、"歌单广场接口暂时不可用…" 全部删除）。
    //    失败与降级只进日志（`RzdHomeSource`），界面不再用文字解释。
    this.homeHint = '';
    // 顶部大卡片 == MusicHome 的 5 张**功能入口卡**（现在就听 / 每日30首 / 新歌推荐 /
    // 心动模式 / 精选推荐），不是歌曲卡片。登录与否都是这一套。
    // ⚠️ 顺序很重要：必须**先把列表赋值**再生成卡片 —— 卡片要拿列表前 4 首的封面
    //    拼「每日30首」的四宫格，列表还没赋值时拿到的是空数组（就是那四张纯色块）。
    this.recommendItems = cards.length > 0 ? cards : RecommendDataUtil.getRecommendPlaylists();
    if (songs.length > 0) {
      this.privateSongDisplayList = songs;
      this.privateSongDataSource = new RecommendSongUiDataSource(songs);
    } else {
      const list = RecommendDataUtil.getPrivateSongDisplayList();
      this.privateSongDisplayList = list;
      this.privateSongDataSource = new RecommendSongUiDataSource(list);
    }
    if (songs.length === 0 && this.privateSongDisplayList.length === 0) {
      // 一首歌都没有：不卡在骨架屏，直接放行（卡片显示占位）
      this.dailySongsReady = true;
    }
    // ★ 先取「新歌推荐 / 精选推荐」两张**榜单卡**各自的四宫格封面（各自平台的 新歌榜 / 热歌榜），
    //   再生成卡片 —— `refreshFeatureHeroCards()` 是**同步**的，封面必须先到位。
    //   取不到（网络失败 / 该平台没有这张榜）时该卡回落成首页列表那 4 张（见
    //   `getFeatureHeroCards` 的 `boardCovers`），不会变成空白拼图。
    // ★★★ 2026-11-28（用户："现在首页加载太慢了（一直看着那个加载的动画），能不能先显示
    //   已经加载好的内容，没加载出来的用一个占位，只有歌单广场是加载出来再显示"）：
    //   **先把首页放行**（此时卡片列表、歌单列表都已经赋值，封面缺的走占位图），
    //   榜单卡封面、每日30首四宫格封面都改成"回来后再原地刷新"。
    this.homeLoaded = true;
    await this.loadFeatureBoardCovers(gen);
    if (gen !== this.loadGen) {
      return;
    }
    this.refreshFeatureHeroCards();
    // 「现在就听」卡背景取色：也放在**放行之前**完成，
    // 否则卡片会先用兜底色画出来、取色回来再变一次（用户看到的"加载后刷新"）。
    await this.refreshNowPlayingTintAsync();
    // 最后补封面并放行：补完会重算功能卡（四宫格＋歌名），
    // 然后 `dailySongsReady` 置位，整块轮播一次性出现。
    await this.refillHomeCovers(gen);
  }

  /**
   * 补首页歌曲封面，**补到为止**（最多 3 轮）。
   *
   * 首轮补图走的 `lxGetPicFallback` 是"平台图片接口 + 音源引擎兜底"的组合，
   * 偶发整批拿不到（网络抖动、引擎未就绪），所以还有空缺就再补几轮。
   *
   * ⚠️ **全部补完才放行首页卡片**（`dailySongsReady` 只在 3 轮跑完或没有缺失时才置位）。
   *    之前是首轮结束就放行、后面几轮在后台继续补 —— 用户看到的就是
   *    「卡片先按旧数据画出来，过一会儿封面/歌名又变一次」。
   *    现在整块轮播（含四宫格、歌名、取色背景）在数据完全定稿后一次性出现。
   *
   * @param gen 世代号：中途换了平台就不要再往 UI 写（旧平台的封面不能覆盖新平台）。
   */
  private async refillHomeCovers(gen: number): Promise<void> {
    try {
      await this.refillHomeCoversInner(gen);
    } catch (e) {
      // 补封面链路异常：照样定稿，别让首页停在占位态
      Logger.warn('RzdHomeSource', 'refillHomeCovers throw: ' + (e as Error).message);
      this.dailySongsReady = true;
      this.homeDataSettled = true;
    }
  }

  private async refillHomeCoversInner(gen: number): Promise<void> {
    // ★★★ 2026-11-28（用户："先显示已经加载好的内容，没加载出来的用占位"）：
    //   以前是"3 轮封面全补完才放行"，网络慢时首页会长时间停在转圈上。
    //   现在**先放行**（缺封面的卡直接显示占位图），补到的每一轮再原地刷新；
    //   `lockNowPlayingCard()` 仍然放在全部补完之后（定稿语义不变）。
    // ⚠️ 这里**不放行** `dailySongsReady`：它控制"顶部大卡画真卡还是画骨架"，
    //    放行早了会拿"没封面的空四宫格"去画真卡（看起来就是一片黑）。
    //    骨架本身就是**占位**（HDS 三级底色），在封面补完之前显示它更符合"先出占位"的要求。
    const maxRounds: number = 3;
    for (let round: number = 0; round < maxRounds; round++) {
      if (gen !== this.loadGen) {
        return;
      }
      const rows: RecommendPrivateSongUi[] = this.privateSongDisplayList;
      let missing: number = 0;
      for (let i: number = 0; i < rows.length; i++) {
        if (rows[i].coverUrl.length === 0 && rows[i].songId.length > 0) {
          missing = missing + 1;
        }
      }
      if (missing === 0) {
        break;
      }
      // ★★★ 2026-11-30（用户："主页还是全部加载完一起替换的，不是哪个加载出来先替换哪个"）：
      //   以前一轮是 `fillCovers(整批)` 之后**整块**替换列表 + 重算大卡 ⇒ 观感是"全部一起换"。
      //   现在改成**逐行回填**：3 路并发补封面，**每补到一行就立刻**把该行写进列表并重算大卡
      //   （`RecommendPrivateSongUi.coverUrl` 是 `@Trace`，行自己就会重绘；
      //    大卡的 `ForEach` key 里带 `dailyCovers`，所以单张卡的四宫格也会单独刷新）。
      const pending: RecommendPrivateSongUi[] = [];
      for (let i: number = 0; i < rows.length; i++) {
        if (rows[i].coverUrl.length === 0 && rows[i].songId.length > 0) {
          pending.push(rows[i]);
        }
      }
      let cursor: number = 0;
      const worker = async (): Promise<void> => {
        while (cursor < pending.length) {
          if (gen !== this.loadGen) {
            return;
          }
          const row: RecommendPrivateSongUi = pending[cursor];
          cursor = cursor + 1;
          const pic: string = await RecommendDataUtil.fillOneCover(row);
          if (gen !== this.loadGen) {
            return;
          }
          if (pic.length > 0) {
            // 逐行刷新：列表用同一个数组（行对象是 @ObservedV2，已就地更新），
            // 这里只需要重算大卡 + 冲刷一次数据源，让四宫格跟着这一张变。
            this.refreshFeatureHeroCards();
            this.privateSongDataSource = new RecommendSongUiDataSource(this.privateSongDisplayList);
          }
        }
      };
      const slots: number = Math.min(3, pending.length);
      const tasks: Promise<void>[] = [];
      for (let t: number = 0; t < slots; t++) {
        tasks.push(worker());
      }
      await Promise.all(tasks);
      if (gen !== this.loadGen) {
        return;
      }
      // 「现在就听」的背景取色在**这一轮补完之后**再算（它读的是前几首的封面）
      await this.refreshNowPlayingTintAsync();
    }
    // ★ 全部补完（或补到没有缺失）才让"真卡"出现；异常也要定稿，否则占位永远退不掉。
    this.dailySongsReady = true;
    this.homeDataSettled = true;
    // 首页卡片全部定稿：封面、取色、歌名都不再自动变（用户要求「不要每次自动刷新」）
    this.lockNowPlayingCard();
  }

  /**
   * 在播歌曲变化时的兜底取色。
   *
   * ⚠️ **只在卡片还没定稿时生效**（`nowPlayingTrap` 为 false）。
   *    定稿之后首页卡片就不再自己变 —— 用户明确要求「不要每次自动刷新」。
   *    这次监听的意义只在于：首页装配完但取色还没回来时换歌，能立刻按新歌取一次色。
   */
  @Monitor('appState.selectIndex', 'appState.playQueueIds')
  onNowPlayingChanged(): void {
    if (!this.nowPlayingTrap) {
      this.refreshNowPlayingTint();
    }
  }

  /**
   * 刷新首页顶部 5 张功能入口卡的副标题。
   *
   * 每张卡**各自**从首页歌曲列表里随机抽一首作为副标题（用户要求"随机抽一首"，
   * 不是五张都显示同一首）。列表里没有歌时回落到当前在播歌曲，再没有就留品牌行。
   */
  /**
   * 刷新首页顶部 5 张功能入口卡的副标题与「每日30首」的四宫格。
   *
   * 副标题要求：**5 张卡各自的歌名都不重复**（不是每张独立随机 —— 独立随机会出现
   * 五张同名的情况）。做法是把歌名池洗牌后按顺序取，取完一圈再循环。
   */
  private refreshFeatureHeroCards(): void {
    const songs: RecommendPrivateSongUi[] = this.privateSongDisplayList;
    const names: string[] = [];
    const covers: string[] = [];
    const dailyCovers: string[] = [];
    const dailyTitles: string[] = [];
    for (let i: number = 0; i < songs.length; i++) {
      const t = songs[i].title;
      const title: string = typeof t === 'string' ? t : '';
      if (title.length > 0) {
        names.push(title);
        covers.push(songs[i].coverUrl.length > 0 ? songs[i].coverUrl : '');
      }
      if (dailyCovers.length < 4) {
        dailyCovers.push(songs[i].coverUrl.length > 0 ? songs[i].coverUrl : '');
        dailyTitles.push(title);
      }
    }
    if (names.length === 0) {
      const current = this.appState.getCurrentSongItem();
      if (current !== undefined && typeof current.title === 'string' && current.title.length > 0) {
        names.push(current.title);
        covers.push(current.cover.length > 0 ? current.cover : '');
      }
    }
    // 洗牌 → 5 张卡取到的歌名互不相同（池子不足 5 首时才允许重复）
    const order: number[] = RecommendViewModel.shuffledIndexes(names.length);
    const shuffled: string[] = [];
    const shuffledCovers: string[] = [];
    for (let i: number = 0; i < order.length; i++) {
      shuffled.push(names[order[i]]);
      // 封面与歌名**同下标一起洗牌**：卡片下方显示哪首，上面就得是哪首的封面
      shuffledCovers.push(covers[order[i]]);
    }
    // ★「现在就听」的封面与歌名取**同一个随机下标**（不是固定的第一首）：
    //   图与下方歌名必须对得上，且每次进首页都会换一首。
    const pickIndex: number = order.length > 0 ? order[0] : -1;
    const listenNowTitle: string = pickIndex >= 0 ? names[pickIndex] : '';
    const listenNowCover: string = pickIndex >= 0 ? covers[pickIndex] : '';
    // ★ 五张卡现在**全部**用歌曲自己的封面（不再用打包内配图），见 getFeatureHeroCards。
    this.heroCards = RecommendDataUtil.getFeatureHeroCards(shuffled, shuffledCovers, dailyCovers, dailyTitles,
      listenNowTitle, listenNowCover, this.featureBoardCovers);
    // 「现在就听」卡的封面与背景色一起定稿（背景由这张封面取色）
    this.nowPlayingCoverUrl = listenNowCover;
  }

  /**
   * 组装「新歌推荐 / 精选推荐」两张**榜单卡**的四宫格封面（各自平台的 新歌榜 / 热歌榜）。
   *
   * 为什么单独一个方法、且**只调一次**：`refreshFeatureHeroCards()` 会在同一次首页装配里
   * 被调用多次（赋值列表后一次 + 每轮补封面后一次），而榜单取歌是**网络请求** ——
   * 放进 `refreshFeatureHeroCards()` 里就会重复请求同一张榜。这里取一次、存下来，
   * 之后每次重算卡片都读缓存。
   *
   * ⚠️ 两张卡的榜单跟着**「首页来源平台」**走（用户原话：
   *   「比如当前设置首页推荐为 QQ，就用 QQ 的新歌榜和热歌榜」）⇒ 用 `homeSourceState.source`
   *   映射出的平台代号去取；**不跟随**首页自己那两个平台选择器（歌单广场 / 排行榜）。
   *
   * @param gen 世代号；中途用户换了平台就丢弃这次结果（旧平台的封面不能盖在新平台上）。
   */
  private async loadFeatureBoardCovers(gen: number): Promise<void> {
    const svcSource: string = RecommendDataUtil.mapHomeSource(this.homeSourceState.source);
    const features: string[] = ['newSongs', 'picked'];
    const covers: Record<string, string[]> = {};
    for (let i: number = 0; i < features.length; i++) {
      const feature: string = features[i];
      let rows: RecommendPrivateSongUi[] = [];
      try {
        rows = await RecommendDataUtil.loadFeatureBoardSongsAsync(feature, svcSource, 4);
      } catch (_err) {
        rows = [];
      }
      if (gen !== this.loadGen) {
        // 换平台了：这次结果作废（与 loadHomeData 同一条口径）
        return;
      }
      const urls: string[] = [];
      for (let j: number = 0; j < rows.length; j++) {
        urls.push(rows[j].coverUrl);
      }
      covers[feature] = urls;
    }
    this.featureBoardCovers = covers;
    Logger.info('RzdHomeBoard',
      `board covers ready src=${svcSource} newSongs=${covers['newSongs'] === undefined ? 0 : covers['newSongs'].length}` +
      ` picked=${covers['picked'] === undefined ? 0 : covers['picked'].length} gen=${gen}`);
  }

  /** Fisher-Yates 洗牌，返回下标顺序（不改入参）。 */
  private static shuffledIndexes(count: number): number[] {
    const out: number[] = [];
    for (let i: number = 0; i < count; i++) {
      out.push(i);
    }
    for (let i: number = out.length - 1; i > 0; i--) {
      const j: number = Math.floor(Math.random() * (i + 1));
      const tmp: number = out[i];
      out[i] = out[j];
      out[j] = tmp;
    }
    return out;
  }

  /** @returns 当前在播歌曲封面地址（没有则空串）。 */
  public currentSongCover(): string {
    const current = this.appState.getCurrentSongItem();
    if (current === undefined) {
      return '';
    }
    return current.cover.length > 0 ? current.cover : '';
  }

  /**
   * 「现在就听」卡的背景色：**由当前封面异步取主色**。
   *
   * 封面换了就重新算（`@Trace nowPlayingTint` 变更会驱动卡片重建）。
   * 取不到色时留空，卡片回落到固定兜底色。
   */
  public refreshNowPlayingTint(): void {
    void this.refreshNowPlayingTintAsync();
  }

  /**
   * 同步版本：等取色真正完成才返回。
   *
   * 首页首次装配时用它 —— 卡片必须在**首次渲染之前**就拿到最终封面与背景色，
   * 否则会先按兜底色画出来、取色回来再变一次。
   * @returns 取色完成的 Promise。
   */
  public async refreshNowPlayingTintAsync(): Promise<void> {
    // 封面由 refreshFeatureHeroCards() 从首页列表首张可用封面定稿；
    // 这里只负责按它取色（没有封面就跳过，卡片用兜底色）。
    const cover: string = this.nowPlayingCoverUrl;
    if (cover.length === 0) {
      return;
    }
    await this.applyTintFrom(cover);
  }

  /** 下载封面并写入 `nowPlayingTint`（同封面不重复取色）。 */
  private async applyTintFrom(cover: string): Promise<void> {
    // 同一个封面已经取过色就直接用旧值：`refreshFeatureHeroCards()` 会被调用多次
    // （装配早期 + 每轮补封面之后），没有这道闸就会反复下载同一张图取色。
    if (cover === this.tintedCoverUrl && this.nowPlayingTint.length > 0) {
      return;
    }
    this.tintedCoverUrl = cover;
    await RecommendViewModel.pickTint(cover, (tint: string): void => {
      if (tint.length > 0) {
        this.nowPlayingTint = tint;
      }
    });
  }

  /**
   * 下载封面并取主色（与榜单/歌手页同一套：`dealColor` 压暗后当背景）。
   *
   * @param url 封面地址。
   * @param onPicked 取色完成回调（主色 `#RRGGBB`，失败时为空串）。
   */
  private static async pickTint(url: string, onPicked: (tint: string) => void): Promise<void> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        readTimeout: 15000
      });
      if (resp.responseCode !== 200 || resp.result === undefined) {
        onPicked('');
        return;
      }
      const src: image.ImageSource = image.createImageSource(resp.result as ArrayBuffer);
      try {
        const pixelMap: image.PixelMap = await src.createPixelMap();
        try {
          const arr: number[] = await new Promise<number[]>((resolve: (v: number[]) => void) => {
            effectKit.createColorPicker(pixelMap,
              (error: Error | undefined, picker: effectKit.ColorPicker | undefined) => {
                if (error !== undefined || picker === undefined) {
                  resolve([]);
                  return;
                }
                const c = picker.getMainColorSync();
                resolve([c.red, c.green, c.blue]);
              });
          });
          if (arr.length >= 3) {
            // ★ 用 `vividFlowColors` 而**不是** `dealColor`：
            //   dealColor 把亮度上限锁死在 0.3（约 RGB 76），任何封面出来的都是接近黑的
            //   深色 —— 这就是「背景大部分情况下是黑的」。卡片背景要看得见的颜色，
            //   所以取鲜艳那一个（亮度 0.62~0.86），再按它派生一个更暗的同色系。
            const vivid: string[] = ColorConversion.vividFlowColors(arr[0], arr[1], arr[2]);
            onPicked(vivid.length > 0 ? vivid[0] : '');
            return;
          }
        } finally {
          try {
            pixelMap.release();
          } catch (_err) {
            // ignore
          }
        }
      } finally {
        src.release();
      }
    } catch (_err) {
      // 网络/解码失败：留空，卡片用兜底色
    } finally {
      req.destroy();
    }
    onPicked('');
  }

  /**
   * Requests playback for an online song row via the LX source engine.
   *
   * @param item Online song row.
   * @param uiContext Used for toast prompts.
   */
  /** 推荐行 → LX 引擎歌曲行（播放用）。 */
  private toSearchSong(item: RecommendPrivateSongUi): LXSearchSong {
    return {
      songId: item.songId,
      name: typeof item.title === 'string' ? item.title : '',
      singer: typeof item.singer === 'string' ? item.singer : '',
      albumName: '',
      albumId: '',
      source: item.source,
      interval: '',
      img: item.coverUrl,
      types: []
    };
  }

  /**
   * 首页「心动模式」：往当前播放队列末尾**追加** `count` 首首页推荐歌。
   * 复用首页推荐数据源（与首页列表同一套实现），不影响当前正在播的歌。
   */
  public async appendRecommendedSongs(count: number,
    uiContext: UIContext | undefined): Promise<void> {
    try {
      const rows: RecommendPrivateSongUi[] =
        await RecommendDataUtil.loadPrivateSongListAsync(count, this.homeSourceState.source);
      const songs: LXSearchSong[] = [];
      for (let i: number = 0; i < rows.length; i++) {
        if (rows[i].songId.length > 0) {
          songs.push(this.toSearchSong(rows[i]));
        }
      }
      const added: number = OnlinePlayUtil.appendToList(this.appState, songs);
      Logger.info('[心动] append count=' + added);
      // ★ 追加后要**自动开始播放**（用户反馈：只进列表不出声）。
      //   队列原本是空的时候，从新追加的第一首开始播；已有歌在播就不打断它。
      if (added > 0) {
        const queueLen: number = this.appState.playQueue.length;
        const firstNewIndex: number = queueLen - added;
        const nothingPlaying: boolean = queueLen === added ||
          this.appState.selectIndex < 0 || this.appState.selectIndex >= queueLen;
        if (nothingPlaying) {
          this.appState.selectIndex = firstNewIndex;
          this.appState.currentQuality = '';
          this.appState.isResolving = true;
          MediaService.getInstance().loadAsset(firstNewIndex);
          MediaService.getInstance().play();
          Logger.info('[心动] autoplay idx=' + firstNewIndex);
        }
      }
      if (uiContext !== undefined) {
        uiContext.getPromptAction().showToast({
          message: added > 0 ? ('已添加 ' + added + ' 首推荐到播放列表') : '暂无可用推荐',
          duration: 1800
        });
      }
    } catch (error) {
      Logger.info('[心动] append fail ' + JSON.stringify(error).substring(0, 80));
    }
  }

  /**
   * 首页「精选推荐」：点某一行时**播放整个精选推荐列表**（从该行开始），
   * 而不是只播这一首。
   */
  public async playFeaturedListAt(index: number, uiContext: UIContext | undefined): Promise<void> {
    const rows: RecommendPrivateSongUi[] = this.privateSongDisplayList;
    if (rows.length === 0) {
      return;
    }
    const songs: LXSearchSong[] = [];
    const mapping: number[] = [];
    for (let i: number = 0; i < rows.length; i++) {
      if (rows[i].songId.length > 0) {
        songs.push(this.toSearchSong(rows[i]));
        mapping.push(i);
      }
    }
    if (songs.length === 0) {
      return;
    }
    let start: number = 0;
    for (let k: number = 0; k < mapping.length; k++) {
      if (mapping[k] === index) {
        start = k;
        break;
      }
    }
    await OnlinePlayUtil.playList(this.appState, songs, start, uiContext);
  }
  public async requestPlayOnlineSong(item: RecommendPrivateSongUi,
    uiContext: UIContext | undefined): Promise<void> {
    const song: LXSearchSong = {
      songId: item.songId,
      name: typeof item.title === 'string' ? item.title : '',
      singer: typeof item.singer === 'string' ? item.singer : '',
      albumName: '',
      albumId: '',
      source: item.source,
      interval: '',
      img: item.coverUrl,
      types: []
    };
    await OnlinePlayUtil.playSearchSong(this.appState, song, uiContext);
  }

  /**
   * Updates the selected category chip index and loads content for the category
   * (singers for index 1, charts for index 2; 0 = featured keeps home content).
   *
   * @param index - Selected index in the category tab items array.
   */
  public selectCategory(index: number): void {
    this.selectedCategoryIndex = index;
    if (index === 1) {
      void this.loadSingers();
    } else if (index === 2) {
      void this.loadCharts();
    }
  }

  /** Loads the QQ singer chart into {@link singerList} (once). */
  private async loadSingers(): Promise<void> {
    if (this.categoryLoading) {
      return;
    }
    this.categoryLoading = true;
    const home: string = this.homeSourceState.source;
    const singers = await RecommendDataUtil.loadSingerListAsync(30, home);
    this.singerList = singers;
    this.categoryLoading = false;
  }

  /** Loads the chart overview of the selected home source into {@link chartList} (once). */
  private async loadCharts(): Promise<void> {
    if (this.chartList.length > 0 || this.categoryLoading) {
      return;
    }
    this.categoryLoading = true;
    const charts = await RecommendDataUtil.loadChartListForSourceAsync(this.homeSourceState.source);
    this.chartList = charts;
    this.categoryLoading = false;
  }

  /**
   * Requests playback for the given song by updating global PlaybackIntentState.
   *
   * @param songId - Song identifier to play.
   */
  public requestPlayBySongId(songId: number): void {
    RecommendDataUtil.applyPlaybackIntentForSongId(songId, this.playbackIntent);
  }
}