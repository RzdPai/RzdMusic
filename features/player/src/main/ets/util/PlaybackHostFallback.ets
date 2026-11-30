/*
 * Copyright (c) 2026 RzdPai
 *
 * 播放地址的**域名兜底**（AVPlayer 解析不了主机时换一个域名重试）。
 *
 * ★★★ 2026-11-30（用户真机日志）：
 * ```
 * [播放] load net url=http://yy1.zddyr.top/lx/api/kwplay.php?mid=…&q=flac&ts=…
 * [播放] AVPlayer 报错 code=5411001 msg=IO Cannot Find Host: IO error, IO can not find host
 * ```
 * 同一个域名，**我们自己的 http 请求是通的**（`引擎 原生请求完成 code=200`），
 * 但 **AVPlayer 的媒体网络栈解析不了它** ⇒ 播不了。
 *
 * 这类音源站通常有多个等价域名（脚本里就写着 primary / middle / backup），
 * 播放链接的签名（`s=`）与服务端路径绑定、**与域名无关**（本机实测三个域名都能 302 到音频）。
 * ⇒ 解析失败时把 host 换成下一个候选域名重试，往往立刻能播。
 *
 * 用法：`MediaService.errorCall` 里遇到 5411001 / "Cannot Find Host" 时调 {@link nextHostUrl}。
 */

import { lxSourceManager } from '../source/LXSourceManager';
import { appendPlayLog } from 'musicbasic';

/** 每个脚本最多记多少个候选域名。 */
const MAX_HOSTS: number = 6;

/** scriptId → 候选域名（按脚本源码出现顺序；已去掉播放用的资源域名）。 */
const hostsCache: Map<string, string[]> = new Map<string, string[]>();

/** 明显不是"音源站主域名"的 host 片段（CDN/图片/播放直链域名不参与换域重试）。 */
const SKIP_HOST_PARTS: string[] = ['pool.', 'music.126.net', 'qq.com', 'kugou.com', 'kuwo.cn',
  'migu.cn', 'bilivideo', 'hdslb', 'gtimg', 'xhscdn', 'byteimg', 'pstatp'];

/**
 * 从脚本源码里抠出候选域名。
 * @param text 脚本源码
 * @returns 域名列表（去重、保序、最多 {@link MAX_HOSTS} 个）
 */
export function pickHostsFromText(text: string): string[] {
  const out: string[] = [];
  if (text.length === 0) {
    return out;
  }
  const re: RegExp = /https?:\/\/([A-Za-z0-9.-]+\.[A-Za-z]{2,})/g;
  let m: RegExpExecArray | null = re.exec(text);
  while (m !== null) {
    const host: string = m[1].toLowerCase();
    let skip: boolean = false;
    for (let i: number = 0; i < SKIP_HOST_PARTS.length; i++) {
      if (host.indexOf(SKIP_HOST_PARTS[i]) >= 0) {
        skip = true;
        break;
      }
    }
    if (!skip && out.indexOf(host) < 0) {
      out.push(host);
    }
    if (out.length >= MAX_HOSTS) {
      break;
    }
    m = re.exec(text);
  }
  return out;
}

/**
 * 取某个脚本的候选域名（首次调用读脚本源码，之后走缓存）。
 * @param scriptId 脚本 id（空串返回空数组）
 */
export async function hostsForScript(scriptId: string): Promise<string[]> {
  if (scriptId.length === 0) {
    return [];
  }
  const cached: string[] | undefined = hostsCache.get(scriptId);
  if (cached !== undefined) {
    return cached;
  }
  try {
    const text: string = await lxSourceManager.getScript(scriptId);
    const hosts: string[] = pickHostsFromText(text);
    hostsCache.set(scriptId, hosts);
    appendPlayLog('[播放] host-candidates n=' + hosts.length + ' ' + hosts.slice(0, 3).join(','));
    return hosts;
  } catch (e) {
    hostsCache.set(scriptId, []);
    return [];
  }
}

/**
 * 在候选域名里挑一个**还没试过**的，把 URL 的 host 换掉。
 * @param url 原播放地址
 * @param hosts 候选域名
 * @param tried 已经试过的域名（含原 host）
 * @returns 新 URL；没有可换的返回空串
 */
export function nextHostUrl(url: string, hosts: string[], tried: string[]): string {
  const m: RegExpMatchArray | null = url.match(/^https?:\/\/([^/]+)(\/.*)?$/);
  if (m === null) {
    return '';
  }
  const currentHost: string = m[1].toLowerCase();
  const rest: string = m[2] !== undefined ? m[2] : '/';
  // ① 先试"同一个域名换成 https"：脚本返回的播放地址常是 http，
  //    而系统/媒体栈对明文媒体请求可能直接判失败（错误文案也常是模糊的 IO 类）。
  const key: string = 'https:' + currentHost;
  if (url.indexOf('http://') === 0 && tried.indexOf(key) < 0) {
    return 'https://' + currentHost + rest;
  }
  for (let i: number = 0; i < hosts.length; i++) {
    const h: string = hosts[i];
    if (h === currentHost || tried.indexOf(h) >= 0) {
      continue;
    }
    return 'https://' + h + rest;
  }
  return '';
}

/** 这个播放错误是不是"解析不了主机"（AVPlayer 5411001 / IO Cannot Find Host）。 */
export function isHostResolveError(code: number, message: string): boolean {
  if (code === 5411001) {
    return true;
  }
  const m: string = message.toLowerCase();
  return m.indexOf('cannot find host') >= 0 || m.indexOf('could not resolve') >= 0 ||
    m.indexOf('host not found') >= 0;
}
