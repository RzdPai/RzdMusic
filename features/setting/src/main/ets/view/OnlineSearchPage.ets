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

import { AppStorageV2, curves, display, RectShape, uiMaterial, uiObserver } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import {
  immersiveFromLevel,
  appBarBlurStyle,  guardPlayerBack
, RzdSelectMenuMaterial,
  immersiveMedium,
  rdzToast,
  getNavigationBarBottomVpFromWindowUtil
} from 'musicbasic';
import { AlbumRouteParam, ArtistRouteParam, BreakpointType, ThemeState, WindowUtil } from 'musicbasic';
import { BlurStrategy, BottomBuilderShowType, HdsNavDestination, HdsNavDestinationTitleMode, HdsNavigationTitleBarOptions, HideMode, ScrollEffectType } from '@kit.UIDesignKit';
import { AppStorageKeys, AmbientState, FavoriteEntry, MusicAppState, MusicStoreService, PageTopInsetHelper, PlayedSongRecord, QualityInfo, RouterUrlConstants, SongItem, SongTitleMarquee, ToplistRouteParam, appendPlayLog, barBlurOptions, buildTitleMaterial } from 'musicbasic';
import { HomeMiniBarPlayer, MiniBarMaterialCapsule } from 'playlist';
import { platformBrandColor, AlbumInfo, LXQualityOption, LXSearchSong, LXSearchResult, SingerInfo, lxGetPicFallback, lxGetQualityOptions, lxSearch, lxTxHotSearch, lxSearchSuggest, searchAlbums, searchSingers, sourceToCode, DownloadTask, DownloadUtil, OnlinePlayUtil, PlaylistSearchApi, platformRegistry, lxSourceManager, searchPlatformSongs, searchPlatformSheets } from 'player';
import type { SearchPlaylistInfo, SearchPlaylistSong } from 'player';
import { sourceName } from 'player';
import { SongMoreMenu } from 'playlist';
import { SourceChip } from './SourceChip';

import { Logger } from 'musicbasic';
/** 日志域与标签（真机排查：`hdc shell hilog | findstr RzdSearchPage`）。 */
const SEARCH_LOG_DOMAIN: number = 0x0000;
const SEARCH_LOG_TAG: string = 'RzdSearchPage';

/** 搜索页底部迷你播放条（与其它二级页同一套 56vp 胶囊）。 */
const SEARCH_MINI_BAR_H: number = 56;
const SEARCH_MINI_BAR_BOTTOM_MARGIN: number = 12;
const SEARCH_MINI_BAR_SIDE_MARGIN: number = 16;

/**
 * 一镜到底诊断。
 *
 * ⚠️ 只写 `hilog` 是不够的：应用内「设置 → 运行日志」看的是 `appendPlayLog`
 *    （AppStorage 里的 `lxPlayLog` 环形缓冲），没有 hdc 时那是**唯一**能取证的地方。
 *    所以这里两个都写。
 */
function morphLog(message: string): void {
  appendPlayLog('[RzdSearchMorph] ' + message);
  hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'RzdSearchMorph ' + message);
}

/** Observable per-source checkbox state. */
@ObservedV2
export class SourceCheck {
  @Trace name: string = '';
  @Trace id: string = '';
  @Trace checked: boolean = true;

  constructor(name: string, id: string, checked: boolean) {
    this.name = name;
    this.id = id;
    this.checked = checked;
  }
}

/** 批量下载共享选择状态：@Trace 保证勾选时只刷新读取它的行内节点，不重建整行。 */
@ObservedV2
export class BatchSelectionStore {
  @Trace batchMode: boolean = false;
  @Trace keys: string[] = [];
}

/** 歌曲结果行：批量勾选/长按逻辑内聚，避免父级 ForEach 因 key 变化整行重建导致封面闪烁。 */
@ComponentV2
struct SongRowItem {
  @Require @Param song: LXSearchSong;
  @Param selection: BatchSelectionStore = new BatchSelectionStore();
  @Param coverUrl: ResourceStr = '';
  @Param sourceLabel: string = '';
  @Param sourceColor: ResourceColor = Color.Transparent;
  @Param onLoadCover: (song: LXSearchSong) => void = (_s: LXSearchSong): void => {};
  @Param onPlay: (song: LXSearchSong) => void = (_s: LXSearchSong): void => {};
  @Local themeState: ThemeState =
    AppStorageV2.connect(ThemeState, AppStorageKeys.THEME_STATE, () => new ThemeState())!;

  private selected(): boolean {
    return this.selection.keys.indexOf(this.song.source + '_' + this.song.songId) >= 0;
  }

  private toggle(): void {
    const key: string = this.song.source + '_' + this.song.songId;
    const idx: number = this.selection.keys.indexOf(key);
    if (idx >= 0) {
      this.selection.keys.splice(idx, 1);
    } else {
      this.selection.keys.push(key);
    }
  }

  build() {
    Row({ space: 12 }) {
      if (this.selection.batchMode) {
        Row() {
          if (this.selected()) {
            SymbolGlyph($r('sys.symbol.checkmark'))
              .fontSize(13)
              .fontColor([$r('sys.color.font_on_primary')])
          }
        }
        .width(22)
        .height(22)
        .borderRadius(11)
        .border({ width: 1.5, color: this.selected() ?
          this.themeState.color : $r('sys.color.font_tertiary') })
        .backgroundColor(this.selected() ? this.themeState.color : Color.Transparent)
        .justifyContent(FlexAlign.Center)
      }
      Image(this.coverUrl)
        .width(48)
        .height(48)
        .borderRadius($r('sys.float.corner_radius_level3'))
        .objectFit(ImageFit.Cover)
        .onAppear(() => {
          this.onLoadCover(this.song);
        })
      Column({ space: 2 }) {
        // ★ 歌名过长时跑马灯（用户要求「各个页面歌曲名过长时改为用跑马灯显示」）。
        //   换掉了原来的 `Text(song.name).maxLines(1).textOverflow(Ellipsis)`，
        //   字号/字色/字重/宽度约束**逐字保留**（`textAlign(TextAlign.Start)` 本来就是默认值，
        //   且 `TextOverflow.MARQUEE` 生效时官方注明 textAlign 不生效）；`SongTitleMarquee` 自带 `layoutWeight(1)`，
        //   等价于这里原来那句 `.width('100%')`（父 Column 已 `layoutWeight(1)`）。
        SongTitleMarquee({
          text: this.song.name,
          titleFontSize: $r('sys.float.Body_L'),
          titleFontColor: $r('sys.color.font_primary'),
          titleFontWeight: FontWeight.Normal
        })
        // ⚠️ 这一行原来误写成 `TextOverflow.MARQUEE`（歌手名跑马灯 = 用户没要的东西，
        //   且没有 `marqueeOptions` ⇒ 走的是 SDK 默认参数）。本次**恢复成 Ellipsis**，
        //   把跑马灯让给真正该滚的歌名那一行。
        Text(this.song.singer)
          .fontSize($r('sys.float.Caption_M'))
          .fontColor($r('sys.color.font_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (!this.selection.batchMode) {
        Row({ space: 8 }) {
          Column({ space: 4 }) {
            Text(this.sourceLabel)
              .fontSize($r('sys.float.Caption_S'))
              .padding({ left: 4, right: 4, top: 1, bottom: 1 })
              .borderRadius($r('sys.float.corner_radius_level2'))
              .fontColor($r('sys.color.font_on_primary'))
              .backgroundColor(this.sourceColor)

            if (this.song.interval.length > 0) {
              Text(this.song.interval)
                .fontSize($r('sys.float.Caption_S'))
                .fontColor($r('sys.color.font_tertiary'))
            }
          }
          .alignItems(HorizontalAlign.Center)

          SongMoreMenu({
            song: {
              songId: this.song.songId, name: this.song.name, singer: this.song.singer,
              albumName: this.song.albumName, albumId: this.song.albumId, source: this.song.source,
              interval: this.song.interval, img: this.song.img, types: this.song.types
            },
            iconSize: 18
          })
        }
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({ top: 6, bottom: 6, left: 16, right: 16 })
    // ★ 用户 2026-10-20（截图口径）：**歌曲行去卡片、改分隔线**。
    //   原来这里是 `borderRadius + backgroundColor(card_background)`（= 一行一张卡片），
    //   现在只留一条底部细分隔线，行与行贴在一起。
    .border({ width: { bottom: 0.5 }, color: $r('sys.color.comp_divider') })
    .gesture(LongPressGesture().onAction((): void => {
      // 长按进入批量选择模式并勾选该歌曲
      // ★ 2026-11-27（用户："搜索页处于多选状态时底部选项太低了，被播放条挡住了"）：
      //   壳层那条浮动播放条在多选时**照常显示**（用户第二轮明确："歌曲列表页多选也不会
      //   隐藏播放条"）⇒ 底部操作条要抬到它上方，见下方操作条的 `padding.bottom`。
      this.selection.batchMode = true;
      this.toggle();
    }))
    .onClick(() => {
      if (this.selection.batchMode) {
        this.toggle();
      } else {
        this.onPlay(this.song);
      }
    })
  }
}

/**
 * Online multi-source music search page (routed from the home top bar search entry).
 */
@ComponentV2
export struct OnlineSearchPage {
  /**
   * 本页是否在最上面（首页那套底栏据此隐藏/恢复）。
   * 由页自身的 `aboutToAppear` / `aboutToDisappear` 驱动：返回键、系统返回、手势任何退出路径都会走到。
   * ⚠️ 不要用 `Navigation.onNavBarStateChange` 去推：首页自己也是内层栈的路由页，
   *    navBar 永远不可见，会把底栏高度压成 0（Tab 栏 + 迷你条一起消失）。
   */
  @Event onShowChange: (open: boolean) => void = (_open: boolean): void => {};
  /** Window width breakpoint for responsive result columns. */
  @Env(SystemProperties.BREAK_POINT) breakpointEnv: uiObserver.WindowSizeLayoutBreakpointInfo;
  /** Initial search query supplied by the route param (e.g. singer name). */
  @Param routeParam: Object = '';
  @Consumer('pageIndexInfos') pageStack: NavPathStack = new NavPathStack();
  /**
   * 本页**实际所在**的导航栈（由 `NavDestination.onReady` 给出，官方示例同款）。
   * 搜索页可能被推到壳层共享栈，也可能被推到首页 Tab 的内层栈，关闭时必须弹对应那个。
   */
  private ownStack: NavPathStack | undefined = undefined;
  @Local query: string = '';
  /** 输入中的联想候选（洛雪式：输入后下方弹出推荐） */
  @Local suggestWords: string[] = [];
  @Local showSuggest: boolean = false;
  private suggestTimerId: number = -1;
  /**
   * 程序化改 `query` 后要"吃掉"一次 `onChange`（不排联想请求）。
   * 见 `applyKeyword()` 的注释：点词条会先把 query 赋好，`onChange` 若照常排联想，
   * 联想层就会在搜索结果出来后再冒出来。
   */
  private suppressSuggestOnce: boolean = false;
  private suggestSeq: number = 0;
  @Local searching: boolean = false;
  // ── 分页（2026-11-17 新增：原来搜索结果只取第 1 页 20 条，滚到底不会继续）──
  /** 已加载到第几页（1 起）。只在「非综合」的单一结果页里推进。 */
  @Local resultPage: number = 1;
  /** 正在追加下一页（避免滚动触发重入） */
  @Local loadingMore: boolean = false;
  /** 已经到底（本页返回 0 条 / 不足一页） */
  @Local noMoreResults: boolean = false;
  /** 每页条数（与首屏一致，别各写各的） */
  private static readonly SEARCH_PAGE_SIZE: number = 20;
  /** 是否**真的发起过**一次搜索（空态提示只在搜过之后才显示，入场态不该出现）。 */
  @Local searchedOnce: boolean = false;
  @Local songs: LXSearchSong[] = [];
  @Local errorMsg: string = '';
  @Local playingNow: string = '';
  @Local appState: MusicAppState =
    AppStorageV2.connect(MusicAppState, AppStorageKeys.MUSIC_APP_STATE, () => new MusicAppState())!;
  @Local store: MusicStoreService = MusicStoreService.getInstance();
  @Local themeState: ThemeState =
    AppStorageV2.connect(ThemeState, AppStorageKeys.THEME_STATE, () => new ThemeState())!;
  @Local ambientState: AmbientState =
    AppStorageV2.connect(AmbientState, AppStorageKeys.AMBIENT_STATE, () => new AmbientState())!;
  /**
   * 参与搜索的平台：用户在「音源管理 → 平台管理」里勾选的**全部平台**，
   * 含 MusicFree 插件带来的哔哩哔哩 / YouTube 等（2026-11-09 用户要求共存）。
   * 在首帧后由 {@link rebuildSources} 从注册表生成，不再硬编码 6 个。
   */
  @Local sources: SourceCheck[] = [];
  /** Index of the selected source in {@link sourceSelectOptions}; 0 means all sources. */
  /** ③ 关注状态变更计数器（驱动重绘）。 */
  @Local followTick: number = 0;
  @Local selectedSourceIndex: number = 0;
  @Local searchSource: string = 'all';
  @Local showSources: boolean = false;
  @Local sourceMenuIds: string[] = ['all'];
  /** Display text of the selected source on the dropdown button. */
  @Local selectedSourceText: string = '全部';
  @Local sourceSelectOptions: SelectOption[] = [{ value: '全部' }];
  /** 搜索类别选项（歌曲/歌单/歌手/专辑）。 */
  private readonly modeSelectOptions: SelectOption[] = [
    { value: '歌曲' },
    { value: '歌单' },
    { value: '歌手' },
    { value: '专辑' }
  ];
  /**
   * 页签清单（用户 2026-10-20 截图）：**综合 / 歌曲 / 歌单 / 歌手 / 专辑**，纯文字胶囊。
   *
   * 第 0 格「综合」不对应 `searchMode`（那套枚举 0..3 是给"单类结果页"用的），
   * 它由 {@link overview} 单独控制；1..4 与 `searchMode` 0..3 一一对应。
   */
  private readonly tabLabels: string[] = ['综合', '歌曲', '歌单', '歌手', '专辑'];
  /**
   * 是否停在「综合」页签（用户 2026-10-20：综合页 = 歌手卡 + 歌曲区 + 专辑区 + 查看更多）。
   * 默认 true —— 一进来搜完就是综合页，与华为音乐一致。
   */
  @Local overview: boolean = true;
  @Local searchHistory: string[] = [];
  @Local hotWords: string[] = [];
  /** Lazily fetched cover urls keyed by source_songId. */
  @Local covers: Record<string, string> = {};
  /** In-flight cover keys to avoid duplicate requests while rows reappear. */
  private loadingCovers: Set<string> = new Set();
  /** Scroller of the result list, bound to the HDS title bar for the search-row hide. */
  private listScroller: Scroller = new Scroller();
  /** Result inset: measured title builders' bottom minus the actual content top. */
  @Local contentPaddingTop: number = 0;
  /** Window-space bottom edges measured from the actual HDS builders. */
  @Local searchRowBottomVp: number = 0;
  /** 搜索框实测宽度（给玻璃底板用） */
  /**
   * 搜索框实测宽度（给玻璃底板用）。
   * ★ 2026-11-21（用户："还是会发灰"）：**初值不能是 0** ——
   *   目标页第一帧 `onAreaChange` 还没回调，`ImmersiveSurface` 宽度为 0 ⇒ 飞行前几帧**没有玻璃**，
   *   只剩 `Search` 的透明底 ⇒ 看起来"变灰"。给一个屏幕宽度的合理估算值兜住首帧。
   */
  @Local searchBoxWidthVp: number = 300;
  @Local titleWidthVp: number = 0;
  @Local typeBarBottomVp: number = 0;

  /**
   * 页根在**窗口坐标**里的顶边 y（vp），由页根 `onAreaChange` 实测。
   *
   * ★ 2026-10-20（用户：「搜索页顶部怎么又一块空白。之前是正常的，你参考一下之前怎么写的」）：
   *   自绘顶栏后顶部留白**不能写死** —— `hideTitleBar(true)` 之后 HDS 的 NavDestination 究竟
   *   有没有把标题栏那 56vp 让出来，取决于系统版本，写死 `状态栏高度` 就会在"系统已经让过"的
   *   机型上**多空一条**。所以照其它页（`RecordListPage` / `MinePage`）的成熟做法：
   *   量盒顶 → 用 `PageTopInsetHelper.targetContentTopVp() - 标题栏高度` 反推"标题行顶边"，
   *   两者相减就是**还差多少**（盒顶已在标题行下方时正好为 0，不会多空）。
   */
  @Local boxTopVp: number = 0;
  /** Search mode: 0 = songs, 1 = playlists, 2 = singers, 3 = albums. */
  @Local searchMode: number = 0;
  /** Playlist search results. */
  @Local playlists: SearchPlaylistInfo[] = [];
  /** Singer search results (mode 2). */
  @Local singers: SingerInfo[] = [];
  /** Album search results (mode 3). */
  @Local albums: AlbumInfo[] = [];
  /** 批量下载共享选择状态（仅歌曲结果；长按行进入）。 */
  @Local selection: BatchSelectionStore = new BatchSelectionStore();
  /** 批量下载音质选择弹窗。 */
  @Local showQualitySheet: boolean = false;
  /** 批量音质弹层加载态 + 各音质大小文案（打开时实时查询回填）。 */
  @Local batchQualityLoading: boolean = false;
  @Local batchSizeText: Record<string, string> = {};
  private readonly qualityOptions: string[] =
    ['128k', '320k', 'flac', 'flac24bit', 'hires', 'atmos', 'atmos_plus', 'master'];

  /** 歌手/专辑搜索必须指定单一音源：这两种模式下源下拉不含「全部」。 */
  private sourceOptionsForMode(): SelectOption[] {
    if (this.searchMode === 2 || this.searchMode === 3) {
      return this.sourceSelectOptions.slice(1);
    }
    return this.sourceSelectOptions;
  }

  /** 当前模式下源下拉的选中下标（歌手/专辑模式把「全部」映射为第一个音源）。 */
  private displaySourceIndex(): number {
    const total: number = this.sourceOptionsForMode().length;
    if (total === 0) {
      return 0;
    }
    if (this.searchMode === 2 || this.searchMode === 3) {
      const v: number = this.selectedSourceIndex === 0 ? 0 : this.selectedSourceIndex - 1;
      return Math.min(Math.max(v, 0), total - 1);
    }
    return Math.min(Math.max(this.selectedSourceIndex, 0), total - 1);
  }

  /** 应用音源选择（semanticIndex: 0=全部，1..5=对应音源）并按需重搜。 */
  /** 平台 id → 语义下标：'all' = 0，其余按 @Local sources 顺序 +1；查不到回 0（宁可选全部，也不要越界闪退）。 */
  private sourceSemanticIndex(source: string): number {
    if (source === 'all') {
      return 0;
    }
    for (let i: number = 0; i < this.sources.length; i++) {
      if (this.sources[i].id === source) {
        return i + 1;
      }
    }
    return 0;
  }
  private applySourceSelection(semanticIndex: number): void {
    const max: number = this.sourceSelectOptions.length - 1;
    const index: number = semanticIndex < 0 ? 0 : (semanticIndex > max ? 0 : semanticIndex);
    this.selectedSourceIndex = index;
    this.selectedSourceText = index === 0 ? '全部' :
      this.sourceSelectOptions[index].value as string;
    for (let i: number = 0; i < this.sources.length; i++) {
      this.sources[i].checked = (index === 0) || (i === index - 1);
    }
    this.searchSource = index === 0 ? 'all' : this.sources[index - 1].id;
    this.showSources = false;
    this.store.setSearchSource(this.searchSource);
    hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'source-selected source=%{public}s searching=%{public}s',
      this.searchSource, String(this.searching));
    if (this.query.trim().length > 0) {
      void this.doSearch();
    }
  }

  /** 当前专辑搜索是否为酷我源（酷我结果不展示歌曲数）。 */
  private isKwAlbumSource(): boolean {
    return this.searchMode === 3 && this.currentSuggestSource() === 'kw';
  }

  private formatByteSize(n: number): string {
    if (n >= 1073741824) {
      return (n / 1073741824).toFixed(2) + 'GB';
    }
    return (n / 1048576).toFixed(1) + 'MB';
  }

  /** 批量已选歌曲（top-down 顺序）。 */
  private selectedSongs(): LXSearchSong[] {
    const out: LXSearchSong[] = [];
    for (let i: number = 0; i < this.songs.length; i++) {
      if (this.selection.keys.indexOf(this.songKey(this.songs[i])) >= 0) {
        out.push(this.songs[i]);
      }
    }
    return out;
  }

  /** 批量音质弹层大小列（打开时由真实音质查询回填）。 */
  private batchQualitySizeText(q: string): string {
    const text: string = this.batchSizeText[q];
    return text === undefined ? '' : text;
  }

  /** 打开批量音质弹层并并发拉取每首歌的真实音质+大小，按音质合计。 */
  private downloadSongs: LXSearchSong[] = [];

  private async openBatchQualitySheet(): Promise<void> {
    this.downloadSongs = this.selectedSongs().map((song: LXSearchSong): LXSearchSong => {
      return {
        source: song.source, songId: song.songId, name: song.name, singer: song.singer,
        albumName: song.albumName, albumId: song.albumId, interval: song.interval,
        img: song.img, types: song.types.slice()
      };
    });
    if (this.downloadSongs.length === 0) {
      return;
    }
    if (this.store.getDownloadQualityMode() === 'follow') {
      Logger.info('[RzdDownloadQuality] mode=follow direct entry=search-batch');
      await this.confirmBatchDownload('');
      return;
    }
    Logger.info('[RzdDownloadQuality] mode=manual picker-open entry=search-batch');
    this.showQualitySheet = true;
    this.batchQualityLoading = true;
    this.batchSizeText = {};
    const texts: Record<string, string> = {};
    const selected: LXSearchSong[] = this.downloadSongs.slice();
    if (selected.length > 0) {
      const tasks: Promise<LXQualityOption[]>[] = [];
      for (let i: number = 0; i < selected.length; i++) {
        tasks.push(lxGetQualityOptions(selected[i]));
      }
      const settled: PromiseSettledResult<LXQualityOption[]>[] = await Promise.allSettled(tasks);
      const totals: Record<string, number> = {};
      const known: Record<string, number> = {};
      for (let i: number = 0; i < settled.length; i++) {
        const r: PromiseSettledResult<LXQualityOption[]> = settled[i];
        if (r.status !== 'fulfilled') {
          continue;
        }
        const opts: LXQualityOption[] = r.value;
        for (let j: number = 0; j < opts.length; j++) {
          const o: LXQualityOption = opts[j];
          if (o.size > 0) {
            totals[o.type] = (totals[o.type] ?? 0) + o.size;
            known[o.type] = (known[o.type] ?? 0) + 1;
          }
        }
      }
      for (let i: number = 0; i < this.qualityOptions.length; i++) {
        const q: string = this.qualityOptions[i];
        const t: number = totals[q] ?? 0;
        const k: number = known[q] ?? 0;
        if (t > 0) {
          texts[q] = k >= selected.length ? '共约 ' + this.formatByteSize(t) :
            '已知 ≥ ' + this.formatByteSize(t);
        }
      }
    }
    this.batchSizeText = texts;
    this.batchQualityLoading = false;
  }

  /**
   * Recomputes the content top inset from the title row height + search row height.
   *
   * ★ 2026-10-11（用户：「我想让它延伸进状态栏」）：这段留白住在**滚动内容里**
   *   （`List.contentStartOffset`），页根 `NavDestination` 带
   *   `ignoreLayoutSafeArea([SYSTEM], [TOP, BOTTOM])` ⇒ 页面盒子从屏幕 **y=0** 起排
   *   （HDS 标题栏自己让位到 38..94）⇒ 要"静止时第一行落在标题栏下沿"，就必须写「状态栏 + 56」= 94。
   *   上滑时行从标题栏底下**再穿进状态栏** —— 靠 `List.clipContent(ContentClipMode.SAFE_AREA)`
   *   （List 默认是 `ContentClipMode.CONTENT_ONLY`，按内容区裁，行到状态栏那条就被切一刀）。
   */
  private refreshContentPaddingTop(): void {
    const bottom: number = Math.max(this.searchRowBottomVp, this.typeBarBottomVp);
    const inset: number = Math.max(0, bottom - this.boxTopVp);
    if (Math.abs(inset - this.contentPaddingTop) > 0.5) {
      this.contentPaddingTop = inset;
      hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
        'RzdSearchTitleMeasure rowBottom=%{public}f typeBottom=%{public}f boxTop=%{public}f inset=%{public}f',
        this.searchRowBottomVp, this.typeBarBottomVp, this.boxTopVp, inset);
    }
  }

  /** 当前搜索类别结果区是否为空（用于热搜/历史/空态渲染）。 */
  private resultEmpty(): boolean {
    if (this.searchMode === 1) {
      return this.playlists.length === 0;
    }
    if (this.searchMode === 2) {
      return this.singers.length === 0;
    }
    if (this.searchMode === 3) {
      return this.albums.length === 0;
    }
    return this.songs.length === 0;
  }

  /** 批量选择用的歌曲唯一 key。 */
  private songKey(song: LXSearchSong): string {
    return song.source + '_' + song.songId;
  }

  private toggleSelectAll(): void {
    if (this.songs.length > 0 && this.selection.keys.length >= this.songs.length) {
      this.selection.keys = [];
      return;
    }
    const keys: string[] = [];
    for (let i: number = 0; i < this.songs.length; i++) {
      keys.push(this.songKey(this.songs[i]));
    }
    this.selection.keys = keys;
  }

  private exitBatchMode(): void {
    this.selection.batchMode = false;
    this.selection.keys = [];
  }

  /** 按所选音质把勾选歌曲批量加入下载队列。 */
  private async confirmBatchDownload(quality: string): Promise<void> {
    const tasks: DownloadTask[] = [];
    for (const song of this.downloadSongs.slice()) {
      if (song.source.length > 0 && song.songId.length > 0) {
        const task: DownloadTask = new DownloadTask();
        task.source = song.source;
        task.songId = song.songId;
        task.name = song.name;
        task.singer = song.singer;
        task.quality = quality;
        task.imgUrl = song.img;
        task.albumName = song.albumName;
        tasks.push(task);
      }
    }
    this.showQualitySheet = false;
    this.exitBatchMode();
    const count: number = (await DownloadUtil.downloadBatch(tasks, this.getUIContext())).length;
    this.toast(count > 0 ? '已加入下载队列 ' + count + ' 首' : '没有新增下载任务');
  }

  /** True when the app currently renders in dark color mode (drives status bar icon color).
   *  Follows the app's own 日间/夜间/跟随系统 setting first, then the host context color mode. */
  private isDarkTheme(): boolean {
    const mode: number = this.store.getColorMode();
    if (mode === 0) {
      return false;
    }
    if (mode === 1) {
      return true;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (ctx === undefined || ctx.config === undefined) {
      return false;
    }
    return ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  /** 进页前先把状态栏图标色翻到本页应有的值，避免从首页（彩色 Hero 上白图标）push 过来时
   *  状态栏颜色比页面晚一帧更新、产生一小会割裂。 */
  /**
   * 预热状态栏文字色。
   *
   * ★ 性能（甲方 2026-10-20：「切换到搜索页有点卡」）：`setWindowSystemBarProperties` 是一次
   *   **窗口 IPC**，原来每次进搜索页都在 `aboutToAppear` 里同步调一次，正好压在转场首帧上。
   *   ⇒ 整个进程只做一次，且延到首帧之后。
   */
  private static statusBarPreapplied: boolean = false;

  private preapplyStatusBarColor(): void {
    if (OnlineSearchPage.statusBarPreapplied) {
      return;
    }
    OnlineSearchPage.statusBarPreapplied = true;
    setTimeout((): void => {
      const color: string = this.isDarkTheme() ? '#FFFFFF' : '#000000';
      try {
        WindowUtil.getInstance().setWindowSystemBarProperties({ statusBarContentColor: color });
      } catch (_err) {
        // 状态栏次要属性，失败不影响页面
      }
    }, 0);
  }

  /** 搜索框/Select 的磨砂强度，跟随软件内沉浸光感设置（与浮层迷你播放器一致）。 */
  private searchControlBlur(): BlurStyle {
    switch (this.ambientState.level) {
      case 1:
        return BlurStyle.COMPONENT_ULTRA_THIN;
      case 2:
        return BlurStyle.COMPONENT_THIN;
      case 3:
        return BlurStyle.COMPONENT_REGULAR;
      default:
        return BlurStyle.COMPONENT_ULTRA_THIN;
    }
  }

  /** 光感等级变化时重建标题栏缓存，让搜索框/Select 的背景材质实时跟随。 */
  @Monitor('ambientState.level')
  onAmbientLevelChanged(): void {
    this.cachedTitleBar = undefined;
  }

  /** 进页时间戳（性能取证用，见 `aboutToAppear` / 内容首帧日志）。 */
  private static enterAtMs: number = 0;

  aboutToAppear(): void {
    OnlineSearchPage.enterAtMs = Date.now();
    morphLog('target aboutToAppear entry-lab-v6 typebar=ComponentMaterial');
    this.onShowChange(true);
    this.refreshContentPaddingTop();
    // ★ 2026-10-24（甲方：「切换到搜索页会有点卡」）：
    //   `getSearchHistory()` / `getSearchSource()` 都是 **preferences（跨进程 IPC）同步读**，
    //   原来直接压在 `aboutToAppear` 里 = 正好卡在长镜头转场的第一帧上。
    //   ⇒ 和历史/热搜一起，统一挪到首帧之后（setTimeout 0）。
    this.preapplyStatusBarColor();
    setTimeout((): void => {
      this.searchHistory = this.store.getSearchHistory();
      this.syncSourcesIfNeeded();
      this.restoreSearchSource();
      void this.loadHotWords();
      hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
        'RzdSearchPerf deferred-init done after %{public}dms', OnlineSearchPage.enterAtMs > 0 ?
          Date.now() - OnlineSearchPage.enterAtMs : -1);
    }, 0);
    if (this.routeParam !== '' && typeof this.routeParam === 'string' && (this.routeParam as string).length > 0) {
      this.query = this.routeParam as string;
      void this.doSearch();
    } else {
      const initial: string = (this.routeParam as SearchRouteParam | undefined)?.query ?? '';
      if (initial.length > 0) {
        this.query = initial;
        void this.doSearch();
      }
    }
  }

  /**
   * 从平台注册表重建「参与搜索的平台」列表。
   *
   * 口径与「平台管理」完全一致：勾选的平台（含 MusicFree 动态平台）、按用户拖动顺序。
   * 重建时保留用户当前选中的平台（按 id 找回），避免平台探测回填后选中项跳回「全部」。
   */
  private rebuildSources(): void {
    const previous: string = this.searchSource;
    const apis = lxSourceManager.getApiList();
    const defs = platformRegistry.allPlatforms(apis);
    const next: SourceCheck[] = [];
    const opts: SelectOption[] = [{ value: '全部' }];
    const menuIds: string[] = ['all'];
    for (let i: number = 0; i < defs.length; i++) {
      if (!defs[i].sourceEnabled || !platformRegistry.isEnabled(defs[i].id)) {
        continue;
      }
      const label: string = defs[i].label;
      next.push(new SourceCheck(label, defs[i].id, true));
      opts.push({ value: label });
      menuIds.push(defs[i].id);
    }
    this.sources = next;
    this.sourceSelectOptions = opts;
    this.sourceMenuIds = menuIds;
    // 选中项按 id 重新定位；只有「全部」或原平台仍存在时才保留
    if (previous !== 'all') {
      const semantic: number = this.sourceSemanticIndex(previous);
      this.selectedSourceIndex = semantic;
      this.searchSource = semantic === 0 ? 'all' : previous;
      this.selectedSourceText = semantic === 0 ? '全部' :
        (this.sourceSelectOptions[semantic].value as string);
    }
  }

  /** 平台清单发生变化（导入/删除音源、平台勾选变化）时才重建，避免每帧重排。 */
  private syncSourcesIfNeeded(): void {
    const apis = lxSourceManager.getApiList();
    const defs = platformRegistry.allPlatforms(apis);
    const ids: string[] = [];
    for (let i: number = 0; i < defs.length; i++) {
      if (defs[i].sourceEnabled && platformRegistry.isEnabled(defs[i].id)) {
        ids.push(defs[i].id);
      }
    }
    const signature: string = ids.join(',');
    if (signature === this.sourcesSignature && this.sources.length > 0) {
      return;
    }
    this.sourcesSignature = signature;
    this.rebuildSources();
  }

  private sourcesSignature: string = '';

  /** Restores the persisted source selection; defaults to all sources. */
  private restoreSearchSource(): void {
    const cached: string = this.store.getSearchSource();
    let index: number = 0;
    for (let i: number = 0; i < this.sources.length; i++) {
      if (this.sources[i].id === cached) {
        index = i + 1;
        break;
      }
    }
    if (index < 0 || index > this.sources.length) {
      index = 0;
    }
    this.selectedSourceIndex = index;
    this.searchSource = index === 0 ? 'all' : this.sources[index - 1].id;
    this.selectedSourceText = index === 0 ? '全部' :
      (this.sourceSelectOptions.length > index ? this.sourceSelectOptions[index].value as string : '全部');
    for (let i: number = 0; i < this.sources.length; i++) {
      this.sources[i].checked = (index === 0) || (i === index - 1);
    }
  }

  /** Loads the QQ hot search words for the search hint area. */
  /**
   * 热搜词。
   *
   * ★ 性能（`切换到搜索页有点卡`）：原来是**每次进页面都发一次网络请求**，且首帧就在跑。
   *   改成：进程内缓存 + 首帧之后异步拉；有缓存就直接用，不再发请求。
   */
  private static hotWordsCache: string[] = [];

  private async loadHotWords(): Promise<void> {
    if (OnlineSearchPage.hotWordsCache.length > 0) {
      this.hotWords = OnlineSearchPage.hotWordsCache.slice(0, 10);
      return;
    }
    try {
      const words: string[] = await lxTxHotSearch();
      OnlineSearchPage.hotWordsCache = words.slice(0, 10);
      this.hotWords = OnlineSearchPage.hotWordsCache;
    } catch (_err) {
      // 热搜是装饰性内容，失败就留空
    }
  }

  /** 输入防抖后拉联想词（对齐 lx-music 搜索框下方候选） */
  private scheduleSuggest(value: string): void {
    const key: string = value.trim();
    if (this.suggestTimerId >= 0) {
      try {
        clearTimeout(this.suggestTimerId);
      } catch (_e) {
        // 定时器可能已触发/已清空：重复 clear 无害
      }
      this.suggestTimerId = -1;
    }
    if (key.length === 0) {
      this.suggestWords = [];
      this.showSuggest = false;
      return;
    }
    // 已有搜索结果时仍可显示联想，方便改关键词
    const seq: number = ++this.suggestSeq;
    this.suggestTimerId = setTimeout((): void => {
      void this.loadSuggest(key, seq);
    }, 280) as number;
  }

  private currentSuggestSource(): string {
    if (this.selectedSourceIndex <= 0) {
      return 'all';
    }
    const idx: number = this.selectedSourceIndex - 1;
    if (idx < 0 || idx >= this.sources.length) {
      return 'all';
    }
    return this.sources[idx].id;
  }

  private async loadSuggest(key: string, seq: number): Promise<void> {
    try {
      const words: string[] = await lxSearchSuggest(key, this.currentSuggestSource());
      if (seq !== this.suggestSeq) {
        return;
      }
      // 新数组引用，确保 ForEach 刷新
      this.suggestWords = words.slice();
      this.showSuggest = this.suggestWords.length > 0 && this.query.trim().length > 0;
      Logger.info('[搜索联想UI] n=' + this.suggestWords.length + ' src=' + this.currentSuggestSource());
    } catch (_e) {
      if (seq === this.suggestSeq) {
        this.suggestWords = [];
        this.showSuggest = false;
      }
    }
  }

  /**
   * 收起联想层。
   *
   * ★ 2026-10-20（用户：「**回车搜索时联想词不会消失**」）：
   *   原来这里只把 `showSuggest` 置 false，但 `scheduleSuggest` 那个 **280ms 防抖定时器还在跑**，
   *   定时器一到就把 `showSuggest` 又置回 true ⇒ 表现就是"按了回车，联想层过一会儿又冒出来"。
   *   现在顺手**清定时器**并 `suggestSeq++`（让已经在途的请求作废，不再写回状态）。
   */
  private hideSuggest(): void {
    this.showSuggest = false;
    this.suggestSeq++;
    if (this.suggestTimerId >= 0) {
      try {
        clearTimeout(this.suggestTimerId);
      } catch (_e) {
        // 定时器可能已触发/已清空：重复 clear 无害
      }
      this.suggestTimerId = -1;
    }
  }

  private pickSuggest(word: string): void {
    this.hideSuggest();
    this.suppressSuggestOnce = true;
    this.query = word;
    this.suggestWords = [];
    void this.doSearch();
  }

  /** Reloads search history when the store changes. */
  @Monitor('store.searchHistoryVersion')
  onSearchHistoryChanged(): void {
    this.searchHistory = this.store.getSearchHistory();
  }

  private toast(message: string): void {
    rdzToast(this.getUIContext(), message, 2000);
  }

  private sourceColor(source: string): string {
    // ★ 2026-11-14：品牌色统一取 `platformBrandColor()`（唯一一份，含 `qs` 汽水）
    const color: string = platformBrandColor(source);
    return color.length > 0 ? color : '#6B6B6B';
  }

  /** 菜单条目文字（聚合用中文，其余走平台名）。 */
  private sourceMenuLabel(source: string): string {
    return this.sourceLabel(source);
  }

  private sourceLabel(source: string): string {
    // 平台一行 = 一个来源；MusicFree 的名字跟随源名（小蜗 / 元力KW），洛雪用中文名
    return platformRegistry.labelOf(source);
  }

  /** Result columns template per width breakpoint: 1 (SM) / 2 (MD) / 3 (LG) / 4 (XL). */
  private resultColumnsTemplate(): string {
    return new BreakpointType<string>(
      '1fr',
      '1fr 1fr',
      '1fr 1fr 1fr',
      '1fr 1fr 1fr 1fr'
    ).getValue(this.breakpointEnv.widthBreakpoint);
  }

  /** Responsive lane count for the results List (1/2/3/4 columns). */
  private resultLaneCount(): number {
    return new BreakpointType<number>(1, 2, 3, 4).getValue(this.breakpointEnv.widthBreakpoint);
  }

  /**
   * 应用「音源管理 → 平台管理」的用户偏好（2026-11-08）：
   *   1. 过滤掉用户停用的平台；
   *   2. 按用户长按拖动出来的平台顺序排序。
   * 只作用于「本次真正要请求的平台列表」，不改 this.sources 数组本身 ——
   * 那套数组与 sourceMenuIds / sourceSelectOptions 的语义下标（0=全部，1..5）是硬绑定，
   * 重排会让下拉菜单与选源错位。
   */
  private applyPlatformPrefs(ids: string[]): string[] {
    return platformRegistry.sortIds(platformRegistry.filterEnabled(ids));
  }

  /** Cache key for the current query + enabled sources. */
  private searchCacheKey(): string {    const active: string[] = [];
    for (let i: number = 0; i < this.sources.length; i++) {
      if (this.sources[i].checked) {
        active.push(this.sources[i].id);
      }
    }
    const activeWithPrefs: string[] = this.applyPlatformPrefs(active);
    // ★ 2026-11-02：`|v2` = 结果口径版本号。
    //   上一版综合页**只搜第一个勾选音源**，却用"全部勾选音源"当缓存 key ⇒
    //   老缓存里躺着"只有一个平台"的假聚合结果。换口径必须换 key，否则用户看到
    //   的仍是旧的那一份（而且怎么重搜都被缓存挡住）。以后聚合口径再变就继续 +1。
    return this.query.trim() + '|' + activeWithPrefs.join(',') + '|v3';
  }

  /**
   * 点词条（最近搜索 / 热搜）发起搜索。
   *
   * ★★ 2026-10-20（用户：「点击词条搜索后会出现联想词（之前修过一次）」—— 回归了）：
   *   真因是 `this.query = keyword` 是**程序化赋值**，`Search.onChange` 照样会触发 ⇒
   *   `scheduleSuggest()` 又排了一个 280ms 的联想请求，定时器一到联想层就冒出来。
   *   上一轮只清了 `doSearch()` 之前的那批定时器，清不到"赋值之后新排的那个"。
   *   现在用 `suppressSuggestOnce` 标记：程序化赋值后**第一次** `onChange` 只同步值、不排联想。
   */
  private applyKeyword(keyword: string): void {
    this.hideSuggest();
    this.suppressSuggestOnce = true;
    this.query = keyword;
    void this.doSearch();
  }

  private searchRequestRunning: boolean = false;
  private searchRequestQueued: boolean = false;
  private searchDisposed: boolean = false;

  /** Serialize changes so the latest selected source always receives a fresh result pass. */
  private async doSearch(): Promise<void> {
    this.searchRequestQueued = true;
    if (this.searchRequestRunning || this.searchDisposed) {
      return;
    }
    this.searchRequestRunning = true;
    try {
      while (this.searchRequestQueued && !this.searchDisposed) {
        this.searchRequestQueued = false;
        hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
          'RzdSearchSource request start source=%{public}s', this.currentSuggestSource());
        await this.doSearchOnce();
        hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
          'RzdSearchSource request end queued=%{public}s', String(this.searchRequestQueued));
      }
    } finally {
      this.searchRequestRunning = false;
      this.searching = false;
    }
  }

  aboutToDisappear(): void {
    this.searchDisposed = true;
    this.searchRequestQueued = false;
    this.hideSuggest();
    this.appState.selectionActive = false;
    morphLog('target aboutToDisappear');
    // ⚠️ 这里**不要**再 `onShowChange(false)`：它在转场那一帧里改壳层状态（底栏高度 0→56），
    //    壳层随即重排，源节点（首页的 Search）被推迟到下一帧才创建 ⇒ 两端配不成一对 ⇒ 退出没有动画。
    //    真机日志实证：target disappear → target aboutToDisappear → bar searching=false → source appear。
    //    底栏恢复改到 `closeSearch()` 的 animateTo.onFinish 里。
  }

  private async doSearchOnce(): Promise<void> {
    // ★ 2026-10-20（用户：「点击词条跳转搜索时还会显示联想词」）：真因是这里只把
    //   `showSuggest` 置 false、**没清 280ms 防抖定时器**，定时器一到又把联想层打开。
    //   `hideSuggest()` 现在会一起 clearTimeout + `suggestSeq++`，所以这里统一走它
    //   （回车提交、点词条、点联想词三条路都覆盖）。
    this.hideSuggest();
    this.suggestWords = [];
    if (this.query.trim().length === 0) {
      return;
    }
    // 平台清单可能在别处被改过（导入 MusicFree 订阅、平台管理勾选）——搜索前对齐一次
    this.syncSourcesIfNeeded();
    this.searching = true;
    this.searchedOnce = true;
    this.errorMsg = '';
    // ★ 用户 2026-10-20：综合页要**一次**同时拿到歌曲/歌手/专辑（三份并发），
    //   任一有结果就清掉错误提示（单类搜索各自会写 errorMsg，这里统一兜回来）。
    if (this.overview) {
      this.songs = [];
      this.singers = [];
      this.playlists = [];
      this.albums = [];
      this.covers = {};
      await Promise.all([this.doSongSearch(), this.doSingerSearch(), this.doAlbumSearch(),
        this.doPlaylistSearch()]);
      if (this.songs.length > 0 || this.singers.length > 0 || this.albums.length > 0 ||
        this.playlists.length > 0) {
        this.errorMsg = '';
        this.store.addSearchHistory(this.query);
      }
      this.searching = false;
      hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
        'overview songs=%{public}d singers=%{public}d albums=%{public}d playlists=%{public}d',
        this.songs.length, this.singers.length, this.albums.length, this.playlists.length);
      return;
    }
    if (this.searchMode === 1) {
      this.playlists = [];
      await this.doPlaylistSearch();
      this.searching = false;
      return;
    }
    if (this.searchMode === 2) {
      this.singers = [];
      await this.doSingerSearch();
      this.searching = false;
      return;
    }
    if (this.searchMode === 3) {
      this.albums = [];
      await this.doAlbumSearch();
      this.searching = false;
      return;
    }
    await this.doSongSearch();
    this.searching = false;
    return;
  }

  /**
   * 歌曲搜索（用户 2026-10-20：「综合」页签要一次同时有歌曲/歌手/专辑）。
   *
   * 从 `doSearch()` 里**原样抽出来**，不碰 `this.searching`（由调用方管），
   * 这样「综合」页签可以 `Promise.all` 三份搜索，「歌曲」页签仍走原来的单份路径。
   */
  /**
   * 本次搜索要走哪些音源。
   *
   * ★ 2026-10-20（用户：「搜索页还是卡」）：综合页要同时拉 歌曲/歌手/专辑 三份，
   *   若再乘上"已勾选的 N 个音源"就是十几条并发请求，进页面会明显卡。
   *   ⇒ **综合页只取第一个勾选的音源**；单类页签（歌曲/歌单/歌手/专辑）保持原样，全勾的都搜。
   */
  private searchSources(): string[] {
    const checked: string[] = [];
    for (let i: number = 0; i < this.sources.length; i++) {
      if (this.sources[i].checked) {
        checked.push(this.sources[i].id);
      }
    }
    // 平台管理偏好：停用平台不搜、按用户拖动顺序排，综合页再取排第一的那个。
    const prefs: string[] = this.applyPlatformPrefs(checked);
    const effective: string[] = prefs.length > 0 ? prefs : platformRegistry.sortIds(checked);
    if (this.overview) {
      return effective.length > 0 ? [effective[0]] : [];
    }
    return effective;
  }

  private async doSongSearch(): Promise<void> {
    this.songs = [];
    this.covers = {};
    // 新一轮搜索：分页状态归零（否则上一轮的 "已到底" 会让新结果无法继续加载）
    this.resultPage = 1;
    this.noMoreResults = false;
    // ★★★ 2026-11-02（用户：「搜索选聚合，结果却只有酷我」）：
    //   根因就是这一行 —— `searchSources()` 在**综合页**只返回**第一个勾选**的音源
    //   （2026-10-20 为了"进页面不卡"做的取舍），而综合页默认就是「聚合」，
    //   勾选顺序里 kw 常排第一 ⇒ 屏上永远只有酷我。
    //   更糟的是缓存 `searchCacheKey()` 用的是**全部**勾选音源 ⇒
    //   把"只搜了一个源"的结果当成"全量聚合结果"缓存起来，之后再搜也拿不到别的平台。
    //   ⇒ 综合页的歌曲这一路改成**全部勾选音源并发**（与歌手/专辑同一口径）。
    //   ⚠️ 并发量：每个音源 1 条请求 / 20 条结果，最多 7 个音源；与"全勾选 + 三份搜索"相比
    //     只是歌曲这一路从 1 条变成 N 条，仍在同一次 `Promise.all` 里，不增加屏上节点。
    const activeSources: string[] = this.overview ? this.overviewFallbackSources() : this.searchSources();
    if (activeSources.length === 0) {
      return;
    }
    const cacheKey: string = this.searchCacheKey();
    const cached: string = this.store.getSearchResultCache(cacheKey);
    if (cached.length > 0) {
      try {
        const parsed: LXSearchSong[] = JSON.parse(cached) as LXSearchSong[];
        if (parsed !== undefined && parsed.length > 0) {
          this.songs = parsed;
          this.searching = false;
          this.covers = {};
          return;
        }
      } catch (_err) {
        // corrupt cache: fall through to a fresh search
      }
    }
    let all: LXSearchSong[] = [];
    const searchPromises: Promise<LXSearchResult>[] = [];
    for (let i: number = 0; i < activeSources.length; i++) {
      // 统一路由：洛雪平台走内置接口，MusicFree 平台走它对应的插件（一源一平台）
      searchPromises.push(searchPlatformSongs(activeSources[i], this.query, 1, 20));
    }
    const results: PromiseSettledResult<LXSearchResult>[] = await Promise.allSettled(searchPromises);
    for (let i: number = 0; i < results.length; i++) {
      const r: PromiseSettledResult<LXSearchResult> = results[i];
      if (r.status === 'fulfilled' && r.value.list !== undefined) {
        for (let j: number = 0; j < r.value.list.length; j++) {
          all.push(r.value.list[j]);
        }
      }
    }
    this.songs = all;
    if (all.length > 0) {
      this.store.setSearchResultCache(cacheKey, JSON.stringify(all));
    }
    if (all.length === 0) {
      this.errorMsg = '未找到结果，请检查网络';
    } else {
      this.store.addSearchHistory(this.query);
    }
  }

  /** Searches playlists across the enabled sources. */
  /**
   * 滚到底 → 追加下一页（**只在「歌曲」这一页生效**）。
   *
   * ★ 2026-11-17：搜索结果原来只有第 1 页 20 条，滚到底什么都不会发生 —— 用户得换关键词。
   *   这里按 `resultPage` 只推进「歌曲」这一路：
   *   · 综合页（`overview`）不做 —— 它把多个音源的第 1 页拼在一起，页号语义会乱；
   *   · 歌单/歌手/专辑结果是聚合去重后的少量条目，多数场景一页就到底，先不做，
   *     直接置 `noMoreResults`（免得每次滚到底都白跑一次网络）。
   *   · 返回 0 条 或 不足一页 ⇒ 到底。
   */
  private async loadMore(): Promise<void> {
    if (this.searching || this.loadingMore || this.noMoreResults) {
      return;
    }
    if (this.query.trim().length === 0 || this.overview || this.searchMode !== 0) {
      return;
    }
    this.loadingMore = true;
    try {
      const next: number = this.resultPage + 1;
      const sources: string[] = this.searchSources();
      if (sources.length === 0) {
        this.noMoreResults = true;
        return;
      }
      const promises: Promise<LXSearchResult>[] = [];
      for (let i: number = 0; i < sources.length; i++) {
        promises.push(searchPlatformSongs(sources[i], this.query, next,
          OnlineSearchPage.SEARCH_PAGE_SIZE));
      }
      const settled: PromiseSettledResult<LXSearchResult>[] = await Promise.allSettled(promises);
      // 去重键用「源 + 歌曲 id」：多源并发时同一首会出现在不同平台，各自保留
      const seen: Set<string> = new Set<string>();
      for (let i: number = 0; i < this.songs.length; i++) {
        seen.add(this.songs[i].source + '_' + this.songs[i].songId);
      }
      const added: LXSearchSong[] = [];
      let rawCount: number = 0;
      for (let i: number = 0; i < settled.length; i++) {
        const r: PromiseSettledResult<LXSearchResult> = settled[i];
        if (r.status !== 'fulfilled' || r.value.list === undefined) {
          continue;
        }
        rawCount += r.value.list.length;
        for (let j: number = 0; j < r.value.list.length; j++) {
          const item: LXSearchSong = r.value.list[j];
          const key: string = item.source + '_' + item.songId;
          if (seen.has(key)) {
            continue;
          }
          seen.add(key);
          added.push(item);
        }
      }
      if (added.length > 0) {
        this.songs = this.songs.concat(added);
      }
      this.resultPage = next;
      // 每源都没返回 / 每源都不足一页 ⇒ 到底
      const perSourceShort: boolean = rawCount <= sources.length * OnlineSearchPage.SEARCH_PAGE_SIZE;
      if (rawCount === 0 || (perSourceShort && added.length === 0)) {
        this.noMoreResults = true;
      }
      Logger.info('[搜索分页] page=' + next + ' 新增=' + added.length + ' 总=' + this.songs.length +
        ' 到底=' + this.noMoreResults);
    } catch (e) {
      Logger.warn('[搜索分页] 失败: ' + JSON.stringify(e).substring(0, 140));
    } finally {
      this.loadingMore = false;
    }
  }

  private async doPlaylistSearch(): Promise<void> {
    const activeSources: string[] = this.searchSources();
    if (activeSources.length === 0) {
      this.errorMsg = '请至少选择一个音源';
      return;
    }
    const all: SearchPlaylistInfo[] = [];
    for (let i: number = 0; i < activeSources.length; i++) {
      try {
        const list: SearchPlaylistInfo[] =
          await searchPlatformSheets(activeSources[i], this.query, 1);
        for (let j: number = 0; j < list.length; j++) {
          all.push(list[j]);
        }
      } catch (_err) {
        // skip failing source
      }
    }
    this.playlists = all;
    if (all.length === 0) {
      this.errorMsg = '未找到相关歌单，请检查网络';
    } else {
      this.store.addSearchHistory(this.query);
    }
  }

  /**
   * 「综合」页签的歌手/专辑要有兜底音源。
   *
   * ★ 用户 2026-10-20：「我们原本的搜索页的综合不止有歌曲，还有歌手啥的」——
   *   `searchSources()` 在综合页只返回**第一个勾选**的音源（当时为了不卡做的取舍），
   *   而个别平台的歌手/专辑接口会返回空 ⇒ 综合页就只剩歌曲。
   *   ⇒ 综合页先把所有勾选音源都试一遍（歌手/专辑各一次请求、命中即停），
   *     单类页签仍走 `searchSources()` 的原口径。
   */
  private overviewFallbackSources(): string[] {
    const checked: string[] = [];
    for (let i: number = 0; i < this.sources.length; i++) {
      if (this.sources[i].checked) {
        checked.push(this.sources[i].id);
      }
    }
    const all: string[] = checked.length > 0 ? checked : [];
    if (all.length === 0) {
      for (let i: number = 0; i < this.sources.length; i++) {
        all.push(this.sources[i].id);
      }
    }
    // 综合页的兜底链也按平台管理顺序走：用户拖到前面的平台优先命中。
    const prefs: string[] = this.applyPlatformPrefs(all);
    return prefs.length > 0 ? prefs : platformRegistry.sortIds(all);
  }

  /** Searches singers across the enabled sources (geuz source codes). */
  private async doSingerSearch(): Promise<void> {
    // 歌手/专辑是内置接口能力，MusicFree 插件（含 B 站这类独有平台）没有对应方法，跳过
    const activeSources: string[] = (this.overview ? this.overviewFallbackSources() : this.searchSources())
      .filter((id: string): boolean => platformRegistry.isBuiltin(id));
    if (activeSources.length === 0) {
      this.singers = [];
      return;
    }
    const all: SingerInfo[] = [];
    for (let i: number = 0; i < activeSources.length; i++) {
      try {
        const code: number = sourceToCode(activeSources[i]);
        const result = await searchSingers(code, this.query, 1);
        for (let j: number = 0; j < result.list.length; j++) {
          const singer: SingerInfo = result.list[j];
          singer.id = code + '_' + singer.id;
          all.push(singer);
        }
        hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
          'singer source=%{public}s hits=%{public}d', activeSources[i], result.list.length);
      } catch (err) {
        hilog.warn(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
          'singer source=%{public}s failed %{public}s', activeSources[i], JSON.stringify(err));
      }
      // 综合页：拿到就停，避免多平台重复拉同一批歌手。
      if (this.overview && all.length > 0) {
        break;
      }
    }
    this.singers = all;
    if (all.length === 0) {
      this.errorMsg = '未找到相关歌手，请检查网络';
    } else {
      this.store.addSearchHistory(this.query);
    }
  }

  /** Searches albums across the enabled sources. */
  private async doAlbumSearch(): Promise<void> {
    const activeSources: string[] = (this.overview ? this.overviewFallbackSources() : this.searchSources())
      .filter((id: string): boolean => platformRegistry.isBuiltin(id));
    if (activeSources.length === 0) {
      this.albums = [];
      return;
    }
    const all: AlbumInfo[] = [];
    for (let i: number = 0; i < activeSources.length; i++) {
      try {
        const code: number = sourceToCode(activeSources[i]);
        const result = await searchAlbums(code, this.query, 1);
        for (let j: number = 0; j < result.list.length; j++) {
          const album: AlbumInfo = result.list[j];
          // ★★★ 2026-11-19（用户：「酷我的专辑搜索有问�题；QQ 有的能打开有的打不开」）：
          //   这里原来**只 push 不加来源**，而点击时把 source 写死成 2（网易）⇒
          //   拿酷我/QQ/酷狗/咪咕的专辑 id 去问网易 ⇒ 打不开。
          //   与歌手那条对齐：id 前缀带上来源 code（`4_12345`）。
          album.id = code + '_' + album.id;
          all.push(album);
        }
        hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
          'album source=%{public}s hits=%{public}d', activeSources[i], result.list.length);
      } catch (err) {
        hilog.warn(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
          'album source=%{public}s failed %{public}s', activeSources[i], JSON.stringify(err));
      }
      if (this.overview && all.length > 0) {
        break;
      }
    }
    this.albums = all;
    if (all.length === 0) {
      this.errorMsg = '未找到相关专辑，请检查网络';
    } else {
      this.store.addSearchHistory(this.query);
    }
  }

  /** Opens a playlist detail by routing to the shared playlist detail page. */
  private openPlaylist(p: SearchPlaylistInfo): void {
    const param = new ToplistRouteParam();
    param.sectionType = 'onlinePlaylist';
    param.playlistId = p.id;
    param.onlineSource = p.source;
    param.listTitle = p.name;
    // 歌单自己的封面随路由带下去：详情页 Hero 用它，而不是第一首歌的封面
    param.listCover = p.coverUrl;
    // ★ 2026-11-19（用户）：搜索页进来时手动隐藏了壳层底栏 ⇒ 跳到二级页前**恢复**，
    //   否则那个页面会看到"没有播放条"，或者（更糟）被我们手绘一条之后变成**两条**。
    this.onShowChange(false);
    this.pageStack.pushPathByName(RouterUrlConstants.PLAYLIST_DETAIL, param);
  }

  /** Converts a fetched playlist song into a playable queue record. */
  private searchPlaylistSongToRecord(s: SearchPlaylistSong): PlayedSongRecord {
    const record = new PlayedSongRecord();
    record.songId = s.songId;
    record.name = s.name;
    record.singer = s.singer;
    record.albumName = s.album;
    record.albumId = '';
    record.source = s.source;
    record.interval = s.interval;
    record.img = s.picUrl;
    record.time = Date.now();
    return record;
  }

  /** Fetches playlist songs and appends them to the current play queue. */
  private async addPlaylistToQueue(p: SearchPlaylistInfo): Promise<void> {
    try {
      const songs: SearchPlaylistSong[] = await PlaylistSearchApi.getPlaylistDetail(p.source, p.id);
      if (songs.length === 0) {
        rdzToast(this.getUIContext(), '歌单为空或获取失败', 2000);
        return;
      }
      const queue = this.appState.playQueue;
      for (let i = 0; i < songs.length; i++) {
        const item = new SongItem();
        item.id = Date.now() + i;
        item.title = songs[i].name;
        item.singer = songs[i].singer;
        item.source = songs[i].source;
        item.songId = songs[i].songId;
        item.albumName = songs[i].album;
        item.cover = songs[i].picUrl;
        item.url = '';
        item.lyricText = '';
        queue.push(item);
      }
      this.appState.playQueue = [...queue];
      this.getUIContext().getPromptAction().showToast(
        { message: '已添加 ' + songs.length + ' 首到播放列表', duration: 2000 });
    } catch (_err) {
      rdzToast(this.getUIContext(), '获取歌单失败', 2000);
    }
  }

  /** Fetches playlist songs and saves them into a brand-new playlist named after it. */
  /**
   * 收藏 / 取消收藏这张**在线歌单**（写 `favorite_playlists`，我的页「收藏歌单」那一段读它）。
   *
   * 只存"身份 + 展示信息"（id / source / 名字 / 作者 / 曲目数 / 封面），**不拉歌曲列表**——
   * 收藏是"留着以后听"的动作，不是导入；要落到本地歌单请用菜单里的「导入为我的歌单」。
   * 已经收藏过的再点 = 取消收藏（同一颗星在平台音乐页也能取消，两处同一份数据）。
   */
  private collectPlaylist(p: SearchPlaylistInfo): void {
    const store = this.store;
    if (store.isFavoritePlaylist(p.source, p.id)) {
      store.removeFavoritePlaylist(p.source, p.id);
      rdzToast(this.getUIContext(), '已取消收藏', 1800);
      return;
    }
    const entry = new FavoriteEntry();
    entry.id = p.id;
    entry.source = p.source;
    entry.name = p.name.length > 0 ? p.name : '在线歌单';
    entry.sub = p.creator.length > 0 ? p.creator : sourceName(p.source);
    entry.count = p.trackCount;
    entry.img = p.coverUrl;
    entry.time = Date.now();
    store.addFavoritePlaylist(entry);
    this.getUIContext().getPromptAction().showToast(
      { message: '已收藏', duration: 1500 });
  }

  private async addPlaylistToMine(p: SearchPlaylistInfo): Promise<void> {
    try {
      const songs: SearchPlaylistSong[] = await PlaylistSearchApi.getPlaylistDetail(p.source, p.id);
      if (songs.length === 0) {
        rdzToast(this.getUIContext(), '歌单为空或获取失败', 2000);
        return;
      }
      const store = this.store;
      const created = store.createPlaylist(p.name.length > 0 ? p.name : '导入的歌单');
      const targetId: string = created.id;
      // ★ 导入时把**源歌单封面**一起存下来：在线歌单自带封面，存了之后列表与详情页大图
      //   都能显示（以前没存，详情页就只能显示占位图 —— 用户反馈的「导入的歌单没封面」）。
      //   源歌单没给封面时退一步用第一首歌的专辑图（导入这一刻的快照）。
      const cover: string = p.coverUrl.length > 0 ? p.coverUrl : (songs[0].picUrl ?? '');
      if (cover.length > 0) {
        store.setPlaylistCover(targetId, cover);
      }
      let added = 0;
      for (let i = 0; i < songs.length; i++) {
        const record = this.searchPlaylistSongToRecord(songs[i]);
        if (store.addSongToPlaylist(targetId, record)) {
          added++;
        }
      }
      this.getUIContext().getPromptAction().showToast(
        { message: '已创建歌单「' + created.name + '」并添加 ' + added + ' 首', duration: 2200 });
    } catch (_err) {
      rdzToast(this.getUIContext(), '获取歌单失败', 2000);
    }
  }

  /** Cover cache key for a search song. */
  private coverKeyOf(song: LXSearchSong): string {
    return song.source + '_' + song.songId;
  }

  /** Cover source for a song row: cached cover first, then the search-provided one, then placeholder. */
  private songCover(song: LXSearchSong): ResourceStr {
    const key: string = this.coverKeyOf(song);
    const cached: string | undefined = this.covers[key];
    if (cached !== undefined && cached.length > 0) {
      return cached;
    }
    if (song.img.length > 0) {
      return song.img;
    }
    return $r('app.media.ic_avatar1');
  }

  /** Loads the cover of a song on demand when its row becomes visible. */
  private async loadSongCover(song: LXSearchSong): Promise<void> {
    if (song.img.length > 0) {
      return;
    }
    const key: string = this.coverKeyOf(song);
    if (this.covers[key] !== undefined || this.loadingCovers.has(key)) {
      return;
    }
    this.loadingCovers.add(key);
    try {
      const pic: string = await lxGetPicFallback(song.source, song.songId, song.albumId, song.name, song.singer);
      if (pic.length > 0) {
        const next: Record<string, string> = {};
        const keys: string[] = Object.keys(this.covers);
        for (let i: number = 0; i < keys.length; i++) {
          next[keys[i]] = this.covers[keys[i]];
        }
        next[key] = pic;
        this.covers = next;
      }
    } catch (_err) {
      // keep default cover
    }
    this.loadingCovers.delete(key);
  }

  private toggleFavorite(song: LXSearchSong): void {
    if (this.store.isFavorite(song.source, song.songId)) {
      this.store.removeFavorite(song.source, song.songId);
    } else {
      const record = new PlayedSongRecord();
      record.songId = song.songId;
      record.name = song.name;
      record.singer = song.singer;
      record.albumName = song.albumName;
      record.source = song.source;
      record.interval = song.interval;
      record.img = song.img;
      // 搜歌结果未播放就收藏,quality 留空;后续点开播放时 OnlinePlayUtil
      // playRecord 会通过 refreshFavoriteQuality 自动回填。
      record.quality = '';
      record.time = Date.now();
      this.store.addFavorite(record);
    }
  }

  /** 播放前把懒加载到的封面写回歌曲数据，保证播放页/迷你条显示封面。 */
  private fillCover(song: LXSearchSong): void {
    if (song.img.length > 0) {
      return;
    }
    const cached: string | undefined = this.covers[this.coverKeyOf(song)];
    if (cached !== undefined && cached.length > 0) {
      song.img = cached;
    }
  }

  private playSong(song: LXSearchSong): void {
    this.fillCover(song);
    void OnlinePlayUtil.playSearchSong(this.appState, song, this.getUIContext());
  }

  private playAll(): void {
    for (let i = 0; i < this.songs.length; i++) {
      this.fillCover(this.songs[i]);
    }
    void OnlinePlayUtil.playList(this.appState, this.songs, 0, this.getUIContext());
  }

  /** Formats a play count for display (e.g. 1.2万). */
  private formatCount(n: number): string {
    if (n >= 100000000) {
      return (n / 100000000).toFixed(1) + '亿';
    }
    if (n >= 10000) {
      return (n / 10000).toFixed(1) + '万';
    }
    return String(n);
  }

  /** Playlist search result row. */
  @Builder
  private PlaylistRow(p: SearchPlaylistInfo) {
    Row({ space: 12 }) {
      if (p.coverUrl.length > 0) {
        Image(p.coverUrl)
          .width(48)
          .height(48)
          .borderRadius($r('sys.float.corner_radius_level3'))
          .objectFit(ImageFit.Cover)
      } else {
        Row() {
          SymbolGlyph($r('sys.symbol.music_note_list'))
            .fontSize(18)
            .fontColor([$r('sys.color.font_tertiary')])
        }
        .width(48)
        .height(48)
        .borderRadius($r('sys.float.corner_radius_level3'))
        .backgroundColor($r('sys.color.background_tertiary'))
        .justifyContent(FlexAlign.Center)
      }
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          Text(this.sourceLabel(p.source))
            .fontSize($r('sys.float.Caption_S'))
            .padding({ left: 4, right: 4, top: 1, bottom: 1 })
            .borderRadius($r('sys.float.corner_radius_level2'))
            .fontColor($r('sys.color.font_on_primary'))
            .backgroundColor(this.sourceColor(p.source))
          Text(p.name)
            .fontSize($r('sys.float.Body_L'))
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Start)
            .layoutWeight(1)
        }
        .width('100%')
        Text(`${p.creator}${p.creator.length > 0 ? ' · ' : ''}${this.formatCount(p.playCount)}播放 · ${p.trackCount}首`)
          .fontSize($r('sys.float.Caption_M'))
          .fontColor($r('sys.color.font_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      SymbolGlyph($r('sys.symbol.dot_grid_1x2_circle'))
        .fontSize(18)
        .fontColor([$r('sys.color.font_tertiary')])
        .margin({ right: 4 })
        .bindMenu([
          {
            // ★ 用户 2026-10-11：「歌单菜单添加到我的歌单行为从创建一个歌单改为收藏该歌单」。
            //   原来这一项 = `addPlaylistToMine()`（拉全量歌曲、`createPlaylist()` 落一张本地歌单）。
            //   现在改成**收藏该在线歌单**（写 `MusicStoreService` 的 `favorite_playlists`），
            //   与「我的 → 歌单卡 → 收藏歌单」那一段同一份数据；导入能力保留为下面单独一项，
            //   免得多出来的歌单没人知道从哪来（能力一个都没丢）。
            value: '收藏该歌单',
            action: (): void => {
              this.collectPlaylist(p);
            }
          },
          {
            value: '导入为我的歌单',
            action: (): void => {
              void this.addPlaylistToMine(p);
            }
          },
          {
            value: '添加到播放列表',
            action: (): void => {
              void this.addPlaylistToQueue(p);
            }
          }
        ], {
          backgroundBlurStyle: appBarBlurStyle(),
          backgroundColor: $r('app.color.menu_surface'),
        })
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(18)
        .fontColor([$r('sys.color.font_tertiary')])
    }
    .width('100%')
    .padding({ top: 8, bottom: 8, left: 16, right: 16 })
    // ★ 2026-10-20（用户：「专辑和歌手怎么还是卡片」）⇒ 歌单行同样去卡片、改分隔线
    .border({ width: { bottom: 0.5 }, color: $r('sys.color.comp_divider') })
    .onClick(() => {
      void this.openPlaylist(p);
    })
  }

  /** 歌手 id 形如 `source_rawId`（见 `doSingerSearch`）：拆出音源号。 */
  private singerSource(s: SingerInfo): number {
    const sep: number = s.id.indexOf('_');
    return sep > 0 ? Number(s.id.substring(0, sep)) : 2;
  }

  /** 歌手 id 里真正的原始 id（去掉 `source_` 前缀）。 */
  private singerRawId(s: SingerInfo): string {
    const sep: number = s.id.indexOf('_');
    return sep > 0 && sep < s.id.length - 1 ? s.id.substring(sep + 1) : s.id;
  }

  /** 是否已关注（关注 = 收藏歌手，与「我的 → 关注」页共用同一份数据）。 */
  private isFollowingSinger(s: SingerInfo): boolean {
    // ③ 关注状态存在 MusicStoreService（非 V2 可观察对象）里，改完界面不会自己刷新。
    //   这里读一下 @Local 计数器，让关注/取关后的重绘能立刻发生。
    if (this.followTick >= 0) {
      return this.store.isFavoriteArtist(String(this.singerSource(s)), this.singerRawId(s));
    }
    return false;
  }

  /** 关注 / 取消关注。 */
  private toggleFollowSinger(s: SingerInfo): void {
    const source: string = String(this.singerSource(s));
    const rawId: string = this.singerRawId(s);
    if (this.store.isFavoriteArtist(source, rawId)) {
      this.store.removeFavoriteArtist(source, rawId);
      this.followTick++;
      this.toast('已取消关注');
      hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'unfollow singer=%{public}s', s.name);
      return;
    }
    const entry: FavoriteEntry = new FavoriteEntry();
    entry.source = source;
    entry.id = rawId;
    entry.name = s.name;
    entry.img = s.picUrl;
    entry.sub = s.albumSize > 0 ? `专辑 ${s.albumSize}` : '';
    entry.count = s.songNum;
    entry.time = Date.now();
    this.store.addFavoriteArtist(entry);
    this.followTick++;
    this.toast('已关注');
    hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'follow singer=%{public}s', s.name);
  }

  /**
   * 关注 / 已关注 胶囊按钮（用户 2026-10-20：「搜索页的歌手部分后面加上关注/已关注」）。
   * 搜索结果的歌手行、综合页顶部歌手卡共用这一个。
   */
  @Builder
  private FollowButton(s: SingerInfo) {
    Text(this.isFollowingSinger(s) ? '已关注' : '+ 关注')
      .fontSize($r('sys.float.Caption_M'))
      .fontWeight(FontWeight.Medium)
      .fontColor(this.isFollowingSinger(s) ? $r('sys.color.font_tertiary') : this.themeState.color)
      .padding({ left: 12, right: 12, top: 5, bottom: 5 })
      .borderRadius(14)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .onClick((): void => {
        this.toggleFollowSinger(s);
      })
  }

  /** 歌手搜索结果行：封面 + 名字 + 专辑/歌曲数；点击进入歌手详情页。 */
  @Builder
  private SingerResultRow(s: SingerInfo) {
    Row({ space: 12 }) {
      Image(s.picUrl.length > 0 ? s.picUrl : $r('app.media.ic_avatar1'))
        .width(52)
        .height(52)
        .borderRadius(26)
        .objectFit(ImageFit.Cover)
      Column({ space: 3 }) {
        Text(s.name)
          .fontSize($r('sys.float.Body_L'))
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text((s.albumSize > 0 ? `专辑 ${s.albumSize} · ` : '') + `歌曲 ${s.songNum}`)
          .fontSize($r('sys.float.Caption_M'))
          .fontColor($r('sys.color.font_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      // ★ 2026-10-20（用户：「搜索页的歌手部分后面加上关注/已关注」）
      this.FollowButton(s)
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(18)
        .fontWeight(FontWeight.Regular)
        .height(18)
        .fontColor([$r('sys.color.font_tertiary')])
    }
    .width('100%')
    .padding({ top: 8, bottom: 8, left: 16, right: 16 })
    // ★ 2026-10-20（用户：「专辑和歌手怎么还是卡片」）⇒ 去卡片、改分隔线
    .border({ width: { bottom: 0.5 }, color: $r('sys.color.comp_divider') })
    .onClick(() => {
      const param = new ArtistRouteParam();
      const sep: number = s.id.indexOf('_');
      if (sep > 0 && sep < s.id.length - 1) {
        param.source = Number(s.id.substring(0, sep));
        param.id = s.id.substring(sep + 1);
      } else {
        // 没有前缀（历史数据/其它入口）：退回当前搜索平台，再不行才按网易兜底
        param.source = platformRegistry.isBuiltin(this.searchSource)
          ? sourceToCode(this.searchSource) : 2;
        param.id = s.id;
      }
      param.name = s.name;
      param.picUrl = s.picUrl;
      param.albumSize = s.albumSize;
      param.songNum = s.songNum;
      // ★ 2026-11-19：搜索页隐藏了壳层底栏 ⇒ 去任何二级页之前都要**恢复**（歌手页也要）
    this.onShowChange(false);
    this.pageStack.pushPathByName(RouterUrlConstants.ARTIST_DETAIL, param);
    })
  }

  /** 专辑搜索结果行：封面 + 专辑名 + 歌手/歌曲数；点击进入专辑详情页。 */
  @Builder
  private AlbumResultRow(a: AlbumInfo) {
    Row({ space: 12 }) {
      Image(a.picUrl.length > 0 ? a.picUrl : $r('app.media.ic_avatar1'))
        .width(52)
        .height(52)
        .borderRadius(8)
        .objectFit(ImageFit.Cover)
      Column({ space: 3 }) {
        Text(a.name)
          .fontSize($r('sys.float.Body_L'))
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(a.artistName + (this.isKwAlbumSource() ? '' :
          (a.artistName.length > 0 ? ' · ' : '') + `${a.size} 首`))
          .fontSize($r('sys.float.Caption_M'))
          .fontColor($r('sys.color.font_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(18)
        .fontWeight(FontWeight.Regular)
        .height(18)
        .fontColor([$r('sys.color.font_tertiary')])
    }
    .width('100%')
    .padding({ top: 8, bottom: 8, left: 16, right: 16 })
    // ★ 2026-10-20（用户：「专辑和歌手怎么还是卡片」）⇒ 去卡片、改分隔线
    .border({ width: { bottom: 0.5 }, color: $r('sys.color.comp_divider') })
    .onClick(() => {
      const param = new AlbumRouteParam();
      // ★ 与歌手同款：从 `code_id` 前缀解出来源；没有前缀才退回"当前搜索平台"（再不行才 2）
      const sep: number = a.id.indexOf('_');
      if (sep > 0 && sep < a.id.length - 1) {
        param.source = Number(a.id.substring(0, sep));
        param.id = a.id.substring(sep + 1);
      } else {
        param.source = platformRegistry.isBuiltin(this.searchSource)
          ? sourceToCode(this.searchSource) : 2;
        param.id = a.id;
      }
      // ★★★ 2026-11-19（「QQ 有的专辑能打开有的打不开」的真因之二）：
      //   QQ/网易的专辑详情要的是 **mid**（如 `000MkMni19ClKG`），不是数字 id；
      //   `AlbumInfo` 里两个字段都有（`TxSearch` 填的是 `String(albumID)` + `mid`），
      //   但这里**从来没有把 mid 传下去** ⇒ dispatch 的 `mid.length>0 ? mid : id` 恒取数字 id
      //   ⇒ QQ 专辑详情必然打不开（网易恰好两种都能认，所以只有 QQ 出问题）。
      param.mid = a.mid;
      param.name = a.name;
      param.picUrl = a.picUrl;
      param.artistName = a.artistName;
      param.size = a.size;
      this.onShowChange(false);
      this.pageStack.pushPathByName(RouterUrlConstants.ALBUM_DETAIL, param);
    })
  }

  private searchController: SearchController = new SearchController();
  private searchClosing: boolean = false;

  /**
   * 关闭搜索页。
   *
   * 关掉系统转场 + 用同一个弹簧包住 `pop(false)`，两端的 `geometryTransition`
   * 才会把搜索框原路收回首页（官方示例 `SearchLongTakeTransitionPageTwo.ets:86-92`）。
   */
  /** 搜索页自己的迷你播放条：与其它二级页同一套（MiniBarMaterialCapsule + HDS systemMaterialEffect）。 */
  /** 胶囊宽度：屏宽 - 两侧 margin（与二级页那条同一算法口径）。 */
  private searchMiniBarWidthVp(): number {
    return Math.max(0, this.searchMiniBarWinWVp() - SEARCH_MINI_BAR_SIDE_MARGIN * 2);
  }

  /** 键盘弹出时把播放条抬到键盘上方（WindowUtil 的 avoidKeyboard 是 @Trace，会驱动重排）。 */
  private searchMiniBarKeyboardLiftVp(): number {
    const kb: number = WindowUtil.getInstance().resolveKeyboardBottomVp();
    return kb > SEARCH_MINI_BAR_BOTTOM_MARGIN ? kb - SEARCH_MINI_BAR_BOTTOM_MARGIN : 0;
  }

  private searchMiniBarWinWVp(): number {
    try {
      return this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
    } catch (err) {
      return 360;
    }
  }

  @Builder
  private searchMiniBar() {
    MiniBarMaterialCapsule({
      barWidth: this.searchMiniBarWidthVp(),
      barHeight: SEARCH_MINI_BAR_H,
      bottomMargin: SEARCH_MINI_BAR_BOTTOM_MARGIN,
      material: buildTitleMaterial(this.ambientState.level),
      fitWinWVp: this.searchMiniBarWinWVp(),
      fitSideMarginVp: SEARCH_MINI_BAR_SIDE_MARGIN
    }) {
      HomeMiniBarPlayer({
        showPreviousTrack: false,
        followAppMiniBarExpanded: false,
        showSelfDrawnBackplate: false,
        contentHeightVp: SEARCH_MINI_BAR_H
      })
    }
  }

  private closeSearch(): void {
    if (guardPlayerBack('OnlineSearchPage')) {
      morphLog('close blocked by player');
      return;
    }
    if (this.searchClosing) {
      morphLog('close already running');
      return;
    }
    this.searchClosing = true;
    this.hideSuggest();
    this.getUIContext().getFocusController().clearFocus();
    morphLog('close request');
    this.getUIContext().animateTo({ curve: curves.interpolatingSpring(0, 1, 342, 38) }, (): void => {
      this.searchClosing = false;
      // ★ 必须弹**本页所在的那个栈**（官方示例用 `NavDestinationContext.pathStack`）。
      //   本页可能被推到壳层共享栈，也可能被推到首页 Tab 的内层栈。
      const stack: NavPathStack = this.ownStack ?? this.pageStack;
      morphLog(`pop inside-animate own=${this.ownStack !== undefined} size=${stack.size()}`);
      stack.pop(false);
    });
    // 底栏恢复：**等转场结束再恢复**（在转场帧里改壳层状态会把两端拆到不同帧）。
    // 弹簧的 onFinish 实测要到 1s 才来，所以这里用固定 320ms（转场时长量级）先恢复，
    // 450ms 再补一次幂等兜底。
    setTimeout((): void => {
      morphLog('bar restore 320ms');
      this.onShowChange(false);
    }, 320);
    setTimeout((): void => {
      morphLog('bar restore 450ms fallback');
      this.onShowChange(false);
    }, 450);
  }

  /** 内容首行要让开的浮层高度：状态栏 + 搜索行 56 + 类型栏 44（自适应，兜底按 44 估）。 */
  private searchContentTopInsetVp(): number {
    return WindowUtil.getInstance().resolveStatusBarTopVp() + 56 + 44;
  }

  private searchSideVp(): number {
    if (this.titleWidthVp >= 840) {
      return 32;
    }
    if (this.titleWidthVp >= 600) {
      return 24;
    }
    return 16;
  }

  /** Upstream SearchPageNew.searchBar: title stack, 56vp row / 40vp glass / 10vp gap. */
  @Builder
  private searchRow() {
    Row({ space: 10 }) {
      // ★★★ 2026-11-22（真机定案，`2988f2d` 探针验证）：
      //   **入场动画期间，借槽位（`Tabs`/`HdsTabs` 悬浮栏）画的材质不会被绘制**，
      //   而**组件自己**画的材质（`Select`/`Toggle`/`Slider`，官方允许在页面任意位置生效）照常渲染。
      //   证据链：无动画直进 = 正常白；关掉整页入场淡入 = 照样灰；返回按钮不参与形变却同样灰；
      //   把返回按钮换成组件级材质后 = **不再灰**。
      //   ⇒ 自绘壳（`ImmersiveSurface`）只适合"不参与入场动画"的位置；
      //     凡是**随页面入场**的玻璃胶囊，一律用组件级材质承载。
      Toggle({ type: ToggleType.Button, isOn: false }) {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(20)
          .fontColor([$r('sys.color.font_primary')])
          .accessibilityText('返回')
      }
      .width(40)
      .height(40)
      .backgroundColor(Color.Transparent)
      .borderRadius(20)
      .systemMaterial(immersiveFromLevel(this.ambientState.level))
      // `Toggle` 的点击走 `onChange` 最可靠（`onClick` 在部分场景不触发）。
      .onChange((): void => {
        this.closeSearch();
      })

      // ★ 2026-11-21（用户："搜索框加入光感"）：`Search` 吃不到材质 ⇒ 外面包一层玻璃底板。
      // ★★★ 2026-11-22（同上定案）：这颗**随页面入场一起飞**，所以玻璃板也必须是
      //   **组件级材质**（`Toggle` 按钮型，页面任意位置生效），不能用槽位壳 ——
      //   槽位材质在入场动画期间不绘制，飞行中会发灰。
      //   底板只是"一块玻璃"，`hitTestBehavior(None)` 不吃事件，输入仍由上面的 `Search` 负责。
      Stack({ alignContent: Alignment.Center }) {
        Toggle({ type: ToggleType.Button, isOn: false }) {
          Column()
        }
        .width(this.searchBoxWidthVp)
        .height(40)
        .borderRadius(20)  // = 高度 40 的一半，与首页 `SEARCH_FIELD_H / 2` 同值
        .backgroundColor(Color.Transparent)
        .systemMaterial(immersiveFromLevel(this.ambientState.level))
        .hitTestBehavior(HitTestMode.None)
        this.SearchInputBar()
      }
      .layoutWeight(1)
      .height(40)
      // ★ 2026-11-21（用户："又有玻璃又有一镜到底"）：把 `geometryTransition` 从 `Search`
      //   **移到这层 Stack** 上 —— 玻璃底板与文字在同一个形变节点里，整块一起飞。
      .geometryTransition('wanting_search_field')
      .onAreaChange((_o: Area, n: Area): void => {
        const w: number = Number(n.width);
        if (w > 0 && Math.abs(w - this.searchBoxWidthVp) > 0.5) {
          this.searchBoxWidthVp = w;
        }
      })

      // ★ 2026-10-31（用户：光感优先 + 不要对勾、要颜色高亮）：切换平台改用官方 Select
      //   参照 qingye-reader：Select 的选项用 selectedOptionBgColor 高亮（不是 ✓），
      //   菜单材质走 RzdSelectMenuMaterial（menuBackgroundColor/BlurStyle/menuOutline/menuSystemMaterial）。
      Select(this.sourceOptionsForMode())
        .selected(this.displaySourceIndex())
        .value(this.searchSource === 'all' ? '聚合' : this.selectedSourceText)
        .height(40)
        .font({ size: 13 })
        .fontColor($r('app.color.font_primary'))
        // ★★★ 2026-11-02（用户：「切换平台那颗也要光感」）：
        //   上一版换成官方 `Select` 时**只给它加了半透明底、没挂材质** ⇒ 屏上只有一片
        //   `#33FFFFFF` 的平底，和旁边两颗玻璃胶囊明显不是一个东西。
        //   `Select` 属官方「按钮与选择类」（A 档，页面任意区域都生效）⇒ 通用属性
        //   `.systemMaterial(...)` 在这里是真渲染的，不是 out of scope。
        //   ⚠️ 菜单本身的光感在 `RzdSelectMenuMaterial` 里（`menuSystemMaterial`），两者互不替代。
        // ★★★ 2026-11-22（用户："返回和搜索框都是官方阴影，把选择平台也改成官方"）：
        //   旁边两颗已经换成**组件级材质**（`Toggle` + `immersiveFromLevel`，投影由系统材质给），
        //   这颗之前为了对齐"方影子"关掉了材质投影、改用自绘胶囊投影 —— 现在反过来：
        //   **材质投影交给系统**（`immersiveFromLevel`），不再叠自绘 `.shadow()`。
        //   顺序仍是"材质在前、底色在后"（B 变体会让材质盖住白纱而变灰，真机已验证）。
        .systemMaterial(immersiveFromLevel(this.ambientState.level))
      // ★ 2026-11-15（合并 PR #16）：本文件 5 处玻璃底色统一改**深浅色自适应资源**
      //   （浅色白纱 #33FFFFFF / 深色黑纱 #33000000）。原来写死 20% 白，深色模式下玻璃发灰；
      //   首页那端（`HomeSearchRow`）用的是同一资源 ⇒ 形变中途无颜色跳变。
        .backgroundColor($r('app.color.immersive_glass_overlay'))
        .borderRadius(20)
        .attributeModifier(new RzdSelectMenuMaterial())
        .onSelect((index: number) => {
          const offset: number = (this.searchMode === 2 || this.searchMode === 3) ? 1 : 0;
          this.applySourceSelection(index + offset);
        })
    }
    .width('100%')
    .height(56)
    .padding({ left: this.searchSideVp(), right: this.searchSideVp() })
    .alignItems(VerticalAlign.Center)
    .onAreaChange((_oldArea: Area, newArea: Area): void => {
      this.titleWidthVp = Number(newArea.width);
      const top: number = newArea.globalPosition.y as number;
      const height: number = Number(newArea.height);
      this.searchRowBottomVp = top + height;
      const status: number = WindowUtil.getInstance().resolveStatusBarTopVp();
      hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
        'RzdSearchTitleMeasure rowTop=%{public}f rowBottom=%{public}f height=%{public}f status=%{public}f deltaTop=%{public}f expectedBottom=%{public}f',
        top, top + height, height, status, top - status, status + 56);
      this.refreshContentPaddingTop();
    })
  }

  /**
   * 类型栏：**胶囊样式**（甲方 2026-10-20：改回我们之前的胶囊，不要上游那种纯文字+竖线）。
   * 选中 = 主题色实心 + 反白字；未选中 = 卡片底 + 主文字色。
   */
  @Builder
  private typeBar() {
    Scroll() {
      Row({ space: 8 }) {
        ForEach(this.tabLabels, (label: string, idx: number) => {
          // ★★★ 2026-11-22（用户："类型栏那行胶囊也接入光感"）：
          //   这行**随页面入场一起出现** ⇒ 不能用自绘壳（槽位材质在入场动画期间不绘制，会发灰），
          //   必须用**组件级材质**。可选的只有 `Select`/`Toggle`/`Slider`，胶囊形态用
          //   `Toggle` 按钮型承载（一个子组件 = 文本），与顶栏那两颗同一套做法。
          //   选中态要"主题色实心 + 反白字"，所以选中时**关掉材质**
          //   （官方文档：`uiMaterial.Material.empty` 用于单独关闭 Toggle 的材质）。
          Toggle({ type: ToggleType.Button, isOn: this.currentTabIndex() === idx }) {
            Text(label)
              .fontSize($r('sys.float.Body_M'))
              .fontWeight(this.currentTabIndex() === idx ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.currentTabIndex() === idx ?
                $r('sys.color.font_on_primary') : $r('sys.color.font_primary'))
              .maxLines(1)
          }
          .padding({ left: 16, right: 16, top: 7, bottom: 7 })
          .borderRadius(18)
          // ★ `Toggle` 的按钮型有自己的**选中色**（系统蓝）；不显式指定就会盖掉用户主题色
          //   （用户实测："我设置的红，怎么成蓝色了"）。官方文档：`.selectedColor()` 三种
          //   `ToggleType` 都支持，按钮型用它来定选中背景。
          .selectedColor(this.themeState.color)
          .backgroundColor(this.currentTabIndex() === idx ? this.themeState.color : Color.Transparent)
          // 与顶栏三颗同一套**官方材质**（带材质投影）；投影被视口切断的问题由容器侧的
          // `clipContent` 解决（见下面 `Scroll` 的链尾）。
          .systemMaterial(this.tabMaterialFor(idx))
          .onChange((): void => {
            this.selectTab(idx);
          })
        }, (label: string) => 'findtab-' + label)
      }
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    // 上下各 4vp 只为贴近原来的行高（≈43，等于改动前的 44）
    .padding({ top: 4, bottom: 4 })
    .align(Alignment.Start)
    // ★★★ 2026-11-22（用户："阴影还在，这里改回去想想其它办法"）：
    //   逐像素量过截图：裁断位置正好落在 `Scroll` 视口底边（胶囊下方约 12vp 处）。
    //   官方材质投影画在胶囊**外面**，而滚动容器默认按自身边界裁剪内容
    //   （`clip` 默认 `ContentClipMode.BOUNDARY`）⇒ 投影被切出一条直线；
    //   加大内边距只是把这条线往下推，不会消失。
    //   ⇒ 用滚动容器专属的 `clipContent(RectShape)`（API 14+，官方《滚动组件通用接口》）
    //     把裁剪区**上下各外扩 24vp**：投影落进裁剪区，不再被切断；
    //     横向仍与视口等宽（横向超出的胶囊照旧被裁，不会溢出屏幕）。
    //   ⚠️ 不要用通用 `clip` —— 它不接受 `ContentClipMode`/`RectShape`（编译期就报重载不匹配）。
    .clipContent(new RectShape({
      width: this.typeBarClipWidthVp(),
      height: this.typeBarClipHeightVp()
    }).offset({ x: 0, y: TYPE_BAR_CLIP_PAD_VP }))
    .onAreaChange((_old: Area, area: Area): void => {
      // 量一次自身尺寸：给上面的裁剪矩形用（尚无实测值时按窗口宽/43vp 兜底，见辅助方法）。
      const w: number = Number(area.width);
      const h: number = Number(area.height);
      if (w > 0 && Math.abs(w - this.typeBarW) > 0.5) {
        this.typeBarW = w;
      }
      if (h > 0 && Math.abs(h - this.typeBarH) > 0.5) {
        this.typeBarH = h;
      }
    })
  }

  /** 类型栏 `Scroll` 的实测尺寸（给"放大裁剪区"的 `RectShape` 用）。 */
  @Local typeBarW: number = 0;
  @Local typeBarH: number = 0;

  /**
   * 类型栏裁剪矩形的宽度（vp）：实测值 → 搜索行实测宽 → 窗口宽 → 360。
   * ⚠️ 不能写 `'100%'`：`RectShape` 里百分比不可靠，解析失败会变成 0vp 把内容全裁掉。
   */
  private typeBarClipWidthVp(): number {
    if (this.typeBarW > 0) {
      return this.typeBarW;
    }
    if (this.titleWidthVp > 0) {
      return this.titleWidthVp;
    }
    try {
      const wPx: number = WindowUtil.getInstance().mainWindowInfo.windowSize.width;
      if (wPx > 0) {
        return px2vp(wPx);
      }
    } catch (_e) {
      // 取不到窗口宽就用下面的常量兜底
    }
    return 360;
  }

  /** 类型栏裁剪矩形的高度（vp）= 实测高 + 上下各一份投影余量。 */
  private typeBarClipHeightVp(): number {
    const h: number = this.typeBarH > 0 ? this.typeBarH : 43;
    return h - TYPE_BAR_CLIP_PAD_VP * 2;
  }

  /** 当前选中的页签下标（0 = 综合，1..4 = `searchMode` 0..3）。 */
  private currentTabIndex(): number {
    return this.overview ? 0 : this.searchMode + 1;
  }

  /** 点页签：综合只切标志，其余走既有的 `changeSearchMode`（会自己重搜）。 */
  /**
   * 顶部页签的材质。
   * ★ 2026-12-05（上架测试 Mate 60 启动崩溃排查）：`uiMaterial.Material.empty` / `systemMaterial`
   *   都是 **API 26** 才有；低版本设备上访问会抛异常，而这段在 `build()` 里 ⇒ 启动崩溃。
   *   低版本一律返回 `undefined`（= 不用材质，走 backgroundColor）。
   */
  private tabMaterialFor(idx: number): SystemUiMaterial | undefined {
    try {
      if (deviceInfo.sdkApiVersion < 26) {
        return undefined;
      }
      return this.currentTabIndex() === idx ? uiMaterial.Material.empty
        : immersiveFromLevel(this.ambientState.level);
    } catch (e) {
      return undefined;
    }
  }

  private selectTab(index: number): void {
    if (index === 0) {
      if (!this.overview) {
        this.overview = true;
        if (this.query.trim().length > 0 && !this.searching) {
          void this.doSearch();
        }
      }
      return;
    }
    const mode: number = index - 1;
    this.overview = false;
    if (this.searchMode === mode) {
      if (this.query.trim().length > 0 && !this.searching) {
        void this.doSearch();
      }
      return;
    }
    this.changeSearchMode(mode);
    hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'tab switch mode=%{public}d', mode);
  }

  /** 综合页的分区标题（可带一颗"播放全部"三角钮 —— 用户 2026-10-20：圆形不好看，要三角）。 */
  @Builder
  private SectionHeader(label: string, withPlay: boolean) {
    Row({ space: 10 }) {
      Text(label)
        .fontSize($r('sys.float.Title_S'))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
      if (withPlay) {
        SymbolGlyph($r('sys.symbol.play_round_triangle_fill'))
          .fontSize(30)
          .fontWeight(FontWeight.Regular)
          .height(30)
          .fontColor([this.themeState.color])
          .onClick((): void => {
            this.playAll();
          })
      }
      Blank()
    }
    .width('100%')
    .height(48)
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
  }

  /** 综合页底部的「查看更多 ›」。 */
  @Builder
  private MoreRow(label: string, tabIndex: number) {
    Row({ space: 2 }) {
      Text(label)
        .fontSize($r('sys.float.Caption_L'))
        .fontColor($r('sys.color.font_tertiary'))
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(14)
        .fontColor([$r('sys.color.font_tertiary')])
    }
    .width('100%')
    .height(44)
    .justifyContent(FlexAlign.Center)
    .onClick((): void => {
      this.selectTab(tabIndex);
    })
  }

  /** 综合页顶部的歌手卡：头像 + 「歌手：X」+ 歌曲/专辑数，点进歌手详情。 */
  @Builder
  private OverviewSingerCard(s: SingerInfo) {
    Row({ space: 12 }) {
      Image(s.picUrl.length > 0 ? s.picUrl : $r('app.media.ic_avatar1'))
        .width(56)
        .height(56)
        .borderRadius(28)
        .objectFit(ImageFit.Cover)
      Column({ space: 4 }) {
        Text('歌手：' + s.name)
          .fontSize($r('sys.float.Body_L'))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text((s.songNum > 0 ? `歌曲：${s.songNum}` : `歌曲：${this.songs.length}`) +
          ' ｜ ' + (s.albumSize > 0 ? `专辑：${s.albumSize}` : `专辑：${this.albums.length}`))
          .fontSize($r('sys.float.Caption_M'))
          .fontColor($r('sys.color.font_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      // ★ 2026-10-20：综合页的歌手卡也带关注按钮
      this.FollowButton(s)
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(18)
        .fontColor([$r('sys.color.font_tertiary')])
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .onClick((): void => {
      const param = new ArtistRouteParam();
      const sep: number = s.id.indexOf('_');
      if (sep > 0 && sep < s.id.length - 1) {
        param.source = Number(s.id.substring(0, sep));
        param.id = s.id.substring(sep + 1);
      } else {
        param.source = 2;
        param.id = s.id;
      }
      param.name = s.name;
      param.picUrl = s.picUrl;
      param.albumSize = s.albumSize;
      param.songNum = s.songNum;
      // ★ 2026-11-19：搜索页隐藏了壳层底栏 ⇒ 去任何二级页之前都要**恢复**（歌手页也要）
    this.onShowChange(false);
    this.pageStack.pushPathByName(RouterUrlConstants.ARTIST_DETAIL, param);
    })
  }

  /**
   * 目标端原生 Search。
   *
   * ★ 一镜到底的属性**照官方示例**（`transitions-collection` 的
   *   `SearchLongTakeTransition/SearchLongTakeTransitionPageTwo.ets:47-57`）：
   *   - `geometryTransition(ID)` **不带 follow**（follow 只写在源端）；
   *   - `.transition(TransitionEffect.opacity(0.99))` —— 让它自己全程"可见地"参与形变，
   *     不加这一条会被系统当成"淡入"，看起来就是一坨生硬的替换；
   *   - `defaultFocus(true)` + `focusOnTouch(true)`：落位即聚焦、点心即出键盘。
   */
  @Builder
  private SearchInputBar() {
    Search({ value: this.query, placeholder: '艺人、歌曲或专辑', controller: this.searchController })
      .id('online_search_input')
      .height(40)
      // 背景/圆角挂在 Search 自己身上（与首页那端完全同一套）——这样形变时"整个框"都在动。
      // ★ 2026-10-24（甲方：「那个搜索框如果不行的话，就改一下背板，现在半透明的不是很好看」）：
      //   `Search` **吃不到** HDS 的 `systemMaterialEffect`（只挂在 HDS 组件上），通用属性
      //   `.systemMaterial()` 又要 API 26（本机 SDK 24 没有）；而且这棵节点正是**做形变的那一个**，
      //   在它身上挂实时模糊 = 长镜头全程重算模糊 ⇒ 正是甲方说的"切到搜索页有点卡"。
      //   ⇒ 改用**实底卡片背板**：`card_background`（浅 #FFFFFF / 深 #1C1D1F）+ 0.5vp 描边。
      //   ⚠️ 首页那端（`HomeSearchRow`）必须保持**同一套**背板，否则形变中途会看到颜色跳变。
      // ★ 2026-11-21 / 2026-11-22：`Search` 本身吃不到材质（body 里挂 `.systemMaterial()` 不渲染），
      //   背景交出去 —— 由外面那颗**组件级材质**的玻璃板提供（见 `searchRow` 的 `Toggle` 底板）。
      .backgroundColor(Color.Transparent)
      .borderRadius(20)
      .clip(true)
      // 占位色与首页那端**同一套**：两端不同色就会在形变瞬间看到"白字突然变灰"。
      // （官方示例用 sys.color.mask_secondary；我们深色主题下它太淡、看着像"文字消失"，
      //   所以两端统一成已验证可见的 font_secondary —— 关键是两端一致。）
      .placeholderColor($r('sys.color.font_secondary'))
      .placeholderFont({ size: 16 })
      .textFont({ size: 16 })
      .fontColor($r('sys.color.font_primary'))
      .caretStyle({ color: $r('sys.color.font_primary') })
      .searchIcon({ size: 16, color: $r('sys.color.font_secondary') })
      .cancelButton({
        style: CancelButtonStyle.INPUT,
        icon: { size: 17, color: $r('sys.color.font_secondary') }
      })
      .layoutWeight(1)
      .transition(TransitionEffect.opacity(0.99))
      .defaultFocus(true)
      .focusOnTouch(true)
      .responseRegion({ x: 0, y: -4, width: '100%', height: 40 })
      .onFocus((): void => {
        hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'RzdSearchMorph target focus');
      })
      .onBlur((): void => {
        hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'RzdSearchMorph target blur');
      })
      .onChange((value: string): void => {
        this.query = value;
        if (this.suppressSuggestOnce) {
          this.suppressSuggestOnce = false;
          return;
        }
        this.scheduleSuggest(value);
      })
      .onSubmit((): void => {
        this.hideSuggest();
        void this.doSearch();
        this.searchController.stopEditing();
      })
      .onEditChange((isEditing: boolean): void => {
        // Keyboard dismissal preserves suggestions until submission, selection, or scrolling.
        if (isEditing) {
          this.showSuggest = this.suggestWords.length > 0 && this.query.trim().length > 0;
        }
      })
      .width('100%')
      // 诊断用：目标节点是否被卸载/重建（退出没动画的第一手判据）。
      .onAppear((): void => {
        morphLog('target appear');
      })
      .onDisAppear((): void => {
        morphLog('target disappear');
      })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        morphLog(`target rect x=${(newArea.globalPosition.x as number).toFixed(1)} ` +
          `y=${(newArea.globalPosition.y as number).toFixed(1)} ` +
          `w=${Number(newArea.width).toFixed(1)} h=${Number(newArea.height).toFixed(1)}`);
      })
  }

  /** Fixed source menu order; semantic source indices remain 0=all, 1..5=kw..mg. */
  /** 平台切换菜单（MenuElement[]）：系统按歌曲菜单同款渲染深色面板 + 分隔线。 */
  private sourceMenuElements(): MenuElement[] {
    const items: MenuElement[] = [];
    for (let i: number = 0; i < this.sourceMenuIds.length; i++) {
      const source: string = this.sourceMenuIds[i];
      const label: string = source === 'all' ? '聚合搜索' : this.sourceMenuLabel(source);
      const checked: boolean = this.searchSource === source;
      items.push({
        value: checked ? ('✓ ' + label) : label,
        action: (): void => {
          this.applySourceSelection(this.sourceSemanticIndex(source));
        }
      });
    }
    return items;
  }

  @Builder
  private SourceMenuBuilder() {
    // ★ 2026-10-29（用户纠正：参照「普通歌曲菜单」那套，不是半模态 sheet）：
    //   仍走 `.bindMenu(自定义 builder)`（= RzdVideo 的"自绘内容 + 系统菜单窗口"），
    //   条目用 Button + 半透明底，材质/光感由系统菜单窗口提供；不做自绘面板、不加遮罩。
    Column({ space: 2 }) {
      ForEach(this.sourceMenuIds, (source: string, idx: number) => {
        Button() {
          Row({ space: 8 }) {
            Text(source === 'all' ? '聚合搜索' : this.sourceMenuLabel(source))
              .fontSize(15)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
              .textAlign(TextAlign.Start)
            if (this.searchSource === source) {
              SymbolGlyph($r('sys.symbol.checkmark'))
                .fontSize(16)
                .fontColor([$r('sys.color.font_emphasize')])
            }
          }
          .width('100%')
          .padding({ left: 14, right: 14 })
        }
        .type(ButtonType.Normal)
        .width(200)
        .height(44)
        .borderRadius(12)
        .backgroundColor(this.searchSource === source ? '#1F000000' : Color.Transparent)
        .onClick((): void => {
          this.applySourceSelection(this.sourceSemanticIndex(source));
        })
      }, (source: string) => source)
    }
    .padding(6)
  }

  /** 切换模式时同步处理歌手/专辑自动选源。复用原 ModeSwitchBuilder 行为。 */
  private changeSearchMode(index: number): void {
    if (this.searchMode === index) {
      return;
    }
    this.searchMode = index;
    if ((index === 2 || index === 3) && this.selectedSourceIndex === 0) {
      // 歌手/专辑不支持聚合搜索，自动落到第一个音源（applySourceSelection 内部会重搜）
      this.applySourceSelection(1);
      return;
    }
    if (this.query.trim().length > 0 && !this.searching) {
      void this.doSearch();
    }
  }

  /** 搜索模式 tab 图标（与首页分类 chips 对应）。 */
  private modeTabIcon(index: number): Resource {
    switch (index) {
      case 0:
        return $r('sys.symbol.music_note_circle');
      case 1:
        return $r('sys.symbol.music_note_list');
      case 2:
        return $r('sys.symbol.person_crop_circle_fill_1');
      case 3:
        return $r('sys.symbol.square_stack_3d_fill');
      default:
        return $r('sys.symbol.music_note_circle');
    }
  }

  /** 单个模式 tab：首页分类 chips 同款胶囊（图标 + 文字）。 */
  @Builder
  private ModeTabChip(label: string, icon: Resource, active: boolean, onClick: () => void) {
    Row({ space: 6 }) {
      SymbolGlyph(icon)
        .width(16)
        .height(16)
        .fontColor([active ? $r('app.color.chip_selected_text') : $r('app.color.chip_unselected_text')])
      Text(label)
        .fontSize(12)
        .fontWeight(active ? FontWeight.Medium : FontWeight.Regular)
        .lineHeight(16)
        .fontColor(active ? $r('app.color.chip_selected_text') : $r('app.color.chip_unselected_text'))
    }
    .width(78)
    .height(36)
    .borderRadius(21)
    .backgroundColor(active ? $r('app.color.chip_selected_background') :
      $r('app.color.chip_unselected_background'))
    .justifyContent(FlexAlign.Center)
    .onClick(onClick)
  }

  /** HDS title bar: back icon, search title, play-all menu (when results exist), and bottom search input. */
  private cachedTitleBar: HdsNavigationTitleBarOptions | undefined = undefined;

  /** 标题栏配置：mini 模式，无 bottomBuilder（搜索框已搬到主体顶部，与 List 等宽）。 */
  private getSearchTitleBar(): HdsNavigationTitleBarOptions {
    let bar = this.cachedTitleBar;
    if (bar === undefined) {
      bar = {
        style: {
          blurStrategy: BlurStrategy.ENABLE,
          scrollEffectOpts: {
            scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR
          },
          originalStyle: {
            backgroundStyle: {
              backgroundColor: Color.Transparent
            },
            contentStyle: {
              titleStyle: {
                mainTitleColor: $r('sys.color.font_primary')
              },
              menuStyle: {
                textColor: $r('sys.color.font_primary'),
                iconColor: $r('sys.color.font_primary'),
                backgroundColor: '#1AFFFFFF'
              },
              backIconStyle: {
                iconColor: $r('sys.color.font_primary'),
                backgroundColor: '#1AFFFFFF'
              }
            }
          },
          scrollEffectStyle: {
            contentStyle: {
              titleStyle: {
                mainTitleColor: $r('sys.color.font_primary')
              },
              menuStyle: {
                textColor: $r('sys.color.font_primary'),
                iconColor: $r('sys.color.font_primary'),
                backgroundColor: '#1AFFFFFF'
              },
              backIconStyle: {
                iconColor: $r('sys.color.font_primary'),
                backgroundColor: '#1AFFFFFF'
              }
            }
          }
        },
        // ★ 2026-10-20：本页现在被推到**首页 Tab 的内层 Navigation**（宿主结构见 Index.ets）。
        //   那层导航的坐标原点是 0（外层 HdsNavigation 的导航栏内容区），
        //   所以 HDS 顶栏必须 avoidLayoutSafeArea: true 才会自己让出状态栏那 38vp；
        //   之前写 false 是因为当时它被推到外层 HdsNavigation，基准已经是 38 —— 两个宿主别混用口径。
        avoidLayoutSafeArea: true,
        content: {
          stackBuilder: (): void => {
            this.searchRow()
          },
          bottomBuilder: {
            builder: (): void => {
              this.typeBar()
            },
            height: 40,
            showType: BottomBuilderShowType.DIRECTLY_SHOW
          }
        }
      };
      this.cachedTitleBar = bar;
    }
    const style = bar.style;
    if (style !== undefined) {
      style.systemMaterialEffect = buildTitleMaterial(this.ambientState.level);
    }
    return bar;
  }

  /** 批量下载音质选择弹层（与单曲弹层同款样式）。 */
  @Builder
  private BatchQualitySheet() {
    Column() {
      Text('批量下载')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      Text('已选 ' + this.selection.keys.length + ' 首 · 选择下载音质')
        .fontSize(13)
        .fontColor($r('sys.color.font_tertiary'))
        .width('100%')
        .margin({ top: 4 })
      if (this.batchQualityLoading) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(20)
            .height(20)
          Text('获取音质信息...')
            .fontSize(13)
            .fontColor($r('sys.color.font_tertiary'))
        }
        .width('100%')
        .height(56)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 2 }) {
          ForEach(this.qualityOptions, (q: string) => {
            ListItem() {
              Row() {
                Text(q)
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Blank()
                if (this.batchQualitySizeText(q).length > 0) {
                  Text(this.batchQualitySizeText(q))
                    .fontSize(13)
                    .fontColor($r('sys.color.font_tertiary'))
                }
              }
              .width('100%')
              .padding({ left: 4, right: 4, top: 13, bottom: 13 })
              .onClick(() => {
                this.confirmBatchDownload(q);
              })
            }
          }, (q: string) => 'batchq-' + q)
        }
        .width('100%')
        .height(this.qualityOptions.length * 50)
        .margin({ top: 8 })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
  }

  @Builder
  private searchContent() {
      Column() {
        // ★ 2026-10-20 第六轮：搜索框 + 页签回到 **HDS 标题栏的 bottomBuilder**（见
        //   `getSearchTitleBar()`），页面主体只剩列表 ⇒ 顶部让位/状态栏延伸全由 HDS + 
        //   `List.contentStartOffset(contentPaddingTop)` 负责，与历史页/我的页同一套。

        Stack({ alignContent: Alignment.Center }) {
          List({ scroller: this.listScroller }) {
            if (!this.searching && this.resultEmpty()) {
              ListItem() {
              if (this.hotWords.length > 0) {
                Column({ space: 12 }) {
                  Row() {
                    Text($r('app.string.search_hot_title'))
                      .fontSize($r('sys.float.Body_L'))
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                    Blank()
                  }
                  .width('100%')

                  // 热搜：Flex 自动换行 + 文字宽度自适应。
                  // 原来用 4 栏等宽 Grid 且文字居中，短词两侧留一大片空白、
                  // 长词被截断，整块看起来就是"每个词条长度都一样"。
                  Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                    ForEach(this.hotWords, (keyword: string) => {
                      Text(keyword)
                        .fontSize($r('sys.float.Body_M'))
                        .fontColor($r('sys.color.font_primary'))
                        // ⚠️ 不设 maxLines(1)、也不设固定宽度：词条宽度完全由文字决定，
                        //    长词整条显示，短词就是短胶囊。原来固定宽度 + 省略号就是
                        //    「看着每个词条长度都像固定，长的词条显示不完整」的根因。
                        .textAlign(TextAlign.Start)
                        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
                        .borderRadius(18)
                        // ★ 2026-10-20（用户：「刚进搜索页非常卡」）：词条**不再挂模糊**
                        //   ——每屏 20 来个胶囊各挂一层 blur，进页面就是一卡。改纯色卡片底，
                        //   与我的页卡片同色（深色下也看得见）。
                        // 热搜/历史词条是 body 里的 Text（B 档，材质不渲染）⇒ 这行只是保留原写法，真正背板是下一行的半透明底。
                        .systemMaterial(immersiveFromLevel(this.ambientState.level))
        .backgroundColor($r('app.color.immersive_glass_overlay'))
                        .margin({ right: 8, bottom: 8 })
                        .onClick(() => {
                          this.applyKeyword(keyword);
                        })
                    }, (keyword: string) => 'hot-' + keyword)
                  }
                  .width('100%')
                  .padding({ left: 0, right: 0 })
                }
                .width('100%')
                .padding({ left: 16, right: 16 })
                .margin({ top: 4, bottom: 12 })
              }
              }

              ListItem() {
              if (this.searchHistory.length > 0) {
                Column({ space: 12 }) {
                  Row() {
                    Text($r('app.string.search_history_title'))
                      .fontSize($r('sys.float.Body_L'))
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                    Blank()
                    SymbolGlyph($r('sys.symbol.trash'))
                      .width(22)
                      .height(22)
                      .fontColor([$r('sys.color.font_primary')])
                      .onClick(() => {
                        this.store.clearSearchHistory();
                      })
                  }
                  .width('100%')

                  // 搜索历史：与热搜同款「自动换行 + 宽度自适应」。
                  // 原来也是 4 栏等宽 Grid + 文字居中，长词被截断、短词两边一片空白，
                  // 看起来就是「每个词条长度都固定」。
                  Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                    ForEach(this.searchHistory, (keyword: string) => {
                      Text(keyword)
                        .fontSize($r('sys.float.Body_M'))
                        .fontColor($r('sys.color.font_primary'))
                        // 不设 maxLines / 不设固定宽度：词条宽度完全由文字决定
                        .textAlign(TextAlign.Start)
                        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
                        .borderRadius(18)
                        // 与热搜同一处理：纯色卡片底、不挂模糊（卡顿根因之一）
                        // 热搜/历史词条是 body 里的 Text（B 档，材质不渲染）⇒ 这行只是保留原写法，真正背板是下一行的半透明底。
                        .systemMaterial(immersiveFromLevel(this.ambientState.level))
        .backgroundColor($r('app.color.immersive_glass_overlay'))
                        .margin({ right: 8, bottom: 8 })
                        .onClick(() => {
                          this.applyKeyword(keyword);
                        })
                    }, (keyword: string) => keyword)
                  }
                  .width('100%')
                }
                .width('100%')
                .padding({ left: 16, right: 16 })
                .margin({ top: 4, bottom: 12 })
              }
              }
            }

          if (this.errorMsg.length > 0 && !this.searching) {
            ListItem() {
              Text(this.errorMsg)
                .fontSize($r('sys.float.Caption_L'))
                .fontColor($r('sys.color.font_tertiary'))
                .width('100%')
                .textAlign(TextAlign.Center)
                .padding({ left: 16, right: 16 })
                .margin({ top: 12, bottom: 12 })
            }
          }

          if (this.overview && !this.searching) {
            // ── 综合页（用户 2026-10-20 截图）：歌手卡 → 歌曲区 → 专辑区 → 歌手区，各带「查看更多」
            if (this.singers.length > 0) {
              ListItem() {
                this.OverviewSingerCard(this.singers[0])
              }
            }
            if (this.songs.length > 0) {
              ListItem() {
                this.SectionHeader('歌曲', true)
              }
              ForEach(this.songs.slice(0, 10), (song: LXSearchSong) => {
                ListItem() {
                  SongRowItem({
                    song: song,
                    selection: this.selection,
                    coverUrl: this.songCover(song),
                    sourceLabel: this.sourceLabel(song.source),
                    sourceColor: this.sourceColor(song.source),
                    onLoadCover: (s: LXSearchSong): void => {
                      this.loadSongCover(s);
                    },
                    onPlay: (s: LXSearchSong): void => {
                      this.playSong(s);
                    }
                  })
                }
              }, (song: LXSearchSong) => 'ovw-s-' + song.source + '_' + song.songId + '_' + song.img)
              if (this.songs.length > 10) {
                ListItem() {
                  this.MoreRow('查看更多歌曲', 1)
                }
              }
            }
            if (this.playlists.length > 0) {
              ListItem() {
                this.SectionHeader('歌单', false)
              }
              ForEach(this.playlists.slice(0, 3), (p: SearchPlaylistInfo) => {
                ListItem() {
                  this.PlaylistRow(p)
                }
                .margin({ bottom: 12 })
              }, (p: SearchPlaylistInfo) => 'ovw-p-' + p.source + '_' + p.id)
              if (this.playlists.length > 3) {
                ListItem() {
                  this.MoreRow('查看更多歌单', 2)
                }
              }
            }
            // ── 综合页（甲方 2026-10-20 参考华为音乐）：
            //    顶部歌手卡（搜到的第一个歌手）→ 歌曲 → 歌单(3) → 歌手(3) → 专辑(3)，后三段各带「查看更多」
            if (this.singers.length > 0) {
              ListItem() {
                this.SectionHeader('歌手', false)
              }
              ForEach(this.singers.slice(0, 3), (s: SingerInfo) => {
                ListItem() {
                  this.SingerResultRow(s)
                }
              }, (s: SingerInfo) => 'ovw-g-' + s.id)
              if (this.singers.length > 3) {
                ListItem() {
                  this.MoreRow('查看更多歌手', 3)
                }
              }
            }
            if (this.albums.length > 0) {
              ListItem() {
                this.SectionHeader('专辑', false)
              }
              ForEach(this.albums.slice(0, 3), (a: AlbumInfo) => {
                ListItem() {
                  this.AlbumResultRow(a)
                }
              }, (a: AlbumInfo) => 'ovw-a-' + a.id + '_' + a.name)
              if (this.albums.length > 3) {
                ListItem() {
                  this.MoreRow('查看更多专辑', 4)
                }
              }
            }
            // ⚠️ 空态只在**真的搜过且一条都没有**时出现：
            //   原来只判"三类结果都为空"，于是**未搜索的入场态（热搜/历史）也会显示"没有找到相关内容"**。
            if (this.searchedOnce && !this.searching &&
              this.songs.length === 0 && this.singers.length === 0 &&
              this.albums.length === 0 && this.playlists.length === 0) {
              ListItem() {
                Text('没有找到相关内容')
                  .fontSize($r('sys.float.Caption_L'))
                  .fontColor($r('sys.color.font_tertiary'))
                  .width('100%')
                  .height(88)
                  .textAlign(TextAlign.Center)
              }
            }
          } else if (this.searchMode === 1) {
            ForEach(this.playlists, (p: SearchPlaylistInfo) => {
              ListItem() {
                this.PlaylistRow(p)
              }
              .margin({ bottom: 12 })
            }, (p: SearchPlaylistInfo) => p.source + '_' + p.id)
          } else if (this.searchMode === 2) {
            ForEach(this.singers, (s: SingerInfo) => {
              ListItem() {
                this.SingerResultRow(s)
              }
              .margin({ bottom: 12 })
            }, (s: SingerInfo) => s.id + '_' + s.name)
          } else if (this.searchMode === 3) {
            ForEach(this.albums, (a: AlbumInfo) => {
              ListItem() {
                this.AlbumResultRow(a)
              }
              .margin({ bottom: 12 })
            }, (a: AlbumInfo) => a.id + '_' + a.name)
          } else {
            ForEach(this.songs, (song: LXSearchSong) => {
              ListItem() {
                SongRowItem({
                  song: song,
                  selection: this.selection,
                  coverUrl: this.songCover(song),
                  sourceLabel: this.sourceLabel(song.source),
                  sourceColor: this.sourceColor(song.source),
                  onLoadCover: (s: LXSearchSong): void => {
                    this.loadSongCover(s);
                  },
                  onPlay: (s: LXSearchSong): void => {
                    this.playSong(s);
                  }
                })
              }
              // ★ 用户 2026-10-20：去卡片改分隔线 ⇒ 行间不再留 12vp 空隙
              //   （细线由 `SongRowItem` 自己那条 bottom border 画，左右各内缩 16）
            }, (song: LXSearchSong) => song.source + '_' + song.songId + '_' + song.img)
            // ★ 2026-11-17：分页尾标 —— 加载中有提示，到底了明确说「没有更多了」，
            //   否则滚到底没反应会被当成"卡住了"。
            if (!this.overview && this.songs.length > 0) {
              ListItem() {
                Row() {
                  if (this.loadingMore) {
                    LoadingProgress()
                      .width(18)
                      .height(18)
                      .color($r('sys.color.font_secondary'))
                    Text('正在加载更多…')
                      .fontSize($r('sys.float.Body_S'))
                      .fontColor($r('sys.color.font_secondary'))
                      .margin({ left: 8 })
                  } else if (this.noMoreResults) {
                    Text('没有更多了')
                      .fontSize($r('sys.float.Body_S'))
                      .fontColor($r('sys.color.font_tertiary'))
                  } else {
                    Text('上滑加载更多')
                      .fontSize($r('sys.float.Body_S'))
                      .fontColor($r('sys.color.font_tertiary'))
                  }
                }
                .width('100%')
                .height(48)
                .justifyContent(FlexAlign.Center)
              }
            }
          }
        }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          // ★ 2026-11-17：滚到底自动追加下一页（只在「歌曲」单结果页生效，见 loadMore()）
          .onReachEnd(() => {
            void this.loadMore();
          })
          // ⚠️ 不要给结果列表开多栏（原来按断点 1/2/3/4 栏）：
          //    歌曲行本身是「封面 + 标题/歌手 + 来源/时长」的整行卡片，铺成多栏会把
          //    文字挤窄、行与行长度还参差不齐，看起来就是"文字被拉伸对齐了"。
          //    搜索结果统一单栏、左对齐。
          // 内容铺到状态栏底下（可滚进去），但**首行**要让开浮层：状态栏 + 搜索行 56 + 类型栏 44。
          .contentStartOffset(this.searchContentTopInsetVp())
          .padding({
            left: 12,
            right: 12,
            bottom: 0
          })
          // ★★ 让内容能画进状态栏（"延伸进状态栏"）的**官方正解**：
          //   官方《开发应用沉浸式效果》→「滚动类场景」② —— 设置滚动容器的内容裁剪属性
          //   `clipContent(ContentClipMode.SAFE_AREA)`，**将内容层裁剪区域扩展至避让区**。
          //   原来 List 用的是默认 `ContentClipMode.CONTENT_ONLY`（按内容区裁）
          //   ⇒ 行一滚到状态栏那条就被裁掉，所以"偏移放哪都没用"。
          //   ⚠️ 链上任何祖先都**不能**再写 `clip(true)`（官方："需要确保父组件未设置 clip 等裁剪属性"）。
          .clipContent(ContentClipMode.SAFE_AREA)
          // ★ 底部留白**必须放在滚动视口里**（`contentEndOffset` = 内容末端到显示区边界的距离，随内容滚走）：
          //   这一页原来**一点底部留白都没有** ⇒ 滚到底最后一行会被壳层那条悬浮播放条压住。
          //   值与其他二级页同口径：56(播放条) + 16 + 16 = 88。
          //   ⚠️ 别写在外层容器的 `padding({bottom})` 上 —— 那是固定在屏幕底部的死带（用户点过的老毛病）。
              // 88 原有留白 + 64 = 搜索页迷你播放条（56 + 间距 8），避免最后一行被压住
    .contentEndOffset(152)
          .onScrollFrameBegin((offset: number): OnScrollFrameBeginHandlerResult => {
            // 列表滑动时自动收起联想（签名与 MinePage 一致）
            if (this.showSuggest && Math.abs(offset) > 1) {
              this.hideSuggest();
            }
            return { offsetRemain: offset };
          })
          // 性能取证：进页 → 内容首帧 的耗时（无设备时的唯一判据，见 `aboutToAppear`）。
          .onAppear((): void => {
            const enterAt: number = OnlineSearchPage.enterAtMs;
            hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG,
              'RzdSearchPerf content-onAppear after %{public}dms',
              enterAt > 0 ? Date.now() - enterAt : -1);
            appendPlayLog(`[RzdSearchPerf] content-onAppear ${enterAt > 0 ? Date.now() - enterAt : -1}ms`);
          })

          if (this.searching) {
            Column({ space: 8 }) {
              LoadingProgress()
                .width(40)
                .height(40)
              Text('加载中…')
                .fontSize($r('sys.float.Caption_L'))
                .fontColor($r('sys.color.font_tertiary'))
            }
          }

          // 半透明悬浮候选：顶边与搜索框底对齐（contentPaddingTop = 标题+搜索区高度）
          if (this.showSuggest && this.suggestWords.length > 0 && !this.searching) {
            // 父层 Transparent：点击/滑动可穿透到下方 List，从而触发滚动自动收起
            Column() {
              Scroll() {
                Column({ space: 0 }) {
                  ForEach(this.suggestWords, (word: string, idx: number) => {
                    // ★ 用户 2026-10-20 截图：联想词每行 = 放大镜 + 文字 + 一条分隔线
                    Row({ space: 12 }) {
                      SymbolGlyph($r('sys.symbol.magnifyingglass'))
                        .fontSize(17)
                        .fontColor([$r('sys.color.font_tertiary')])
                      Text(word)
                        .fontSize(15)
                        .fontColor($r('sys.color.font_primary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                        .textAlign(TextAlign.Start)
                    }
                    .width('100%')
                    .padding({ left: 20, right: 16, top: 11, bottom: 11 })
                    .border({ width: { bottom: 0.5 }, color: $r('sys.color.comp_divider') })
                    .onClick(() => {
                      this.pickSuggest(word);
                    })
                  }, (word: string, idx: number) => 'sgf-' + idx + '-' + word)
                }
                .width('100%')
              }
              .width('100%')
              .constraintSize({ maxHeight: 480 })
              .scrollBar(BarState.Off)
              // 与迷你播放条/搜索框同款磨砂：#30 透明度灰底 + 材质模糊
              // ★ API 26：改用系统沉浸材质（中等厚度）；背景/描边/阴影由材质接管
              .backgroundBlurStyle(this.searchControlBlur())
              .clip(true)
              .clip(true)
              .clip(true)
              .hitTestBehavior(HitTestMode.Default)
            }
            .width('100%')
            .height('100%')
            .padding({
              left: 16,
              right: 16,
              // Same measured HDS bottom edge as the result list.
              top: this.contentPaddingTop
            })
            .alignItems(HorizontalAlign.Start)
            .justifyContent(FlexAlign.Start)
            .hitTestBehavior(HitTestMode.Transparent)
            .zIndex(30)
          }
        }
        .width('100%')
        .layoutWeight(1)

        if (this.selection.batchMode && this.searchMode === 0) {
          Row({ space: 12 }) {
            Text('取消')
              .fontSize(14)
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => {
                this.exitBatchMode();
              })
            Text(this.songs.length > 0 && this.selection.keys.length >= this.songs.length ?
              '取消全选' : '全选')
              .fontSize(14)
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => {
                this.toggleSelectAll();
              })
            Blank()
            Text('已选 ' + this.selection.keys.length)
              .fontSize(14)
              .fontColor($r('sys.color.font_tertiary'))
            Text('下载')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.selection.keys.length > 0 ? $r('sys.color.font_on_primary') :
                $r('sys.color.font_tertiary'))
              .padding({ left: 18, right: 18, top: 8, bottom: 8 })
              .borderRadius(18)
              .backgroundColor(this.selection.keys.length > 0 ? this.themeState.color :
                $r('sys.color.background_tertiary'))
              .onClick(() => {
                if (this.selection.keys.length > 0) {
                  void this.openBatchQualitySheet();
                }
              })
          }
          .width('100%')
          // ★★ 2026-11-27 第二轮（用户："歌曲列表页多选也不会隐藏播放条啊"）：
          //   我上一版把播放条临时隐藏了，那是错的 —— 壳层那条浮动播放条在多选时**照常显示**，
          //   正确做法是把操作条**抬到播放条上方**（播放条 56 + 间距 8 + 导航空白区），
          //   而不是把播放条藏起来。
          .padding({
            left: 16,
            right: 16,
            top: 10,
            bottom: 56 + 8 + getNavigationBarBottomVpFromWindowUtil()
          })
          .backgroundColor($r('app.color.floating_mini_bar_background'))
        }
      }
      .width('100%')
      .height('100%')
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        // 量盒顶（窗口坐标 vp）只用于排查日志：HDS 标题栏方案下顶部由 HDS 自己让位
        const top: number = newArea.globalPosition.y as number;
        if (Math.abs(top - this.boxTopVp) > 0.5) {
          this.boxTopVp = top;
          this.refreshContentPaddingTop();
          hilog.info(SEARCH_LOG_DOMAIN, SEARCH_LOG_TAG, 'RzdSearchTop boxTop=%{public}f', top);
        }
      })
      // 页面主体从屏幕顶起排，让位由 `List.contentStartOffset(contentPaddingTop)` 负责
      .padding({ top: 0 })
      .bindSheet(this.showQualitySheet, this.BatchQualitySheet(), {
        systemMaterial: immersiveMedium(),
        detents: [SheetSize.FIT_CONTENT],
        dragBar: true,
        showClose: true,
        onWillDismiss: (action: DismissSheetAction): void => {
          action.dismiss();
          this.showQualitySheet = false;
        }
      })
  }

  build() {
    this.routedContent()
  }

  @Builder
  private routedContent() {
    // ★★ 2026-10-20（甲方口径：不用 HDS 的实色背板，顶栏保持透明）：
    //   目标页改成**普通 `NavDestination`**，与官方示例一致
    //   （`transitions-collection/SearchLongTakeTransitionPageTwo.ets` 就是普通 NavDestination
    //     + `.hideTitleBar(true)` + 搜索行画在页面内容里）。
    //   之前的 `HdsNavDestination` 会在 pop 时跑自己的页面转场（真机日志里源节点被甩到 x=-一屏宽），
    //   把 `geometryTransition` 的一镜到底挤掉 —— 这就是"进有动画、退没有"的根。
    //   搜索行的**位置与外观不变**：状态栏下方 0~56，玻璃胶囊 40、间距 10、右侧音源胶囊；
    //   区别只是它不再由 HDS 标题栏承载，页面顶部也没有任何实色背板。
    NavDestination() {
      // 内容铺满整页（含状态栏区域），搜索行/类型栏**浮**在上面：
      // 甲方 2026-10-20：「内容还是没延伸进状态栏」——列表要能滚到状态栏底下，
      // 所以不能再用"状态栏占位 → 行 → 类型栏 → 内容"的竖排，改成 Stack 覆盖。
      Stack({ alignContent: Alignment.TopStart }) {
        Column() {
          this.searchContent()
        }
        .width('100%')
        .height('100%')

        Column() {
          this.searchRow()
          this.typeBar()
        }
        .width('100%')
        // 浮层自己让状态栏：搜索行仍是 56 高（玻璃胶囊 40），位置就是状态栏正下方。
        .padding({ top: WindowUtil.getInstance().resolveStatusBarTopVp() })
        .backgroundColor(Color.Transparent)
        // ★★★ 2026-10-24（甲方：「搜索页的联想那个框会被上面那行（综合、歌单、歌曲、歌手、专辑）挡住」）：
        //   联想面板的 `top` 取的是 `contentPaddingTop = max(searchRowBottom, typeBarBottom) - boxTop`，
        //   而 `typeBarBottomVp` **从来没有被写过**（恒 0）⇒ inset 只等于搜索行底边（94vp），
        //   面板顶部那 44vp（类型栏高度）正好压在胶囊行下面 ⇒ 看起来"被挡住"。
        //   ⇒ 在**整个浮层**（搜索行 + 类型栏）上量一次底边，写回 `typeBarBottomVp`。
        .onAreaChange((_old: Area, area: Area): void => {
          const bottom: number = Number(area.globalPosition.y) + Number(area.height);
          if (Math.abs(bottom - this.typeBarBottomVp) > 0.5) {
            this.typeBarBottomVp = bottom;
            this.refreshContentPaddingTop();
          }
        })

        // 方式 C：搜索页自己的迷你播放条（与其它二级页同一套 56vp 胶囊 + HDS 材质）
        Column() {
          this.searchMiniBar()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.End)
        .padding({ bottom: SEARCH_MINI_BAR_BOTTOM_MARGIN })
        // 键盘避让：键盘弹出时整条上抬，避免被输入法盖住
        .translate({ y: -this.searchMiniBarKeyboardLiftVp() })
        .hitTestBehavior(HitTestMode.Transparent)
      }
      .width('100%')
      .height('100%')
      // 半模态内容根：宿主已有材质，这里不能再铺不透明底
    }
    .onBackPressed((): boolean => {
      this.closeSearch();
      return true;
    })
    // 官方示例：从 `NavDestinationContext` 拿本页所在的栈（`PageOne.ets:61-64`）。
    .onReady((context: NavDestinationContext): void => {
      this.ownStack = context.pathStack;
    })
    // 搜索行已画在页面内容里（见上面那个 Column），这里彻底关掉标题栏：
    // 没有 HDS 的实色背板，也不会在 pop 时被标题栏子树拆解拖累转场。
    .hideTitleBar(true)
    .hideBackButton(true)
    .backgroundColor($r('app.color.background_secondary'))
    // ★★ 用户 2026-10-11：「顶栏标题错位的问题还在，你应该参考一下其他显示正常的页面是怎么写的」。
    //   逐页对比后：显示正常的 MinePage / RecommendPage **都没有** expandSafeArea，
    //   而所有标题偏低的页面都有 ⇒ 照正常页面去掉它（官方语义：expandSafeArea 只延伸**绘制区**，
    //   「子组件相对屏幕位置不变」，但它会让 HDS 标题栏的定位多让一次）。
    //   页面底色由页盒自身 ackgroundColor 铺满（盒顶 = 0，实测见 RzdPageTopInset），不需要它补状态栏那一条。
    // ★★ 状态栏三件套（2026-10-11 定稿，用户第三次纠正后）：这里的 `ignoreLayoutSafeArea` **必须带 TOP** ——
    //   HDS 标题栏自己会按"状态栏高度"往下让位，所以页面盒子必须从屏幕 y=0 起排；
    //   只写 BOTTOM（盒子从状态栏下沿起排）会变成"盒子让一次 + 标题栏再让一次" ⇒
    //   整条标题掉到状态栏下面约一个状态栏高度（用户原话「整个标题移到了状态栏下面」），
    //   内容也跟着多顶 38vp（「上方留的空距有点大了」）。
    //   盒子从 0 起排后：标题栏 = 38..94 ✔，`List.contentStartOffset(titleBarTopHeight + searchHeaderHeight)`
    //   里的 `titleBarTopHeight`（= 状态栏 + 56 = 94）正好落在 94 ✔。
    //   ⚠️ 旧注释里"根节点带 TOP 会把标题/搜索按钮顶进状态栏 / 只能留 BOTTOM"那句**是错的**，已作废。
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
    // ★★★ 2026-11-22（`entry-lab-v3`）：官方示例给目标页挂的是双向 `OPACITY`
    //   （PageTwo 的 `NavDestination().transition(OPACITY)`），但那会让**整页**在入场时
    //   从透明渐显 —— 页里的返回按钮、播放条并不参与 `geometryTransition`，位置不动，
    //   却会跟着整页一起叠到首页画面上，看起来就是"没动也跟着灰一下"。
    //   真机对照（`2ee5e84`）已验证：**无动画直进时是同色的正常白**。
    //   ⇒ 本轮只改这一处：入场**不做透明度动画**，淡出照旧保留（返回时仍然柔和消失）。
    //   搜索框的一镜到底、底栏交接都不动。
    .transition(TransitionEffect.asymmetric(TransitionEffect.IDENTITY, TransitionEffect.OPACITY))
  }
}

/** 类型栏裁剪区上下各外扩的尺寸（vp）：给官方材质投影留出的空间。 */
const TYPE_BAR_CLIP_PAD_VP: number = -24;

/** Route parameters for opening the online search page with an initial query. */
export class SearchRouteParam {
  /** Initial search keyword (e.g. a singer name). */
  query: string = '';

  constructor(query: string = '') {
    this.query = query;
  }
}

@Builder
export function OnlineSearchPageBuilder(name: string, param: Object) {
  OnlineSearchPage({
    routeParam: param
  });
}
