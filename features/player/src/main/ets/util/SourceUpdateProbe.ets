/*
 * Copyright (c) 2026 RzdPai
 *
 * 音源更新检查的「代打」探测。
 *
 * 为什么需要它（2026-11-14 甲方：「有的源走的官方渠道，却不提示」）：
 * 为了让「未更新也能用」，引擎会拦截脚本自己的版本检查（见 `LXSourceEngine` 的
 * `UPDATE_MANIFEST_PATTERNS`）——拦掉之后脚本永远收不到新版本信息，于是它**不会**
 * 上报 `updateAlert`，设置页「检查更新」就只能沉默。这是个死结：
 *   放行 = 可能被"请更新后使用"挡住初始化（真机踩过）；
 *   拦截 = 永远查不到有没有新版本。
 *
 * 解法：**拦截照旧**（脚本行为不变、可用性不受影响），但把"被拦下的那条 URL"记下来，
 * 用户点「检查更新」时由应用**原样重放一次**这个请求拿真实结论。
 * 因为 URL 是从脚本自己的请求里抓的（含 `?ver=…` 等查询参数），不需要猜任何 URL 规则；
 * 而且只在用户主动点击时发，不做后台轮询。
 *
 * 解析策略（对未知 schema 保守处理）：
 * · 响应是 JSON ⇒ 递归找「名字像 update_url 的字段」里的 http(s) 地址；
 * · 找到地址 ⇒ `hasUpdate=true`（这是**唯一**敢说"有新版本"的依据）；
 * · 没找到地址但有 message/changelog ⇒ 如实体贴服务端原话（星海返回的
 *   `{"message":"你已是最新版本","update_url":null}` 就属这类），不自称"已是最新"；
 * · 请求失败 ⇒ 如实报错。
 */

import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';

import { Logger } from 'musicbasic';
/** 更新接口里可能承载「更新地址」的字段名（全部小写比较）。 */
const URL_FIELDS: string[] = [
  'update_url', 'updateurl', 'update_link', 'updatelink', 'download_url', 'downloadurl',
  'new_url', 'newurl', 'latest_url', 'latesturl', 'url', 'link', 'href'
];

/** 承载「说明 / 版本」的字段名（按优先级挑第一个非空的）。 */
const MSG_FIELDS: string[] = [
  'changelog', 'message', 'msg', 'note', 'description', 'desc', 'content', 'update', 'version', 'ver'
];

/** 递归扫描的最大深度（避免病态响应把栈打穿）。 */
const MAX_DEPTH: number = 6;

/** 一次探测的结果。 */
export class SourceUpdateProbeResult {
  /** 拿到有效响应（HTTP 200 且解析出了内容）。 */
  ok: boolean = false;
  /** 响应里确实带了更新地址。**只有它为真才敢说"发现新版本"**。 */
  hasUpdate: boolean = false;
  /** 服务端原话 / 更新说明。 */
  message: string = '';
  /** 更新地址。 */
  updateUrl: string = '';
  /** 探测失败或无法判断的原因。 */
  error: string = '';
}

/** 是不是一个可打开的 http(s) 链接。 */
function isHttpUrl(v: string): boolean {
  return v.indexOf('http://') === 0 || v.indexOf('https://') === 0;
}

/**
 * 在任意 JSON 结构里找「像更新地址」的字符串。
 * @param node 当前节点
 * @param depth 当前深度
 * @returns 找到的地址；没找到返回空串
 */
function findUrlField(node: Object, depth: number): string {
  if (depth > MAX_DEPTH || node === null || node === undefined) {
    return '';
  }
  if (Array.isArray(node)) {
    const arr: Object[] = node as Object[];
    for (let i: number = 0; i < arr.length; i++) {
      const hit: string = findUrlField(arr[i], depth + 1);
      if (hit.length > 0) {
        return hit;
      }
    }
    return '';
  }
  // ⚠️ 这里**不能**把"任意 http 字符串"当命中：星海的响应里有个
  //   `ip_query_url: "https://…/ip.php"`，那样会被误判成"有新版本"。
  //   只认**字段名像更新地址**的那些（见下面的 URL_FIELDS），其余一律继续递归。
  if (typeof node !== 'object') {
    return '';
  }
  const rec: Record<string, Object> = node as Record<string, Object>;
  const keys: string[] = Object.keys(rec);
  // 先按"字段名像更新地址"精确找，找到就返回
  for (let i: number = 0; i < keys.length; i++) {
    const name: string = keys[i].toLowerCase();
    if (URL_FIELDS.indexOf(name) < 0) {
      continue;
    }
    const val: Object = rec[keys[i]];
    if (typeof val === 'string' && isHttpUrl(val as string)) {
      return val as string;
    }
  }
  // 再递归下去（响应常把内容套一层 data / result）
  for (let i: number = 0; i < keys.length; i++) {
    const hit: string = findUrlField(rec[keys[i]], depth + 1);
    if (hit.length > 0) {
      return hit;
    }
  }
  return '';
}

/**
 * 在任意 JSON 结构里找「说明文案」。
 * @param node 当前节点
 * @param depth 当前深度
 * @returns 找到的文案；没找到返回空串
 */
function findMessageField(node: Object, depth: number): string {
  if (depth > MAX_DEPTH || node === null || node === undefined || typeof node !== 'object') {
    return '';
  }
  if (Array.isArray(node)) {
    return '';
  }
  const rec: Record<string, Object> = node as Record<string, Object>;
  const keys: string[] = Object.keys(rec);
  for (let i: number = 0; i < MSG_FIELDS.length; i++) {
    const want: string = MSG_FIELDS[i];
    for (let j: number = 0; j < keys.length; j++) {
      if (keys[j].toLowerCase() !== want) {
        continue;
      }
      const val: Object = rec[keys[j]];
      if (typeof val === 'string' && (val as string).length > 0) {
        return val as string;
      }
    }
  }
  // 套了一层 data / result 的常见写法
  for (let j: number = 0; j < keys.length; j++) {
    const hit: string = findMessageField(rec[keys[j]], depth + 1);
    if (hit.length > 0) {
      return hit;
    }
  }
  return '';
}

/**
 * 从**脚本源码**里抠出可能的更新检查地址（引擎无关）。
 *
 * ★★★ 2026-11-29（用户日志：`err=该音源未上报更新`，但脚本自己打印了"无法连接到服务器"）：
 *   真机日志显示该脚本跑在 **QuickJS 引擎**里（走 `LxHostBridge` 而不是 WebView 桥），
 *   于是 `LXSourceEngine.handleNativeFetch()` 的"拦截 + 记 URL"根本不会执行
 *   ⇒ 「检查更新」既拿不到告警、也拿不到可代打的 URL，只能去重载脚本、把它的报错当成结论。
 *   ⇒ 换个引擎无关的办法：直接读脚本源码，把像版本/更新接口的 URL 抠出来，
 *     由应用**自己并发请求**（`probeUpdateUrls`）。
 * @param script 脚本源码
 * @returns 候选 URL（去重、按源码出现顺序、最多 6 条）
 */
export function extractUpdateUrlsFromScript(script: string): string[] {
  const out: string[] = [];
  if (script.length === 0) {
    return out;
  }
  const re: RegExp = /https?:\/\/[^\s'"`]+/g;
  const hits: RegExpMatchArray | null = script.match(re);
  if (hits === null) {
    return out;
  }
  const key: RegExp = /version|update|upgrade|vers\.php|latest|checkupdate|check-update/i;
  for (let i: number = 0; i < hits.length; i++) {
    const raw: string = hits[i].replace(/[),;\]]+$/, '');
    if (!key.test(raw)) {
      continue;
    }
    if (out.indexOf(raw) < 0) {
      out.push(raw);
    }
    if (out.length >= 6) {
      break;
    }
  }
  return out;
}

/**
 * **并发**探测一组更新地址，返回最有信息量的那个结果。
 *
 * 判定优先级：`ok && hasUpdate`（有新版本）> `ok`（服务端给了明确回复，如"已是最新"）
 * > 第一个失败结果。全部失败时返回最后一个（带原因），三种情况调用方都要如实展示。
 * @param urls 候选地址
 * @param currentVersion 当前脚本版本（只用于日志）
 * @param timeoutMs 单次超时
 */
export async function probeUpdateUrls(urls: string[], currentVersion: string,
  timeoutMs: number = 8000): Promise<SourceUpdateProbeResult> {
  const list: string[] = [];
  for (let i: number = 0; i < urls.length; i++) {
    if (isHttpUrl(urls[i]) && list.indexOf(urls[i]) < 0) {
      list.push(urls[i]);
    }
  }
  if (list.length === 0) {
    const empty: SourceUpdateProbeResult = new SourceUpdateProbeResult();
    empty.error = '没有可用的更新检查地址';
    return empty;
  }
  const tasks: Promise<SourceUpdateProbeResult>[] = [];
  for (let i: number = 0; i < list.length; i++) {
    tasks.push(probeScriptUpdate(list[i], currentVersion, timeoutMs));
  }
  const results: SourceUpdateProbeResult[] = await Promise.all(tasks);
  let fallback: SourceUpdateProbeResult = results[0];
  for (let i: number = 0; i < results.length; i++) {
    const r: SourceUpdateProbeResult = results[i];
    Logger.info('[RzdSourceUpdateProbe] parallel ' + list[i].substring(0, 60) +
      ' ok=' + r.ok + ' hasUpdate=' + r.hasUpdate + (r.ok ? '' : (' err=' + r.error)));
    if (r.ok && r.hasUpdate) {
      return r;
    }
    if (r.ok) {
      fallback = r;
    } else if (!fallback.ok) {
      fallback = r;
    }
  }
  return fallback;
}

/**
 * 原样重放脚本被拦截的那条版本检查请求，解析出「有没有新版本」。
 *
 * ⚠️ 只在用户主动点「检查更新」时调用，不做后台轮询。
 *
 * @param updateUrl 从脚本请求里抓到的完整 URL（含查询参数），空则直接失败
 * @param currentVersion 当前脚本版本，仅用于日志
 * @param timeoutMs 超时（默认 8s；源站的版本接口通常很快）
 * @returns 探测结果
 */
export async function probeScriptUpdate(updateUrl: string, currentVersion: string,
  timeoutMs: number = 8000): Promise<SourceUpdateProbeResult> {
  const out: SourceUpdateProbeResult = new SourceUpdateProbeResult();
  if (!isHttpUrl(updateUrl)) {
    out.error = '没有可用的更新检查地址';
    return out;
  }
  const request: http.HttpRequest = http.createHttp();
  try {
    // ★ 2026-11-21（用户："检查更新有点问题，怀疑是我们的屏蔽更新导致"）：
    //   探测复用的是**脚本自己那条 URL**，但很多音源站会用 UA / Referer 做风控 ——
    //   我们裸请求会被拒（表现就是"无法连接到服务器"）。
    //   这里带上与脚本浏览器环境一致的 UA/Accept，让"更新检查"这条路**独立于拦截逻辑**：
    //   播放时脚本的版本检查照旧被拦（可用性不受影响），检查更新时由我们**真发**一次。
    const resp: http.HttpResponse = await request.request(updateUrl, {
      method: http.RequestMethod.GET,
      connectTimeout: timeoutMs,
      readTimeout: timeoutMs,
      header: {
        'User-Agent': 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) ' +
          'Chrome/120.0.0.0 Mobile Safari/537.36',
        'Accept': 'application/json, text/plain, */*',
        'Cache-Control': 'no-cache'
      }
    });
    if (resp.responseCode !== 200) {
      out.error = '更新接口返回 HTTP ' + resp.responseCode;
      return out;
    }
    let body: string = '';
    if (typeof resp.result === 'string') {
      body = resp.result as string;
    } else if (resp.result !== undefined && resp.result !== null) {
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
      body = decoder.decodeToString(resp.result as Uint8Array);
    }
    if (body.length === 0) {
      out.error = '更新接口返回空内容';
      return out;
    }
    // JSON 优先；不是 JSON 就**不算探测成功**（我们判断不了，别假装查过了）
    let parsed: Object | null = null;
    try {
      parsed = JSON.parse(body) as Object;
    } catch (e) {
      parsed = null;
    }
    if (parsed === null) {
      out.error = '更新接口返回的不是 JSON，无法判断';
      return out;
    }
    out.ok = true;
    out.updateUrl = findUrlField(parsed, 0);
    out.message = findMessageField(parsed, 0);
    out.hasUpdate = out.updateUrl.length > 0;
    // 给日志留一条可核对的痕迹（版本号只用于人工对照）
    Logger.info('[RzdSourceUpdateProbe] ver=' + currentVersion +
      ' hasUpdate=' + out.hasUpdate + ' msg=' + out.message.substring(0, 80));
    return out;
  } catch (err) {
    out.error = '更新接口请求失败：' + ((err as Error).message ?? '');
    return out;
  } finally {
    request.destroy();
  }
}
