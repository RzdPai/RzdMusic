/*
 * Copyright (c) 2026 RzdPai
 *
 * 「回响」页 · 按无界（wujie 1.33 `views/ReportTab`）**整结构**重做的版本。
 *
 * 结构来源（不是猜的）：
 *   · 页面骨架：`ReportTab.initialRender` 的调用序列
 *       Stack → Stack(背景) → If(背景可用) → Column(顶) → Scroll>Scroll>Scroll → Column{ If(数据/空态), Row(底) }
 *       章节顺序：heroChapter → rangeChips → 其余章节（各自带条件）
 *   · 分区组件树：`RzdDocs/wujie/gen133/entry__src.main.ets.views.ReportTab.ets`
 *   · 分区属性：`ReportTab.logic.ets` 的 λ 闭包（HDS 字号令牌 / Progress 92+8 / padding 40 …）
 *
 * 数据层沿用我们自己的（`EchoReviewPage` 里的静态聚合，已导出）：推荐算法/记录口径不变。
 */

import {
  AppStorageKeys, MusicAppState, MusicStoreService, PageTopInsetHelper, PlayedSongRecord, ThemeState
} from 'musicbasic';
import { OnlinePlayUtil } from 'player';
import { AppStorageV2 } from '@kit.ArkUI';
import {
  BlurStrategy, HdsNavDestination, HdsNavDestinationTitleMode, HdsNavigationTitleBarOptions,
  ScrollEffectType, TitleSize
} from '@kit.UIDesignKit';
import {
  EchoFavorite, EchoStats, EchoTopAlbum, EchoTopArtist, EchoTopSong, MonthOption, MonthRange,
  EchoReviewPage, monthRangeOf
} from './EchoReviewPage';

/** 圆环尺寸（无界 `completionBlock`：Progress 92 + strokeWidth 8）。 */
const RING_VP: number = 92;
const RING_STROKE: number = 8;
/** 封面领奖台：中间那张大、两侧小（无界 `computeCardEdge` 体系）。 */
const PODIUM_MAIN_VP: number = 150;
const PODIUM_SIDE_VP: number = 138;

/**
 * 「回响」页（无界结构版）。
 */
@ComponentV2
export struct EchoV2Page {
  /** 主题（跟随应用主题色，取 `sys.color` 之外的高亮色）。 */
  @Param themeState: ThemeState = AppStorageV2.connect(ThemeState, AppStorageKeys.THEME_STATE,
    () => new ThemeState())!;
  @Param appState: MusicAppState = AppStorageV2.connect(MusicAppState, AppStorageKeys.MUSIC_APP_STATE,
    () => new MusicAppState())!;
  /** 点当前页签要回到顶部（壳层每次点击 +1）。 */
  @Param scrollTopCommand: number = 0;

  @Local stats: EchoStats = new EchoStats();
  @Local monthOffset: number = 0;
  @Local yearLabel: string = '';
  @Local monthLabel: string = '';
  @Local monthOptions: MonthOption[] = [];
  private store: MusicStoreService = MusicStoreService.getInstance();

  aboutToAppear(): void {
    this.reload();
  }

  @Monitor('scrollTopCommand')
  onScrollTopCommand(): void {
    this.scroller.scrollEdge(Edge.Top);
  }

  private scroller: Scroller = new Scroller();

  private reload(): void {
    const all: PlayedSongRecord[] = this.store.getPlayLog();
    const range: MonthRange = monthRangeOf(this.monthOffset);
    const prev: MonthRange = monthRangeOf(this.monthOffset - 1);
    this.yearLabel = String(range.year) + ' 年';
    this.monthLabel = range.label;
    this.monthOptions = EchoReviewPage.buildMonthOptions(all, range, this.monthOffset);
    const stats: EchoStats = EchoReviewPage.buildStats(all, range, prev);
    stats.newFavorites = EchoReviewPage.collectNewFavorites(this.store, range);
    this.stats = stats;
  }

  private jumpToMonth(next: number): void {
    if (next > 0 || next < -11 || next === this.monthOffset) {
      return;
    }
    this.monthOffset = next;
    this.reload();
  }

  /** 时段柱的最大值（柱高按它归一）。 */
  private hourMax(): number {
    let m: number = 1;
    for (let i: number = 0; i < this.stats.hourBuckets.length; i++) {
      if (this.stats.hourBuckets[i] > m) {
        m = this.stats.hourBuckets[i];
      }
    }
    return m;
  }

  /** 一天里最多听几首（日历热度按它归一）。 */
  private dayMax(): number {
    let m: number = 1;
    for (let i: number = 0; i < this.stats.dayBuckets.length; i++) {
      if (this.stats.dayBuckets[i] > m) {
        m = this.stats.dayBuckets[i];
      }
    }
    return m;
  }

  /** 听得最多的那个小时（0..23）。 */
  private peakHour(): number {
    let best: number = 0;
    let bestN: number = -1;
    for (let h: number = 0; h < this.stats.hourBuckets.length; h++) {
      if (this.stats.hourBuckets[h] > bestN) {
        bestN = this.stats.hourBuckets[h];
        best = h;
      }
    }
    return best;
  }

  private hasAnyData(): boolean {
    return this.stats.playCount > 0;
  }

  /** 播一首（领奖台/歌曲列表点击直接播）。 */
  private playSong(song: EchoTopSong): void {
    OnlinePlayUtil.playRecord(this.appState, song.record, this.getUIContext());
  }

  build() {
    HdsNavDestination() {
      this.body()
    }
    .hideTitleBar(false)
    .titleBar(this.titleBar())
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .hideBackButton(true)
    .backgroundColor($r('app.color.page_background'))
  }

  /** HDS 标题栏：`10 月 · 回响`（与首页/历史页逐字同款口径）。 */
  private titleBar(): HdsNavigationTitleBarOptions {
    return {
      avoidLayoutSafeArea: true,
      style: {
        blurStrategy: BlurStrategy.ENABLE,
        scrollEffectOpts: { scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
        originalStyle: {
          contentStyle: { titleStyle: { mainTitleColor: $r('sys.color.font_primary') } }
        },
        scrollEffectStyle: {
          contentStyle: { titleStyle: { mainTitleColor: $r('sys.color.font_primary') } }
        }
      },
      content: {
        title: {
          mainTitle: this.monthLabel + ' · 回响',
          mainTitleSize: TitleSize.TITLE_ML
        }
      }
    };
  }

  /** 页面骨架（对应无界 `initialRender` 的 Stack + Scroll + Column）。 */
  @Builder
  private body() {
    Stack({ alignContent: Alignment.TopStart }) {
      // ① 背景层（无界：ForEach 按月背景图；我们用主色渐变兜底）
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [['#1F000000', 0], ['#000000', 0.6], [this.stats.topArtists.length > 0
            ? '#33FF3B6B' : '#000000', 1]]
        })

      // ② 主滚动（三层 Scroll 是无界"折叠/吸顶"结构的外形，这里用一层 Scroll + sticky 头替代，
      //    保持同样的滚动语义：顶部内容随滚动淡出、章节标题吸顶由 `SectionHead` 自己处理）
      Scroll(this.scroller) {
        Column({ space: 22 }) {
          this.heroChapter()
          this.rangeChips()

          if (this.hasAnyData()) {
            this.chapterTitle('你听了什么', '最常听的歌、歌手、专辑')
            this.podiumCarousel()
            this.statRow()
            this.albumAndArtist()
            this.songStatBlock()
            this.chapterTitle('你是怎样的听众', '听歌时段与日历')
            this.hoursBlock()
            this.calendarBlock()
            this.completionBlock()
            this.chapterTitle('有趣的发现', '新收藏与新发现')
            this.freshBlock()
            this.newFavBlock()
          } else {
            this.emptyState()
          }

          Column().width('100%').height(120)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: PageTopInsetHelper.targetContentTopVp() + 8 })
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      .clipContent(ContentClipMode.SAFE_AREA)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
  }

  /**
   * 开篇章节（无界 `heroChapter`）：
   * `Column.width 100%` / `padding.bottom 40` / 标题 `t_title3 + Bold + tnum` / 三个 `heroStat`。
   */
  @Builder
  private heroChapter() {
    Column() {
      Column({ space: 6 }) {
        Text(this.stats.totalMinutes + ' 分钟')
          .fontSize($r('sys.float.Subtitle_L'))
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.echo_text_primary'))
          .fontFeature('"tnum" 1')
          .width('100%')
          .textAlign(TextAlign.Start)
        if (this.stats.prevMinutes > 0) {
          Text('是上个月的 ' + this.ratioText() + ' 倍')
            .fontSize($r('sys.float.Body_M'))
            .fontColor($r('app.color.echo_text_secondary'))
            .width('100%')
            .textAlign(TextAlign.Start)
        } else {
          Text('上个月还没有听歌记录')
            .fontSize($r('sys.float.Body_M'))
            .fontColor($r('app.color.echo_text_secondary'))
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        Row({ space: 16 }) {
          this.heroStat(String(this.stats.playCount), '次播放')
          this.heroStat(String(this.stats.songCount), '首歌')
          this.heroStat(String(this.stats.singerCount), '位歌手')
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ top: 8, bottom: 40 })
    }
    .width('100%')
  }

  private ratioText(): string {
    if (this.stats.prevMinutes <= 0) {
      return '—';
    }
    const r: number = this.stats.totalMinutes / this.stats.prevMinutes;
    return r.toFixed(1);
  }

  /** 单个统计（数字 `t_title1 + Bold + tnum`，说明 `t_footnote`，`Row.alignItems Bottom`）。 */
  @Builder
  private heroStat(value: string, caption: string) {
    Row({ space: 4 }) {
      Text(value)
        .fontSize($r('sys.float.Body_L'))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.echo_text_primary'))
        .fontFeature('"tnum" 1')
      Text(caption)
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_secondary'))
        .maxLines(1)
    }
    .alignItems(VerticalAlign.Bottom)
  }

  /** 年 / 月 chips（无界 `rangeChips` / `yearChip` / `monthChip`：`Row` + 文字 + `SymbolGlyph`）。 */
  @Builder
  private rangeChips() {
    Row({ space: 10 }) {
      Row({ space: 4 }) {
        Text(this.yearLabel)
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('app.color.echo_text_primary'))
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(12)
          .fontColor([$r('app.color.echo_text_secondary')])
      }
      .padding({ left: 12, right: 10, top: 7, bottom: 7 })
      .backgroundColor($r('app.color.echo_card_background'))
      .borderRadius(16)
      .onClick((): void => {
        this.jumpToMonth(this.monthOffset - 12);
      })

      Row({ space: 4 }) {
        Text(this.monthLabel)
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('app.color.echo_text_primary'))
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(12)
          .fontColor([$r('app.color.echo_text_secondary')])
      }
      .padding({ left: 12, right: 10, top: 7, bottom: 7 })
      .backgroundColor($r('app.color.echo_card_background'))
      .borderRadius(16)
      .bindMenu(this.monthMenuItems())

      Blank()

      SymbolGlyph($r('sys.symbol.chevron_left'))
        .fontSize(18)
        .fontColor([this.monthOffset > -11 ? $r('app.color.echo_text_primary')
          : $r('app.color.echo_text_faint')])
        .onClick((): void => {
          this.jumpToMonth(this.monthOffset - 1);
        })
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(18)
        .fontColor([this.monthOffset < 0 ? $r('app.color.echo_text_primary')
          : $r('app.color.echo_text_faint')])
        .onClick((): void => {
          this.jumpToMonth(this.monthOffset + 1);
        })
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  private monthMenuItems(): MenuElement[] {
    const out: MenuElement[] = [];
    for (let i: number = 0; i < this.monthOptions.length; i++) {
      const o: MonthOption = this.monthOptions[i];
      out.push({
        value: o.label,
        action: (): void => {
          this.jumpToMonth(o.offset);
        }
      });
    }
    return out;
  }

  /** 章节标题（无界 `chapterTitle` + `sectionHead`：`Column > Text`）。 */
  @Builder
  private chapterTitle(title: string, sub: string) {
    Column({ space: 2 }) {
      Text(title)
        .fontSize($r('sys.float.Subtitle_L'))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.echo_text_primary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      Text(sub)
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .margin({ top: 6 })
  }

  /** 封面领奖台（无界 `podiumCarousel`：`Column > Swiper`，每个 `podiumCard`）。 */
  @Builder
  private podiumCarousel() {
    Column() {
      Swiper() {
        ForEach(this.stats.topSongs.slice(0, 3), (song: EchoTopSong, index: number) => {
          this.podiumCard(song, index)
        }, (song: EchoTopSong, index: number) => 'podium_' + index + '_' + song.name)
      }
      .autoPlay(false)
      .indicator(this.stats.topSongs.length > 1)
      .loop(false)
      .width('100%')
      .height(PODIUM_MAIN_VP + 96)
    }
    .width('100%')
  }

  @Builder
  private podiumCard(song: EchoTopSong, index: number) {
    Column({ space: 10 }) {
      Text(this.rankLabel(index))
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_accent'))
        .fontWeight(FontWeight.Bold)
      Image(song.img.length > 0 ? song.img : $r('app.media.ic_avatar1'))
        .width(PODIUM_MAIN_VP)
        .height(PODIUM_MAIN_VP)
        .borderRadius(14)
        .objectFit(ImageFit.Cover)
        .draggable(false)
      Text(song.name)
        .fontSize($r('sys.float.Body_M'))
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.echo_text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(song.singer)
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_secondary'))
        .maxLines(1)
      Text(song.count + ' 次播放')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .onClick((): void => {
      this.playSong(song);
    })
  }

  private rankLabel(index: number): string {
    return index === 0 ? 'No.1' : (index === 1 ? 'No.2' : 'No.3');
  }

  /** 大数字行（无界 `statBlock` × N）。 */
  @Builder
  private statRow() {
    Row({ space: 18 }) {
      this.statBlock(String(this.stats.listenDays), '天听歌')
      this.statBlock(String(this.stats.newSongCount), '首新发现')
      this.statBlock(String(this.stats.completeCount), '首重复播放')
    }
    .width('100%')
    .alignItems(VerticalAlign.Bottom)
  }

  @Builder
  private statBlock(big: string, caption: string) {
    Column({ space: 2 }) {
      Text(big)
        .fontSize($r('sys.float.Subtitle_L'))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.echo_text_primary'))
        .fontFeature('"tnum" 1')
      Text(caption)
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_secondary'))
        .maxLines(2)
    }
    .alignItems(HorizontalAlign.Start)
  }

  /** 专辑 + 歌手（无界 `albumsBlock` / `artistBlock` / `artistLadder`）。 */
  @Builder
  private albumAndArtist() {
    Column({ space: 12 }) {
      Text('最常听的专辑')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      Row({ space: 10 }) {
        ForEach(this.stats.topAlbums, (album: EchoTopAlbum) => {
          Column({ space: 6 }) {
            Image(album.img.length > 0 ? album.img : $r('app.media.ic_avatar1'))
              .width(88)
              .height(88)
              .borderRadius(12)
              .objectFit(ImageFit.Cover)
            Text(album.name)
              .fontSize($r('sys.float.Caption_M'))
              .fontColor($r('app.color.echo_text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width(88)
          }
        }, (album: EchoTopAlbum) => 'album_' + album.name)
      }
      .width('100%')

      Text('最常听的歌手')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      Column({ space: 8 }) {
        ForEach(this.stats.topArtists, (artist: EchoTopArtist, index: number) => {
          Row({ space: 10 }) {
            Text(String(index + 1))
              .fontSize($r('sys.float.Caption_M'))
              .fontColor($r('app.color.echo_text_faint'))
              .width(18)
            Text(artist.name)
              .fontSize($r('sys.float.Body_M'))
              .fontColor($r('app.color.echo_text_primary'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(artist.count + ' 次')
              .fontSize($r('sys.float.Caption_M'))
              .fontColor($r('app.color.echo_text_secondary'))
          }
          .width('100%')
        }, (artist: EchoTopArtist) => 'artist_' + artist.name)
      }
      .width('100%')
    }
    .width('100%')
  }

  /** 歌曲统计（无界 `songStatBlock` / `songTailList`）。 */
  @Builder
  private songStatBlock() {
    Column({ space: 8 }) {
      Text('最常听的歌')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      ForEach(this.stats.topSongs, (song: EchoTopSong, index: number) => {
        Row({ space: 10 }) {
          Text(String(index + 1))
            .fontSize($r('sys.float.Caption_M'))
            .fontColor($r('app.color.echo_text_faint'))
            .width(18)
          Column({ space: 2 }) {
            Text(song.name)
              .fontSize($r('sys.float.Body_M'))
              .fontColor($r('app.color.echo_text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(song.singer)
              .fontSize($r('sys.float.Caption_M'))
              .fontColor($r('app.color.echo_text_secondary'))
              .maxLines(1)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Text(song.count + ' 次')
            .fontSize($r('sys.float.Caption_M'))
            .fontColor($r('app.color.echo_text_tertiary'))
        }
        .width('100%')
        .onClick((): void => {
          this.playSong(song);
        })
      }, (song: EchoTopSong) => 'topsong_' + song.name)
    }
    .width('100%')
  }

  /**
   * 听歌时段（无界 `hoursBlock`）：
   * `Row.width 100%` / `alignItems Bottom` / `accessibilityText "听歌时段分布，最爱 N 点"` /
   * 24 根柱 + 三个刻度（`t_caption`）。
   */
  @Builder
  private hoursBlock() {
    Column({ space: 10 }) {
      Text('听歌时段')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      Row({ space: 2 }) {
        ForEach(this.stats.hourBuckets, (count: number, hour: number) => {
          Column() {
            Column()
              .width('100%')
              .height(Math.max(3, Math.round(count / this.hourMax() * 78)))
              .borderRadius(3)
              .backgroundColor(hour === this.peakHour() ? $r('app.color.echo_accent')
                : $r('app.color.echo_bar_rest'))
          }
          .layoutWeight(1)
          .height(78)
          .justifyContent(FlexAlign.End)
        }, (count: number, hour: number) => 'hour_' + hour)
      }
      .width('100%')
      .height(78)
      .alignItems(VerticalAlign.Bottom)
      .accessibilityText('听歌时段分布，最爱 ' + this.peakHour() + ' 点')

      Row() {
        Text('0 点').fontSize($r('sys.float.Caption_S')).fontColor($r('app.color.echo_text_faint'))
        Blank()
        Text('12 点').fontSize($r('sys.float.Caption_S')).fontColor($r('app.color.echo_text_faint'))
        Blank()
        Text('23 点').fontSize($r('sys.float.Caption_S'))
          .fontColor($r('app.color.echo_text_faint')).textAlign(TextAlign.End)
      }
      .width('100%')
    }
    .width('100%')
  }

  /**
   * 听歌日历（无界 `calendarBlock`：`Column > Flex{ForEach}` + 3 个 If）：
   * 每格按当天次数上色，底部三行文案（连续天数 / 最多的一天 / 完整听完）。
   */
  @Builder
  private calendarBlock() {
    Column({ space: 10 }) {
      Text('听歌日历')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
        ForEach(this.stats.dayBuckets, (count: number, dayIndex: number) => {
          Column()
            .width(16)
            .height(16)
            .margin({ right: 6, bottom: 6 })
            .borderRadius(4)
            .backgroundColor(count <= 0 ? $r('app.color.echo_bar_rest')
              : $r('app.color.echo_accent'))
            .opacity(count <= 0 ? 0.5 : (0.35 + 0.65 * Math.min(1, count / this.dayMax())))
        }, (count: number, dayIndex: number) => 'day_' + dayIndex)
      }
      .width('100%')
      .accessibilityText('听歌日历，' + this.stats.listenDays + ' 天里有 ' + this.stats.listenDays + ' 天在听歌')

      Text('最长连续 ' + this.stats.longestStreak + ' 天')
        .fontSize($r('sys.float.Caption_S'))
        .fontColor($r('app.color.echo_text_secondary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      if (this.stats.bestDay > 0) {
        Text(this.monthLabel + ' ' + this.stats.bestDay + ' 日听得最多 —— ' + this.stats.bestDayCount + ' 次播放')
          .fontSize($r('sys.float.Caption_S'))
          .fontColor($r('app.color.echo_text_secondary'))
          .width('100%')
          .textAlign(TextAlign.Start)
      }
    }
    .width('100%')
  }

  /** 完播率（无界 `completionBlock`：`Progress` 92 + stroke 8，右侧三行 `t_footnote`）。 */
  @Builder
  private completionBlock() {
    Column({ space: 10 }) {
      Text('完播率')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      Row({ space: 14 }) {
        Stack({ alignContent: Alignment.Center }) {
          Progress({ value: this.stats.completeRate, total: 100, type: ProgressType.Ring })
            .width(RING_VP)
            .height(RING_VP)
            .color($r('app.color.echo_accent'))
            .backgroundColor($r('app.color.echo_bar_rest'))
            .style({ strokeWidth: RING_STROKE })
          Text(this.stats.completeRate + '%')
            .fontSize($r('sys.float.Subtitle_L'))
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.echo_text_primary'))
            .fontFeature('"tnum" 1')
        }
        .width(RING_VP)
        .height(RING_VP)

        Column({ space: 4 }) {
          Text('的歌被听到了最后')
            .fontSize($r('sys.float.Body_M'))
            .fontColor($r('app.color.echo_text_primary'))
            .width('100%')
            .textAlign(TextAlign.Start)
          Text('重复播放 ' + this.stats.completeCount + ' 首')
            .fontSize($r('sys.float.Caption_M'))
            .fontColor($r('app.color.echo_text_secondary'))
            .width('100%')
            .textAlign(TextAlign.Start)
          Text('只听一次 ' + this.stats.halfCount + ' 首')
            .fontSize($r('sys.float.Caption_M'))
            .fontColor($r('app.color.echo_text_secondary'))
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')

      Text('平均每个听歌日 ' + this.stats.perDayMinutes + ' 分钟')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
  }

  /** 新发现（无界 `freshBlock`）。 */
  @Builder
  private freshBlock() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text(String(this.stats.newSongCount))
          .fontSize($r('sys.float.Subtitle_L'))
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.echo_accent'))
          .fontFeature('"tnum" 1')
        Text('/ ' + this.stats.newSongTotal + ' 首')
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('app.color.echo_text_tertiary'))
      }
      .alignItems(VerticalAlign.Bottom)
      Text('本月第一次听到的歌')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_secondary'))
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
  }

  /** 新收藏（无界 `newFavBlock`：`Column > List{ForEach}`）。 */
  @Builder
  private newFavBlock() {
    Column({ space: 8 }) {
      Text('新收藏')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_tertiary'))
        .width('100%')
        .textAlign(TextAlign.Start)
      if (this.stats.newFavorites.length === 0) {
        Text('本月还没有新收藏')
          .fontSize($r('sys.float.Caption_M'))
          .fontColor($r('app.color.echo_text_faint'))
          .width('100%')
          .textAlign(TextAlign.Start)
      } else {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.stats.newFavorites, (fav: EchoFavorite) => {
            Column({ space: 6 }) {
              Image(fav.img.length > 0 ? fav.img : $r('app.media.ic_avatar1'))
                .width(72)
                .height(72)
                .borderRadius(10)
                .objectFit(ImageFit.Cover)
              Text(fav.name)
                .fontSize($r('sys.float.Caption_S'))
                .fontColor($r('app.color.echo_text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width(72)
            }
            .margin({ right: 10, bottom: 10 })
          }, (fav: EchoFavorite) => 'fav_' + fav.name)
        }
        .width('100%')
      }
    }
    .width('100%')
  }

  /** 空态（无界 `emptyState`：`Column > Text×2 + If`）。 */
  @Builder
  private emptyState() {
    Column({ space: 8 }) {
      Text('这个月还没有收听记录')
        .fontSize($r('sys.float.Subtitle_L'))
        .fontColor($r('app.color.echo_text_primary'))
        .width('100%')
        .textAlign(TextAlign.Center)
      Text('随便听几首，回响就会开始累积')
        .fontSize($r('sys.float.Caption_M'))
        .fontColor($r('app.color.echo_text_secondary'))
        .width('100%')
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ top: 60, bottom: 60 })
  }
}
