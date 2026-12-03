/*
 * 本地音乐库（设备里的音频文件，导入进沙箱的那一份）
 *
 * 对应 listen 的文件：entry/src/main/ets/core/local/LocalMusic.ets（逐行移植）
 *
 * 适配点（与 listen 的差异，逐条）：
 *  1) 歌词匹配的在线歌曲类型：LxMusicInfo -> MatchSongInfo（见 ./LyricMatch），
 *     索引里的 matchJson / matchSource 字段与语义不变。
 *  2) 进度与「库版本」：listen 用 ArkUI 状态管理 V1 的 AppStorage（AppStorage.get/setOrCreate，
 *     键 local_version / local_progress）。RzdMusic 是 V2，改用 AppStorageV2 + LocalMusicImportState
 *     （@ObservedV2 + @Trace）。键名内联为 LOCAL_MUSIC_IMPORT_STATE_KEY（'musichome_LocalMusicImportState'）：
 *     常量本该加进 common/musicbasic 的 AppStorageKeys，但本模块不允许改那个文件，
 *     所以先内联在这里并导出（等 Constants.ets 允许改时再搬过去）。
 *  3) 封面：listen 走 CoverStore。这里不再依赖任何封面仓库，直接在
 *     files/local_music/covers/<key>.jpg 落 JPEG（quality 80），读封面用 fileUri 取 URI。
 *  4) 歌单 / 收藏：侧表（index.json 的 lists，收藏用 'love' 键）保留在本地索引里；
 *     同时把本地歌行写成 PlayedSongRecord（source='local'、songId=<本地 key>）交给
 *     MusicStoreService.addSongToPlaylist / addFavorite —— 这样歌单页 / 收藏页能直接显示本地歌。
 *     侧表另有用途：同步（features/sync 依赖本模块）用「远端歌单覆盖本地」时，
 *     侧表能知道哪些本地歌原本挂在哪个歌单里，可以把它们重新合并进去（对应 listen 的
 *     LocalLibrary.mirrorToSession / playlistSongs 合并逻辑，由同步侧按 listKeys() 使用）。
 *  5) 歌词文本解码：listen 用 LxCrypto.bytesToUtf8，这里用 util.TextDecoder（utf-8 / gbk）。
 *  6) Picker 交互从 listen 的 view 搬进本文件（importFiles / importFolder），
 *     UI 只负责按钮与提示，核心只依赖 common.UIAbilityContext（RzdMusic 能从
 *     getUIContext().getHostContext() 拿到）。
 *  7) 删掉了 listen 的 PlaySession / AudioCache / DownloadManager 依赖（RzdMusic 里没有对应类）。
 *
 * ★★ 2026-12-03 定稿（用户："文件夹时用复制，单文件时用授权" + "必须放 Download 目录"）：
 *   - **文件夹导入 ⇒ 复制到官方给应用的 Download 专属目录**：用
 *     `DocumentSaveOptions.pickerMode = DocumentPickerMode.DOWNLOAD` 调一次 `save()`，
 *     系统自动创建 `Download/<包名>/` 并把**自带持久化权限**的 URI/路径返回给我们，
 *     之后 `copyFileSync` 进去即可（重启可读、无需任何权限声明，**不回落沙箱**）；
 *   - **单文件导入 ⇒ 不复制**，只记 Picker 给的原文件 URI（临时授权，重启后需重选一次）；
 *   - 一律**不声明** `ohos.permission.FILE_ACCESS_PERSIST`（受限 ACL，上架被驳）；
 *   - 单文件那批"授权失效"后，重新走一次「导入音乐」选同一个文件即可**重新授权**
 *     （命中指纹只刷新 srcPath，不会产生第二份条目）；
 *
 * 落盘布局（与 listen 完全一致）：
 *   files/local_music/index.json                  { version, songs, lists, autoMatchLyric }
 *   files/local_music/<key>.<后缀>                 音频副本
 *   files/local_music/<key>.lrc                   同目录同名歌词（有就一起拷）
 *   files/local_music/covers/<key>.jpg            内嵌封面
 * **不要**写进播放缓存目录（player 的下载缓存是 LRU 淘汰目录，用户导入的歌是资产不是缓存）。
 */

import { common } from '@kit.AbilityKit';
import { AppStorageV2 } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import { fileIo as fs, fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { media } from '@kit.MediaKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { http } from '@kit.NetworkKit';
import { MusicStoreService, PlayedSongRecord, SongItem, appendError, appendPlayLog,
  sniffAudioContainerExt } from 'musicbasic';
import { autoMatchLyric, AutoMatchResult, infoFromJson, infoToJson, MatchSongInfo } from 'player';
import { lxGetLyricFull, LyricFullResult, setLocalLyricResolver } from 'player';

const DOMAIN: number = 0x0001;
const TAG: string = 'LocalMusic';

const DIR_NAME: string = 'local_music';
const COVER_DIR: string = 'covers';
const INDEX_FILE: string = 'index.json';
const INDEX_VERSION: number = 1;

/**
 * AVPlayer / AVMetadataExtractor 官方列出的音频格式。
 * 不在这个列表里的（ape / wma / dsf / dff 等）导入时要明确告诉用户，不能静默丢掉。
 */
const SUPPORTED_EXTS: string[] = ['.mp3', '.flac', '.m4a', '.aac', '.ogg', '.wav', '.amr'];

/**
 * 明知放不了、但确实是音频的后缀
 *
 * 只有这些才会报「格式不支持」。选文件夹时目录里还躺着一堆 `.lrc`、封面图、
 * `desktop.ini` 之类，它们不是歌曲，报成失败只会让用户莫名其妙 —— 那些静默跳过。
 */
const UNSUPPORTED_AUDIO_EXTS: string[] = ['.ape', '.wma', '.dsf', '.dff', '.opus', '.aiff', '.aif',
  '.m4b', '.mpc', '.tak', '.wv'];

/** 封面落盘时的 JPEG 质量（内嵌封面常有 3000×3000，列表里根本用不上） */
const COVER_QUALITY: number = 80;

/** 歌词文件大小上限（正常 .lrc 只有几 KB，防止把奇怪的大文件整份读进内存） */
const LRC_MAX_BYTES: number = 512 * 1024;

/** 单次导入的上限（AudioViewPicker 在 API 20 及以前也是 500） */
const MAX_PICK: number = 500;

/** 本地歌在 SongItem.source / musicInfo 里的标记 */
export const LOCAL_SOURCE: string = 'local';
/** 本地歌的条目 id 前缀（洛雪也用 'local' 表示本地歌曲） */
export const LOCAL_ID_PREFIX: string = 'local_';
/** 收藏在侧表里用的 listId */
export const LOVE_LIST_ID: string = 'love';

/**
 * 本地音乐导入状态 / 库版本（AppStorageV2）
 *
 * 键名本该放进 common/musicbasic 的 AppStorageKeys（前缀约定 musichome_），
 * 但本模块不允许改那个文件，所以内联在这里并导出。
 */
export const LOCAL_MUSIC_IMPORT_STATE_KEY: string = 'musichome_LocalMusicImportState';

/**
 * 本地音乐库的可观察状态（ArkUI 状态管理 V2）
 *
 * version：导入 / 删除 / 歌单侧表变动 / 歌词匹配变化后 +1，界面 @Monitor 它重新读列表
 * progress：导入进度（`3/120 歌名`），空闲时是空串
 */
@ObservedV2
export class LocalMusicImportState {
  @Trace public version: number = 0;
  @Trace public progress: string = '';
  @Trace public importing: boolean = false;
}

/** 取全局共享的导入状态（AppStorageV2 单例） */
export function localMusicImportState(): LocalMusicImportState {
  return AppStorageV2.connect(LocalMusicImportState, LOCAL_MUSIC_IMPORT_STATE_KEY,
    () => new LocalMusicImportState())!;
}

/** 一键匹配批量结果 */
export interface MatchAllResult {
  ok: number;
  fail: number;
  total: number;
}

interface Id3ParseResult {
  title: string;
  artist: string;
  album: string;
  lyrics: string;
  coverJpeg: ArrayBuffer | null;
}

/** 一条本地歌曲（落盘索引里的一行） */
export interface LocalSongEntry {
  /** 稳定标识（不含 local_ 前缀），同时作为 SongItem.songId */
  key: string;
  /** 沙箱里的文件名（含后缀）——**旧数据**才有；新导入留空 */
  file: string;
  /**
   * ★★★ 2026-11-19（用户：「本地歌曲导入会**复制一份**，占两份空间」）：
   * **原文件的路径或 URI**（Picker 给的 `file://docs/...` 或绝对路径）。
   *
   * 文件夹导入：`srcPath` = 副本**绝对路径**（`Download/RzdMusic/<key><ext>` 或沙箱回退），
   *            `file` 留空（长期有效）；
   * 单文件导入：`srcPath` = 原文件 URI，`file` 空（临时授权）。
   * `getPlayPath()` 优先 `srcPath`（并验"真能打开"），为空才退回 `${dir}/${file}`。
   */
  srcPath: string;
  /** 封面文件名（covers/ 下），没有内嵌封面时为空串 */
  cover: string;
  /**
   * 一起导入的同名歌词文件名（`.lrc`），没有就是空串
   *
   * 同一个目录里的歌词是**精确匹配**：不联网、不会配错，所以播放时优先用它。
   */
  lrc: string;
  /** 在线匹配到的平台歌曲（MatchSongInfo 的 JSON），空串 = 还没匹配到 */
  matchJson: string;
  /** 匹配结果来自哪个平台（kw / kg / tx / mg / wy） */
  matchSource: string;
  /**
   * 上次自动匹配的时刻（0 = 从没试过）
   *
   * 用来避免「每放一次就搜一次、每次都搜不到」：搜过一次（哪怕是没搜到）就记下来，
   * 之后只有用户手动纠正时才会再搜。
   */
  matchAt: number;
  name: string;
  singer: string;
  album: string;
  /** 毫秒；读不到标签时为 0（播放时以播放器报的时长为准） */
  durationMs: number;
  sizeBytes: number;
  addedAt: number;
  /** 去重指纹：大小 + 文件名（小写）。同一份文件重复导入时命中 */
  fingerprint: string;
}

/** 导入结果统计 */
export interface ImportResult {
  added: number;
  /** 已经导入过（指纹命中） */
  skipped: number;
  /** 格式不支持 */
  unsupported: number;
  /** 打开/拷贝/读标签失败 */
  failed: number;
  /**
   * 选择器层面的提示（用户取消 / 打开选择器失败 / 目录里没找到文件），空串 = 无
   *
   * listen 里这些提示散在 view 的 toast 里；这里并进返回值，UI 一句话就能说清。
   */
  message: string;
}

/** 落盘索引 */
interface LocalIndex {
  version: number;
  songs: LocalSongEntry[];
  /**
   * @deprecated 2026-12-02：**不再使用**（旧的"持久化授权 URI"列表）。
   * 保留字段只是为了**能读旧索引**（缺省当空数组），写回时一律空数组。
   * 现在导入即把音频复制进沙箱，不需要任何持久化授权。
   */
  uris: string[];
  /** 非同步侧表：歌单 id -> 该歌单里的本地歌 key 列表（收藏用 'love' 键） */
  lists: Record<string, string[]>;
  /** 「设置 - 播放设置 - 本地音乐自动匹配歌词」开关，默认开 */
  autoMatchLyric: boolean;
}

/** 读标签的结果（内部用） */
interface LocalMeta {
  name: string;
  singer: string;
  album: string;
  durationMs: number;
  coverFile: string;
}

/**
 * 本地音乐库（单例）
 *
 * 本模块不依赖播放与同步模块（只借 musicbasic 的 MusicStoreService 写歌单 / 收藏行），
 * 是本地歌的唯一持有者：
 *   - 音频副本与索引：files/local_music/index.json
 *   - 封面：files/local_music/covers/
 *   - 非同步侧表：index.json 的 lists（本地歌进了哪些歌单 / 收藏）
 */
export class LocalMusic {
  private static instance: LocalMusic | null = null;

  static getInstance(): LocalMusic {
    if (LocalMusic.instance === null) {
      LocalMusic.instance = new LocalMusic();
    }
    return LocalMusic.instance;
  }

  private dir: string = '';
  /** 已持久化授权的 URI（文件夹/单文件）；启动时逐个 activate */
  private coverDir: string = '';
  private ready: boolean = false;
  /** 导入顺序（旧 -> 新）；界面用 getSongs() / getSongItems() 取倒序 */
  private songs: LocalSongEntry[] = [];
  /** 歌单 id -> 本地歌 key 列表。用 Map 而不是 Record：ArkTS 不允许 delete 运算符 */
  private lists: Map<string, string[]> = new Map<string, string[]>();
  private byKey: Map<string, LocalSongEntry> = new Map();
  private byFingerprint: Set<string> = new Set();
  /**
   * 应用在公共 Download 下的**专属目录**真实路径（官方 DOWNLOAD 模式保存返回，URI 自带持久化权限）。
   * 空串 = 还没取到 / 取失败。
   */
  private downloadDirCache: string = '';
  private seq: number = 0;
  /** 自动匹配歌词开关（落盘在索引里） */
  private autoMatch: boolean = true;
  /** 用户点了取消：导入循环在下一个文件前退出 */
  private cancelled: boolean = false;

  /**
   * 初始化：建目录 + 读索引
   *
   * 由宿主在拿到 UIAbilityContext 后调一次（RzdMusic 里是 getAppRuntime().context，
   * 页面侧也可用 this.getUIContext().getHostContext()）；重复调用是安全的。
   */
  init(context: common.UIAbilityContext): void {
    if (this.ready) {
      return;
    }
    this.dir = `${context.filesDir}/${DIR_NAME}`;
    this.coverDir = `${this.dir}/${COVER_DIR}`;
    try {
      if (!fs.accessSync(this.dir)) {
        fs.mkdirSync(this.dir);
      }
      if (!fs.accessSync(this.coverDir)) {
        fs.mkdirSync(this.coverDir);
      }
      this.ready = true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'create dir failed: %{public}s', JSON.stringify(e));
      this.ready = false;
      return;
    }
    this.load();
    // ★ 2026-11-19：本地歌改成**直接引用原文件**（不再复制）⇒ 每次启动必须激活已持久化的授权，
    //   否则系统库里权限还在、但本进程用不了，表现就是"本地歌全不见了"。
    // 播放侧不能反向依赖本模块（本模块依赖 player），所以由这里把「本地歌取词」
    // 注册进播放链路：MediaService 遇到 source === 'local' 时回调它。
    setLocalLyricResolver((song: SongItem): Promise<string> => this.resolveLyricForPlayback(song));
  }

  /**
   * 播放本地歌时取歌词（播放链路通过 setLocalLyricResolver 回调到这里）
   *
   * 顺序与 listen 一致：同名 `.lrc`（精确、离线）→ 之前匹配好的平台歌词 →
   * 设置允许时自动匹配一次 → 都没有就返回空串（宁可不显示，也不显示错的）。
   * @param song 播放队列里的本地歌条目（songId 即本地 key）
   * @returns 歌词文本，取不到时为空串
   */
  private async resolveLyricForPlayback(song: SongItem): Promise<string> {
    const key: string = song.songId;
    if (key.length === 0) {
      return '';
    }
    if (this.hasLocalLyric(key)) {
      return this.lrcTextOf(key);
    }
    const matched: MatchSongInfo | null = this.matchOf(key);
    if (matched !== null) {
      return this.fetchMatchedLyric(matched);
    }
    if (!this.getAutoMatchLyric()) {
      return '';
    }
    const auto: MatchSongInfo | null = await this.matchLyric(key);
    if (auto === null) {
      return '';
    }
    return this.fetchMatchedLyric(auto);
  }

  /** 按已匹配到的平台歌曲取词；平台不应答时返回空串 */
  private async fetchMatchedLyric(info: MatchSongInfo): Promise<string> {
    try {
      const full: LyricFullResult = await lxGetLyricFull(info.source, info.songId, info.name, info.singer);
      return full.main;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'fetch matched lyric failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  isReady(): boolean {
    return this.ready;
  }

  // ------------------------------------------------------------ 读取

  /**
   * 全部本地歌条目（按导入时间倒序：新导入的在最前面）
   *
   * 这是给界面 / 歌单合并用的顺序；内部落盘顺序仍是导入顺序（旧 -> 新）。
   */
  getSongs(): LocalSongEntry[] {
    const out: LocalSongEntry[] = [];
    for (let i = this.songs.length - 1; i >= 0; i--) {
      out.push(this.songs[i]);
    }
    return out;
  }

  /** 全部本地歌的播放条目（倒序，新导入在最前） */
  getSongItems(): SongItem[] {
    const out: SongItem[] = [];
    for (let i = this.songs.length - 1; i >= 0; i--) {
      out.push(this.toSongItem(this.songs[i]));
    }
    return out;
  }

  count(): number {
    return this.songs.length;
  }

  totalBytes(): number {
    let sum: number = 0;
    for (const song of this.songs) {
      sum += song.sizeBytes;
    }
    return sum;
  }

  /** 按 key 取一条条目（没有返回 undefined） */
  entryOf(key: string): LocalSongEntry | undefined {
    return this.byKey.get(key);
  }

  /** 沙箱里的绝对音频路径；文件不在了返回空串（用户清过数据 / 文件被误删） */
  getPlayPath(key: string): string {
    // ★ 2026-11-19：**先看原文件**（不复制那批）——旧数据 `srcPath` 为空，自动退回沙箱副本。
    const direct: LocalSongEntry | undefined = this.byKey.get(key);
    if (direct !== undefined && direct.srcPath.length > 0) {
      // ★ 2026-12-02：不复制音频后，临时授权会随应用被回收/重启失效。
      //   ⚠️ 不能用 `fs.accessSync` 判断：授权失效时它对**存在的外部文件**仍返回 true
      //   （它不校验读权限），结果就是"能打开播放器但不出声"。这里**真开一次**再关。
      let probe: fs.File | undefined = undefined;
      try {
        probe = fs.openSync(direct.srcPath, fs.OpenMode.READ_ONLY);
        return direct.srcPath;
      } catch (e) {
        appendPlayLog('[本地音乐] re-auth needed: ' + direct.srcPath.substring(0, 80));
        return '';
      } finally {
        try {
          if (probe !== undefined) {
            fs.closeSync(probe);
          }
        } catch (_e2) {
          // 关不上就算了
        }
      }
    }
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined) {
      return '';
    }
    const path: string = `${this.dir}/${song.file}`;
    try {
      return fs.accessSync(path) ? path : '';
    } catch (e) {
      return '';
    }
  }

  /** 沙箱里的绝对封面路径（file:// URI），没有封面返回空串 */
  getCoverUri(key: string): string {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined || song.cover.length === 0) {
      return '';
    }
    try {
      return fileUri.getUriFromPath(`${this.coverDir}/${song.cover}`);
    } catch (e) {
      // 取不到 URI 就不给封面（列表退回占位图），不要让一行图把整页带崩
      hilog.warn(DOMAIN, TAG, 'cover uri failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  hasKey(key: string): boolean {
    return this.byKey.has(key);
  }

  /** 条目 id（`local_<key>`）是否还在库里（界面按它隐藏音质 / 下载入口） */
  hasId(id: string): boolean {
    const key: string = this.keyOfId(id);
    return key.length > 0 && this.byKey.has(key);
  }

  /** 本地 key -> 条目 id（`local_<key>`） */
  idOfKey(key: string): string {
    return `${LOCAL_ID_PREFIX}${key}`;
  }

  /** 从条目 id（`local_<key>`）取 key */
  keyOfId(id: string): string {
    return id.startsWith(LOCAL_ID_PREFIX) ? id.substring(LOCAL_ID_PREFIX.length) : '';
  }

  /** 一批 key 对应的条目（按传入顺序，跳过已经不存在的） */
  songsByKeys(keys: string[]): SongItem[] {
    const out: SongItem[] = [];
    for (const key of keys) {
      const song: LocalSongEntry | undefined = this.byKey.get(key);
      if (song !== undefined) {
        out.push(this.toSongItem(song));
      }
    }
    return out;
  }

  /**
   * 一条本地歌的播放条目
   *
   * 播放链路的约定（**主 agent 接线要点**）：
   *   - source = 'local'、songId = <本地 key>（稳定标识，重启后不变）；
   *   - url = 沙箱内音频绝对路径（不是 http），播放侧要在 source === 'local' 时直路处理：
   *     用 fs.openSync(url) 拿 fd 交给 AVPlayer.fdSrc，**不要**走 resolveOnlineUrl，
   *     也不要预取 / 入下载队列 / 问平台要封面或歌词；
   *   - src 留空（它不是 rawfile，交给 SongItemBuilder 会因为 getRawFd('') 白报一条错）；
   *   - quality = 'local'（界面显示「本地」）；
   *   - lyricText 留空：本地歌词按 lrcTextOf() / matchOf() 取（同名 .lrc 优先，其次平台歌词）。
   */
  toSongItem(entry: LocalSongEntry): SongItem {
    const name: string = entry.name.length > 0 ? entry.name : stripExt(entry.file);
    const item = new SongItem();
    item.id = entry.addedAt;
    item.title = name;
    item.singer = entry.singer;
    item.src = '';
    item.url = this.getPlayPath(entry.key);
    item.cover = this.getCoverUri(entry.key);
    item.source = LOCAL_SOURCE;
    item.songId = entry.key;
    item.albumId = '';
    item.albumName = entry.album;
    item.interval = formatInterval(entry.durationMs);
    // 本地歌没有音质协商；界面把 'local' 显示成「本地」
    item.quality = 'local';
    item.playCached = true;
    return item;
  }

  /** 一条本地歌的持久化记录（歌单 / 收藏 / 播放历史用） */
  toRecord(entry: LocalSongEntry): PlayedSongRecord {
    const name: string = entry.name.length > 0 ? entry.name : stripExt(entry.file);
    const record = new PlayedSongRecord();
    record.songId = entry.key;
    record.name = name;
    record.singer = entry.singer;
    record.albumName = entry.album;
    record.albumId = '';
    record.source = LOCAL_SOURCE;
    record.interval = formatInterval(entry.durationMs);
    record.img = this.getCoverUri(entry.key);
    // url 落盘写沙箱绝对路径：历史 / 收藏里点播时播放侧可直接用；文件不在时为空串
    record.url = this.getPlayPath(entry.key);
    record.lyric = this.lrcTextOf(entry.key);
    record.quality = 'local';
    record.playScript = '';
    record.time = entry.addedAt;
    return record;
  }

  // ------------------------------------------------------------ 歌词

  /** 这条本地歌有没有一起导入的 `.lrc` */
  hasLocalLyric(key: string): boolean {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined) {
      return false;
    }
    if (song.lrc.length > 0) {
      try {
        if (fs.accessSync(`${this.dir}/${song.lrc}`)) {
          return true;
        }
      } catch (_e) {
        // accessSync 抛错 = 文件不存在（歌词被用户删了/从没落盘），按"没有歌词"处理
      }
    }
    try {
      return fs.accessSync(`${this.dir}/${key}.lrc`);
    } catch (_e2) {
      return false;
    }
  }

  /**
   * 读同名 `.lrc` 的文本；没有或读不出来返回空串
   *
   * 中文歌词文件有相当一部分是 GBK 编码，而 `fs.readTextSync` 只支持 utf-8，
   * 所以这里读原始字节：先用 UTF-8 解，解出替换字符（U+FFFD）说明编码不对，
   * 再用 GBK 解一遍。
   */
  lrcTextOf(key: string): string {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined || song.lrc.length === 0) {
      return '';
    }
    const bytes: Uint8Array | null = readBytes(`${this.dir}/${song.lrc}`);
    if (bytes === null || bytes.length === 0) {
      return '';
    }
    const utf8: string = decodeText(bytes, 'utf-8');
    if (utf8.indexOf('\uFFFD') < 0) {
      return utf8;
    }
    const gbk: string = decodeText(bytes, 'gbk');
    if (gbk.length > 0 && gbk.indexOf('\uFFFD') < 0) {
      return gbk;
    }
    return utf8;
  }

  /** 匹配到的平台歌曲（没匹配到返回 null） */
  matchOf(key: string): MatchSongInfo | null {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined || song.matchJson.length === 0) {
      return null;
    }
    return infoFromJson(song.matchJson);
  }

  /** 记下匹配结果（自动匹配成功，或用户手动选的那一条） */
  saveMatch(key: string, source: string, infoJson: string): void {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined || infoJson.length === 0) {
      return;
    }
    song.matchSource = source;
    song.matchJson = infoJson;
    song.matchAt = Date.now();
    this.persist();
    this.bumpVersion();
  }

  /** 清掉匹配结果（用户想重新匹配时用） */
  clearMatch(key: string): void {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined) {
      return;
    }
    song.matchJson = '';
    song.matchSource = '';
    // 留着 matchAt：自动匹配不会再自己重试，只有用户手动匹配才会
    this.persist();
    this.bumpVersion();
  }

  /** 自动匹配是不是已经试过了（成功与否都算试过） */
  matchTried(key: string): boolean {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    return song !== undefined && song.matchAt > 0;
  }

  /** 记下「自动匹配试过一次了」，避免每放一次就联网搜一次 */
  markMatchTried(key: string): void {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined || song.matchAt > 0) {
      return;
    }
    song.matchAt = Date.now();
    this.persist();
  }

  /** 标签里的时长（毫秒，0 = 没读到）；匹配时用它排除同名不同版本 */
  durationMsOf(key: string): number {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    return song === undefined ? 0 : song.durationMs;
  }

  /** 「设置 - 播放设置 - 本地音乐自动匹配歌词」开关（默认开） */
  getAutoMatchLyric(): boolean {
    return this.autoMatch;
  }

  /** 持久化自动匹配开关（关掉后仍可手动匹配，见 LyricMatchSheet） */
  setAutoMatchLyric(enabled: boolean): void {
    if (this.autoMatch === enabled) {
      return;
    }
    this.autoMatch = enabled;
    this.persist();
  }

  /**
   * 按需在线匹配一次（播放链路取词的入口）
   *
   * 顺序与 listen 的 PlaySession.loadLocalLyric 一致：
   *   1) 已经匹配过 -> 直接返回记下的那条；
   *   2) 开关关掉 / 自动匹配已经试过（matchAt > 0）-> 返回 null（交给用户手动匹配）；
   *   3) 逐平台搜索：够格就落盘并返回，不够格且平台确实应答过就记下 matchAt（只搜一次）。
   * @returns 匹配到的平台歌曲；null = 没有可用歌词（不是错误）
   */
  async matchLyric(key: string): Promise<MatchSongInfo | null> {
    const existing: MatchSongInfo | null = this.matchOf(key);
    if (existing !== null) {
      return existing;
    }
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined || !this.autoMatch || song.matchAt > 0) {
      return null;
    }
    const name: string = song.name.length > 0 ? song.name : stripExt(song.file);
    const result: AutoMatchResult = await autoMatchLyric(name, song.singer, song.durationMs);
    if (result.match !== null) {
      this.saveMatch(key, result.match.source, infoToJson(result.match.info));
      appendPlayLog(`[本地音乐] lyric matched ${result.match.source}/${result.match.info.songId}`);
      return result.match.info;
    }
    if (result.searched) {
      // 只有平台真的应答过才算「搜过了」：断网时不能记，否则以后有网也不会再匹配
      this.markMatchTried(key);
    }
    return null;
  }

  // ------------------------------------------------------------ 导入

  /**
   * 让用户选音频文件（AudioViewPicker，可多选）并导入
   *
   * 这是官方为「应用要读用户音频」指定的正路：**无需任何权限**
   * （READ_AUDIO / READ_MEDIA 都是受限权限，只批克隆 / 备份 / 同步场景）。
   */
  async importFiles(context: common.UIAbilityContext): Promise<ImportResult> {
    try {
      // ★★★ 2026-11-19（用户：「直接导入音乐文件会提示文件已经不存在了」）：
      //   原来用 `AudioViewPicker`，它给的是**媒体库 URI**（`file://media/…`）——
      //   这类 URI 的授权/持久化语义与文件系统不同，重启后容易失效，而且 `fs.accessSync` 判不了。
      //   ⇒ 改用 `DocumentViewPicker` + 音频后缀过滤：拿到的是**文件 URI**（`file://docs/…`），
      //   与「选文件夹」那条完全同源（`persistPermission` / `openSync` 都按同一套走）。
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FILE;
      options.maxSelectNumber = MAX_PICK;
      try {
        options.fileSuffixFilters = [
          '音频(.mp3, .flac, .m4a, .aac, .wav, .ogg, .opus, .wma, .ape, .dsf)|' +
            '.mp3,.flac,.m4a,.aac,.wav,.ogg,.opus,.wma,.ape,.dsf'
        ];
      } catch (_e) {
        // 个别 ROM 不认这个字段：不设就显示全部文件，importOne 里还有格式嗅探兜底
      }
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: string[] = await documentPicker.select(options);
      // ★ 2026-11-19：不复制文件了 ⇒ 必须把这批文件的授权**持久化**，否则重启后读不到
      return await this.importUris(uris);
    } catch (e) {
      // 用户取消也会走到这里（错误码里带 cancel），不当成失败提示
      hilog.info(DOMAIN, TAG, 'pick files ended: %{public}s', JSON.stringify(e));
      return emptyResult('没有选择文件');
    }
  }

  /**
   * 让用户选一个音乐目录（DocumentViewPicker 的 FOLDER 模式）并导入目录里的文件
   *
   * ★★ 2026-12-02（查官方文档核实）：**手机支持"选文件夹"是 API 26.0.0 起新增的能力**
   *   （`DocumentSelectMode.FOLDER` 在 Phone 上从 API 26 才开始生效；API 23+ 才取消目录
   *    选择数量限制）。这**不是**权限，替代不了 `FILE_ACCESS_PERSIST`：
   *    官方《授权持久化》文档明确写了 persist/activate/revoke 三个接口**都需要**
   *    `ohos.permission.FILE_ACCESS_PERSIST`。
   *   ⇒ 我们的口径保持不变：Picker 拿到**临时授权** → **复制进沙箱** → 零权限、可长期使用。
   *
   * 手机端一次只能选一个目录（`allowsMulFolderSelection` 在 Phone 上无效）。
   * 老系统（< API 26）上 FOLDER 模式可能不生效 ⇒ 明确提示改用「选择音乐文件」多选。
   */
  async importFolder(context: common.UIAbilityContext): Promise<ImportResult> {
    let results: string[] = [];
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      // 尽量多授权，便于枚举目录内文件
      try {
        options.maxSelectNumber = 1;
      } catch (_e) {
        // 个别 ROM 的 picker 不接受这个字段：设不上就算了，选目录本身不依赖它
      }
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      results = await documentPicker.select(options);
    } catch (e) {
      hilog.info(DOMAIN, TAG, 'pick folder ended: %{public}s', JSON.stringify(e));
      // ★ 2026-12-02：手机上"选文件夹"要 API 26+；老系统可能直接不支持 ⇒ 给出可执行的替代方案
      appendPlayLog('[本地音乐] pick folder failed: ' + JSON.stringify(e).substring(0, 120));
      return emptyResult('无法打开文件选择，请改用「导入音乐」');
    }
    if (results.length === 0) {
      return emptyResult('没有选择文件夹');
    }
    const folderUri: string = results[0];
    hilog.info(DOMAIN, TAG, 'picked folder uri=%{public}s', folderUri.substring(0, 160));
    // ★ 2026-11-19（用户：API26 支持授权整个目录）：**授权这一个目录就够了** ——
    //   目录内所有文件（含以后新增的）都覆盖，不用逐个文件授权。
    let uris: string[] = listFolderFiles(folderUri);
    // 仍为空：再尝试把 URI 编码形式解码后枚举
    if (uris.length === 0) {
      try {
        const decoded: string = decodeURIComponent(folderUri);
        if (decoded !== folderUri) {
          uris = listFolderFiles(decoded);
        }
      } catch (_e) {
        // ★ 2026-11-15（§7.6）：pick 返回 0 条时的兜底路径，失败必须留痕 ——
        //   否则用户看到的就是"选了文件夹导进来 0 首"，日志里一句解释都没有
        appendPlayLog(`[本地音乐] folder fallback failed ${folderUri}: ` +
          JSON.stringify(_e).substring(0, 100));
      }
    }
    if (uris.length === 0) {
      return emptyResult('无法读取该文件夹，请改用「导入音乐」选文件');
    }
    // ★ 2026-12-03（用户："文件夹时用复制" + "必须放 Download 目录"）：
    //   文件夹导入 ⇒ 复制到**官方给应用的 Download 专属目录**（持久化权限、重启可读）。
    //   拿不到目录就直接报错，**不回落沙箱**（用户明确要求）。
    const dir: string = await this.ensureDownloadDir(context);
    if (dir.length === 0) {
      return emptyResult('无法获取下载目录，导入失败');
    }
    return await this.importUris(uris, true);
  }

  /**
   * 导入一批 Picker 选中的音频文件
   *
   * 逐个串行处理（拷贝是同步的，中间要让出事件循环，否则大库导入会把界面卡住），
   * 每个文件的进度写进 LocalMusicImportState.progress，界面据此显示「正在导入 x/y」。
   */
  /**
   * 导入一批 Picker 选中的音频文件
   * @param uris Picker 返回的 URI/路径
   * @param copyInto true = **复制进沙箱**（文件夹导入用：一次导入长期有效）；
   *                 false = **不复制**，只记原文件 URI（单文件导入用：临时授权，重启后需重选）
   */
  async importUris(uris: string[], copyInto?: boolean): Promise<ImportResult> {
    const result: ImportResult = emptyResult('');
    if (!this.ready || uris.length === 0) {
      return result;
    }
    // 先摘掉「不是歌曲」的文件（.lrc / 封面图 / 说明文本…）：选文件夹时目录里全是这些，
    // 把它们算进「格式不支持」或者让进度条念一遍它们的名字都只会让人困惑
    const candidates: string[] = [];
    for (const uri of uris) {
      if (!isIgnorableFile(fileNameOf(uri))) {
        candidates.push(uri);
      }
    }
    this.cancelled = false;
    const state: LocalMusicImportState = localMusicImportState();
    const total: number = candidates.length;
    state.importing = true;
    try {
      for (let i = 0; i < total; i++) {
        if (this.cancelled) {
          hilog.info(DOMAIN, TAG, 'import cancelled at %{public}d/%{public}d', i, total);
          break;
        }
        const uri: string = candidates[i];
        const label: string = fileNameOf(uri);
        state.progress = `${i + 1}/${total} ${label}`;
        const outcome: string = await this.importOne(uri, label, copyInto === true);
        if (outcome === 'added') {
          result.added++;
        } else if (outcome === 'skipped') {
          result.skipped++;
        } else if (outcome === 'unsupported') {
          result.unsupported++;
        } else {
          result.failed++;
        }
      }
    } finally {
      state.progress = '';
      state.importing = false;
    }
    if (result.added > 0) {
      this.persist();
      this.bumpVersion();
    }
    appendPlayLog(`[本地音乐] import add=${result.added} skip=${result.skipped} ` +
      `bad=${result.unsupported} fail=${result.failed}`);
    return result;
  }

  /** 用户取消导入（当前这个文件会做完，从下一个开始停） */
  cancelImport(): void {
    this.cancelled = true;
  }

  isImporting(): boolean {
    return localMusicImportState().importing;
  }

  /** @returns added / skipped / unsupported / failed */
  /**
   * 把 Picker 选中的音频**复制进沙箱**（文件夹导入用）。
   * @param uri 源 URI/路径
   * @param key 目标文件名前缀（歌曲 key）
   * @param ext 扩展名（含点；空则用 .mp3）
   * @returns 沙箱内的文件名（`<key><ext>`）；复制失败返回空串
   */
  private copyIntoLibrary(uri: string, key: string, ext: string): string {
    const name: string = key + (ext.length > 0 ? ext : '.mp3');
    const dir: string = this.downloadDirCache;
    if (dir.length === 0) {
      appendPlayLog('[本地音乐] copy skipped: no download dir');
      return '';
    }
    const target: string = `${dir}/${name}`;
    let src: fs.File | null = null;
    try {
      src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      fs.copyFileSync(src.fd, target);
      if (fs.accessSync(target)) {
        appendPlayLog('[本地音乐] copied to Download ' + name);
        return target;
      }
      appendPlayLog('[本地音乐] copy verify failed ' + name);
      return '';
    } catch (e) {
      appendPlayLog('[本地音乐] copy failed ' + (e as Error).message.substring(0, 80));
      return '';
    } finally {
      closeQuietly(src);
    }
  }

  /**
   * 取**应用在公共 Download 目录下的专属文件夹**（官方机制，URI 自带持久化权限）。
   *
   * ★★★ 2026-12-03（用户："必须放 Download 目录，官方会自动在 Download 目录下创建这个应用的专属文件夹"）：
   *   官方 FAQ 原文：**"使用 DOWNLOAD 模式保存的文件，其 URI 已具备持久化权限，应用可以通过系统
   *   预定义的用户文件目录直接使用 @ohos.file.fs 的能力进行访问。注意该方式应用只能访问到
   *   Download 目录下自己包名下的文件或文件夹。"**
   *   ⇒ `DocumentSaveOptions.pickerMode = DocumentPickerMode.DOWNLOAD` + `save()`，
   *     返回的就是 `Download/<包名>/` 专属目录（官方"设置铃声"示例同样把返回值当目录拼接），
   *     之后 `copyFileSync` 进去即可；重启照样能读写，**不需要任何权限声明**。
   * @returns 专属目录真实路径；拿不到返回空串（调用方报错，**不回落沙箱**）
   */
  private async ensureDownloadDir(context: common.UIAbilityContext): Promise<string> {
    if (this.downloadDirCache.length > 0) {
      return this.downloadDirCache;
    }
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const pickerInst: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: string[] = await pickerInst.save(options);
      if (uris.length === 0) {
        appendPlayLog('[本地音乐] download dir: save returned 0 uri');
        return '';
      }
      const fu: fileUri.FileUri = new fileUri.FileUri(uris[0]);
      const path: string = fu.path;
      if (path.length === 0) {
        appendPlayLog('[本地音乐] download dir: empty path ' + uris[0].substring(0, 80));
        return '';
      }
      this.downloadDirCache = path;
      appendPlayLog('[本地音乐] download dir=' + path);
      return path;
    } catch (e) {
      appendPlayLog('[本地音乐] download dir failed: ' + JSON.stringify(e).substring(0, 120));
      return '';
    }
  }

  /**
   * 导入单个音频。
   * @param uri Picker 给的 URI/路径
   * @param label 文件名（日志/标题用）
   * @param copyInto true = 复制进沙箱（文件夹导入）；false = 只记 URI（单文件导入）
   */
  private async importOne(uri: string, label: string, copyInto: boolean): Promise<string> {
    let ext: string = extOf(label);
    const supportedByExt: boolean = isSupportedAudioFile(label);
    if (!supportedByExt && !isUnsupportedAudioFile(label)) {
      // 既不是能放的、也不是"明知放不了的音频" ⇒ 歌词/封面/说明文本之类，静默跳过
      hilog.info(DOMAIN, TAG, 'skip non-audio file: %{public}s', label);
      return 'unsupported';
    }
    let src: fs.File | null = null;
    try {
      src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const stat: fs.Stat = fs.statSync(src.fd);
      const size: number = stat.size;
      if (size <= 0) {
        return 'failed';
      }
      // ★ 2026-11-05（甲方：按文件夹导入后整屏 `mw3439cah` 这类垃圾条目）：
      //   ① 太小的多半是占位/缓存碎片；
      //   ② 扩展名是音频、文件头却不是 ⇒ 缓存占位或加密文件，播不了。
      if (size < MIN_AUDIO_BYTES) {
        appendPlayLog(`[本地音乐] skip small ${size}B ${label}`);
        return 'unsupported';
      }
      // ★ 2026-11-15（合并 PR #13，用户：`D:\Downloads\江南.flac` 导不进来）：
      //   下载 bug 时期的文件名按**请求音质**起（要 flac 就叫 .flac），内容却是回退链实际给的
      //   128k MP3 ⇒ 扩展名和文件头对不上。文件本体能播，不该一棍子打死报「格式不支持」——
      //   按文件头嗅探真实格式，能认出来就**修正扩展名**导进来；认不出（加密缓存/占位碎片）才拒。
      //   ⚠️ `.ape/.wma/.dsf` 这类"明知放不了"的后缀以前在第一句就被拦掉了、嗅探永远走不到；
      //      现在也走嗅探：内容是 MP3/FLAC 的（改名后的下载产物）救回来，真的还是 ape 才拒。
      if (!supportedByExt) {
        const sniffed: string = sniffAudioContainerExt(uri);
        if (sniffed.length === 0) {
          appendPlayLog(`[本地音乐] skip unsupported ${ext} ${label}`);
          return 'unsupported';
        }
        appendPlayLog(`[本地音乐] fix ext ${ext} -> ${sniffed} ${label}`);
        ext = sniffed;
      } else if (!probeLooksLikeAudio(uri, ext)) {
        const sniffed: string = sniffAudioContainerExt(uri);
        if (sniffed.length === 0) {
          appendPlayLog(`[本地音乐] skip bad header ${ext} ${label}`);
          return 'unsupported';
        }
        appendPlayLog(`[本地音乐] fix ext ${ext} -> ${sniffed} ${label}`);
        ext = sniffed;
      }
      const fingerprint: string = `${size}_${label.toLowerCase()}`;
      if (this.byFingerprint.has(fingerprint)) {
        // 已导入过：
        // · 单文件模式（不复制）⇒ 把 srcPath 刷新成这次的 URI（= 重新授权，不产生第二份）；
        // · 文件夹模式（复制）⇒ 若已有沙箱副本就什么都不用做；只有老数据（srcPath 指向原文件、
        //   `file` 为空）才补一次复制，把它升级成"长期有效"。
        let refreshed: boolean = false;
        for (let i: number = 0; i < this.songs.length; i++) {
          const old: LocalSongEntry = this.songs[i];
          if (old.fingerprint !== fingerprint) {
            continue;
          }
          if (copyInto) {
            if (old.file.length === 0) {
              const upgraded: string = this.copyIntoLibrary(uri, old.key, ext);
              if (upgraded.length > 0) {
                old.file = '';
                old.srcPath = upgraded;
                refreshed = true;
                appendPlayLog('[本地音乐] upgraded to copy ' + label);
              }
            }
          } else if (old.srcPath !== uri) {
            old.srcPath = uri;
            old.file = '';
            refreshed = true;
            appendPlayLog('[本地音乐] re-auth existing ' + label);
          }
          break;
        }
        if (refreshed) {
          this.persist();
        }
        return 'skipped';
      }
      const key: string = this.nextKey();
      // ★★★ 2026-12-03（用户定稿）："文件夹时用复制，单文件时用授权"
      //   · 文件夹导入 ⇒ **复制进沙箱**（一次导入长期有效，重启不掉）；
      //   · 单文件导入 ⇒ **不复制**，只记 Picker 的 URI，靠临时授权播（重启后需重选一次）。
      //   封面两种情况都抽成 `covers/<key>.jpg`（几十 KB，列表/背景都要用）。
      // `copyIntoLibrary()` 返回的是**复制后的绝对路径**（Download/RzdMusic 或沙箱副本）
      let copiedPath: string = '';
      let srcPath: string = uri;
      if (copyInto) {
        copiedPath = this.copyIntoLibrary(uri, key, ext);
        if (copiedPath.length > 0) {
          srcPath = copiedPath;
        }
      }
      closeQuietly(src);
      src = null;

      // 读标签要用**另一个**句柄：官方文档明确说同一个 fd 同时给播放器和提取器
      // 会「存在竞争关系，将导致音视频元数据获取异常」
      const meta: LocalMeta = await this.readMetadata(srcPath, size, key);
      // ★ 2026-11-05：文件头蒙对了、但解析不出时长的**小文件**同样视为无效
      //   （典型：把别的格式的前几 KB 拼过来的缓存碎片）。大文件保留，避免误伤。
      if (meta.durationMs <= 0 && size < INVALID_AUDIO_MAX_BYTES) {
        appendPlayLog(`[本地音乐] skip no-duration ${size}B ${label}`);
        try {
          if (meta.coverFile.length > 0) {
            fs.unlinkSync(`${this.coverDir}/${meta.coverFile}`);
          }
        } catch (_e) {
          // 封面可能没生成：忽略
        }
        return 'unsupported';
      }
      // 同目录下的同名 .lrc 一并拷进来：这是**精确匹配**的歌词，播放时优先用它。
      // 「选文件夹」这条路一定拿得到；「选文件」那条路只授权了选中的文件，
      // 兄弟文件多半读不到 —— 读不到就算了，之后还有在线匹配兜底。
      let lrc: string = this.copySiblingLrc(uri, key);
      // ID3 内嵌歌词可能已在 readMetadata 里写成 key.lrc
      if (lrc.length === 0) {
        try {
          if (fs.accessSync(`${this.dir}/${key}.lrc`)) {
            lrc = `${key}.lrc`;
          }
        } catch (_e) {
          // 同 L486：不存在就是没有 ID3 内嵌歌词
        }
      }
      const entry: LocalSongEntry = {
        key: key,
        // 文件夹导入：副本是**绝对路径**（Download 或沙箱），由 srcPath 承载，`file` 留空；
        // 单文件导入：`file` 同样留空（只记 srcPath = 原文件 URI）
        file: '',
        srcPath: srcPath,
        cover: meta.coverFile,
        lrc: lrc,
        matchJson: '',
        matchSource: '',
        matchAt: 0,
        name: meta.name.length > 0 ? meta.name : titleFromFileName(label),
        singer: meta.singer.length > 0 ? meta.singer : singerFromFileName(label),
        album: meta.album,
        durationMs: meta.durationMs,
        sizeBytes: size,
        addedAt: Date.now(),
        fingerprint: fingerprint
      };
      this.songs.push(entry);
      this.byKey.set(key, entry);
      this.byFingerprint.add(fingerprint);
      return 'added';
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'import failed (%{public}s): %{public}s', label, JSON.stringify(e));
      appendError(`[本地音乐] import failed ${label}`);
      return 'failed';
    } finally {
      closeQuietly(src);
    }
  }

  /**
   * 把同名 `.lrc` 一起拷进来（没有就返回空串）
   *
   * 只在音频文件旁边找一个同名歌词：`song.mp3` → `song.lrc` / `song.LRC`。
   * 读不到是常态（用户是用「选文件」进来的，只授权了那一个文件），所以这里不报错。
   */
  private copySiblingLrc(audioUri: string, key: string): string {
    const bases: string[] = siblingLrcBases(audioUri);
    for (const base of bases) {
      let src: fs.File | null = null;
      try {
        src = fs.openSync(base, fs.OpenMode.READ_ONLY);
        const file: string = `${key}.lrc`;
        fs.copyFileSync(src.fd, `${this.dir}/${file}`);
        return file;
      } catch (e) {
        // 没有同名词就试下一个写法
      } finally {
        closeQuietly(src);
      }
    }
    return '';
  }

  /** 读元数据与内嵌封面；失败不抛错，退回文件名（标签不是必需的） */
  private async readMetadata(path: string, size: number, key: string): Promise<LocalMeta> {
    const out: LocalMeta = { name: '', singer: '', album: '', durationMs: 0, coverFile: '' };
    let file: fs.File | null = null;
    let extractor: media.AVMetadataExtractor | null = null;
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      extractor = await media.createAVMetadataExtractor();
      const source: media.AVFileDescriptor = { fd: file.fd, offset: 0, length: size };
      extractor.fdSrc = source;
      const meta: media.AVMetadata = await extractor.fetchMetadata();
      // ★ 2026-11-15（合并 PR #10）：系统解出的可能是乱码（GBK 标签被逐字节当 Latin-1 读，
      //   或者解码失败吐了一串 U+FFFD）。这里**置空**，让下面的 ID3 解析 / 文件名兜底接管
      //   —— 乱码比"没名字"更糟：它会被当成正常歌名写进索引，之后再也纠正不过来。
      out.name = looksGarbled(asText(meta.title)) ? '' : asText(meta.title);
      out.singer = looksGarbled(asText(meta.artist)) ? '' : asText(meta.artist);
      out.album = looksGarbled(asText(meta.album)) ? '' : asText(meta.album);
      out.durationMs = asNumber(meta.duration);
      out.coverFile = await this.saveCover(extractor, key);
    } catch (e) {
      hilog.info(DOMAIN, TAG, 'read metadata failed: %{public}s', JSON.stringify(e));
    } finally {
      if (extractor !== null) {
        try {
          await extractor.release();
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'release extractor failed: %{public}s', JSON.stringify(e));
        }
      }
      closeQuietly(file);
    }
        // ID3 补全（mp3 等 AVMetadata 常漏封面/歌词）
    try {
      const id3: Id3ParseResult = parseId3FromFile(path, size);
      if (out.name.length === 0 && id3.title.length > 0) {
        out.name = id3.title;
      }
      if (out.singer.length === 0 && id3.artist.length > 0) {
        out.singer = id3.artist;
      }
      if (out.album.length === 0 && id3.album.length > 0) {
        out.album = id3.album;
      }
      if (out.coverFile.length === 0 && id3.coverJpeg !== null && id3.coverJpeg.byteLength > 64) {
        const saved: string = this.writeCoverBytes(key, id3.coverJpeg);
        if (saved.length > 0) {
          out.coverFile = saved;
        }
      }
      if (id3.lyrics.length > 20) {
        this.writeSidecarLrc(key, id3.lyrics);
      }
    } catch (e) {
      hilog.info(DOMAIN, TAG, 'id3 parse skip: %{public}s', JSON.stringify(e));
    }
    return out;
  }


  /** 把内存中的 JPEG 字节写入 covers/<key>.jpg */
  private writeCoverBytes(key: string, data: ArrayBuffer): string {
    try {
      const file: string = `${key}.jpg`;
      const handle: fs.File = fs.openSync(`${this.coverDir}/${file}`,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, data);
      } finally {
        fs.closeSync(handle);
      }
      return file;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'writeCoverBytes failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  /** 内嵌/匹配到的歌词写入同名 .lrc */
  private writeSidecarLrc(key: string, text: string): string {
    if (text.length < 4) {
      return '';
    }
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    try {
      const file: string = `${key}.lrc`;
      const handle: fs.File = fs.openSync(`${this.dir}/${file}`,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        const enc: util.TextEncoder = new util.TextEncoder();
        const encoded: Uint8Array = new util.TextEncoder().encodeInto(text);
        fs.writeSync(handle.fd, encoded.buffer);
      } finally {
        fs.closeSync(handle);
      }
      if (song !== undefined) {
        song.lrc = file;
      }
      return file;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'writeSidecarLrc failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  /**
   * 一键匹配：按 QQ→网易→酷狗→酷我→咪咕 搜索，写入匹配信息、封面、歌词。
   * 匹配成功后评论面板可通过 matchJson 拉取对应平台评论。
   */

  /** 根据匹配结果补封面与平台歌词（手动/一键匹配后调用） */
  async applyMatchMedia(key: string, info: MatchSongInfo): Promise<void> {
    const song: LocalSongEntry | undefined = this.byKey.get(key);
    if (song === undefined) {
      return;
    }
    if (song.cover.length === 0 && info.img.length > 8) {
      const buf: ArrayBuffer | null = await downloadBytes(info.img);
      if (buf !== null) {
        const saved: string = this.writeCoverBytes(key, buf);
        if (saved.length > 0) {
          song.cover = saved;
        }
      }
    }
    if (song.lrc.length === 0) {
      try {
        const full: LyricFullResult = await lxGetLyricFull(info.source, info.songId, info.name, info.singer);
        if (full.main.length > 20) {
          this.writeSidecarLrc(key, full.main);
        }
      } catch (_e) {
        // ★ 2026-11-15（§7.6）：本地歌"没有歌词"要能分清是**接口失败**还是**没匹配到**
        appendPlayLog(`[本地音乐] lyric fetch failed ${info.name}: ` +
          JSON.stringify(_e).substring(0, 100));
      }
    }
    this.persist();
    this.bumpVersion();
  }

  async matchAllOnline(onProgress: ((done: number, total: number, name: string) => void) | null): Promise<MatchAllResult> {
    const result: MatchAllResult = { ok: 0, fail: 0, total: 0 };
    const songs: LocalSongEntry[] = this.songs.slice();
    result.total = songs.length;
    for (let i: number = 0; i < songs.length; i++) {
      const song: LocalSongEntry = songs[i];
      const name: string = song.name.length > 0 ? song.name : titleFromFileName(song.file);
      if (onProgress !== null) {
        onProgress(i + 1, songs.length, name);
      }
      try {
        const ar: AutoMatchResult = await autoMatchLyric(name, song.singer, song.durationMs);
        if (ar.match === null) {
          result.fail++;
          continue;
        }
        this.saveMatch(song.key, ar.match.info.source, infoToJson(ar.match.info));
        // 无封面则下载匹配封面
        if (song.cover.length === 0 && ar.match.info.img.length > 8) {
          const buf: ArrayBuffer | null = await downloadBytes(ar.match.info.img);
          if (buf !== null) {
            const saved: string = this.writeCoverBytes(song.key, buf);
            if (saved.length > 0) {
              song.cover = saved;
              this.persist();
            }
          }
        }
        // 无本地歌词则拉平台歌词
        if (song.lrc.length === 0) {
          try {
            const full: LyricFullResult = await lxGetLyricFull(
              ar.match.info.source, ar.match.info.songId, ar.match.info.name, ar.match.info.singer);
            if (full.main.length > 20) {
              this.writeSidecarLrc(song.key, full.main);
              this.persist();
            }
          } catch (_e) {
            // 批量补歌词：单首失败不该中断整批，但失败率是"为什么还有歌没词"的唯一线索
            appendPlayLog(`[本地音乐] lyric backfill failed ${song.name}: ` +
              JSON.stringify(_e).substring(0, 100));
          }
        }
        result.ok++;
      } catch (e) {
        result.fail++;
        hilog.warn(DOMAIN, TAG, 'matchAll one failed: %{public}s', JSON.stringify(e));
      }
    }
    this.bumpVersion();
    return result;
  }

  /** 内嵌封面 -> JPEG 落盘到 covers/；没有封面返回空串 */
  private async saveCover(extractor: media.AVMetadataExtractor, key: string): Promise<string> {
    let pixelMap: image.PixelMap | null = null;
    let packer: image.ImagePacker | null = null;
    try {
      pixelMap = await extractor.fetchAlbumCover();
      packer = image.createImagePacker();
      const option: image.PackingOption = { format: 'image/jpeg', quality: COVER_QUALITY };
      const buffer: ArrayBuffer = await packer.packToData(pixelMap, option);
      const file: string = `${key}.jpg`;
      const handle: fs.File = fs.openSync(`${this.coverDir}/${file}`,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, buffer);
      } finally {
        fs.closeSync(handle);
      }
      return file;
    } catch (e) {
      // 大多数没有内嵌封面的文件会走到这里
      return '';
    } finally {
      if (packer !== null) {
        try {
          await packer.release();
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'release packer failed: %{public}s', JSON.stringify(e));
        }
      }
      if (pixelMap !== null) {
        try {
          await pixelMap.release();
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'release pixelmap failed: %{public}s', JSON.stringify(e));
        }
      }
    }
  }

  private nextKey(): string {
    this.seq = (this.seq + 1) % 1296;
    return `${Date.now().toString(36)}${this.seq.toString(36)}`;
  }

  // ------------------------------------------------------------ 删除

  /**
   * 删掉一批本地歌（只删沙箱里的副本，用户原文件不动）
   *
   * 同时做三件清理，避免留下点一下就报错的幽灵条目：
   *   - 歌单 / 收藏侧表里的引用（本文件）；
   *   - MusicStoreService 里的收藏行与各歌单里的本地行；
   *   - 播放队列（getSongItems 已经不在里面了，队列由调用方按 key 摘，见 view 的 removeLocalSongs）。
   * @returns 真正删掉的条数
   */
  removeKeys(keys: string[]): number {
    if (keys.length === 0) {
      return 0;
    }
    const remains: LocalSongEntry[] = [];
    let removed: number = 0;
    for (const song of this.songs) {
      if (keys.includes(song.key)) {
        unlinkQuietly(`${this.dir}/${song.file}`);
        if (song.cover.length > 0) {
          unlinkQuietly(`${this.coverDir}/${song.cover}`);
        }
        if (song.lrc.length > 0) {
          unlinkQuietly(`${this.dir}/${song.lrc}`);
        }
        this.byKey.delete(song.key);
        this.byFingerprint.delete(song.fingerprint);
        removed++;
        continue;
      }
      remains.push(song);
    }
    if (removed === 0) {
      return 0;
    }
    this.songs = remains;
    for (const listId of Array.from(this.lists.keys())) {
      const kept: string[] = this.listKeys(listId).filter((key: string) => !keys.includes(key));
      if (kept.length === 0) {
        this.lists.delete(listId);
      } else {
        this.lists.set(listId, kept);
      }
    }
    this.dropStoreRows(keys);
    this.persist();
    this.bumpVersion();
    appendPlayLog(`[本地音乐] delete ${removed}`);
    return removed;
  }

  /** 清空全部（歌单侧表与 store 里的本地行一起清） */
  clear(): void {
    const keys: string[] = [];
    for (const song of this.songs) {
      keys.push(song.key);
    }
    this.removeKeys(keys);
  }

  /** 把本地行从收藏与所有歌单里摘掉（MusicStoreService 那份数据） */
  private dropStoreRows(keys: string[]): void {
    if (keys.length === 0) {
      return;
    }
    try {
      const store: MusicStoreService = MusicStoreService.getInstance();
      for (const key of keys) {
        store.removeFavorite(LOCAL_SOURCE, key);
      }
      const playlists: Record<string, string[]> = this.snapshot();
      for (const playlistId of Object.keys(playlists)) {
        // 侧表里记过这个歌单，就把这几首本地歌从 store 的歌单里摘掉
        for (const key of keys) {
          store.removeSongFromPlaylist(playlistId, LOCAL_SOURCE, key);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'drop store rows failed: %{public}s', JSON.stringify(e));
    }
  }

  // ------------------------------------------------------------ 歌单 / 收藏侧表

  /** 某个歌单里的本地歌 key（按加入顺序，最新的在最前） */
  listKeys(listId: string): string[] {
    const keys: string[] | undefined = this.lists.get(listId);
    return keys === undefined ? [] : keys;
  }

  listCount(listId: string): number {
    return this.listKeys(listId).length;
  }

  /** 某个歌单里的本地歌条目（给歌单页合并用：本地歌排在前面） */
  listSongItems(listId: string): SongItem[] {
    return this.songsByKeys(this.listKeys(listId));
  }

  /** 写入某个歌单的本地歌 key（顺序即展示顺序） */
  setListKeys(listId: string, keys: string[]): void {
    const current: string[] = this.listKeys(listId);
    if (current.length === keys.length && current.every((key: string, i: number) => key === keys[i])) {
      return;
    }
    if (keys.length === 0) {
      this.lists.delete(listId);
    } else {
      this.lists.set(listId, keys.slice());
    }
    this.persist();
    this.bumpVersion();
  }

  /** 往歌单里加（新的排最前，与在线歌曲「新加的排最前」一致）；返回真正加进去的数量 */
  addToList(listId: string, keys: string[]): number {
    const fresh: string[] = [];
    const current: string[] = this.listKeys(listId);
    for (const key of keys) {
      if (current.includes(key) || fresh.includes(key)) {
        continue;
      }
      fresh.push(key);
    }
    if (fresh.length === 0) {
      return 0;
    }
    this.setListKeys(listId, fresh.concat(current));
    return fresh.length;
  }

  /** @returns 真正被摘掉的条数 */
  removeFromList(listId: string, keys: string[]): number {
    if (keys.length === 0) {
      return 0;
    }
    const current: string[] = this.listKeys(listId);
    const kept: string[] = current.filter((key: string) => !keys.includes(key));
    if (kept.length === current.length) {
      return 0;
    }
    this.setListKeys(listId, kept);
    return current.length - kept.length;
  }

  /** 歌单被删掉了：侧表一起清 */
  dropLists(listIds: string[]): void {
    let changed: boolean = false;
    for (const listId of listIds) {
      if (this.lists.has(listId)) {
        this.lists.delete(listId);
        changed = true;
      }
    }
    if (changed) {
      this.persist();
      this.bumpVersion();
    }
  }

  /**
   * 把本地歌加进某个歌单：侧表 + MusicStoreService 的行一起写
   *
   * 两处都写的原因见文件头第 4 条：store 那份让歌单页立刻能显示，
   * 侧表那份记住「这些行是本地歌」，同步覆盖歌单后能重新合并回来。
   * @returns 侧表里真正新增的数量
   */
  addKeysToPlaylist(playlistId: string, keys: string[]): number {
    const fresh: number = this.addToList(playlistId, keys);
    const store: MusicStoreService = MusicStoreService.getInstance();
    for (const key of keys) {
      const entry: LocalSongEntry | undefined = this.byKey.get(key);
      if (entry !== undefined) {
        store.addSongToPlaylist(playlistId, this.toRecord(entry));
      }
    }
    return fresh;
  }

  /** 从某个歌单里摘掉本地歌：侧表 + store 一起删 */
  removeKeysFromPlaylist(playlistId: string, keys: string[]): number {
    const removed: number = this.removeFromList(playlistId, keys);
    const store: MusicStoreService = MusicStoreService.getInstance();
    for (const key of keys) {
      store.removeSongFromPlaylist(playlistId, LOCAL_SOURCE, key);
    }
    return removed;
  }

  /** 收藏一批本地歌：侧表（'love'）+ store 的收藏列表一起写 */
  addKeysToFavorites(keys: string[]): number {
    const fresh: number = this.addToList(LOVE_LIST_ID, keys);
    const store: MusicStoreService = MusicStoreService.getInstance();
    for (const key of keys) {
      const entry: LocalSongEntry | undefined = this.byKey.get(key);
      if (entry !== undefined) {
        store.addFavorite(this.toRecord(entry));
      }
    }
    return fresh;
  }

  /** 取消收藏一批本地歌 */
  removeKeysFromFavorites(keys: string[]): number {
    const removed: number = this.removeFromList(LOVE_LIST_ID, keys);
    const store: MusicStoreService = MusicStoreService.getInstance();
    for (const key of keys) {
      store.removeFavorite(LOCAL_SOURCE, key);
    }
    return removed;
  }

  /** 这条本地歌在不在收藏里（侧表为准，兜底问一下 store） */
  isFavorite(key: string): boolean {
    if (this.listKeys(LOVE_LIST_ID).includes(key)) {
      return true;
    }
    return MusicStoreService.getInstance().isFavorite(LOCAL_SOURCE, key);
  }

  /** 收藏的本地歌条目 */
  favoriteSongItems(): SongItem[] {
    return this.songsByKeys(this.listKeys(LOVE_LIST_ID));
  }

  // ------------------------------------------------------------ 落盘

  private load(): void {
    this.songs = [];
    this.lists = new Map<string, string[]>();
    this.byKey.clear();
    this.byFingerprint.clear();
    this.autoMatch = true;
    const text: string | null = this.readText(`${this.dir}/${INDEX_FILE}`);
    if (text !== null) {
      try {
        const raw: LocalIndex = JSON.parse(text) as LocalIndex;
        this.songs = normalizeSongs(raw.songs);
        this.lists = normalizeLists(raw.lists);
        if (typeof raw.autoMatchLyric === 'boolean') {
          this.autoMatch = raw.autoMatchLyric;
        }
        // ★ 2026-11-19：读回已持久化授权的 URI（旧索引没有这个字段 ⇒ 空数组）
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'parse index failed: %{public}s', JSON.stringify(e));
      }
    }
    for (const song of this.songs) {
      this.byKey.set(song.key, song);
      this.byFingerprint.add(song.fingerprint);
    }
    // ★ 2026-10-20：先"认领"目录里没登记过的音频（下载默认落在这里），再清垃圾，
    //   否则刚下载完的文件会被 sweep 当垃圾删掉。
    this.scanDir();
    this.sweepOrphans();
  }

  /**
   * 清掉索引里"根本不是音频"的条目（**只清可疑项**：`durationMs <= 0` 的那些）。
   *
   * ★ 2026-11-05（甲方截图：按文件夹导入后整屏 `mw3439cah`）：
   *   这些条目是旧版本只按扩展名放行时进来的 —— 文件头不对、时长也解析不出，播不响。
   *   现在进本地音乐页扫一遍时顺手清掉：只当成"垃圾"处理 `durationMs <= 0` 的条目，
   *   正常解析出时长的条目**一个都不碰**，避免误删。
   *
   * @returns 清掉的条目数
   */
  pruneInvalidEntries(): number {
    if (!this.ready || this.dir.length === 0 || this.songs.length === 0) {
      return 0;
    }
    const keep: LocalSongEntry[] = [];
    let removed: number = 0;
    for (let i: number = 0; i < this.songs.length; i++) {
      const song: LocalSongEntry = this.songs[i];
      if (song.durationMs > 0) {
        keep.push(song);
        continue;
      }
      const path: string = `${this.dir}/${song.file}`;
      let ok: boolean = false;
      try {
        const st: fs.Stat = fs.statSync(path);
        ok = st.size >= MIN_AUDIO_BYTES && probeLooksLikeAudio(path, extOf(song.file));
      } catch (_e) {
        ok = false;
      }
      if (ok) {
        keep.push(song);
        continue;
      }
      try {
        fs.unlinkSync(path);
      } catch (_e) {
        // 删不掉的坏文件就留在盘上（下面还会查 keep 列表），不阻断其余条目
      }
      if (song.lrc.length > 0) {
        try {
          fs.unlinkSync(`${this.dir}/${song.lrc}`);
        } catch (_e) {
          // 歌词可能本来就不存在（用户手删过）
        }
      }
      this.byKey.delete(song.key);
      this.byFingerprint.delete(song.fingerprint);
      removed++;
    }
    if (removed > 0) {
      this.songs = keep;
      this.persist();
      this.bumpVersion();
      appendPlayLog(`[本地音乐] sweep removed=${removed}`);
    }
    return removed;
  }

  /**
   * 扫一遍私有目录，把**没有索引的音频文件**补登记（用户 2026-10-20：
   * 「默认下载时保存到应用私有目录，然后直接扫一下私有目录列出来」）。
   *
   * 下载服务现在默认把文件写进 `<filesDir>/local_music/`（本模块的索引目录），
   * 所以下载完不需要任何"下载列表"数据 —— 进本页扫一遍就出现在「歌曲」里。
   * 元信息只从**文件名**猜（`歌手 - 歌名` / `歌名 - 歌手`），封面/时长等下次播放时再补。
   *
   * @returns 新登记的文件数
   */
  scanDir(): number {
    if (!this.ready || this.dir.length === 0) {
      return 0;
    }
    // ★ 2026-11-05：进页面先清一遍**历史垃圾条目**（以前按扩展名放行时进来的
    //   `mw…` 这类无时长、文件头也不对的占位文件）——否则用户得一条条手删。
    this.pruneInvalidEntries();
    let added: number = 0;
    try {
      const known: Set<string> = new Set<string>();
      for (const song of this.songs) {
        known.add(song.file);
      }
      const names: string[] = fs.listFileSync(this.dir);
      for (const name of names) {
        if (name === INDEX_FILE || name === COVER_DIR || known.has(name)) {
          continue;
        }
        const ext: string = extOf(name);
        if (ext.length === 0 || UNSUPPORTED_AUDIO_EXTS.includes(ext)) {
          continue;   // 不是音频（或明确不支持的格式）⇒ 交给 sweepOrphans 清掉
        }
        let size: number = 0;
        try {
          size = fs.statSync(`${this.dir}/${name}`).size;
        } catch (_e) {
          continue;
        }
        const key: string = this.nextKey();
        const entry: LocalSongEntry = {
          key: key,
          file: name,
          // 历史扫描（沙箱里已有的文件）⇒ 没有原路径，靠 `file` 走
          srcPath: '',
          cover: '',
          lrc: '',
          matchJson: '',
          matchSource: '',
          matchAt: 0,
          name: titleFromFileName(name),
          singer: singerFromFileName(name),
          album: '',
          durationMs: 0,
          sizeBytes: size,
          addedAt: Date.now(),
          fingerprint: `${size}_${name.toLowerCase()}`
        };
        this.songs.push(entry);
        this.byKey.set(key, entry);
        this.byFingerprint.add(entry.fingerprint);
        added++;
        appendPlayLog(`[本地音乐] adopt ${name}`);
      }
      if (added > 0) {
        this.persist();
        this.bumpVersion();
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'scanDir failed: %{public}s', JSON.stringify(e));
    }
    return added;
  }

  /**
   * 清掉索引里没有的文件，以及索引里有、文件却不在的条目
   *
   * 导入是「先拷文件、后写索引」：中途被杀进程（或取消）会留下没有索引的副本，
   * 这些文件谁也播不了、还白占空间。反过来索引里有、文件不在的条目也顺手清掉
   * （用户在文件管理器里删过、或者清了应用数据）。
   */
  sweepOrphans(): void {
    if (!this.ready) {
      return;
    }
    const known: Set<string> = new Set<string>();
    const missing: string[] = [];
    for (const song of this.songs) {
      known.add(song.file);
      if (song.cover.length > 0) {
        known.add(`${COVER_DIR}/${song.cover}`);
      }
      if (song.lrc.length > 0) {
        known.add(song.lrc);
      }
      try {
        if (!fs.accessSync(`${this.dir}/${song.file}`)) {
          missing.push(song.key);
        }
      } catch (e) {
        missing.push(song.key);
      }
    }
    let changed: boolean = missing.length > 0;
    if (missing.length > 0) {
      hilog.warn(DOMAIN, TAG, 'drop %{public}d missing local songs', missing.length);
      this.songs = this.songs.filter((song: LocalSongEntry) => !missing.includes(song.key));
      for (const key of missing) {
        const song: LocalSongEntry | undefined = this.byKey.get(key);
        if (song !== undefined) {
          this.byFingerprint.delete(song.fingerprint);
        }
        this.byKey.delete(key);
      }
      for (const listId of Array.from(this.lists.keys())) {
        const kept: string[] = this.listKeys(listId).filter((key: string) => !missing.includes(key));
        if (kept.length === 0) {
          this.lists.delete(listId);
        } else {
          this.lists.set(listId, kept);
        }
      }
    }
    try {
      for (const name of fs.listFileSync(this.dir)) {
        if (name === INDEX_FILE || name === COVER_DIR || known.has(name)) {
          continue;
        }
        // 导入是「先拷文件、后写索引」：这里剩下的都是没有索引的副本（拷到一半被杀进程），
        // 谁也播不了，清掉。这个目录只有本模块在写，所以不在索引里就是垃圾。
        hilog.warn(DOMAIN, TAG, 'remove orphan file: %{public}s', name);
        unlinkQuietly(`${this.dir}/${name}`);
        changed = true;
      }
      for (const name of fs.listFileSync(this.coverDir)) {
        if (known.has(`${COVER_DIR}/${name}`)) {
          continue;
        }
        unlinkQuietly(`${this.coverDir}/${name}`);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'sweep dir failed: %{public}s', JSON.stringify(e));
    }
    if (changed) {
      this.persist();
    }
  }

  private persist(): void {
    if (!this.ready) {
      return;
    }
    const index: LocalIndex = {
      version: INDEX_VERSION,
      songs: this.songs,
      // 旧字段：不再使用（导入即复制进沙箱），写空数组保持索引结构兼容
      uris: [],
      lists: this.snapshot(),
      autoMatchLyric: this.autoMatch
    };
    try {
      const handle: fs.File = fs.openSync(`${this.dir}/${INDEX_FILE}`,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(index));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'save index failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 内存侧表（Map）-> 落盘形态（Record）；ArkTS 不允许 delete，所以内存里一律用 Map */
  private snapshot(): Record<string, string[]> {
    const out: Record<string, string[]> = {};
    for (const listId of Array.from(this.lists.keys())) {
      out[listId] = this.lists.get(listId) ?? [];
    }
    return out;
  }

  private readText(path: string): string | null {
    try {
      if (!fs.accessSync(path)) {
        return null;
      }
      return fs.readTextSync(path);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'readText failed: %{public}s', JSON.stringify(e));
      return null;
    }
  }

  private bumpVersion(): void {
    const state: LocalMusicImportState = localMusicImportState();
    state.version = state.version + 1;
  }
}

/** 进程内单例（'localmusic' 包对外导出它，主 agent 直接用它接线） */
export let localMusic: LocalMusic = LocalMusic.getInstance();

// ------------------------------------------------------------ 工具

/**
 * 这条是不是本地歌（设备里导入进来的音频）
 *
 * 界面上要按它来隐藏「下载 / 音质」这些对本地文件没有意义的入口。
 * 放成函数而不是各处写 `source === 'local'`：拼错字符串是静默失效，很难查。
 */
export function isLocalSong(item: SongItem): boolean {
  return item.source === LOCAL_SOURCE;
}

/**
 * 这个文件名的后缀是不是 AVPlayer 能播的音频格式
 *
 * 不在列表里的（ape / wma / dsf / dff…）导入时要明确告诉用户「格式不支持」，
 * 不能静默跳过 —— 用户会以为导入成功了。
 */
export function isSupportedAudioFile(name: string): boolean {
  return SUPPORTED_EXTS.includes(extOf(name));
}

/** 明知放不了、但确实是音频的后缀（只有这些才报「格式不支持」） */
export function isUnsupportedAudioFile(name: string): boolean {
  return UNSUPPORTED_AUDIO_EXTS.includes(extOf(name));
}

/**
 * 完全不该参与导入的文件：歌词、封面图、说明文本等等
 *
 * 选文件夹时它们会一起进来（`listFileSync` 返回目录下的所有名字），
 * 静默跳过即可，既不算失败也不出现在进度里。
 */
export function isIgnorableFile(name: string): boolean {
  return !isSupportedAudioFile(name) && !isUnsupportedAudioFile(name);
}

/**
 * 文件头校验：**扩展名说自己是音频，但内容不是**的情况非常常见
 * （下载器/缓存目录里大量 `mw…`、`abc123` 之类被命名成 `.mp3` 的占位文件、加密缓存、半截下载）。
 *
 * ★ 2026-11-05（甲方截图：按文件夹导入后整屏都是 `mw3439cah` 这种条目）：
 *   以前只按扩展名过滤 ⇒ 这类文件全被当成歌曲导进本地库，既播不了又难删。
 *   现在导入前读 16 字节按容器头判断，认不出来的直接按"格式不支持"跳过（不动源文件）。
 *
 * @param uri 源文件 URI
 * @param ext 小写扩展名（含点）
 * @returns true = 文件头像该格式
 */
function probeLooksLikeAudio(uri: string, ext: string): boolean {
  let f: fs.File | null = null;
  try {
    f = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    const buf: ArrayBuffer = new ArrayBuffer(16);
    const read: number = fs.readSync(f.fd, buf);
    if (read < 4) {
      return false;
    }
    const b: Uint8Array = new Uint8Array(buf);
    const b0: number = b[0];
    const b1: number = b[1];
    const b2: number = b[2];
    const b3: number = b[3];
    if (ext === '.flac') {
      return b0 === 0x66 && b1 === 0x4C && b2 === 0x61 && b3 === 0x43;   // fLaC
    }
    if (ext === '.ogg') {
      return b0 === 0x4F && b1 === 0x67 && b2 === 0x67 && b3 === 0x53;   // OggS
    }
    if (ext === '.wav') {
      // RIFF....WAVE
      return b0 === 0x52 && b1 === 0x49 && b2 === 0x46 && b3 === 0x46 &&
        b[8] === 0x57 && b[9] === 0x41 && b[10] === 0x56 && b[11] === 0x45;
    }
    if (ext === '.amr') {
      return b0 === 0x23 && b1 === 0x21 && b2 === 0x41 && b3 === 0x4D;   // #!AM
    }
    if (ext === '.m4a') {
      // size(4) + 'ftyp'
      return b[4] === 0x66 && b[5] === 0x74 && b[6] === 0x79 && b[7] === 0x70;
    }
    if (ext === '.mp3') {
      if (b0 === 0x49 && b1 === 0x44 && b2 === 0x33) {
        return true;                                                    // ID3
      }
      return b0 === 0xFF && (b1 & 0xE0) === 0xE0;                       // 帧同步
    }
    if (ext === '.aac') {
      return b0 === 0xFF && (b1 & 0xF6) === 0xF0;                       // ADTS
    }
    // 没写规则的扩展名：不拦（保守，只拦上面这些明确的）
    return true;
  } catch (e) {
    hilog.info(DOMAIN, TAG, 'probe failed: %{public}s', JSON.stringify(e));
    return false;
  } finally {
    closeQuietly(f);
  }
}

/**
 * 最小的"像首歌"的字节数：低于它的多半是占位文件/缓存碎片。
 * （8KB ≈ 128kbps 下的半秒，正常音乐不会这么小。）
 */
const MIN_AUDIO_BYTES: number = 8 * 1024;

/**
 * 无元数据 + 体积很小 ⇒ 判定为无效音频。
 * 只拦"小且解析不出时长"的，避免误伤大文件（个别格式的时长提取器会给 0）。
 */
const INVALID_AUDIO_MAX_BYTES: number = 512 * 1024;


function emptyResult(message: string): ImportResult {
  return { added: 0, skipped: 0, unsupported: 0, failed: 0, message: message };
}

/** 目录 URI -> 目录里的文件 URI（不含子目录） */
/**
 * 枚举文件夹内文件（含一层子目录）。
 * DocumentViewPicker 返回的目录 URI 在真机上常不能直接 listFileSync(uri)，
 * 需依次尝试：原 URI → FileUri.path → 路径再 list。
 */
function listFolderFiles(dirUri: string): string[] {
  const out: string[] = [];
  const seen: Record<string, boolean> = {};
  const push = (u: string): void => {
    if (u.length === 0 || seen[u]) {
      return;
    }
    seen[u] = true;
    out.push(u);
  };
  const tryList = (root: string, depth: number): void => {
    if (root.length === 0 || depth > 3) {
      return;
    }
    let names: string[] = [];
    try {
      names = fs.listFileSync(root);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listFileSync failed root=%{public}s err=%{public}s',
        root.substring(0, 120), JSON.stringify(e));
      return;
    }
    for (let i: number = 0; i < names.length; i++) {
      const name: string = names[i];
      if (name === '.' || name === '..') {
        continue;
      }
      const child: string = root.endsWith('/') ? root + name : root + '/' + name;
      let isDir: boolean = false;
      try {
        const st = fs.statSync(child);
        isDir = st.isDirectory();
      } catch (_e) {
        isDir = false;
      }
      if (isDir) {
        tryList(child, depth + 1);
      } else {
        push(child);
      }
    }
  };
  // 1) 直接用 Picker 返回的 URI
  tryList(dirUri, 0);
  // 2) FileUri 转成真实路径再扫
  if (out.length === 0) {
    try {
      const fu: fileUri.FileUri = new fileUri.FileUri(dirUri);
      const path: string = fu.path;
      if (path.length > 0 && path !== dirUri) {
        hilog.info(DOMAIN, TAG, 'list folder via path=%{public}s', path.substring(0, 120));
        tryList(path, 0);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'FileUri path failed: %{public}s', JSON.stringify(e));
    }
  }
  // 3) 去掉 file:// 前缀再试
  if (out.length === 0 && dirUri.startsWith('file://')) {
    const stripped: string = dirUri.substring('file://'.length);
    tryList(stripped, 0);
  }
  hilog.info(DOMAIN, TAG, 'listFolderFiles count=%{public}d uri=%{public}s',
    out.length, dirUri.substring(0, 120));
  return out;
}

function asText(value: string | undefined): string {
  return typeof value === 'string' ? value : '';
}

/** AVMetadata 的 duration 是字符串（毫秒） */
function asNumber(value: string | undefined): number {
  if (typeof value !== 'string') {
    return 0;
  }
  const parsed: number = Number.parseInt(value, 10);
  return Number.isNaN(parsed) ? 0 : parsed;
}

/** 从 URI 里取出文件名（Picker 会把中文与特殊字符编码进 URI） */
function fileNameOf(uri: string): string {
  const cut: number = uri.lastIndexOf('/');
  const raw: string = cut >= 0 ? uri.substring(cut + 1) : uri;
  try {
    return decodeURIComponent(raw);
  } catch (e) {
    return raw;
  }
}

function extOf(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot < 0 ? '' : name.substring(dot).toLowerCase();
}

/**
 * 音频 URI -> 可能的同名歌词 URI（大小写两种写法）
 *
 * URI 里的中文与特殊字符是百分号编码的，所以只做后缀替换、不碰文件名本身。
 */
function siblingLrcBases(audioUri: string): string[] {
  const slash: number = audioUri.lastIndexOf('/');
  const dot: number = audioUri.lastIndexOf('.');
  // 点在最后一段里才算后缀（否则可能是目录名里的点）
  if (dot <= slash + 1) {
    return [];
  }
  const base: string = audioUri.substring(0, dot);
  return [`${base}.lrc`, `${base}.LRC`];
}

function stripExt(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot <= 0 ? name : name.substring(0, dot);
}

/**
 * 没有标签时用文件名兜底
 * 常见命名是「歌手 - 歌名」（下载设置里也有这个格式），只在文件名单一时才拆。
 */
export function titleFromFileName(label: string): string {
  const base: string = stripExt(label);
  const sep: number = base.indexOf(' - ');
  if (sep <= 0 || sep >= base.length - 3) {
    return base;
  }
  return base.substring(sep + 3);
}

/** 文件名的「歌手」那一半（与 titleFromFileName 配套） */
export function singerFromFileName(label: string): string {
  const base: string = stripExt(label);
  const sep: number = base.indexOf(' - ');
  return sep > 0 ? base.substring(0, sep) : '';
}

/** 毫秒 -> mm:ss（SongItem.interval 的口径，与在线歌曲一致） */
function formatInterval(ms: number): string {
  if (ms <= 0) {
    return '';
  }
  const total: number = Math.floor(ms / 1000);
  const minutes: number = Math.floor(total / 60);
  const seconds: number = total % 60;
  return `${minutes < 10 ? '0' : ''}${minutes}:${seconds < 10 ? '0' : ''}${seconds}`;
}

function normalizeSongs(input: LocalSongEntry[] | undefined): LocalSongEntry[] {
  if (!Array.isArray(input)) {
    return [];
  }
  const out: LocalSongEntry[] = [];
  for (const item of input) {
    if (item === null || item === undefined) {
      continue;
    }
    if (typeof item.key !== 'string' || item.key.length === 0) {
      continue;
    }
    // ★ 2026-11-19：新导入的条目 `file` 为空（不复制）、只有 `srcPath` —— 两者至少有一个。
    const hasFile: boolean = typeof item.file === 'string' && item.file.length > 0;
    const hasSrc: boolean = typeof item.srcPath === 'string' && item.srcPath.length > 0;
    if (!hasFile && !hasSrc) {
      continue;
    }
    out.push({
      key: item.key,
      file: typeof item.file === 'string' ? item.file : '',
      srcPath: typeof item.srcPath === 'string' ? item.srcPath : '',
      cover: typeof item.cover === 'string' ? item.cover : '',
      lrc: typeof item.lrc === 'string' ? item.lrc : '',
      matchJson: typeof item.matchJson === 'string' ? item.matchJson : '',
      matchSource: typeof item.matchSource === 'string' ? item.matchSource : '',
      matchAt: typeof item.matchAt === 'number' ? item.matchAt : 0,
      name: typeof item.name === 'string' ? item.name : '',
      singer: typeof item.singer === 'string' ? item.singer : '',
      album: typeof item.album === 'string' ? item.album : '',
      durationMs: typeof item.durationMs === 'number' ? item.durationMs : 0,
      sizeBytes: typeof item.sizeBytes === 'number' ? item.sizeBytes : 0,
      addedAt: typeof item.addedAt === 'number' ? item.addedAt : 0,
      fingerprint: typeof item.fingerprint === 'string' ? item.fingerprint : ''
    });
  }
  return out;
}

function normalizeLists(input: Record<string, string[]> | undefined): Map<string, string[]> {
  const out: Map<string, string[]> = new Map<string, string[]>();
  if (input === undefined || input === null) {
    return out;
  }
  for (const listId of Object.keys(input)) {
    const keys: string[] = input[listId];
    if (!Array.isArray(keys)) {
      continue;
    }
    const kept: string[] = [];
    for (const key of keys) {
      if (typeof key === 'string' && key.length > 0 && !kept.includes(key)) {
        kept.push(key);
      }
    }
    if (kept.length > 0) {
      out.set(listId, kept);
    }
  }
  return out;
}

/** 整份读出一个小文件（歌词用）；读不到或超过上限返回 null */
function readBytes(path: string): Uint8Array | null {
  let file: fs.File | null = null;
  try {
    file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    const size: number = fs.statSync(file.fd).size;
    if (size <= 0 || size > LRC_MAX_BYTES) {
      return null;
    }
    const buffer: ArrayBuffer = new ArrayBuffer(size);
    const read: number = fs.readSync(file.fd, buffer, { offset: 0, length: size });
    return new Uint8Array(buffer, 0, read);
  } catch (e) {
    return null;
  } finally {
    closeQuietly(file);
  }
}

/** 按指定编码解文本；编码不支持就返回空串（调用方自己有兜底） */
function decodeText(bytes: Uint8Array, encoding: string): string {
  try {
    const decoder: util.TextDecoder = util.TextDecoder.create(encoding);
    return decoder.decodeToString(bytes);
  } catch (e) {
    return '';
  }
}

/** ID3 文本通用清洗：去 NUL、去首尾空白 */
function cleanId3String(s: string): string {
  return s.replace(/\u0000/g, '').trim();
}

/** 逐字节按 Latin-1 映射成字符串（ID3 enc=0 的规范读法，遇 NUL 截断） */
function latin1ToString(bytes: Uint8Array): string {
  let s: string = '';
  for (let i: number = 0; i < bytes.length; i++) {
    if (bytes[i] === 0) {
      break;
    }
    s += String.fromCharCode(bytes[i]);
  }
  return s;
}

/** 是否 CJK 字符（含中日韩统一表意文字、CJK 标点、全角区） */
function isCjkCode(c: number): boolean {
  return (c >= 0x2E80 && c <= 0x9FFF) || (c >= 0x3000 && c <= 0x303F) || (c >= 0xFF00 && c <= 0xFFEF);
}

/** 是否含 CJK 字符（GBK 试解成功的必要条件之一：GBK 标签基本只用来写中文/日文） */
function containsCjk(s: string): boolean {
  for (let i: number = 0; i < s.length; i++) {
    if (isCjkCode(s.charCodeAt(i))) {
      return true;
    }
  }
  return false;
}

/**
 * 高字节序列是否"全是偶数长度的连续段"。
 *
 * ★ 这是区分 **GBK** 与 **Latin-1 欧洲文本**的关键，比"含 1 个汉字"可靠得多：
 *   - GBK 的每个汉字是**两个** ≥0x80 的字节，成段出现 ⇒ 每段长度必为偶数；
 *   - Latin-1 文本是 `Björk` 这种"几乎全是 ASCII + 零星一个重音字母"⇒ 高字节段长度为奇数。
 *   反例（PR #10 原判定会踩的坑）：`Björk` 的字节 `B j F6 72 k`，`F6 72` 恰好是合法 GBK 双字节，
 *   于是被"含 1 个汉字"判为中文，歌名变成 `Bj鳓k`。
 * @param bytes ID3 enc=0 的正文
 */
function highByteRunsAllEven(bytes: Uint8Array): boolean {
  let run: number = 0;
  for (let i: number = 0; i < bytes.length; i++) {
    if (bytes[i] > 0x7F) {
      run++;
    } else {
      if (run % 2 !== 0) {
        return false;
      }
      run = 0;
    }
  }
  return run % 2 === 0;
}

/**
 * 系统（`AVMetadata`）解出的标签疑似乱码。
 *
 * 特征：① 含 U+FFFD（解码失败的替换符）；② Latin-1 补充区字符扎堆
 * （正常歌名最多零星一两个重音字母，且不会超过一半长度）。
 */
function looksGarbled(s: string): boolean {
  if (s.length === 0) {
    return false;
  }
  if (s.indexOf('\uFFFD') >= 0) {
    return true;
  }
  let high: number = 0;
  for (let i: number = 0; i < s.length; i++) {
    const c: number = s.charCodeAt(i);
    if (c >= 0x80 && c <= 0xFF) {
      high++;
    }
  }
  return high >= 3 && high * 2 >= s.length;
}

function closeQuietly(file: fs.File | null): void {
  if (file === null) {
    return;
  }
  try {
    fs.closeSync(file);
  } catch (e) {
    // 已经关掉了，不处理
  }
}

function unlinkQuietly(path: string): void {
  try {
    fs.unlinkSync(path);
  } catch (e) {
    // 文件不在了就当删好了
  }
}


async function downloadBytes(url: string): Promise<ArrayBuffer | null> {
  if (url.length < 8) {
    return null;
  }
  if (!(url.indexOf('http://') === 0 || url.indexOf('https://') === 0)) {
    return null;
  }
  const req = http.createHttp();
  try {
    const resp: http.HttpResponse = await req.request(url, {
      method: http.RequestMethod.GET,
      connectTimeout: 10000,
      readTimeout: 15000,
      expectDataType: http.HttpDataType.ARRAY_BUFFER
    });
    if (resp.responseCode !== 200) {
      return null;
    }
    if (resp.result instanceof ArrayBuffer) {
      return resp.result as ArrayBuffer;
    }
    return null;
  } catch (_e) {
    return null;
  } finally {
    try {
      req.destroy();
    } catch (_e2) {
      // 请求已结束/已销毁：destroy 幂等失败无意义
    }
  }
}

function synchsafeToSize(b0: number, b1: number, b2: number, b3: number): number {
  return ((b0 & 0x7f) << 21) | ((b1 & 0x7f) << 14) | ((b2 & 0x7f) << 7) | (b3 & 0x7f);
}

function readU32(buf: Uint8Array, off: number): number {
  return ((buf[off] & 0xff) << 24) | ((buf[off + 1] & 0xff) << 16) |
    ((buf[off + 2] & 0xff) << 8) | (buf[off + 3] & 0xff);
}

function decodeId3Text(data: Uint8Array): string {
  if (data.length === 0) {
    return '';
  }
  const enc: number = data[0];
  const body: Uint8Array = data.subarray(1);
  try {
    if (enc === 1 || enc === 2) {
      // UTF-16：先认 BOM；ID3v2.4 的 enc=2 是**无 BOM 的大端**
      if (body.length >= 2 && body[0] === 0xFF && body[1] === 0xFE) {
        return cleanId3String(decodeText(body.subarray(2), 'utf-16le'));
      }
      if (body.length >= 2 && body[0] === 0xFE && body[1] === 0xFF) {
        return cleanId3String(decodeText(body.subarray(2), 'utf-16be'));
      }
      return cleanId3String(decodeText(body, enc === 2 ? 'utf-16be' : 'utf-16le'));
    }
    if (enc === 3) {
      return cleanId3String(decodeText(body, 'utf-8'));
    }
    // enc=0：规范是 Latin-1，但中文标签常实为 GBK（乱码主因），个别标签器还会写成 UTF-8。
    // 2026-11-15（合并 PR #10）：不再"含 1 个汉字就采纳 GBK"，而是三重把关，见下方注释。
    let hasHighByte: boolean = false;
    for (let i: number = 0; i < body.length; i++) {
      if (body[i] > 0x7F) {
        hasHighByte = true;
        break;
      }
    }
    if (hasHighByte) {
      const utf8: string = decodeText(body, 'utf-8');
      if (utf8.length > 0 && utf8.indexOf('\uFFFD') < 0) {
        return cleanId3String(utf8);
      }
      // ★ 采纳 GBK 必须同时满足三条，缺一不可：
      //   ① 解出来没有 U+FFFD（说明每个字节都是合法 GBK 序列）；
      //   ② 高字节全成偶长度连续段（GBK 汉字 = 2 字节；Latin-1 的零散重音字母会凑成奇数段）；
      //   ③ 至少含 1 个 CJK 字符（GBK 只用来写中日文，不会解出纯拉丁字母）。
      //   少了 ② 就会出现 `Björk` → `Bj鳓k` 这类误判（PR #10 的原判定只做了 ①③）。
      if (highByteRunsAllEven(body)) {
        const gbk: string = decodeText(body, 'gbk');
        if (gbk.length > 0 && gbk.indexOf('\uFFFD') < 0 && containsCjk(gbk)) {
          return cleanId3String(gbk);
        }
      }
    }
    return latin1ToString(body).trim();
  } catch (_e) {
    // 走到这里说明上面的分支里有编码异常 —— 下面用 UTF-8 尽力再解一次，解不出就是空串
  }
  return cleanId3String(decodeText(body, 'utf-8'));
}

function readBytesRange(path: string, offset: number, length: number): Uint8Array | null {
  let file: fs.File | null = null;
  try {
    file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    const buf: ArrayBuffer = new ArrayBuffer(length);
    const read: number = fs.readSync(file.fd, buf, { offset: offset });
    return new Uint8Array(buf, 0, read);
  } catch (_e) {
    return null;
  } finally {
    closeQuietly(file);
  }
}

function parseId3FromFile(path: string, size: number): Id3ParseResult {
  const out: Id3ParseResult = { title: '', artist: '', album: '', lyrics: '', coverJpeg: null };
  if (size < 20) {
    return out;
  }
  const maxRead: number = Math.min(size, 512 * 1024);
  const bytes: Uint8Array | null = readBytesRange(path, 0, maxRead);
  if (bytes === null || bytes.length < 10) {
    return out;
  }
  if (!(bytes[0] === 0x49 && bytes[1] === 0x44 && bytes[2] === 0x33)) {
    return out;
  }
  const ver: number = bytes[3];
  const tagSize: number = synchsafeToSize(bytes[6], bytes[7], bytes[8], bytes[9]);
  let offset: number = 10;
  if ((bytes[5] & 0x40) !== 0 && offset + 4 <= bytes.length) {
    const extSize: number = ver >= 4 ?
      synchsafeToSize(bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3]) :
      readU32(bytes, offset);
    offset += 4 + extSize;
  }
  const end: number = Math.min(bytes.length, 10 + tagSize);
  while (offset + 10 <= end) {
    const id: string = String.fromCharCode(bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3]);
    if (id.length < 4 || id.charCodeAt(0) === 0) {
      break;
    }
    let frameSize: number = 0;
    if (ver >= 4) {
      frameSize = synchsafeToSize(bytes[offset + 4], bytes[offset + 5], bytes[offset + 6], bytes[offset + 7]);
    } else {
      frameSize = readU32(bytes, offset + 4);
    }
    if (frameSize <= 0 || offset + 10 + frameSize > bytes.length) {
      break;
    }
    const data: Uint8Array = bytes.subarray(offset + 10, offset + 10 + frameSize);
    if (id === 'TIT2' || id === 'TT2') {
      out.title = decodeId3Text(data);
    } else if (id === 'TPE1' || id === 'TP1') {
      out.artist = decodeId3Text(data);
    } else if (id === 'TALB' || id === 'TAL') {
      out.album = decodeId3Text(data);
    } else if (id === 'USLT' || id === 'ULT') {
      if (data.length > 5) {
        const enc: number = data[0];
        let pos: number = 4;
        if (enc === 0 || enc === 3) {
          while (pos < data.length && data[pos] !== 0) {
            pos++;
          }
          pos++;
        } else {
          while (pos + 1 < data.length && !(data[pos] === 0 && data[pos + 1] === 0)) {
            pos += 2;
          }
          pos += 2;
        }
        if (pos < data.length) {
          const lyricBytes: Uint8Array = new Uint8Array(1 + (data.length - pos));
          lyricBytes[0] = enc;
          for (let i: number = 0; i < data.length - pos; i++) {
            lyricBytes[1 + i] = data[pos + i];
          }
          out.lyrics = decodeId3Text(lyricBytes);
        }
      }
    } else if ((id === 'APIC' || id === 'PIC') && out.coverJpeg === null) {
      if (data.length > 10) {
        const enc: number = data[0];
        let pos: number = 1;
        while (pos < data.length && data[pos] !== 0) {
          pos++;
        }
        pos++;
        if (pos < data.length) {
          pos++;
        }
        if (enc === 0 || enc === 3) {
          while (pos < data.length && data[pos] !== 0) {
            pos++;
          }
          pos++;
        } else {
          while (pos + 1 < data.length && !(data[pos] === 0 && data[pos + 1] === 0)) {
            pos += 2;
          }
          pos += 2;
        }
        if (pos < data.length) {
          const img: Uint8Array = data.subarray(pos);
          const ab: ArrayBuffer = new ArrayBuffer(img.byteLength);
          const view: Uint8Array = new Uint8Array(ab);
          for (let i: number = 0; i < img.byteLength; i++) {
            view[i] = img[i];
          }
          out.coverJpeg = ab;
        }
      }
    }
    offset += 10 + frameSize;
  }
  return out;
}
