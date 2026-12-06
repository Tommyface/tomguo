'use strict';
// 红果短剧网页版：页面内 _ROUTER_DATA 是 loaderData 数据图。
// 分类 /category/<route>?page=N → loaderData["category_$"].recommendList（24 条/页）
// 详情 /detail?series_id=<id> → loaderData.detail_page.seriesDetail.vid_list
//   注意 vid_list 里是 v1_xxx 形式的视频串，不是纯数字。
// 播放 /player/<series>/<vid> 的 protectedPlayback=true，公开媒体地址在
//   页面 JSON-LD 的 contentUrl，形如 /video/public/<vid>/360p.mp4；
//   其它清晰度多为 404，取不到时按 360p 构造同一路径。
// 搜索页是纯客户端渲染（没有 _ROUTER_DATA），改为抓分类页做标题匹配。

var SITE = 'https://hongguoduanju.com';
var UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

var CATEGORIES = [
  { id: 'real-drama', name: '真人剧' },
  { id: 'comic-drama', name: '漫剧' },
  { id: 'ai-drama', name: 'AI剧' },
  { id: 'comic', name: '动漫' },
];

var SEARCH_PAGES_PER_CATEGORY = 2;
var QUALITIES = ['720p', '480p', '360p'];

function fetchText(url) {
  var response = host.fetch({ url: url, method: 'GET', headers: { 'User-Agent': UA, Referer: SITE + '/' }, timeoutMs: 20000 });
  if (!response || response.status < 200 || response.status >= 400) {
    throw new Error('请求失败：' + (response ? response.status : 'no response'));
  }
  if (response.body) return String(response.body);
  if (response.bodyBase64) return String(host.base64Decode(response.bodyBase64));
  return '';
}

// 站点把 JSON 里的 "/" 写成 \u002F，解析前统一替换。
function loadRouter(html) {
  var index = html.indexOf('_ROUTER_DATA = ');
  if (index < 0) return null;
  var raw = html.slice(index + '_ROUTER_DATA = '.length).replace(/\\u002F/gi, '/');
  var depth = 0, inString = false, escaped = false, end = -1;
  for (var i = 0; i < raw.length; i++) {
    var ch = raw.charAt(i);
    if (escaped) { escaped = false; continue; }
    if (ch === '\\') { escaped = true; continue; }
    if (ch === '"') { inString = !inString; continue; }
    if (inString) continue;
    if (ch === '{') depth++;
    else if (ch === '}') { depth--; if (depth === 0) { end = i + 1; break; } }
  }
  if (end < 0) return null;
  try { return JSON.parse(raw.slice(0, end)); } catch (e) { return null; }
}

function routerPage(html, names) {
  var data = loadRouter(html);
  if (!data) return {};
  var loader = data.loaderData || {};
  for (var i = 0; i < names.length; i++) {
    if (loader[names[i]]) return loader[names[i]];
  }
  return {};
}

function cleanUrl(value) {
  return String(value || '').replace(/^\/\//, 'https://');
}

function toItem(row, category) {
  var id = String(row.series_id || '');
  var count = Number(row.episode_cnt || (row.series_episode_info && row.series_episode_info.episode_cnt) || 0);
  var tags = Array.isArray(row.tags) ? row.tags : [];
  return {
    id: host.dramaId(id), source: host.source, sourceId: id,
    title: String(row.series_name || row.series_title || ''),
    cover: cleanUrl(row.series_cover),
    description: String(row.series_intro || ''),
    totalEpisode: count,
    category: category || (tags.length ? String(tags[0]) : ''),
  };
}

function pushUnique(items, seen, row, category) {
  var item = toItem(row, category);
  if (!item.sourceId || !item.title || seen[item.sourceId]) return;
  seen[item.sourceId] = true;
  items.push(item);
}

function catalogRows(page, category) {
  var cat = String(category || '').trim() || CATEGORIES[0].id;
  var url = SITE + '/category/' + cat + (page > 1 ? '?page=' + page : '');
  var stream = routerPage(fetchText(url), ['category_$', 'category_page']);
  return { cat: cat, rows: stream.recommendList || [], pagination: stream.pagination || {} };
}

exports.categories = async function () { return CATEGORIES; };

exports.catalogPage = async function (page, category) {
  var data = catalogRows(page, category);
  var items = [], seen = {};
  for (var i = 0; i < data.rows.length; i++) pushUnique(items, seen, data.rows[i], data.cat);
  var totalPages = Number(data.pagination.totalPages || 0);
  return { items: items, hasMore: totalPages > 0 ? page < totalPages : items.length >= 24 };
};

exports.search = async function (page, query) {
  var keyword = String(query || '').trim();
  if (!keyword || page > 1) return { items: [], hasMore: false };
  var items = [], seen = {};
  // 站点搜索页有 SSR 数据时优先用它。
  try {
    var html = fetchText(SITE + '/search/' + encodeURIComponent(keyword));
    var loader = (loadRouter(html) || {}).loaderData || {};
    for (var key in loader) {
      var node = loader[key];
      if (!node || typeof node !== 'object') continue;
      var lists = [node.searchList, node.recommendList, node.videoList];
      for (var l = 0; l < lists.length; l++) {
        var rows = lists[l];
        if (!Array.isArray(rows)) continue;
        for (var i = 0; i < rows.length; i++) pushUnique(items, seen, rows[i], '');
      }
    }
  } catch (e) { /* 搜索页不可用时走下面的分类匹配 */ }
  if (items.length) return { items: items, hasMore: false };
  // 搜索页是客户端渲染：抓前几页分类，用标题包含匹配。
  for (var c = 0; c < CATEGORIES.length; c++) {
    for (var p = 1; p <= SEARCH_PAGES_PER_CATEGORY; p++) {
      var data;
      try { data = catalogRows(p, CATEGORIES[c].id); } catch (e) { break; }
      if (!data.rows.length) break;
      for (var r = 0; r < data.rows.length; r++) {
        var row = data.rows[r];
        var title = String(row.series_name || row.series_title || '');
        if (title.indexOf(keyword) < 0) continue;
        pushUnique(items, seen, row, CATEGORIES[c].id);
      }
    }
  }
  return { items: items, hasMore: false };
};

exports.detail = async function (sourceId) {
  var id = String(sourceId || '').trim().replace(/^hongguo:/, '');
  if (!/^\d+$/.test(id)) throw new Error('剧集标识无效');
  var stream = routerPage(fetchText(SITE + '/detail?series_id=' + encodeURIComponent(id)), ['detail_page', 'detail_$']);
  var detail = stream.seriesDetail || {};
  var drama = toItem(detail, '');
  if (drama.sourceId !== id) throw new Error('详情与请求剧集不符');
  var vids = Array.isArray(detail.vid_list) ? detail.vid_list : [];
  var chapters = [];
  for (var i = 0; i < vids.length; i++) {
    var vid = String(vids[i] || '').trim();
    if (!vid) continue;
    chapters.push({
      id: host.chapterId(id, vid), source: host.source,
      title: '第' + (i + 1) + '集', currentEpisode: i + 1,
      videoUrl: vid,
      pageUrl: SITE + '/player/' + id + '/' + vid,
    });
  }
  if (!chapters.length) throw new Error('该剧没有可播放的分集');
  drama.totalEpisode = Number(detail.episode_cnt || chapters.length) || chapters.length;
  return { drama: drama, chapters: chapters };
};

function chapterVid(chapter, drama) {
  var vid = String((chapter && chapter.videoUrl) || '').trim();
  if (vid && vid.indexOf('://') < 0) return vid;
  var parts = String((chapter && chapter.id) || '').split(':');
  if (parts.length >= 3 && parts[2]) return parts[2];
  var page = String((chapter && chapter.pageUrl) || '');
  var tail = page.split('/player/')[1] || '';
  var seg = tail.split('/')[1] || '';
  if (seg) return seg;
  return '';
}

function jsonLdContentUrl(html, vid) {
  var blocks = html.match(/<script[^>]*type="application\/ld\+json"[^>]*>[\s\S]*?<\/script>/gi) || [];
  for (var i = 0; i < blocks.length; i++) {
    var text = blocks[i].replace(/^[\s\S]*?>/, '').replace(/<\/script>$/i, '');
    var data;
    try { data = JSON.parse(text); } catch (e) { continue }
    var queue = [data];
    while (queue.length) {
      var node = queue.shift();
      if (!node || typeof node !== 'object') continue;
      var url = String(node.contentUrl || '');
      if (url && (vid === '' || url.indexOf(vid) >= 0)) return url;
      for (var key in node) {
        var value = node[key];
        if (value && typeof value === 'object') queue.push(value);
      }
    }
  }
  return '';
}

function publicMediaUrl(vid, quality) {
  return SITE + '/video/public/' + vid + '/' + quality + '.mp4';
}

function mediaReachable(url) {
  try {
    var response = host.fetch({ url: url, method: 'HEAD', headers: { 'User-Agent': UA, Referer: SITE + '/' }, timeoutMs: 12000 });
    return !!response && response.status >= 200 && response.status < 400;
  } catch (e) { return false }
}

exports.resolveMedia = async function (task) {
  var chapter = (task && task.chapter) || {};
  var drama = (task && task.drama) || {};
  var sourceId = String(drama.sourceId || '');
  if (!sourceId) {
    var id0 = String(drama.id || task.dramaId || '').replace(/^hongguo:/, '');
    sourceId = id0.indexOf(':') >= 0 ? id0.split(':')[1] : id0;
  }
  var vid = chapterVid(chapter, drama);
  if (!vid) throw new Error('缺少播放参数');
  var fromPage = '';
  if (sourceId) {
    try {
      fromPage = jsonLdContentUrl(fetchText(SITE + '/player/' + sourceId + '/' + vid), vid);
    } catch (e) { fromPage = ''; }
  }
  if (fromPage) return { url: fromPage, referer: SITE + '/' };
  for (var i = 0; i < QUALITIES.length; i++) {
    var candidate = publicMediaUrl(vid, QUALITIES[i]);
    if (mediaReachable(candidate)) return { url: candidate, referer: SITE + '/' };
  }
  throw new Error('红果该集没有公开播放地址（可能仅前几集免费）');
};
