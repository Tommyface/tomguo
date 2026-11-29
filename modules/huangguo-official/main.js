'use strict';
// 黄果官网（falpius.com）：Next.js 站，数据在 self.__next_f.push 的 RSC 载荷里（引号带反斜杠转义）。
// 首页剧卡 <article class="group ..."><a href="/videos/<slug>">，标题在卡片 <h3>，封面只在 RSC 的 cover 字段。
// 详情 /videos/<slug>，RSC 的 initialVideo.episodes[] 给出 chapterId/episode/url，url 是相对 m3u8。
//
// 播放地址不是拼在页面域名上的：站点配置 sourceList 里 type=VID 的 domain 才是视频域名，
// 前端用 `<VID域名>/api/app/vid/h5/m3u8/<相对路径>` 取流。以前拼在 falpius.com 上，
// 每次都是 404，播放器只报 Source error。VID 有多条线路，这里按顺序试到能取为止。

var SITE = 'https://falpius.com';
var COVER_BASE = 'https://zzzznnn.lkkwip.cn/';
var VIDEO_PATH = '/api/app/vid/h5/m3u8/';
var UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

var CHAPTER_RE = /\\"chapterId\\":\\"([^\\"]+)\\"/g;
var COVER_RE = /\\"cover\\":\\"([^\\"]+)\\"/;
var VIDEO_BASE_RE = /\\"url\\":\\"([^\\"]+)\\"/g;

function fetchText(url) {
  var response = host.fetch({ url: url, method: 'GET', headers: { 'User-Agent': UA, Referer: SITE + '/' }, timeoutMs: 20000 });
  if (!response || response.status < 200 || response.status >= 400) throw new Error('请求失败：' + (response ? response.status : 'no response'));
  if (response.body) return String(response.body);
  if (response.bodyBase64) return String(host.base64Decode(response.bodyBase64));
  return '';
}

function fetchStatus(url) {
  try {
    var response = host.fetch({ url: url, method: 'GET', headers: { 'User-Agent': UA, Referer: SITE + '/', Range: 'bytes=0-1023' }, timeoutMs: 6000 });
    return response ? Number(response.status) : 0;
  } catch (error) {
    return 0;
  }
}

function cleanTitle(raw) {
  var text = String(raw || '')
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, '&')
    .replace(/<[^>]*>/g, ' ');
  text = text.replace(/huangguo\.com/gi, ' ');
  text = text.replace(/[（(]?\s*EP\s*\d+\s*[)）]?/gi, ' ');
  text = text.replace(/第\s*\d+\s*集/g, ' ');
  text = text.replace(/\s+/g, ' ').trim();
  return text.replace(/[\s\-_|·]+$/, '');
}

function coverURL(path) {
  var value = String(path || '').trim();
  if (!value) return '';
  if (/^https?:/.test(value)) return value;
  return COVER_BASE + value.replace(/^\/+/, '');
}

// initialWindow 截出当前剧的 initialVideo 段。
//
// 原来用 `},"id"` 当右边界，实际载荷里 id 前面是 `","id"`，整块匹配失败后
// 退化成全文扫描，标题就抓到了页面里的推广位（「全国空降」之类）。这里改用
// 紧跟在 episodes 后面的 firstChapterId 作右边界，窗口内只有本剧数据。
function initialWindow(html) {
  var start = html.indexOf('initialVideo');
  if (start < 0) return '';
  var end = html.indexOf('firstChapterId', start);
  if (end > start) return html.slice(start, end);
  return html.slice(start, start + 20000);
}

// videoBases 从站点配置里取视频域名，按线路顺序返回。
function videoBases(html) {
  var bases = [];
  var mark = html.indexOf('\\"type\\":\\"VID\\"');
  if (mark < 0) return bases;
  var domainAt = html.lastIndexOf('\\"domain\\":[', mark);
  if (domainAt < 0) return bases;
  var segment = html.slice(domainAt, mark);
  var match;
  VIDEO_BASE_RE.lastIndex = 0;
  while ((match = VIDEO_BASE_RE.exec(segment)) !== null) {
    var base = String(match[1] || '').replace(/\/+$/, '');
    if (!/^https?:/.test(base)) continue;
    if (bases.indexOf(base) < 0) bases.push(base);
  }
  return bases;
}

function parseEpisodes(html) {
  var window = initialWindow(html);
  if (!window) return [];
  var marks = [];
  var match;
  CHAPTER_RE.lastIndex = 0;
  while ((match = CHAPTER_RE.exec(window)) !== null) {
    marks.push({ id: match[1], at: match.index });
  }
  var list = [];
  var seen = {};
  for (var index = 0; index < marks.length; index++) {
    var chapterId = marks[index].id;
    if (!chapterId || seen[chapterId]) continue;
    seen[chapterId] = true;
    var start = marks[index].at;
    var end = index + 1 < marks.length ? marks[index + 1].at : window.length;
    var block = window.slice(start, end);
    var urlMatch = block.match(/\\"url\\":\\"([^\\"]+)\\"/);
    if (!urlMatch) continue;
    var episodeMatch = block.match(/\\"episode\\":(\d+)/);
    var titleMatch = block.match(/\\"title\\":\\"([^\\"]*)\\"/);
    list.push({
      chapterId: chapterId,
      episode: episodeMatch ? Number(episodeMatch[1]) : list.length + 1,
      title: titleMatch ? titleMatch[1] : '',
      url: urlMatch[1]
    });
  }
  return list;
}

function parseCards(html) {
  var items = [];
  var seen = {};
  var pattern = /<article\b[^>]*class="[^"]*\bgroup\b[^"]*"[^>]*>([\s\S]*?)<\/article>/gi;
  var match;
  while ((match = pattern.exec(html)) !== null) {
    var block = match[1];
    var link = block.match(/href="\/videos\/([a-zA-Z0-9_-]+)"/);
    if (!link) continue;
    var id = link[1];
    if (seen[id]) continue;
    seen[id] = true;
    var heading = block.match(/<h3\b[^>]*>([\s\S]*?)<\/h3>/);
    var title = cleanTitle(heading ? heading[1] : '');
    if (!title) continue;
    // 封面不在卡片 DOM 里（只有占位图），按 seoSlug 到 RSC 里取本剧自己的 cover。
    var cover = '';
    var key = '\\"seoSlug\\":\\"' + id + '\\"';
    var pos = html.indexOf(key);
    if (pos >= 0) {
      var coverMatch = COVER_RE.exec(html.slice(pos, pos + 4000));
      if (coverMatch) cover = coverURL(coverMatch[1]);
    }
    var countMatch = block.match(/全\s*(\d+)\s*集/);
    var item = { id: host.dramaId(id), source: host.source, sourceId: id, title: title, cover: cover };
    if (countMatch) item.totalEpisode = Number(countMatch[1]);
    items.push(item);
  }
  return items;
}

// playURL 用视频域名拼出取流地址；没有可用线路时返回空，由调用方决定兜底。
function playURL(relative, base) {
  var path = String(relative || '').replace(/^\/+/, '');
  if (!path) return '';
  if (/^https?:/.test(path)) return path;
  return String(base || '').replace(/\/+$/, '') + VIDEO_PATH + path;
}

// pickPlayable 依次试线路，返回第一个能取到流的完整地址。
//
// 线路会挂：站点配置里三条 VID 域名经常只有一两条活着，固定用第一条
// 会让用户每次点播都报 Source error。都试不通时退回第一条，让播放器
// 报真实错误，而不是抛一个看不出原因的异常。
function pickPlayable(relative, bases) {
  if (!relative) return '';
  var first = '';
  for (var index = 0; index < bases.length; index++) {
    var candidate = playURL(relative, bases[index]);
    if (!candidate) continue;
    if (!first) first = candidate;
    var status = fetchStatus(candidate);
    if (status >= 200 && status < 400) return candidate;
  }
  return first;
}

function sourceIdOf(task, chapter) {
  var drama = (task && task.drama) || {};
  var sourceId = String(drama.sourceId || '');
  if (sourceId) return sourceId;
  var raw = String(drama.id || (task && task.dramaId) || '');
  if (raw.indexOf(':') >= 0) return raw.split(':').pop();
  if (chapter && String(chapter.id || '').indexOf(':') >= 0) {
    var parts = String(chapter.id).split(':');
    if (parts.length >= 3) return parts[1];
  }
  return raw;
}

exports.categories = async function () { return [{ id: '', name: '全部' }]; };

exports.catalogPage = async function (page, category) {
  if (page > 1) return { items: [], hasMore: false };
  return { items: parseCards(fetchText(SITE + '/')), hasMore: false };
};

exports.search = async function (page, query) {
  var q = String(query || '').trim();
  if (!q || page > 1) return { items: [], hasMore: false };
  return { items: parseCards(fetchText(SITE + '/')).filter(function (x) { return x.title.indexOf(q) >= 0; }), hasMore: false };
};

exports.detail = async function (sourceId) {
  var id = String(sourceId || '').trim();
  if (!/^[a-zA-Z0-9_-]+$/.test(id)) throw new Error('剧集标识无效');
  var html = fetchText(SITE + '/videos/' + id);
  var episodes = parseEpisodes(html);
  if (!episodes.length) throw new Error('没有取到剧集信息');
  var bases = videoBases(html);
  var window = initialWindow(html);
  var coverMatch = COVER_RE.exec(window);
  var title = cleanTitle(episodes[0].title) || id;
  var chapters = episodes.map(function (entry) {
    return {
      id: host.chapterId(id, entry.chapterId),
      source: host.source,
      title: '第' + entry.episode + '集',
      currentEpisode: entry.episode,
      videoUrl: playURL(entry.url, bases[0] || SITE)
    };
  });
  var drama = {
    id: host.dramaId(id),
    source: host.source,
    sourceId: id,
    title: title,
    cover: coverMatch ? coverURL(coverMatch[1]) : '',
    totalEpisode: chapters.length
  };
  return { drama: drama, chapters: chapters };
};

exports.resolveMedia = async function (task) {
  var chapter = (task && task.chapter) || {};
  // Go 侧章节只保留 videoUrl，模块自己加的 url 字段会被丢弃，优先读 videoUrl。
  var current = String(chapter.videoUrl || chapter.url || '');
  var relative = current;
  var at = current.indexOf(VIDEO_PATH);
  if (at >= 0) relative = current.slice(at + VIDEO_PATH.length);
  else if (/^https?:/.test(current)) relative = '';

  var sourceId = sourceIdOf(task, chapter);
  var bases = [];
  if (sourceId && /^[a-zA-Z0-9_-]+$/.test(sourceId)) {
    try {
      var html = fetchText(SITE + '/videos/' + sourceId);
      bases = videoBases(html);
      if (!relative) {
        var episodes = parseEpisodes(html);
        var want = chapter.currentEpisode == null ? '' : String(chapter.currentEpisode);
        var picked = null;
        for (var index = 0; index < episodes.length; index++) {
          if (want && String(episodes[index].episode) === want) { picked = episodes[index]; break; }
        }
        if (!picked && episodes.length) picked = episodes[0];
        if (picked) relative = picked.url;
      }
    } catch (error) {
      bases = [];
    }
  }
  if (!relative) throw new Error('缺少播放参数');
  var url = bases.length ? pickPlayable(relative, bases) : current;
  if (!url) url = playURL(relative, SITE);
  if (!url) throw new Error('没有可用的视频线路');
  return { url: url, referer: SITE + '/' };
};
