/*
 * Copyright (c) 2026 RzdPai
 *
 * 「回响」页的数据层（纯聚合，不含任何 UI）。
 *
 * 说明：这些类型与聚合函数原本住在 `EchoReviewPage.ets` 里；页面按无界整结构重做后，
 * 数据层拆到这里共用 —— 口径**一字未改**（`play_log` 流水 → 月度聚合）。
 */

import { MusicStoreService, PlayedSongRecord } from 'musicbasic';

/** 一段统计结果（整体重建后一次性赋给 @Local，避免深层可变状态）。 */
export class EchoStats {
  totalMinutes: number = 0;
  playCount: number = 0;
  songCount: number = 0;
  singerCount: number = 0;
  topSongs: EchoTopSong[] = [];
  topArtists: EchoTopArtist[] = [];
  topAlbums: EchoTopAlbum[] = [];
  hourBuckets: number[] = [];
  dayBuckets: number[] = [];
  listenDays: number = 0;
  newSongCount: number = 0;
  newSongTotal: number = 0;
  completeRate: number = 0;
  completeCount: number = 0;
  halfCount: number = 0;
  perDayMinutes: number = 0;
  /** 上个月的总分钟数（用来显示「是上个月的 X 倍」，官方那句）。 */
  prevMinutes: number = 0;
  /** 最长连续听歌天数（官方日历下面那三行的第一行）。 */
  longestStreak: number = 0;
  /** 当月听得最多的那一天（1-31）与次数（官方第三行「10 月 11 日听得最多 —— 2 次」）。 */
  bestDay: number = 0;
  bestDayCount: number = 0;
  /** 单曲循环之王：同一首歌连续播放次数最多的一段。 */
  loopKingName: string = '';
  loopKingSinger: string = '';
  loopKingCount: number = 0;
  loopKingImg: string = '';
  /** 深夜之歌：0–5 点播放次数最多的歌。 */
  nightName: string = '';
  nightSinger: string = '';
  nightCount: number = 0;
  nightImg: string = '';
  /** 新收藏：本月新增收藏（最多 6 首）。 */
  newFavorites: EchoFavorite[] = [];
}

/** 新收藏卡片的载体（歌名 / 歌手 / 封面）。 */
export class EchoFavorite {
  name: string = '';
  singer: string = '';
  img: string = '';
}

export class EchoTopSong {
  name: string = '';
  singer: string = '';
  img: string = '';
  count: number = 0;
  share: number = 0;
  /** 音乐源 id（'kw'|'kg'|'tx'|'wy'|'mg'），点击跳转要用。 */
  source: string = '';
  /**
   * 这首歌在本月的一条**完整播放记录**。
   *
   * ★ 用户 2026-10-14：「能不能实现一下歌曲点击直接播放」⇒ 直接把它交给
   * `OnlinePlayUtil.playRecord(appState, record, uiContext)`（它内部会：组队列 → 秒开播放页 →
   * 缺地址时后台解析，还能复用记录里缓存的 `url`），比"搜同名"稳得多。
   */
  record: PlayedSongRecord = new PlayedSongRecord();
}

export class EchoTopArtist {
  name: string = '';
  img: string = '';
  count: number = 0;
  share: number = 0;
  /** 音乐源 id，点开歌手页要用（转成 geuz 源码）。 */
  source: string = '';
}

export class EchoTopAlbum {
  name: string = '';
  img: string = '';
  count: number = 0;
  /** 音乐源 id + 平台专辑 id + 歌手名（点开专辑页要用）。 */
  source: string = '';
  albumId: string = '';
  singer: string = '';
}

/**
 * 年 / 月下拉里的一项。
 *
 * `offset` 是相对**当前月**的偏移（0 = 本月，-1 = 上月…），正好就是 `monthOffset` 的口径，
 * 所以选中某一项 = `this.monthOffset = item.offset`（见 `jumpToMonth`）。
 */
export class MonthOption {
  year: number = 0;
  month: number = 0;
  offset: number = 0;
  label: string = '';
}

const HOURS_IN_DAY: number = 24;
const DAYS_MAX: number = 31;
const TOP_SONGS: number = 3;
const TOP_ARTISTS: number = 4;
const TOP_ALBUMS: number = 3;
/**
 * 【2026-10-13 第四轮：按参考软件截图**逐像素量**出来的四个数】
 *
 * 量法：`_recover\tools\card-profile.ps1`（按饱和度找封面色块）+ `crop-grid.ps1`（裁图叠 20px 网格）
 * 量参考软件 `com.yonminma.wanting` 的回响页封面（截图 1224×2776，密度 ≈3.4px/vp）：
 *   · 中间 1st 封面 531px 宽；两侧封面**外边**高 488px ⇒ 侧/中 = 488/531 ≈ 0.92；
 *   · 侧卡可见宽 414px（由它下方三行文字的居中点反推：文字中心在离外边 207px ≈ 可见宽的一半）；
 *   · 侧卡上边斜率 dy/dx = 0.168、下边 −0.087（按**可见宽**算）；
 *   · 外高 488 → 内高 355（=488×(1−0.168−0.087)，与 `侧翼.txt` 的 0.80 对得上）。
 */
/** 侧卡封面边长（vp）：中间 150 × 0.92 ≈ 138（**变换盒就是它**，不含下面三行文字）。 */
const SIDE_CARD_VP: number = 138;
/** 中间那张（1st）的封面边长（vp）—— 与参考软件的 1st 封面一致（150vp = 510px）。 */
const MAIN_CARD_VP: number = 150;
/** 横向透视收缩：可见宽 / 封面边长 = 414/488 ≈ 0.848（绕竖轴转的余弦缩短）。 */
const SIDE_SQUEEZE: number = 0.848;
/** 上边斜率（按**收缩后**的可见宽算）：参考实测 0.168。 */
const SIDE_TOP_SLOPE: number = 0.168;
/** 下边斜率的实测值：−0.087（即下边往内**抬** 0.087×可见宽）。 */
const SIDE_BOTTOM_SLOPE: number = 0.087;

/**
 * 标题档位表（下标与各区块的 `onVisibleAreaChange` 一一对齐）。
 *
 * ★★ 2026-10-14 用户最终定稿（他明确纠正过我两次）：
 *   「我都专门说了是不要常听的 xxx，意思是保留 **[回响, 你听了什么, 你是怎样的听众, 有趣的发现]**」
 *   ⇒ 只留这四个名字，**最常听的歌手/专辑、完播率都不上标题**（否则快速滑动会像闪了好几下）：
 *     · 0 页头            → 回响
 *     · 1 你听了什么       → 你听了什么
 *     · 2 最常听的歌手     → 你听了什么（沿用上一档，不进标题表）
 *     · 3 最常听的专辑     → 你听了什么（同上）
 *     · 4 你是怎样的听众   → 你是怎样的听众
 *     · 5 完播率          → 你是怎样的听众（不进标题表，沿用上一档）
 *     · 6 新发现          → 有趣的发现（官方叫法；**页面上的区块名仍然是"新发现"**）
 */
const SECTION_NAMES: string[] =
  ['回响', '你听了什么', '你听了什么', '你听了什么', '你是怎样的听众', '你是怎样的听众', '有趣的发现'];

/** 标题栏下沿的大致高度（vp）：区块顶边越过这条线才算"当前区块"。 */
const TITLE_BAR_VP: number = 100;

/** 把 `mm:ss` 解析成秒；解析不出来算 0（不猜）。 */
function intervalSeconds(interval: string): number {
  const parts: string[] = interval.split(':');
  if (parts.length !== 2) {
    return 0;
  }
  const mm: number = Number.parseInt(parts[0], 10);
  const ss: number = Number.parseInt(parts[1], 10);
  if (Number.isNaN(mm) || Number.isNaN(ss)) {
    return 0;
  }
  return mm * 60 + ss;
}

function two(n: number): string {
  return n < 10 ? '0' + n : String(n);
}

/** 本月起止（本地时区）。 */
export class MonthRange {
  year: number = 0;
  month: number = 0;
  start: number = 0;
  end: number = 0;
  label: string = '';
}

export function monthRangeOf(offsetMonths: number): MonthRange {
  const now: Date = new Date();
  const d: Date = new Date(now.getFullYear(), now.getMonth() + offsetMonths, 1, 0, 0, 0, 0);
  const range: MonthRange = new MonthRange();
  range.year = d.getFullYear();
  range.month = d.getMonth() + 1;
  range.start = d.getTime();
  const next: Date = new Date(d.getFullYear(), d.getMonth() + 1, 1, 0, 0, 0, 0);
  range.end = next.getTime();
  range.label = range.month + ' 月';
  return range;
}


/** 「回响」聚合（全静态，UI 无关）。 */
export class EchoData {
  public static collectNewFavorites(store: MusicStoreService, range: MonthRange): EchoFavorite[] {
    const result: EchoFavorite[] = [];
    const favs: PlayedSongRecord[] = store.getFavorites();
    for (let i: number = 0; i < favs.length && result.length < 6; i++) {
      const fav: PlayedSongRecord = favs[i];
      if (fav.time >= range.start) {
        const item: EchoFavorite = new EchoFavorite();
        item.name = fav.name;
        item.singer = fav.singer;
        item.img = fav.img;
        result.push(item);
      }
    }
    return result;
  }

  /** 纯函数：把记录聚合成一段统计。 */
  public static buildStats(all: PlayedSongRecord[], range: MonthRange, prev: MonthRange): EchoStats {
    const out: EchoStats = new EchoStats();
    out.hourBuckets = [];
    for (let i: number = 0; i < HOURS_IN_DAY; i++) {
      out.hourBuckets.push(0);
    }
    out.dayBuckets = [];
    for (let i: number = 0; i < DAYS_MAX; i++) {
      out.dayBuckets.push(0);
    }
    const inMonth: PlayedSongRecord[] = [];
    const firstSeen: Map<string, number> = new Map();
    // ★ 2026-10-14：「新发现」要按**歌**（name+singer）算"是不是这个月才第一次听"，
    //   所以这里按**同一口径**再记一份每首歌的首次出现时间（`firstSeen` 是按 source|songId 记的，对不上）。
    const songFirstSeen: Map<string, number> = new Map();
    let prevSeconds: number = 0;
    // 单曲循环 / 深夜之歌的累加器
    let lastKey: string = '';
    let runLen: number = 0;
    const nightCount: Map<string, number> = new Map();
    for (let i: number = 0; i < all.length; i++) {
      const r: PlayedSongRecord = all[i];
      const key: string = r.source + '|' + r.songId;
      const prevSeen: number | undefined = firstSeen.get(key);
      if (prevSeen === undefined || r.time < prevSeen) {
        firstSeen.set(key, r.time);
      }
      const songKeyAll: string = r.name + '\u0001' + r.singer;
      const prevSongSeen: number | undefined = songFirstSeen.get(songKeyAll);
      if (prevSongSeen === undefined || r.time < prevSongSeen) {
        songFirstSeen.set(songKeyAll, r.time);
      }
      if (r.time >= range.start && r.time < range.end) {
        inMonth.push(r);
      } else if (r.time >= prev.start && r.time < prev.end) {
        prevSeconds += intervalSeconds(r.interval);
      }
    }
    out.prevMinutes = Math.round(prevSeconds / 60);
    out.playCount = inMonth.length;
    let seconds: number = 0;
    const songCount: Map<string, number> = new Map();
    const songImg: Map<string, string> = new Map();
    const artistCount: Map<string, number> = new Map();
    const artistImg: Map<string, string> = new Map();
    const albumCount: Map<string, number> = new Map();
    const albumImg: Map<string, string> = new Map();
    // ★ 2026-10-14：点封面要能跳二级页 ⇒ 顺手把**跳转需要的那几个字段**也聚出来
    //   （歌手/歌曲要 source，专辑还要 albumId + 歌手名）。
    const songSource: Map<string, string> = new Map();
    // ★ 2026-10-14：每首歌留一条完整记录（点歌直接播要用）
    const songRecord: Map<string, PlayedSongRecord> = new Map();
    const artistSource: Map<string, string> = new Map();
    const albumSource: Map<string, string> = new Map();
    const albumIdOf: Map<string, string> = new Map();
    const albumSinger: Map<string, string> = new Map();
    const days: Set<number> = new Set();
    let newest: number = 0;
    let brandNew: number = 0;
    for (let i: number = 0; i < inMonth.length; i++) {
      const r: PlayedSongRecord = inMonth[i];
      seconds += intervalSeconds(r.interval);
      const songKey: string = r.name + '\u0001' + r.singer;
      songCount.set(songKey, (songCount.get(songKey) ?? 0) + 1);
      if (r.img.length > 0 && songImg.get(songKey) === undefined) {
        songImg.set(songKey, r.img);
      }
      if (r.source.length > 0 && songSource.get(songKey) === undefined) {
        songSource.set(songKey, r.source);
      }
      if (songRecord.get(songKey) === undefined) {
        songRecord.set(songKey, r);
      }
      artistCount.set(r.singer, (artistCount.get(r.singer) ?? 0) + 1);
      if (r.img.length > 0 && artistImg.get(r.singer) === undefined) {
        artistImg.set(r.singer, r.img);
      }
      if (r.source.length > 0 && artistSource.get(r.singer) === undefined) {
        artistSource.set(r.singer, r.source);
      }
      if (r.albumName.length > 0) {
        albumCount.set(r.albumName, (albumCount.get(r.albumName) ?? 0) + 1);
        if (r.img.length > 0 && albumImg.get(r.albumName) === undefined) {
          albumImg.set(r.albumName, r.img);
        }
        if (r.source.length > 0 && albumSource.get(r.albumName) === undefined) {
          albumSource.set(r.albumName, r.source);
        }
        if (r.albumId.length > 0 && albumIdOf.get(r.albumName) === undefined) {
          albumIdOf.set(r.albumName, r.albumId);
        }
        if (r.singer.length > 0 && albumSinger.get(r.albumName) === undefined) {
          albumSinger.set(r.albumName, r.singer);
        }
      }
      const d: Date = new Date(r.time);
      out.hourBuckets[d.getHours()] = out.hourBuckets[d.getHours()] + 1;
      // 单曲循环之王：相邻两条记录同曲即算一次连播（records 按时间升序）
      const curKey: string = r.name + '|' + r.singer;
      if (curKey === lastKey) {
        runLen++;
      } else {
        lastKey = curKey;
        runLen = 1;
      }
      if (runLen > out.loopKingCount) {
        out.loopKingCount = runLen;
        out.loopKingName = r.name;
        out.loopKingSinger = r.singer;
        out.loopKingImg = r.img;
      }
      // 深夜之歌：0–5 点
      const hh: number = d.getHours();
      if (hh >= 0 && hh < 5) {
        const prev: number = nightCount.get(curKey) ?? 0;
        nightCount.set(curKey, prev + 1);
        if (prev + 1 > out.nightCount) {
          out.nightCount = prev + 1;
          out.nightName = r.name;
          out.nightSinger = r.singer;
          out.nightImg = r.img;
        }
      }
      const dayIndex: number = d.getDate() - 1;
      if (dayIndex >= 0 && dayIndex < DAYS_MAX) {
        out.dayBuckets[dayIndex] = out.dayBuckets[dayIndex] + 1;
      }
      days.add(d.getDate());
      if (r.time > newest) {
        newest = r.time;
      }
    }
    out.totalMinutes = Math.round(seconds / 60);
    out.songCount = songCount.size;
    out.singerCount = artistCount.size;
    out.listenDays = days.size;
    let streak: number = 0;
    for (let i: number = 0; i < DAYS_MAX; i++) {
      // ★ 2026-10-14：顺手把「听得最多的那一天」算出来（原来 bestDay/bestDayCount 只声明没赋值 ⇒
      //   日历那行永远显示"还没有哪一天听得特别多"，用户报的 bug）
      if (out.dayBuckets[i] > out.bestDayCount) {
        out.bestDayCount = out.dayBuckets[i];
        out.bestDay = i + 1;
      }
      if (out.dayBuckets[i] > 0) {
        streak++;
        if (streak > out.longestStreak) {
          out.longestStreak = streak;
        }
      } else {
        streak = 0;
      }
    }
    out.perDayMinutes = out.listenDays > 0 ? Math.round(out.totalMinutes / out.listenDays) : 0;
    // ★ 2026-10-14：「新发现」原来在**播放记录**上累加 brandNew ⇒ 31 条记录 / 28 首歌，分子比还分母大（用户报的怪值）。
    //   改成按**歌**算：本月听过的歌里，首次出现时间落在本月的才算"新发现"。
    songCount.forEach((count: number, songKey: string): void => {
      if ((songFirstSeen.get(songKey) ?? 0) >= range.start) {
        brandNew++;
      }
    });
    out.newSongCount = brandNew;
    out.newSongTotal = songCount.size;
    // 完播率（口径：本月听过的歌里播过 ≥2 次的占比 —— 播放链路没有"是否听完"的落库，见文件头）
    let repeated: number = 0;
    songCount.forEach((count: number): void => {
      if (count >= 2) {
        repeated++;
      }
    });
    out.completeCount = repeated;
    out.halfCount = Math.max(0, songCount.size - repeated);
    out.completeRate = songCount.size > 0 ? Math.round(repeated * 100 / songCount.size) : 0;
    // Top 榜（简单选择排序，榜单只要前几个，规模很小）
    out.topSongs = EchoData.pickSongs(songCount, songImg, songSource, songRecord, out.playCount);
    out.topArtists = EchoData.pickArtists(artistCount, artistImg, artistSource, out.playCount);
    out.topAlbums = EchoData.pickAlbums(albumCount, albumImg, albumSource, albumIdOf, albumSinger);
    return out;
  }

  public static pickSongs(counts: Map<string, number>, imgs: Map<string, string>,
    sources: Map<string, string>, records: Map<string, PlayedSongRecord>, total: number): EchoTopSong[] {
    const out: EchoTopSong[] = [];
    const used: Set<string> = new Set();
    for (let n: number = 0; n < TOP_SONGS; n++) {
      let bestKey: string = '';
      let best: number = -1;
      counts.forEach((value: number, key: string): void => {
        if (!used.has(key) && value > best) {
          best = value;
          bestKey = key;
        }
      });
      if (bestKey.length === 0) {
        break;
      }
      used.add(bestKey);
      const parts: string[] = bestKey.split('\u0001');
      const item: EchoTopSong = new EchoTopSong();
      item.name = parts[0];
      item.singer = parts.length > 1 ? parts[1] : '';
      item.img = imgs.get(bestKey) ?? '';
      item.source = sources.get(bestKey) ?? '';
      const rec: PlayedSongRecord | undefined = records.get(bestKey);
      if (rec !== undefined) {
        item.record = rec;
      }
      item.count = best;
      item.share = total > 0 ? Math.round(best * 100 / total) : 0;
      out.push(item);
    }
    return out;
  }

  public static pickArtists(counts: Map<string, number>, imgs: Map<string, string>,
    sources: Map<string, string>, total: number): EchoTopArtist[] {
    const out: EchoTopArtist[] = [];
    const used: Set<string> = new Set();
    for (let n: number = 0; n < TOP_ARTISTS; n++) {
      let bestKey: string = '';
      let best: number = -1;
      counts.forEach((value: number, key: string): void => {
        if (!used.has(key) && value > best) {
          best = value;
          bestKey = key;
        }
      });
      if (bestKey.length === 0) {
        break;
      }
      used.add(bestKey);
      const item: EchoTopArtist = new EchoTopArtist();
      item.name = bestKey;
      item.img = imgs.get(bestKey) ?? '';
      item.source = sources.get(bestKey) ?? '';
      item.count = best;
      item.share = total > 0 ? Math.round(best * 100 / total) : 0;
      out.push(item);
    }
    return out;
  }

  public static pickAlbums(counts: Map<string, number>, imgs: Map<string, string>,
    sources: Map<string, string>, ids: Map<string, string>, singers: Map<string, string>): EchoTopAlbum[] {
    const out: EchoTopAlbum[] = [];
    const used: Set<string> = new Set();
    for (let n: number = 0; n < TOP_ALBUMS; n++) {
      let bestKey: string = '';
      let best: number = -1;
      counts.forEach((value: number, key: string): void => {
        if (!used.has(key) && value > best) {
          best = value;
          bestKey = key;
        }
      });
      if (bestKey.length === 0) {
        break;
      }
      used.add(bestKey);
      const item: EchoTopAlbum = new EchoTopAlbum();
      item.name = bestKey;
      item.img = imgs.get(bestKey) ?? '';
      item.source = sources.get(bestKey) ?? '';
      item.albumId = ids.get(bestKey) ?? '';
      item.singer = singers.get(bestKey) ?? '';
      item.count = best;
      out.push(item);
    }
    return out;
  }

  /**
   * 历史里出现过的「年-月」清单（降序，含当前选中的那个月），给年/月下拉用。
   *
   * `MonthOption.offset` 与 `monthOffset` 同口径（0 = 本月），所以选中即 `monthOffset = offset`。
   * 未来月份不列（offset > 0 直接跳过）。
   * @param all 全部播放记录
   * @param selected 当前选中的月份区间（用它换算每个候选月份的 offset）
   * @param selectedOffset 当前选中的 monthOffset
   */
  public static buildMonthOptions(all: PlayedSongRecord[], selected: MonthRange,
    selectedOffset: number): MonthOption[] {
    const seen: Set<string> = new Set();
    const list: MonthOption[] = [];
    const add = (y: number, m: number): void => {
      const key: string = y + '-' + m;
      if (seen.has(key)) {
        return;
      }
      const offset: number = selectedOffset + (y - selected.year) * 12 + (m - selected.month);
      if (offset > 0) {
        return;
      }
      seen.add(key);
      const o: MonthOption = new MonthOption();
      o.year = y;
      o.month = m;
      o.offset = offset;
      o.label = m + ' 月';
      list.push(o);
    };
    for (let i: number = 0; i < all.length; i++) {
      const d: Date = new Date(all[i].time);
      add(d.getFullYear(), d.getMonth() + 1);
    }
    // 选中的那个月一定在列表里（哪怕它没有任何记录，否则下拉里选不回当前视图）
    add(selected.year, selected.month);
    list.sort((a: MonthOption, b: MonthOption): number => b.offset - a.offset);
    return list;
  }
}
